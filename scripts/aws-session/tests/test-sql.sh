#!/usr/bin/env bash
# Runs the ZPP-73 S3 and S7 SQL against a real PostgreSQL (ZPP-86) and checks
# the output with the same functions the session uses (zpp-73/checks.sh).
# The database stands in for RDS: rds_iam and rds_superuser are plain roles,
# and pharma_admin is a CREATEROLE login like the RDS master user. It proves
# the SQL logic (inheritance, ownership, output format), not RDS's PAM login;
# the session checks that with a real password login after the schema step.
#
# Usage: PSQL="<command that runs psql as a superuser>" test-sql.sh
#   CI:    PSQL="docker exec -i <container> psql"
#   local: PSQL="psql -h /tmp/pg -p 5499"
# Destroys and recreates the pharmadb database and the roles it uses: never
# point it at a database that matters.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
Z="$here/../zpp-73"
# shellcheck source=../zpp-73/checks.sh
. "$Z/checks.sh"
[ -n "${PSQL:-}" ] || { echo "usage: PSQL='<psql command>' $0"; exit 2; }
read -ra PS <<< "$PSQL"
T=$(mktemp -d) || exit 2
bg=""
trap '[ -n "$bg" ] && kill "$bg" 2> /dev/null; rm -rf "$T"' EXIT
fails=0; n=0
ok()  { n=$((n + 1)); echo "PASS  $*"; }
bad() { n=$((n + 1)); echo "FAIL  $*"; fails=$((fails + 1)); }

super() { "${PS[@]}" -X -At -v ON_ERROR_STOP=1 -U postgres -d "${2:-postgres}" -c "$1" < /dev/null; }
admin() { "${PS[@]}" -X -At -v ON_ERROR_STOP=1 -U pharma_admin -d pharmadb -c "$1" < /dev/null; }

reset_db() {
  super "DROP DATABASE IF EXISTS pharmadb WITH (FORCE)" > /dev/null || return 1
  local r
  for r in svc_inventory svc_inventory_migrate pharma_admin rds_iam rds_superuser; do
    super "DROP ROLE IF EXISTS $r" > /dev/null || return 1
  done
  super "CREATE ROLE rds_iam; CREATE ROLE rds_superuser; GRANT pg_monitor TO rds_superuser;
         CREATE ROLE pharma_admin LOGIN CREATEROLE; GRANT rds_superuser TO pharma_admin;
         GRANT rds_iam TO pharma_admin WITH ADMIN OPTION, INHERIT FALSE, SET FALSE;" > /dev/null || return 1
  super "CREATE DATABASE pharmadb OWNER pharma_admin" > /dev/null || return 1
  admin "$(< "$Z/sql/s3-users.sql")" > /dev/null
}

v=$(super "SHOW server_version_num") || { echo "cannot connect as postgres"; exit 2; }
[ "$v" -ge 160000 ] || { echo "PostgreSQL 16 or later required (server $v)"; exit 2; }
echo "server_version_num $v"

echo "== S3 as written: the admin never inherits rds_iam"
reset_db || { echo "setup failed"; exit 2; }
if admin "$(< "$Z/sql/s3-schema.sql")" > "$T/schema" 2>&1; then ok "schema step ran"; else bad "schema step: $(head -1 "$T/schema")"; fi
admin "$(< "$Z/sql/s3-admin-check.sql")" > "$T/admin" 2>&1
if why=$(check_admin "$T/admin"); then ok "admin check: admin-inherits-rds_iam|f while the grant exists"; else bad "admin check: $why"; fi
admin "$(< "$Z/sql/s3-revoke.sql")" > "$T/revoke" 2>&1
if why=$(check_revoke "$T/revoke"); then ok "revoke applied (no WARNING)"; else bad "revoke: $why"; fi
admin "$(< "$Z/sql/s3-readback.sql")" > "$T/readback" 2>&1
if why=$(check_readback "$T/readback" "$Z/sql/s3-readback.expected"); then ok "read-back equals s3-readback.expected"
else bad "read-back: $why"; sed 's/^/        /' "$T/readback"; fi

echo "== negative: the Dec 14 schema step must fail the admin check, for the inheritance reason"
reset_db || { echo "setup failed"; exit 2; }
admin "$(< "$here/fixtures/s3-schema-dec14.sql")" > /dev/null 2>&1
admin "$(< "$Z/sql/s3-admin-check.sql")" > "$T/admin-old" 2>&1
why=$(check_admin "$T/admin-old"); rc=$?
if [ "$rc" -eq 1 ] && [ "$(< "$T/admin-old")" = 'admin-inherits-rds_iam|t' ] && [[ $why == *"inherits rds_iam"* ]]; then
  ok "Dec 14 SQL rejected: the admin inherits rds_iam"
else bad "Dec 14 SQL: rc=$rc output=$(< "$T/admin-old") reason=$why"; fi
admin "SELECT 'member', pg_has_role('pharma_admin', 'svc_inventory_migrate', 'MEMBER')" > "$T/member" 2>&1
admin "$(< "$Z/sql/s3-revoke.sql")" > /dev/null 2>&1
admin "SELECT 'member', pg_has_role('pharma_admin', 'svc_inventory_migrate', 'MEMBER')" > "$T/member-after" 2>&1
if [ "$(< "$T/member-after")" = 'member|t' ]; then ok "MEMBER stays true after the revoke (why the read-back uses USAGE and SET)"
else bad "MEMBER after revoke: $(< "$T/member-after")"; fi

echo "== S7 sessions query: real output format"
reset_db || { echo "setup failed"; exit 2; }
"${PS[@]}" -X -U svc_inventory -d pharmadb -c "SELECT pg_sleep(20)" > /dev/null 2>&1 < /dev/null &
bg=$!
for _ in $(seq 1 20); do
  admin "$(< "$Z/sql/s7-sessions.sql")" > "$T/sessions" 2>&1
  grep -q '^svc_inventory|' "$T/sessions" && break
  sleep 0.5
done
if [ "$(< "$T/sessions")" = 'svc_inventory|false|1' ]; then ok "query renders the boolean as false (not f)"
else bad "sessions output: $(< "$T/sessions")"; fi
why=$(check_sessions "$T/sessions"); rc=$?
if [ "$rc" -eq 1 ] && [[ $why == *"without TLS"* ]]; then ok "a session without TLS is rejected for that reason"
else bad "check_sessions on a non-TLS session: rc=$rc reason=$why"; fi
kill "$bg" 2> /dev/null; wait "$bg" 2> /dev/null; bg=""

super "DROP DATABASE IF EXISTS pharmadb WITH (FORCE)" > /dev/null
echo
[ "$fails" -eq 0 ] && { echo "test-sql: $n/$n passed"; exit 0; }
echo "test-sql: $fails of $n failed"
exit 1
