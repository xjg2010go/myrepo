# --- Canary health alarms (one per TG; the state machine checks the canary's) ---

resource "aws_cloudwatch_metric_alarm" "tg_5xx" {
  for_each = local.versions

  alarm_name          = "${var.project}-${each.key}-5xx"
  namespace           = "AWS/ApplicationELB"
  metric_name         = "HTTPCode_Target_5XX_Count"
  statistic           = "Sum"
  period              = 60
  evaluation_periods  = 1
  threshold           = var.canary_5xx_threshold
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"

  dimensions = {
    LoadBalancer = aws_lb.this.arn_suffix
    TargetGroup  = aws_lb_target_group.web[each.key].arn_suffix
  }
}

# --- Rollout state machine ---

locals {
  tg_arn = { for v in local.versions : v => aws_lb_target_group.web[v].arn }

  stickiness = {
    Enabled         = true
    DurationSeconds = var.stickiness_duration
  }

  rollout_definition = {
    Comment       = "Progressive ALB weight shift with alarm-gated steps and automatic rollback"
    QueryLanguage = "JSONata"
    StartAt       = "ValidateInput"
    States = {
      ValidateInput = {
        Type = "Choice"
        Choices = [{
          Condition = "{% $states.input.canary in ['v1', 'v2'] and $count($states.input.steps) > 0 %}"
          Next      = "Init"
        }]
        Default = "InvalidInput"
      }
      InvalidInput = {
        Type  = "Fail"
        Error = "InvalidInput"
        Cause = "canary must be v1 or v2 and steps must be non-empty"
      }
      Init = {
        Type = "Pass"
        Assign = {
          canary       = "{% $states.input.canary %}"
          canaryTg     = "{% $states.input.canary = 'v1' ? '${local.tg_arn["v1"]}' : '${local.tg_arn["v2"]}' %}"
          stableTg     = "{% $states.input.canary = 'v1' ? '${local.tg_arn["v2"]}' : '${local.tg_arn["v1"]}' %}"
          alarmName    = "{% '${var.project}-' & $states.input.canary & '-5xx' %}"
          pauseSeconds = "{% $exists($states.input.pauseSeconds) ? $states.input.pauseSeconds : 120 %}"
        }
        Next = "Steps"
      }
      Steps = {
        Type           = "Map"
        Items          = "{% $states.input.steps %}"
        MaxConcurrency = 1
        ItemProcessor = {
          ProcessorConfig = { Mode = "INLINE" }
          StartAt         = "SetWeight"
          States = {
            SetWeight = {
              Type     = "Task"
              Resource = "arn:aws:states:::aws-sdk:elasticloadbalancingv2:modifyListener"
              Arguments = {
                ListenerArn = aws_lb_listener.http.arn
                DefaultActions = [{
                  Type = "forward"
                  ForwardConfig = {
                    TargetGroups = [
                      { TargetGroupArn = "{% $stableTg %}", Weight = "{% 100 - $states.input %}" },
                      { TargetGroupArn = "{% $canaryTg %}", Weight = "{% $states.input %}" },
                    ]
                    TargetGroupStickinessConfig = local.stickiness
                  }
                }]
              }
              Next = "Pause"
            }
            Pause = {
              Type    = "Wait"
              Seconds = "{% $pauseSeconds %}"
              Next    = "CheckAlarm"
            }
            CheckAlarm = {
              Type     = "Task"
              Resource = "arn:aws:states:::aws-sdk:cloudwatch:describeAlarms"
              Arguments = {
                AlarmNames = ["{% $alarmName %}"]
                StateValue = "ALARM"
              }
              Output = "{% { 'alarming': $count($states.result.MetricAlarms) } %}"
              Next   = "Healthy"
            }
            Healthy = {
              Type = "Choice"
              Choices = [{
                Condition = "{% $states.input.alarming > 0 %}"
                Next      = "Unhealthy"
              }]
              Default = "StepDone"
            }
            Unhealthy = {
              Type  = "Fail"
              Error = "CanaryUnhealthy"
              Cause = "Canary alarm is in ALARM state"
            }
            StepDone = { Type = "Succeed" }
          }
        }
        Catch = [{ ErrorEquals = ["States.ALL"], Next = "Rollback" }]
        Next  = "Promoted"
      }
      # Remove the canary TG from the action entirely, so users already
      # stuck to it by the stickiness cookie also go back to stable.
      Rollback = {
        Type     = "Task"
        Resource = "arn:aws:states:::aws-sdk:elasticloadbalancingv2:modifyListener"
        Arguments = {
          ListenerArn = aws_lb_listener.http.arn
          DefaultActions = [{
            Type = "forward"
            ForwardConfig = {
              TargetGroups                = [{ TargetGroupArn = "{% $stableTg %}", Weight = 100 }]
              TargetGroupStickinessConfig = local.stickiness
            }
          }]
        }
        Next = "RolledBack"
      }
      RolledBack = {
        Type  = "Fail"
        Error = "RolledBack"
        Cause = "Canary failed health checks; traffic returned to stable"
      }
      Promoted = {
        Type   = "Succeed"
        Output = "{% { 'stable': $canary } %}"
      }
    }
  }
}

resource "aws_cloudwatch_log_group" "rollout" {
  name              = "/aws/vendedlogs/states/${var.project}-rollout"
  retention_in_days = 7
}

resource "aws_sfn_state_machine" "rollout" {
  name       = "${var.project}-rollout"
  role_arn   = aws_iam_role.sfn.arn
  definition = jsonencode(local.rollout_definition)

  logging_configuration {
    log_destination        = "${aws_cloudwatch_log_group.rollout.arn}:*"
    include_execution_data = true
    level                  = "ALL"
  }
}

# --- State machine role ---

data "aws_iam_policy_document" "sfn_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["states.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "sfn" {
  name               = "${var.project}-rollout-sfn"
  assume_role_policy = data.aws_iam_policy_document.sfn_assume.json
}

data "aws_iam_policy_document" "sfn" {
  statement {
    actions   = ["elasticloadbalancing:ModifyListener"]
    resources = [aws_lb_listener.http.arn]
  }

  statement {
    actions   = ["cloudwatch:DescribeAlarms"]
    resources = ["*"]
  }

  # Log delivery APIs do not support resource-level permissions.
  statement {
    actions = [
      "logs:CreateLogDelivery",
      "logs:GetLogDelivery",
      "logs:UpdateLogDelivery",
      "logs:DeleteLogDelivery",
      "logs:ListLogDeliveries",
      "logs:PutResourcePolicy",
      "logs:DescribeResourcePolicies",
      "logs:DescribeLogGroups",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "sfn" {
  name   = "rollout"
  role   = aws_iam_role.sfn.id
  policy = data.aws_iam_policy_document.sfn.json
}

# --- GitHub Actions (OIDC) may only start this state machine, from main ---

resource "aws_iam_openid_connect_provider" "github" {
  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = ["6938fd4d98bab03faadb97b34396831e3780aea1"]
}

data "aws_iam_policy_document" "github_assume" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_repo}:ref:refs/heads/main"]
    }
  }
}

resource "aws_iam_role" "github_rollout" {
  name               = "${var.project}-github-rollout"
  assume_role_policy = data.aws_iam_policy_document.github_assume.json
}

data "aws_iam_policy_document" "github_rollout" {
  statement {
    actions   = ["states:StartExecution"]
    resources = [aws_sfn_state_machine.rollout.arn]
  }

  statement {
    actions   = ["states:DescribeExecution"]
    resources = ["arn:aws:states:${var.region}:*:execution:${aws_sfn_state_machine.rollout.name}:*"]
  }
}

resource "aws_iam_role_policy" "github_rollout" {
  name   = "start-rollout"
  role   = aws_iam_role.github_rollout.id
  policy = data.aws_iam_policy_document.github_rollout.json
}
