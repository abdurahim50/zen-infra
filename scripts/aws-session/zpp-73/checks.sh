# shellcheck shell=bash
# Checks for ZPP-73 session output (ZPP-86). Pure functions: no AWS, no
# cluster, no output on success. On failure each prints one line saying why
# and returns 1. Sourced by lib.sh and by tests/test-checks.sh and
# tests/test-sql.sh, so the session and its tests use the same code.

# check_admin <file>: output of sql/s3-admin-check.sql (ZPP-89: SET, not
# USAGE; see that file).
check_admin() {
  local got
  got=$(< "$1")
  [ "$got" = "admin-can-set-rds_iam|f" ] && return 0
  if [ "$got" = "admin-can-set-rds_iam|t" ]; then
    echo "the admin can SET ROLE into rds_iam: on RDS its password login is refused"
  else
    echo "unexpected admin check output"
  fi
  return 1
}

# check_revoke <file>: output of sql/s3-revoke.sql (recovery only). PostgreSQL only warns
# when a REVOKE matches no grant, so a WARNING means nothing was revoked.
check_revoke() {
  grep -q 'REVOKE ROLE' "$1" || { echo "no REVOKE ROLE in the output"; return 1; }
  if grep -q 'WARNING' "$1"; then echo "the revoke matched no grant (WARNING)"; return 1; fi
}

# check_readback <file> <expected file>: output of sql/s3-readback.sql.
check_readback() {
  local got want
  got=$(tr '\n' ' ' < "$1"); want=$(tr '\n' ' ' < "$2")
  [ "$got" = "$want" ] || { echo "read-back differs from $(basename "$2")"; return 1; }
}

# check_sessions <file>: output of sql/s7-sessions.sql. Booleans joined to
# text render as true/false. Pass: svc_inventory has 1 to 5 sessions, all TLS.
check_sessions() {
  if grep -qE '\|false\|' "$1"; then echo "a service session without TLS"; return 1; fi
  grep -qE '^svc_inventory\|true\|[1-5]$' "$1" || { echo "expected 1 to 5 svc_inventory sessions over TLS"; return 1; }
}

# scan_unmasked <dir> [ip]: masked evidence must hold no raw identifier.
# Prints file:type per finding (never the value) and returns 1 if any.
# Masked text (<ACCOUNT_ID>, <REGISTRY>, <EKS_HOST>), AWS label keys and
# service principals such as eks.amazonaws.com/nodegroup are not findings.
scan_unmasked() {
  local dir=$1 ip=${2:-} f p n=0
  local -a pat=(
    'account-id:(^|[^0-9])[0-9]{12}([^0-9]|$)'
    'rds-host:[A-Za-z0-9-]+\.[A-Za-z0-9-]+\.[a-z0-9-]+\.rds\.amazonaws\.com'
    'eks-host:[A-Za-z0-9]+\.[a-z0-9]+\.[a-z0-9-]+\.eks\.amazonaws\.com'
    'ipv4:(^|[^0-9.])([0-9]{1,3}\.){3}[0-9]{1,3}([^0-9.]|$)'
  )
  for f in "$dir"/*; do
    [ -f "$f" ] || continue
    for p in "${pat[@]}"; do
      if grep -qE "${p#*:}" "$f"; then echo "$(basename "$f"):${p%%:*}"; n=$((n + 1)); fi
    done
    if [ -n "$ip" ] && grep -qF "$ip" "$f"; then echo "$(basename "$f"):session-ip"; n=$((n + 1)); fi
  done
  [ "$n" -eq 0 ]
}
