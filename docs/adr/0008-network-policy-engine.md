# ADR-008: Network policy enforcement on EKS

- Status: Accepted
- Date: 2026-12-15
- Deciders: Platform Engineering

## Context

Pods on the dev cluster can reach every other pod and the internet. ZPP-39 adds default-deny Kubernetes NetworkPolicies to the shared chart (zen-gitops `charts/zen-service`): each service may reach only DNS, its database on 5432 and, on EKS, the Pod Identity agent. A NetworkPolicy does nothing unless the network plugin enforces it, so this ADR chooses the engine. It is written before the infrastructure change.

Constraints: the cluster already runs the managed `vpc-cni` add-on at v1.22.4 on Amazon Linux 2023 nodes (ADR-004); the budget is $30 a month; every control must be provable on kind for free before a paid session.

## Decision

1. **Engine: the Amazon VPC CNI's network policy agent**, turned on with the add-on configuration `{"enableNetworkPolicy": "true"}` in `modules/eks/addons.tf`. AWS requires VPC CNI 1.21.0 or later for standard and admin network policies and Linux kernel 5.10 or later; v1.22.4 on Amazon Linux 2023 meets both. No new component, nothing extra to pin, scan or upgrade.
2. **Mode: standard.** In standard mode a new pod starts with all traffic allowed until its policies are applied. Strict mode (`NETWORK_POLICY_ENFORCING_MODE=strict` in `aws-node`) starts every pod denied, but then every pod in the cluster, CoreDNS included, needs its own policy. Standard mode is accepted for dev (see Consequences).
3. **Policies live in the chart**, sync wave -2, before the migration Job and the Deployment: `default-deny-all` (every pod, both directions), `allow-dns` (CoreDNS in `kube-system`, 53), `allow-database` (5432 to the database subnets), `allow-pod-identity` (the agent's link-local address, a single /32, on 80). No ingress allow: kubelet probes and `port-forward` come from the pod's node, which Kubernetes always allows.
4. **No internet egress for services.** Pods get AWS credentials from the EKS Pod Identity agent (link-local) and sign the IAM database token locally; nothing else is needed. The session proves it.
5. **Instance metadata: blocked twice.** Nodes already allow one IMDS hop (pods cannot reach it, ADR-004); default-deny egress also never allows the instance metadata address. AWS: pods using EKS Pod Identity do not use EC2 IMDS.
6. **Rehearsal engine: kind's default network plugin**, which enforces standard NetworkPolicies since kind v0.24 (kube-network-policies).

### Options considered

| Option | Verdict |
|---|---|
| **VPC CNI network policy agent, standard mode** (chosen) | Built into the add-on we run; one setting |
| VPC CNI, strict mode | Closes the start-up window, but every pod including system pods needs a policy; revisit before prod |
| Calico or Cilium | DNS-name rules and richer policy, but an extra component beside the VPC CNI to pin, scan and upgrade |

## Consequences

- **Accepted risk (standard mode):** for the first moments of a pod's life its traffic is not yet restricted. Mitigations: the policies are in place before the pods start (wave -2), the app has no ingress path from outside the cluster, and the nodes limit IMDS to one hop. Revisit strict mode with the prod design.
  - **Measured on EKS, 2026-12-15:** from a new pod, TCP to the internet and to the instance metadata service opened at start; 45 seconds later both were dropped. The window is real and reaches IMDS by TCP; whether an IMDSv2 token reply reaches a pod in it was not tested. Closing it before prod (strict mode, token test) is ZPP-91.
- Enforcement adds the network policy agent to the `aws-node` DaemonSet on existing nodes: no new cost.
- The agent runs as the `aws-eks-nodeagent` container in the `aws-node` DaemonSet, with `--enable-network-policy=true` when the setting is on (seen on EKS 1.37, vpc-cni v1.22.4).
- AWS documents limits for the agent (supported node types and kernels, among others); re-read them before any change of node type.
- Argo CD's own namespace is not yet covered: ZPP-90.

## Verification

- CI (zen-gitops): `ci/check-netpol.py` on every chart render: one real default-deny, no allow rule without peers or ports, ipBlocks private or the Pod Identity agent; negative tests for each.
- kind rehearsal (zen-gitops, 22/22 on 2026-12-15): from a restricted test pod in the inventory namespace the database answers, another namespace's service and the internet are blocked.
- EKS session (2026-12-15, ZPP-39): the inventory pods start and pass their probes under the policies; the IAM database login works; after the policies apply, a test pod cannot reach the internet, another namespace or the instance metadata service; a control pod with no policy reaches all three. See `docs/runbooks/netpol-dev-session.md`.

## Sources

Checked 2026-12-15:

- [Amazon EKS: limit pod traffic with Kubernetes network policies](https://docs.aws.amazon.com/eks/latest/userguide/cni-network-policy.html)
- [Amazon EKS: configure network policies on the VPC CNI](https://docs.aws.amazon.com/eks/latest/userguide/cni-network-policy-configure.html)
- [Amazon EKS: how Pod Identity works](https://docs.aws.amazon.com/eks/latest/userguide/pod-id-how-it-works.html)
- [Kubernetes: Network Policies](https://kubernetes.io/docs/concepts/services-networking/network-policies/)
- [kind v0.24.0 release notes](https://github.com/kubernetes-sigs/kind/releases/tag/v0.24.0)
