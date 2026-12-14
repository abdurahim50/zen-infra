#!/usr/bin/env bash
# S3: admin pod; database users. svc_inventory (runtime) and
# svc_inventory_migrate (schema owner, LOGIN, IAM only, ADR-005 amendment).
# The admin's temporary membership in the owner role is revoked at the end.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S2_DONE:-}" ] || stop "run S2 first"
need_cluster
kubectl create namespace dbadmin > /dev/null 2>&1
kubectl -n dbadmin create configmap rds-ca --from-file="$HOME/zpp-proof/global-bundle.pem" > /dev/null 2>&1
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
           CREATE ROLE svc_inventory_migrate LOGIN; GRANT rds_iam TO svc_inventory_migrate;
           REVOKE CONNECT ON DATABASE pharmadb FROM PUBLIC;
           GRANT CONNECT ON DATABASE pharmadb TO svc_inventory, svc_inventory_migrate;" > "$EV/03-users.txt" 2>&1 \
  || { show "$EV/03-users.txt"; stop "create users"; }
if admin_sql "GRANT svc_inventory_migrate TO pharma_admin; CREATE SCHEMA inventory AUTHORIZATION svc_inventory_migrate;" > "$EV/03-schema.txt" 2>&1; then
  save SCHEMA_PATH authorization
else
  show "$EV/03-schema.txt"; echo "AUTHORIZATION refused: recorded fallback (create, then ALTER SCHEMA OWNER)"
  admin_sql "CREATE SCHEMA inventory; ALTER SCHEMA inventory OWNER TO svc_inventory_migrate;" > "$EV/03-schema-fallback.txt" 2>&1 \
    || { show "$EV/03-schema-fallback.txt"; stop "schema fallback failed"; }
  save SCHEMA_PATH alter-owner
fi
admin_sql "REVOKE svc_inventory_migrate FROM pharma_admin;" > /dev/null 2>&1 || true
admin_sql "SELECT r.rolname, r.rolcanlogin, pg_has_role(r.rolname, 'rds_iam', 'member') FROM pg_roles r
           WHERE r.rolname IN ('svc_inventory','svc_inventory_migrate') ORDER BY 1;
           SELECT 'schema-owner', nspowner::regrole FROM pg_namespace WHERE nspname = 'inventory';
           SELECT 'admin-member-of-owner', pg_has_role('pharma_admin', 'svc_inventory_migrate', 'member');
           SELECT 'database', current_database();" > "$EV/03-roles.txt" 2>&1 || stop "roles query"
show "$EV/03-roles.txt"
[ "$(tr '\n' ' ' < "$EV/03-roles.txt")" = "svc_inventory|t|t svc_inventory_migrate|t|t schema-owner|svc_inventory_migrate admin-member-of-owner|f database|pharmadb " ] \
  || stop "unexpected roles, schema owner or admin membership"
pass "both users LOGIN + rds_iam; schema owned by svc_inventory_migrate ($SCHEMA_PATH); admin no longer a member"
save S3_DONE "$(now)"
echo "Next: bash S4-prereq.sh"
elapsed
