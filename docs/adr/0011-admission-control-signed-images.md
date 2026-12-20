# ADR-011: Admission control: only signed images run in application namespaces

Status: Accepted (2026-12-19, ZPP-106). Built in ZPP-107 (ECR access) and
ZPP-41 (policy, rehearsal and EKS proof).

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

## Proof (to be filled in)

To pass on EKS: a signed image from `main` is admitted; an unsigned image,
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

## Sources

Checked 2026-12-19:

- [Kyverno releases (1.20 supported, Kubernetes 1.34 to 1.37)](https://kyverno.io/docs/releases/)
- [Announcing Kyverno 1.19 (ClusterPolicy deprecated, removed in 1.20)](https://kyverno.io/blog/2026/08/20/announcing-kyverno-release-1.19)
- [Kyverno ImageValidatingPolicy (attestors, TUF root, credentials)](https://kyverno.io/docs/policy-types/image-validating-policy/)
- [AWS PrivateLink pricing](https://aws.amazon.com/privatelink/pricing/)
- [Sigstore: Cosign signing overview](https://docs.sigstore.dev/cosign/signing/overview/)
