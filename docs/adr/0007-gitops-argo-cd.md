# ADR-007: GitOps delivery with Argo CD

- Status: Accepted
- Date: 2026-12-14
- Deciders: Platform Engineering

## Context

The inventory service runs on the dev EKS cluster from ADR-004, with IAM database login from ADR-005. Today a session script renders the zen-gitops overlay and applies it with `kubectl`. That works for a test session, but it means a person's workstation is the deployment path, and nothing reconciles the cluster back to git afterwards.

This ADR chooses how workloads are delivered from the zen-gitops repository to the cluster. It is written before the code, as the Definition of Done requires for a new tool (ZPP-87).

Common risks this design avoids:

- A delivery tool that can deploy from any repository, to any namespace, any kind of resource (the defaults of most GitOps tools).
- A web UI or API exposed with a shared built-in admin account and its initial password left in the cluster.
- Install manifests fetched from the internet at apply time, so what runs is not what was reviewed.
- Folders picked up automatically, so a test fixture or a new directory deploys without review.
- Database hosts or account IDs committed to a repository that becomes public.

Constraints:

- Budget of $30 a month; dev is created, tested and destroyed in one session, so the tool must bootstrap from scratch in minutes.
- Kubernetes 1.37 on EKS (ADR-004).
- zen-gitops will become public: no account ID, host or credential in it.
- One operator; no identity provider for single sign-on yet.

## Decisions

### 1. Delivery tool

| Option | Notes |
|---|---|
| **A. Argo CD** (chosen) | Pull-based reconciliation, Kustomize built in, projects that restrict sources, destinations and kinds, sync phases for ordering |
| B. Flux | A comparable pull-based model; either would work |
| C. Keep `kubectl apply` from scripts | No reconciliation or drift correction; deployments depend on a workstation |

Chosen: **A**, because its AppProjects (decision 4) and sync hooks (decision 6) map directly to the controls this design needs. Version: Argo CD **3.6**, whose tested Kubernetes versions include 1.37.

### 2. Installation: core, vendored and pinned

- Install the official **core** manifests (`core-install.yaml`) of **v3.6.4**. Core is the headless installation: it does not include the API server or the UI.
- The manifests are vendored into zen-gitops, with the SHA-256 of the upstream file recorded and checked in CI. Images are pinned by digest. Nothing is fetched from the internet at apply time.
- The session bootstrap applies the vendored manifests with Kustomize. Upgrades are pull requests that change the vendored file, its hash and the digests; a minor release is due every three months, and the cluster stays on a supported minor.

### 3. Access

- With no API server there is no login endpoint, no UI and no built-in `admin` account to protect. Operators use `kubectl` and `argocd --core` with their EKS access entry (ADR-004), so access follows Kubernetes RBAC.
- If an `argocd-initial-admin-secret` exists after bootstrap, it is deleted; the session proves it is absent.
- A UI, if needed later, comes with single sign-on and its own ADR amendment, never with the shared admin account.

### 4. Application layout and projects

- **Explicit app-of-apps.** One root Application points at `argocd/dev/` in zen-gitops, which holds one Application per service, by name. A new service deploys only when its Application is added by a reviewed pull request. No generator scans folders.
- **Two AppProjects; `default` is not used.**
  - `bootstrap`: source is the zen-gitops repository only; destination is the `argocd` namespace only; the only allowed kind is `Application`.
  - `zen-pharma-dev`: source is the zen-gitops repository only; destinations are the named service namespaces only; the cluster-scoped allow list holds `Namespace` only, and the namespaced allow list holds only the kinds the services use (Deployment, Service, ServiceAccount, ConfigMap, Job).
- Paths outside `apps/` and `argocd/`, such as CI fixtures, are never referenced by an Application, and the project rules refuse anything they would contain.

### 5. Configuration that stays out of git

- The database host (`inventory-db` ConfigMap) and the RDS CA bundle (`rds-ca` ConfigMap) are created by the session bootstrap from Terraform outputs and the pinned CA bundle. The dev overlay references them by fixed name, and Argo CD does not manage them.
- They are not secrets (IAM database login means no database password exists), so no secrets operator is needed for them.

### 6. Ordering and sync

- The migration Job is an Argo CD **PreSync hook**: if it fails, the sync stops and the Deployment is not changed. This keeps the order proven in the ZPP-73/77 session (migrations complete before the Deployment changes).
- The hook uses the `BeforeHookCreation` delete policy, so each sync runs one Flyway Job; Flyway does nothing when no migration is new.
- Dev uses automated sync with self-heal and prune: drift is corrected and removed resources are deleted.
- The image digest is set in the dev overlay in git, changed by pull request. CI-driven updates through pull requests come later.

## Cost and operating model

| Item | Cost |
|---|---|
| Argo CD core components | Runs on the existing dev nodes; checked against free capacity before rollout |
| Upgrades | A pull request per patch or minor release; quarterly minors |
| AWS | Nothing new |

## Consequences

- The cluster converges on git: a manual change in dev is reverted by self-heal.
- Every deployment is a reviewed commit, so the git history is the deployment record.
- No UI: status is read with `kubectl` and `argocd --core`. This is slower to browse, and is accepted for one operator.
- The migration Job runs on every sync, briefly using the migration service account each time (ADR-005 amendment). Running it only when migrations change is revisited with CI-driven updates.
- The bootstrap ConfigMaps are outside reconciliation: a change to them needs a rollout restart, done by the session script.

**Accepted risk:** the upstream manifests give the application controller cluster-wide permissions. The AppProjects limit what any Application can deploy, but a compromised controller could act beyond them. Accepted for a single-tenant dev cluster; revisit before production (namespace-scoped install or narrowed controller RBAC).

## Verification

Pending, ZPP-87 (kind rehearsal, then the paid session):

- The vendored manifest matches its recorded SHA-256, and every Argo CD image is pinned by digest.
- No `argocd-server` Deployment or Service exists, and no `argocd-initial-admin-secret`.
- An Application in the `zen-pharma-dev` project that targets another namespace, or another repository, is refused.
- The root Application creates only the inventory Application; the inventory Application syncs Healthy, with the migration hook completing before the Deployment rolls out.
- A manual change to the inventory Deployment is reverted by self-heal.

## Control mapping (mapped, not certified)

| Decision | NIST SP 800-53 | DoD CIO Cloud Security Playbook |
|---|---|---|
| Deployments only from reviewed git commits; drift corrected | CM-2, CM-3, CM-5 | Play 6 (infrastructure as code), Play 20 (pipeline control gates) |
| Vendored, hash-checked manifests; images by digest | CM-2, SI-7, SR-11 | Play 19 (immutable containers), Play 21 (third-party risk) |
| No UI or shared admin account; access through Kubernetes RBAC | AC-2, AC-6, IA-2 | Play 7 (identity and access management) |
| Projects limit sources, destinations and kinds | AC-6, CM-7 | Play 7 (identity and access management) |
| Database host kept out of the repository | SC-28 | Play 14 (secrets management) |

## Sources

Checked **2026-12-14**:

- [Argo CD: tested Kubernetes versions](https://argo-cd.readthedocs.io/en/stable/operator-manual/tested-kubernetes-versions/)
- [Argo CD: installation (install.yaml, namespace-install.yaml, core-install.yaml)](https://argo-cd.readthedocs.io/en/stable/operator-manual/installation/)
- [Argo CD: getting started (initial admin secret, `argocd login --core`)](https://argo-cd.readthedocs.io/en/stable/getting_started/)
- [Argo CD: user management (disabling the admin user)](https://argo-cd.readthedocs.io/en/stable/operator-manual/user-management/)
- [Argo CD: projects](https://argo-cd.readthedocs.io/en/stable/user-guide/projects/)
- [Argo CD: sync phases and waves](https://argo-cd.readthedocs.io/en/stable/user-guide/sync-waves/)
- [Argo CD: release process and cadence](https://argo-cd.readthedocs.io/en/stable/developer-guide/release-process-and-cadence/)
- [endoflife.date: Argo CD supported releases](https://endoflife.date/argo-cd)
- DoD CIO Cloud Security Playbook, Volume 1 (Play 6, Play 7, Play 14) and Volume 2 (Play 19, Play 20, Play 21)
