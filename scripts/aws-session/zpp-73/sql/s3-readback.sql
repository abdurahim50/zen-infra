-- S3 read-back; compared line for line with s3-readback.expected.
-- USAGE = the role's privileges are inherited; SET = SET ROLE is possible.
-- MEMBER is not used: on PostgreSQL 16+ a role's creator keeps a
-- non-inheriting admin membership, so MEMBER stays true after the revoke.
SELECT r.rolname, r.rolcanlogin, pg_has_role(r.rolname, 'rds_iam', 'MEMBER')
  FROM pg_roles r WHERE r.rolname IN ('svc_inventory', 'svc_inventory_migrate') ORDER BY 1;
SELECT 'schema-owner', nspowner::regrole FROM pg_namespace WHERE nspname = 'inventory';
SELECT 'admin-inherits-owner', pg_has_role('pharma_admin', 'svc_inventory_migrate', 'USAGE');
SELECT 'admin-can-set-owner', pg_has_role('pharma_admin', 'svc_inventory_migrate', 'SET');
SELECT 'admin-inherits-rds_iam', pg_has_role('pharma_admin', 'rds_iam', 'USAGE');
SELECT 'database', current_database();
