# -----------------------------------------------------------------------------
# GitHub Actions OIDC for zen-infra
#
# One OIDC provider per AWS account, plus two roles GitHub Actions can assume
# with a short-lived token, so no AWS keys are stored in GitHub:
#   zen-infra-plan   pull requests, and the main-branch review job in the
#                    "dev-plan" environment (ZPP-94); reads resource
#                    settings only (ZPP-116), plus state read and lock
#   zen-infra-apply  only jobs in the approved "dev" GitHub environment
#
# Applied by a human from a laptop, never by the pipeline: if the apply role
# could change this file it could raise its own permissions.
# Design: docs/adr/0002-github-oidc.md
# -----------------------------------------------------------------------------

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

locals {
  oidc_host = "token.actions.githubusercontent.com"

  # GitHub sends immutable owner and repo IDs in the subject
  # (repo:OWNER@OWNER_ID/REPO@REPO_ID:...), so a re-created repo or a
  # re-registered username cannot assume these roles. The IDs come from
  # git-ignored terraform.tfvars (see terraform.tfvars.example).
  github_subject_prefix = "repo:abdurahim50@${var.github_owner_id}/zen-infra@${var.github_repository_id}"
}

# -----------------------------------------------------------------------------
# Plan role: pull requests and the reviewed plan on main, read-only
# -----------------------------------------------------------------------------

data "aws_iam_policy_document" "plan_trust" {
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

    # Exact match: pull requests in this repo (fork pull requests receive
    # no OIDC token), and jobs in the "dev-plan" environment, which allows
    # the main branch only and runs the plan an approver reviews before the
    # "dev" approval (ZPP-94). Not ref:refs/heads/main: that would trust
    # every job on main, not just the one that names the environment.
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:sub"
      values = [
        "${local.github_subject_prefix}:pull_request",
        "${local.github_subject_prefix}:environment:dev-plan",
      ]
    }
  }
}

resource "aws_iam_role" "plan" {
  name                 = local.ci_role_names.plan
  description          = "GitHub Actions: terraform plan on zen-infra pull requests and the reviewed plan on main (read-only)"
  assume_role_policy   = data.aws_iam_policy_document.plan_trust.json
  max_session_duration = 3600
}

# Plan refreshes every resource it manages, so it reads their settings, and
# nothing else (ZPP-116, ADR-002 amendment). This replaces AWS
# ReadOnlyAccess, which also read data: S3 objects, log events, parameter
# values, table items, image layers and function code.
#
# Only metadata verbs (Describe, List, and named Get actions that return
# settings), for the services our stacks manage, checked against the plan
# role's calls in 90 days of CloudTrail history (DISC-116). A provider
# upgrade or a new resource type that needs another read fails the pull
# request plan with AccessDenied: add the action here in a reviewed change.
# STS GetCallerIdentity needs no permission. KMS Decrypt and GenerateDataKey
# are only for the state key (plan_state below).
data "aws_iam_policy_document" "plan_read" {
  statement {
    sid = "ReadRegionalSettings"
    actions = [
      "ec2:Describe*",
      "eks:Describe*",
      "eks:List*",
      "rds:Describe*",
      "rds:ListTagsForResource",
      "kms:Describe*",
      "kms:List*",
      "kms:GetKeyPolicy",
      "kms:GetKeyRotationStatus",
      "logs:DescribeLogGroups",
      "logs:ListTagsForResource",
      "logs:ListTagsLogGroup",
      "ecr:DescribeRepositories",
      "ecr:GetLifecyclePolicy",
      "ecr:GetRepositoryPolicy",
      "ecr:ListTagsForResource",
    ]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [local.region]
    }
  }

  # envs/dev finds the SSO admin role by listing roles (cluster admin
  # access entry), so ListRoles is account-wide.
  statement {
    sid       = "ListRoles"
    actions   = ["iam:ListRoles"]
    resources = ["*"]
  }

  statement {
    sid = "ReadWorkloadRoles"
    actions = [
      "iam:GetRole",
      "iam:GetRolePolicy",
      "iam:ListAttachedRolePolicies",
      "iam:ListRolePolicies",
    ]
    resources = [local.workload_role_arns]
  }
}

resource "aws_iam_role_policy" "plan_read" {
  name   = "terraform-plan-read"
  role   = aws_iam_role.plan.id
  policy = data.aws_iam_policy_document.plan_read.json
}

# Plan reads state and takes the lock, so it may write .tflock objects and
# nothing else. Pipeline stacks only: bootstrap state is out of reach.
data "aws_iam_policy_document" "plan_state" {
  statement {
    sid       = "ListStateBucket"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.state.arn]
  }

  statement {
    sid     = "ReadPipelineState"
    actions = ["s3:GetObject"]
    resources = [
      "${aws_s3_bucket.state.arn}/envs/*",
      "${aws_s3_bucket.state.arn}/shared/*",
    ]
  }

  statement {
    sid     = "ManageLockFiles"
    actions = ["s3:PutObject", "s3:DeleteObject"]
    resources = [
      "${aws_s3_bucket.state.arn}/envs/*.tflock",
      "${aws_s3_bucket.state.arn}/shared/*.tflock",
    ]
  }

  statement {
    sid       = "UseStateKey"
    actions   = ["kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey"]
    resources = [aws_kms_key.state.arn]
  }
}

resource "aws_iam_role_policy" "plan_state" {
  name   = "terraform-state-read-and-lock"
  role   = aws_iam_role.plan.id
  policy = data.aws_iam_policy_document.plan_state.json
}

# -----------------------------------------------------------------------------
# Apply role: only jobs in the approved "dev" GitHub environment
# -----------------------------------------------------------------------------

data "aws_iam_policy_document" "apply_trust" {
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

    # A job targeting a GitHub environment gets this subject only after the
    # environment's protection rules pass (required reviewer, main only).
    # That makes the approval gate something AWS enforces, not just the
    # workflow file.
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:sub"
      values   = ["${local.github_subject_prefix}:environment:dev"]
    }
  }
}

resource "aws_iam_role" "apply" {
  name                 = local.ci_role_names.apply
  description          = "GitHub Actions: terraform apply for zen-infra after approval in the dev environment"
  assume_role_policy   = data.aws_iam_policy_document.apply_trust.json
  max_session_duration = 3600
}
