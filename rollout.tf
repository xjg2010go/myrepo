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
#
# Input:
#   canary        TG slot that receives the new version ("v1" or "v2")
#   appVersion    version to install on moved instances
#   stableVersion version to restore on rollback
#   steps         cumulative number of instances in the canary TG per step, e.g. [1, 2, 4]
#   pauseSeconds  observation time per step (default 300, never below min_pause_seconds)
#
# Each step: pick instances from the stable TG -> deregister -> drain -> upgrade via
# SSM -> register in the canary TG -> wait healthy -> count healthy instances in both
# TGs and set weights to that live ratio -> poll the canary alarm every
# alarm_poll_seconds for pauseSeconds.
# Any failure rolls back.

locals {
  tg_arn = { for v in local.versions : v => aws_lb_target_group.web[v].arn }

  stickiness = {
    Enabled         = true
    DurationSeconds = var.stickiness_duration
  }

  # Expressions shared by several states.
  live_targets    = "$states.result.TargetHealthDescriptions[TargetHealth.State != 'draining']"
  healthy_targets = "$states.result.TargetHealthDescriptions[TargetHealth.State = 'healthy']"
  # Weight follows the live healthy ratio, not the configured fleet size, so a
  # broken or removed instance does not skew the split.
  canary_pct = "$round(100 * $canaryHealthy / ($stableHealthy + $canaryHealthy))"

  rollout_definition = {
    Comment       = "Move instances between ALB target groups step by step, alarm-gated, with automatic rollback"
    QueryLanguage = "JSONata"
    StartAt       = "ValidateInput"
    States = {
      ValidateInput = {
        Type = "Choice"
        Choices = [{
          Condition = join(" and ", [
            "{% $states.input.canary in ['v1', 'v2']",
            "$exists($states.input.appVersion)",
            "$exists($states.input.stableVersion)",
            "$count($states.input.steps) > 0",
            "$max($states.input.steps) <= ${var.fleet_size} %}",
          ])
          Next = "Init"
        }]
        Default = "InvalidInput"
      }
      InvalidInput = {
        Type  = "Fail"
        Error = "InvalidInput"
        Cause = "need canary (v1|v2), appVersion, stableVersion and non-empty steps <= fleet size"
      }
      Init = {
        Type = "Pass"
        Assign = {
          canary        = "{% $states.input.canary %}"
          canaryTg      = "{% $states.input.canary = 'v1' ? '${local.tg_arn["v1"]}' : '${local.tg_arn["v2"]}' %}"
          stableTg      = "{% $states.input.canary = 'v1' ? '${local.tg_arn["v2"]}' : '${local.tg_arn["v1"]}' %}"
          appVersion    = "{% $states.input.appVersion %}"
          stableVersion = "{% $states.input.stableVersion %}"
          alarmName     = "{% '${var.project}-' & $states.input.canary & '-5xx' %}"
          pauseSeconds  = "{% $max([$exists($states.input.pauseSeconds) ? $states.input.pauseSeconds : 300, ${var.min_pause_seconds}]) %}"
        }
        Next = "Steps"
      }

      Steps = {
        Type           = "Map"
        Items          = "{% $states.input.steps %}"
        MaxConcurrency = 1
        ItemProcessor = {
          ProcessorConfig = { Mode = "INLINE" }
          StartAt         = "DescribeStable"
          States = {
            DescribeStable = {
              Type      = "Task"
              Resource  = "arn:aws:states:::aws-sdk:elasticloadbalancingv2:describeTargetHealth"
              Arguments = { TargetGroupArn = "{% $stableTg %}" }
              # Healthy instances first: moving a broken one cannot carry traffic.
              Assign = {
                k         = "{% $states.input %}"
                stableIds = "{% $append($append([], ${local.healthy_targets}.Target.Id), $append([], ${local.live_targets}[TargetHealth.State != 'healthy'].Target.Id)) %}"
              }
              Next = "DescribeCanary"
            }
            # toMove = enough stable instances to bring the canary TG up to k.
            DescribeCanary = {
              Type      = "Task"
              Resource  = "arn:aws:states:::aws-sdk:elasticloadbalancingv2:describeTargetHealth"
              Arguments = { TargetGroupArn = "{% $canaryTg %}" }
              Assign = {
                toMove = "{% ($n := $k - $count($append([], ${local.live_targets})); $append([], $filter($stableIds, function($v, $i) { $i < $n }))) %}"
              }
              Next = "AnyToMove"
            }
            AnyToMove = {
              Type = "Choice"
              Choices = [{
                Condition = "{% $count($toMove) > 0 %}"
                Next      = "Deregister"
              }]
              Default = "CountStable"
            }
            Deregister = {
              Type     = "Task"
              Resource = "arn:aws:states:::aws-sdk:elasticloadbalancingv2:deregisterTargets"
              Arguments = {
                TargetGroupArn = "{% $stableTg %}"
                Targets        = "{% $append([], $map($toMove, function($i) { { 'Id': $i, 'Port': 80 } })) %}"
              }
              Next = "Drain"
            }
            Drain = {
              Type    = "Wait"
              Seconds = 15
              Next    = "Upgrade"
            }
            Upgrade = {
              Type     = "Task"
              Resource = "arn:aws:states:::aws-sdk:ssm:sendCommand"
              Arguments = {
                DocumentName   = "AWS-RunShellScript"
                InstanceIds    = "{% $toMove %}"
                TimeoutSeconds = 120
                Parameters = {
                  commands = ["{% '/usr/local/bin/set-version.sh ' & $appVersion %}"]
                }
              }
              Assign = { commandId = "{% $states.result.Command.CommandId %}" }
              Next   = "UpgradeWait"
            }
            UpgradeWait = {
              Type    = "Wait"
              Seconds = 5
              Next    = "UpgradeStatus"
            }
            UpgradeStatus = {
              Type      = "Task"
              Resource  = "arn:aws:states:::aws-sdk:ssm:listCommands"
              Arguments = { CommandId = "{% $commandId %}" }
              Output    = "{% { 'status': $states.result.Commands[0].Status } %}"
              Next      = "UpgradeDone"
            }
            UpgradeDone = {
              Type = "Choice"
              Choices = [
                { Condition = "{% $states.input.status = 'Success' %}", Next = "Register" },
                { Condition = "{% $states.input.status in ['Pending', 'InProgress', 'Delayed'] %}", Next = "UpgradeWait" },
              ]
              Default = "UpgradeFailed"
            }
            UpgradeFailed = {
              Type  = "Fail"
              Error = "UpgradeFailed"
              Cause = "SSM command did not succeed on all instances"
            }
            Register = {
              Type     = "Task"
              Resource = "arn:aws:states:::aws-sdk:elasticloadbalancingv2:registerTargets"
              Arguments = {
                TargetGroupArn = "{% $canaryTg %}"
                Targets        = "{% $append([], $map($toMove, function($i) { { 'Id': $i, 'Port': 80 } })) %}"
              }
              Assign = { attempts = 0 }
              Next   = "HealthWait"
            }
            HealthWait = {
              Type    = "Wait"
              Seconds = 10
              Next    = "HealthCheck"
            }
            HealthCheck = {
              Type      = "Task"
              Resource  = "arn:aws:states:::aws-sdk:elasticloadbalancingv2:describeTargetHealth"
              Arguments = { TargetGroupArn = "{% $canaryTg %}" }
              Assign    = { attempts = "{% $attempts + 1 %}" }
              Output    = "{% { 'healthy': $count($append([], $states.result.TargetHealthDescriptions[TargetHealth.State = 'healthy'])) } %}"
              Next      = "HealthDone"
            }
            HealthDone = {
              Type = "Choice"
              Choices = [
                { Condition = "{% $states.input.healthy >= $k %}", Next = "CountStable" },
                { Condition = "{% $attempts >= 30 %}", Next = "TargetsUnhealthy" },
              ]
              Default = "HealthWait"
            }
            TargetsUnhealthy = {
              Type  = "Fail"
              Error = "TargetsUnhealthy"
              Cause = "Canary targets did not become healthy in time"
            }
            CountStable = {
              Type      = "Task"
              Resource  = "arn:aws:states:::aws-sdk:elasticloadbalancingv2:describeTargetHealth"
              Arguments = { TargetGroupArn = "{% $stableTg %}" }
              Assign    = { stableHealthy = "{% $count($append([], ${local.healthy_targets})) %}" }
              Next      = "CountCanary"
            }
            CountCanary = {
              Type      = "Task"
              Resource  = "arn:aws:states:::aws-sdk:elasticloadbalancingv2:describeTargetHealth"
              Arguments = { TargetGroupArn = "{% $canaryTg %}" }
              Assign    = { canaryHealthy = "{% $count($append([], ${local.healthy_targets})) %}" }
              Next      = "AnyHealthy"
            }
            AnyHealthy = {
              Type = "Choice"
              Choices = [{
                Condition = "{% $stableHealthy + $canaryHealthy > 0 %}"
                Next      = "SetWeight"
              }]
              Default = "NoHealthyTargets"
            }
            NoHealthyTargets = {
              Type  = "Fail"
              Error = "NoHealthyTargets"
              Cause = "No healthy instance in either target group"
            }
            SetWeight = {
              Type     = "Task"
              Resource = "arn:aws:states:::aws-sdk:elasticloadbalancingv2:modifyListener"
              Arguments = {
                ListenerArn = aws_lb_listener.http.arn
                DefaultActions = [{
                  Type = "forward"
                  ForwardConfig = {
                    TargetGroups = [
                      { TargetGroupArn = "{% $stableTg %}", Weight = "{% 100 - ${local.canary_pct} %}" },
                      { TargetGroupArn = "{% $canaryTg %}", Weight = "{% ${local.canary_pct} %}" },
                    ]
                    TargetGroupStickinessConfig = local.stickiness
                  }
                }]
              }
              Assign = { watched = 0 }
              Next   = "Watch"
            }
            # Poll the alarm throughout the pause instead of once at the end:
            # ALB metrics + alarm evaluation lag by minutes, so a single late
            # check can miss errors that started early in the step.
            Watch = {
              Type    = "Wait"
              Seconds = var.alarm_poll_seconds
              Next    = "CheckAlarm"
            }
            CheckAlarm = {
              Type     = "Task"
              Resource = "arn:aws:states:::aws-sdk:cloudwatch:describeAlarms"
              Arguments = {
                AlarmNames = ["{% $alarmName %}"]
                StateValue = "ALARM"
              }
              Assign = { watched = "{% $watched + ${var.alarm_poll_seconds} %}" }
              Output = "{% { 'alarming': $count($states.result.MetricAlarms) } %}"
              Next   = "Healthy"
            }
            Healthy = {
              Type = "Choice"
              Choices = [
                { Condition = "{% $states.input.alarming > 0 %}", Next = "Unhealthy" },
                { Condition = "{% $watched >= $pauseSeconds %}", Next = "StepDone" },
              ]
              Default = "Watch"
            }
            Unhealthy = {
              Type  = "Fail"
              Error = "CanaryUnhealthy"
              Cause = "Canary alarm is in ALARM state"
            }
            StepDone = { Type = "Succeed" }
          }
        }
        Catch = [{ ErrorEquals = ["States.ALL"], Next = "RollbackTraffic" }]
        Next  = "Promoted"
      }

      # --- Rollback: traffic first (seconds), then move the instances back ---

      # Removing the canary TG from the action also sends cookie-stuck users to stable.
      RollbackTraffic = {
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
        Next = "RbDescribe"
      }
      RbDescribe = {
        Type      = "Task"
        Resource  = "arn:aws:states:::aws-sdk:elasticloadbalancingv2:describeTargetHealth"
        Arguments = { TargetGroupArn = "{% $canaryTg %}" }
        Assign    = { rbIds = "{% $append([], ${local.live_targets}.Target.Id) %}" }
        Next      = "RbAny"
      }
      RbAny = {
        Type = "Choice"
        Choices = [{
          Condition = "{% $count($rbIds) > 0 %}"
          Next      = "RbDeregister"
        }]
        Default = "RolledBack"
      }
      RbDeregister = {
        Type     = "Task"
        Resource = "arn:aws:states:::aws-sdk:elasticloadbalancingv2:deregisterTargets"
        Arguments = {
          TargetGroupArn = "{% $canaryTg %}"
          Targets        = "{% $append([], $map($rbIds, function($i) { { 'Id': $i, 'Port': 80 } })) %}"
        }
        Next = "RbDrain"
      }
      RbDrain = {
        Type    = "Wait"
        Seconds = 15
        Next    = "RbDowngrade"
      }
      RbDowngrade = {
        Type     = "Task"
        Resource = "arn:aws:states:::aws-sdk:ssm:sendCommand"
        Arguments = {
          DocumentName   = "AWS-RunShellScript"
          InstanceIds    = "{% $rbIds %}"
          TimeoutSeconds = 120
          Parameters = {
            commands = ["{% '/usr/local/bin/set-version.sh ' & $stableVersion %}"]
          }
        }
        Assign = { rbCommandId = "{% $states.result.Command.CommandId %}" }
        Next   = "RbWait"
      }
      RbWait = {
        Type    = "Wait"
        Seconds = 5
        Next    = "RbStatus"
      }
      RbStatus = {
        Type      = "Task"
        Resource  = "arn:aws:states:::aws-sdk:ssm:listCommands"
        Arguments = { CommandId = "{% $rbCommandId %}" }
        Output    = "{% { 'status': $states.result.Commands[0].Status } %}"
        Next      = "RbDone"
      }
      RbDone = {
        Type = "Choice"
        Choices = [
          { Condition = "{% $states.input.status = 'Success' %}", Next = "RbRegister" },
          { Condition = "{% $states.input.status in ['Pending', 'InProgress', 'Delayed'] %}", Next = "RbWait" },
        ]
        Default = "RollbackIncomplete"
      }
      RbRegister = {
        Type     = "Task"
        Resource = "arn:aws:states:::aws-sdk:elasticloadbalancingv2:registerTargets"
        Arguments = {
          TargetGroupArn = "{% $stableTg %}"
          Targets        = "{% $append([], $map($rbIds, function($i) { { 'Id': $i, 'Port': 80 } })) %}"
        }
        Next = "RolledBack"
      }
      RollbackIncomplete = {
        Type  = "Fail"
        Error = "RollbackIncomplete"
        Cause = "Traffic is back on stable, but downgrading canary instances failed; fix them manually"
      }
      RolledBack = {
        Type  = "Fail"
        Error = "RolledBack"
        Cause = "Canary failed; traffic and instances returned to stable"
      }
      Promoted = {
        Type   = "Succeed"
        Output = "{% { 'stable': $canary, 'version': $appVersion } %}"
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
    actions = [
      "elasticloadbalancing:RegisterTargets",
      "elasticloadbalancing:DeregisterTargets",
    ]
    resources = values(local.tg_arn)
  }

  # Run the upgrade script only on this fleet, only via AWS-RunShellScript.
  statement {
    actions = ["ssm:SendCommand"]
    resources = concat(
      ["arn:aws:ssm:${var.region}::document/AWS-RunShellScript"],
      [for i in aws_instance.web : i.arn],
    )
  }

  # Describe/List APIs below do not support resource-level permissions.
  statement {
    actions = [
      "elasticloadbalancing:DescribeTargetHealth",
      "ssm:ListCommands",
      "cloudwatch:DescribeAlarms",
    ]
    resources = ["*"]
  }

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
