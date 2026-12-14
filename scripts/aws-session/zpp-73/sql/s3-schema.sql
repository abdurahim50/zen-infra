-- S3: the schema, owned by the migration user (ZPP-86).
-- INHERIT FALSE: the admin never inherits the owner role, so it never inherits
-- rds_iam through it. On RDS, any login that inherits rds_iam becomes IAM-only
-- and its password is refused (this locked the admin out on 2026-12-14).
-- SET TRUE is what CREATE SCHEMA ... AUTHORIZATION needs. S3 revokes it next.
GRANT svc_inventory_migrate TO pharma_admin WITH INHERIT FALSE, SET TRUE;
CREATE SCHEMA inventory AUTHORIZATION svc_inventory_migrate;
