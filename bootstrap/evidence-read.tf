# -----------------------------------------------------------------------------
# Read role for the scheduled control checks (ZPP-42)
#
# tools/control-checks runs weekly in GitHub Actions (control-evidence
# workflow) and reports on the account against docs/compliance/control-matrix.md.
# It assumes this role through GitHub OIDC, only from a job in the
# "evidence" environment, which GitHub restricts to the main branch.
#
# The policy grants exactly the reads the checks make, scoped where the API
# allows it: no S3 object, no secret value, no Terraform state, no write.
# The code refuses non-read calls as well (tools/control-checks/control_checks/aws.py).
# Like the other CI roles, the apply role may never change this role or give
# it cluster access (ci-apply-permissions.tf). Applied by hand (ADR-002).
# -----------------------------------------------------------------------------

data "aws_iam_policy_document" "evidence_read_trust" {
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

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:sub"
      values   = ["${local.github_subject_prefix}:environment:evidence"]
    }
  }
}

resource "aws_iam_role" "evidence_read" {
  name                 = local.ci_role_names.evidence_read
  description          = "GitHub Actions: weekly read-only control checks (ZPP-42)"
  assume_role_policy   = data.aws_iam_policy_document.evidence_read_trust.json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "evidence_read" {
  # IAM-01..03: users and the account summary (root MFA and keys).
  statement {
    sid       = "IamInventory"
    actions   = ["iam:ListUsers", "iam:GetAccountSummary"]
    resources = ["*"]
  }

  # IAM-04 and IAM-06 (ZPP-116): simulate the apply and plan roles'
  # policies, and only those roles.
  statement {
    sid     = "SimulatePipelineRoles"
    actions = ["iam:SimulatePrincipalPolicy"]
    resources = [
      "arn:aws:iam::${local.account_id}:role/${local.ci_role_names.apply}",
      "arn:aws:iam::${local.account_id}:role/${local.ci_role_names.plan}",
    ]
  }

  # DATA-01: the state bucket's settings, never its objects.
  statement {
    sid = "StateBucketSettings"
    actions = [
      "s3:GetBucketVersioning",
      "s3:GetEncryptionConfiguration",
      "s3:GetBucketPublicAccessBlock",
      "s3:GetBucketOwnershipControls",
    ]
    resources = [aws_s3_bucket.state.arn]
  }

  # LOG-01 (ZPP-112): the audit log bucket's lock settings, never its logs
  # (its bucket policy also denies this role every object read).
  statement {
    sid       = "AuditBucketLock"
    actions   = ["s3:GetBucketObjectLockConfiguration"]
    resources = [local.trail_bucket_arn]
  }

  # DATA-02: key metadata and rotation status. The ECR key lives in the
  # shared stack, so keys are named by account, not by ARN.
  statement {
    sid       = "KeyRotation"
    actions   = ["kms:DescribeKey", "kms:GetKeyRotationStatus"]
    resources = ["arn:aws:kms:${local.region}:${local.account_id}:key/*"]
  }

  # SUP-01: repository settings (listing all repositories needs the wildcard).
  statement {
    sid       = "EcrRepositories"
    actions   = ["ecr:DescribeRepositories"]
    resources = ["arn:aws:ecr:${local.region}:${local.account_id}:repository/*"]
  }

  # LOG-01, DET-01, IAM-05: trails, detectors, permission sets. These list
  # and describe calls do not support narrower resources.
  statement {
    sid = "TrailsDetectorsPermissionSets"
    actions = [
      "cloudtrail:DescribeTrails",
      "cloudtrail:GetTrailStatus",
      "guardduty:ListDetectors",
      "guardduty:GetDetector",
      "sso:ListInstances",
      "sso:ListPermissionSets",
      "sso:DescribePermissionSet",
    ]
    resources = ["*"]
  }

  # GOV-01: budgets in this account (describe and notifications).
  statement {
    sid       = "Budgets"
    actions   = ["budgets:ViewBudget"]
    resources = ["arn:aws:budgets::${local.account_id}:budget/*"]
  }
}

resource "aws_iam_role_policy" "evidence_read" {
  name   = local.ci_role_names.evidence_read
  role   = aws_iam_role.evidence_read.id
  policy = data.aws_iam_policy_document.evidence_read.json
}
