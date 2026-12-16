#!/usr/bin/env bash
# S6: inventory-dev under Argo CD, rendered by Argo CD's own Helm from
# charts/zen-service with envs/dev/inventory.yaml (ZPP-88). Synced and Healthy; the migration Job (Sync
# hook, wave -1) completed before the Deployment was created; Flyway applied
# the migrations as svc_inventory_migrate, which owns every table.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S5_DONE:-}" ] || stop "run S5 first"
need_cluster
# shellcheck source=/dev/null
. "$P/image.env" || stop "$P/image.env missing"
ok=no; for _ in $(seq 1 120); do [ "$(app inventory-dev '{.status.sync.status}/{.status.health.status}')" = Synced/Healthy ] && { ok=yes; break; }; sleep 5; done
if [ "$ok" != yes ]; then
  { app inventory-dev '{range .status.conditions[*]}{.type}: {.message}{"\n"}{end}'; app inventory-dev '{.status.operationState.message}{"\n"}'; } > "$EV/06-app.txt"
  show "$EV/06-app.txt" | cut -c1-220
  kubectl -n inventory logs job/inventory-migrate --tail=30 > "$EV/06-job.log" 2>&1; show "$EV/06-job.log" | tail -10
  stop "inventory-dev not Synced/Healthy in 10 minutes"
fi
pass "inventory-dev Synced and Healthy"
src=$(app inventory-dev '{.status.sourceType},{.spec.source.path},{.spec.source.helm.valueFiles[0]}')
[ "$src" = "Helm,charts/zen-service,../../envs/dev/inventory.yaml" ] || stop "inventory-dev is not rendered by Helm from the chart ($src)"
pass "inventory-dev rendered by Argo CD's Helm from the chart with envs/dev/inventory.yaml"
for o in job/inventory-migrate deploy/inventory; do
  img=$(kubectl -n inventory get "$o" -o jsonpath='{.spec.template.spec.containers[0].image}')
  [[ $img == */zen-pharma/inventory-service@"$INVENTORY_DIGEST" ]] || stop "$o does not run inventory-service@${INVENTORY_DIGEST:7:12}"
done
pass "Job and Deployment run inventory-service@${INVENTORY_DIGEST:7:12}, as pinned in zen-gitops"
done_at=$(kubectl -n inventory get job inventory-migrate -o jsonpath='{.status.completionTime}')
dep_at=$(kubectl -n inventory get deploy inventory -o jsonpath='{.metadata.creationTimestamp}')
{ [ -n "$done_at" ] && [ -n "$dep_at" ] && { [[ $done_at < $dep_at ]] || [ "$done_at" = "$dep_at" ]; }; } \
  || stop "the migration Job ($done_at) did not complete before the Deployment was created ($dep_at)"
pass "migration Job completed ($done_at) before the Deployment was created ($dep_at)"
kubectl -n inventory logs job/inventory-migrate > "$EV/06-job.log" 2>&1
grep -qE 'Successfully applied [0-9]+ migrations?|Schema "inventory" is up to date' "$EV/06-job.log" || { grep -iE 'flyway|migrat' "$EV/06-job.log" | tail -5 | mask; stop "no Flyway success line in the Job log"; }
grep -oE 'Successfully applied [0-9]+ migrations?[^,]*(, now at version v?[0-9.]+)?|Schema "inventory" is up to date[^.]*' "$EV/06-job.log" | head -1 | mask
admin_sql "SELECT tablename || '|' || tableowner FROM pg_tables WHERE schemaname = 'inventory' ORDER BY 1;" > "$EV/06-owners.txt" 2>&1 || stop "owner query"
show "$EV/06-owners.txt"
[ "$(cut -d'|' -f2 "$EV/06-owners.txt" | sort -u)" = svc_inventory_migrate ] || stop "not every table is owned by svc_inventory_migrate"
grep -q '^flyway_schema_history|' "$EV/06-owners.txt" || stop "no Flyway history table"
pass "every inventory table, including flyway_schema_history, owned by svc_inventory_migrate"
echo "== the NetworkPolicies are Argo CD's (ZPP-39)"
for np in default-deny-all allow-dns allow-database allow-pod-identity; do
  [ -n "$(kubectl -n inventory get networkpolicy "$np" -o jsonpath='{.metadata.annotations.argocd\.argoproj\.io/tracking-id}{.metadata.labels.argocd\.argoproj\.io/instance}' 2> /dev/null)" ] \
    || stop "NetworkPolicy $np is not tracked by Argo CD"
done
kubectl -n inventory get networkpolicy -o yaml > "$EV/06-networkpolicies.yaml" 2>&1 || stop "read NetworkPolicies"
# Evidence only: the VPC CNI keeps what it enforces in PolicyEndpoint objects.
# S7's traffic tests are the proof; this records how EKS saw the policies.
kubectl -n inventory get policyendpoints -o yaml > "$EV/06-policyendpoints.yaml" 2>&1 \
  || echo "note: PolicyEndpoints not readable (recorded in 06-policyendpoints.yaml)"
pass "the four chart NetworkPolicies are tracked by Argo CD (evidence: 06-networkpolicies.yaml, 06-policyendpoints.yaml)"
save S6_DONE "$(now)"
echo "Next: bash S7-run.sh"
elapsed
