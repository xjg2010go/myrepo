#!/bin/bash
# Generate 5xx on a version's TG (routed via the X-Canary header rule, so it works
# regardless of the current weights). Only v2 is reachable this way.
# Usage: scripts/boom.sh [N]
set -euo pipefail

N=${1:-30}
URL=$(tofu output -raw alb_url)
for _ in $(seq "$N"); do
  curl -s -o /dev/null -w '%{http_code}\n' -H 'X-Canary: always' "$URL/boom"
done | sort | uniq -c
