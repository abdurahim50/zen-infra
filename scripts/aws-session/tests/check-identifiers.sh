#!/usr/bin/env bash
# Fails if a file holds something shaped like an identifier: a 12-digit
# account ID, an IPv4 address, an RDS host, an email or an SSO role suffix (ZPP-74).
# Prints file:line:type only, never the value.
# Usage: check-identifiers.sh <file-or-dir>...   Exit: 0 clean, 1 findings, 2 usage or error.
set -uo pipefail
[ "$#" -gt 0 ] || { echo "usage: $0 <file-or-dir>..."; exit 2; }
mapfile -t files < <(find "$@" -type f | sort)
[ "${#files[@]}" -gt 0 ] || { echo "no files under: $*"; exit 2; }
found=0
check() {  # $1 type, $2 regex
  local f n rc
  for f in "${files[@]}"; do
    out=$(grep -nE "$2" "$f" | cut -d: -f1); rc=${PIPESTATUS[0]}
    [ "$rc" -le 1 ] || { echo "grep failed on $f"; exit 2; }
    for n in $out; do echo "$f:$n:$1"; found=$((found + 1)); done
  done
}
check account-id '(^|[^0-9])[0-9]{12}([^0-9]|$)'
check ipv4       '(^|[^0-9.])([0-9]{1,3}\.){3}[0-9]{1,3}([^0-9.]|$)'
check rds-host   '[A-Za-z0-9-]+\.[A-Za-z0-9-]+\.[a-z0-9-]+\.rds\.amazonaws\.com'
check email      '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}'
check sso-role   'AWSReservedSSO_[A-Za-z0-9+=,.@-]+_[0-9a-f]{16}'
[ "$found" -eq 0 ] && { echo "check-identifiers: ${#files[@]} files, no identifiers"; exit 0; }
echo "check-identifiers: $found finding(s) (values not shown)"
exit 1
