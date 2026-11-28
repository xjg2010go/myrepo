output "alb_url" {
  value = "http://${aws_lb.this.dns_name}"
}

output "current_split" {
  value = {
    v1                  = var.v1_weight
    v2                  = var.v2_enabled ? var.v2_weight : "removed"
    stickiness_enabled  = var.stickiness_enabled
    stickiness_duration = var.stickiness_duration
  }
}
