# ADR-003: One shared container registry for all environments

- Status: Accepted
- Date: 2026-11-03
- Deciders: Abdu (Platform Engineer), mentor review

## Context

Nine services (eight backend services and `pharma-ui`) are built into container images. The reference POC created a separate set of ECR repositories in every environment (finding B2), with mutable tags, no customer managed encryption, and a lifecycle rule that expired any image beyond the newest ten.

Today dev, qa and prod share one AWS account (ADR-002 accepted risk). In a regulated (GxP) setting we must be able to show that the exact artifact tested in QA is the one running in production.

## Options

| Option | Isolation | Same artifact in every environment | Cost and upkeep |
|---|---|---|---|
| **A. Repositories per environment** (POC) | Only by name: IAM in one account can reach all of them | No: rebuild per environment, or copy images between repositories | 27 repositories |
| **B. One set of repositories in this account, shared by all environments** | Push limited to CI roles; environments only pull | Yes: build once, promote by digest | 9 repositories |
| **C. Central registry in a dedicated artifacts account** | Strong: separate account, cross-account pull only | Yes | Needs AWS Organizations and more accounts |

## Decision

Choose **B now**, built so that **C** is a later move, not a redesign.

- A `shared/` stack with its own state key (`shared/terraform.tfstate`), applied by the pipeline like `envs/dev`.
- Nine repositories named `zen-pharma/<service>`, created from one set with `for_each`.
- `IMMUTABLE` tags, scan on push (ECR basic scanning), encryption with a customer managed KMS key (`alias/zen-pharma-ecr`, rotation on).
- Lifecycle: expire **untagged** images 7 days after push; tagged images are never deleted automatically, because one may be running in an environment.
- Only CI pushes (ZPP-28); environments pull. Deployments reference images by digest.

When production moves to its own account, the repositories move to an artifacts account and gain a repository policy that grants pull to the environment accounts.

## Consequences

- Build once, deploy many: one digest flows from dev to qa to prod, which gives change-control evidence for free.
- A tag can never be overwritten, so a tag always means the same image.
- Push permissions are not separated per environment; the CI push role (ZPP-28) is scoped to these nine repositories only.
- Basic scanning covers OS packages on push only. Build-time Trivy scans (ZPP-5) cover language packages; continuous rescanning (Amazon Inspector or scheduled Trivy) is decided in ZPP-9.
- The `shared` stack uses the `dev` GitHub environment as its approval gate until qa and prod get their own gates (ZPP-8).
- Cost: about $1 per month for the KMS key, plus image storage.

## Amendment (2026-12-01): image signing and SBOM attestation (ZPP-76)

**Decision.** On `main` only, CI publishes the exact image that passed the Trivy gate, tagged with the full commit SHA, then signs it and attests its CycloneDX SBOM with **Cosign keyless** (GitHub OIDC identity, public Sigstore Fulcio and Rekor). Signing, attestation and deployment use the registry digest, never a tag.

- **Storage:** Cosign 3.1.4 (pinned, minimum 3.1.3) writes Sigstore bundles as **OCI 1.1 referrers** of the image. ECR serves the referrers API natively, so no `sha256-<digest>` fallback tag is written, which would conflict with `IMMUTABLE` tags. The publish step fails if such a tag ever appears.
- **Lifecycle:** referrers of an image that still exists are protected from lifecycle deletion, and are cleaned up within 24 hours after their subject image is deleted. Published images are tagged, so the untagged-expiry rule above never removes them or their signatures. Because the AWS documentation does not name untagged-expiry rules explicitly, retention was checked 12 days after the first publish (2026-12-14, ZPP-81): every tag still resolved to the same digest, each image still had exactly one signature and one SBOM attestation referrer, and verification passed for the exact workflow identity and issuer while a wrong identity was rejected.
- **Identity checked on every verify:** certificate identity `https://github.com/abdurahim50/<repo>/.github/workflows/<workflow>.yml@refs/heads/main`, issuer `https://token.actions.githubusercontent.com`. Admission control (ZPP-41) must read Sigstore bundles, not legacy `.sig` tags. (This note first named Kyverno's `type: SigstoreBundle`, a field of the ClusterPolicy type that Kyverno 1.20 removed; ADR-011 uses an ImageValidatingPolicy.)
- **Permissions:** no change. The CI push role's `ecr:BatchGetImage` covers `ListImageReferrers`, and it has no delete permission. Only the `publish` job on `main` receives an OIDC token. The first publish failed closed on `ecr:DescribeRepositories`, which the role does not grant, before anything was pushed; the call was removed instead of widening the role (the repository URI is built from the caller's account and region). Each app repository keeps a copy of the role's allowed actions (`security/publish/iam-actions.txt`), and CI fails if publish code calls an AWS API that needs any other action.
- **Re-runs:** idempotent. An existing tag must hold the scanned image ID. Missing signatures or attestations are completed; existing ones must verify for the expected identity, or the run fails.

**Accepted risks:**

1. **Public transparency log.** Each signature and attestation is a `dsse` entry in the public Rekor log. Checked on the first publish (2026-12-02, all six entries; ZPP-76 T20):
   - The public entry holds only the envelope and payload hashes, the signature, and the short-lived Fulcio certificate. No Rekor attestation storage is attached, so the SBOM and the image content are **not** public; they stay in private ECR.
   - The certificate **is** public, and it discloses the app repository URL, workflow path, `refs/heads/main`, trigger event, commit SHA and signing time. The app repositories are private, so these names and commit SHAs become public.
   - Accepted (2026-12-02) because the disclosed metadata contains no code, secret, SBOM or AWS identifier, and the platform is a simulation with fake data only.
   - Revisit if a repository, workflow or branch name could reveal sensitive information, or at go-live (private Sigstore, or a KMS key with no public log).
2. **Shared push permission.** The push role may push to every `zen-pharma/*` repository from either app repository. Per-service roles would isolate this further, as a follow-up.
3. **Sigstore availability.** If Fulcio or Rekor is unavailable, the publish fails closed; a re-run completes it.

**Not claimed:** the SBOM attestation is not SLSA build provenance.

**Controls (mapped, not certified):** NIST SP 800-53 SI-7 (software, firmware and information integrity) and CM-14 (signed components); NIST SSDF PS.2 (provide a mechanism for verifying software release integrity).

## Amendment (2026-12-20): only the publish workflows may push (ZPP-115)

**Decision.** The push role trusts the three publish workflows on `main` by name, not every workflow on `main`. Both app repositories customise their GitHub OIDC subject to `repo`, `context` and `job_workflow_ref`, keeping the immutable owner and repository IDs, so the subject reads `repo:OWNER@ID/REPO@ID:ref:refs/heads/main:job_workflow_ref:OWNER/REPO/.github/workflows/FILE@refs/heads/main`. The trust lists exactly `inventory-ci.yml`, `notification-ci.yml` (backend) and `ui-ci.yml` (frontend).

**Why.** With the plain `ref:refs/heads/main` subject, any workflow file that runs on `main` with `id-token: write` could assume the role, including one triggered by `pull_request_target` or `workflow_run`, which run on `main` with code from a pull request. The 2026-11-10 scan flagged this as critical; no such workflow existed.

**How it was checked.** The exact subject format is not spelled out in GitHub's documentation for immutable IDs combined with `include_claim_keys`, so it was probed: a temporary workflow on a test branch compared its token's `sub` with the string built from its own context (match), without calling AWS or printing the token. A workflow guard in each app repository (ZPP-115, after the trust change) fails on `pull_request_target` and `workflow_run` triggers and on `id-token: write` outside a `publish` job.

**Consequence.** Adding or renaming a publish workflow needs a bootstrap change to the push role's trust. The signing identity checked by Cosign and Kyverno (ADR-011) is unchanged: it comes from the Fulcio certificate, not from the AWS trust.

**Update (2026-12-21, ZPP-55).** `auth-ci.yml` (backend) is added for auth-service (ADR-013), so the trust lists four workflows: `inventory-ci.yml`, `notification-ci.yml`, `auth-ci.yml` (backend) and `ui-ci.yml` (frontend). Same subject format, same exact match; nothing else changes. Before auth-service runs on EKS, the admission policy (ADR-011) needs its own signer entry, `auth-ci.yml` for `zen-pharma/auth-service`.

**Update (2026-12-22, ZPP-54).** `gateway-ci.yml` (backend) is added for the API gateway (ADR-013, ZPP-54), so the trust lists five workflows: `inventory-ci.yml`, `notification-ci.yml`, `auth-ci.yml`, `gateway-ci.yml` (backend) and `ui-ci.yml` (frontend). Same subject format, same exact match; nothing else changes. Before the gateway runs on EKS, the admission policy (ADR-011) needs its signer entry, `gateway-ci.yml` for `zen-pharma/api-gateway`.

**Update (2026-12-24, ZPP-56).** `catalog-ci.yml` (backend) is added for the drug catalog service (ZPP-56), so the trust lists six workflows: `inventory-ci.yml`, `notification-ci.yml`, `auth-ci.yml`, `gateway-ci.yml`, `catalog-ci.yml` (backend) and `ui-ci.yml` (frontend). Same subject format, same exact match; nothing else changes. Before the catalog runs on EKS, the admission policy (ADR-011) needs its signer entry, `catalog-ci.yml` for `zen-pharma/drug-catalog-service`.

**Update (2026-12-26, ZPP-58).** `supplier-ci.yml` (backend) is added for the supplier service (ZPP-58), so the trust lists seven workflows: `inventory-ci.yml`, `notification-ci.yml`, `auth-ci.yml`, `gateway-ci.yml`, `catalog-ci.yml`, `supplier-ci.yml` (backend) and `ui-ci.yml` (frontend). Same subject format, same exact match; nothing else changes. The `zen-pharma/supplier-service` repository already exists (`shared/ecr.tf`). Before the supplier service runs on EKS, the admission policy (ADR-011) needs its signer entry, `supplier-ci.yml` for `zen-pharma/supplier-service`.

## Sources

Checked **2026-11-03**:

- [Amazon ECR: Image tag mutability](https://docs.aws.amazon.com/AmazonECR/latest/userguide/image-tag-mutability.html)
- [Amazon ECR: Lifecycle policies](https://docs.aws.amazon.com/AmazonECR/latest/userguide/LifecyclePolicies.html)
- [Amazon ECR: Encryption at rest](https://docs.aws.amazon.com/AmazonECR/latest/userguide/encryption-at-rest.html)
- [Amazon ECR: Image scanning](https://docs.aws.amazon.com/AmazonECR/latest/userguide/image-scanning.html)

Checked **2026-12-01** (amendment):

- [Amazon ECR: Sign images](https://docs.aws.amazon.com/AmazonECR/latest/userguide/image-signing.html)
- [AWS Open Source blog: OCI Image and Distribution 1.1 support in Amazon ECR](https://aws.amazon.com/blogs/opensource/diving-into-oci-image-and-distribution-1-1-support-in-amazon-ecr/)
- [Service Authorization Reference: Amazon ECR actions](https://docs.aws.amazon.com/service-authorization/latest/reference/list_ecr.html)
- [Cosign releases](https://github.com/sigstore/cosign/releases)
- [Cosign v3.0.1 release notes](https://github.com/sigstore/cosign/releases/tag/v3.0.1)
- [Kyverno 1.13 release announcement (SigstoreBundle)](https://kyverno.io/blog/2024/10/30/announcing-kyverno-release-1.13/)
- [Sigstore Fulcio: certificate extension OIDs](https://github.com/sigstore/fulcio/blob/main/docs/oid-info.md) (checked 2026-12-02)
- [Sigstore Rekor: DSSE entry type](https://github.com/sigstore/rekor/blob/main/pkg/types/dsse/README.md) (checked 2026-12-02)

Checked **2026-12-20** (amendment, ZPP-115):

- [GitHub: OpenID Connect reference (subject claims, immutable IDs, customization)](https://docs.github.com/en/actions/reference/security/oidc)
- [GitHub changelog: immutable subject claims for Actions OIDC tokens](https://github.blog/changelog/2026-04-23-immutable-subject-claims-for-github-actions-oidc-tokens)
