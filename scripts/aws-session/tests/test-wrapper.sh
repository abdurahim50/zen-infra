#!/usr/bin/env bash
# Negative test for the second masking layer in zpp-70/lib.sh (ZPP-74, retro F2):
# a stage that prints identifiers on stdout AND stderr shows none of them, and
# its exit code is kept. Then the same stage with the wrapper bypassed must
# show the raw values; if not, this test cannot detect a broken wrapper.
# Sample values are fake (AWS documentation account, RFC 5737 IP).
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
lib="$(cd "$here/../zpp-70" && pwd)/lib.sh"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/Sfake.sh" <<EOF
#!/usr/bin/env bash
. "$lib"
echo "caller: arn:aws:sts::123456789012:assumed-role/zen-pharma-dev-inventory-pod/x"
echo "An error occurred (AccessDenied) for arn:aws:iam::123456789012:role/r from 203.0.113.9" >&2
exit 3
EOF
raw='123456789012|203\.0\.113\.9'

echo "== wrapped: stdout and stderr masked, exit code kept"
out=$(ZPP_SESSION_DIR="$tmp/session" bash "$tmp/Sfake.sh" 2>&1); rc=$?
if printf '%s\n' "$out" | grep -qE "$raw"; then echo "FAIL: a raw value got through the wrapper"; exit 1; fi
[ "$rc" -eq 3 ] || { echo "FAIL: exit code $rc, want 3"; exit 1; }
printf '%s\n' "$out" | grep -q '<ACCOUNT_ID>' || { echo "FAIL: no placeholder in the output"; exit 1; }
echo "PASS  nothing raw on stdout or stderr; exit code 3 kept"

echo "== bypassed: the raw values must appear (proves the test can fail)"
out=$(ZPP_MASKED=1 ZPP_SESSION_DIR="$tmp/session" bash "$tmp/Sfake.sh" 2>&1)
printf '%s\n' "$out" | grep -qE "$raw" || { echo "FAIL: raw values missing even without the wrapper; the test cannot detect a broken wrapper"; exit 1; }
echo "PASS  without the wrapper the raw values show"
echo "test-wrapper: all passed"
