#!/usr/bin/env bash
# S2: connect, start the idle baseline window, check the association, create
# namespaces, service accounts and config maps. No database connection here.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S1B_DONE:-}" ] || stop "run S1b first"
same_network
D="$INFRA/envs/dev"
save CLUSTER "$(terraform -chdir="$D" output -raw eks_cluster_name)" || stop "terraform output"
save PGHOST "$(terraform -chdir="$D" output -raw rds_endpoint | cut -d: -f1)"
save SECRET_ARN "$(terraform -chdir="$D" output -raw rds_master_user_secret_arn)"
[ -n "$CLUSTER" ] && [ -n "$PGHOST" ] && [ -n "$SECRET_ARN" ] || stop "empty terraform outputs"
aws eks update-kubeconfig --name "$CLUSTER" > /dev/null || stop "update-kubeconfig"
save BASE_START "$(now)"
pass "idle baseline window started at $BASE_START (nothing connects to the database until S3)"
for _ in $(seq 1 30); do [ "$(kubectl get nodes --no-headers 2>/dev/null | wc -l)" -gt 0 ] && break; sleep 10; done
kubectl wait --for=condition=Ready nodes --all --timeout=300s > "$EV/02-nodes.txt" 2>&1 || { show "$EV/02-nodes.txt"; stop "nodes not Ready"; }
pass "nodes Ready: $(grep -c 'condition met' "$EV/02-nodes.txt")"
aws eks list-pod-identity-associations --cluster-name "$CLUSTER" > "$EV/02-associations.json" || stop "list associations"
[ "$(jq '[.associations[] | select(.namespace=="inventory" and .serviceAccount=="inventory")] | length' "$EV/02-associations.json")" = 1 ] \
  || stop "expected one Pod Identity association for inventory/inventory"
pass "one association: inventory/inventory"
# shellcheck source=/dev/null
. "$HOME/zpp-proof/images.env"
for cmd in "create namespace inventory" "create namespace dbadmin" \
           "-n inventory create serviceaccount inventory" "-n inventory create serviceaccount other" \
           "-n inventory create configmap rds-ca --from-file=$HOME/zpp-proof/global-bundle.pem" \
           "-n dbadmin create configmap rds-ca --from-file=$HOME/zpp-proof/global-bundle.pem" \
           "-n inventory create configmap z1-script --from-file=z1.sh=$(cd "$(dirname "$0")" && pwd)/z1.sh"; do
  # shellcheck disable=SC2086
  kubectl $cmd > /dev/null || stop "kubectl $cmd"
done
pass "namespaces, service accounts and config maps created"
save S2_DONE "$(now)"
echo "Next: bash S3-users.sh (it waits until the baseline window has lasted 5 minutes)"
elapsed
