# Role ARNs the GitHub workflow needs (ZPP-26). They contain the account ID,
# so store them as GitHub variables or secrets, not in the repo.

output "plan_role_arn" {
  description = "Role GitHub Actions assumes for terraform plan on pull requests"
  value       = aws_iam_role.plan.arn
}

output "apply_role_arn" {
  description = "Role GitHub Actions assumes for terraform apply after approval"
  value       = aws_iam_role.apply.arn
}

output "workload_boundary_arn" {
  description = "Permissions boundary every pipeline-created role must carry"
  value       = aws_iam_policy.workload_boundary.arn
}

output "image_push_role_arn" {
  description = "Role the app repositories assume to push images (store as a secret in those repos)"
  value       = aws_iam_role.image_push.arn
}

output "rehearsal_ecr_read_role_arn" {
  description = "Role the Kyverno kind rehearsal assumes to mint a read-only ECR token (ZPP-108)"
  value       = aws_iam_role.rehearsal_ecr_read.arn
}

output "readonly_permission_set_name" {
  description = "SSO permission set for read-only checks (ZPP-82): use it as sso_role_name in the zpp-readonly CLI profile"
  value       = aws_ssoadmin_permission_set.readonly.name
}

output "evidence_read_role_arn" {
  description = "Role the scheduled control checks assume through OIDC (ZPP-42): store as the evidence environment's AWS_EVIDENCE_ROLE_ARN secret"
  value       = aws_iam_role.evidence_read.arn
}
