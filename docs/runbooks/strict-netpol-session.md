# Runbook: strict network policy mode on dev EKS (ZPP-91, ZPP-90)

One paid session, as the ZPP-39 session (`netpol-dev-session.md`), with four
new things to prove on EKS:

1. Strict mode closes the start-up window ADR-008 recorded: a new pod gets no
   egress before its policies apply (T0), not only after them (T45).
2. The platform policies work under strict: CoreDNS (zen-gitops
   `platform/kube-system` and `platform/kube-system-env/dev`) and Argo CD
   (`platform/argocd-env/dev`, ZPP-90), with the Argo CD sync still healthy.
3. A pod in `argocd` with none of Argo CD's labels gets DNS only: no internet,
   no GitHub SSH, no API server, no IMDS (the EKS proof for ZPP-90).
4. IMDS is closed by each layer alone: by policy (strict, T0 and T45) and, where
   a policy allows the path, by the hop limit (no IMDSv2 token reaches a pod).

Scripts: `scripts/aws-session/zpp-91/` (built from `zpp-39/`; SQL and output
checks from `zpp-73/`, deploy-key helpers from `zpp-87/keys.sh`). Masking
rules: `scripts/aws-session/README.md`.

## How strict mode is switched on

Mode is a Terraform variable (`network_policy_enforcing_mode`, default
`standard`). The session deploys in standard mode as every push does, installs
the platform policies, then `S4c-strict.sh` starts a manual run of
terraform-deploy on main with `network_policy_mode=strict`. That run needs the
same environment approval as any apply. Its plan may change only the vpc-cni
add-on, in place (the `rds.force_ssl` drift seen on Dec 17 is fixed in the
RDS module, ZPP-95). Since ZPP-94 the run's review job plans before the
approval: S4c checks that plan first and only then asks you to approve, and
the apply job refuses any plan that differs from it (keyed fingerprint). The
order matters: strict mode denies a pod everything until a policy allows it,
so CoreDNS and Argo CD must have their policies before the switch.

A later push to main applies standard again (ADR-008 amendment). That is the
intended default until ZPP-91 closes.

## How the network is tested

`reach.sh` and `check_reach` as in ZPP-39 (`open`, `timeout`, `error`; an
`error` is never read as blocked). Each test pod is new and has a name with a
unique prefix: the VPC CNI identifies a standalone pod by its name up to the
last hyphen.

1. **Control** (`ctlprobe`, in `dbadmin`, label `zen-pharma.io/control=true`):
   a session policy allows it everything. After 30 seconds the database, the
   internet, Argo CD's metrics Service, GitHub SSH and the API server must all
   answer. Without this, a `timeout` below proves nothing.
2. **Inventory** (`invprobe`): only the chart's policies apply. At T45: the
   database and the Pod Identity agent `open`; the internet, IMDS and Argo CD's
   metrics Service `timeout`. At T0 neither the internet nor IMDS may be
   `open` (on Dec 15, in standard mode, both were).
3. **Argo CD** (`argoprobe`, in `argocd`): at T45 the internet, GitHub SSH,
   the API server and IMDS must all `timeout`.
4. **IMDS hop limit** (`imdsprobe`, in the session namespace `imdscheck`,
   whose only policy allows TCP 80 to IMDS): a GET without a token must return
   401 (the path is open), and the token request must return no token.

## Before the session (free)

- A fresh `~/zpp-proof/zpp91` with `local.env` and `image.env` only. A folder from an earlier session holds its state and evidence: move it aside (for example to `zpp91-<date>`, as PREP-94S did) and copy the two files from it.
- `~/zpp-proof/images.env` and `~/zpp-proof/global-bundle.pem` from the ZPP-70 preparation; `AWSCLI_IMAGE` must contain curl (S0 checks).
- `lib.sh` names a deploy run rejected at the gate (`RERUN_ID`, re-runnable for 30 days) and its commit (`INFRA_COMMIT`); main has no infrastructure change since (S1 checks). The `dev-plan` environment and the fingerprint key exist (ZPP-94).
- zen-gitops at `origin/main`, clean, containing the commit `lib.sh` names as `GITOPS_COMMIT` (the kind ingress-only change). S0 refuses a placeholder.
- The kind rehearsal passed on that zen-gitops commit.
- `gh` signed in with admin rights on zen-gitops; the repository has no deploy key.
- Run from a worktree of zen-infra main.

## Stop rule

Stop when a step is not understood within 15 minutes, or 2 h 30 after S1:
run `S9-destroy.sh`. Every stage stops on the first unexpected result. Run the
whole session from one network (the EKS endpoint allow-list). Budget about
50 minutes.

## Stages

| Stage | Proves | Paid |
|---|---|---|
| `S0-preflight.sh` | As ZPP-39, plus: `GITOPS_COMMIT` pinned; the dev service CIDR read from `envs/dev/main.tf` and both dev platform policies name its first host as the API server; `AWSCLI_IMAGE` has curl | No |
| `CONFIRM_HOME_NETWORK=yes S1-deploy.sh` | As ZPP-39, plus the preview shows `NETWORK_POLICY_ENFORCING_MODE = "standard"`, the pinned service CIDR and `rds.force_ssl` with `pending-reboot` (ZPP-95); the same checks on the review job's plans before it asks you to approve (ZPP-94) | Starts |
| `S1b-wait.sh` | Applied plan equals the preview | Yes |
| `S2-connect.sh` | As ZPP-39, plus: standard mode in the add-on and in every `aws-node` container; the kubernetes Service has the expected address; the two CoreDNS policies installed; a pod resolves an outside name and a Service name | Yes |
| `S3-users.sh` | As ZPP-39, plus the session policies in `dbadmin` (admin pod: DNS and the database subnets; control pod: anything) | Yes |
| `S4-argocd.sh` | As ZPP-39, plus Argo CD's nine policies from `platform/argocd-env/dev` | Yes |
| `S4c-strict.sh` | The approved manual run: one apply job; its plan checked by `check_strict_plan` (`plan.sh`): the vpc-cni mode change and nothing else; strict in the add-on and every `aws-node` container; CoreDNS restarted; Argo CD Applications Synced and Healthy under strict | Yes |
| `S5-credentials.sh` | As ZPP-39, now under strict | Yes |
| `S6-sync.sh` | As ZPP-39 | Yes |
| `S7-run.sh` | New inventory pods start Ready under strict; the rest of ZPP-39's S7; the four network tests above | Yes |
| `S8-evidence.sh` | Session namespaces, pods, ConfigMaps and policies removed; PolicyEndpoints recorded; masked evidence clean | Yes |
| `S9-destroy.sh` | As ZPP-39, with the `zpp91-session` deploy key | Ends |

## Session record (2026-12-17, morning)

85 of 150 minutes; 61 destroyed, nothing left. Strict mode proven: at T0 a
new inventory pod reached only the database and the Pod Identity agent (on
Dec 15, in standard mode, the internet and IMDS answered at T0). A pod in
`argocd` with none of Argo CD's labels reached nothing (ZPP-90). With a
policy allowing the path, IMDS answered 401 and no token reached the pod.
Two stops, both on our scripts, both fail-closed:

- S2: `PG_IMAGE: unbound variable`. The DNS check ran before anything
  loaded `images.env` (later stages load it in `need_cluster`). Fixed in the
  session worktree, S2 rerun; now in S2.
- S4c: the strict plan had 2 in-place changes, not 1. The second was the RDS
  parameter group: `rds.force_ssl` removed and re-added with the same value
  1, only `apply_method` differing (`pending-reboot` as AWS reports it,
  `immediate` as our code says). No security change, no reboot. Understood
  within the stop rule and accepted; S4c's post-switch checks ran unchanged
  from a session-only file. The RDS module now writes the apply method AWS
  stores (ZPP-95), and S4c again accepts the mode change alone. The approver could not see the plan before approving
  (ZPP-94).

## Session record (2026-12-17, evening: ZPP-94 and ZPP-95)

53 of 150 minutes; 61 destroyed, nothing left. Scripts from main 3d84bb5,
re-running the #50 merge run (`RERUN_ID` 50195067109). No stop, no
workaround.

- S1: the review job planned first; S1 checked its plans (dev 61 to add with
  `rds.force_ssl` `pending-reboot`, shared no changes) and only then printed
  APPROVE NOW. Both apply jobs printed `plan matches the reviewed plan`
  before applying.
- S4c: the strict run's review plan was checked before the approval: one
  in-place change, the vpc-cni mode. The apply job matched the reviewed
  fingerprint; Plan and Apply 0 / 1 / 0. The RDS parameter group was only
  refreshed: the Dec 17 morning drift is gone (ZPP-95).
- S2 to S8 as in the morning: strict mode closes the start-up window, a pod
  in `argocd` without Argo CD's labels reaches nothing, the IMDS hop limit
  holds. 69 masked evidence files.

## If something goes wrong

- S2 DNS check fails: CoreDNS's egress policy does not match this cluster's resolver or API address. Do not switch to strict. Destroy, fix in zen-gitops.
- S1 or S4c stops on the review plan: nothing has been applied. Reject the run at the approval gate, read `01-review-*.log` or `04c-review.log`, and record it.
- An apply job fails at "Match the reviewed plan": the state or code changed between review and approval; nothing was applied. Find out what changed before re-running.
- S4c stops on the apply log: the apply ran. Read `04c-apply.log`, record it on ZPP-91, then decide: S9, or back to standard with another manual run.
- After S4c, an Application is not Healthy within 5 minutes: strict mode blocks a flow it needs. Read the Application's conditions and the PolicyEndpoints; record on ZPP-90 or ZPP-91. To return to standard, start terraform-deploy again with `network_policy_mode=standard` (or push), then continue or destroy.
- Inventory or Argo CD shows `open` where `timeout` is expected: record it on ZPP-91 (or ZPP-90 for `argoprobe`) with the masked evidence. Never change policies by hand: self-heal reverts them, and the fix belongs in a zen-gitops pull request.
- `imdsprobe` receives a token: the hop limit does not hold. Record it on ZPP-91 at once, then S8 and S9.
- The rest as in `netpol-dev-session.md` and `chart-dev-session.md`.
