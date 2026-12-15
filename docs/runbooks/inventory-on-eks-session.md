# Runbook: inventory service on dev EKS (ZPP-73, ZPP-77)

One paid session: deploy dev, run the inventory migration Job and the service
with IAM database login, prove the controls, collect masked evidence, destroy.
Scripts: `scripts/aws-session/zpp-73/`. Masking rules: `scripts/aws-session/README.md`.

## Before the session (free)

- `~/zpp-proof/zpp73/local.env` holds `EXPECTED_ACCOUNT_ID=...` (`chmod 600`).
- `~/zpp-proof/zpp73/image.env` holds `INVENTORY_DIGEST` (written when zen-pharma-backend #41 published).
- `~/zpp-proof/images.env` and `~/zpp-proof/global-bundle.pem` from the ZPP-70 preparation.
- zen-infra main contains 66fb9c5; zen-gitops main contains ff11e53; both clean.

## Stop rule

Stop when a step is not understood within 15 minutes, or 2 h 30 after S1:
run `S9-destroy.sh`. Every stage stops on the first unexpected result.

## Stages

| Stage | Proves | Paid |
|---|---|---|
| `S0-preflight.sh` | Identity; tools; images and CA pinned; repositories at merged commits; dev overlay inputs git-ignored; the image verifies (signature and SBOM attestation, inventory-ci on main); nothing running | No |
| `CONFIRM_HOME_NETWORK=yes S1-deploy.sh` | Local preview: dev 61 to add, shared no changes; endpoint allow-list set; rejected run re-run to the approval gate | Starts |
| `S1b-wait.sh` | Applied plan equals the preview | Yes |
| `S2-connect.sh` | Exactly two Pod Identity associations; capacity above the threshold set beforehand (largest pod fits one node; 750m CPU and 1536Mi free in total); overlay inputs written and ignored | Yes |
| `S3-users.sh` | `svc_inventory` and `svc_inventory_migrate` LOGIN with `rds_iam`, no password; schema created in one transaction, owned by the migration user (ZPP-89); a fresh admin password login works after it; the admin cannot SET ROLE into `rds_iam`; re-runnable | Yes |
| `S4-prereq.sh` | Render uses the image by digest only; namespace enforces Pod Security restricted | Yes |
| `S5-credentials.sh` | Each service account gets its own role with no API token mounted; default gets none; each can log in only as its own database user | Yes |
| `S6-migrate.sh` | No Deployment before the Job completes; Flyway applies the migrations as the owner; every table owned by it | Yes |
| `S7-run.sh` | Deployment ready with hardening as admitted; runtime user refused DDL and DELETE (42501); smoke test (GET, POST 201, 10 + 5 = 15); the pool's sessions are `svc_inventory` over TLS; privileged pod refused | Yes |
| `S8-evidence.sh` | Overlay inputs removed; masked evidence with no account ID, host, registry or IP | Yes |
| `S9-destroy.sh` | Destroy 61; no cluster, instance, secret, NAT gateway, Elastic IP or pod role left | Ends |

## If S5 fails for a service account with credentials expected

That is the open question from ZPP-77: whether EKS Pod Identity works with
`automountServiceAccountToken: false`. Record the result, then decide on the
field in a pull request to zen-gitops; do not patch the cluster by hand.
