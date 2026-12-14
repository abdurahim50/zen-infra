-- S3: run while the schema grant still exists. Must print admin-inherits-rds_iam|f.
SELECT 'admin-inherits-rds_iam', pg_has_role('pharma_admin', 'rds_iam', 'USAGE');
