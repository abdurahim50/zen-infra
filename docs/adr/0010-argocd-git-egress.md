# ADR-010: Argo CD Git egress through an allow-list proxy, Git over HTTPS with a GitHub App

Status: Accepted (2026-12-17, ZPP-92); amended 2026-12-20 (ZPP-41, a second
client on its own port). Built and proven on kind and on EKS
(2026-12-18, ZPP-98, ZPP-99, ZPP-100); see Proof.

## Context

The Argo CD repo server clones zen-gitops from GitHub. Today
(ZPP-90, decision 1) it uses SSH with a per-session deploy key, and its
NetworkPolicy allows TCP 22 to any public address (private, carrier-grade
NAT, loopback and link-local ranges excluded). NetworkPolicy cannot match
host names, and GitHub's addresses change, so the rule limits the port but
not the destination.

The risk this leaves: code running in the repo server (a malicious Helm
chart or Kustomize plugin, a compromised dependency) can open TCP 22 to any
host on the internet. That is an exfiltration and command-and-control path
from the component that renders every manifest.

## Threat model

| | |
|---|---|
| Asset | The repo server: it reads Git credentials and renders every manifest the cluster runs |
| Ways in | A malicious or compromised chart, plugin or base image; a poisoned Git source |
| Top risks | Exfiltration of the Git credential or rendered secrets to an attacker host; a remote control channel; lateral movement through egress |
| Out of scope here | Exfiltration to an attacker's own repository on github.com (a domain allow-list cannot tell GitHub repositories apart); compromise of GitHub itself |

## Options

1. **AWS Network Firewall with a domain list.** Managed, on the VPC route,
   so no pod can bypass it. Domain lists match the TLS SNI or the HTTP Host
   header only, so SSH (port 22) cannot be filtered by name. Cost: about
   $0.395 per endpoint-hour plus $0.065 per GB (us-east-1, checked
   2026-12-17), roughly $285 a month for one Availability Zone. That is far
   above this project's $30 monthly budget for an always-on dev cluster.
2. **An in-cluster forward proxy with a domain allow-list.** A small proxy
   (Squid) that permits `CONNECT` only to the listed names on port 443; the
   repo server's NetworkPolicy allows egress only to the proxy (and DNS).
   The proxy resolves the name itself, so the connection goes to the real
   host for that name. No extra AWS cost; testable in the kind rehearsal.
   Weaker than option 1: the proxy pod itself has open egress on 443, and
   anything able to run in its namespace could use that.
3. **Keep the port-scoped rule** (status quo). Rejected as the end state:
   see Context.
4. **Cilium FQDN policies.** Not available: the cluster enforces policy
   with the VPC CNI (ADR-008).

Authentication, which option 1 forces and option 2 favours:

- **SSH deploy keys** (today): cannot be filtered by name; a proxy needs an
  SSH `ProxyCommand` workaround.
- **HTTPS with a GitHub App:** installation tokens expire after one hour
  and can be limited to chosen repositories and permissions; the App can
  be suspended or its key revoked centrally. Argo CD supports GitHub App
  repository credentials natively. Needs `github.com` (Git) and
  `api.github.com` (token exchange).
- **HTTPS with a personal access token:** simple, but long-lived and tied
  to a person.

## Decision

1. **Dev now: option 2.** An egress proxy in its own namespace, allowing
   `CONNECT` to `github.com:443` and `api.github.com:443` only. The repo
   server's NetworkPolicy allows egress only to the proxy and to DNS; the
   TCP 22 rule is removed. The proxy image is mirrored to GHCR and pinned
   by digest (ADR-009).
2. **Prod target: option 1** in front of option 2. AWS Network Firewall
   with a TLS SNI domain list on the VPC egress path, in strict order,
   with the Route 53 resolved-domain match so a forged SNI to another
   address is refused. Recorded with its cost; built only when a prod
   environment exists.
3. **Git over HTTPS with a GitHub App**, replacing per-session SSH deploy
   keys. App permissions: Contents read-only and Metadata read-only, installed
   on zen-gitops only. Argo CD reads the repository through a repository
   Secret holding the App ID, installation ID and private key.
4. **The App private key stays on the operator's machine**, like today's
   deploy keys. Each session writes the Kubernetes Secret from it and
   deletes it at teardown; it is never committed, printed or logged.
   Moving it to AWS Secrets Manager is the prod path, with its own ADR.

## Consequences

- The repo server can reach only GitHub, by name, through the proxy. A
  connection to any other public host on 443 or 22 is refused; this must
  be proven, not assumed (Plan, step 3).
- A new component to run and patch: the proxy. It is small, mirrored and
  pinned, and its config is the allow-list.
- The App key is long-lived (unlike per-session deploy keys); the tokens
  Argo CD uses from it are not. Losing the key means revoking it in the
  App settings, which cuts access at once.
- Accepted risk: exfiltration to an attacker's repository on github.com
  is still possible through an allowed name. Network Firewall has the same
  limit without TLS inspection.
- Session scripts change: the deploy-key helpers are retired once the App
  path is proven.

## Plan

1. ZPP-98: egress proxy and NetworkPolicy, proven in the kind rehearsal (free):
   GitHub reachable through the proxy; another host refused by the proxy;
   direct egress refused by NetworkPolicy.
2. ZPP-99: GitHub App and HTTPS repository credentials, key injected per session.
3. ZPP-100: EKS proof session: Argo CD syncs from zen-gitops through the proxy with
   App credentials, and the repo server cannot reach another public host
   on 443 or 22.

## Proof

- **Kind, on every zen-gitops pull request (ZPP-98, ZPP-99).** The manifest
  gate runs the proxy and probes it: tunnels to `github.com:443` and
  `api.github.com:443` open; `example.com:443`, `gist.github.com:443`,
  `github.com:22` and an in-cluster name refused (403); the repo server's
  direct 443 and 22 dropped; another argocd pod, and a pod copying the repo
  server's label in another namespace, get no answer; a pod with no policy
  is the positive control. Planting `http_access allow all`, or the old
  TCP 22 policy, fails exactly the checks that should catch it.
- **Kind rehearsal (ZPP-99, 37/37).** Argo CD synced over HTTPS with the App
  through the proxy; squid logged `CONNECT github.com:443` (Git) and
  `CONNECT api.github.com:443` (the App's token exchange).
- **EKS, strict mode (ZPP-100, 2026-12-18).** The same on the real cluster:
  root-dev synced over HTTPS with the App; squid logged Argo CD's Git and
  token tunnels; a pod with the repo server's label got
  `gh=200 api=200 example=403 gh22=403 direct443=timeout direct22=timeout`
  while the control pod reached the internet and GitHub SSH; a pod in argocd
  without Argo CD's labels could not reach the proxy. Session record:
  `docs/runbooks/egress-proxy-session.md`.

## Lesson: revoking an App key

Proven in the ZPP-99 rehearsal: after a key is deleted in the App settings,
GitHub issues no new installation token with it, but a token already issued
stays valid until it expires (up to an hour), and the repo server keeps it in
memory. To cut access at once: delete the key **and** restart the repo server
(`kubectl -n argocd rollout restart deploy/argocd-repo-server`), or suspend
the App's installation.

## Amendment (2026-12-20): a second client, Kyverno (ZPP-41)

Squid now serves two clients, each on its own port with its own allow-list
(ADR-011 amendment): **3128** for the Argo CD repo server (`github.com`,
`api.github.com`, unchanged) and **3129** for Kyverno's admission controller
(ECR's S3 layer bucket and `tuf-repo-cdn.sigstore.dev`; on kind also the ECR
service names, which dev reaches through interface endpoints). Squid tells
the clients apart by the port they connect to (`myportname`), and the
egress-proxy NetworkPolicies let each client reach only its own port. The
same rules still hold for both: CONNECT on 443 only, exact names, no
reverse lookup, public addresses only. Proven in the gate with live probes
(each client refused the other's port and names; Kyverno has no direct
egress) and in the Kyverno kind rehearsal (squid's log).

## Sources

Checked 2026-12-17:

- [AWS Network Firewall: stateful domain list rule groups (SNI and Host header)](https://docs.aws.amazon.com/network-firewall/latest/developerguide/stateful-rule-groups-domain-names.html)
- [AWS Network Firewall API: RulesSourceList (TLS_SNI, HTTP_HOST, Route 53 resolved domain)](https://docs.aws.amazon.com/network-firewall/latest/APIReference/API_RulesSourceList.html)
- [AWS Network Firewall pricing](https://aws.amazon.com/network-firewall/pricing/)
- [GitHub Docs: generating an installation access token for a GitHub App](https://docs.github.com/en/apps/creating-github-apps/authenticating-with-a-github-app/generating-an-installation-access-token-for-a-github-app)
- [GitHub Docs: authenticating as a GitHub App installation (HTTP-based Git access)](https://docs.github.com/en/enterprise-cloud@latest/apps/creating-github-apps/authenticating-with-a-github-app/authenticating-as-a-github-app-installation)
- [Argo CD: private repositories (GitHub App credentials, proxy)](https://argo-cd.readthedocs.io/en/latest/user-guide/private-repositories/)
- [Argo CD: declarative setup (repository Secrets)](https://argo-cd.readthedocs.io/en/latest/operator-manual/declarative-setup/)
