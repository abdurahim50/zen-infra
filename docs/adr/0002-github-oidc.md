# ADR-002: GitHub Actions access to AWS with OIDC

- Status: Accepted
- Date: 2026-11-02
- Deciders: Abdu (Platform Engineer), mentor review

## Context

The Terraform pipeline (ZPP-26) must plan and apply infrastructure from GitHub Actions. The reference POC authenticated its Terraform pipeline with static AWS access keys stored as GitHub secrets, and keys of that kind leaked during onboarding (ZPP-17). We will not store long-lived AWS credentials in GitHub.

Findings that shaped the design:

- The AWS account already held a GitHub OIDC provider and three roles from an earlier project (MediBook), last used by an automated dependency-update pull request. That project moves to its own AWS account, so its provider and roles were deleted and this account belongs to Zen Pharma only.
- Our repositories send **immutable subject claims**: the token subject contains the owner and repository IDs (`repo:OWNER@OWNER_ID/REPO@REPO_ID:...`), not just the names. A trust policy written for the documented default format would never match. We confirmed the format with `gh api repos/abdurahim50/zen-infra/actions/oidc/customization/sub` before writing any policy.
- The pipeline role must create IAM roles for workloads (VPC flow logs now; EKS, node groups and IRSA in Sprint 3). A role that can create roles can create one more powerful than itself unless that is prevented.

## Options

| Option | Security | Effort |
|---|---|---|
| **A. Static access keys in GitHub secrets** | Long-lived keys that can leak and must be rotated by hand. Rejected: this is the POC's failure. | Low |
| **B. OIDC, one role with AdministratorAccess** | No stored keys, but any workflow that can assume the role controls the whole account, including its own permissions. | Low |
| **C. OIDC, separate plan and apply roles, scoped permissions, a permissions boundary and explicit denies** | No stored keys; pull requests get read-only access; apply needs an approval and cannot raise its own access. | Medium |

## Decision

Choose **C**. Everything lives in the `bootstrap` stack, which a human applies from a laptop after review. The pipeline never applies `bootstrap`; if it could, it could change its own permissions.

1. **One GitHub OIDC provider per account** (`token.actions.githubusercontent.com`, audience `sts.amazonaws.com`), owned by `bootstrap`.
2. **`zen-infra-plan`**, trusted only for pull requests in `zen-infra` (exact subject match on the immutable IDs). Permissions: `ReadOnlyAccess` (replaced by a settings-only read policy, see the ZPP-116 amendment), read access to pipeline state (`envs/*`, `shared/*`) and write access only to the `.tflock` lock objects.
3. **`zen-infra-apply`**, trusted only for jobs in the `dev` GitHub environment. The environment's protection rules (required reviewer, `main` only) are the approval gate, and AWS enforces it because only an approved job receives that subject.
4. **Apply permissions, four layers:**
   - **Allow** the services our stacks use (EC2/VPC, CloudWatch Logs, ECR, KMS, EKS, RDS, Secrets Manager, Elastic Load Balancing, Auto Scaling), in `us-east-1` only, plus read and write access to pipeline state.
   - **IAM limited to `zen-pharma-*`**: create or change roles only when they carry the workload boundary; pass roles only to named AWS services; create only named service-linked roles and EKS OIDC providers.
   - **Workload boundary** (`zen-pharma-workload-boundary`): the ceiling for every role the pipeline creates. No IAM writes, no Organizations or account changes, no access to Terraform state or its key.
   - **Explicit denies**, which beat any allow: no changes to the CI roles, the GitHub provider or the boundary; no removing a boundary; no IAM users, access keys or console passwords; no changes to the state bucket configuration, bootstrap state, state history or the state KMS key; no Organizations or account actions.
5. **GitHub owner and repository IDs stay out of this public repository.** They come from git-ignored `terraform.tfvars`, the same rule we apply to the AWS account ID.

## Consequences

- **No AWS keys exist in GitHub.** Credentials last at most one hour and are tied to one workflow job.
- **Role creation cannot escalate privilege.** The apply role may create a role only if it carries the workload boundary, so attaching `AdministratorAccess` to a new role still leaves it capped by the boundary. Verified with `aws iam simulate-principal-policy`: creating a role without the boundary is denied, with it allowed.
- **The pipeline cannot raise its own access.** Explicit denies stop the apply role from editing its own policies or trust policy, the plan role, the GitHub provider or the boundary. Verified: `iam:UpdateAssumeRolePolicy` and `iam:PutRolePolicy` on `zen-infra-apply` return `explicitDeny`.
- **Terraform state is protected from the pipeline it serves.** Deleting the bucket, changing its policy, versioning or encryption, deleting state versions, writing bootstrap state or scheduling the key for deletion all return `explicitDeny`.
- **Every pipeline-created role needs the boundary**, so modules that create roles take a required `permissions_boundary_arn` input (the VPC flow logs role first).
- Changes to `bootstrap` remain manual and need a reviewed pull request first.

### Accepted risks (dev)

| Risk | Why accepted now | Follow-up |
|---|---|---|
| Service-wide actions (`ec2:*`, `eks:*`, `rds:*`, `secretsmanager:*` and others) for the apply role | Region-locked, capped by the denies and the approval gate; the Sprint 3 resource set is not final | Narrow to the actions used, generated from CloudTrail with IAM Access Analyzer, after Sprint 3 |
| ~~`ReadOnlyAccess` on the plan role can read data across the account, including S3 objects~~ | | Closed by the ZPP-116 amendment below (Dec 2026) |
| Whoever can push a branch controls the pull request workflow, so they can run any command with the plan role | Inherent to pull request plans; the role is read-only and fork pull requests get no token | Keep repository write access limited |
| The plan role can delete `.tflock` objects and so break a running lock | Disruption, not escalation; workflow `concurrency` (ZPP-26) prevents overlapping runs | None |
| Pull request plans can read pipeline state | State must not contain secrets | Sprint 3: RDS-managed master password, write-only or ephemeral arguments; proof that state holds no passwords |
| One person approves their own apply | Solo project | A team would enable "prevent self-review" with a second reviewer |
| Dev and the target production share one account in this project | Budget | Production belongs in a separate account under AWS Organizations |
| The AWS account ID appears in 2 historical commits and PRs #4 to #6 (made public Nov 2026 without a history rewrite) | An account ID is not a credential; a rewrite would break SHAs and still leave PR refs | None; every new commit follows POL-02 |
| ~~The dev apply job plans and applies after approval, so it can differ from the plan reviewed on the pull request if main changed in between~~ | | Closed by the amendment below (ZPP-94, Dec 2026) |

## Amendment (2026-12-17): the approver sees the exact plan first (ZPP-94)

**Context.** In the ZPP-91 session (Dec 17) the strict-mode run planned a second change, an RDS parameter drift (ZPP-95), and it was seen only in the apply log, after it was applied. The apply job planned after the approval, and a manual run had no plan anywhere before it. The plan file cannot leave the runner as it is: this repository is public, artifacts can be downloaded, and the plan holds secret inputs (the EKS endpoint allow-list).

| Option | Verdict |
|---|---|
| **A. A review job plans before the approval and records a keyed fingerprint; the apply job plans again after approval and refuses unless the fingerprints match** (chosen) | No plan file leaves a runner; a stale plan is refused the same way as a changed one |
| B. Upload the plan encrypted with a KMS key; the apply job decrypts and applies it | More moving parts; the ciphertext is public; the plan role needs the key |
| C. Store the plan in a KMS-encrypted S3 prefix | The plan role would need write access: no longer read-only |

**Decision.**
1. `terraform-deploy` gets a `review` job on main (push and manual runs). It plans every stack the apply jobs will change, with `zen-infra-plan`, and shows each plan in its job summary (account ID replaced; sensitive inputs print as `(sensitive value)`).
2. It records a fingerprint of each plan: HMAC-SHA256 over the plan's resource and output changes (`scripts/ci/plan-fingerprint.sh`, from `terraform show -json`), with a secret `PLAN_FINGERPRINT_KEY`. The key stops anyone working out low-entropy values (an IP address) from a published fingerprint.
3. The apply jobs need the review job, so the approval is asked only after the plans are shown. After approval each apply job plans again, checks the fingerprint, and applies its own saved plan only if it matches. Otherwise nothing is applied.
4. The review job runs in a new GitHub environment, `dev-plan`: no reviewers, `main` only. `zen-infra-plan` also trusts that environment's subject. It does not trust `ref:refs/heads/main`, which would cover every job on main. The key is an environment secret of `dev-plan` and `dev`, so pull request jobs cannot read it.

**Consequences.**
- One more job per deploy run, about a minute per stack.
- If the state or code changes between review and approval, the apply fails and the run must be re-run and reviewed again. This is intended.
- The session scripts check the review job's plan before telling the approver to approve (S1, S4c).
- The plan role's trust changes, so this is a bootstrap change applied by a human from main.

**Sources** (checked 2026-12-17): [GitHub Docs: OpenID Connect reference (subject claims for environments)](https://docs.github.com/en/actions/reference/security/oidc); [GitHub Docs: deployment environments (deployment branches, environment secrets)](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments); [Terraform: `terraform show -json`, JSON output format](https://developer.hashicorp.com/terraform/internals/json-format).

## Amendment (2026-12-20): the plan role reads settings, never data (ZPP-116)

**Context.** `ReadOnlyAccess` on `zen-infra-plan` was an accepted risk until the resource set was stable. Every `zen-infra` pull request assumes this role, and anyone who can push a branch controls that workflow. The IAM policy simulator showed the role could read S3 objects (the audit log bucket included), CloudWatch log events, SSM parameter values, DynamoDB items, ECR image layers and Lambda function code. Secret values were already refused. Plan needs none of these: it refreshes resource settings.

| Option | Verdict |
|---|---|
| **A. Our own allow-list: metadata reads for the services our stacks manage, region-locked except IAM** (chosen) | Data reads are refused by default, for every AWS service, now and later |
| B. Keep `ReadOnlyAccess` and deny the known data reads | Every new AWS service or data action is readable until someone adds a deny |
| C. The exact action list generated from CloudTrail (IAM Access Analyzer) | Dev is destroyed most of the time, so the history misses reads; plans would fail in the next session |

**Decision.**
1. `ReadOnlyAccess` is removed. A new inline policy, `terraform-plan-read`, allows `Describe*` and `List*` for EC2, EKS, RDS and KMS, plus named actions that return settings: KMS key policy and rotation status, log group descriptions and tags, ECR repository, lifecycle policy, repository policy and tags. These are limited to `us-east-1` (`aws:RequestedRegion`). IAM: `ListRoles` (envs/dev finds the SSO admin role) and role, inline policy and attachment reads on `zen-pharma-*` roles only.
2. The list was checked against 90 days of the role's CloudTrail event history (DISC-116, 1,879 events, 46 actions): every action is covered, and KMS `Decrypt` and `GenerateDataKey` stay limited to the state key (`terraform-state-read-and-lock`, unchanged).
3. A new control, IAM-06, simulates the plan role weekly and fails if it can read data (the actions above, `s3:GetObject` simulated on an audit log object). The evidence role may now simulate the plan role as well as the apply role.

**Consequences.**
- A provider upgrade or new resource type that needs another read fails the pull request plan with `AccessDenied`. The fix is a reviewed bootstrap change to `terraform-plan-read`. This is intended: the plan role's reach changes only by review.
- `ec2:Describe*` includes launch template versions and instance attributes, which can hold user data. Plan needs launch template reads for the node group; our user data holds no secrets (EKS bootstrap settings only). Accepted.
- Proof: the simulator before and after apply (data reads allowed, then denied; settings reads allowed both times), then real pull request plans of `shared` and `envs/dev`. A full refresh with a running EKS cluster and RDS instance is checked again in the next paid session (ZPP-117).
- This changes a CI role's permissions, so it is a bootstrap change applied by a human from main.

**Sources** (checked 2026-12-20): [AWS managed policy reference: ReadOnlyAccess](https://docs.aws.amazon.com/aws-managed-policy/latest/reference/ReadOnlyAccess.html); [AWS IAM: Testing IAM policies with the IAM policy simulator](https://docs.aws.amazon.com/IAM/latest/UserGuide/access_policies_testing-policies.html); [AWS IAM: global condition context keys (`aws:RequestedRegion`)](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_condition-keys.html).

## Sources

Checked **2026-11-02**:

- [GitHub Docs: Configuring OpenID Connect in Amazon Web Services](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-aws)
- [GitHub Docs: OpenID Connect reference (subject claims)](https://docs.github.com/en/actions/reference/security/oidc)
- [AWS IAM: Permissions boundaries for IAM entities](https://docs.aws.amazon.com/IAM/latest/UserGuide/access_policies_boundaries.html)
- [AWS IAM: Policy evaluation logic (explicit deny)](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_evaluation-logic.html)
