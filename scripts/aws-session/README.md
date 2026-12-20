# AWS session scripts

Scripts for the short, paid AWS test sessions: deploy dev, prove a set of
controls, collect evidence, destroy, and check that nothing is left. Each
session follows a runbook in `docs/runbooks/`.

| Folder | What it holds |
|---|---|
| `lib/mask.sh` | `mask`, `show` and `say`: the only way a script shows output |
| `lib/identity.sh` | `check_identity` and `check_network`: yes/no answers, never the value |
| `zpp-70/` | The ZPP-70 session (Nov 30, 2026), runbook `docs/runbooks/pod-identity-db-login-proof.md` |
| `zpp-73/` | The ZPP-73/77 session: inventory on dev EKS with its migration Job, runbook `docs/runbooks/inventory-on-eks-session.md` |
| `zpp-88/` | The ZPP-88 session: as `zpp-87/`, with inventory rendered by Argo CD's Helm from `charts/zen-service` and `envs/dev/inventory.yaml`; the ZPP-89 S3 (one-transaction schema, fresh admin login). Runbook `docs/runbooks/chart-dev-session.md` |
| `zpp-91/` | The ZPP-91 session: as `zpp-39/`, plus the platform policies (CoreDNS in S2, Argo CD from `platform/argocd-env/dev` in S4), `S4c-strict.sh` (the approved manual run of terraform-deploy that switches dev to strict mode), session policies for dbadmin, and in S7: new pods under strict, the start-up window closed at T0, a pod in argocd (ZPP-90), and the IMDS hop limit where policy allows the path. Runbook `docs/runbooks/strict-netpol-session.md` |
| `zpp-100/` | The ZPP-100 session: the `zpp-91/` session (its `plan.sh` and `netpol.sh` used from there) with Argo CD reading zen-gitops over HTTPS with the read-only GitHub App, through the egress proxy (ZPP-98, ZPP-99, ADR-010): no deploy key; S4 installs the proxy and the App repository Secret and proves squid carried the Git and token traffic; S7 proves a pod with the repo server's label reaches only the two listed names through the proxy and nothing directly. Runbook `docs/runbooks/egress-proxy-session.md` |
| `zpp-41/` | The ZPP-41 session: the `zpp-100/` session as a full regression with Kyverno enforcing signed images in the application namespaces (ADR-011). S4 installs Kyverno, its guard, the policy and a session PolicyException for the probe pods before root-dev; `S7k-kyverno.sh` proves the admission matrix, Pod Identity for registry access, the egress path, the guard and fail-closed; helpers in `kyverno.sh` (tested by `tests/test-kyverno.sh`). Runbook `docs/runbooks/kyverno-session.md` |
| `zpp-39/` | The ZPP-39 session: as `zpp-88/`, with the vpc-cni network policy agent on (ADR-008); proves the chart's default-deny NetworkPolicies on EKS with `reach.sh` (open, timeout or error per target) and `netpol.sh` (`check_reach`), against a control run from a namespace with no policy. Runbook `docs/runbooks/netpol-dev-session.md` |
| `zpp-87/` | The ZPP-87 session: Argo CD deploys inventory to dev EKS from zen-gitops (reuses `zpp-73/sql` and `zpp-73/checks.sh`; deploy-key helpers in `keys.sh`), runbook `docs/runbooks/argocd-dev-session.md` |
| `tests/` | `run-tests.sh` and the checks it runs (`test-mask.sh`, `test-wrapper.sh`, `test-checks.sh`, `test-keys.sh`, `test-netpol.sh`, `test-kyverno.sh`, `check-raw-output.sh`, `check-identifiers.sh`), plus `test-sql.sh`, which runs the ZPP-73 S3 and S7 SQL against PostgreSQL; the `session-scripts` workflow runs both on every pull request |

## What a session never prints

The repository is public, so no script prints, logs to screen or commits:

- an AWS account ID, or an ARN that contains one
- an IP address (public or private), including the IP allowed to reach the EKS endpoint
- an RDS or EKS host name
- an email address
- the IAM Identity Center role suffix (`AWSReservedSSO_<permission set>_<16 hex>`); the permission set name is shown

Two layers enforce this:

1. Every display goes through `show`, `say` or `| mask`. `tests/check-raw-output.sh` fails a pull request that adds a raw `cat`, `tail`, `head` or `kubectl logs`.
2. `lib.sh` runs each stage with stdout and stderr through `mask`, which also catches unexpected error messages (an AWS CLI error can quote the caller ARN).

`tests/test-mask.sh` proves each pattern is masked and fails against a mask that does nothing; `tests/test-wrapper.sh` proves the second layer masks stdout and stderr and keeps the exit code.

## Local files (outside the repository)

Session data lives in `$ZPP_SESSION_DIR` (default `~/zpp-proof/zpp70`), never in the repository:

| File | Purpose |
|---|---|
| `local.env` | `EXPECTED_ACCOUNT_ID=...` for `check_identity`. Create it yourself, `chmod 600` |
| `state.env` | Values saved between stages |
| `session-ip.hash` | First 12 hex characters of the SHA-256 of the public IP at S1, to detect a network change |
| `evidence/` | Raw evidence. `S7` writes masked copies to `masked/`; only those are shared |

## AWS profiles (ZPP-82, ZPP-83)

Two IAM Identity Center profiles share one SSO sign-in (`aws sso login --profile zpp-admin` signs in both). No other profile can sign in, and no access keys are kept on the workstation.

| Profile | Permission set | Use it for |
|---|---|---|
| `zpp-readonly` | `ZppReadOnly` (bootstrap, 4 h sessions, reads only) | Verifying an image (`cosign verify`, `verify-attestation`, its OCI referrers); checking before a session that nothing paid is running; checking after a destroy that nothing is left. It can read our ECR repositories, list EKS clusters, RDS instances, NAT gateways, Elastic IPs, VPC endpoints and secret names, and get `zen-pharma-*` roles. It cannot write, delete, change IAM or read a secret value |
| `zpp-admin` | `AdministratorAccess` | Deploying, the in-session stages, and destroying |

Reach for `zpp-readonly` first, and switch to `zpp-admin` only for a step that changes something. The session folders up to `zpp-41/` still set `zpp-admin` for every stage; the next session folder runs S0 and the leftover checks as `zpp-readonly`.

## Running a session

1. Read the runbook first, and run from the network you will stay on.
2. `bash zpp-70/S0-preflight.sh`: identity, network, tools, nothing paid running.
3. Run the stages in order. Each one stops on the first unexpected result and prints the stop rule: not understood in 15 minutes, or past 2 h 30, then run `S8-destroy.sh`.
4. End with `S8-destroy.sh`, which must report every leftover check as PASS.

## Checks

```bash
bash scripts/aws-session/tests/run-tests.sh
# needs a throwaway PostgreSQL 16+; recreates pharmadb and its roles
PSQL="docker exec -i <postgres container> psql" bash scripts/aws-session/tests/test-sql.sh
shellcheck -x scripts/aws-session/lib/*.sh scripts/aws-session/zpp-70/*.sh scripts/aws-session/tests/*.sh
```
