# Runbook: inventory on dev EKS from the shared chart (ZPP-88, ZPP-89)

One paid session, as the ZPP-87 session (`argocd-dev-session.md`), with two
things to prove on EKS: Argo CD renders inventory itself with Helm from
`charts/zen-service` and `envs/dev/inventory.yaml` (ZPP-88), and S3 runs once
with a fresh admin password login after the one-transaction schema step
(ZPP-89). Scripts: `scripts/aws-session/zpp-88/` (SQL and output checks from
`zpp-73/`, deploy-key helpers from `zpp-87/keys.sh`). Masking rules: `scripts/aws-session/README.md`.

## Before the session (free)

- `~/zpp-proof/zpp88/local.env` holds `EXPECTED_ACCOUNT_ID=...` (`chmod 600`).
- `~/zpp-proof/zpp88/image.env` holds `INVENTORY_DIGEST`, equal to the digest in zen-gitops `envs/dev/inventory.yaml` (S0 checks).
- `~/zpp-proof/images.env` and `~/zpp-proof/global-bundle.pem` from the ZPP-70 preparation.
- zen-infra main contains 66fb9c5; zen-gitops is checked out at `origin/main` (contains 5a373dc: both Applications on the chart), clean.
- `gh` is signed in with admin rights on zen-gitops (deploy keys) and the repository has no deploy key.
- The kind rehearsal (`zen-gitops/scripts/rehearse-argocd-kind.sh`) passed on the zen-gitops commit in use.

## Stop rule

Stop when a step is not understood within 15 minutes, or 2 h 30 after S1:
run `S9-destroy.sh`. Every stage stops on the first unexpected result. Run the
whole session from one network (the EKS endpoint allow-list).

## Stages

| Stage | Proves | Paid |
|---|---|---|
| `S0-preflight.sh` | Identity; tools; images and CA pinned; repositories at merged commits, zen-gitops at `origin/main`; `envs/dev/inventory.yaml` pins the image in `image.env` and `inventory-dev` renders the chart; the image verifies (signature and SBOM attestation, inventory-ci on main); deploy keys manageable and none present; nothing running | No |
| `CONFIRM_HOME_NETWORK=yes S1-deploy.sh` | Local preview: dev 61 to add, shared no changes; endpoint allow-list set; rejected run re-run to the approval gate | Starts |
| `S1b-wait.sh` | Applied plan equals the preview | Yes |
| `S2-connect.sh` | Exactly two Pod Identity associations; capacity above the threshold set beforehand, Argo CD core included (largest pod fits one node; 1250m CPU and 2560Mi free in total) | Yes |
| `S3-users.sh` | `svc_inventory` and `svc_inventory_migrate` LOGIN with `rds_iam`, no password; schema created in one transaction, owned by the migration user (ZPP-89); a fresh admin password login works after it; the admin cannot SET ROLE into `rds_iam`; re-runnable | Yes |
| `S4-argocd.sh` | Argo CD core from the vendored, pinned install: no API server or UI, no ApplicationSet controller, no admin secret, `argocd` enforces restricted; a read-only deploy key (private key only in the cluster); bootstrap ConfigMaps from Terraform outputs and the pinned CA; `root-dev` Synced and Healthy, creating exactly `inventory-dev`; service accounts created (wave -2) | Yes |
| `S5-credentials.sh` | Each service account gets its own role with no API token mounted; default gets none; each can log in only as its own database user | Yes |
| `S6-sync.sh` | `inventory-dev` Synced and Healthy, rendered by Argo CD's Helm from the chart with `envs/dev/inventory.yaml`; Job and Deployment run the pinned digest; the migration Job (Sync hook, wave -1) completed before the Deployment was created; Flyway applied the migrations; every table owned by the migration user | Yes |
| `S7-run.sh` | Deployment tracked by Argo CD, hardening as admitted; runtime user refused DDL and DELETE (42501); smoke test; the pool's sessions are `svc_inventory` over TLS; privileged pod refused; self-heal reverts a manual scale to 0; the AppProject refuses a wrong namespace and a wrong repository, each for its own reason | Yes |
| `S8-evidence.sh` | Argo CD Applications and pods recorded; masked evidence with no account ID, host, registry or IP | Yes |
| `S9-destroy.sh` | Deploy key removed first (a GitHub error never blocks the destroy); destroy 61; no cluster, instance, secret, NAT gateway, Elastic IP, pod role or `zpp88-session` deploy key left | Ends |

## If something goes wrong

- `root-dev` or `inventory-dev` not Synced: the stage prints the Application conditions (masked). A repository error means the deploy key or repository secret; a project error means a manifest outside `zen-pharma-dev`. Fix in a zen-gitops pull request, never by hand in the cluster (self-heal would revert it).
- The migration Job fails: the sync stops before wave 0, so no Deployment is created. Read the masked Job log, fix in a pull request, then let Argo CD retry.
- S3 stops on a dropped stream (`websocket: close 1006`): run S3 again; every step is re-runnable (ZPP-89).
- The admin password is refused (`PAM authentication failed`): the admin can SET ROLE into `rds_iam`, so RDS made it IAM-only (ZPP-89). Run `S3-recover.sh` (one IAM token login as the admin, `REVOKE`, password login proven again), then S3 again, and record it on the ticket. Used on 2026-12-14 with the older S3.
- A deploy key is left after S9: delete it in the zen-gitops settings (Deploy keys), then rerun S9 until every leftover check passes.
