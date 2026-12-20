#!/usr/bin/env bash
# Runs every check for scripts/aws-session (ZPP-74). Used locally and by the
# session-scripts workflow. Each check is also proven to fail on a fixture.
# Exit: 0 all passed, 1 a check failed.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/.." && pwd)"
fails=0
step() { echo; echo "### $*"; }
ok()   { echo "PASS  $*"; }
bad()  { echo "FAIL  $*"; fails=$((fails + 1)); }

step "mask negative test"
if bash "$here/test-mask.sh"; then ok "test-mask"; else bad "test-mask"; fi

step "stage wrapper negative test"
if bash "$here/test-wrapper.sh"; then ok "test-wrapper"; else bad "test-wrapper"; fi

step "session check functions (ZPP-86)"
if bash "$here/test-checks.sh"; then ok "test-checks"; else bad "test-checks"; fi

step "test-checks fails when every check accepts everything (exactly 11 of 17)"
out=$(CHECKS_NOOP=1 bash "$here/test-checks.sh"); rc=$?
if [ "$rc" -eq 1 ] && grep -qx 'test-checks: 11 of 17 failed' <<< "$out"; then ok "no-op checks caught (11 of 17)"; else bad "no-op checks: rc=$rc (want 1, 11 of 17 failed)"; fi

step "deploy-key helpers (ZPP-87)"
if bash "$here/test-keys.sh"; then ok "test-keys"; else bad "test-keys"; fi

step "test-keys fails when every helper accepts everything (exactly 11 of 15)"
out=$(KEYS_NOOP=1 bash "$here/test-keys.sh"); rc=$?
if [ "$rc" -eq 1 ] && grep -qx 'test-keys: 11 of 15 failed' <<< "$out"; then ok "no-op helpers caught (11 of 15)"; else bad "no-op helpers: rc=$rc (want 1, 11 of 15 failed)"; fi

step "network reach script and check (ZPP-39)"
if bash "$here/test-netpol.sh"; then ok "test-netpol"; else bad "test-netpol"; fi

step "test-netpol fails when the script and check accept everything (exactly 9 of 11)"
out=$(NETPOL_NOOP=1 bash "$here/test-netpol.sh"); rc=$?
if [ "$rc" -eq 1 ] && grep -qx 'test-netpol: 9 of 11 failed' <<< "$out"; then ok "no-op reach caught (9 of 11)"; else bad "no-op reach: rc=$rc (want 1, 9 of 11 failed)"; fi

step "Kyverno session helpers (ZPP-41)"
if bash "$here/test-kyverno.sh"; then ok "test-kyverno"; else bad "test-kyverno"; fi

step "test-kyverno fails when every helper accepts everything (exactly 23 of 27)"
out=$(KYVERNO_NOOP=1 bash "$here/test-kyverno.sh"); rc=$?
if [ "$rc" -eq 1 ] && grep -qx 'test-kyverno: 23 of 27 failed' <<< "$out"; then ok "no-op helpers caught (23 of 27)"; else bad "no-op helpers: rc=$rc (want 1, 23 of 27 failed)"; fi

step "strict-mode plan check (ZPP-91, ZPP-95)"
if bash "$here/test-plan.sh"; then ok "test-plan"; else bad "test-plan"; fi

step "test-plan fails when the check accepts everything (exactly 14 of 18)"
out=$(PLAN_NOOP=1 bash "$here/test-plan.sh"); rc=$?
if [ "$rc" -eq 1 ] && grep -qx 'test-plan: 14 of 18 failed' <<< "$out"; then ok "no-op plan check caught (14 of 18)"; else bad "no-op plan check: rc=$rc (want 1, 14 of 18 failed)"; fi

step "review job plan reader (ZPP-94)"
if bash "$here/test-review-plan.sh"; then ok "test-review-plan"; else bad "test-review-plan"; fi

step "the first review_plan (gh run view --log) fails this test (exactly 5 of 8)"
out=$(REVIEW_OLD=1 bash "$here/test-review-plan.sh"); rc=$?
if [ "$rc" -eq 1 ] && grep -qx 'test-review-plan: 5 of 8 failed' <<< "$out"; then ok "first version caught (5 of 8)"; else bad "first version: rc=$rc (want 1, 5 of 8 failed)"; fi

step "no unmasked output in the session scripts"
if bash "$here/check-raw-output.sh" "$root/lib" "$root/zpp-70" "$root/zpp-73" "$root/zpp-87" "$root/zpp-88" "$root/zpp-39" "$root/zpp-91" "$root/zpp-100" "$root/zpp-41"; then ok "raw-output clean"; else bad "raw-output"; fi

step "raw-output check fails on its fixture (exactly 3 findings)"
out=$(bash "$here/check-raw-output.sh" "$here/fixtures/raw-output.sh"); rc=$?
n=$(printf '%s\n' "$out" | grep -c 'output shown without mask')
if [ "$rc" -eq 1 ] && [ "$n" -eq 3 ]; then ok "fixture flagged ($n)"; else bad "fixture: rc=$rc findings=$n (want rc=1, 3)"; fi

step "no identifiers in the scripts (tests excluded: they hold fake values on purpose)"
if bash "$here/check-identifiers.sh" "$root/lib" "$root/zpp-70" "$root/zpp-73" "$root/zpp-87" "$root/zpp-88" "$root/zpp-39" "$root/zpp-91" "$root/zpp-100" "$root/zpp-41" "$root/README.md"; then ok "identifiers clean"; else bad "identifiers"; fi

step "identifier check fails on its fixture (exactly 5 findings)"
out=$(bash "$here/check-identifiers.sh" "$here/fixtures/identifiers.txt"); rc=$?
n=$(printf '%s\n' "$out" | grep -cE ':(account-id|ipv4|rds-host|email|sso-role)$')
if [ "$rc" -eq 1 ] && [ "$n" -eq 5 ]; then ok "fixture flagged ($n)"; else bad "fixture: rc=$rc findings=$n (want rc=1, 5)"; fi

step "checks refuse to run with nothing to check"
bash "$here/check-raw-output.sh" "$here/does-not-exist" > /dev/null 2>&1; rc=$?
if [ "$rc" -eq 2 ]; then ok "raw-output exits 2 on a missing path"; else bad "raw-output on a missing path exited $rc (want 2)"; fi
bash "$here/check-identifiers.sh" "$here/does-not-exist" > /dev/null 2>&1; rc=$?
if [ "$rc" -eq 2 ]; then ok "identifiers exits 2 on a missing path"; else bad "identifiers on a missing path exited $rc (want 2)"; fi

echo
[ "$fails" -eq 0 ] && { echo "run-tests: all passed"; exit 0; }
echo "run-tests: $fails check(s) failed"
exit 1
