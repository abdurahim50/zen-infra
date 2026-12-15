-- The S3 schema step of the ZPP-73 session (2026-12-14; ZPP-86 and ZPP-89
-- negative test). A plain grant: the admin can SET ROLE into rds_iam.
GRANT svc_inventory_migrate TO pharma_admin;
CREATE SCHEMA inventory AUTHORIZATION svc_inventory_migrate;
