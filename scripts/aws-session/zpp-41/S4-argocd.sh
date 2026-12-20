#!/usr/bin/env bash
# S4: Argo CD (ADR-007). Installs the vendored core install from zen-gitops,
# proves core only and the repo server's proxy setting, installs the egress
# proxy (ZPP-98), registers the read-only GitHub App over HTTPS (ZPP-99; no
# deploy key: the Secret goes with the cluster), creates the bootstrap
# objects Argo CD does not manage (inventory-db and rds-ca ConfigMaps from
# Terraform outputs and the pinned CA bundle; probe config for S5), then
# applies the AppProjects and root-dev. From here Argo CD deploys inventory,
# its default-deny NetworkPolicies first (wave -2, ZPP-39). The session adds
# one policy of its own for the S5/S7 probe pods (443 for STS); S8 removes it.
# ZPP-41 (ADR-011): Kyverno and its guard right after the egress proxy, then
# the signed-image policy and the session PolicyException for the probe pods
# once the inventory namespace exists, all before root-dev: no workload in
# inventory is created without the policy in force.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S3_DONE:-}" ] || stop "run S3 first"
need_cluster

echo "== Argo CD core from zen-gitops platform/argocd-env/dev (base + the dev API rule; ZPP-90)"
kubectl apply --server-side -k "$GITOPS/platform/argocd-env/dev" > "$EV/04-argocd-apply.txt" 2>&1 || { tail -15 "$EV/04-argocd-apply.txt" | mask; stop "Argo CD install"; }
want_np="allow-api-server,allow-controller-to-repo-server,allow-dns,allow-redis,allow-repo-server-to-egress-proxy,argocd-application-controller-network-policy,argocd-redis-network-policy,argocd-repo-server-network-policy,default-deny-all"
[ "$(kubectl -n argocd get networkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort | paste -sd,)" = "$want_np" ] \
  || stop "argocd does not hold exactly its 9 NetworkPolicies"
pass "argocd has exactly its 9 NetworkPolicies (upstream ingress + default deny and named egress; out only through the egress proxy)"
for r in statefulset/argocd-application-controller deploy/argocd-repo-server deploy/argocd-redis; do
  kubectl -n argocd rollout status "$r" --timeout=300s > /dev/null 2>&1 || { kubectl -n argocd get pods > "$EV/04-argocd-pods.txt" 2>&1; show "$EV/04-argocd-pods.txt"; stop "$r not ready"; }
done
if kubectl -n argocd get deploy,svc -o name | grep -qE '/argocd-server$'; then stop "an argocd-server exists: not the core install"; fi
if kubectl -n argocd get deploy -o name | grep -q applicationset; then stop "the ApplicationSet controller is installed"; fi
[ "$(kubectl get ns argocd -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" = restricted ] || stop "argocd namespace is not enforcing restricted"
[ -z "$(kubectl -n argocd get secret argocd-initial-admin-secret -o name 2> /dev/null)" ] || stop "argocd-initial-admin-secret exists"
pass "Argo CD core running: no API server or UI, no ApplicationSet controller, no admin secret; restricted enforced"

[ "$(kubectl -n argocd get deploy argocd-repo-server -o jsonpath='{.spec.template.spec.containers[?(@.name=="argocd-repo-server")].env[?(@.name=="HTTPS_PROXY")].value}')" = "$PROXY_URL" ] \
  || stop "the repo server's HTTPS_PROXY is not the egress proxy"
pass "the repo server's HTTPS_PROXY is the egress proxy; no Argo CD pod may reach a public address directly (ZPP-99)"

echo "== the egress proxy from zen-gitops platform/egress-proxy (ZPP-98): the repo server's only way out"
kubectl apply -k "$GITOPS/platform/egress-proxy" > "$EV/04-proxy-apply.txt" 2>&1 || { tail -15 "$EV/04-proxy-apply.txt" | mask; stop "egress proxy install"; }
kubectl -n egress-proxy rollout status deploy/squid --timeout=180s > /dev/null 2>&1 \
  || { kubectl -n egress-proxy get pods > "$EV/04-proxy-pods.txt" 2>&1; show "$EV/04-proxy-pods.txt"; stop "squid not ready"; }
[ "$(kubectl -n egress-proxy get networkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort | paste -sd,)" = "allow-dns,allow-https-out,allow-kyverno-in,allow-repo-server-in,default-deny-all" ] \
  || stop "egress-proxy does not hold exactly its 5 NetworkPolicies"
[ "$(kubectl get ns egress-proxy -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" = restricted ] || stop "egress-proxy is not enforcing restricted"
pass "squid running (non-root, read-only); egress-proxy has its 5 policies (Argo CD on 3128, Kyverno on 3129); restricted enforced"

echo "== Kyverno from zen-gitops platform/kyverno-env/dev, with its guard (ZPP-41, ADR-011)"
kubectl apply --server-side -k "$GITOPS/platform/kyverno-env/dev" > "$EV/04-kyverno-apply.txt" 2>&1 || { tail -15 "$EV/04-kyverno-apply.txt" | mask; stop "Kyverno install"; }
if ! kubectl -n kyverno rollout status deploy/kyverno-admission-controller --timeout=300s > /dev/null 2>&1; then
  kubectl -n kyverno get pods > "$EV/04-kyverno-pods.txt" 2>&1; show "$EV/04-kyverno-pods.txt"
  kubectl -n kyverno logs deploy/kyverno-admission-controller --tail=20 > "$EV/04-kyverno.log" 2>&1; show "$EV/04-kyverno.log" | cut -c1-220
  stop "Kyverno's admission controller not ready"
fi
want_kv="allow-admission-controller-to-egress-proxy,allow-api-server,allow-dns,allow-ecr-endpoints,allow-pod-identity-agent,allow-webhook-from-api-server,default-deny-all"
[ "$(kubectl -n kyverno get networkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort | paste -sd,)" = "$want_kv" ] \
  || stop "kyverno does not hold exactly its 7 NetworkPolicies"
[ "$(kubectl get ns kyverno -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" = restricted ] || stop "kyverno is not enforcing restricted"
[ "$(kubectl -n kyverno get deploy -o name | paste -sd,)" = deployment.apps/kyverno-admission-controller ] || stop "kyverno runs more than the admission controller"
[ "$(kubectl get validatingadmissionpolicybinding kyverno-stays-up -o jsonpath='{.spec.policyName}/{.spec.validationActions[*]}')" = "kyverno-stays-up/Deny" ] \
  || stop "the guard kyverno-stays-up is not bound with Deny"
pass "Kyverno's admission controller running alone; 7 NetworkPolicies; restricted enforced; the guard kyverno-stays-up bound with Deny"

echo "== repository credentials: the GitHub App, over HTTPS (deleted with the cluster; never printed)"
app_id=$(sed -n 's/^ARGOCD_APP_ID=\([0-9]\+\)$/\1/p' "$APP_DIR/argocd-app.env")
inst_id=$(sed -n 's/^ARGOCD_APP_INSTALLATION_ID=\([0-9]\+\)$/\1/p' "$APP_DIR/argocd-app.env")
[ -n "$app_id" ] && [ -n "$inst_id" ] || stop "App IDs missing in $APP_DIR/argocd-app.env"
kubectl -n argocd create secret generic zen-gitops-repo --from-literal=type=git --from-literal=url="$GITOPS_URL" \
  --from-literal=githubAppID="$app_id" --from-literal=githubAppInstallationID="$inst_id" \
  --from-file=githubAppPrivateKey="$APP_DIR/argocd-app.pem" --dry-run=client -o yaml < /dev/null \
  | kubectl apply -f - > /dev/null 2>&1 || { unset app_id inst_id; stop "repository secret"; }
unset app_id inst_id
kubectl -n argocd label secret zen-gitops-repo argocd.argoproj.io/secret-type=repository --overwrite > /dev/null || stop "label repository secret"
[ "$(kubectl -n argocd get secret zen-gitops-repo -o jsonpath='{.data.url}' | base64 -d)" = "$GITOPS_URL" ] || stop "repository secret URL"
pass "repository Secret: the read-only App for $GITOPS_URL alone; the key only on this machine and in the cluster"

echo "== bootstrap objects outside Argo CD"
# The namespace first, for the bootstrap ConfigMaps; Argo CD then manages it
# from the chart (same labels: Pod Security restricted, enforced).
kubectl apply -f - > /dev/null <<'NS' || stop "inventory namespace"
apiVersion: v1
kind: Namespace
metadata:
  name: inventory
  labels:
    app.kubernetes.io/part-of: zen-pharma
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/audit: restricted
NS
kubectl -n inventory create configmap inventory-db --from-literal=DB_HOST="$PGHOST" --from-literal=DB_NAME="$DB_NAME" \
  --dry-run=client -o yaml | kubectl apply -f - > /dev/null || stop "inventory-db ConfigMap"
[ "$(sha256sum < "$HOME/zpp-proof/global-bundle.pem" | cut -d' ' -f1)" = "$CA_SHA" ] || stop "CA bundle differs from its pin"
kubectl -n inventory create configmap rds-ca --from-file=global-bundle.pem="$HOME/zpp-proof/global-bundle.pem" \
  --dry-run=client -o yaml | kubectl apply -f - > /dev/null || stop "rds-ca ConfigMap"
kubectl -n inventory create configmap probe-rds-ca --from-file="$HOME/zpp-proof/global-bundle.pem" --dry-run=client -o yaml | kubectl apply -f - > /dev/null || stop "probe CA"
kubectl -n inventory create configmap probe-scripts --from-file=privs.sh="$(cd "$(dirname "$0")" && pwd)/privs.sh" \
  --from-file=reach.sh="$(cd "$(dirname "$0")" && pwd)/reach.sh" --dry-run=client -o yaml | kubectl apply -f - > /dev/null || stop "probe scripts"
# Session only, never in zen-gitops: the probes call STS (public, 443) to show
# which role they got. Only pods labelled as probes; Argo CD does not track
# it, so self-heal leaves it alone and nothing the chart deploys can use it.
kubectl apply -f - > /dev/null <<'NP' || stop "session probe policy"
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: session-probe-egress
  namespace: inventory
  labels: {zen-pharma.io/session: zpp-41}
spec:
  podSelector:
    matchLabels: {zen-pharma.io/probe: "true"}
  policyTypes: [Egress]
  egress:
    - ports: [{protocol: TCP, port: 443}]
NP
pass "inventory namespace (restricted); inventory-db and rds-ca ConfigMaps; probe config; session-only probe policy (443, probes only)"

echo "== the signed-image policy from zen-gitops platform/kyverno-policies (before root-dev)"
# Kyverno validates policies through its own webhook: wait until the API
# server can call it (a dry run of the policy succeeds), then apply.
up=no; for _ in $(seq 1 36); do
  kubectl apply --server-side --dry-run=server -k "$GITOPS/platform/kyverno-policies" > "$EV/04-policy-dry.txt" 2>&1 && { up=yes; break; }; sleep 5
done
[ "$up" = yes ] || { tail -3 "$EV/04-policy-dry.txt" | mask; stop "the API server cannot call Kyverno's webhook (dev webhook ingress rule?)"; }
kubectl apply --server-side -k "$GITOPS/platform/kyverno-policies" > "$EV/04-policy-apply.txt" 2>&1 || { tail -5 "$EV/04-policy-apply.txt" | mask; stop "policy apply"; }
why=$(kv_expect policy 180 inventory kv-public "$PG_IMAGE") || stop "the policy does not refuse a public image in inventory: $why"
save KV_POLICY_AT "$(kubectl get imagevalidatingpolicies.policies.kyverno.io zen-pharma-signed-images -o jsonpath='{.metadata.creationTimestamp}')"
pass "policy zen-pharma-signed-images in force: a public image in inventory is refused by Kyverno (created $KV_POLICY_AT)"

echo "== the session PolicyException for the probe pods (expires by itself in 3 h; S7k deletes it)"
bash "$GITOPS/scripts/kyverno-probe-exception.sh" inventory "$PROBE_PODS" "$PG_IMAGE,$AWSCLI_IMAGE" > "$EV/04-exception.yaml" 2> "$EV/04-exception.err" \
  || { show "$EV/04-exception.err"; stop "exception script"; }
kubectl apply -f "$EV/04-exception.yaml" > /dev/null || stop "exception apply"
why=$(kv_expect admitted 90 inventory c-inventory "$PG_IMAGE" init "$AWSCLI_IMAGE") || stop "a named probe pod is not admitted with the exception: $why"
why=$(kv_expect policy 0 inventory kv-not-a-probe "$PG_IMAGE") || stop "the exception admits a pod it does not name: $why"
pass "exception session-probes: a named probe pod with the pinned images is admitted; any other pod name is still refused"

echo "== AppProjects and root-dev (zen-gitops at origin/main)"
kubectl apply -f "$GITOPS/argocd/projects/" > /dev/null || stop "AppProjects"
kubectl apply -f "$GITOPS/argocd/root-dev.yaml" > /dev/null || stop "root-dev"
ok=no; for _ in $(seq 1 60); do [ "$(app root-dev '{.status.sync.status}/{.status.health.status}')" = Synced/Healthy ] && { ok=yes; break; }; sleep 5; done
if [ "$ok" != yes ]; then app root-dev '{range .status.conditions[*]}{.type}: {.message}{"\n"}{end}' | cut -c1-220 | mask; stop "root-dev not Synced/Healthy in 5 minutes"; fi
[ "$(kubectl -n argocd get applications -o name | sort | paste -sd,)" = "application.argoproj.io/inventory-dev,application.argoproj.io/root-dev" ] \
  || stop "root-dev did not create exactly one Application, inventory-dev"
pass "root-dev Synced and Healthy (zen-gitops read over HTTPS with the GitHub App, through the egress proxy); it created exactly inventory-dev"
squid_saw() { kubectl -n egress-proxy logs deploy/squid < /dev/null 2> /dev/null | grep -c "CONNECT $1:443"; }
[ "$(squid_saw github.com)" -ge 1 ] && [ "$(squid_saw api.github.com)" -ge 1 ] || stop "squid's log does not show Argo CD's Git and token traffic"
pass "squid carried Argo CD's traffic: CONNECT github.com:443 ($(squid_saw github.com)), api.github.com:443 ($(squid_saw api.github.com))"
sa=no; for _ in $(seq 1 36); do kubectl -n inventory get sa inventory inventory-migrate > /dev/null 2>&1 && { sa=yes; break; }; sleep 5; done
[ "$sa" = yes ] || stop "Argo CD did not create the service accounts (wave -2) within 3 minutes"
pass "service accounts created by Argo CD (wave -2); S5 probes use them"
want="allow-database,allow-dns,allow-pod-identity,default-deny-all"
np=no; for _ in $(seq 1 36); do
  [ "$(kubectl -n inventory get networkpolicy -l '!zen-pharma.io/session' -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort | paste -sd,)" = "$want" ] && { np=yes; break; }; sleep 5
done
[ "$np" = yes ] || stop "Argo CD did not create exactly the chart's NetworkPolicies ($want) within 3 minutes"
pass "chart NetworkPolicies in place before any workload (wave -2): $want"
save S4_DONE "$(now)"
echo "Next: bash S4c-strict.sh"
elapsed
