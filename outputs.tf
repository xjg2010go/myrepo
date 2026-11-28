output "alb_url" {
  value = "http://${aws_lb.this.dns_name}"
}

output "state_machine_arn" {
  value = aws_sfn_state_machine.rollout.arn
}

output "github_actions_role_arn" {
  value = aws_iam_role.github_rollout.arn
}
