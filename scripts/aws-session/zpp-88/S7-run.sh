#!/usr/bin/env bash
# S7: the Deployment Argo CD created; hardening as admitted; runtime
# privileges; smoke test; IAM sessions over TLS; Pod Security refuses a
# privileged pod; then Argo CD self-heal and the AppProject refusals.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S6_DONE:-}" ] || stop "run S6 first"
need_cluster
[ "$(kubectl -n inventory get deploy inventory -o jsonpath='{.metadata.labels.argocd\.argoproj\.io/instance}{.metadata.annotations.argocd\.argoproj\.io/tracking-id}' 2> /dev/null)" != "" ] \
  || stop "the inventory Deployment is not tracked by Argo CD"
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
admin_sql "$(< "$SQL/s7-sessions.sql")" > "$EV/07-sessions.txt" 2>&1 \
  || { show "$EV/07-sessions.txt"; stop "sessions query"; }
show "$EV/07-sessions.txt"
why=$(check_sessions "$EV/07-sessions.txt") || stop "$why (pool max 5)"
pass "the pool logs in as svc_inventory over TLS, within its limit of 5"

echo "== Pod Security refuses a privileged pod"
out=$(kubectl -n inventory run psa-probe --image="${PG_IMAGE}" --restart=Never \
  --overrides='{"spec":{"containers":[{"name":"psa-probe","image":"'"${PG_IMAGE}"'","securityContext":{"privileged":true}}]}}' \
  --dry-run=server -o name 2>&1)
grep -q 'violates PodSecurity "restricted' <<< "$out" || { say "$out"; stop "a privileged pod was not refused"; }
pass "privileged pod refused by Pod Security restricted"

echo "== Argo CD self-heal: a manual change is reverted"
kubectl -n inventory scale deploy/inventory --replicas=0 > /dev/null || stop "scale"
back=no; for _ in $(seq 1 36); do [ "$(kubectl -n inventory get deploy inventory -o jsonpath='{.spec.replicas}')" = 1 ] && { back=yes; break; }; sleep 5; done
[ "$back" = yes ] || stop "self-heal did not revert a manual scale to 0 within 3 minutes"
pass "manual scale to 0 reverted to 1 by self-heal"

echo "== the AppProject refuses what it does not allow"
bad_app() {  # bad_app <name> <repoURL> <path> <namespace>
  kubectl apply -f - > /dev/null <<APP
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata: {name: $1, namespace: argocd}
spec:
  project: zen-pharma-dev
  source: {repoURL: "$2", targetRevision: main, path: $3}
  destination: {server: "https://kubernetes.default.svc", namespace: $4}
APP
}
refused() {  # refused <app> <reason>: within 2 minutes
  for _ in $(seq 1 24); do app "$1" '{.status.conditions[?(@.type=="InvalidSpecError")].message}' | grep -qF -- "$2" && return 0; sleep 5; done; return 1
}
bad_app s7-bad-namespace "$GITOPS_URL" apps/inventory/overlays/dev kube-system || stop "apply bad-namespace app"
bad_app s7-bad-repo https://github.com/argoproj/argocd-example-apps.git guestbook inventory || stop "apply bad-repo app"
r1=no; refused s7-bad-namespace "do not match any of the allowed destinations in project 'zen-pharma-dev'" && r1=yes
r2=no; refused s7-bad-repo "is not permitted in project 'zen-pharma-dev'" && r2=yes
kubectl -n argocd delete application s7-bad-namespace s7-bad-repo --wait=false > /dev/null 2>&1
[ "$r1" = yes ] || stop "an Application aimed at kube-system was not refused for its destination"
[ "$r2" = yes ] || stop "an Application from another repository was not refused"
[ -z "$(kubectl -n kube-system get deploy,job -l app.kubernetes.io/part-of=zen-pharma -o name 2> /dev/null)" ] || stop "something was deployed to kube-system"
pass "AppProject refused a wrong namespace and a wrong repository, each for its own reason; nothing in kube-system"
save S7_DONE "$(now)"
echo "Next: bash S8-evidence.sh"
elapsed
