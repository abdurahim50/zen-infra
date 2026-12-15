-- S3: run after the schema step. Must print admin-can-set-rds_iam|f.
-- SET, not USAGE (ZPP-89): the three RDS observations (password login works
-- after creating the users; refused after a plain grant and after the
-- INHERIT FALSE, SET TRUE grant) all match "can SET ROLE into rds_iam".
-- USAGE was false in the second lockout. A fresh password login in S3 is the
-- ground truth; this is the model CI can test.
SELECT 'admin-can-set-rds_iam', pg_has_role('pharma_admin', 'rds_iam', 'SET');
