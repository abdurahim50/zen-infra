# Values published by the dev stack after apply.
# Read them with: terraform output <name>

output "vpc_id" {
  description = "Dev VPC ID"
  value       = module.vpc.vpc_id
}

output "private_subnet_ids" {
  description = "Dev private subnet IDs (EKS nodes and pods)"
  value       = module.vpc.private_subnet_ids
}

output "database_subnet_ids" {
  description = "Dev database subnet IDs (RDS only)"
  value       = module.vpc.database_subnet_ids
}

output "eks_cluster_name" {
  description = "Dev EKS cluster name, for aws eks update-kubeconfig"
  value       = module.eks.cluster_name
}

output "eks_cluster_security_group_id" {
  description = "Security group of the dev cluster and its nodes (RDS ingress source, ZPP-36)"
  value       = module.eks.cluster_security_group_id
}

output "rds_endpoint" {
  description = "Dev PostgreSQL host name (resolves inside the VPC only)"
  value       = module.rds.endpoint
}

output "rds_master_user_secret_arn" {
  description = "Secrets Manager secret that RDS created for the master password"
  value       = module.rds.master_user_secret_arn
}

output "rds_resource_id" {
  description = "RDS instance resource ID, used in rds-db:connect ARNs"
  value       = module.rds.resource_id
}

output "inventory_pod_role_name" {
  description = "Pod Identity role for the inventory service"
  value       = module.pod_identity_inventory.role_name
}

output "inventory_migrate_pod_role_name" {
  description = "Pod Identity role for the inventory migration Job"
  value       = module.pod_identity_inventory_migrate.role_name
}

output "kyverno_pod_role_name" {
  description = "Kyverno admission controller's Pod Identity role, for policy simulation (ADR-011)"
  value       = module.pod_identity_kyverno.role_name
}
