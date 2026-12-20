#!/usr/bin/env bash
# S2: connect; check both Pod Identity associations; capacity check against a
# threshold fixed before the session (Argo CD core added to it). No database
# connection here.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S1B_DONE:-}" ] || stop "run S1b first"
same_network
D="$INFRA/envs/dev"
save CLUSTER "$(terraform -chdir="$D" output -raw eks_cluster_name)" || stop "terraform output"
save PGHOST "$(terraform -chdir="$D" output -raw rds_endpoint | cut -d: -f1)"
save SECRET_ARN "$(terraform -chdir="$D" output -raw rds_master_user_secret_arn)"
# No Terraform output for the database name; it is fixed in ADR-005 and checked in S3.
save DB_NAME pharmadb
[ -n "$CLUSTER" ] && [ -n "$PGHOST" ] && [ -n "$SECRET_ARN" ] || stop "empty terraform outputs"
aws eks update-kubeconfig --name "$CLUSTER" > /dev/null || stop "update-kubeconfig"
for _ in $(seq 1 30); do [ "$(kubectl get nodes --no-headers 2>/dev/null | wc -l)" -gt 0 ] && break; sleep 10; done
kubectl wait --for=condition=Ready nodes --all --timeout=300s > "$EV/02-nodes.txt" 2>&1 || { show "$EV/02-nodes.txt"; stop "nodes not Ready"; }
pass "nodes Ready: $(grep -c 'condition met' "$EV/02-nodes.txt"); server $(kubectl version -o json | jq -r .serverVersion.gitVersion)"

echo "== Pod Identity associations"
aws eks list-pod-identity-associations --cluster-name "$CLUSTER" > "$EV/02-associations.json" || stop "list associations"
got=$(jq -r '[.associations[] | "\(.namespace)/\(.serviceAccount)"] | sort | join(" ")' "$EV/02-associations.json")
[ "$got" = "inventory/inventory inventory/inventory-migrate kyverno/kyverno-admission-controller" ] \
  || stop "associations are '$got', expected inventory/inventory, inventory/inventory-migrate and kyverno/kyverno-admission-controller"
pass "exactly three associations: inventory/inventory, inventory/inventory-migrate, kyverno/kyverno-admission-controller (ZPP-107)"

echo "== network policy enforcement on (ADR-008)"
# The add-on setting as EKS reports it, then the agent it turns on. Without
# the agent the chart's policies would be ignored silently, and S7's blocked
# results could not be trusted.
aws eks describe-addon --cluster-name "$CLUSTER" --addon-name vpc-cni --query 'addon.configurationValues' --output text > "$EV/02-vpc-cni-config.json" || stop "describe-addon vpc-cni"
jq -e '.enableNetworkPolicy == "true"' "$EV/02-vpc-cni-config.json" > /dev/null 2>&1 || { show "$EV/02-vpc-cni-config.json"; stop "vpc-cni add-on configuration does not set enableNetworkPolicy to \"true\""; }
kubectl -n kube-system rollout status ds/aws-node --timeout=300s > /dev/null 2>&1 || stop "aws-node DaemonSet not rolled out"
kubectl -n kube-system get ds aws-node -o json > "$EV/02-aws-node.json" || stop "read aws-node"
agent=$(jq -r '.spec.template.spec.containers[] | select(.name == "aws-eks-nodeagent") | .args // [] | join(" ")' "$EV/02-aws-node.json")
if ! grep -qE '(^| )--enable-network-policy=true( |$)' <<< "$agent"; then
  jq -r '.spec.template.spec.containers[] | "\(.name): \(.args // [] | join(" "))"' "$EV/02-aws-node.json" | mask
  stop "the aws-node network policy agent is not running with --enable-network-policy=true"
fi
why=$(mode_is standard "$EV/02-mode") || stop "$why (a new cluster starts in standard; ADR-008 amendment)"
pass "vpc-cni configuration enableNetworkPolicy=true; aws-node rolled out with its network policy agent enabled; mode standard"

echo "== the kubernetes Service is the address the platform policies name (ZPP-91)"
[ "$(kubectl get svc kubernetes -n default -o jsonpath='{.spec.clusterIP}')" = "$API_IP" ] || stop "the kubernetes Service is not the first address of the pinned Service CIDR"
pass "kubernetes Service at the first address of the pinned Service CIDR"

echo "== CoreDNS policies from zen-gitops platform/kube-system-env/dev, before anything needs DNS (ZPP-91)"
kubectl apply -k "$GITOPS/platform/kube-system-env/dev" > "$EV/02-coredns-policies.txt" 2>&1 || { tail -5 "$EV/02-coredns-policies.txt" | mask; stop "CoreDNS policies"; }
[ "$(kubectl -n kube-system get networkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort | paste -sd,)" = "coredns-egress,coredns-ingress" ] \
  || stop "kube-system does not hold exactly coredns-egress and coredns-ingress"
# The CoreDNS pods are isolated now: an outside name proves the egress rule to
# the VPC resolver, a Service name proves the API rule (CoreDNS watches
# Services). From a throwaway pod in default, after 30 s for the policies.
# shellcheck source=/dev/null
. "$HOME/zpp-proof/images.env" || stop "images.env missing"
kubectl -n default delete pod dnscheck --ignore-not-found --wait=true > /dev/null
kubectl -n default run dnscheck --image="$PG_IMAGE" --restart=Never --command -- sh -c \
  'sleep 30; nslookup -timeout=5 github.com > /dev/null 2>&1 && echo outside=ok || echo outside=fail; nslookup -timeout=5 kubernetes.default.svc.cluster.local > /dev/null 2>&1 && echo service=ok || echo service=fail' > /dev/null || stop "dnscheck pod"
kubectl -n default wait --for=jsonpath='{.status.phase}'=Succeeded pod/dnscheck --timeout=150s > /dev/null 2>&1 || stop "dnscheck did not finish"
kubectl -n default logs dnscheck > "$EV/02-dnscheck.txt" 2>&1; kubectl -n default delete pod dnscheck --wait=false > /dev/null 2>&1
show "$EV/02-dnscheck.txt"
[ "$(paste -sd, "$EV/02-dnscheck.txt")" = "outside=ok,service=ok" ] || stop "CoreDNS does not answer under its policies: the dev egress rule (resolver or API server) is wrong"
pass "CoreDNS answers outside names and Service names under its own policies (dev egress rule proven)"

echo "== capacity (E7 [Std]); threshold fixed before the session"
# Need: the largest workload (250m CPU, 512Mi) must fit on one node, and the
# cluster must have room for the Job, the Deployment, a probe, Argo CD core
# (application controller, repo server, redis), the egress proxy (50m,
# 64Mi; ZPP-100) and Kyverno's admission controller (100m, 128Mi; ZPP-41)
# at once: 1400m CPU, 2752Mi.
kubectl get nodes -o json > "$EV/02-nodes.json" || stop "read nodes"
kubectl get pods -A -o json > "$EV/02-pods.json" || stop "read pods"
python3 - "$EV/02-nodes.json" "$EV/02-pods.json" > "$EV/02-capacity.txt" <<'PY' || { show "$EV/02-capacity.txt"; stop "capacity below the threshold"; }
import json, sys
def cpu(v): return int(v[:-1]) if v.endswith("m") else int(float(v) * 1000)
def mem(v):
    u = {"Ki": 1/1024, "Mi": 1, "Gi": 1024, "K": 1/1048.576, "M": 1/1.048576, "G": 1000/1.048576}
    for s, f in u.items():
        if v.endswith(s): return float(v[:-len(s)]) * f
    return float(v) / 1048576
nodes = {n["metadata"]["name"]: [cpu(n["status"]["allocatable"]["cpu"]), mem(n["status"]["allocatable"]["memory"])] for n in json.load(open(sys.argv[1]))["items"]}
for p in json.load(open(sys.argv[2]))["items"]:
    n = p["spec"].get("nodeName")
    if n not in nodes or p["status"].get("phase") in ("Succeeded", "Failed"): continue
    for c in p["spec"]["containers"]:
        r = c.get("resources", {}).get("requests", {})
        nodes[n][0] -= cpu(r.get("cpu", "0m")); nodes[n][1] -= mem(r.get("memory", "0"))
free = list(nodes.values())
for i, (c, m) in enumerate(free): print(f"node {i + 1}: free {c}m CPU, {m:.0f}Mi memory")
tc, tm = sum(c for c, _ in free), sum(m for _, m in free)
print(f"total free: {tc}m CPU, {tm:.0f}Mi")
ok = max(c for c, _ in free) >= 250 and max(m for _, m in free) >= 512 and tc >= 1400 and tm >= 2752
print("capacity: " + ("ok" if ok else "BELOW THRESHOLD"))
sys.exit(0 if ok else 1)
PY
show "$EV/02-capacity.txt"
pass "capacity above the threshold"

save S2_DONE "$(now)"
echo "Next: bash S3-users.sh"
elapsed
