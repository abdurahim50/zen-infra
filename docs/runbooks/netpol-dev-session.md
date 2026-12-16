# Runbook: default-deny NetworkPolicies on dev EKS (ZPP-39)

One paid session, as the ZPP-88 session (`chart-dev-session.md`), with one new
thing to prove on EKS: with the vpc-cni network policy agent on (ADR-008), the
chart's default-deny NetworkPolicies are enforced, and inventory still works
through the flows they allow. Scripts: `scripts/aws-session/zpp-39/` (SQL and
output checks from `zpp-73/`, deploy-key helpers from `zpp-87/keys.sh`, reach
script and check in `reach.sh` and `netpol.sh`). Masking rules:
`scripts/aws-session/README.md`.

## How the network is tested

`reach.sh` runs inside a pod and prints one line per target: `open` (the
connection was accepted), `timeout` (no answer in 3 seconds: a policy drop) or
`error` (a fast failure: refused, no route or DNS). An `error` is never read as
blocked, so a typo or a DNS failure cannot pass as a block.

1. **Control**, from the `dbadmin` namespace, which has no policy: the database,
   a public endpoint and Argo CD's metrics Service must all answer. Without
   this, a `timeout` in step 2 would prove nothing.
2. **Inventory**, from a new test pod with no probe label, so only the chart's
   policies apply. `reach.sh` runs at once (T0) and again 45 seconds later
   (T45). At T45: the database (by host name, which also proves DNS) and the
   Pod Identity agent `open`; the internet, the instance metadata service and
   Argo CD's metrics Service `timeout`. Argo CD's own policy on that Service
   accepts every namespace, so the block can only come from inventory's
   default-deny. T0 is recorded, not judged: in standard mode a new pod is
   unrestricted until the agent applies its policies (ADR-008). On Dec 15, T0
   showed the internet and IMDS open (ZPP-91).

The deployment's readiness and the smoke test (port-forward) run under
default-deny too: traffic from the pod's own node is always allowed.

The S5 probes call STS (public, 443) to show their role. S4 adds a
session-only policy, `session-probe-egress`, that allows 443 for pods labelled
`zen-pharma.io/probe=true` only; Argo CD does not track it, and S8 removes it.

## Before the session (free)

- `~/zpp-proof/zpp39/local.env` holds `EXPECTED_ACCOUNT_ID=...` (`chmod 600`).
- `~/zpp-proof/zpp39/image.env` holds `INVENTORY_DIGEST`, equal to the digest in zen-gitops `envs/dev/inventory.yaml` (S0 checks). Copy both files from `~/zpp-proof/zpp88/`.
- `~/zpp-proof/images.env` and `~/zpp-proof/global-bundle.pem` from the ZPP-70 preparation.
- zen-infra main contains 2d7ecf4; zen-gitops is checked out at `origin/main` (contains ac9f7d5: the chart's NetworkPolicies), clean.
- `gh` is signed in with admin rights on zen-gitops (deploy keys) and the repository has no deploy key.
- The kind rehearsal (`zen-gitops/scripts/rehearse-argocd-kind.sh`) passed on the zen-gitops commit in use.
- Run the stages from a worktree of zen-infra main (S1 switches the main checkout to `main`).

## Stop rule

Stop when a step is not understood within 15 minutes, or 2 h 30 after S1:
run `S9-destroy.sh`. Every stage stops on the first unexpected result. Run the
whole session from one network (the EKS endpoint allow-list).

## Stages

| Stage | Proves | Paid |
|---|---|---|
| `S0-preflight.sh` | As ZPP-88, plus: the chart has `default-deny-all` and `envs/dev` sets `network.databaseCidrs`; `PG_IMAGE` runs `reach.sh` and reports a refused port as `error` (local Docker, no network) | No |
| `CONFIRM_HOME_NETWORK=yes S1-deploy.sh` | Local preview: dev 61 to add with `enableNetworkPolicy = "true"` on vpc-cni, shared no changes; endpoint allow-list set; the run rejected at the #43 merge re-run to the approval gate | Starts |
| `S1b-wait.sh` | Applied plan equals the preview | Yes |
| `S2-connect.sh` | As ZPP-88, plus: EKS reports the vpc-cni configuration `enableNetworkPolicy: "true"`, and `aws-node` rolled out with its network policy agent (container `aws-eks-nodeagent`) running `--enable-network-policy=true` | Yes |
| `S3-users.sh` | As ZPP-88 (database users; one-transaction schema; fresh admin login) | Yes |
| `S4-argocd.sh` | As ZPP-88, plus: the session-only probe policy; Argo CD creates exactly the chart's four NetworkPolicies (wave -2) before any workload | Yes |
| `S5-credentials.sh` | As ZPP-88: each service account its own role, default none; the login matrix (under default-deny) | Yes |
| `S6-sync.sh` | As ZPP-88, plus: the four NetworkPolicies are tracked by Argo CD; policies and PolicyEndpoints recorded | Yes |
| `S7-run.sh` | As ZPP-88 (readiness and smoke test now under default-deny), plus the control and inventory network tests above (T45 must match; T0 recorded) |
| `S7b-window.sh` | Dec 15 only: S7 then tested at T0 and stopped inside the start-up window. S7b measured T0 and T45 without changing a policy, then ran the rest of S7. Kept as the record; S7 now does this itself | Yes | Yes |
| `S8-evidence.sh` | Session probe policy and test pods removed; masked evidence with no account ID, host, registry or IP | Yes |
| `S9-destroy.sh` | Deploy key removed first; destroy 61; no cluster, instance, secret, NAT gateway, Elastic IP, pod role or `zpp39-session` deploy key left | Ends |

## Session record (2026-12-15)

43 of 150 minutes; 61 destroyed, nothing left. Two stops, both on our scripts,
both fail-closed:

- S2: the agent's container is `aws-eks-nodeagent`, not the assumed
  `aws-network-policy-agent`; its arguments had `--enable-network-policy=true`.
  Fixed in the session worktree and rerun.
- S7: the new test pod ran inside the start-up window (`internet=open imds=open
  other-ns=timeout`). S7b: T0 `db, pod-identity, internet, imds open;
  other-ns timeout`, T45 `db, pod-identity open; internet, imds, other-ns
  timeout`. Then the rest of S7 passed.

## If something goes wrong

- S2 stops on the add-on setting or the agent: the policies would not be enforced. Read the masked container list it prints; do not continue to S7 (its blocked results could not be trusted). Destroy, then fix in zen-infra.
- The control fails (S7 step 1): a target is down or unreachable, not a policy result. Read `07-reach-control.txt`; fix the target, then rerun S7.
- Inventory shows `open` at T45 where `timeout` is expected: the policy is not enforced for that flow (at T0 it is the start-up window, recorded only). Record it on ZPP-39 with the masked evidence; never change policies by hand (self-heal reverts them, and the fix belongs in a zen-gitops pull request).
- Inventory shows `error`: a fast failure, not a block. Usually a wrong target or DNS; the database line shows whether DNS works.
- The deployment is not Ready after the policies arrive: the probes come from the node, so first check the agent (S2) and the pod events.
- The rest as in `chart-dev-session.md`.
