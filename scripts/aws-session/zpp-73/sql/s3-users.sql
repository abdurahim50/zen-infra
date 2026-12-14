-- S3: the two service users. IAM login only (rds_iam), no password.
CREATE USER svc_inventory; GRANT rds_iam TO svc_inventory;
CREATE ROLE svc_inventory_migrate LOGIN; GRANT rds_iam TO svc_inventory_migrate;
REVOKE CONNECT ON DATABASE pharmadb FROM PUBLIC;
GRANT CONNECT ON DATABASE pharmadb TO svc_inventory, svc_inventory_migrate;
