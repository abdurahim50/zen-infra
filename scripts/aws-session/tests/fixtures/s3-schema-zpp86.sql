-- The S3 schema step of ZPP-86 as it ran on 2026-12-14 in the ZPP-87 session
-- (ZPP-89 negative test): INHERIT FALSE, SET TRUE, committed before the
-- revoke. The admin can SET ROLE into rds_iam and RDS refused its password.
GRANT svc_inventory_migrate TO pharma_admin WITH INHERIT FALSE, SET TRUE;
CREATE SCHEMA inventory AUTHORIZATION svc_inventory_migrate;
