#!/usr/bin/env bash
# S3: admin pod; database users. svc_inventory (runtime) and
# svc_inventory_migrate (schema owner, LOGIN, IAM only, ADR-005 amendment).
# The schema is created in one transaction, so the admin's temporary
# membership in the owner role is never committed (ZPP-89). Re-runnable.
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
    command: ["sleep", "10800"]
    securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}}
    volumeMounts: [{name: ca, mountPath: /certs, readOnly: true}]
  volumes: [{name: ca, configMap: {name: rds-ca}}]
YAML
kubectl -n dbadmin wait --for=condition=Ready pod/dbadmin --timeout=180s > /dev/null || stop "admin pod not Ready"
# Session only (ZPP-91): in strict mode every pod needs a policy. The admin pod
# may reach DNS and the database subnets on 5432, nothing else; the S7 control
# pod (label zen-pharma.io/control=true) may reach anything, by design.
mapfile -t dbnets < <(sed -nE 's/^    - ([0-9./]+)$/\1/p' "$GITOPS/envs/dev/inventory.yaml")
[ "${#dbnets[@]}" -ge 1 ] || stop "no database CIDRs in zen-gitops envs/dev/inventory.yaml"
np="$EV/03-session-policies.yaml"
{ printf '%s\n' \
    'apiVersion: networking.k8s.io/v1' \
    'kind: NetworkPolicy' \
    'metadata: {name: session-dbadmin, namespace: dbadmin, labels: {zen-pharma.io/session: zpp-100}}' \
    'spec:' \
    '  podSelector: {matchExpressions: [{key: zen-pharma.io/control, operator: DoesNotExist}]}' \
    '  policyTypes: [Ingress, Egress]' \
    '  egress:' \
    '    - to: [{namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}, podSelector: {matchLabels: {k8s-app: kube-dns}}}]' \
    '      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]' \
    '    - ports: [{protocol: TCP, port: 5432}]' \
    '      to:'
  for n in "${dbnets[@]}"; do printf '        - ipBlock: {cidr: %s}\n' "$n"; done
  printf '%s\n' \
    '---' \
    'apiVersion: networking.k8s.io/v1' \
    'kind: NetworkPolicy' \
    'metadata: {name: session-control, namespace: dbadmin, labels: {zen-pharma.io/session: zpp-100}}' \
    'spec:' \
    '  podSelector: {matchLabels: {zen-pharma.io/control: "true"}}' \
    '  policyTypes: [Egress]' \
    '  egress: [{}]'
} > "$np"
kubectl apply -f "$np" > /dev/null || stop "session policies in dbadmin"
pass "dbadmin session policies: the admin pod reaches DNS and the database subnets only; the S7 control pod anything"
# The SQL is in sql/ and the checks in checks.sh, shared with tests/test-sql.sh,
# which runs them against PostgreSQL in CI (ZPP-86).
# Re-runnable (ZPP-89): if a step's stream drops (kubectl exec, websocket
# 1006), run S3 again. Stop first if the admin is already locked out.
admin_sql "SELECT 'admin-password-login', 'ok';" > "$EV/03-login-before.txt" 2>&1 \
  || { show "$EV/03-login-before.txt"; stop "admin password login refused before S3: run S3-recover.sh, then S3 again"; }
admin_sql "$(< "$SQL/s3-users.sql")" > "$EV/03-users.txt" 2>&1 \
  || { show "$EV/03-users.txt"; stop "create users"; }
# One transaction: the owner-role grant is never committed (ZPP-89).
admin_sql "$(< "$SQL/s3-schema.sql")" > "$EV/03-schema.txt" 2>&1 \
  || { show "$EV/03-schema.txt"; stop "schema"; }
# Ground truth: a fresh password login after the schema step. Only RDS can
# prove RDS's rule; CI tests the model (admin cannot SET ROLE into rds_iam).
admin_sql "SELECT 'admin-password-login', 'ok';" > "$EV/03-login-after.txt" 2>&1 \
  || { show "$EV/03-login-after.txt"; stop "admin password login refused after the schema step: run S3-recover.sh, record it on ZPP-89"; }
[ "$(< "$EV/03-login-after.txt")" = "admin-password-login|ok" ] || stop "unexpected login check output"
pass "a fresh admin password login works after the schema step"
admin_sql "$(< "$SQL/s3-admin-check.sql")" > "$EV/03-admin-check.txt" 2>&1 \
  || { show "$EV/03-admin-check.txt"; stop "admin check"; }
why=$(check_admin "$EV/03-admin-check.txt") || { show "$EV/03-admin-check.txt"; stop "$why"; }
admin_sql "$(< "$SQL/s3-readback.sql")" > "$EV/03-roles.txt" 2>&1 \
  || { show "$EV/03-roles.txt"; stop "roles query"; }
show "$EV/03-roles.txt"
why=$(check_readback "$EV/03-roles.txt" "$SQL/s3-readback.expected") || stop "$why"
pass "both users LOGIN + rds_iam; schema owned by svc_inventory_migrate; the admin cannot SET ROLE into rds_iam or use the owner role"
save S3_DONE "$(now)"
echo "Next: bash S4-argocd.sh"
elapsed
