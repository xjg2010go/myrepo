#!/bin/bash
# Start a rollout from the local machine (same input the CI workflow uses) and follow it.
# Usage: scripts/rollout.sh [input.json]
set -euo pipefail

INPUT=${1:-rollout.json}
SM=$(tofu output -raw state_machine_arn)

ARN=$(aws stepfunctions start-execution \
  --state-machine-arn "$SM" \
  --name "manual-$(date +%Y%m%d-%H%M%S)" \
  --input "file://$INPUT" \
  --query executionArn --output text)
echo "Started $ARN"

while true; do
  STATUS=$(aws stepfunctions describe-execution --execution-arn "$ARN" --query status --output text)
  WEIGHTS=$(scripts/weights.sh)
  echo "$(date +%T) status=$STATUS weights: $WEIGHTS"
  [ "$STATUS" = "RUNNING" ] || break
  sleep 15
done

aws stepfunctions describe-execution --execution-arn "$ARN" --query '{status:status,error:error,output:output}'
