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
[ "$got" = "inventory/inventory inventory/inventory-migrate" ] || stop "associations are '$got', expected inventory/inventory and inventory/inventory-migrate"
pass "exactly two associations: inventory/inventory, inventory/inventory-migrate"

echo "== network policy enforcement on (ADR-008)"
# The add-on setting as EKS reports it, then the agent it turns on. Without
# the agent the chart's policies would be ignored silently, and S7's blocked
# results could not be trusted.
aws eks describe-addon --cluster-name "$CLUSTER" --addon-name vpc-cni --query 'addon.configurationValues' --output text > "$EV/02-vpc-cni-config.json" || stop "describe-addon vpc-cni"
jq -e '.enableNetworkPolicy == "true"' "$EV/02-vpc-cni-config.json" > /dev/null 2>&1 || { show "$EV/02-vpc-cni-config.json"; stop "vpc-cni add-on configuration does not set enableNetworkPolicy to \"true\""; }
kubectl -n kube-system rollout status ds/aws-node --timeout=300s > /dev/null 2>&1 || stop "aws-node DaemonSet not rolled out"
kubectl -n kube-system get ds aws-node -o json > "$EV/02-aws-node.json" || stop "read aws-node"
agent=$(jq -r '.spec.template.spec.containers[] | select(.name == "aws-network-policy-agent") | .args // [] | join(" ")' "$EV/02-aws-node.json")
if ! grep -qE '(^| )--enable-network-policy=true( |$)' <<< "$agent"; then
  jq -r '.spec.template.spec.containers[] | "\(.name): \(.args // [] | join(" "))"' "$EV/02-aws-node.json" | mask
  stop "the aws-node network policy agent is not running with --enable-network-policy=true"
fi
pass "vpc-cni configuration enableNetworkPolicy=true; aws-node rolled out with its network policy agent enabled"

echo "== capacity (E7 [Std]); threshold fixed before the session"
# Need: the largest workload (250m CPU, 512Mi) must fit on one node, and the
# cluster must have room for the Job, the Deployment, a probe and Argo CD core
# (application controller, repo server, redis) at once: 1250m CPU, 2560Mi.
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
ok = max(c for c, _ in free) >= 250 and max(m for _, m in free) >= 512 and tc >= 1250 and tm >= 2560
print("capacity: " + ("ok" if ok else "BELOW THRESHOLD"))
sys.exit(0 if ok else 1)
PY
show "$EV/02-capacity.txt"
pass "capacity above the threshold"

save S2_DONE "$(now)"
echo "Next: bash S3-users.sh"
elapsed
