#!/usr/bin/env bash
# Runs the ZPP-73 S3 and S7 SQL against a real PostgreSQL (ZPP-86) and checks
# the output with the same functions the session uses (zpp-73/checks.sh).
# The database stands in for RDS: rds_iam and rds_superuser are plain roles,
# and pharma_admin is a CREATEROLE login like the RDS master user. It proves
# the SQL logic (the SET property, ownership, re-runs, a dropped transaction,
# output format), not RDS's own login rule: the session proves that with a
# fresh password login after the schema step (ZPP-89).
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

schema_owner() { admin "SELECT coalesce((SELECT nspowner::regrole::text FROM pg_namespace WHERE nspname = 'inventory'), 'none')"; }

echo "== S3 as written (ZPP-89): one-transaction schema step"
reset_db || { echo "setup failed"; exit 2; }
if admin "$(< "$Z/sql/s3-schema.sql")" > "$T/schema" 2>&1; then ok "schema step ran"; else bad "schema step: $(head -1 "$T/schema")"; fi
if [ "$(schema_owner)" = svc_inventory_migrate ]; then ok "schema owned by svc_inventory_migrate"; else bad "schema owner: $(schema_owner)"; fi
admin "$(< "$Z/sql/s3-admin-check.sql")" > "$T/admin" 2>&1
if why=$(check_admin "$T/admin"); then ok "admin check: admin-can-set-rds_iam|f after the step"; else bad "admin check: $why"; fi
admin "$(< "$Z/sql/s3-readback.sql")" > "$T/readback" 2>&1
if why=$(check_readback "$T/readback" "$Z/sql/s3-readback.expected"); then ok "read-back equals s3-readback.expected"
else bad "read-back: $why"; sed 's/^/        /' "$T/readback"; fi

echo "== S3 re-run: users and schema steps again change nothing"
if admin "$(< "$Z/sql/s3-users.sql")" > "$T/users2" 2>&1 && admin "$(< "$Z/sql/s3-schema.sql")" > "$T/schema2" 2>&1; then ok "users and schema steps ran again without error"
else bad "re-run: $(cat "$T/users2" "$T/schema2" | head -2)"; fi
admin "$(< "$Z/sql/s3-readback.sql")" > "$T/readback2" 2>&1
if why=$(check_readback "$T/readback2" "$Z/sql/s3-readback.expected"); then ok "read-back unchanged after the re-run"; else bad "read-back after re-run: $why"; fi

echo "== negative: both Dec 14 grants must fail the admin check, for the SET reason"
for fx in s3-schema-dec14.sql:ZPP-73 s3-schema-zpp86.sql:ZPP-86; do
  reset_db || { echo "setup failed"; exit 2; }
  admin "$(< "$here/fixtures/${fx%%:*}")" > /dev/null 2>&1
  admin "$(< "$Z/sql/s3-admin-check.sql")" > "$T/admin-old" 2>&1
  why=$(check_admin "$T/admin-old"); rc=$?
  if [ "$rc" -eq 1 ] && [ "$(< "$T/admin-old")" = 'admin-can-set-rds_iam|t' ] && [[ $why == *"SET ROLE into rds_iam"* ]]; then
    ok "${fx##*:} grant rejected: the admin can SET ROLE into rds_iam"
  else bad "${fx##*:} grant: rc=$rc output=$(< "$T/admin-old") reason=$why"; fi
done
# The ZPP-86 check measured USAGE, which stays false here: why it passed in CI
# and the admin was still locked out in the ZPP-87 session.
if [ "$(admin "SELECT pg_has_role('pharma_admin', 'rds_iam', 'USAGE')")" = f ]; then ok "ZPP-86 grant: USAGE is false (why the old check missed it)"
else bad "ZPP-86 grant: USAGE not false"; fi

echo "== the schema step is one statement (one transaction) that grants, creates and revokes, in that order"
body=$(grep -v '^[[:space:]]*--' "$Z/sql/s3-schema.sql" | tr -s '[:space:]' ' ')
if [[ $body =~ ^\ ?DO\ \$\$.*GRANT\ svc_inventory_migrate\ TO\ pharma_admin.*CREATE\ SCHEMA\ inventory.*REVOKE\ svc_inventory_migrate\ FROM\ pharma_admin.*END\ \$\$\;\ ?$ ]] \
  && [ "$(grep -o ';' <<< "${body##*END \$\$}" | wc -l)" -eq 1 ] && [ "$(grep -o '\$\$' <<< "$body" | wc -l)" -eq 2 ]; then
  ok "s3-schema.sql is a single DO block: GRANT, CREATE SCHEMA, REVOKE"
else bad "s3-schema.sql is not a single DO block with GRANT, CREATE SCHEMA, REVOKE in order"; fi

echo "== a connection dropped inside the schema transaction commits nothing"
reset_db || { echo "setup failed"; exit 2; }
"${PS[@]}" -X -q -v ON_ERROR_STOP=1 -U pharma_admin -d pharmadb > "$T/drop" 2>&1 <<'SQL' &
BEGIN;
GRANT svc_inventory_migrate TO pharma_admin WITH INHERIT FALSE, SET TRUE;
CREATE SCHEMA inventory AUTHORIZATION svc_inventory_migrate;
SELECT pg_sleep(30);
COMMIT;
SQL
bg=$!
pid=""
for _ in $(seq 1 40); do
  pid=$(super "SELECT pid FROM pg_stat_activity WHERE usename = 'pharma_admin' AND query LIKE 'SELECT pg_sleep%'" pharmadb)
  [ -n "$pid" ] && break
  sleep 0.25
done
if [ -n "$pid" ] && [ "$(super "SELECT pg_terminate_backend($pid)")" = t ]; then
  wait "$bg" 2> /dev/null; bg=""
  if [ "$(schema_owner)" = none ] && [ "$(admin "SELECT pg_has_role('pharma_admin', 'rds_iam', 'SET')")" = f ]; then
    ok "connection killed mid-transaction: no schema, no grant left"
  else bad "after the dropped connection: schema=$(schema_owner) set=$(admin "SELECT pg_has_role('pharma_admin', 'rds_iam', 'SET')")"; fi
else bad "could not find and end the transaction's connection"; fi
[ -n "$bg" ] && { kill "$bg" 2> /dev/null; wait "$bg" 2> /dev/null; bg=""; }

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
