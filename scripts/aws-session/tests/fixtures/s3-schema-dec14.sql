-- The S3 schema step as it ran on 2026-12-14 (ZPP-86 negative test). The grant
-- inherits by default, so the admin inherits rds_iam through the owner role.
GRANT svc_inventory_migrate TO pharma_admin;
CREATE SCHEMA inventory AUTHORIZATION svc_inventory_migrate;
