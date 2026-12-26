# -----------------------------------------------------------------------------
# Image push role for the application repositories (ADR-003)
#
# GitHub Actions in zen-pharma-backend and zen-pharma-frontend assume this
# role through OIDC to push images to the shared registry. Only the listed
# publish workflows, on main, can assume it (ZPP-115): both app repos put
# job_workflow_ref in their OIDC subject, so the subject names the exact
# workflow file. Any other workflow on main, a pull request or a branch is
# refused. Permissions cover our zen-pharma/* repositories only.
#
# Named outside zen-pharma-* so the pipeline's apply role cannot change it,
# and listed in the apply role's explicit denies as a second layer.
# -----------------------------------------------------------------------------

locals {
  # Subject format with the repos' OIDC customization (ZPP-115, probed):
  # repo:OWNER@ID/REPO@ID:ref:REF:job_workflow_ref:OWNER/REPO/.github/workflows/FILE@REF
  publish_workflows = {
    # auth-ci.yml added for auth-service (ZPP-55, ADR-013); gateway-ci.yml for
    # the API gateway (ZPP-54); catalog-ci.yml for the drug catalog (ZPP-56);
    # supplier-ci.yml for the supplier service (ZPP-58).
    "zen-pharma-backend"  = { id = var.github_backend_repository_id, files = ["inventory-ci.yml", "notification-ci.yml", "auth-ci.yml", "gateway-ci.yml", "catalog-ci.yml", "supplier-ci.yml"] }
    "zen-pharma-frontend" = { id = var.github_frontend_repository_id, files = ["ui-ci.yml"] }
  }
  app_subjects = flatten([
    for repo, cfg in local.publish_workflows : [
      for f in cfg.files :
      "repo:abdurahim50@${var.github_owner_id}/${repo}@${cfg.id}:ref:refs/heads/main:job_workflow_ref:abdurahim50/${repo}/.github/workflows/${f}@refs/heads/main"
    ]
  ])
  # Must match the repository namespace in shared/ecr.tf (zen-pharma/<service>).
  app_repositories_arn = "arn:aws:ecr:${local.region}:${local.account_id}:repository/zen-pharma/*"
}

data "aws_iam_policy_document" "image_push_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }

    # Exact subjects: the listed publish workflows on main, nothing else.
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:sub"
      values   = local.app_subjects
    }
  }
}

resource "aws_iam_role" "image_push" {
  name                 = local.ci_role_names.image_push
  description          = "GitHub Actions: push images from the publish workflows on main of the zen-pharma app repositories to ECR"
  assume_role_policy   = data.aws_iam_policy_document.image_push_trust.json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "image_push" {
  # GetAuthorizationToken does not support resource-level permissions.
  statement {
    sid       = "EcrLogin"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  # Push, plus the reads needed to verify layers, sign with Cosign and read
  # scan results. Limited to our namespace in this account and region.
  statement {
    sid = "PushToOurRepositories"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:InitiateLayerUpload",
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
      "ecr:PutImage",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
      "ecr:DescribeImages",
      "ecr:DescribeImageScanFindings",
    ]
    resources = [local.app_repositories_arn]
  }
}

resource "aws_iam_role_policy" "image_push" {
  name   = "push-to-zen-pharma-repositories"
  role   = aws_iam_role.image_push.id
  policy = data.aws_iam_policy_document.image_push.json
}
