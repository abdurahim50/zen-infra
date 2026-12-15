-- S3: the two service users. IAM login only (rds_iam), no password.
-- Re-runnable (ZPP-89): roles are created only if missing; the grants are
-- idempotent. S3's read-back checks the result either way.
DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'svc_inventory') THEN
    CREATE ROLE svc_inventory LOGIN;
  END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'svc_inventory_migrate') THEN
    CREATE ROLE svc_inventory_migrate LOGIN;
  END IF;
END $$;
GRANT rds_iam TO svc_inventory;
GRANT rds_iam TO svc_inventory_migrate;
REVOKE CONNECT ON DATABASE pharmadb FROM PUBLIC;
GRANT CONNECT ON DATABASE pharmadb TO svc_inventory, svc_inventory_migrate;
