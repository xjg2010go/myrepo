#!/bin/bash
# Show which instances are in each TG slot, their health, and the version each one serves.
set -euo pipefail

# "instance-id name" lines; bash 3.2 on macOS has no associative arrays.
NAMES=$(aws ec2 describe-instances \
  --filters Name=tag:Project,Values=canary-lab Name=instance-state-name,Values=running \
  --query 'Reservations[].Instances[].[InstanceId, Tags[?Key==`Name`]|[0].Value]' --output text)

for slot in v1 v2; do
  tg=$(aws elbv2 describe-target-groups --names "canary-lab-$slot" --query 'TargetGroups[0].TargetGroupArn' --output text)
  echo "TG-$slot:"
  aws elbv2 describe-target-health --target-group-arn "$tg" \
    --query 'TargetHealthDescriptions[].[Target.Id, TargetHealth.State]' --output text |
    while read -r id state; do
      [ -n "$id" ] || continue
      ver=$(aws ssm send-command --instance-ids "$id" --document-name AWS-RunShellScript \
        --parameters 'commands=["cat /etc/nginx/app_version.conf"]' --query Command.CommandId --output text 2>/dev/null) || ver=""
      if [ -n "$ver" ]; then
        sleep 2
        ver=$(aws ssm get-command-invocation --command-id "$ver" --instance-id "$id" \
          --query StandardOutputContent --output text 2>/dev/null | awk '{print $3}' | tr -d ';') || ver="?"
      fi
      name=$(echo "$NAMES" | awk -v id="$id" '$1 == id { print $2 }')
      printf '  %-14s %-20s %-10s %s\n' "${name:-?}" "$id" "$state" "${ver:-?}"
    done
done
echo "weights: $(scripts/weights.sh)"
