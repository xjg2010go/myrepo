#!/bin/bash
# Print the listener's current TG weights, e.g. "canary-lab-v1=90 canary-lab-v2=10".
set -euo pipefail

LB=$(aws elbv2 describe-load-balancers --names canary-lab --query 'LoadBalancers[0].LoadBalancerArn' --output text)
aws elbv2 describe-listeners --load-balancer-arn "$LB" \
  --query 'Listeners[0].DefaultActions[0].ForwardConfig.TargetGroups[].[TargetGroupArn,Weight]' --output text |
  awk '{ split($1, a, "/"); printf "%s=%s ", a[2], $2 } END { print "" }'
