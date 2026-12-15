-- Recovery only (S3-recover.sh, through an IAM token login): end a temporary
-- grant left by an older S3. A WARNING here means nothing was revoked.
REVOKE svc_inventory_migrate FROM pharma_admin;
