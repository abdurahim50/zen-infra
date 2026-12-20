#!/usr/bin/env bash
# S0: pre-flight before any paid step. Creates nothing in AWS. Checks the
# identity, tools, pinned images and CA bundle, the repositories at their
# merged commits, and that the image to deploy is signed by inventory-ci on main.
# ZPP-41: also the Kyverno files in zen-gitops (they build), the session
# PolicyException for the probe pods (pinned images, named pods), and the
# image's Sigstore bundles in ECR's OCI referrers (what Kyverno reads).
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

echo "== identity"
check_identity || stop "wrong or unknown AWS identity (EXPECTED_ACCOUNT_ID in $P/local.env; aws sso login --profile zpp-admin)"

echo "== tools"
for t in aws terraform kubectl gh jq curl sha256sum git python3 docker; do command -v "$t" > /dev/null || stop "$t not installed"; done
kubectl version --client -o json | jq -er '.clientVersion.minor | test("^3[6-8]")' > /dev/null || stop "kubectl must be within one minor of Kubernetes 1.37"
pass "tools found; kubectl within one minor of 1.37"

echo "== pinned images and CA bundle (from the ZPP-70 preparation)"
# shellcheck source=/dev/null
. "$HOME/zpp-proof/images.env" || stop "$HOME/zpp-proof/images.env missing"
[[ ${PG_IMAGE:-} == *@sha256:* && ${AWSCLI_IMAGE:-} == *@sha256:* ]] || stop "PG_IMAGE and AWSCLI_IMAGE must be pinned by digest"
# S7's network tests run reach.sh in PG_IMAGE: prove here, for free, that the
# image has what it needs (busybox nc with -z and -w, date +%s), and that the
# script reports a refused port as "error", never "timeout".
d=$(dirname "$0"); reach=$(cd "$d" && pwd)/reach.sh
out=$(docker run --rm --network none -v "$reach:/reach.sh:ro" --entrypoint sh "$PG_IMAGE" -c \
  'command -v nc > /dev/null || { echo no-nc; exit 0; }; sh /reach.sh closed:localhost:1' < /dev/null 2>&1) || stop "cannot run PG_IMAGE locally (docker)"
[ "$out" = "closed=error" ] || { say "$out"; stop "PG_IMAGE cannot run reach.sh (busybox nc needed); S7 would fail"; }
# S7's egress proxy probes run zen-gitops scripts/connect.sh in PG_IMAGE too:
# with nothing listening it must print "none", never a status (ZPP-98).
out=$(docker run --rm --network none -v "$GITOPS/scripts/connect.sh:/connect.sh:ro" --entrypoint sh "$PG_IMAGE" -c \
  'sh /connect.sh localhost:1 t:github.com:443' < /dev/null 2>&1) || stop "cannot run connect.sh in PG_IMAGE"
[ "$out" = "t=none" ] || { say "$out"; stop "PG_IMAGE cannot run connect.sh; S7 would fail"; }
# S7's IMDS hop-limit test runs curl in AWSCLI_IMAGE (ZPP-91).
docker run --rm --network none --entrypoint sh "$AWSCLI_IMAGE" -c 'command -v curl' < /dev/null > /dev/null 2>&1 \
  || stop "AWSCLI_IMAGE has no curl; S7's IMDS test would fail"
B="$HOME/zpp-proof/global-bundle.pem"
[ "$(grep -c 'BEGIN CERTIFICATE' "$B" 2>/dev/null)" -gt 0 ] || stop "RDS CA bundle missing or empty: $B"
sha=$(sha256sum "$B" | cut -d' ' -f1)
if [ -s "$HOME/zpp-proof/global-bundle.sha256" ]; then
  [ "$sha" = "$(cat "$HOME/zpp-proof/global-bundle.sha256")" ] || stop "RDS CA bundle changed since it was pinned"
else echo "$sha" > "$HOME/zpp-proof/global-bundle.sha256"; echo "  CA bundle pinned now: ${sha:0:12}"; fi
save CA_SHA "$sha"
pass "images pinned by digest; CA bundle ${sha:0:12} matches its pin; PG_IMAGE runs reach.sh (refused port = error) and connect.sh (no answer = none); AWSCLI_IMAGE has curl"

echo "== repositories at their merged commits"
[[ $GITOPS_COMMIT =~ ^[0-9a-f]{7}$ ]] || stop "GITOPS_COMMIT in lib.sh is not set (still $GITOPS_COMMIT): pin the zen-gitops merge of PR #24"
for r in "$INFRA:$INFRA_COMMIT" "$GITOPS:$GITOPS_COMMIT"; do
  d=${r%%:*}; c=${r##*:}
  git -C "$d" fetch -q origin < /dev/null || stop "fetch $(basename "$d")"
  git -C "$d" merge-base --is-ancestor "$c" origin/main || stop "$(basename "$d") main does not contain $c"
  [ -z "$(git -C "$d" status --porcelain)" ] || stop "$(basename "$d") has local changes"
done
[ "$(git -C "$GITOPS" rev-parse HEAD)" = "$(git -C "$GITOPS" rev-parse origin/main)" ] \
  || stop "zen-gitops is not checked out at origin/main: the bootstrap files must match what Argo CD deploys"
pass "zen-infra and zen-gitops contain $INFRA_COMMIT and $GITOPS_COMMIT; zen-gitops at origin/main"
echo "== GitHub: no deploy key on zen-gitops; the App credentials on this machine (ZPP-99)"
keys=$(key_ids "") || stop "cannot list deploy keys on $GITOPS_REPO (gh auth, admin rights?)"
[ -z "$keys" ] || stop "$GITOPS_REPO has $(grep -c . <<< "$keys") deploy key(s): none is used any more; remove them first"
[ "$(stat -c '%a %u' "$APP_DIR" 2> /dev/null)" = "700 $(id -u)" ] || stop "$APP_DIR must exist, mode 700, yours"
for f in argocd-app.pem argocd-app.env; do
  [ "$(stat -c '%a %u' "$APP_DIR/$f" 2> /dev/null)" = "600 $(id -u)" ] || stop "$APP_DIR/$f must exist, mode 600, yours"
done
openssl pkey -in "$APP_DIR/argocd-app.pem" -noout < /dev/null 2> /dev/null || stop "the App key is not a readable private key"
grep -qE '^ARGOCD_APP_ID=[0-9]+$' "$APP_DIR/argocd-app.env" || stop "argocd-app.env needs ARGOCD_APP_ID (digits)"
grep -qE '^ARGOCD_APP_INSTALLATION_ID=[0-9]+$' "$APP_DIR/argocd-app.env" || stop "argocd-app.env needs ARGOCD_APP_INSTALLATION_ID (digits)"
pass "no deploy key on $GITOPS_REPO; App key and IDs present, private to you (never printed)"

echo "== the image to deploy: signed and attested by inventory-ci on main"
# shellcheck source=/dev/null
. "$P/image.env" || stop "$P/image.env missing (written when backend #41 published)"
[[ ${INVENTORY_DIGEST:-} =~ ^sha256:[0-9a-f]{64}$ ]] || stop "INVENTORY_DIGEST missing"
grep -qx "  digest: $INVENTORY_DIGEST" "$GITOPS/envs/dev/inventory.yaml" \
  || stop "zen-gitops envs/dev/inventory.yaml does not pin the image in $P/image.env"
grep -qx '    path: charts/zen-service' "$GITOPS/argocd/dev/inventory.yaml" || stop "inventory-dev does not render the chart (ZPP-88 PR B)"
grep -q '^  name: default-deny-all$' "$GITOPS/charts/zen-service/templates/networkpolicy.yaml" || stop "the chart has no default-deny NetworkPolicy (ZPP-39 step 1)"
grep -qx '  databaseCidrs:' "$GITOPS/envs/dev/inventory.yaml" || stop "envs/dev/inventory.yaml has no network.databaseCidrs (ZPP-39 step 1)"
[ -f "$GITOPS/platform/argocd-env/dev/api-egress.yaml" ] || stop "zen-gitops has no platform/argocd-env/dev (ZPP-90)"
[ -f "$GITOPS/platform/kube-system-env/dev/coredns-egress.yaml" ] || stop "zen-gitops has no platform/kube-system-env/dev (ZPP-91)"
[ -f "$GITOPS/platform/egress-proxy/squid.conf" ] || stop "zen-gitops has no platform/egress-proxy (ZPP-98)"
grep -qx "    repoURL: $GITOPS_URL" "$GITOPS/argocd/root-dev.yaml" || stop "root-dev does not read $GITOPS_URL (ZPP-99)"
grep -q "value: $PROXY_URL" "$GITOPS/platform/argocd/kustomization.yaml" || stop "the repo server has no HTTPS_PROXY to the egress proxy (ZPP-99)"
# The dev policies name the kubernetes Service: the first address of the
# Service CIDR pinned in zen-infra (read here, never written in this file).
SVC_CIDR=$(sed -nE 's/^ *service_ipv4_cidr = "([0-9./]+)"$/\1/p' "$INFRA/envs/dev/main.tf")
api_ip=$(python3 -c 'import ipaddress, sys; print(ipaddress.ip_network(sys.argv[1])[1])' "$SVC_CIDR" 2> /dev/null) || stop "no Service CIDR in envs/dev/main.tf"
for f in argocd-env/dev/api-egress.yaml kube-system-env/dev/coredns-egress.yaml; do
  grep -q "cidr: $api_ip/32" "$GITOPS/platform/$f" || stop "zen-gitops platform/$f does not name the kubernetes Service of the pinned Service CIDR"
done
save SVC_CIDR "$SVC_CIDR"; save API_IP "$api_ip"
pass "zen-gitops has the dev platform policies (CoreDNS, Argo CD); they name the kubernetes Service of the pinned Service CIDR"

echo "== Kyverno in zen-gitops (ZPP-41): builds; the session exception is valid for the probes"
for f in platform/kyverno-env/dev/kustomization.yaml platform/kyverno/guard.yaml platform/kyverno-policies/kustomization.yaml \
         platform/egress-proxy/kyverno-env.conf scripts/kyverno-probe-exception.sh; do
  [ -f "$GITOPS/$f" ] || stop "zen-gitops has no $f (ZPP-41 steps 1 to 3)"
done
kubectl kustomize "$GITOPS/platform/kyverno-env/dev" > "$EV/00-kyverno.yaml" 2>&1 || { tail -5 "$EV/00-kyverno.yaml" | mask; stop "platform/kyverno-env/dev does not build"; }
kubectl kustomize "$GITOPS/platform/kyverno-policies" > "$EV/00-policy.yaml" 2>&1 || { tail -5 "$EV/00-policy.yaml" | mask; stop "platform/kyverno-policies does not build"; }
grep -q "value: $KYVERNO_PROXY_URL" "$EV/00-kyverno.yaml" || stop "Kyverno's HTTPS_PROXY is not squid's port 3129"
grep -qF 'api.ecr.us-east-1.amazonaws.com' "$EV/00-kyverno.yaml" || stop "Kyverno's NO_PROXY in dev does not list ECR (the interface endpoints)"
grep -q '^  name: kyverno-stays-up$' "$EV/00-kyverno.yaml" || stop "the guard kyverno-stays-up is not in the dev build"
grep -q '^  name: zen-pharma-signed-images$' "$EV/00-policy.yaml" || stop "the policy zen-pharma-signed-images is not in the build"
bash "$GITOPS/scripts/kyverno-probe-exception.sh" inventory "$PROBE_PODS" "$PG_IMAGE,$AWSCLI_IMAGE" > "$EV/00-exception.yaml" 2> "$EV/00-exception.err" \
  || { show "$EV/00-exception.err"; stop "the session exception refuses the probe images or names (images must be full references pinned by digest, e.g. docker.io/library/...)"; }
pass "Kyverno, its guard and the policy build from zen-gitops; Kyverno uses squid's port 3129 and the ECR endpoints; the session exception accepts the probe pods and images"
acct=$(aws sts get-caller-identity --query Account --output text) || stop "sts"
reg="$acct.dkr.ecr.$AWS_REGION.amazonaws.com"; unset acct
C=$("$BACKEND/security/publish/install-cosign.sh" "$HOME/zpp-proof/cosign-v3.1.4" < /dev/null | tail -1) || stop "cosign install or verify failed"
aws ecr get-login-password < /dev/null | docker login --username AWS --password-stdin "$reg" > /dev/null 2>&1 || stop "ECR login"
id="https://github.com/abdurahim50/zen-pharma-backend/.github/workflows/inventory-ci.yml@refs/heads/main"
ref="$reg/zen-pharma/inventory-service@$INVENTORY_DIGEST"
"$C" verify --certificate-identity "$id" --certificate-oidc-issuer https://token.actions.githubusercontent.com "$ref" > "$EV/00-verify.log" 2>&1 \
  && "$C" verify-attestation --type cyclonedx --certificate-identity "$id" --certificate-oidc-issuer https://token.actions.githubusercontent.com "$ref" > "$EV/00-attest.log" 2>&1
s=$?
# What Kyverno reads (ADR-011): Cosign 3 bundles attached as OCI referrers.
# The ECR token goes to curl on stdin (a config line), never on a command line.
{ printf 'user = "AWS:%s"\n' "$(aws ecr get-login-password < /dev/null)"; } \
  | curl -fsS -K - -H 'Accept: application/vnd.oci.image.index.v1+json' \
      "https://$reg/v2/zen-pharma/inventory-service/referrers/$INVENTORY_DIGEST" > "$EV/00-referrers.json" 2> "$EV/00-referrers.err"
r=$?
docker logout "$reg" > /dev/null 2>&1; unset reg ref
[ "$s" -eq 0 ] || stop "image ${INVENTORY_DIGEST:7:12} does not verify for inventory-ci on main"
[ "$r" -eq 0 ] || { show "$EV/00-referrers.err"; stop "cannot list the image's OCI referrers in ECR"; }
nb=$(jq '[.manifests[]? | select((.artifactType // "") | test("sigstore\\.bundle"))] | length' "$EV/00-referrers.json")
[ "${nb:-0}" -ge 2 ] || stop "image ${INVENTORY_DIGEST:7:12} has ${nb:-0} Sigstore bundle(s) in OCI referrers (want 2: signature and SBOM): Kyverno would refuse it; pin an image from a current main build"
pass "image ${INVENTORY_DIGEST:7:12}: signature and SBOM attestation verify; $nb Sigstore bundles in OCI referrers (what Kyverno reads)"

echo "== nothing paid is running"
c=$(aws eks list-clusters --query 'length(clusters)' --output text) || stop "aws eks list-clusters failed"
r=$(aws rds describe-db-instances --query 'length(DBInstances)' --output text) || stop "aws rds describe-db-instances failed"
[ "$c" = 0 ] && [ "$r" = 0 ] || stop "EKS or RDS already running (eks=$c rds=$r)"
pass "no EKS cluster or RDS instance running"
echo "Cost: about 2 h 30 at most (EKS, RDS db.t4g.small, NAT, and 2 ECR interface endpoints in 2 zones);"
echo "      the runbook gives the estimate. Next: CONFIRM_HOME_NETWORK=yes bash S1-deploy.sh"
