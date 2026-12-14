#!/usr/bin/env bash
# S4: render the dev overlay with the image set by digest (a temporary
# kustomization outside the repository), check the render, and apply the
# prerequisites only (namespace, service accounts, config). No pods yet.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S3_DONE:-}" ] || stop "run S3 first"
need_cluster
# shellcheck source=/dev/null
. "$P/image.env"
K="$P/deploy"; mkdir -p "$K"
rel=$(python3 -c 'import os, sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "$GITOPS/apps/inventory/overlays/dev" "$K")
acct=$(aws sts get-caller-identity --query Account --output text) || stop "sts"
cat > "$K/kustomization.yaml" <<YAML
# Session only (never committed): the dev overlay with the image by digest.
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - $rel
images:
  - name: inventory-service
    newName: $acct.dkr.ecr.$AWS_REGION.amazonaws.com/zen-pharma/inventory-service
    digest: $INVENTORY_DIGEST
YAML
unset acct
kubectl kustomize "$K" > "$EV/04-rendered.yaml" 2> "$EV/04-render.err" || { show "$EV/04-render.err"; stop "render failed"; }
n=$(grep -c "image: .*/zen-pharma/inventory-service@$INVENTORY_DIGEST\$" "$EV/04-rendered.yaml")
[ "$n" -eq 2 ] || stop "expected the Job and the Deployment to use the image by digest (found $n)"
grep -nE 'image: [^@]*$' "$EV/04-rendered.yaml" > /dev/null && stop "an image without a digest is in the render"
pass "rendered: Job and Deployment use inventory-service@${INVENTORY_DIGEST:7:12}; no image without a digest"
kubectl apply -k "$K" -l zen-pharma.io/phase=prereq > "$EV/04-prereq.txt" 2>&1 || { show "$EV/04-prereq.txt"; stop "apply prereq"; }
show "$EV/04-prereq.txt"
[ "$(kubectl get ns inventory -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" = restricted ] || stop "namespace is not enforcing restricted"
kubectl -n inventory create configmap probe-rds-ca --from-file="$HOME/zpp-proof/global-bundle.pem" > /dev/null || stop "probe CA"
kubectl -n inventory create configmap probe-scripts --from-file=privs.sh="$(cd "$(dirname "$0")" && pwd)/privs.sh" > /dev/null || stop "probe scripts"
pass "prerequisites applied; namespace enforces restricted; probe config created"
save S4_DONE "$(now)"
echo "Next: bash S5-credentials.sh"
elapsed
