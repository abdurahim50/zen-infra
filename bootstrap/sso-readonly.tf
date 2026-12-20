# -----------------------------------------------------------------------------
# Read-only SSO permission set for routine checks (ZPP-82)
#
# Image verification (cosign verify, OCI referrers), the paid sessions'
# preflight (S0) and leftover checks (end of S9) only read, yet they ran as
# AdministratorAccess, the only permission set. A stolen workstation session
# would then be account-wide. ZppReadOnly grants exactly those reads:
#   - ECR: a login token, and pull, describe and list on zen-pharma/* only
#   - inventory: list or describe EKS clusters, RDS instances, NAT gateways,
#     Elastic IPs and VPC endpoints; list secret names (never their values);
#     get our pod roles (zen-pharma-*)
# No write, delete, IAM change or secret value. AdministratorAccess stays for
# deploys, in-session work and destroys.
#
# IAM Identity Center is an organization instance owned by this (management)
# account (DISC-82), so this stack manages the permission set and assigns it
# to one user, named in git-ignored terraform.tfvars. The pipeline's apply
# role has no Identity Center rights at all (ci-apply-permissions.tf), so it
# cannot change any of this; the bootstrap is applied by hand.
# -----------------------------------------------------------------------------

data "aws_ssoadmin_instances" "this" {}

locals {
  sso_instance_arn = one(data.aws_ssoadmin_instances.this.arns)
}

resource "aws_ssoadmin_permission_set" "readonly" {
  name             = "ZppReadOnly"
  description      = "Zen Pharma: ECR verify on zen-pharma/* and session preflight and leftover checks; read-only (ZPP-82)"
  instance_arn     = local.sso_instance_arn
  session_duration = "PT4H"
}

data "aws_iam_policy_document" "sso_readonly" {
  # GetAuthorizationToken does not support resource-level permissions. The
  # token it returns carries only the reads below.
  statement {
    sid       = "EcrLogin"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  # Pull, describe and list our images, their signatures and SBOM
  # attestations (stored as OCI referrers in the same repositories).
  statement {
    sid = "ReadOurRepositories"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
      "ecr:DescribeImages",
      "ecr:DescribeRepositories",
      "ecr:ListImages",
    ]
    resources = [local.app_repositories_arn]
  }

  # Session preflight and leftover checks: is anything paid running or left?
  # These list and describe calls do not support resource-level permissions.
  statement {
    sid = "SessionInventory"
    actions = [
      "eks:ListClusters",
      "rds:DescribeDBInstances",
      "ec2:DescribeNatGateways",
      "ec2:DescribeAddresses",
      "ec2:DescribeVpcEndpoints",
      "secretsmanager:ListSecrets",
    ]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [local.region]
    }
  }

  # The leftover check that the pod roles are gone.
  statement {
    sid       = "ReadOurPodRoles"
    actions   = ["iam:GetRole"]
    resources = ["arn:aws:iam::${local.account_id}:role/zen-pharma-*"]
  }
}

resource "aws_ssoadmin_permission_set_inline_policy" "readonly" {
  instance_arn       = local.sso_instance_arn
  permission_set_arn = aws_ssoadmin_permission_set.readonly.arn
  inline_policy      = data.aws_iam_policy_document.sso_readonly.json
}

resource "aws_ssoadmin_account_assignment" "readonly" {
  instance_arn       = local.sso_instance_arn
  permission_set_arn = aws_ssoadmin_permission_set.readonly.arn
  principal_type     = "USER"
  principal_id       = var.readonly_principal_id
  target_type        = "AWS_ACCOUNT"
  target_id          = local.account_id

  # The assignment provisions the role from the permission set as it stands:
  # create it only after the inline policy is attached.
  depends_on = [aws_ssoadmin_permission_set_inline_policy.readonly]
}
