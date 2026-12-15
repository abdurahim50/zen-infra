#!/usr/bin/env bash
# Tests for zpp-73/checks.sh (ZPP-86). Each check must pass its good input and
# fail each bad input for the stated reason; a check that passes everything
# fails this test. Every value in the fixtures is fake (AWS documentation
# account, RFC 5737 addresses).
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../zpp-73/checks.sh
. "$here/../zpp-73/checks.sh"
# CHECKS_NOOP=1 replaces every check with one that accepts everything:
# run-tests.sh asserts this test then fails, so it can detect a broken check.
if [ "${CHECKS_NOOP:-}" = 1 ]; then
  for fn in check_admin check_revoke check_readback check_sessions scan_unmasked; do eval "$fn() { return 0; }"; done
fi
F="$here/fixtures/checks"
T=$(mktemp -d) || exit 2
trap 'rm -rf "$T"' EXIT
fails=0; n=0
pass_case() {  # pass_case <name> <function> <args...>
  local name=$1; shift; n=$((n + 1))
  if out=$("$@"); then echo "PASS  $name"; else echo "FAIL  $name: rejected ($out)"; fails=$((fails + 1)); fi
}
fail_case() {  # fail_case <name> <reason substring> <function> <args...>
  local name=$1 why=$2; shift 2; n=$((n + 1))
  if out=$("$@"); then echo "FAIL  $name: accepted"; fails=$((fails + 1))
  elif [[ $out != *"$why"* ]]; then echo "FAIL  $name: wrong reason ($out)"; fails=$((fails + 1))
  else echo "PASS  $name (rejected: $why)"; fi
}
put() { printf '%s\n' "$2" > "$T/$1"; }

echo "== check_admin"
put a-ok 'admin-can-set-rds_iam|f';  pass_case "admin cannot SET ROLE into rds_iam" check_admin "$T/a-ok"
put a-bad 'admin-can-set-rds_iam|t'; fail_case "admin can SET ROLE into rds_iam (both Dec 14 lockouts)" "SET ROLE into rds_iam" check_admin "$T/a-bad"
put a-old 'admin-inherits-rds_iam|f'; fail_case "old ZPP-86 output (USAGE) is not accepted" "unexpected" check_admin "$T/a-old"
put a-err 'psql: error: FATAL'; fail_case "admin check errored" "unexpected" check_admin "$T/a-err"

echo "== check_revoke"
put r-ok 'REVOKE ROLE'; pass_case "revoke applied" check_revoke "$T/r-ok"
printf '%s\n' 'WARNING:  role "pharma_admin" has not been granted membership in role "svc_inventory_migrate" by role "pharma_admin"' 'REVOKE ROLE' > "$T/r-warn"
fail_case "revoke matched no grant" "WARNING" check_revoke "$T/r-warn"
put r-none ''; fail_case "revoke produced nothing" "no REVOKE ROLE" check_revoke "$T/r-none"

echo "== check_readback"
E="$here/../zpp-73/sql/s3-readback.expected"
cp "$E" "$T/rb-ok"; pass_case "read-back as expected" check_readback "$T/rb-ok" "$E"
sed 's/^admin-inherits-owner|f$/admin-inherits-owner|t/' "$E" > "$T/rb-bad"
fail_case "admin inherits the owner role" "differs" check_readback "$T/rb-bad" "$E"

echo "== check_sessions (booleans joined to text render as true/false)"
put s-ok 'svc_inventory|true|5'; pass_case "5 TLS sessions" check_sessions "$T/s-ok"
printf '%s\n' 'svc_inventory|false|1' 'svc_inventory|true|4' > "$T/s-notls"
fail_case "one session without TLS" "without TLS" check_sessions "$T/s-notls"
put s-many 'svc_inventory|true|6'; fail_case "more sessions than the pool allows" "1 to 5" check_sessions "$T/s-many"
put s-tf 'svc_inventory|t|5'; fail_case "t/f form (never produced by the query)" "1 to 5" check_sessions "$T/s-tf"
put s-none ''; fail_case "no sessions" "1 to 5" check_sessions "$T/s-none"

echo "== scan_unmasked"
pass_case "masked evidence from Dec 14 is clean (registry text, label keys, placeholders)" scan_unmasked "$F/masked-clean"
n=$((n + 1))
out=$(scan_unmasked "$F/masked-leaky" 203.0.113.7); rc=$?
want=$'01-account.txt:account-id\n02-rds.txt:rds-host\n03-eks.txt:eks-host\n04-ip.txt:ipv4\n04-ip.txt:session-ip'
if [ "$rc" -eq 1 ] && [ "$out" = "$want" ]; then echo "PASS  raw values found: exactly 5, each with its type"
else echo "FAIL  raw values: rc=$rc, findings:"; printf '%s\n' "$out" | sed 's/^/        /'; fails=$((fails + 1)); fi
n=$((n + 1))
if grep -qF -e 123456789012 -e 203.0.113.7 <<< "$out"; then echo "FAIL  scan printed a value"; fails=$((fails + 1))
else echo "PASS  scan prints file and type only, never the value"; fi

echo
[ "$fails" -eq 0 ] && { echo "test-checks: $n/$n passed"; exit 0; }
echo "test-checks: $fails of $n failed"
exit 1
