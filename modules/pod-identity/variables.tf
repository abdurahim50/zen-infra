# Inputs for the EKS Pod Identity module: one IAM role per service, bound to
# one Kubernetes namespace and service account. The role may log in to one
# PostgreSQL user with IAM database authentication, read named ECR
# repositories, or both; at least one is required. Design:
# docs/adr/0004-eks-design.md (Pod Identity), docs/adr/0005-rds-design.md (IAM
# database login), docs/adr/0011-admission-control-signed-images.md (ECR read).

variable "name" {
  description = "Environment name prefix, e.g. zen-pharma-dev. The role is named <name>-<service>-pod."
  type        = string

  validation {
    condition     = startswith(var.name, "zen-pharma-")
    error_message = "name must start with zen-pharma- (the pipeline can only create zen-pharma-* roles)."
  }
}

variable "service" {
  description = "Service name, e.g. inventory. Lowercase letters, digits and hyphens."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,30}$", var.service))
    error_message = "service must be lowercase letters, digits and hyphens, 2 to 31 characters, starting with a letter."
  }
}

variable "cluster_name" {
  description = "EKS cluster the association is created in."
  type        = string
}

variable "cluster_arn" {
  description = "ARN of the same cluster; the role's trust policy only accepts sessions from it."
  type        = string
}

variable "namespace" {
  description = "Kubernetes namespace whose service account may use the role."
  type        = string
}

variable "service_account" {
  description = "Kubernetes service account that may use the role."
  type        = string
}

variable "db_resource_id" {
  description = "RDS instance resource ID (db-...), from the rds module's resource_id output. IAM database login policies use it, not the instance name. Null when the role has no database login."
  type        = string
  default     = null

  validation {
    condition     = var.db_resource_id == null || try(startswith(var.db_resource_id, "db-"), false)
    error_message = "db_resource_id must be the instance resource ID, starting with db-."
  }
}

variable "db_user" {
  description = "PostgreSQL user this service logs in as. Must start with svc_, the only users the workload boundary allows. Null when the role has no database login."
  type        = string
  default     = null

  validation {
    condition     = var.db_user == null || can(regex("^svc_[a-z0-9_]{1,40}$", var.db_user))
    error_message = "db_user must start with svc_ and use lowercase letters, digits and underscores."
  }
}

variable "ecr_read_repositories" {
  description = "ECR repository names (or name patterns ending in /*) the role may pull from, read-only. Empty when the role has no registry access."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for r in var.ecr_read_repositories : can(regex("^zen-pharma/([a-z0-9-]+|\\*)$", r))])
    error_message = "ecr_read_repositories entries must be zen-pharma/<name> or zen-pharma/*."
  }
}

variable "permissions_boundary_arn" {
  description = "Workload permissions boundary. Required: the pipeline can only create bounded roles (ADR-002)."
  type        = string
}
