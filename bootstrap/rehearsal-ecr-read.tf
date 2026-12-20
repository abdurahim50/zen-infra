# -----------------------------------------------------------------------------
# Read-only ECR role for the Kyverno kind rehearsal (ZPP-108, ADR-011)
#
# The rehearsal checks signatures of our real images inside a throwaway kind
# cluster, so Kyverno needs an ECR pull token there. A token from
# "aws ecr get-login-password" carries the caller's rights, and the admin
# session can push; a token minted after assuming this role can only read.
#
# Assumed only by the one SSO role named in git-ignored terraform.tfvars, for
# at most an hour. Named outside zen-pharma-* so the pipeline's apply role
# cannot change it, and listed in the apply role's explicit denies (and the
# EKS access-entry deny) as a second layer.
# -----------------------------------------------------------------------------

data "aws_iam_policy_document" "rehearsal_ecr_read_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "AWS"
      identifiers = [var.rehearsal_assumer_arn]
    }
  }
}

resource "aws_iam_role" "rehearsal_ecr_read" {
  name                 = local.ci_role_names.rehearsal_ecr_read
  description          = "Kyverno kind rehearsal: read our zen-pharma images from ECR, nothing else"
  assume_role_policy   = data.aws_iam_policy_document.rehearsal_ecr_read_trust.json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "rehearsal_ecr_read" {
  # GetAuthorizationToken does not support resource-level permissions. The
  # token it returns is limited to what this role may do: the reads below.
  statement {
    sid       = "EcrLogin"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  # Pull and list, our namespace in this account and region only. No push,
  # tag, delete or policy action.
  statement {
    sid = "ReadOurRepositories"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
      "ecr:DescribeImages",
      "ecr:ListImages",
    ]
    resources = [local.app_repositories_arn]
  }
}

resource "aws_iam_role_policy" "rehearsal_ecr_read" {
  name   = "read-zen-pharma-repositories"
  role   = aws_iam_role.rehearsal_ecr_read.id
  policy = data.aws_iam_policy_document.rehearsal_ecr_read.json
}
