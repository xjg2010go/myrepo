#!/bin/bash
# Simulate U users; each keeps its own cookie jar and sends R requests.
# A user is "sticky" if all R responses come from the same version.
# Jars are kept in .jars/ so a later run can reuse them (e.g. after changing weights).
# Usage: scripts/sticky_test.sh [U] [R] [--reuse]
set -euo pipefail

U=${1:-20}
R=${2:-10}
REUSE=${3:-}
URL=$(tofu output -raw alb_url)
JARS=.jars

if [ "$REUSE" != "--reuse" ]; then
  rm -rf "$JARS"
fi
mkdir -p "$JARS"

v1=0; v2=0; mixed=0
for u in $(seq "$U"); do
  jar="$JARS/user$u"
  seen=$(for _ in $(seq "$R"); do
    curl -s -b "$jar" -c "$jar" "$URL/" | grep -o 'v[12]'
  done | sort -u | tr '\n' ' ')
  case "$seen" in
    "v1 ") v1=$((v1 + 1)) ;;
    "v2 ") v2=$((v2 + 1)) ;;
    *)     mixed=$((mixed + 1)); echo "user$u mixed: $seen" ;;
  esac
done

echo "users=$U requests_per_user=$R -> only_v1=$v1 only_v2=$v2 mixed=$mixed"
