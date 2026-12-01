#!/usr/bin/env bash
# S5 (Z1, ZPP-60): migration role owns the schema; runtime user refused DDL.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S4_DONE:-}" ] || stop "run S4 first"
need_cluster
M="$P/migrations"
(cd "$M" && sha256sum -c --quiet SHA256SUMS) || stop "migration checksums do not match"
pass "V1 to V3 match the checksums saved from backend ab693bb"
if admin_sql "CREATE ROLE svc_inventory_migrate NOLOGIN;
              GRANT svc_inventory_migrate TO pharma_admin;
              CREATE SCHEMA inventory AUTHORIZATION svc_inventory_migrate;" > "$EV/05b-migrate-role.txt" 2>&1; then
  save Z1_PATH set-role
  admin_sql "SET ROLE svc_inventory_migrate; SET search_path = inventory;
             $(cat "$M/V1__create_inventory_tables.sql" "$M/V2__add_item_classification.sql" "$M/V3__runtime_user_grants.sql")" \
    > "$EV/05b-migrations.txt" 2>&1 || { show "$EV/05b-migrations.txt"; stop "migrations as svc_inventory_migrate failed"; }
else
  show "$EV/05b-migrate-role.txt"
  echo "Self-grant refused: using the recorded fallback (DDL as pharma_admin, then ALTER ... OWNER)."
  save Z1_PATH fallback-alter-owner
  admin_sql "CREATE ROLE svc_inventory_migrate NOLOGIN;" > /dev/null 2>&1   # may already exist
  admin_sql "CREATE SCHEMA inventory; SET search_path = inventory;
             $(cat "$M/V1__create_inventory_tables.sql" "$M/V2__add_item_classification.sql" "$M/V3__runtime_user_grants.sql")
             ALTER TABLE inventory.item OWNER TO svc_inventory_migrate;
             ALTER TABLE inventory.stock_adjustment OWNER TO svc_inventory_migrate;
             ALTER FUNCTION inventory.reject_stock_adjustment_change() OWNER TO svc_inventory_migrate;
             ALTER SCHEMA inventory OWNER TO svc_inventory_migrate;" > "$EV/05b-migrations.txt" 2>&1 \
    || { show "$EV/05b-migrations.txt"; stop "fallback failed"; }
fi
admin_sql "SELECT tablename, tableowner FROM pg_tables WHERE schemaname = 'inventory' ORDER BY 1;" > "$EV/05b-owners.txt" 2>&1 || stop "owner query"
show "$EV/05b-owners.txt"
[ "$(tr '\n' ' ' < "$EV/05b-owners.txt")" = "item|svc_inventory_migrate stock_adjustment|svc_inventory_migrate " ] || stop "Z1: tables not owned by svc_inventory_migrate"
pass "both tables owned by svc_inventory_migrate (path: $Z1_PATH)"

probe z1-privs inventory svc_inventory privs > /dev/null || stop "probe z1"
[ "$(wait_done z1-privs 180)" = Succeeded ] || { kubectl -n inventory logs z1-privs --all-containers 2>&1 | mask; stop "Z1 pod did not succeed"; }
kubectl -n inventory logs z1-privs -c psql > "$EV/05b-z1.txt" 2>&1
show "$EV/05b-z1.txt"
expected="Z1a rc=0 sqlstate=none
Z1b rc=0 sqlstate=none
Z1c rc=1 sqlstate=42501
Z1d rc=1 sqlstate=42501
Z1e rc=1 sqlstate=42501
Z1f rc=1 sqlstate=42501"
[ "$(grep '^Z1' "$EV/05b-z1.txt")" = "$expected" ] || stop "Z1: runtime privileges differ from ZPP-60 (this is a finding, record it)"
pass "Z1: SELECT and INSERT work; ALTER, CREATE, DELETE, DROP refused with 42501"
save S5_DONE "$(now)"
echo "Next: bash S6a-baseline.sh"
elapsed
