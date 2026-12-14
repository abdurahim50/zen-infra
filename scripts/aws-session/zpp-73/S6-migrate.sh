#!/usr/bin/env bash
# S6: the migration Job, alone. The Deployment must not exist until the Job
# has completed. Flyway runs as svc_inventory_migrate with an IAM token.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S5_DONE:-}" ] || stop "run S5 first"
need_cluster
kubectl apply -k "$P/deploy" -l zen-pharma.io/phase=migrate > "$EV/06-apply.txt" 2>&1 || { show "$EV/06-apply.txt"; stop "apply migrate"; }
[ -z "$(kubectl -n inventory get deploy -o name 2>/dev/null)" ] || stop "a Deployment exists before the Job completed"
pass "Job created; no Deployment yet"
if ! kubectl -n inventory wait job/inventory-migrate --for=condition=complete --timeout=300s > /dev/null 2>&1; then
  kubectl -n inventory logs job/inventory-migrate --tail=40 > "$EV/06-job.log" 2>&1; show "$EV/06-job.log"
  kubectl -n inventory get events --sort-by=.lastTimestamp > "$EV/06-events.txt" 2>&1; show "$EV/06-events.txt" | tail -8
  stop "migration Job did not complete"
fi
kubectl -n inventory logs job/inventory-migrate > "$EV/06-job.log" 2>&1
grep -qE 'Successfully applied [0-9]+ migrations?' "$EV/06-job.log" || { grep -iE 'flyway|migrat' "$EV/06-job.log" | tail -5 | mask; stop "no Flyway success line in the Job log"; }
grep -oE 'Successfully applied [0-9]+ migrations?[^,]*(, now at version v?[0-9.]+)?' "$EV/06-job.log" | head -1 | mask
pass "migration Job completed"
admin_sql "SELECT tablename || '|' || tableowner FROM pg_tables WHERE schemaname = 'inventory' ORDER BY 1;" > "$EV/06-owners.txt" 2>&1 || stop "owner query"
show "$EV/06-owners.txt"
[ "$(cut -d'|' -f2 "$EV/06-owners.txt" | sort -u)" = svc_inventory_migrate ] || stop "not every table is owned by svc_inventory_migrate"
grep -q '^flyway_schema_history|' "$EV/06-owners.txt" || stop "no Flyway history table"
pass "every inventory table, including flyway_schema_history, owned by svc_inventory_migrate"
save S6_DONE "$(now)"
echo "Next: bash S7-run.sh"
elapsed
