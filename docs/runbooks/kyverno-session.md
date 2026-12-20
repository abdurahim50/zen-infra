# Runbook: Kyverno image admission on dev EKS (ZPP-41 step 4, ADR-011)

One paid session: the ZPP-100 session (`egress-proxy-session.md`: strict
mode, platform policies, IMDS proofs, Argo CD over HTTPS through the egress
proxy) run again as a full regression, with Kyverno enforcing signed images
in the application namespaces. The kind rehearsal (zen-gitops
`scripts/rehearse-kyverno-kind.sh`, 25/25 on Dec 20) proved the policy, the
exception and the guard with our real images; this session proves what kind
cannot:

1. Kyverno gets registry access from its read-only Pod Identity role
   (ZPP-107) through its AWS helper: no pull Secret.
2. ECR is reached through the interface endpoints (`NO_PROXY`); only
   Sigstore TUF and ECR's layer bucket go through squid's port 3129, and
   squid refuses nothing Kyverno asks for.
3. The API server reaches the webhook under the dev ingress rule, and
   Argo CD's migration Job and Deployment are admitted under the policy.
4. The same refusals as on kind; the guard; a Kyverno outage fails closed
   and leaves running pods alone.
5. Where the API server calls the webhook from (the subnets of the EKS
   control-plane interfaces), saved locally to narrow the dev ingress rule
   in zen-gitops afterwards.

Scripts: `scripts/aws-session/zpp-41/`, copied from `zpp-100/` (its
`plan.sh` and `netpol.sh` still come from `zpp-91/`). Changes from
`zpp-100`, so the diff is the review:

| Stage | Change |
|---|---|
| `lib.sh` | Re-run of the run rejected when zen-infra #63 merged (`d053fe7`, dev 68 to add); zen-gitops `b122027` (#24); the probe pod names; sources `kyverno.sh`; `kv_dry` and `kv_expect` (server-side dry runs) |
| `kyverno.sh` | New: pure helpers, tested by `tests/test-kyverno.sh` (27 cases; 23 fail when the helpers accept everything) |
| S0 | Kyverno, the guard and the policy build from zen-gitops; the session exception accepts the probe images; the image to deploy has 2 Sigstore bundles in ECR's OCI referrers (what Kyverno reads) |
| S1 | The plan also creates both ECR endpoints and Kyverno's Pod Identity association |
| S2 | Three associations; capacity threshold includes Kyverno (1400m, 2752Mi) |
| S4 | After squid: Kyverno and its guard. After the inventory namespace: the policy (proven to refuse a public image), then the session PolicyException (a named probe is admitted, another name is not). All before root-dev |
| S7 | Unchanged checks, now under enforcement; next stage is S7k |
| S7k | New: the Kyverno proofs (below) |
| S8 | Deletes the `notification` namespace and any exception left; records the policy, guard, webhooks and Kyverno's log |
| S9 | Also checks the interface endpoints and Kyverno's role are gone |

S7k, in order: control-plane interface subnets (saved to
`webhook-sources.txt`, never printed); every pod in `inventory` is ours by
digest or a named probe, and the policy predates the Job and Deployment;
the admission matrix (inventory as deployed, notification-service and
pharma-ui newest main images admitted; a tag, another service's digest, a
public image, a public init container refused; kube-system admitted; the
exception refuses an unlisted image); Pod Identity; the guard (scale to 0,
Deployment delete, namespace delete refused); the outage (every node
cordoned, Kyverno's pod deleted: webhooks unchanged, our image refused with
"failed calling webhook", kube-system admitted, inventory pods untouched);
squid's log for Kyverno's pod address; uncordon and recovery; the exception
deleted and a probe refused again. The nodes are uncordoned on exit, also
when a check stops the stage.

## Cost

As the ZPP-100 session, plus the two ECR interface endpoints in two zones:
about $0.04 an hour (4 endpoint network interfaces at $0.01 an hour each, the
rate in the example on the AWS PrivateLink pricing page; confirm the
us-east-1 rate there) and $0.01 per GB through them. Budget about 2 hours;
the cap is 2 h 30.

## Before the session (free)

- As in `egress-proxy-session.md`, with the folder `~/zpp-proof/zpp41`
  (copy `local.env` and `image.env` from `~/zpp-proof/zpp100`).
- `images.env`: `PG_IMAGE` and `AWSCLI_IMAGE` must be full references
  pinned by digest (`docker.io/library/...@sha256:...`): the exception
  matches the exact string. S0 checks it.
- zen-gitops at `origin/main`, clean, containing `b122027`.
- To check an image or the account by hand before the session, use the
  read-only profile: `--profile zpp-readonly` (ZPP-82; see
  `scripts/aws-session/README.md`, "AWS profiles"). The stages still run as
  `zpp-admin`.
- `RERUN_ID` 50563198599 started 2026-12-20: re-runnable until about
  January 18. After that, name a newer rejected run and its dev count.

## Order and stop rule

S0, S1, S1b, S2, S3, S4, S4c, S5, S6, S7, S7k, S8, S9. As before: 15 minutes
not understood, or 2 h 30 after S1, run `S9-destroy.sh`. One network for the
whole session. Kyverno and its guard go with the cluster: nothing to remove
first.

## If something goes wrong

- S4 stops on Kyverno not ready: read `04-kyverno-pods.txt` and
  `04-kyverno.log`. An image pull error is the NAT path (Kyverno's images
  come from `reg.kyverno.io`); a crash on start is a flag or NetworkPolicy
  difference from kind.
- S4 cannot reach the webhook (the policy dry run never succeeds): the dev
  ingress rule does not cover where the API server calls from. Record it;
  do not widen the rule by hand.
- S4 or S7k: our image refused (`policy`) on EKS but admitted on kind: read
  Kyverno's log for the verification error. `credentials` or `401` points at
  Pod Identity or the endpoint policy; a timeout points at squid (read its
  log for `TCP_DENIED`).
- S6 not Synced/Healthy: `kubectl -n inventory get events` shows a Kyverno
  denial on the Job or ReplicaSet if the policy refused our image.
- S7k stops during the outage: the exit trap uncordons the nodes; check
  with `kubectl get nodes` (no `SchedulingDisabled`) before anything else.
- A PolicyException is left: delete it with the full name,
  `kubectl -n kyverno delete policyexceptions.policies.kyverno.io session-probes`
  (`policyexception` alone resolves to the deprecated kyverno.io kind). It
  also expires 3 hours after it was made, and goes with the cluster.
- The rest as in `egress-proxy-session.md`.

## Session record (2026-12-20, 56 minutes)

Scripts from main `1c8d6bf` (PR #66), zen-gitops at `b122027`, re-run
50563198599. Same network throughout; 56 of 150 minutes; everything
destroyed. Every stage passed on its first run.

| Stage | Result |
|---|---|
| S0 | Identity, images, repositories, App credentials; Kyverno files build; the exception accepts the probes; image `159d4b900922` verifies, 2 Sigstore bundles in OCI referrers |
| S1, S1b | Review plans as expected (dev 68 to add, shared no changes); approved; 68 added in 15 minutes |
| S2 | 2 nodes; exactly 3 Pod Identity associations (Kyverno's included); standard mode; CoreDNS under its policies; 3360m CPU free (threshold 1400m) |
| S3 | As in ZPP-100 |
| S4 | squid with 5 policies; Kyverno with 7 and the guard bound with Deny; the webhook reachable; the policy (15:37:15Z) refusing a public image; the exception admitting only named probes; root-dev Synced/Healthy |
| S4c | Strict (one in-place vpc-cni change); Kyverno still decides under strict |
| S5, S6 | As in ZPP-100, under enforcement; the Job (15:38:12Z) and the Deployment (15:38:18Z) admitted after the policy |
| S7 | As in ZPP-100, under enforcement |
| S7k | All 8 parts passed: 2 control-plane interfaces in 2 subnets (saved locally); the admission matrix; Pod Identity; the guard; the outage (12 webhooks kept, our image refused, kube-system admitted, the inventory pod untouched); squid: the layer bucket (2) and Sigstore TUF (2) only; the exception deleted |
| S8, S9 | 96 masked evidence files clean; 68 destroyed; nothing left, including the interface endpoints and Kyverno's role |

Found while building, before the session: the copied S4c expected
squid's old 4 NetworkPolicies (now 5); unfixed, the session would have
stopped there.

## After the session

- Narrow `allow-webhook-from-api-server` (zen-gitops
  `platform/kyverno-env/dev`) to the ranges in `webhook-sources.txt`, with a
  pull request in zen-gitops (private); never in this repository.
- Record the result here, on ZPP-41 and in ADR-011.
