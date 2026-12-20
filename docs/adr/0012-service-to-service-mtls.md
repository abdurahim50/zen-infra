# ADR-012: Service-to-service mTLS: Istio ambient, adopted at the first service-to-service call

Status: Accepted (2026-12-20, ZPP-40). Not built yet: the adoption trigger
below has not fired.

## Context

Traffic between pods on the dev cluster is neither authenticated nor
encrypted by the platform. Today that protects nothing that is exposed:

- Only one application service runs (inventory). It calls no other
  service. Its only network peer is PostgreSQL on RDS, over TLS with
  `verify-full` and IAM database authentication (ADR-005, ZPP-95).
- NetworkPolicies are default-deny in both directions (ADR-008, strict
  mode): inventory may reach DNS, its database subnets and the Pod Identity
  agent, and nothing may reach it.
- Kyverno admits only our signed images in the application namespaces
  (ADR-011).

Six more services are in the backlog (ZPP-54 to ZPP-59), starting with an
API gateway that will call the others. Once services call each other, a
network position inside the cluster would be enough to read or forge that
traffic, and NetworkPolicies decide by pod address, not by workload
identity. How mTLS is done shapes how each new service is built, so the
choice is made now, before the first one lands.

Constraints: two t3.medium nodes (2 vCPU, 4 GiB each) in dev; the Amazon
VPC CNI with its network policy agent (ADR-008); Kyverno in the application
namespaces (ADR-011); a $30 monthly budget; every control proven on kind
first, then in a paid EKS session.

## Threat model

- **Assets:** the data services exchange (stock, orders, later user and
  supplier data); each service's authority to call another.
- **Ways in:** a compromised pod, or a node-level foothold, that reads or
  injects plaintext traffic between pods; a workload that calls a service
  it should not, from an address the NetworkPolicies allow.
- **Top risks:** plaintext east-west traffic; authorization by IP address
  only; certificates managed by hand in each service and left to expire.

## Options

| Option | mTLS by default | Data plane on our nodes | Fit with our controls | Verdict |
|---|---|---|---|---|
| **A. Istio ambient** (ztunnel per node, istio-cni, istiod) | Yes, for every pod in a namespace labelled for ambient; L4 identity (SPIFFE) and L4 AuthorizationPolicy without sidecars; L7 only where a waypoint is added | One ztunnel and one istio-cni pod per node, one istiod; nothing added to application pods | No proxy image in the application pods, so the Kyverno policy is untouched. Chained with the VPC CNI. NetworkPolicies must allow HBONE (TCP 15008) and kubelet probes from the probe SNAT address | **Chosen, adopted at the trigger** |
| B. Istio sidecar | Yes | An Envoy sidecar in every application pod | The sidecar image runs in the application namespaces: Kyverno would need an exception or Istio images signed by us | Rejected: per-pod cost on small nodes, and a hole in ADR-011 |
| C. Linkerd | Yes, automatic | A proxy sidecar in every application pod | Same Kyverno problem as B. Stable builds now come from vendor distributions (Buoyant's is free for small organizations); the open-source project publishes edge builds | Rejected: sidecar cost and Kyverno exception, plus a release channel we would have to depend on |
| D. TLS in each application | Only if every service does it right | None | No platform identity; each service loads, rotates and checks certificates itself | Rejected: errors spread across seven codebases |
| E. Hardware in-transit encryption (Nitro instance types that encrypt between instances) | Encryption only, no identity or authorization | None | Depends on node type; t3 support not confirmed | Not a substitute; may complement A in prod. Check node types in the prod design |
| F. No mTLS | No | None | NetworkPolicies and TLS to RDS only | Accepted only until the trigger |

## Decision

1. **Target: Istio ambient mode** for the application namespaces, L4 only
   at first (ztunnel: mTLS, workload identity, L4 AuthorizationPolicy). A
   waypoint (L7) is added only for a service that needs L7 policy, by a
   later decision.
2. **Adopted at the trigger, not before.** The trigger is the first
   workload in an application namespace that calls another service (the
   API gateway, ZPP-54, as planned), or the prod design, whichever comes
   first. Until then nothing is installed, and the compensating controls
   below stand.
3. **When adopted, it is built the way Kyverno was (ADR-011):**
   - pinned: the then-current Istio minor that supports our EKS version,
     rendered from the official Helm charts (`base`, `istiod`, `cni`,
     `ztunnel`) with the ambient profile, vendored in zen-gitops, images
     by digest, applied by the session bootstrap before Argo CD's apps;
   - sized for t3.medium: istiod's chart default request (500m CPU, 2 GiB)
     is set down to fit beside the current workloads, and the capacity
     threshold in the session's S2 grows accordingly;
   - `istio-system` gets its own default-deny NetworkPolicies (strict mode
     needs them) and Pod Security as strict as the components allow;
   - the chart's NetworkPolicies gain HBONE (TCP 15008) between meshed
     pods and ingress from the kubelet probe SNAT address that ambient
     uses (Istio's default link-local address, named on its NetworkPolicy
     page; no literal address in this public repository);
   - `PeerAuthentication` with mTLS `STRICT` in each application
     namespace, so plaintext between meshed pods is refused;
   - one L4 `AuthorizationPolicy` per service: only the named callers'
     service accounts, deny by default.
4. **Proof before the first paid use:** on kind (ambient runs there):
   - a meshed call succeeds and is mTLS;
   - a plaintext call from an unmeshed pod is refused;
   - a meshed caller not named in the AuthorizationPolicy is refused;
   - probes still pass under default-deny.

   Then on EKS: the same, plus probes under the VPC CNI's policy agent in
   strict mode. Kind cannot prove that, because its policy engine differs.

## Compensating controls until the trigger

- NetworkPolicies default-deny in both directions, strict mode (ADR-008);
  no ingress to application pods.
- TLS `verify-full` and IAM authentication to RDS (ADR-005).
- Only signed images run in the application namespaces (ADR-011).
- No internet egress for services; IMDS unreachable (ADR-004, ADR-008).

## Consequences

- **Accepted risk until the trigger:** traffic between pods is not
  encrypted or authenticated by the platform. It is acceptable while no
  service calls another. The trigger is written into ZPP-54's acceptance
  criteria, so the first caller cannot ship without the mesh.
- **Ambient on the VPC CNI needs care:**
  - **Probes:** ambient rewrites kubelet probes to a link-local address.
    A default-deny policy can then block them unless that address is
    allowed.
  - **Pod security groups:** with security groups for pods,
    `POD_SECURITY_GROUP_ENFORCING_MODE` must be `standard`. We do not use
    them today.
- **Cost when adopted:** one istiod, plus one ztunnel and one istio-cni
  pod per node. There is no per-pod proxy, so the cost grows with nodes,
  not services. On two t3.medium nodes, istiod's requests are the part to
  watch.
- **Learning and evidence:** mTLS between services, workload identity and
  L4 authorization become provable controls, with negative tests like the
  rest.

## Controls (mapped, not certified)

- NIST SP 800-53 SC-8 (transmission confidentiality and integrity):
  mTLS between services, once adopted.
- IA-3 (device identification and authentication): workload identity
  per service account.
- AC-4 (information flow enforcement): NetworkPolicies now; NetworkPolicies
  plus L4 AuthorizationPolicy once adopted.

## Sources (checked 2026-12-20)

- Istio ambient overview: https://istio.io/latest/docs/ambient/overview/
- Ambient and Kubernetes NetworkPolicy (HBONE port 15008, probe SNAT
  address): https://istio.io/latest/docs/ambient/usage/networkpolicy/
- Ambient platform prerequisites (EKS with the VPC CNI):
  https://istio.io/latest/docs/ambient/install/platform-prerequisites
- Istio supported releases: https://istio.io/latest/docs/releases/supported-releases/
- Linkerd releases (edge in the project, stable from distributions):
  https://linkerd.io/releases
- EC2 encryption between instances:
  https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/data-protection.html
