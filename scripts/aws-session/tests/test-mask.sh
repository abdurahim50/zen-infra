#!/usr/bin/env bash
# Negative test for lib/mask.sh (ZPP-74, retro F2).
# 1. Every identifier pattern is removed and replaced by its placeholder.
# 2. Ordinary output (plan summaries, versions, byte counts) is unchanged.
# 3. The same suite FAILS against a mask that does nothing; if it passes,
#    the test itself is broken and this script exits non-zero.
# All sample values are fake: 123456789012 is the AWS documentation example
# account, and 203.0.113.x / 198.51.100.x are RFC 5737 documentation ranges.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../lib/mask.sh
. "$here/../lib/mask.sh"

noop() { cat; }   # a "mask" that does nothing: the suite must fail against it

# raw value | text containing it | placeholder that must appear
cases=(
  "123456789012|arn:aws:sts::123456789012:assumed-role/zen-pharma-dev-inventory-pod/abc|<ACCOUNT_ID>"
  "123456789012|account 123456789012 in plain text|<ACCOUNT_ID>"
  "203.0.113.7|allowed CIDR 203.0.113.7/32|<IP>"
  "10.0.12.34|connection from 10.0.12.34 port 5432|<IP>"
  "ip-10-0-1-23|node ip-10-0-1-23.ec2.internal Ready|ip-<IP>"
  "zen-pharma-dev-postgres.abcdefghijkl.us-east-1.rds.amazonaws.com|host=zen-pharma-dev-postgres.abcdefghijkl.us-east-1.rds.amazonaws.com port=5432|<RDS_HOST>"
  "0123456789ABCDEF.gr7.us-east-1.eks.amazonaws.com|endpoint https://0123456789ABCDEF.gr7.us-east-1.eks.amazonaws.com|<EKS_HOST>"
  "someone@example.com|owner someone@example.com|<EMAIL>"
  "123456789012.dkr.ecr.us-east-1.amazonaws.com|image 123456789012.dkr.ecr.us-east-1.amazonaws.com/zen-pharma/inventory-service|<REGISTRY>"
  "0123456789abcdef|identity role: AWSReservedSSO_AdministratorAccess_0123456789abcdef|AWSReservedSSO_AdministratorAccess_<SUFFIX>"
  "1234abcd-12ab-34cd-56ef-1234567890ab|state_kms_key_arn = arn:aws:kms:us-east-1:123456789012:key/1234abcd-12ab-34cd-56ef-1234567890ab|key/<KEY_ID>"
  "mrk-1234abcd12ab34cd56ef1234567890ab|key/mrk-1234abcd12ab34cd56ef1234567890ab (multi-Region)|key/<KEY_ID>"
)
# text that must come through unchanged
clean=(
  "Plan: 58 to add, 0 to change, 0 to destroy."
  "trivy version 0.70.0"
  "FreeableMemory 674234368"
  "Z1c rc=1 sqlstate=42501"
  "label eks.amazonaws.com/nodegroup=zen-pharma-dev"
)

# run_suite <mask function>: prints failures, returns their count (max 255)
run_suite() {
  local fn=$1 fails=0 c raw text want out
  for c in "${cases[@]}"; do
    raw=${c%%|*}; text=${c#*|}; text=${text%|*}; want=${c##*|}
    out=$(printf '%s\n' "$text" | "$fn")
    if [[ $out == *"$raw"* ]]; then echo "  FAIL [$fn] value survived ($want case)"; fails=$((fails + 1))
    elif [[ $out != *"$want"* ]]; then echo "  FAIL [$fn] placeholder $want missing"; fails=$((fails + 1)); fi
  done
  for text in "${clean[@]}"; do
    out=$(printf '%s\n' "$text" | "$fn")
    [ "$out" = "$text" ] || { echo "  FAIL [$fn] clean text changed: $text"; fails=$((fails + 1)); }
  done
  return "$fails"
}

echo "== mask removes every identifier and keeps ordinary text"
run_suite mask; real=$?
[ "$real" -eq 0 ] || { echo "FAIL: mask let $real case(s) through"; exit 1; }
echo "PASS  ${#cases[@]} identifier cases masked, ${#clean[@]} clean lines unchanged"

echo "== the suite fails against a mask that does nothing"
run_suite noop > /dev/null; broken=$?
[ "$broken" -gt 0 ] || { echo "FAIL: the suite passed a no-op mask; the test cannot detect a broken mask"; exit 1; }
echo "PASS  a no-op mask fails $broken case(s)"

echo "== show reports a missing file instead of printing nothing"
if show "$here/does-not-exist" > /dev/null; then echo "FAIL: show returned 0 for a missing file"; exit 1; fi
echo "PASS  show returns non-zero for a missing file"
echo "test-mask: all passed"
