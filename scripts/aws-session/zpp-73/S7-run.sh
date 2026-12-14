#!/usr/bin/env bash
# S7: the Deployment; hardening as admitted; runtime privileges; smoke test
# through the Service; IAM sessions over TLS seen from the database; Pod
# Security refuses a privileged pod.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S6_DONE:-}" ] || stop "run S6 first"
need_cluster
kubectl apply -k "$P/deploy" > "$EV/07-apply.txt" 2>&1 || { show "$EV/07-apply.txt"; stop "apply"; }
if ! kubectl -n inventory rollout status deploy/inventory --timeout=300s > /dev/null 2>&1; then
  kubectl -n inventory logs deploy/inventory --tail=40 > "$EV/07-app.log" 2>&1; show "$EV/07-app.log"
  stop "deployment not ready"
fi
pass "deployment ready (startup, liveness, readiness)"
spec=$(kubectl -n inventory get deploy/inventory -o jsonpath='{.spec.template.spec.securityContext.runAsUser},{.spec.template.spec.containers[0].securityContext.readOnlyRootFilesystem},{.spec.template.spec.containers[0].securityContext.allowPrivilegeEscalation},{.spec.template.spec.serviceAccountName}')
[ "$spec" = "65532,true,false,inventory" ] || stop "hardening differs: $spec"
pod=$(kubectl -n inventory get pod -l app.kubernetes.io/name=inventory -o jsonpath='{.items[0].metadata.name}')
[ -z "$(kubectl -n inventory get pod "$pod" -o jsonpath='{.spec.containers[0].volumeMounts[?(@.mountPath=="/var/run/secrets/kubernetes.io/serviceaccount")].name}')" ] || stop "an API token is mounted"
pass "uid 65532, read-only root, no escalation, SA inventory, no API token"

echo "== runtime privileges (svc_inventory over IAM)"
probe privs inventory svc_inventory privs > /dev/null || stop "probe privs"
[ "$(wait_done privs 180)" = Succeeded ] || { kubectl -n inventory logs privs --all-containers 2>&1 | mask; stop "privilege probe failed"; }
kubectl -n inventory logs privs -c psql > "$EV/07-privs.txt" 2>&1; show "$EV/07-privs.txt"
want="R1 rc=0 sqlstate=none
R2 rc=0 sqlstate=none
R3 rc=1 sqlstate=42501
R4 rc=1 sqlstate=42501
R5 rc=1 sqlstate=42501
R6 rc=1 sqlstate=42501"
[ "$(grep '^R' "$EV/07-privs.txt")" = "$want" ] || stop "runtime privileges differ (record this as a finding)"
pass "SELECT and INSERT work; ALTER, CREATE, DELETE on stock history and DROP refused with 42501"

echo "== smoke test through the Service"
kubectl -n inventory port-forward svc/inventory 18080:80 > /dev/null 2>&1 & pf=$!; sleep 4
id=$(curl -fsS -m 10 http://localhost:18080/api/inventory/items | jq -r '.. | objects | select(.sku? == "ZPP73-1") | .id' | head -1)
code=$(curl -s -o /dev/null -w '%{http_code}' -m 10 -H 'Content-Type: application/json' -d '{"delta":5,"reason":"ZPP-77 session smoke test"}' "http://localhost:18080/api/inventory/items/${id:-0}/adjustments")
qty=$(curl -fsS -m 10 "http://localhost:18080/api/inventory/items/${id:-0}" | jq -r '.quantity // empty')
kill "$pf" 2>/dev/null
echo "item id ${id:-none}; POST $code; quantity ${qty:-none}" | tee "$EV/07-smoke.txt" > /dev/null; show "$EV/07-smoke.txt"
[ -n "$id" ] && [ "$code" = 201 ] && [ "$qty" = 15 ] || stop "smoke test failed"
pass "GET finds the item; POST adjustment 201; quantity 10 + 5 = 15"

echo "== the application's own database sessions"
admin_sql "SELECT a.usename || '|' || s.ssl || '|' || count(*) FROM pg_stat_activity a JOIN pg_stat_ssl s ON s.pid = a.pid
           WHERE a.usename LIKE 'svc_%' GROUP BY a.usename, s.ssl ORDER BY 1;" > "$EV/07-sessions.txt" 2>&1 || stop "sessions query"
show "$EV/07-sessions.txt"
grep -qE '^svc_inventory\|t\|[1-5]$' "$EV/07-sessions.txt" || stop "expected 1 to 5 svc_inventory sessions, all TLS (pool max 5)"
grep -qE '\|f\|' "$EV/07-sessions.txt" && stop "a service session without TLS"
pass "the pool logs in as svc_inventory over TLS, within its limit of 5"

echo "== Pod Security refuses a privileged pod"
out=$(kubectl -n inventory run psa-probe --image="${PG_IMAGE}" --restart=Never \
  --overrides='{"spec":{"containers":[{"name":"psa-probe","image":"'"${PG_IMAGE}"'","securityContext":{"privileged":true}}]}}' \
  --dry-run=server -o name 2>&1)
grep -q 'violates PodSecurity "restricted' <<< "$out" || { say "$out"; stop "a privileged pod was not refused"; }
pass "privileged pod refused by Pod Security restricted"
save S7_DONE "$(now)"
echo "Next: bash S8-evidence.sh"
elapsed
