# shellcheck shell=sh
# Runs inside a probe pod as svc_inventory over IAM (ZPP-73/77): the runtime
# user may read and insert, never change the schema or delete stock history.
# ZPP-102: copied from zpp-73 so S7 can run twice. R2's insert skips an
# existing session item instead of failing with 23505 (duplicate key);
# PostgreSQL checks the INSERT privilege before it looks for a conflict, so a
# user without INSERT still gets 42501 (tests/test-sql.sh proves both).
PGPASSWORD="$(cat /shared/token)"; export PGPASSWORD
CONN="host=$PGHOST port=5432 dbname=pharmadb user=$PGUSER sslmode=verify-full sslrootcert=/certs/global-bundle.pem"
run() {
  out=$(psql "$CONN" -v VERBOSITY=verbose -v ON_ERROR_STOP=1 -Atc "$2" 2>&1); rc=$?
  code=$(printf '%s\n' "$out" | sed -n 's/^ERROR:  \([0-9A-Z]\{5\}\):.*/\1/p' | head -1)
  echo "$1 rc=$rc sqlstate=${code:-none}"
}
run R1 "SELECT count(*) FROM inventory.item"
run R2 "INSERT INTO inventory.item (sku, name, item_type, unit_of_measure, status, quantity) VALUES ('ZPP73-1', 'Session item', 'FINISHED_GOOD', 'UNIT', 'ACTIVE', 10) ON CONFLICT (sku) DO NOTHING"
run R3 "ALTER TABLE inventory.item ADD COLUMN injected integer"
run R4 "CREATE TABLE inventory.injected (id integer)"
run R5 "DELETE FROM inventory.stock_adjustment"
run R6 "DROP TABLE inventory.stock_adjustment"
