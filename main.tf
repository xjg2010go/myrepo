data "aws_vpc" "default" {
  default = true
}

data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

locals {
  # Target group "slots". Which app version runs in a slot is decided at rollout time.
  versions = toset(["v1", "v2"])

  fleet = { for i in range(1, var.fleet_size + 1) : "web-${i}" => i }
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

# --- Long-lived nginx fleet, upgraded in place via SSM Run Command ---

data "aws_iam_policy_document" "ec2_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "web" {
  name               = "${var.project}-web"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume.json
}

resource "aws_iam_role_policy_attachment" "web_ssm" {
  role       = aws_iam_role.web.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "web" {
  name = "${var.project}-web"
  role = aws_iam_role.web.name
}

resource "aws_instance" "web" {
  for_each = local.fleet

  ami                         = data.aws_ssm_parameter.al2023.value
  instance_type               = var.instance_type
  subnet_id                   = each.value % 2 == 1 ? data.aws_subnet.a.id : data.aws_subnet.b.id
  vpc_security_group_ids      = [aws_security_group.web.id]
  iam_instance_profile        = aws_iam_instance_profile.web.name
  associate_public_ip_address = true
  user_data_replace_on_change = true
  user_data = templatefile("${path.module}/user_data.sh.tpl", {
    initial_version = var.initial_version
  })

  metadata_options {
    http_tokens = "required"
  }

  root_block_device {
    encrypted = true
  }

  tags = {
    Name = "${var.project}-${each.key}"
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

# Register the fleet into TG-v1 once. After that the rollout state machine moves
# instances between target groups, so membership must not be managed here
# (aws_lb_target_group_attachment would re-add moved instances on every apply).
resource "terraform_data" "initial_targets" {
  triggers_replace = [for k in sort(keys(aws_instance.web)) : aws_instance.web[k].id]

  provisioner "local-exec" {
    command = "aws elbv2 register-targets --region ${var.region} --target-group-arn ${aws_lb_target_group.web["v1"].arn} --targets ${join(" ", [for k in sort(keys(aws_instance.web)) : "Id=${aws_instance.web[k].id},Port=80"])}"
  }
}

# Initial state only: v1 takes all traffic. After creation the rollout state
# machine owns the weights, so OpenTofu must not revert them.
resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = "forward"

    forward {
      target_group {
        arn    = aws_lb_target_group.web["v1"].arn
        weight = 100
      }

      stickiness {
        enabled  = true
        duration = var.stickiness_duration
      }
    }
  }

  lifecycle {
    ignore_changes = [default_action]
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
