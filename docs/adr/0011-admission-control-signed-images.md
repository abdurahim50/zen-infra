# ADR-011: Admission control: only signed images run in application namespaces

Status: Accepted (2026-12-19, ZPP-106). Built in ZPP-107 (ECR access) and
ZPP-41 (policy, rehearsal and EKS proof). Amended 2026-12-20 (ZPP-41): see
"Amendment" below, which supersedes Decisions 1, 4 and 5 where they differ.
Proven on dev EKS 2026-12-20: see "EKS proof" below.

## Context

Since ZPP-76 (ADR-003 amendment), CI on `main` publishes each application
image to ECR, signs it with Cosign keyless (GitHub OIDC identity, public
Sigstore) and attests its CycloneDX SBOM. Both are stored as Sigstore
bundles in OCI 1.1 referrers of the image. Nothing in the cluster checks
them: any image a manifest names can run, signed or not, from any registry.

The gate today is the CI pipeline and the ECR push role (ADR-006,
Consequences). A wrong digest in zen-gitops, a manual `kubectl` change or a
compromised Argo CD would run whatever image it names.

## Threat model

| | |
|---|---|
| Asset | What runs in the application namespaces, and the data and AWS access those pods hold (database logins through Pod Identity) |
| Ways in | An image that did not come from our pipeline: pushed by someone else, built from another branch, or from a public registry; a tag that moved; a manifest changed outside Git |
| Top risks | Running code that never passed the tests, scans and review on `main`; running a known vulnerable image without its SBOM on record |
| Out of scope here | A malicious change merged to `main` and signed by the real pipeline (review and branch protection cover it); compromise of GitHub Actions or the public Sigstore service; platform and system namespaces (see Decision 3) |

## Options

**Admission controller**

1. **Kyverno.** CNCF graduated, Kubernetes-native policies. Image checks use
   the ImageValidatingPolicy type (CEL based). Can also hold other
   policies later (Pod Security extras, labels).
2. **Sigstore policy-controller.** Built by the Sigstore project for
   exactly this check; images only, smaller community.
3. **OPA Gatekeeper with Ratify.** Two components to run; more moving parts
   than this needs.

**Kyverno version and policy type**

- **Kyverno 1.20** (November 2026) is the supported release and is tested
  on Kubernetes 1.34 to 1.37 (we run 1.37, ADR-004). 1.20 removed the
  legacy ClusterPolicy and Policy types, which 1.19 had deprecated. Image
  checks are therefore an **ImageValidatingPolicy**. ADR-003's note that
  admission control "must use `type: SigstoreBundle`" described the legacy
  type and is corrected by this ADR.
- **1.19 with the legacy type** would need a rewrite within months.

**How Kyverno reaches ECR**

Pods cannot use the node's instance role: the IMDS hop limit stops them
(ADR-004, ZPP-91), and strict network policy blocks the internet (ADR-008).

1. **Pod Identity role plus ECR interface endpoints.** A read-only role for
   Kyverno's service account; ECR API and ECR DKR interface endpoints in the
   VPC (image layers come from S3 through the existing gateway endpoint),
   so traffic never leaves the VPC. Kyverno's NetworkPolicy allows 443 to
   the endpoints only.
2. **Pod Identity role through the egress proxy.** No endpoint cost, but
   the ECR names join squid's allow-list (ADR-010).
3. **IRSA.** What Kyverno's documentation shows for ECR. Reverses ADR-004's
   choice of Pod Identity.

**Sigstore trusted root**

1. **Pinned.** Sigstore's `trusted_root.json` (Fulcio CA, Rekor keys)
   pinned by hash in zen-gitops and given to the policy; updated by pull
   request when Sigstore rotates its keys. Keyless bundles carry the Rekor
   inclusion proof, so verification needs no call to Sigstore.
2. **Online TUF.** Kyverno fetches the root from Sigstore's TUF repository
   through the proxy: always current, one more allowed name and a runtime
   dependency on Sigstore.

## Decision

1. **Kyverno 1.20**, installed from a chart render pinned by chart version
   and image digests in zen-gitops `platform/kyverno`, applied by the
   session bootstrap like Argo CD (ADR-007). Argo CD does not manage
   Kyverno itself, so a bad sync cannot remove the webhook. The policies
   are in zen-gitops and synced by Argo CD.
2. **One ImageValidatingPolicy for the application namespaces.** A pod is
   admitted only if every container and init container image:
   - is in our ECR repositories `zen-pharma/*`;
   - is referenced by digest;
   - is signed by the `main` workflow of the repository that built it
     (exact certificate identity
     `https://github.com/abdurahim50/<repo>/.github/workflows/<workflow>.yml@refs/heads/main`,
     issuer `https://token.actions.githubusercontent.com`);
   - carries the signed CycloneDX SBOM attestation from the same identity.
3. **Scope and failure mode.** Enforced in the application namespaces
   (inventory and notification now, each new service namespace as it is
   added). The webhook **fails closed** there: if Kyverno is down, no new
   application pod starts. System and platform namespaces (kube-system,
   argocd, egress-proxy, kyverno) are excluded; their images are pinned by
   digest and checked by the zen-gitops gate, and third-party images are
   covered by ADR-006's exception rules.
4. **ECR access: option 1.** A Pod Identity role allowed to read
   `zen-pharma/*` only (no write, no other repository), under the workload
   boundary; ECR API and DKR interface endpoints in dev, with private DNS
   and a security group allowing 443 from the cluster only.
5. **Trusted root: option 1**, pinned.
6. **Session probe pods.** The EKS session runs probe pods with public
   images in the application namespaces (network and database checks). The
   session creates a Kyverno PolicyException naming those exact pods and
   image digests, deletes it at teardown (S9), and records both in the
   evidence. Nothing else is exempt.

## Consequences

- An image that did not pass the `main` pipeline cannot run in an
  application namespace, whoever applies it.
- **Fail closed:** a Kyverno outage blocks new application pods (running
  pods keep running). Accepted for dev; prod needs more than one admission
  controller replica and an alert on webhook failures.
- **Trust root upkeep:** when Sigstore rotates its keys, verification fails
  until the pinned root is updated by pull request. The failure is loud
  (pods refused), not silent.
- **Cost:** two interface endpoints in two Availability Zones are four
  endpoint-hours per hour while dev is up, plus $0.01 per GB processed.
  AWS's own pricing example uses $0.01 per endpoint ENI per hour, so about
  $0.04 an hour. The us-east-1 hourly rate is to be confirmed on the
  pricing page before the ZPP-107 apply. The endpoints exist only while dev
  is up (apply, test, destroy).
- **Unproven until the session:** that Kyverno's ECR credential helper uses
  Pod Identity credentials. If it does not, the session stops at that step
  and the fallback (IRSA for this one role, or a credential Secret refreshed
  by the session) is decided then, with an amendment here.
- **Unproven until the rehearsal:** that ImageValidatingPolicy verifies the
  Cosign 3 bundles our pipeline writes (OCI referrers). The kind rehearsal
  proves it with our real images before any AWS cost.
- Accepted risks from ADR-003 stay: the public Rekor log and Sigstore
  availability. Admission itself does not call Sigstore (pinned root).

## Plan

1. ZPP-107: the Pod Identity role and the ECR interface endpoints in
   zen-infra; proof by plan and IAM simulation.
2. ZPP-41: `platform/kyverno` and its NetworkPolicies in zen-gitops; the
   policy and the pinned root; gate checks proven to fail on fixtures.
3. ZPP-41: kind rehearsal with our real signed images (a short-lived
   read-only ECR token as a Secret in kind only).
4. ZPP-41: EKS proof session.

## Proof

Filled in by "EKS proof (2026-12-20)" below. The original target, to pass on EKS: a signed image from `main` is admitted; an unsigned image,
an image signed by another branch or workflow, an image without the SBOM
attestation, an image by tag and an image from another registry are
refused; with Kyverno stopped, a new application pod is refused.

## Controls (mapped, not certified)

| Decision | NIST SP 800-53 Rev. 5 |
|---|---|
| Only images signed by the `main` pipeline run | SI-7 (software integrity), CM-14 (signed components) |
| Only our registry, by digest | CM-7(5) (authorized software, allow by exception), CM-2 |
| SBOM attestation required | SR-4 (provenance), CM-8 |
| Fail closed | SC-24 (fail in known state) |

## Amendment (2026-12-20): what building and rehearsing it changed (ZPP-41, ZPP-108)

Each change was decided in Jira ZPP-41 (comments 10319 to 10326, options
offered, the recommended one chosen) and is in zen-gitops main
(#22 platform/kyverno, #23 the policy, #24 the rehearsal) and zen-infra
(#64 the rehearsal role).

**Corrections to the Context and Options**

- Kyverno 1.20 still serves the legacy ClusterPolicy and kyverno.io
  PolicyException types, **deprecated**, not removed (the v1.20.0
  install.yaml has their CRDs, and the API server warns on use). Nothing here
  uses them. `kubectl ... policyexception` resolves to the deprecated kind:
  scripts and runbooks name `policyexceptions.policies.kyverno.io` in full.
- "Admission does not call Sigstore" (Options, Consequences) is wrong for
  Kyverno 1.20: keyless verification always starts a Sigstore TUF client
  (`pkg/image/verifiers/ivpol/cosign/opts.go`), even with a pinned trusted
  root. The pinned root still decides trust; TUF affects availability only.
  No transparency-log call is made: the bundles carry their proofs.
- Image layers, and with them signature and SBOM data, come from ECR's S3
  layer bucket (`prod-us-east-1-starport-layer-bucket`). The gateway
  endpoint reaches it at public S3 addresses, which Decision 4's "443 to
  the endpoints only" would have blocked.

**Changed decisions**

| | Was | Now |
|---|---|---|
| 1. Install | Chart render; policies synced by Argo CD | The unmodified release `install.yaml` plus Kustomize (SHA-256 pinned, checked against the release's signed checksums), admission controller only (background, cleanup and reports controllers removed), images by digest with Kyverno's release signature checked. The policy is applied by the session bootstrap too, never by Argo CD: a sync or prune cannot remove it, and Argo CD holds no rights on Kyverno kinds |
| 2. Policy | Our ECR, digest, main workflow, SBOM | The same, plus: one exact signer per service (inventory-service only by `inventory-ci.yml`, notification-service by `notification-ci.yml`, pharma-ui by `ui-ci.yml`); every container, init and ephemeral image in scope; the account number is not pinned in git (exact repository names and signers instead; a copy in another account is still our signed bytes); pin the account before prod |
| 3. Failure mode | Fail closed | Fail closed, **and a native guard**: Kyverno deletes all its webhook configurations when its Deployment is scaled to 0 or deleted (`pkg/webhooks/server.go`, `IsGoingDown`), which silently admitted anything in the rehearsal. The ValidatingAdmissionPolicy `kyverno-stays-up`, enforced by the API server with no webhook, refuses scaling the controller below 1 and deleting it or its namespace while bound. Uninstalling means deleting the binding first, deliberately. An outage (pod gone, replicas 1) keeps the webhooks and fails closed |
| 4. Network path | 443 to the ECR endpoints only | ECR API and DKR through the interface endpoints (NO_PROXY); S3 and Sigstore TUF through the egress proxy on **its own port, 3129**, with its own allow-list (the layer bucket and `tuf-repo-cdn.sigstore.dev`); the repo server keeps 3128 and GitHub. Each client may reach only its own port (NetworkPolicy, ADR-010 amendment). No Kyverno pod reaches a public address |
| 5. Trusted root | Pinned, no runtime call | Pinned (SHA-256 in zen-gitops, equal to the TUF-verified copy), with the TUF client reaching Sigstore through the proxy for availability |
| 6. Session exceptions | Exception for named pods and digests | Exceptions honoured **only in the kyverno namespace** (`--exceptionNamespace`): the aggregated admin role includes policyexceptions, so a namespace admin could otherwise exempt their own namespace. `scripts/kyverno-probe-exception.sh` prints it (named pods, listed digests, 3 h expiry). `expiresAt` is a backstop only: Kyverno re-reads exceptions when a policy or exception changes, so the session deletes the exception at teardown and checks a probe pod is refused afterwards |

**Rehearsal access.** The kind rehearsal pulls with a token from
`zen-rehearsal-ecr-read` (ZPP-108, bootstrap): assumed only by the SSO role in
git-ignored tfvars, 1 h sessions, ECR read on `zen-pharma/*` only, and in the
apply role's denies. A token from the admin session could push.

**Proof so far (kind, REH-41 v6, 25/25, 2026-12-20).** With the newest main
image of each service:
- **Admitted:** all three, each verified against its own workflow, with the signature and the CycloneDX SBOM attestation checked against the pinned root.
- **Refused:** an image by tag, another service's digest under a repository, a public image, a public init container.
- **Out of scope:** kube-system.
- **The exception:** admits only its pod; deleting it takes effect within about 1 s; one created already expired admits nothing.
- **The guard:** refuses scaling Kyverno to 0, and deleting it or its namespace.
- **An outage:** the webhooks stay, our image is refused, kube-system works.
- **Network path:** squid's log shows Kyverno tunnelled only to our ECR registry, the layer bucket and Sigstore TUF, with nothing refused.

**Still to prove on EKS (step 4).** Pod Identity through Kyverno's AWS
credential helper; the ECR interface endpoints with NO_PROXY; the dev
webhook ingress rule (the VPC range, to be narrowed); the bootstrap order
(squid, Kyverno, guard, policy, then Argo CD's applications); the session
exception's deletion at teardown. The interface endpoint hourly rate is
confirmed before the first apply.

**Controls added**

| Decision | NIST SP 800-53 Rev. 5 |
|---|---|
| Guard: enforcement cannot be switched off by scaling or deleting Kyverno | AC-3, CM-5 (access restrictions for change), SI-7 |
| Exceptions only in the kyverno namespace, named and time-boxed | CM-7(5), AC-6 |
| One proxy port and allow-list per client | SC-7(5) (deny by default, allow by exception), AC-4 |

## EKS proof (2026-12-20, ZPP-41 step 4)

One paid session on dev EKS (runbook `docs/runbooks/kyverno-session.md`,
scripts `scripts/aws-session/zpp-41/`, zen-infra main `1c8d6bf`, zen-gitops
`b122027`): the ZPP-100 session as a full regression with Kyverno
enforcing, plus a Kyverno stage (S7k). 56 of 150 minutes, every stage passed
on its first run, everything destroyed. Results are in Jira ZPP-41 comment
10330; the masked evidence stays local.

What was still to prove after kind, now proven on EKS:
- **Registry access:** Kyverno's AWS credential helper used its Pod Identity role (the association to `zen-pharma-dev-kyverno-pod`; the agent's credentials URI and token in its pod; no pull Secret), and ECR answered: our images were admitted.
- **Network path:** squid's log for Kyverno's pod shows tunnels only to the layer bucket and Sigstore TUF (status 200), nothing refused, and no ECR name: ECR went to the interface endpoints (NO_PROXY).
- **Webhook ingress:** the API server called the webhook under the dev rule in standard and in strict mode. The control plane's 2 network interfaces sit in 2 subnets; their ranges are kept out of this repository and will narrow the rule in zen-gitops (follow-up).
- **Bootstrap order:** squid, Kyverno, the guard, the policy (created before any workload, and refusing a public image), the session exception, then Argo CD. Argo CD's migration Job and Deployment were created after the policy and admitted with the image pinned in zen-gitops.
- **Session exception:** it admitted only the named probe pods with the pinned images; it was deleted at teardown and a probe pod was refused again.

Proven again on EKS, as on kind:
- **Admitted:** inventory-service as deployed; the newest main images of notification-service and pharma-ui.
- **Refused:** an image by tag, another service's digest under a repository (a signer mismatch), a public image, a public init container beside ours, and an unlisted image under a probe's name.
- **Out of scope:** kube-system.
- **The guard:** refused scaling to 0, and deleting the Deployment or the namespace (server dry runs).
- **An outage** (nodes cordoned, Kyverno's pod deleted, replicas 1): all 12 webhooks kept, our signed image refused because the webhook could not answer, kube-system admitted, the running inventory pod untouched; Kyverno recovered by itself.
- **No regression:** the ZPP-100 checks (database privileges and logins, network policies under strict, the egress proxy split, IMDS, Pod Security, self-heal, the AppProject) passed unchanged under enforcement.

Not tested directly, and why: an image signed by another branch, and an
image with a signature but no SBOM attestation. We have no such images, and
making them means signing outside the pipeline. The policy's exact signer
(workflow on `refs/heads/main`) and its attestation requirement were checked
by the gate's policy checks (zen-gitops `ci/check-kyverno-policy.py`), and
the signer mismatch above shows the signer is enforced per repository.

## Sources

Checked 2026-12-19; Kyverno source read at v1.20.0 (commit f666af06) on
2026-12-19 and 2026-12-20 for the amendment:

- [Kyverno releases (1.20 supported, Kubernetes 1.34 to 1.37)](https://kyverno.io/docs/releases/)
- [Announcing Kyverno 1.19 (ClusterPolicy deprecated; still served in 1.20, see the amendment)](https://kyverno.io/blog/2026/08/20/announcing-kyverno-release-1.19)
- [Kyverno ImageValidatingPolicy (attestors, TUF root, credentials)](https://kyverno.io/docs/policy-types/image-validating-policy/)
- [AWS PrivateLink pricing](https://aws.amazon.com/privatelink/pricing/)
- [Sigstore: Cosign signing overview](https://docs.sigstore.dev/cosign/signing/overview/)
