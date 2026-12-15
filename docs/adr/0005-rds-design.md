# ADR-005: RDS PostgreSQL design for the dev environment

- Status: Accepted (amended 2026-11-24: decision 4, instance class; 2026-12-02: migration user logs in through IAM; 2026-12-14: schema creation without an admin lockout)
- Date: 2026-11-08
- Deciders: Platform Engineering

## Context

The Zen Pharma services store their data in PostgreSQL. Sprint 3 builds the first database in `envs/dev`, in the database tier of the VPC from ADR-001, reachable from the EKS cluster from ADR-004.

This ADR records decisions made and verified during ZPP-36 (zen-infra PRs #19, #20, #21). The instance class, availability, dev backup settings, and password and authentication approach (decisions 1, 2, 3, 4 and 6) were chosen during that work; the rest follow from them and from ADR-002 and ADR-004. The ADR was written after the code merged; the Definition of Done now requires a merged ADR before the code PR for any ticket that adds a new AWS service.

Common risks this design avoids: a database password passed to Terraform as a variable (even marked `sensitive`, Terraform redacts it in plan output but stores it in plain text in state and saved plan files, so anyone who can read state can read it); automated backups turned off in non-production environments; storage on the AWS managed key instead of a customer managed key; and unrestricted outbound traffic from the database security group.

Constraints:

- Budget of $30 a month for the whole account (`zpp-monthly`, ZPP-14); dev is applied, tested and destroyed in the same session.
- Pipeline applies run as `zen-infra-apply` with the workload permissions boundary (ADR-002).
- The repository is public: no credentials, account ID or personal data in code, plan comments or logs.

## Decisions

### 1. Master password

| Option | Password in Terraform state? | Rotation |
|---|---|---|
| **A. RDS-managed (`manage_master_user_password`)** (chosen) | No: RDS creates it in Secrets Manager | Managed by RDS |
| B. `random_password` + `aws_secretsmanager_secret` | Yes, in plain text in state | Ours to build |
| C. Write-only `password_wo` with an ephemeral value | No, but Terraform still generates and handles it | Ours to build |

Chosen: **A**, with `master_user_secret_kms_key_id` set to our customer managed key so the secret is not on the AWS managed key.

Reason: RDS generates and rotates the master password, so Terraform never handles its value; applications will not use it, because IAM database authentication (decision 2) gives each service short-lived tokens for its own least-privilege user.

No password is readable from state or saved plans.

### 2. How applications log in

| Option | Notes |
|---|---|
| **A. IAM database authentication through EKS Pod Identity** (chosen) | Pods get a 15-minute token for a dedicated database user; no password stored for apps |
| B. Password from Secrets Manager via External Secrets | Works with any client, but a long-lived password sits in a Kubernetes secret |

Chosen: **A**. `iam_database_authentication_enabled = true` now; the `rds-db:connect` policy (scoped by the instance `resource_id` output) and the database users come with ZPP-37 and later tickets. The master user is for administration only, never for applications.

AWS states that IAM database authentication needs 300 to 1,000 MiB of extra memory on the instance for reliable connectivity. ZPP-37 (2026-11-24) proved the login path and measured db.t4g.micro: about 102 MiB free at rest, so the instance class moved to db.t4g.small (decision 4).

### 3. Availability

| Option | Notes | Approx. cost per hour |
|---|---|---|
| **A. Single-AZ in dev, Multi-AZ in prod** (chosen) | `multi_az` is a module variable, default `false` | $0.016 (db.t4g.micro) |
| B. Multi-AZ everywhere | Standby in a second AZ, automatic failover | about double |

Chosen: **A**. Dev is destroyed after each session, so a standby adds cost without adding anything we test.

### 4. Instance class

| Option | vCPU / memory | Approx. cost per hour |
|---|---|---|
| A. db.t4g.micro (chosen 2026-11-08, replaced 2026-11-24) | 2 / 1 GiB, Graviton (Arm) | $0.016 |
| B. db.t3.micro | 2 / 1 GiB, Intel | $0.018 |
| **C. db.t4g.small** (chosen 2026-11-24) | 2 / 2 GiB, Graviton (Arm) | $0.032 |
| D. db.t4g.medium | 2 / 4 GiB, Graviton (Arm) | about $0.065 |

**Amendment (2026-11-24): C.** In ZPP-37, 40 concurrent IAM-authenticated sessions for 10 minutes all succeeded with no failed logins, but minimum FreeableMemory was about 101 MiB during the load and about 102 MiB at rest. That is below the threshold set before the test (256 MiB) and below the 300 to 1,000 MiB AWS gives for IAM database authentication (decision 2). The load itself changed memory by about 1 MiB, so the limit is the instance size, not the pool. Six services will store data and Spring Boot's default pool is 10 connections each, so the expected pool is larger than the one tested. C doubles memory; at the apply, test and destroy rhythm it costs well under $1 a month more than A. D is more than dev needs; prod sizing is decided separately with load data. The class is set explicitly in `envs/dev/main.tf`; the module default stays a variable. Next AWS session: measure FreeableMemory at rest on C first, then set the headroom threshold and the per-service pool limit from that measurement (the source of each number is written in the ticket). Result (ZPP-70, 2026-11-30): baseline at rest 643 MiB free; threshold 321 MiB set before the load as max(300 MiB, 50% of baseline); 40 IAM-authenticated sessions for 10 minutes all succeeded with a minimum of 495 MiB free (about 3.7 MiB per session). C has the headroom for the tested pool of 40.

Original choice (2026-11-08): **A**. The operator confirmed on 2026-11-08 that us-east-1 offers PostgreSQL 18.6 on db.t4g.micro (`aws rds describe-orderable-db-instance-options --engine postgres --engine-version 18.6 --db-instance-class db.t4g.micro --region us-east-1`), and the dev apply created the instance with that combination. The pinned values are in `envs/dev/main.tf` (`engine_version`) and `modules/rds/variables.tf` (`instance_class` default). Burstable is fine for dev test sessions; prod sizing is decided with load data. `instance_class` is a module variable. Open risk: memory headroom once IAM authentication is in use (decision 2).

### 5. Version and upgrades

| Option | Notes |
|---|---|
| **A. PostgreSQL 18.6 pinned, `auto_minor_version_upgrade = false`** (chosen) | Planned upgrades are reviewed by pull request; RDS can still apply a minor upgrade for a critical security issue or when a version reaches end of support |
| B. Auto minor upgrades on | Patches arrive in the maintenance window without review |

Chosen: **A**, in us-east-1. The parameter group family is derived from the major version (`postgres18`), so a major upgrade changes the family in the same pull request.

### 6. Deletion protection, snapshots and backups

The module defaults protect against accidental deletion and keep automated backups enabled; production retention is set by the production recovery requirement. Dev overrides the defaults explicitly in `envs/dev/main.tf`:

| Setting | Module default | Dev |
|---|---|---|
| `deletion_protection` | `true` | `false` (destroyed every session) |
| `skip_final_snapshot` | `false` | `true` (snapshots would pile up) |
| `backup_retention_period` | 1 day minimum, validated 1 to 35 | 1 day |

Automated backups are never off: dev keeps one day. The setting is verified (a latest restorable time was present); a restore has not been tested yet. A restore test records the restore time and checks a known row on the restored instance before teardown; it is planned with operational readiness (ZPP-10). A new environment that forgets to set these values gets deletion protection, a final snapshot and backups by default.

### 7. Network access

- Database subnets only (no route to the internet), `publicly_accessible = false`.
- One inbound rule: TCP 5432 from the **EKS cluster security group**, which EKS attaches to managed nodes. No CIDR rules. The ticket said "node security group"; the cluster security group is the one the nodes actually carry.
- No outbound rules: the current workload requires no database-initiated outbound connections. Revisit if a feature needs one (for example an extension that calls an external service).

### 8. Encryption, TLS and logging

- Storage and the master password secret encrypted with one customer managed KMS key (`alias/<name>-rds`, rotation on, 7-day deletion window).
- Parameter group with `rds.force_ssl = 1`. RDS for PostgreSQL 15 and later already defaults this to 1, so setting it makes TLS enforcement explicit in code and protects it from a parameter group change; a non-TLS connection was refused in testing.
- `log_connections = all` and `log_disconnections = 1` (PostgreSQL 18 changed `log_connections` from on/off to a list; PR #20).
- The parameter group uses `name_prefix` with `create_before_destroy`, so a replacement does not collide with the old group (PR #21).
- PostgreSQL log exported to CloudWatch; the log group is created by Terraform first so retention is 7 days, not "never expire".

## Cost and operating model

| Item while running | Approx. per hour |
|---|---|
| db.t4g.small, single-AZ | $0.032 |
| 20 GiB gp3 storage | about $0.003 |
| KMS key, Secrets Manager secret, logs | about $0.003 |
| **Total** | **about $0.04** |

RDS adds about 15 minutes to an apply and about $0.50 a week at the current test rhythm. Within the $30 budget with the EKS costs from ADR-004.

## Consequences

- No database password exists in the repository, variables, plan output or state; verified by searching the whole state.
- Applications need IAM-auth-capable clients and a database user per service; that work lands with Pod Identity.
- db.t4g.micro proved too small for IAM authentication headroom (ZPP-37); dev now uses db.t4g.small, which passed with 40 sessions (ZPP-70). The sum of all services' maximum pool sizes (plus admin and migration connections) stays at or below 40, the tested number; going higher needs a new load test.
- Reading the master password for administration needs `secretsmanager:GetSecretValue` and `kms:Decrypt` on our key; it is read into a shell variable, never printed.
- Minor versions fall behind until someone raises a pull request; reviewed at each sprint review. RDS may still force a minor upgrade (critical security fix or end of support), and the code is then updated to match.
- Dev data does not survive a destroy; there is no data worth keeping in dev.

## Verification

The following ZPP-36 checks passed on 2026-11-08 in us-east-1; results are in the [post-merge verification comment on zen-infra PR #19](https://github.com/abdurahim50/zen-infra/pull/19#issuecomment-6728771114):

- State holds `password: null` and no password values.
- TLS connection from a pod works (`pg_stat_ssl.ssl = t`); a non-TLS connection is refused.
- The endpoint resolves to a private address and 5432 is unreachable from outside the VPC.
- One inbound rule from the cluster security group; no outbound rules.
- Storage and secret on the customer managed key; backup retention 1 day (setting only, restore not yet tested); logs 7 days.

The following ZPP-37 checks ran on 2026-11-24; results are in the [post-merge verification comment on zen-infra PR #24](https://github.com/abdurahim50/zen-infra/pull/24#issuecomment-7140253670):

- A pod with the inventory service account gets the inventory role through Pod Identity and logs in as `svc_inventory` with an IAM token over `sslmode=verify-full`.
- A pod with another service account gets no AWS credentials; the inventory role is refused as the master user and as another IAM-enabled user.
- Memory headroom on db.t4g.micro failed the pre-set threshold (about 101 MiB minimum against 256 MiB); this led to the decision 4 amendment.

The following ZPP-70 checks ran on 2026-11-30 on db.t4g.small; results are in the [session evidence comment on zen-infra PR #29](https://github.com/abdurahim50/zen-infra/pull/29#issuecomment-7289718892):

- The ZPP-37 login checks again: Pod Identity role, `svc_inventory` over `verify-full` TLS, no credentials for another service account, refusal as the master user and as another IAM-enabled user.
- Migration user (ZPP-60): `svc_inventory_migrate` (no login) owns both inventory tables; as `svc_inventory` over IAM, SELECT and INSERT work, and ALTER TABLE, CREATE TABLE, DELETE on the append-only table and DROP TABLE are refused with SQLSTATE 42501.
- Memory headroom: idle baseline 643 MiB, threshold 321 MiB recorded before the load, 40 sessions held 10 minutes with a minimum of 495 MiB free and no failed logins. Pool limit set to 40.

Pending:

- ZPP-10: a restore test (restore time recorded, known row checked on the restored instance).
- ZPP-73: Flyway running on EKS as a migration Job with IAM database login (the privilege model above was applied from an admin session).

## Amendment (2026-12-02): migration user logs in through IAM (ZPP-73)

**Decision.** `svc_inventory_migrate` gets `LOGIN` and the `rds_iam` role, with no password, so Flyway can run on EKS as a Kubernetes Job instead of from an admin session. It is reachable only through IAM database authentication from the `inventory/inventory-migrate` service account, which has its own Pod Identity role allowed `rds-db:connect` as that user only. The runtime role stays limited to `svc_inventory`.

- **Why:** in ZPP-70 the migrations were applied from an admin session with `SET ROLE`. Running them in the cluster as the schema owner takes the master user out of routine deployments.
- **Login path:** AWS Advanced JDBC Wrapper with `wrapperPlugins=iam` (a fresh token for each new connection), `sslmode=verify-full`, pool maximum 2, counted in the 40-connection budget.
- **Separation kept:** Pod Identity session tags give the runtime service account no credentials for the migration role, and `svc_inventory` stays refused schema changes (SQLSTATE 42501).
- **Accepted risk:** the schema owner can now log in. Mitigated by IAM-only login (no password exists), a service account used only by the migration Job, and a Job that exits after migrating. Revisit with GitOps (Sprint 7): run the Job only for deployments that carry new migrations.

Verification (2026-12-14, ZPP-73 session): the Job applied 3 migrations as `svc_inventory_migrate`, which owns every inventory table including `flyway_schema_history`; the runtime user was refused ALTER, CREATE, DELETE and DROP (SQLSTATE 42501); each service account logged in only as its own database user and was refused as the other.

- **RDS trap (ZPP-86):** a login role that inherits `rds_iam`, even through another role, can only log in with IAM. In the session, `GRANT svc_inventory_migrate TO pharma_admin` inherited by default (PostgreSQL 16 and later), so the master user inherited `rds_iam` and its password was refused. It was recovered with one IAM token login and a `REVOKE`. The schema step then granted `WITH INHERIT FALSE, SET TRUE`, checked that the admin did not inherit `rds_iam` while the grant existed, and checked the revoke. That was not enough: see the next amendment (ZPP-89). The read-back uses `USAGE` and `SET`, not `MEMBER`, which stays true for the role's creator. `tests/test-sql.sh` runs this SQL against PostgreSQL in CI.

## Amendment (2026-12-14): schema creation without an admin lockout (ZPP-89)

**Finding.** In the ZPP-87 session the master user was locked out again (`PAM authentication failed`) while it held `svc_inventory_migrate` `WITH INHERIT FALSE, SET TRUE`. Inheritance was not the trigger. AWS warns against giving `rds_iam` to a user directly or through nested grants, and says the master user then has to log in through IAM. RDS selects IAM logins with a `+rds_iam` rule in `pg_hba.conf`; in PostgreSQL that `+` syntax matches direct and indirect members, with no INHERIT or SET filter.

**Model (not AWS-documented).** The master user is always a member of `rds_iam` in the catalog: it holds the admin option on it, and since PostgreSQL 16 it keeps an automatic membership in every role it creates. Yet its password works after the users are created. Measured on PostgreSQL 16, the admin's relation to `rds_iam`:

| Case | MEMBER | USAGE | SET | RDS |
|---|---|---|---|---|
| After creating the users | true | false | false | password login works |
| Plain grant (ZPP-73 session) | true | true | true | locked out |
| `INHERIT FALSE, SET TRUE` grant (ZPP-87 session) | true | false | true | locked out |

SET matches all three observations: a login that can `SET ROLE` into `rds_iam` through any chain becomes IAM-only. USAGE, the ZPP-86 check, missed the second lockout.

**Decision.**

| Option | Verdict |
|---|---|
| **A. Grant, create and revoke in one transaction** (chosen) | The grant is never committed, so no login can see it; a dropped connection rolls the block back and leaves no grant. Smallest change |
| B. The migration user creates its own schema over IAM in S3 | No admin grant at all, but more session steps and a temporary `CREATE` on the database |
| C. Flyway creates the schema | The migration user would keep `CREATE` on the database permanently, and the service sets `create-schemas=false` on purpose |

- `sql/s3-schema.sql` is one `DO` block: `GRANT ... WITH INHERIT FALSE, SET TRUE`, `CREATE SCHEMA inventory AUTHORIZATION svc_inventory_migrate`, `REVOKE`. Nothing happens if the schema exists.
- S3 is re-runnable (roles created only if missing), so a dropped `kubectl exec` stream means running S3 again.
- **Checks:** in S3, a fresh password login as the master user after the schema step (the ground truth; only RDS can prove its rule), then the admin cannot `SET ROLE` into `rds_iam` or use the owner role. In CI, `tests/test-sql.sh` proves the SET check fails on both earlier grants, the schema step is a single block in the right order, a re-run changes nothing, and a connection killed inside the transaction leaves no schema and no grant.
- **Recovery** if the master user is ever locked out: one IAM token login as that user and `REVOKE` (`zpp-87/S3-recover.sh`).

Verification pending: the next paid session (S3 once, no PAM refusal).

## Control mapping (mapped, not certified)

| Decision | NIST SP 800-53 | DoD CIO Cloud Security Playbook |
|---|---|---|
| RDS-managed password, no secret in state | IA-5, SC-28 | Play 14 (secrets management) |
| IAM database authentication via Pod Identity (verified in ZPP-37 and ZPP-70) | IA-2, AC-6 | Play 7 (identity and access management) |
| Separate migration and runtime database users; runtime refused schema changes (verified in ZPP-70) | AC-6, CM-5 | Play 7 (identity and access management) |
| Database subnets, cluster SG only, no egress | SC-7, AC-4 | Play 16 (network segmentation) |
| Customer managed KMS key for storage and secret | SC-28, SC-12 | Play 13 (encrypt data at rest), Play 14 (key management) |
| TLS required | SC-8 | Play 13 (encrypt data in transit) |
| Connection logging with retention | AU-2, AU-11, AU-12 | Play 10 (logging) |
| Automated backups always on (restore test pending) | CP-9 | Play 17 (cyber resiliency: automated backups) |
| Protective defaults, pinned version, upgrades by PR | CM-2, CM-3, SI-2 | Play 6 (infrastructure as code) |

## Sources

Checked **2026-11-08**:

- [Amazon RDS: password management with Secrets Manager](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/rds-secrets-manager.html)
- [Amazon RDS: IAM database authentication](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/UsingWithRDS.IAMDBAuth.html)
- [Amazon RDS: SSL/TLS with PostgreSQL](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/PostgreSQL.Concepts.General.SSL.html)
- [Amazon RDS: Multi-AZ deployments](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Concepts.MultiAZ.html)
- [Amazon RDS: PostgreSQL versions](https://docs.aws.amazon.com/AmazonRDS/latest/PostgreSQLReleaseNotes/postgresql-versions.html)
- [Amazon RDS: upgrading the PostgreSQL engine](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_UpgradeDBInstance.PostgreSQL.html)
- [Amazon EKS: security group requirements](https://docs.aws.amazon.com/eks/latest/userguide/sec-group-reqs.html)
- [PostgreSQL 18: error reporting and logging](https://www.postgresql.org/docs/18/runtime-config-logging.html)
- DoD CIO Cloud Security Playbook, Volume 1 (play numbers from its table of contents and Top Mitigation Strategies list)
- [Terraform: sensitive data in state](https://developer.hashicorp.com/terraform/language/manage-sensitive-data)
- [Terraform: aws_db_instance](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/db_instance)
- [Terraform: aws_db_parameter_group](https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/db_parameter_group)
- [Amazon RDS for PostgreSQL pricing](https://aws.amazon.com/rds/postgresql/pricing/)

Checked **2026-12-14** (ZPP-89):

- [Amazon RDS: database authentication (rds_iam directly or indirectly)](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/database-authentication.html)
- [PostgreSQL: pg_hba.conf, the + group syntax](https://www.postgresql.org/docs/current/auth-pg-hba-conf.html)
- [pgsql-general: pg_hba.conf role matching ignores INHERIT and SET (v16)](https://postgresql.org/message-id/CA%2BTgmobAZQo8KgVjDFsp%3DhGmMxEgmCXE_FNEWoCiSr6qmgPTBg%40mail.gmail.com)

Checked **2026-12-14** (ZPP-86):

- [PostgreSQL 18: GRANT, role membership options INHERIT and SET](https://www.postgresql.org/docs/18/sql-grant.html)
- [PostgreSQL 18: pg_has_role, MEMBER, USAGE and SET](https://www.postgresql.org/docs/18/functions-info.html)
