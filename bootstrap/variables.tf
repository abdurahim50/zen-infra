# Inputs for the bootstrap stack. Real values live in git-ignored
# terraform.tfvars; terraform.tfvars.example shows the shape.

variable "github_owner_id" {
  description = "Immutable numeric ID of the GitHub owner, used in the OIDC subject. Kept out of git."
  type        = string

  validation {
    condition     = can(regex("^[0-9]+$", var.github_owner_id))
    error_message = "github_owner_id must be the numeric owner ID."
  }
}

variable "github_repository_id" {
  description = "Immutable numeric ID of the zen-infra repository, used in the OIDC subject. Kept out of git."
  type        = string

  validation {
    condition     = can(regex("^[0-9]+$", var.github_repository_id))
    error_message = "github_repository_id must be the numeric repository ID."
  }
}

variable "github_backend_repository_id" {
  description = "Immutable numeric ID of zen-pharma-backend, used in the OIDC subject. Kept out of git."
  type        = string

  validation {
    condition     = can(regex("^[0-9]+$", var.github_backend_repository_id))
    error_message = "github_backend_repository_id must be the numeric repository ID."
  }
}

variable "github_frontend_repository_id" {
  description = "Immutable numeric ID of zen-pharma-frontend, used in the OIDC subject. Kept out of git."
  type        = string

  validation {
    condition     = can(regex("^[0-9]+$", var.github_frontend_repository_id))
    error_message = "github_frontend_repository_id must be the numeric repository ID."
  }
}

variable "rehearsal_assumer_arn" {
  description = "ARN of the SSO role allowed to assume the rehearsal ECR read role (ZPP-108). Contains the account ID and the SSO role suffix: kept out of git."
  type        = string

  validation {
    condition     = can(regex("^arn:aws:iam::[0-9]{12}:role/aws-reserved/sso\\.amazonaws\\.com/([a-z0-9-]+/)?AWSReservedSSO_[A-Za-z0-9+=,.@_-]+$", var.rehearsal_assumer_arn))
    error_message = "rehearsal_assumer_arn must be the ARN of an IAM Identity Center (SSO) role."
  }
}
