#!/usr/bin/env bash
# S4: Argo CD (ADR-007). Installs the vendored core install from zen-gitops,
# proves core only, registers a read-only deploy key, creates the bootstrap
# objects Argo CD does not manage (inventory-db and rds-ca ConfigMaps from
# Terraform outputs and the pinned CA bundle; probe config for S5), then
# applies the AppProjects and root-dev. From here Argo CD deploys inventory,
# its default-deny NetworkPolicies first (wave -2, ZPP-39). The session adds
# one policy of its own for the S5/S7 probe pods (443 for STS); S8 removes it.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S3_DONE:-}" ] || stop "run S3 first"
need_cluster

echo "== Argo CD core from zen-gitops platform/argocd-env/dev (base + the dev API rule; ZPP-90)"
kubectl apply --server-side -k "$GITOPS/platform/argocd-env/dev" > "$EV/04-argocd-apply.txt" 2>&1 || { tail -15 "$EV/04-argocd-apply.txt" | mask; stop "Argo CD install"; }
want_np="allow-api-server,allow-controller-to-repo-server,allow-dns,allow-redis,allow-repo-server-git-ssh,argocd-application-controller-network-policy,argocd-redis-network-policy,argocd-repo-server-network-policy,default-deny-all"
[ "$(kubectl -n argocd get networkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort | paste -sd,)" = "$want_np" ] \
  || stop "argocd does not hold exactly its 9 NetworkPolicies"
pass "argocd has exactly its 9 NetworkPolicies (upstream ingress + default deny and named egress)"
for r in statefulset/argocd-application-controller deploy/argocd-repo-server deploy/argocd-redis; do
  kubectl -n argocd rollout status "$r" --timeout=300s > /dev/null 2>&1 || { kubectl -n argocd get pods > "$EV/04-argocd-pods.txt" 2>&1; show "$EV/04-argocd-pods.txt"; stop "$r not ready"; }
done
if kubectl -n argocd get deploy,svc -o name | grep -qE '/argocd-server$'; then stop "an argocd-server exists: not the core install"; fi
if kubectl -n argocd get deploy -o name | grep -q applicationset; then stop "the ApplicationSet controller is installed"; fi
[ "$(kubectl get ns argocd -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" = restricted ] || stop "argocd namespace is not enforcing restricted"
[ -z "$(kubectl -n argocd get secret argocd-initial-admin-secret -o name 2> /dev/null)" ] || stop "argocd-initial-admin-secret exists"
pass "Argo CD core running: no API server or UI, no ApplicationSet controller, no admin secret; restricted enforced"

echo "== read-only deploy key on $GITOPS_REPO (S9 removes it)"
if [ -z "${KEY_ID:-}" ]; then
  K=$(mktemp -d) || stop "mktemp"
  chmod 700 "$K" || stop "chmod"
  ssh-keygen -q -t ed25519 -N '' -C zpp91-session -f "$K/key" < /dev/null || stop "ssh-keygen"
  title="zpp91-session-$(date -u +%Y%m%dT%H%M%SZ)"
  save KEY_TITLE "$title"
  id=$(key_create "$title" "$K/key.pub") || { rm -rf "$K"; stop "deploy key add (S9 removes any zpp91-session key)"; }
  save KEY_ID "$id"
  kubectl -n argocd create secret generic zen-gitops-repo --from-literal=type=git --from-literal=url="$GITOPS_URL" \
    --from-file=sshPrivateKey="$K/key" > /dev/null || { rm -rf "$K"; stop "repository secret"; }
  rm -rf "$K"
  kubectl -n argocd label secret zen-gitops-repo argocd.argoproj.io/secret-type=repository > /dev/null || stop "label repository secret"
fi
kubectl -n argocd get secret zen-gitops-repo > /dev/null 2>&1 || stop "deploy key $KEY_ID exists but the repository secret does not: run S9-destroy.sh and start again"
pass "read-only deploy key $KEY_ID registered with Argo CD; private key only in the cluster"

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
kubectl -n inventory create configmap probe-scripts --from-file=privs.sh="$(cd "$(dirname "$0")/../zpp-73" && pwd)/privs.sh" \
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
  labels: {zen-pharma.io/session: zpp-91}
spec:
  podSelector:
    matchLabels: {zen-pharma.io/probe: "true"}
  policyTypes: [Egress]
  egress:
    - ports: [{protocol: TCP, port: 443}]
NP
pass "inventory namespace (restricted); inventory-db and rds-ca ConfigMaps; probe config; session-only probe policy (443, probes only)"

echo "== AppProjects and root-dev (zen-gitops at origin/main)"
kubectl apply -f "$GITOPS/argocd/projects/" > /dev/null || stop "AppProjects"
kubectl apply -f "$GITOPS/argocd/root-dev.yaml" > /dev/null || stop "root-dev"
ok=no; for _ in $(seq 1 60); do [ "$(app root-dev '{.status.sync.status}/{.status.health.status}')" = Synced/Healthy ] && { ok=yes; break; }; sleep 5; done
if [ "$ok" != yes ]; then app root-dev '{range .status.conditions[*]}{.type}: {.message}{"\n"}{end}' | cut -c1-220 | mask; stop "root-dev not Synced/Healthy in 5 minutes"; fi
[ "$(kubectl -n argocd get applications -o name | sort | paste -sd,)" = "application.argoproj.io/inventory-dev,application.argoproj.io/root-dev" ] \
  || stop "root-dev did not create exactly one Application, inventory-dev"
pass "root-dev Synced and Healthy (zen-gitops read over SSH); it created exactly inventory-dev"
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
