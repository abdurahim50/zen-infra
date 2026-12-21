# -----------------------------------------------------------------------------
# Threat detection: GuardDuty and its alert (ZPP-111, epic ZPP-9)
#
# One detector in us-east-1. Every protection plan is set explicitly, because
# a new detector turns on most paid plans by default: base detection
# (CloudTrail management events, VPC flow logs, DNS logs) is always on; EKS
# audit logs and S3 data events are on; RDS login events, Lambda network
# logs, EBS malware scans and runtime monitoring are off (cost, and no agent
# in the dev cluster). AI Protection and AI Analyst (added by AWS in 2026,
# found in ZPP-111) are off: no Bedrock or SageMaker here (ZPP-112).
#
# Findings of severity 4 and up (Medium, High, Critical) go from EventBridge
# to an SNS topic encrypted with its own key, which emails the address in
# the git-ignored terraform.tfvars.
#
# Applied by hand (ADR-002). The pipeline's apply role may not change any of
# it: IAM denies in ci-apply-permissions.tf, and deny statements in the key
# and topic policies themselves, so a broad KMS allow cannot reach them.
# -----------------------------------------------------------------------------

locals {
  alerts_name      = "zen-pharma-security-alerts"
  findings_rule    = "zen-pharma-guardduty-findings"
  alerts_rule_arn  = "arn:aws:events:${local.region}:${local.account_id}:rule/${local.findings_rule}"
  alerts_topic_arn = "arn:aws:sns:${local.region}:${local.account_id}:${local.alerts_name}"

  # Rules allowed to publish to the alerts topic: GuardDuty findings,
  # changes to the audit trail (cloudtrail.tf, ZPP-112), and IAM trust and
  # identity-provider changes (iam-alerts.tf, ZPP-114).
  alerts_rule_arns = [
    local.alerts_rule_arn,
    "arn:aws:events:${local.region}:${local.account_id}:rule/${local.trail_changes_rule}",
    "arn:aws:events:${local.region}:${local.account_id}:rule/${local.trust_changes_rule}",
  ]

  # Plans this stack switches on or off. Base detection is not a feature
  # here: it is always on while the detector is enabled.
  guardduty_features = {
    S3_DATA_EVENTS         = "ENABLED"
    EKS_AUDIT_LOGS         = "ENABLED"
    RDS_LOGIN_EVENTS       = "DISABLED"
    LAMBDA_NETWORK_LOGS    = "DISABLED"
    EBS_MALWARE_PROTECTION = "DISABLED"
    RUNTIME_MONITORING     = "DISABLED"
    AI_PROTECTION          = "DISABLED"
    AI_ANALYST             = "DISABLED"
  }
}

resource "aws_guardduty_detector" "main" {
  enable                       = true
  finding_publishing_frequency = "FIFTEEN_MINUTES"

  # Deleting the detector also deletes every finding.
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_guardduty_detector_feature" "plans" {
  for_each    = local.guardduty_features
  detector_id = aws_guardduty_detector.main.id
  name        = each.key
  status      = each.value
}

# ---------- Alert path: EventBridge -> SNS (encrypted) -> email ----------
# ARNs are built from names (like the CI roles, ZPP-96), so no policy
# document waits for a resource to exist before it can be planned.

data "aws_iam_policy_document" "alerts_key" {
  # Key administration stays with IAM in this account (the default key
  # policy statement), so admins keep control through their own policies.
  statement {
    sid       = "AccountAdministersThroughIam"
    actions   = ["kms:*"]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${local.account_id}:root"]
    }
  }

  # EventBridge encrypts the messages it publishes to the topic, and only
  # for our alert rules.
  statement {
    sid       = "EventBridgePublishesFindings"
    actions   = ["kms:GenerateDataKey*", "kms:Decrypt"]
    resources = ["*"]
    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }
    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = local.alerts_rule_arns
    }
  }

  # The pipeline's roles may never disable, delete or re-key this key, even
  # though the apply role may manage KMS keys in general.
  statement {
    sid    = "CiRolesCannotBreakAlerts"
    effect = "Deny"
    actions = [
      "kms:ScheduleKeyDeletion",
      "kms:DisableKey",
      "kms:DisableKeyRotation",
      "kms:PutKeyPolicy",
      "kms:CreateGrant",
    ]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = local.ci_role_arns
    }
  }
}

resource "aws_kms_key" "alerts" {
  description             = "Encrypts the zen-pharma security alerts topic (ZPP-111)"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  policy                  = data.aws_iam_policy_document.alerts_key.json
}

resource "aws_kms_alias" "alerts" {
  name          = "alias/${local.alerts_name}"
  target_key_id = aws_kms_key.alerts.key_id
}

resource "aws_sns_topic" "alerts" {
  name              = local.alerts_name
  kms_master_key_id = aws_kms_key.alerts.arn
}

data "aws_iam_policy_document" "alerts_topic" {
  statement {
    sid       = "EventBridgePublishesFindings"
    actions   = ["sns:Publish"]
    resources = [local.alerts_topic_arn]
    principals {
      type        = "Service"
      identifiers = ["events.amazonaws.com"]
    }
    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = local.alerts_rule_arns
    }
  }

  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["sns:Publish"]
    resources = [local.alerts_topic_arn]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }

  # A topic policy accepts only the 11 actions SNS lists for topic
  # policies; sns:Unsubscribe is not one of them (BOOT-111 failed on it).
  # The apply role's IAM policy denies sns:* on this topic as well.
  statement {
    sid    = "CiRolesCannotChangeAlerts"
    effect = "Deny"
    actions = [
      "sns:DeleteTopic",
      "sns:SetTopicAttributes",
      "sns:Subscribe",
      "sns:RemovePermission",
      "sns:AddPermission",
      "sns:PutDataProtectionPolicy",
    ]
    resources = [local.alerts_topic_arn]
    principals {
      type        = "AWS"
      identifiers = local.ci_role_arns
    }
  }
}

resource "aws_sns_topic_policy" "alerts" {
  arn    = aws_sns_topic.alerts.arn
  policy = data.aws_iam_policy_document.alerts_topic.json
}

# Pending until you click the link in the confirmation email.
resource "aws_sns_topic_subscription" "alerts_email" {
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

resource "aws_cloudwatch_event_rule" "findings" {
  name        = local.findings_rule
  description = "GuardDuty findings of severity 4 and up (Medium, High, Critical) to the security alerts topic (ZPP-111)"
  event_pattern = jsonencode({
    source        = ["aws.guardduty"]
    "detail-type" = ["GuardDuty Finding"]
    detail = {
      severity = [{ numeric = [">=", 4] }]
    }
  })
}

resource "aws_cloudwatch_event_target" "findings_to_alerts" {
  rule      = aws_cloudwatch_event_rule.findings.name
  target_id = "security-alerts"
  arn       = aws_sns_topic.alerts.arn

  # A short, readable email instead of the raw event.
  input_transformer {
    input_paths = {
      severity = "$.detail.severity"
      type     = "$.detail.type"
      title    = "$.detail.title"
      region   = "$.region"
      id       = "$.detail.id"
    }
    input_template = "\"GuardDuty finding, severity <severity>: <type>. <title> (region <region>, finding <id>). Review it in the GuardDuty console.\""
  }

  depends_on = [aws_sns_topic_policy.alerts]
}
