#!/usr/bin/env bash
# S3: close the idle window (at least 5 minutes), admin pod, database users.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S2_DONE:-}" ] || stop "run S2 first"
need_cluster
left=$(( 300 - ($(date +%s) - $(date -d "$BASE_START" +%s)) ))
[ "$left" -gt 0 ] && { echo "waiting ${left}s so the idle baseline lasts 5 minutes"; sleep "$left"; }
save BASE_END "$(now)"
pass "baseline window $BASE_START to $BASE_END"
kubectl apply -f - > /dev/null <<YAML || stop "admin pod"
apiVersion: v1
kind: Pod
metadata: {name: dbadmin, namespace: dbadmin}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 70, runAsGroup: 70, seccompProfile: {type: RuntimeDefault}}
  containers:
  - name: psql
    image: ${PG_IMAGE}
    command: ["sleep", "3600"]
    securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}}
    volumeMounts: [{name: ca, mountPath: /certs, readOnly: true}]
  volumes: [{name: ca, configMap: {name: rds-ca}}]
YAML
kubectl -n dbadmin wait --for=condition=Ready pod/dbadmin --timeout=180s > /dev/null || stop "admin pod not Ready"
admin_sql "CREATE USER svc_inventory; GRANT rds_iam TO svc_inventory;
           CREATE USER svc_other;     GRANT rds_iam TO svc_other;
           REVOKE CONNECT ON DATABASE pharmadb FROM PUBLIC;
           GRANT CONNECT ON DATABASE pharmadb TO svc_inventory, svc_other;" > "$EV/03-create-users.txt" 2>&1 \
  || { show "$EV/03-create-users.txt"; stop "create users"; }
admin_sql "SELECT r.rolname, pg_has_role(r.rolname, 'rds_iam', 'member') FROM pg_roles r
           WHERE r.rolname IN ('svc_inventory','svc_other','pharma_admin') ORDER BY 1;" > "$EV/03-roles.txt" 2>&1 || stop "roles query"
show "$EV/03-roles.txt"
[ "$(tr '\n' ' ' < "$EV/03-roles.txt")" = "pharma_admin|f svc_inventory|t svc_other|t " ] || stop "unexpected rds_iam membership"
pass "svc_inventory and svc_other in rds_iam; pharma_admin is not"
save S3_DONE "$(now)"
echo "Next: bash S4-login-tests.sh"
elapsed
