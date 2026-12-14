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
# The SQL is in sql/ and the checks in checks.sh, shared with tests/test-sql.sh,
# which runs them against PostgreSQL in CI (ZPP-86).
admin_sql "$(< "$SQL/s3-users.sql")" > "$EV/03-users.txt" 2>&1 \
  || { show "$EV/03-users.txt"; stop "create users"; }
admin_sql "$(< "$SQL/s3-schema.sql")" > "$EV/03-schema.txt" 2>&1 \
  || { show "$EV/03-schema.txt"; stop "schema"; }
# While the temporary grant exists: a new password login must still work, and
# the admin must not inherit rds_iam (on 2026-12-14 it did; RDS then refused
# its password). Recovery if this stops: ZPP-86 (one IAM token login, REVOKE).
admin_sql "$(< "$SQL/s3-admin-check.sql")" > "$EV/03-admin-check.txt" 2>&1 \
  || { show "$EV/03-admin-check.txt"; stop "admin password login refused after the schema step (see ZPP-86)"; }
why=$(check_admin "$EV/03-admin-check.txt") || { show "$EV/03-admin-check.txt"; stop "$why"; }
admin_sql "$(< "$SQL/s3-revoke.sql")" > "$EV/03-revoke.txt" 2>&1 \
  || { show "$EV/03-revoke.txt"; stop "revoke"; }
why=$(check_revoke "$EV/03-revoke.txt") || { show "$EV/03-revoke.txt"; stop "$why"; }
admin_sql "$(< "$SQL/s3-readback.sql")" > "$EV/03-roles.txt" 2>&1 \
  || { show "$EV/03-roles.txt"; stop "roles query"; }
show "$EV/03-roles.txt"
why=$(check_readback "$EV/03-roles.txt" "$SQL/s3-readback.expected") || stop "$why"
pass "both users LOGIN + rds_iam; schema owned by svc_inventory_migrate; the admin never inherited rds_iam and cannot use the owner role"
save S3_DONE "$(now)"
echo "Next: bash S4-prereq.sh"
elapsed
