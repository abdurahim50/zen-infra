# -----------------------------------------------------------------------------
# Permissions for zen-infra-apply
#
# Allows the services our stacks use, in us-east-1 only. IAM is limited to
# zen-pharma-* roles that carry the workload boundary. Explicit denies
# protect the CI identity, the boundary and Terraform state, so the pipeline
# cannot raise its own access or damage what it depends on.
#
# EKS guardrails (ADR-004): the pipeline creates clusters but can never
# become a Kubernetes admin, and clusters must use access entries only.
#
# Design: docs/adr/0002-github-oidc.md, docs/adr/0004-eks-design.md
# -----------------------------------------------------------------------------

locals {
  account_id          = data.aws_caller_identity.current.account_id
  region              = data.aws_region.current.region
  workload_role_arns  = "arn:aws:iam::${local.account_id}:role/zen-pharma-*"
  workload_policy_arn = "arn:aws:iam::${local.account_id}:policy/zen-pharma-*"

  # The CI roles' names: one source for the roles themselves and for the
  # ARNs the apply policy denies. The ARNs are built from these names, not
  # read from the role resources, so a pending change to a CI role does not
  # defer this policy document to apply time (ZPP-96, seen in BOOT-94).
  # The rehearsal role (ZPP-108) is not a CI role, but it gets the same
  # protection: the apply role may never change it or give it cluster access.
  # So does the control checks' read role (ZPP-42).
  ci_role_names = {
    plan               = "zen-infra-plan"
    apply              = "zen-infra-apply"
    image_push         = "zen-ci-image-push"
    rehearsal_ecr_read = "zen-rehearsal-ecr-read"
    evidence_read      = "zen-evidence-read"
  }

  # Identities that must never appear in an EKS access entry, and that the
  # apply role may never change. Order kept: plan, apply, image push,
  # rehearsal ECR read, evidence read.
  ci_role_arns = [
    for k in ["plan", "apply", "image_push", "rehearsal_ecr_read", "evidence_read"] : "arn:aws:iam::${local.account_id}:role/${local.ci_role_names[k]}"
  ]
}

data "aws_iam_policy_document" "apply" {
  # ---------- Allow: infrastructure services, this region only ----------

  statement {
    sid    = "ManageInfrastructure"
    effect = "Allow"
    actions = [
      "ec2:*",
      "logs:*",
      "ecr:*",
      "eks:*",
      "rds:*",
      "secretsmanager:*",
      "elasticloadbalancing:*",
      "autoscaling:*",
    ]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [local.region]
    }
  }

  # ZPP-114: SSM reads only for AWS public parameters (EKS and AL2023 AMI
  # IDs) and our own namespace. Our stacks read none today.
  statement {
    sid     = "ReadPublicAndOwnParameters"
    effect  = "Allow"
    actions = ["ssm:GetParameter", "ssm:GetParameters"]
    resources = [
      "arn:aws:ssm:${local.region}::parameter/aws/service/*",
      "arn:aws:ssm:${local.region}:${local.account_id}:parameter/zen-pharma/*",
    ]
  }

  statement {
    sid    = "ManageKmsKeys"
    effect = "Allow"
    actions = [
      "kms:CreateKey",
      "kms:CreateAlias",
      "kms:DeleteAlias",
      "kms:UpdateAlias",
      "kms:Describe*",
      "kms:Get*",
      "kms:List*",
      "kms:TagResource",
      "kms:UntagResource",
      "kms:EnableKeyRotation",
      "kms:PutKeyPolicy",
      "kms:ScheduleKeyDeletion",
      "kms:CreateGrant",
      "kms:Encrypt",
      "kms:Decrypt",
      "kms:GenerateDataKey*",
    ]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "aws:RequestedRegion"
      values   = [local.region]
    }
  }

  # ---------- Allow: Terraform state for pipeline stacks ----------

  statement {
    sid       = "ListStateBucket"
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.state.arn]
  }

  statement {
    sid     = "ReadWritePipelineState"
    effect  = "Allow"
    actions = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = [
      "${aws_s3_bucket.state.arn}/envs/*",
      "${aws_s3_bucket.state.arn}/shared/*",
    ]
  }

  # ---------- Allow: IAM, limited to zen-pharma-* with the boundary ----------

  statement {
    sid       = "ReadIam"
    effect    = "Allow"
    actions   = ["iam:Get*", "iam:List*"]
    resources = ["*"]
  }

  statement {
    sid    = "CreateBoundedWorkloadRoles"
    effect = "Allow"
    actions = [
      "iam:CreateRole",
      "iam:PutRolePermissionsBoundary",
      "iam:AttachRolePolicy",
      "iam:DetachRolePolicy",
      "iam:PutRolePolicy",
      "iam:DeleteRolePolicy",
    ]
    resources = [local.workload_role_arns]
    condition {
      test     = "StringEquals"
      variable = "iam:PermissionsBoundary"
      values   = [aws_iam_policy.workload_boundary.arn]
    }
  }

  statement {
    sid    = "ChangeWorkloadRoles"
    effect = "Allow"
    actions = [
      "iam:DeleteRole",
      "iam:TagRole",
      "iam:UntagRole",
      "iam:UpdateRole",
      "iam:UpdateRoleDescription",
      "iam:UpdateAssumeRolePolicy",
    ]
    resources = [local.workload_role_arns]
  }

  statement {
    sid    = "ManageWorkloadPolicies"
    effect = "Allow"
    actions = [
      "iam:CreatePolicy",
      "iam:DeletePolicy",
      "iam:CreatePolicyVersion",
      "iam:DeletePolicyVersion",
      "iam:TagPolicy",
      "iam:UntagPolicy",
    ]
    resources = [local.workload_policy_arn]
  }

  # pods.eks.amazonaws.com: EKS Pod Identity associations (ADR-004).
  statement {
    sid       = "PassWorkloadRoles"
    effect    = "Allow"
    actions   = ["iam:PassRole"]
    resources = [local.workload_role_arns]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values = [
        "vpc-flow-logs.amazonaws.com",
        "eks.amazonaws.com",
        "ec2.amazonaws.com",
        "pods.eks.amazonaws.com",
        "rds.amazonaws.com",
        "monitoring.rds.amazonaws.com",
      ]
    }
  }

  statement {
    sid       = "ServiceLinkedRoles"
    effect    = "Allow"
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "iam:AWSServiceName"
      values = [
        "eks.amazonaws.com",
        "eks-nodegroup.amazonaws.com",
        "rds.amazonaws.com",
        "elasticloadbalancing.amazonaws.com",
        "autoscaling.amazonaws.com",
      ]
    }
  }

  # ---------- Deny: these win over every allow above ----------

  statement {
    sid     = "ProtectCiIdentityAndBoundary"
    effect  = "Deny"
    actions = ["iam:*"]
    resources = concat(local.ci_role_arns, [
      aws_iam_openid_connect_provider.github.arn,
      aws_iam_policy.workload_boundary.arn,
    ])
  }

  statement {
    sid       = "NoBoundaryRemoval"
    effect    = "Deny"
    actions   = ["iam:DeleteRolePermissionsBoundary"]
    resources = ["*"]
  }

  statement {
    sid    = "NoLongLivedCredentials"
    effect = "Deny"
    actions = [
      "iam:CreateUser",
      "iam:CreateAccessKey",
      "iam:CreateLoginProfile",
      "iam:AttachUserPolicy",
      "iam:PutUserPolicy",
      "iam:AddUserToGroup",
    ]
    resources = ["*"]
  }

  # ADR-004: no identity gets cluster admin just for creating the cluster.
  # IfExists: a request that leaves the setting out (AWS default is true)
  # is denied too, so Terraform must say false explicitly.
  statement {
    sid       = "EksNoCreatorAdmin"
    effect    = "Deny"
    actions   = ["eks:CreateCluster"]
    resources = ["*"]
    condition {
      test     = "BoolIfExists"
      variable = "eks:bootstrapClusterCreatorAdminPermissions"
      values   = ["true"]
    }
  }

  # ADR-004: access entries only, never the aws-auth ConfigMap.
  statement {
    sid       = "EksAccessEntriesOnly"
    effect    = "Deny"
    actions   = ["eks:CreateCluster", "eks:UpdateClusterConfig"]
    resources = ["*"]
    condition {
      test     = "StringNotEqualsIfExists"
      variable = "eks:authenticationMode"
      values   = ["API"]
    }
  }

  # ADR-004: the CI roles can never be given Kubernetes access, so the
  # pipeline cannot grant itself cluster admin through an access entry.
  statement {
    sid    = "EksNoAccessForCiRoles"
    effect = "Deny"
    actions = [
      "eks:CreateAccessEntry",
      "eks:UpdateAccessEntry",
      "eks:AssociateAccessPolicy",
    ]
    resources = ["*"]
    condition {
      test     = "ArnLike"
      variable = "eks:principalArn"
      values   = local.ci_role_arns
    }
  }

  statement {
    sid    = "ProtectStateBucket"
    effect = "Deny"
    actions = [
      "s3:DeleteBucket",
      "s3:PutBucketPolicy",
      "s3:DeleteBucketPolicy",
      "s3:PutBucketVersioning",
      "s3:PutLifecycleConfiguration",
      "s3:PutEncryptionConfiguration",
      "s3:PutBucketPublicAccessBlock",
      "s3:PutBucketOwnershipControls",
      "s3:PutBucketAcl",
    ]
    resources = [aws_s3_bucket.state.arn]
  }

  statement {
    sid     = "ProtectStateHistoryAndBootstrap"
    effect  = "Deny"
    actions = ["s3:DeleteObjectVersion", "s3:PutObject", "s3:DeleteObject"]
    resources = [
      "${aws_s3_bucket.state.arn}/bootstrap/*",
    ]
  }

  statement {
    sid       = "NoStateVersionDeletion"
    effect    = "Deny"
    actions   = ["s3:DeleteObjectVersion"]
    resources = ["${aws_s3_bucket.state.arn}/*"]
  }

  statement {
    sid    = "ProtectStateKey"
    effect = "Deny"
    actions = [
      "kms:ScheduleKeyDeletion",
      "kms:DisableKey",
      "kms:DisableKeyRotation",
      "kms:PutKeyPolicy",
    ]
    resources = [aws_kms_key.state.arn]
  }

  # ZPP-111: the pipeline never touches threat detection or its alert path.
  # The apply role has no allow for these services today; the deny keeps it
  # that way if a broader allow is added later. The alert topic's key and
  # topic policies deny the CI roles too (guardduty.tf).
  statement {
    sid       = "ProtectThreatDetection"
    effect    = "Deny"
    actions   = ["guardduty:*"]
    resources = ["*"]
  }

  statement {
    sid       = "ProtectAlertPath"
    effect    = "Deny"
    actions   = ["events:*", "sns:*"]
    resources = concat(local.alerts_rule_arns, [local.alerts_topic_arn])
  }

  # ZPP-112: the pipeline never touches the audit trail or its logs. The
  # bucket and key policies deny the CI roles too (cloudtrail.tf).
  statement {
    sid       = "ProtectAuditTrail"
    effect    = "Deny"
    actions   = ["cloudtrail:*"]
    resources = ["*"]
  }

  statement {
    sid     = "ProtectAuditLogs"
    effect  = "Deny"
    actions = ["s3:*"]
    resources = [
      local.trail_bucket_arn,
      "${local.trail_bucket_arn}/*",
    ]
  }

  # ZPP-114: key administration only on our keys. Every pipeline key (ECR,
  # RDS, EKS) carries Project = zen-pharma from default_tags; a key without
  # that tag (another team's, or untagged) cannot be re-keyed, disabled or
  # deleted. A missing tag counts as "not equal", so untagged keys are
  # refused too. kms:TagResource is not listed: CreateKey with tags needs
  # it before the key exists. Residual: a compromised apply could tag a
  # foreign key and administer it a few minutes later; bootstrap keys stay
  # protected by their own key policies and ProtectStateKey.
  statement {
    sid    = "KmsAdminOnlyOnZenPharmaKeys"
    effect = "Deny"
    actions = [
      "kms:PutKeyPolicy",
      "kms:ScheduleKeyDeletion",
      "kms:CancelKeyDeletion",
      "kms:DisableKey",
      "kms:DisableKeyRotation",
      "kms:UpdateKeyDescription",
    ]
    resources = ["*"]
    condition {
      test     = "StringNotEquals"
      variable = "aws:ResourceTag/Project"
      values   = ["zen-pharma"]
    }
  }

  statement {
    sid       = "NoAccountChanges"
    effect    = "Deny"
    actions   = ["organizations:*", "account:*"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "apply" {
  name   = "zen-infra-apply"
  role   = aws_iam_role.apply.id
  policy = data.aws_iam_policy_document.apply.json
}
