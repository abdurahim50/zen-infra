# -----------------------------------------------------------------------------
# EKS Pod Identity for one service
#
# - The role trusts the EKS Pod Identity service, and only for sessions whose
#   tags show this cluster, this namespace and this service account. Pod
#   Identity adds those session tags itself, so a pod elsewhere cannot use it.
# - Its permissions are IAM database login as one svc_* user on one database
#   instance, read-only pulls from named ECR repositories (ADR-011), or both.
#   The workload boundary caps database login at svc_* users even if a wider
#   policy is attached later.
# - The association tells EKS which service account gets this role.
# -----------------------------------------------------------------------------

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

data "aws_iam_policy_document" "trust" {
  statement {
    sid     = "EksPodIdentityThisServiceAccountOnly"
    effect  = "Allow"
    actions = ["sts:AssumeRole", "sts:TagSession"]

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/eks-cluster-arn"
      values   = [var.cluster_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/kubernetes-namespace"
      values   = [var.namespace]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:RequestTag/kubernetes-service-account"
      values   = [var.service_account]
    }
  }
}

# count must be known at plan time. db_user is a fixed string; the database
# resource ID is only known after the RDS instance exists, so it must not
# decide the count (the precondition below makes both go together).
locals {
  db_login = var.db_user != null
  ecr_read = length(var.ecr_read_repositories) > 0
}

resource "aws_iam_role" "this" {
  name                 = "${var.name}-${var.service}-pod"
  description          = "Pod Identity role for ${var.service} (${var.namespace}/${var.service_account})"
  assume_role_policy   = data.aws_iam_policy_document.trust.json
  permissions_boundary = var.permissions_boundary_arn

  lifecycle {
    precondition {
      condition     = (var.db_resource_id == null) == (var.db_user == null)
      error_message = "Set db_resource_id and db_user together, or neither."
    }
    precondition {
      condition     = local.db_login || local.ecr_read
      error_message = "The role needs database login, ECR read, or both."
    }
  }
}

data "aws_iam_policy_document" "db_login" {
  count = local.db_login ? 1 : 0

  statement {
    sid       = "DbLoginOwnUserOnly"
    effect    = "Allow"
    actions   = ["rds-db:connect"]
    resources = ["arn:aws:rds-db:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:dbuser:${var.db_resource_id}/${var.db_user}"]
  }
}

resource "aws_iam_role_policy" "db_login" {
  count = local.db_login ? 1 : 0

  name   = "db-login"
  role   = aws_iam_role.this.id
  policy = data.aws_iam_policy_document.db_login[0].json
}

# Read-only pulls (ADR-011): the registry token is account-wide by design, so
# GetAuthorizationToken takes "*"; image and layer reads are limited to the
# named repositories. No push, delete or policy actions.
data "aws_iam_policy_document" "ecr_read" {
  count = local.ecr_read ? 1 : 0

  statement {
    sid       = "EcrToken"
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    sid    = "EcrReadNamedRepositories"
    effect = "Allow"
    actions = [
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
    ]
    resources = [for r in var.ecr_read_repositories : "arn:aws:ecr:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:repository/${r}"]
  }
}

resource "aws_iam_role_policy" "ecr_read" {
  count = local.ecr_read ? 1 : 0

  name   = "ecr-read"
  role   = aws_iam_role.this.id
  policy = data.aws_iam_policy_document.ecr_read[0].json
}

resource "aws_eks_pod_identity_association" "this" {
  cluster_name    = var.cluster_name
  namespace       = var.namespace
  service_account = var.service_account
  role_arn        = aws_iam_role.this.arn
}

# The database login policy became optional (count) in ZPP-107: keep existing
# roles' policies in place instead of replacing them.
moved {
  from = aws_iam_role_policy.db_login
  to   = aws_iam_role_policy.db_login[0]
}
