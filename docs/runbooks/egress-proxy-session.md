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
- An App key is suspected leaked: delete it in the App settings and restart
  the repo server (`kubectl -n argocd rollout restart deploy/argocd-repo-server`):
  tokens already issued stay valid for up to an hour otherwise (ZPP-99).
- The rest as in `strict-netpol-session.md`.

## Session record

(Filled in after the session.)
