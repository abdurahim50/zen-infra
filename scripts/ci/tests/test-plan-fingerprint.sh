#!/usr/bin/env bash
# shellcheck disable=SC2329  # the test predicates are called through t()
# Tests for scripts/ci/plan-fingerprint.sh (ZPP-94). Plans are small made-up
# `terraform show -json` documents. The fingerprint must not change with
# order or no-op entries, must change with any real difference (a value, an
# action, a sensitive value, a resource, an output, the key), and the script
# must refuse bad input. FP_NOOP=1 swaps in a script that accepts everything:
# CI asserts this test then fails (exactly 13 of 16).
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
FP="$here/../plan-fingerprint.sh"
T=$(mktemp -d) || exit 2
trap 'rm -rf "$T"' EXIT
if [ "${FP_NOOP:-}" = 1 ]; then
  printf '#!/bin/sh\necho 0000000000000000000000000000000000000000000000000000000000000000\nexit 0\n' > "$T/noop.sh"
  FP="$T/noop.sh"
fi
export PLAN_FINGERPRINT_KEY="test-only-key-0123456789abcdef0123456789"
fails=0; n=0
ok() { echo "PASS  $1"; }
no() { echo "FAIL  $1"; fails=$((fails + 1)); }
fp() { bash "$FP" "$@" 2> /dev/null; }

# A plan: the vpc-cni mode change, a no-op resource, one output change.
jq -n '{format_version: "1.2",
  resource_changes: [
    {address: "module.eks.aws_eks_addon.before_nodes[\"vpc-cni\"]", change: {actions: ["update"],
      before: {configuration_values: "{\"env\":{\"NETWORK_POLICY_ENFORCING_MODE\":\"standard\"}}"},
      after: {configuration_values: "{\"env\":{\"NETWORK_POLICY_ENFORCING_MODE\":\"strict\"}}"},
      after_unknown: {}, before_sensitive: {}, after_sensitive: {}}},
    {address: "module.eks.aws_eks_cluster.this", change: {actions: ["update"],
      before: {endpoint_public_access_cidrs: ["allow-list-a"]}, after: {endpoint_public_access_cidrs: ["allow-list-a"]},
      after_unknown: {}, before_sensitive: {endpoint_public_access_cidrs: true}, after_sensitive: {endpoint_public_access_cidrs: true}}},
    {address: "module.vpc.aws_vpc.this", change: {actions: ["no-op"], before: {cidr_block: "vpc-range"}, after: {cidr_block: "vpc-range"}}}
  ],
  output_changes: {cluster_name: {actions: ["no-op"], before: "x", after: "x"}, mode: {actions: ["update"], before: "standard", after: "strict"}}}' > "$T/base.json"
mk() { jq "$2" "$T/base.json" > "$T/$1.json"; }
mk reordered '.resource_changes |= reverse'
mk noopadded '.resource_changes += [{address: "aws_s3_bucket.x", change: {actions: ["no-op"], before: {}, after: {}}}]'
mk value '.resource_changes[0].change.after.configuration_values = "{\"env\":{\"NETWORK_POLICY_ENFORCING_MODE\":\"standard\"}}"'
mk replace '.resource_changes[0].change.actions = ["delete", "create"]'
mk sensitive '.resource_changes[1].change.after.endpoint_public_access_cidrs = ["allow-list-b"]'
mk extra '.resource_changes += [{address: "aws_security_group_rule.new", change: {actions: ["create"], before: null, after: {cidr_blocks: ["anywhere"]}}}]'
mk output '.output_changes.mode.after = "standard"'
base=$(fp "$T/base.json")

# t <name> <predicate...>: one case; the predicate is a command.
t() { local name=$1; shift; n=$((n + 1)); if "$@"; then ok "$name"; else no "$name"; fi; }
is_hex() { [[ $1 =~ ^[0-9a-f]{64}$ ]]; }
same() { local g; g=$(fp "$1"); is_hex "$g" && [ "$g" = "$base" ]; }
differs() { local g; g=$(fp "$1"); is_hex "$g" && [ "$g" != "$base" ]; }
differs_key() { local g; g=$(PLAN_FINGERPRINT_KEY="another-test-key-0123456789abcdef01234" fp "$T/base.json"); is_hex "$g" && [ "$g" != "$base" ]; }
check_is() { local want_rc=$1 want_out=$2 out rc; shift 2; out=$(fp --check "$@"); rc=$?; [ "$rc" -eq "$want_rc" ] && [[ $out == "$want_out"* ]]; }
refused() { "$@" > /dev/null 2>&1; [ $? -eq 2 ]; }

echo "== same plan, same fingerprint"
t "deterministic: 64 hex, twice the same" same "$T/base.json"
t "resource order does not matter" same "$T/reordered.json"
t "a no-op resource does not matter" same "$T/noopadded.json"
t "--check passes the reviewed plan (exit 0)" check_is 0 "plan matches the reviewed plan" "$T/reordered.json" "$base"

echo "== any real difference, another fingerprint"
for c in value replace sensitive extra output; do t "differs: $c" differs "$T/$c.json"; done
t "differs: another key" differs_key
t "--check refuses a changed plan (exit 1)" check_is 1 "plan differs from the reviewed plan" "$T/value.json" "$base"

echo "== bad input refused (exit 2)"
t "refused: no key" refused env PLAN_FINGERPRINT_KEY= bash "$FP" "$T/base.json"
t "refused: a short key" refused env PLAN_FINGERPRINT_KEY=short bash "$FP" "$T/base.json"
echo '{"hello": 1}' > "$T/notplan.json"; t "refused: not a plan" refused bash "$FP" "$T/notplan.json"
: > "$T/empty.json"; t "refused: an empty file" refused bash "$FP" "$T/empty.json"
t "refused: --check with a malformed fingerprint" refused bash "$FP" --check "$T/base.json" "not-hex"

echo
[ "$fails" -eq 0 ] && { echo "test-plan-fingerprint: all $n passed"; exit 0; }
echo "test-plan-fingerprint: $fails of $n failed"; exit 1
