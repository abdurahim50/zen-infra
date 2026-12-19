# Runbook: Argo CD Git egress through the proxy, on dev EKS (ZPP-100, ADR-010)

One paid session: the ZPP-91 session (`strict-netpol-session.md`: strict
mode, platform policies, IMDS proofs) run again as a regression check, with
Argo CD reading zen-gitops the ZPP-99 way. New things to prove on EKS:

1. Argo CD reads zen-gitops over HTTPS with the read-only GitHub App (no
   deploy key), and squid's log shows the Git and token traffic
   (`CONNECT github.com:443`, `CONNECT api.github.com:443`).
2. A pod with the repo server's label, under strict mode, gets tunnels
   through the proxy to `github.com:443` and `api.github.com:443` only
   (`example.com:443` and `github.com:22` refused with 403), and reaches
   nothing directly (443 and 22 time out), while the control pod reaches the
   internet and GitHub SSH.
3. Another pod in `argocd` cannot reach the proxy at all.

Scripts: `scripts/aws-session/zpp-100/`, copied from `zpp-91/` (its
`plan.sh` and `netpol.sh` are used from there). Changes from `zpp-91`, so the
diff is the review: S0 checks the App credentials and that zen-gitops has
no deploy key; S2's capacity threshold includes the proxy; S4 installs the
egress proxy and writes the App repository Secret instead of a deploy key;
S4c also requires the proxy's policies before strict; S7 adds the egress
probes; S9 has nothing to delete in GitHub and checks there is no deploy key.

## Before the session (free)

- As in `strict-netpol-session.md`, with the folder `~/zpp-proof/zpp100`
  (copy `local.env` and `image.env` from the last session's folder).
- `~/.config/zen-pharma` (700) holds `argocd-app.pem` and `argocd-app.env`
  (600): the App key and IDs, checked with APP-99. Never printed.
- zen-gitops at `origin/main`, clean, containing `GITOPS_COMMIT` (`d448cca`,
  PR #19). The kind rehearsal (REH-99, 37/37) passed on it.
- zen-gitops has no deploy key.
- `RERUN_ID` is the run re-run in ZPP-91: re-runnable until about mid-January
  (30 days after it started). After that, name a newer rejected run.

## Stop rule

As in ZPP-91: 15 minutes not understood, or 2 h 30 after S1, run
`S9-destroy.sh`. One network for the whole session. Budget about 1 h 45.

## If something goes wrong

- S4 stops on squid not ready: read `04-proxy-pods.txt`; the gate proves the
  same manifests on kind, so look for an EKS difference (image pull through
  the NAT, Pod Security).
- root-dev not Synced/Healthy in S4: read its conditions. "failed to list
  refs" means Git or the token exchange did not get through: check squid's log
  (`kubectl -n egress-proxy logs deploy/squid`) for `TCP_DENIED` or nothing at
  all (the repo server did not use the proxy).
- S7 egress probe differs: record it on ZPP-100 with the masked evidence;
  never change policies by hand.
- S7 stops part-way: fix the cause and run all of S7 again. Since ZPP-102 it
  is safe to run twice: the privilege probe skips the existing session item
  (`ON CONFLICT (sku) DO NOTHING`, still refused with 42501 without INSERT)
  and the smoke test expects the quantity it read first plus 5. `S7b-rest.sh`
  belongs to the Dec 18 record only.
- An App key is suspected leaked: delete it in the App settings and restart
  the repo server (`kubectl -n argocd rollout restart deploy/argocd-repo-server`):
  tokens already issued stay valid for up to an hour otherwise (ZPP-99).
- The rest as in `strict-netpol-session.md`.

## Session record (2026-12-18, 64 minutes)

Scripts from main `ba14a82` (PR #57), zen-gitops at `d448cca`. Same network
throughout; 64 of 150 minutes; everything destroyed.

| Stage | Result |
|---|---|
| S0 | Identity, images (`connect.sh` runs in the probe image), repositories, no deploy key, App credentials present, image signature and SBOM verified |
| S1, S1b | Review plans as expected (dev 61 to add, shared no changes); approved; 61 added |
| S2 | 2 nodes; Pod Identity; standard mode; CoreDNS under its own policies; 3360m CPU free (threshold 1300m) |
| S3 | Both users IAM login only; schema owned by `svc_inventory_migrate`; the admin cannot take the owner role |
| S4 | Argo CD's 9 policies, `HTTPS_PROXY` set; squid with its 4 policies; the App repository Secret; root-dev Synced/Healthy over HTTPS; squid logged `CONNECT github.com:443` (4) and `api.github.com:443` (1) |
| S4c | Manual run: one in-place change, vpc-cni to strict; Applications Synced/Healthy under strict |
| S5, S6 | As in ZPP-91 |
| S7 | As in ZPP-91 (control open; inventory and argocd probes dropped as expected; start-up window closed at T0), plus: the argocd probe cannot reach the proxy; the repo-server probe `gh=200 api=200 example=403 gh22=403 direct443=timeout direct22=timeout` |
| S7b | IMDS (GET 401, no token); Pod Security refused a privileged pod; self-heal; AppProject refusals |
| S8, S9 | 72 masked evidence files clean; 61 destroyed; nothing left; no deploy key on zen-gitops |

Deviations:

1. S7 stopped after every probe had passed, on its squid log check: squid
   logs a refused CONNECT as `TCP_DENIED_ABORTED/403` when the client closes
   first, and the check expected `TCP_DENIED/403` only. The line was fixed in
   the worktree (now on main) and both refusals were in the log.
2. A full S7 re-run then stopped at R2 with 23505 (duplicate key): the
   privilege probe and the smoke test write fixed rows, so S7 cannot run
   twice (fixed since in ZPP-102). Not a privilege change: the permission check passes
   before the unique check, and the first run had R2 `rc=0`.
3. `S7b-rest.sh` (now on main) ran only what had not run, after confirming
   the first run's egress evidence.
