#!/usr/bin/env bash
# S0: pre-flight before any paid step. Answers yes/no only: no account ID,
# IP address or ARN is printed (ZPP-74). Creates nothing in AWS.
# Usage: bash S0-preflight.sh
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

echo "== identity"
check_identity || stop "wrong or unknown AWS identity (set EXPECTED_ACCOUNT_ID in $P/local.env; aws sso login --profile zpp-admin)"

echo "== network"
if [ -s "$P/session-ip.hash" ]; then
  check_network "$P/session-ip.hash" || echo "note: a different network from the last session; S1 sets the allow-list for this one"
else
  echo "no earlier session on record; S1 records this network"
fi

echo "== tools"
for t in aws terraform kubectl gh jq curl sha256sum; do
  command -v "$t" > /dev/null || stop "$t not installed"
done
pass "aws, terraform, kubectl, gh, jq, curl and sha256sum found"

echo "== nothing paid is running"
c=$(aws eks list-clusters --query 'length(clusters)' --output text) || stop "aws eks list-clusters failed"
r=$(aws rds describe-db-instances --query 'length(DBInstances)' --output text) || stop "aws rds describe-db-instances failed"
[ "$c" = 0 ] && [ "$r" = 0 ] || stop "EKS or RDS already running (eks=$c rds=$r): finish or destroy that session first"
pass "no EKS cluster or RDS instance running"
echo "Next: CONFIRM_HOME_NETWORK=yes bash S1-deploy.sh"
