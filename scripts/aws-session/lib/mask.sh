# shellcheck shell=bash
# Masking for anything a session script shows on screen (ZPP-74, Sprint 5 retro F1).
#
# Rule: a session script never prints an AWS account ID, an IP address, a
# database or cluster host, or an email. Evidence files on disk keep the raw
# values (they stay outside the repository); every display goes through
# `show` (a masked cat), `say` (a masked echo) or `| mask`.
# tests/test-mask.sh proves each pattern is removed and that the test fails
# against a mask that does nothing.

# mask: stdin -> stdout. Order matters: hosts and emails before the bare
# number and IP rules, so a host is replaced as one token.
mask() {
  sed -E \
    -e 's/[A-Za-z0-9.-]*\.rds\.amazonaws\.com/<RDS_HOST>/g' \
    -e 's/[A-Za-z0-9.-]*\.eks\.amazonaws\.com/<EKS_HOST>/g' \
    -e 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/<EMAIL>/g' \
    -e 's/[0-9]{12}/<ACCOUNT_ID>/g' \
    -e 's/ip-[0-9]{1,3}-[0-9]{1,3}-[0-9]{1,3}-[0-9]{1,3}/ip-<IP>/g' \
    -e 's/([0-9]{1,3}\.){3}[0-9]{1,3}/<IP>/g'
}

# show <file>: masked cat. A missing file is reported, not ignored.
show() {
  [ -f "$1" ] || { echo "(missing: $(basename "$1"))"; return 1; }
  mask < "$1"
}

# say <text...>: masked echo.
say() { printf '%s\n' "$*" | mask; }
