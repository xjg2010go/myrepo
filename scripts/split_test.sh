#!/bin/bash
# Send N requests WITHOUT cookies (each one is a "new user") and count v1/v2.
# Usage: scripts/split_test.sh [N]
set -euo pipefail

N=${1:-200}
URL=$(tofu output -raw alb_url)

echo "Sending $N cookie-less requests to $URL"
for _ in $(seq "$N"); do
  curl -s "$URL/" | grep -o 'version=v[12]'
done | sort | uniq -c
