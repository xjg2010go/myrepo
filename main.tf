data "aws_vpc" "default" {
  default = true
}

data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

locals {
  versions = toset(["v1", "v2"])
}

# t3.micro is not offered in every AZ (e.g. us-east-1e), so pin to a and b.
data "aws_subnet" "a" {
  vpc_id            = data.aws_vpc.default.id
  availability_zone = "${var.region}a"
  default_for_az    = true
}

data "aws_subnet" "b" {
  vpc_id            = data.aws_vpc.default.id
  availability_zone = "${var.region}b"
  default_for_az    = true
}

# --- Security groups ---

resource "aws_security_group" "alb" {
  name        = "${var.project}-alb"
  description = "ALB: HTTP from allowed CIDR only"
  vpc_id      = data.aws_vpc.default.id
}

resource "aws_vpc_security_group_ingress_rule" "alb_http" {
  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = var.allowed_cidr
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
}

resource "aws_vpc_security_group_egress_rule" "alb_to_web" {
  security_group_id            = aws_security_group.alb.id
  referenced_security_group_id = aws_security_group.web.id
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
}

resource "aws_security_group" "web" {
  name        = "${var.project}-web"
  description = "nginx: HTTP from ALB only"
  vpc_id      = data.aws_vpc.default.id
}

resource "aws_vpc_security_group_ingress_rule" "web_from_alb" {
  security_group_id            = aws_security_group.web.id
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = 80
  to_port                      = 80
}

# Needed for dnf to install nginx (no NAT in the default VPC, so instances use public IPs).
resource "aws_vpc_security_group_egress_rule" "web_all" {
  security_group_id = aws_security_group.web.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

# --- nginx instances, one per version ---

resource "aws_instance" "web" {
  for_each = local.versions

  ami                         = data.aws_ssm_parameter.al2023.value
  instance_type               = var.instance_type
  subnet_id                   = each.key == "v1" ? data.aws_subnet.a.id : data.aws_subnet.b.id
  vpc_security_group_ids      = [aws_security_group.web.id]
  associate_public_ip_address = true
  user_data_replace_on_change = true
  user_data = templatefile("${path.module}/user_data.sh.tpl", {
    version = each.key
  })

  metadata_options {
    http_tokens = "required"
  }

  root_block_device {
    encrypted = true
  }

  tags = {
    Name    = "${var.project}-${each.key}"
    Version = each.key
  }
}

# --- ALB ---

resource "aws_lb" "this" {
  name               = var.project
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb.id]
  subnets            = [data.aws_subnet.a.id, data.aws_subnet.b.id]
}

resource "aws_lb_target_group" "web" {
  for_each = local.versions

  name                 = "${var.project}-${each.key}"
  port                 = 80
  protocol             = "HTTP"
  vpc_id               = data.aws_vpc.default.id
  deregistration_delay = 10

  health_check {
    path                = "/healthz"
    interval            = 10
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
}

resource "aws_lb_target_group_attachment" "web" {
  for_each = local.versions

  target_group_arn = aws_lb_target_group.web[each.key].arn
  target_id        = aws_instance.web[each.key].id
  port             = 80
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = "forward"

    forward {
      target_group {
        arn    = aws_lb_target_group.web["v1"].arn
        weight = var.v1_weight
      }

      dynamic "target_group" {
        for_each = var.v2_enabled ? [1] : []
        content {
          arn    = aws_lb_target_group.web["v2"].arn
          weight = var.v2_weight
        }
      }

      stickiness {
        enabled  = var.stickiness_enabled
        duration = var.stickiness_duration
      }
    }
  }
}

# Testers can force v2 with header "X-Canary: always".
resource "aws_lb_listener_rule" "canary_header" {
  listener_arn = aws_lb_listener.http.arn
  priority     = 10

  condition {
    http_header {
      http_header_name = "X-Canary"
      values           = ["always"]
    }
  }

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.web["v2"].arn
  }
}
