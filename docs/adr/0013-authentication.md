# ADR-013: Authentication and authorization: Spring Security Authorization Server, gateway as backend-for-frontend

Status: Accepted (2026-12-20, ZPP-118). Not built yet: ZPP-55 (auth
service), ZPP-54 (gateway) and ZPP-119 (UI) implement it.

## Context

The platform has one user-facing service so far (inventory) and no sign-in:
anyone who can reach the UI can read stock, and stock adjustments record no
actor. Six more services are planned, starting with an authentication
service and an API gateway. How users sign in and how services trust that
shapes every later service, so it is decided before the first line of auth
code (DoD: an ADR before code for a security-critical component).

Requirements:

- Users are staff of a regulated manufacturer. Every action that changes
  data must carry a unique user identity, and roles must limit what each
  user can do (least privilege; audit trail).
- The browser application is a single-page app served by nginx on the same
  origin as the API (ADR-006, ZPP-48).
- Services are Java 21 / Spring Boot (and one Node.js service), run in
  Docker Compose locally and on two small EKS nodes in dev (ADR-004).
- $30 monthly budget; every control proven locally first.

## Threat model

- **Assets:** user credentials; tokens and sessions; the right to change
  stock, quality and supplier records; the signing keys that make tokens
  trusted; the user and role store.
- **Ways in:** password guessing and credential stuffing against sign-in;
  a script injected into the browser application stealing a token;
  self-registration or role assignment by the user; a forged or replayed
  token; a stolen token used for long; a leaked signing key or password
  hash database; tokens in URLs and logs.
- **Top risks:** account takeover; privilege escalation to ADMIN; services
  trusting a token they did not verify; a single shared secret that every
  service must hold.

## Options: who signs users in

| Option | Fit | Cost and operations | Verdict |
|---|---|---|---|
| **A. Spring Security Authorization Server** in our own auth service (OAuth 2.1 and OpenID Connect 1.0; part of Spring Security 7) | Same Java 21 / Spring Boot stack and golden path as our other services; standard protocol endpoints (authorization, token, JWKS, revocation) | One small service; runs in Compose and on our nodes; $0 | **Chosen** |
| B. Our own minimal token service (hand-written login and JWT issuing) | Smallest code size | We own protocol and cryptography details that a maintained framework already gets right | Rejected |
| C. Keycloak | Complete product (admin console, MFA, federation) | Vendor sizing starts at about 1 GB of memory per pod; its own upgrade and advisory stream | Rejected for dev on two small nodes; revisit if federation or a full admin console is needed |
| D. Amazon Cognito | Managed; Lite and Essentials free up to 10,000 monthly active users | No local equivalent for Compose; sign-in and user data tied to one cloud | Rejected: local-first proof and portability |

Spring Authorization Server moved into Spring Security 7 (same Maven
coordinates, versions on the Spring Security line). The standalone 1.5.x
line is no longer supported, so we use the Spring Security module at the
version our Spring Boot release manages, checked when ZPP-55 starts.

## Decision

1. **Identity source.** The auth service (ZPP-55) is an OAuth 2.1 /
   OpenID Connect authorization server built on Spring Security's
   authorization server module. We configure it; we do not hand-write
   token, signature or password code. It owns the user and role store in
   its own database schema, with its own database user (golden path).
2. **Browser session: the gateway is a backend-for-frontend (BFF).**
   - The gateway (ZPP-54) is the only OAuth client the browser deals with:
     a confidential client using the authorization code flow with PKCE.
   - Tokens never reach the browser. The gateway keeps them server-side
     and gives the browser one session cookie: `HttpOnly`, `Secure`,
     `SameSite=Strict` (or `Lax` if the sign-in redirect needs it, decided
     in ZPP-54 with a test), scoped to our origin.
   - State-changing requests also need a CSRF token; the browser
     application sends it from a readable cookie or response header.
   - The sign-in form is served by the auth service, not by the browser
     application; the UI (ZPP-119) redirects to it and handles the return,
     401 and sign-out. Nothing is stored in `localStorage` or
     `sessionStorage`.
3. **Access tokens: signed JWTs, short-lived, checked locally.**
   - Signed with ES256 (ECDSA P-256). Lifetime 5 minutes.
   - The public keys are published at the auth service's JWKS endpoint.
     The gateway and every service check signature, issuer, audience,
     expiry and not-before locally; no call to the auth service per
     request. Tokens without the expected audience are refused.
   - Roles travel as a claim; services authorize on the role and on the
     subject (a user may only act on what the role allows; the subject is
     recorded on every change).
   - The gateway relays the access token to services on each call;
     services never see the session cookie.
   - Tokens never appear in URLs or logs.
4. **Signing keys.** The private key comes from the platform's secret
   store (Compose: a git-ignored, generated key file; EKS: decided in the
   deploy story), never from the image or Git. Rotation: a new key is
   added to the JWKS before it signs anything, and the old one is removed
   only after the longest token it signed has expired.
5. **Passwords.** Argon2id with at least OWASP's minimum: 19 MiB memory,
   2 iterations, parallelism 1. Parameters are set explicitly (not left to
   framework defaults), stored with each hash so they can be raised later,
   and the hash time is measured on our image so a sign-in stays well
   under one second. Passwords are never logged, returned or emailed.
6. **Accounts and roles: admin-only, least role.**
   - No public sign-up. An administrator creates accounts and assigns
     roles; a new account gets `VIEWER`.
   - Roles: `ADMIN`, `PHARMACIST`, `MANUFACTURER`, `QC_ANALYST`,
     `SUPPLIER`, `VIEWER`. A user can never change their own role.
   - The first administrator is created by a one-time, idempotent
     bootstrap job. Its generated password is delivered through the
     secret store, never printed in CI or job logs, and must be changed at
     first sign-in. No account or password is seeded by a migration.
   - API responses about users never include password hashes.
7. **Guessing and stuffing.**
   - Per account: after 5 failed sign-ins, a growing delay and a
     15-minute lock. The account recovers on its own; an administrator can
     unlock it earlier. (A lock that only an admin can lift would let
     anyone lock out any user.)
   - Per client address: a rate limit at the gateway on the sign-in path.
   - One generic error for every failure ("Invalid username or password").
   - Each success and failure is logged with user and time, never with the
     password; a burst of failures raises an alert.
8. **Sessions.** At most 8 hours, and 30 minutes idle, both enforced by
   the gateway server-side. Refresh tokens stay at the gateway and rotate
   on use. Sign-out ends the gateway session and revokes the refresh token
   at the auth service.
9. **Multi-factor authentication: later, for all roles.** TOTP needs
   enrollment, secret storage, recovery and its own UI and tests; it is a
   separate story (ZPP-120). Until then, the controls above and admin-only
   account creation carry the risk.

## Consequences

- **Gateway work grows, UI work shrinks:** the gateway runs the OAuth flow,
  the session and CSRF protection (ZPP-54); the UI only redirects, shows
  the signed-in user and handles 401 and sign-out (ZPP-119).
- **Revocation is not instant for access tokens:** a revoked session stops
  at the gateway at once, but an access token already relayed stays valid
  for up to 5 minutes. Accepted for this short lifetime.
- **Every service becomes a resource server:** each checks the token
  itself. The golden path gains this as a step, with tests for a missing,
  expired, wrong-audience and wrongly signed token.
- **Service-to-service calls start here:** the gateway calling services is
  the trigger for mTLS (ADR-012). ZPP-54 cannot ship without it on EKS;
  locally in Compose, the token checks and network separation apply.
- **No MFA yet:** accepted until ZPP-120; recorded as a known gap.
- **Audit trail:** the token subject is recorded on every data change
  (inventory adjustments first).

## Controls (mapped, not certified)

- NIST SP 800-53 IA-2 (identification and authentication), IA-5
  (authenticator management: password hashing, first-admin bootstrap),
  AC-2 (account management: admin-only accounts), AC-3 and AC-6 (role-based
  access, least privilege), AC-7 (unsuccessful logon attempts), AC-11 and
  AC-12 (session lock and termination), SC-23 (session authenticity),
  AU-2 and AU-3 (sign-in events, actor on every change).
- 21 CFR Part 11 lens: unique user identity on each record change.

## Sources (checked 2026-12-20)

- Spring Authorization Server moving to Spring Security 7.0:
  https://spring.io/blog/2025/09/11/spring-authorization-server-moving-to-spring-security-7-0
- Spring Security reference, OAuth 2.1 Authorization Server:
  https://docs.spring.io/spring-security/reference/servlet/oauth2/authorization-server/index.html
- Spring Security reference, password storage (Argon2PasswordEncoder):
  https://docs.spring.io/spring-security/reference/features/authentication/password-storage.html
- RFC 9700 (BCP 240), Best Current Practice for OAuth 2.0 Security:
  https://www.rfc-editor.org/rfc/rfc9700
- RFC 10017 (BCP 212), OAuth 2.0 for Browser-Based Applications (BFF):
  https://www.rfc-editor.org/rfc/rfc10017
- RFC 8725 (BCP 225), JSON Web Token Best Current Practices:
  https://www.rfc-editor.org/rfc/rfc8725
- OWASP Password Storage Cheat Sheet:
  https://cheatsheetseries.owasp.org/cheatsheets/Password_Storage_Cheat_Sheet.html
- OWASP Authentication Cheat Sheet:
  https://cheatsheetseries.owasp.org/cheatsheets/Authentication_Cheat_Sheet.html
- NIST SP 800-63B-4, session management:
  https://pages.nist.gov/800-63-4/sp800-63b/session/
- Keycloak sizing (memory per pod):
  https://docs.redhat.com/en/documentation/red_hat_build_of_keycloak/26.0/html/high_availability_guide/concepts-memory-and-cpu-sizing-
- Amazon Cognito pricing (feature plans, free tier):
  https://aws.amazon.com/cognito/pricing/
