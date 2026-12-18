# ADR-009: Third-party CI images from a GHCR mirror

Status: Accepted (2026-12-17, ZPP-93)

## Context

Two required checks pull third-party images from Docker Hub without
logging in: zen-gitops `manifests` (`kindest/node`, for its kind cluster) and
zen-infra `session-scripts` (`postgres`, a service container). Both are pinned
by digest.

On 2026-12-16 Docker Hub refused pulls from GitHub-hosted runners
(`unauthorized`, then `toomanyrequests: too many failed login attempts`) for
about an hour. zen-gitops CI could not start its kind cluster, and two pull
requests were blocked by an outage outside our code. A required check that
depends on an outside service's anonymous goodwill is a supply-chain and an
availability risk.

## Options

| Option | Verdict |
|---|---|
| **A. Mirror the pinned images to GHCR from one repository; CI pulls by the same digest with a read-only `GITHUB_TOKEN`** (chosen) | No stored secret, no AWS dependency, no cost at this size; the digest stays the trust anchor |
| B. Copy them to Amazon ECR; CI pulls through an OIDC role | Works, but every CI run would depend on AWS and need new IAM roles |
| C. Cache the image in the Actions cache, keyed by digest | Cheapest, but a cache miss during an outage still fails |
| D. Log in to Docker Hub (a token, or Docker's OIDC for organizations) | A stored secret or a paid organization, and still Docker Hub's availability |

## Decision

1. A private repository, `zen-ci-images`, holds the allowlist (`images.txt`:
   name, source, tag and digest) and the only workflow allowed to write
   packages. It runs on main only, with `GITHUB_TOKEN`.
2. The copy uses `skopeo copy --all --preserve-digests` (every platform; it
   fails rather than change a digest). Then each manifest is read back from
   GHCR, by digest and by tag, and the copy is refused unless it hashes to the
   pinned digest. That proof does not rely on skopeo.
3. The packages are private. A consumer repository is given read access per
   package ("Manage Actions access") and pulls by the same digest with its own
   read-only `GITHUB_TOKEN` (`packages: read`): `docker login` for kind in
   zen-gitops, service-container `credentials` here.
4. zen-gitops keeps the upstream pin for local runs and checks, before it
   starts, that the mirror pin names the same digest.

## Consequences

- A Docker Hub outage no longer blocks the two required checks. Adding or
  updating an image is a reviewed change to `images.txt`, then one access
  grant per new package.
- GHCR becomes the dependency instead. It is GitHub's own registry, used with
  the job's own token.
- Accepted risk: zen-infra is public. GitHub warns that forks of a public
  repository given access to a private package may be able to read it. The
  mirrored images are public upstream, so nothing private is exposed.
- App images' base images are out of scope (their own build pipelines); a
  later ticket if needed.

## Sources

Checked 2026-12-17:

- [skopeo-copy(1): `--all`, `--preserve-digests`](https://dyn.manpages.debian.org/trixie/skopeo/skopeo-copy.1.en.html)
- [GitHub Docs: about permissions for GitHub Packages ("Manage Actions access")](https://docs.github.com/en/enterprise-cloud@latest/packages/learn-github-packages/about-permissions-for-github-packages)
- [GitHub Docs: publishing and installing a package with GitHub Actions](https://docs.github.com/en/packages/managing-github-packages-using-github-actions-workflows/publishing-and-installing-a-package-with-github-actions)
- [GitHub changelog: private registry support for job and service containers](https://github.blog/changelog/2020-09-24-github-actions-private-registry-support-for-job-and-service-containers/)
