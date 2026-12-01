# shellcheck shell=bash
# Identity and network checks that answer yes/no and never print the value
# (ZPP-74). Needs lib/mask.sh sourced first.
#
# EXPECTED_ACCOUNT_ID comes from a local file outside the repository
# ($ZPP_SESSION_DIR/local.env, never committed). It is compared, not printed.

# check_identity: prints the role name (masked) and whether the account is the
# expected one. Returns 1 if the call fails, the account differs, or no
# expected account is set.
check_identity() {
  local acct arn role
  acct=$(aws sts get-caller-identity --query Account --output text) || { echo "identity: aws sts get-caller-identity failed (SSO expired?)"; return 1; }
  arn=$(aws sts get-caller-identity --query Arn --output text) || { unset acct; return 1; }
  role=${arn#*assumed-role/}; role=${role%%/*}
  say "identity role: $role"
  unset arn
  if [ -z "${EXPECTED_ACCOUNT_ID:-}" ]; then
    unset acct
    echo "account matches expected: unknown (set EXPECTED_ACCOUNT_ID in local.env)"
    return 1
  fi
  if [ "$acct" = "$EXPECTED_ACCOUNT_ID" ]; then
    unset acct
    echo "account matches expected: yes"
  else
    unset acct
    echo "account matches expected: no"
    return 1
  fi
}

# ip_hash: first 12 hex characters of the SHA-256 of the current public IPv4.
# The IP itself is never stored or printed.
ip_hash() {
  local ip h
  ip=$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]') || return 1
  [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { unset ip; return 1; }
  h=$(printf '%s' "$ip" | sha256sum | cut -c1-12); unset ip
  printf '%s\n' "$h"
}

# check_network <hash-file>: is this the network the session started on?
check_network() {
  local now
  [ -s "$1" ] || { echo "same network as session start: unknown (no session hash yet)"; return 1; }
  now=$(ip_hash) || { echo "same network as session start: unknown (could not read public IP)"; return 1; }
  if [ "$now" = "$(cat "$1")" ]; then echo "same network as session start: yes"
  else echo "same network as session start: no"; return 1; fi
}
