-- S3: the schema, owned by the migration user, in ONE transaction (ZPP-89).
-- CREATE SCHEMA ... AUTHORIZATION needs the admin to be able to SET ROLE to
-- the owner, so it is granted, used and revoked inside this block. On RDS a
-- login that can SET ROLE into rds_iam becomes IAM-only (the ZPP-73 and
-- ZPP-87 lockouts); the grant is never committed, so no login ever sees it,
-- and a dropped connection rolls the whole block back. Re-runnable: nothing
-- happens if the schema exists.
DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_namespace WHERE nspname = 'inventory') THEN
    GRANT svc_inventory_migrate TO pharma_admin WITH INHERIT FALSE, SET TRUE;
    CREATE SCHEMA inventory AUTHORIZATION svc_inventory_migrate;
    REVOKE svc_inventory_migrate FROM pharma_admin;
  END IF;
END $$;
