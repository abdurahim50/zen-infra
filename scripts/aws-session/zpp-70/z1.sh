# shellcheck shell=sh
# Z1 (ZPP-60): run inside the probe pod as svc_inventory over IAM.
PGPASSWORD="$(cat /shared/token)"; export PGPASSWORD
CONN="host=$PGHOST port=5432 dbname=pharmadb user=$PGUSER sslmode=verify-full sslrootcert=/certs/global-bundle.pem"
run() {
  out=$(psql "$CONN" -v VERBOSITY=verbose -v ON_ERROR_STOP=1 -Atc "$2" 2>&1); rc=$?
  code=$(printf '%s\n' "$out" | sed -n 's/^ERROR:  \([0-9A-Z]\{5\}\):.*/\1/p' | head -1)
  echo "$1 rc=$rc sqlstate=${code:-none}"
}
run Z1a "SELECT count(*) FROM inventory.item"
run Z1b "INSERT INTO inventory.item (sku, name, item_type, unit_of_measure, quantity) VALUES ('ZPP70-1', 'Proof item', 'FINISHED_GOOD', 'UNIT', 1)"
run Z1c "ALTER TABLE inventory.item ADD COLUMN injected integer"
run Z1d "CREATE TABLE inventory.injected (id integer)"
run Z1e "DELETE FROM inventory.stock_adjustment"
run Z1f "DROP TABLE inventory.stock_adjustment"
