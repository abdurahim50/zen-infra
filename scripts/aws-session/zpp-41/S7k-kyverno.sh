#!/usr/bin/env bash
# S7k (ZPP-41, ADR-011): Kyverno on dev EKS, after the regression in S7.
#   1. where the API server calls the webhook from: the subnets of the EKS
#      control-plane interfaces, saved locally (never printed) to narrow the
#      dev webhook ingress rule later in zen-gitops
#   2. every pod in inventory was admitted under the policy: Argo CD's Job
#      and Deployment were created after it, and every image there is one of
#      ours by digest or a named probe pod's
#   3. the admission matrix with real images (server-side dry runs): our
#      images admitted, each in its place; a tag, another service's digest, a
#      public image and a public init container refused; kube-system out of
#      scope; the exception admits only its pinned images
#   4. registry credentials: the read-only Pod Identity role through
#      Kyverno's AWS helper, no pull Secret
#   5. the guard: Kyverno cannot be scaled to 0 or deleted
#   6. fail closed: a Kyverno outage (nodes cordoned, its pod deleted; the
#      replica count stays 1) keeps every webhook, refuses our signed image,
#      leaves running pods alone and kube-system working; then it recovers
#   7. Kyverno's network path from squid's log: Sigstore TUF and ECR's layer
#      bucket through squid, ECR itself through the interface endpoints
#   8. the session exception deleted, and the probe pods refused again
# Safe to run again: the nodes are uncordoned on exit, also on a stop.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S7_DONE:-}" ] || stop "run S7 first"
need_cluster
# shellcheck source=/dev/null
. "$P/image.env" || stop "$P/image.env missing"
CORDONED=no
uncordon_all() {
  [ "$CORDONED" = yes ] || return 0
  if kubectl get nodes -o jsonpath='{.items[*].metadata.name}' | xargs -r kubectl uncordon > /dev/null 2>&1; then echo "nodes uncordoned"
  else echo "UNCORDON FAILED: run kubectl uncordon on every node now"; fi
}
trap uncordon_all EXIT

echo "== 1. where the API server calls the webhook from (saved, not printed)"
aws ec2 describe-network-interfaces --filters "Name=description,Values=Amazon EKS $CLUSTER" \
  --query 'NetworkInterfaces[].SubnetId' --output text > "$EV/07k-eni-subnets.txt" 2>&1 || stop "describe the EKS control-plane interfaces"
mapfile -t subnets < <(tr '\t' '\n' < "$EV/07k-eni-subnets.txt" | grep . | sort -u)
[ "${#subnets[@]}" -ge 1 ] || stop "no EKS control-plane interface found"
n_eni=$(tr '\t' '\n' < "$EV/07k-eni-subnets.txt" | grep -c .)
aws ec2 describe-subnets --subnet-ids "${subnets[@]}" --query 'Subnets[].CidrBlock' --output text 2> /dev/null \
  | tr '\t' '\n' | sort -u > "$P/webhook-sources.txt" || stop "describe the subnets"
chmod 600 "$P/webhook-sources.txt"
[ -s "$P/webhook-sources.txt" ] || stop "no subnet range read"
pass "$n_eni control-plane interfaces in ${#subnets[@]} subnet(s); their ranges saved to $P/webhook-sources.txt for the zen-gitops follow-up (not printed)"

echo "== 2. every pod in inventory was admitted under the policy"
[ -n "${KV_POLICY_AT:-}" ] || stop "KV_POLICY_AT missing: S4 did not record when the policy was created"
for o in job/inventory-migrate deploy/inventory; do
  at=$(kubectl -n inventory get "$o" -o jsonpath='{.metadata.creationTimestamp}' 2> /dev/null)
  [ -n "$at" ] || stop "$o not found"
  [[ $KV_POLICY_AT < $at ]] || stop "$o ($at) was created before the policy ($KV_POLICY_AT)"
done
pass "the policy ($KV_POLICY_AT) existed before Argo CD created the migration Job and the Deployment"
kubectl -n inventory get pods -o json > "$EV/07k-inventory-pods.json" || stop "read inventory pods"
bad=$(jq -r --arg d "$INVENTORY_DIGEST" --arg probes ",$PROBE_PODS," '.items[] | .metadata.name as $n |
  [.spec.containers[], (.spec.initContainers // [])[]] | map(.image) |
  select(any(.[]; endswith("/zen-pharma/inventory-service@" + $d) | not) and ($probes | contains("," + $n + ",") | not)) | $n' "$EV/07k-inventory-pods.json")
[ -z "$bad" ] || stop "pods in inventory with an image that is neither ours by digest nor a named probe's: $(paste -sd' ' <<< "$bad")"
ready=$(kubectl -n inventory get deploy inventory -o jsonpath='{.status.readyReplicas}')
[ "${ready:-0}" -ge 1 ] || stop "inventory has no ready pod"
pass "every pod in inventory runs inventory-service@${INVENTORY_DIGEST:7:12} or is a named probe; $ready ready inventory pod(s)"

echo "== 3. the admission matrix with real images (server-side dry runs)"
acct=$(aws sts get-caller-identity --query Account --output text) || stop "sts"
REG="$acct.dkr.ecr.$AWS_REGION.amazonaws.com"; unset acct
newest() {
  aws ecr describe-images --repository-name "zen-pharma/$1" --filter tagStatus=TAGGED \
    --query 'sort_by(imageDetails, &imagePushedAt)[-1].imageDigest' --output text 2> /dev/null
}
NOTIF=$(newest notification-service); UI=$(newest pharma-ui)
[[ $NOTIF =~ ^sha256:[0-9a-f]{64}$ && $UI =~ ^sha256:[0-9a-f]{64}$ ]] || stop "cannot read the newest notification-service and pharma-ui digests"
kubectl apply -f - > /dev/null <<'NS' || stop "notification namespace"
apiVersion: v1
kind: Namespace
metadata:
  name: notification
  labels:
    zen-pharma.io/session: zpp-41
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
NS
INV="$REG/zen-pharma/inventory-service@$INVENTORY_DIGEST"
ZERO="docker.io/library/busybox@sha256:$(printf '%064d' 0)"
m() {  # m <want> <description> <kv_dry args...>
  local want=$1 what=$2 why; shift 2
  why=$(kv_expect "$want" 60 "$@") || stop "$what: want $want, got $why"
  pass "$what: $want"
}
m admitted "inventory-service as deployed, in inventory" inventory kv-t1 "$INV"
m admitted "notification-service, newest main image, in notification" notification kv-t2 "$REG/zen-pharma/notification-service@$NOTIF"
m admitted "pharma-ui, newest main image, in inventory (the signer follows the repository)" inventory kv-t3 "$REG/zen-pharma/pharma-ui@$UI"
m policy "inventory-service by tag" inventory kv-t4 "$REG/zen-pharma/inventory-service:latest"
m policy "notification-service's digest under inventory-service" inventory kv-t5 "$REG/zen-pharma/inventory-service@$NOTIF"
m policy "a public image by digest, not a probe" inventory kv-t6 "$PG_IMAGE"
m policy "a public init container beside our image" inventory kv-t7 "$INV" init "$PG_IMAGE"
m admitted "a public image in kube-system (out of scope)" kube-system kv-t8 "$PG_IMAGE"
if kubectl -n kyverno get policyexceptions.policies.kyverno.io session-probes > /dev/null 2>&1; then
  m policy "a named probe pod with an image the exception does not list" inventory c-inventory "$ZERO"
else echo "  (the session exception was already deleted by an earlier run)"; fi

echo "== 4. registry credentials: Pod Identity through Kyverno's AWS helper"
role=$(terraform -chdir="$INFRA/envs/dev" output -raw kyverno_pod_role_name 2> /dev/null) || stop "terraform output kyverno_pod_role_name"
aws eks list-pod-identity-associations --cluster-name "$CLUSTER" --namespace kyverno --service-account kyverno-admission-controller \
  --query 'associations[0].associationId' --output text > "$EV/07k-assoc-id.txt" 2>&1 || stop "list Kyverno's association"
arn=$(aws eks describe-pod-identity-association --cluster-name "$CLUSTER" --association-id "$(< "$EV/07k-assoc-id.txt")" \
  --query 'association.roleArn' --output text 2> /dev/null) || stop "describe Kyverno's association"
[[ $arn == *":role/$role" ]] || stop "Kyverno's association does not name $role"
unset arn
kpod=$(kubectl -n kyverno get pod -l app.kubernetes.io/name=kyverno-admission-controller -o jsonpath='{.items[0].metadata.name}')
kubectl -n kyverno get pod "$kpod" -o json > "$EV/07k-kyverno-pod.json" || stop "read Kyverno's pod"
why=$(kv_pod_identity "$EV/07k-kyverno-pod.json") || stop "$why"
kubectl get imagevalidatingpolicies.policies.kyverno.io zen-pharma-signed-images -o json \
  | jq -e '.spec.credentials | (.providers == ["amazon"]) and ((.secrets // []) | length == 0)' > /dev/null \
  || stop "the policy's registry credentials are not the AWS helper alone"
[ -z "$(kubectl -n kyverno get secret --field-selector type=kubernetes.io/dockerconfigjson -o name 2> /dev/null)" ] || stop "a pull Secret exists in kyverno"
pass "association kyverno/kyverno-admission-controller -> $role; the pod has the agent's URI and token, no pull Secret; the policy uses the AWS helper only (ECR answered: our images were admitted in 3)"

echo "== 5. the guard kyverno-stays-up (native policy, no webhook)"
guard_refuses() {
  if kubectl "$@" > "$EV/07k-guard.out" 2>&1; then say "allowed: $(head -1 "$EV/07k-guard.out")"; return 1; fi
  grep -q 'kyverno-stays-up' "$EV/07k-guard.out" || { head -2 "$EV/07k-guard.out" | mask | cut -c1-220; return 1; }
}
# Server dry runs: admission (the guard included) decides, nothing changes
# even if the guard failed (scaled to 0, Kyverno deletes its own webhooks).
guard_refuses -n kyverno scale deployment/kyverno-admission-controller --replicas=0 --dry-run=server || stop "scaling Kyverno to 0 was not refused by the guard"
guard_refuses -n kyverno delete deployment kyverno-admission-controller --dry-run=server || stop "deleting Kyverno's Deployment was not refused"
guard_refuses delete namespace kyverno --dry-run=server || stop "deleting the kyverno namespace was not refused"
[ "$(kubectl -n kyverno get deploy kyverno-admission-controller -o jsonpath='{.spec.replicas}')" = 1 ] || stop "Kyverno no longer has 1 replica"
pass "scale to 0, Deployment delete and namespace delete refused by kyverno-stays-up (server dry runs); still 1 replica"

echo "== 6. fail closed: a Kyverno outage (nodes cordoned, its pod deleted; replicas stay 1)"
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o json | kv_webhook_lines > "$EV/07k-webhooks-up.txt" || stop "read webhooks"
kip=$(kubectl -n kyverno get pod "$kpod" -o jsonpath='{.status.podIP}')
[ -n "$kip" ] || stop "Kyverno's pod has no IP"
inv_ready=$ready
CORDONED=yes
kubectl get nodes -o jsonpath='{.items[*].metadata.name}' | xargs kubectl cordon > /dev/null || stop "cordon"
kubectl -n kyverno delete pod "$kpod" --wait=true --timeout=120s > /dev/null || stop "delete Kyverno's pod"
unready() { [ -z "$(kubectl -n kyverno get endpointslices -l kubernetes.io/service-name=kyverno-svc -o jsonpath='{range .items[*].endpoints[?(@.conditions.ready==true)]}{.addresses[0]}{end}' 2> /dev/null)" ]; }
ok=no; for _ in $(seq 1 24); do unready && { ok=yes; break; }; sleep 5; done
[ "$ok" = yes ] || stop "kyverno-svc still has a ready endpoint"
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o json | kv_webhook_lines > "$EV/07k-webhooks-down.txt" || stop "read webhooks"
cmp -s "$EV/07k-webhooks-up.txt" "$EV/07k-webhooks-down.txt" || { diff "$EV/07k-webhooks-up.txt" "$EV/07k-webhooks-down.txt" | grep '^[<>]' | mask | cut -c1-220; stop "a webhook changed or disappeared during the outage"; }
pass "no ready Kyverno endpoint; all $(grep -c . "$EV/07k-webhooks-up.txt") admission webhooks still in place"
m down "Kyverno down: our signed image in inventory" inventory kv-t9 "$INV"
m admitted "Kyverno down: kube-system" kube-system kv-t10 "$PG_IMAGE"
[ "$(kubectl -n inventory get deploy inventory -o jsonpath='{.status.readyReplicas}')" = "$inv_ready" ] || stop "running inventory pods were affected by the outage"
pass "running inventory pods untouched ($inv_ready ready)"

echo "== 7. Kyverno's network path (squid's log; its tunnels closed with its pod)"
kubectl -n egress-proxy logs deploy/squid > "$EV/07k-squid.log" 2>&1 || stop "read squid's log"
kv_tunnels "$EV/07k-squid.log" "$kip" > "$EV/07k-kyverno-tunnels.txt"
mask < "$EV/07k-kyverno-tunnels.txt" | sed 's/^/    /'
why=$(kv_path_ok "$EV/07k-kyverno-tunnels.txt") || stop "Kyverno's path: $why"
pass "Kyverno reached Sigstore TUF and ECR's layer bucket only through squid; nothing refused; no ECR name through squid (the interface endpoints, NO_PROXY)"
unset kip

kubectl get nodes -o jsonpath='{.items[*].metadata.name}' | xargs kubectl uncordon > /dev/null || stop "uncordon"
CORDONED=no
kubectl -n kyverno rollout status deploy/kyverno-admission-controller --timeout=300s > /dev/null 2>&1 || stop "Kyverno did not come back"
m admitted "Kyverno back: our signed image in inventory (polled)" inventory kv-t11 "$INV"

echo "== 8. the session exception: deleted, and the probe pods refused again"
# The full resource name: "policyexception" alone resolves to Kyverno's
# deprecated kyverno.io kind (REH-41 v2: NotFound).
kubectl -n kyverno delete policyexceptions.policies.kyverno.io session-probes --ignore-not-found > /dev/null || stop "delete the exception"
why=$(kv_expect policy 90 inventory c-inventory "$PG_IMAGE" init "$AWSCLI_IMAGE") || stop "a probe pod is still admitted after the exception was deleted: $why"
[ -z "$(kubectl get policyexceptions.policies.kyverno.io -A -o name 2> /dev/null)" ] || stop "a PolicyException is left"
[ -z "$(kubectl get policyexceptions.kyverno.io -A -o name 2> /dev/null)" ] || stop "a deprecated kyverno.io PolicyException exists"
pass "no PolicyException left; the named probe pod is refused again"
save S7K_DONE "$(now)"
echo "Next: bash S8-evidence.sh"
elapsed
