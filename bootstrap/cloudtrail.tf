# -----------------------------------------------------------------------------
# Audit trail: CloudTrail with logs nobody can delete (ZPP-112, epic ZPP-9)
#
# The trail zpp-trail was made by hand (Oct 2026). It is imported here and
# pointed at a new bucket that was created with Object Lock in compliance
# mode: for 365 days after delivery no one, root included, can delete or
# overwrite a log file version or shorten its lock. Logs are encrypted with
# their own KMS key. The trail keeps what it had: all regions, global
# service events, log file validation, management events only.
#
# Irreversible by design: a locked object cannot be removed before its
# retention ends, so this bucket cannot be deleted for a year after the last
# delivery. The old console bucket is kept as it is (to be emptied later).
#
# Applied by hand (ADR-002). The pipeline's roles may not touch the trail,
# the bucket or the key: IAM denies in ci-apply-permissions.tf, and deny
# statements in the bucket and key policies themselves.
# -----------------------------------------------------------------------------

locals {
  trail_name       = "zpp-trail"
  trail_arn        = "arn:aws:cloudtrail:${local.region}:${local.account_id}:trail/${local.trail_name}"
  trail_bucket     = "zen-pharma-cloudtrail-${local.account_id}-${local.region}"
  trail_bucket_arn = "arn:aws:s3:::${local.trail_bucket}"

  # The CI roles that may never touch the logs at all. The evidence role is
  # left out: it reads the bucket's settings for LOG-01 (never its objects).
  ci_roles_without_log_access = [
    for k in ["plan", "apply", "image_push", "rehearsal_ecr_read"] : "arn:aws:iam::${local.account_id}:role/${local.ci_role_names[k]}"
  ]

  # Days a delivered log file version is locked (compliance mode).
  trail_retention_days = 365

  trail_changes_rule = "zen-pharma-audit-trail-changes"
}

# ---------- Key ----------

data "aws_iam_policy_document" "trail_key" {
  statement {
    sid       = "AccountAdministersThroughIam"
    actions   = ["kms:*"]
    resources = ["*"]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${local.account_id}:root"]
    }
  }

  # CloudTrail encrypts log files for this trail only.
  statement {
    sid       = "CloudTrailEncryptsThisTrail"
    actions   = ["kms:GenerateDataKey*"]
    resources = ["*"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.trail_arn]
    }
    condition {
      test     = "StringLike"
      variable = "kms:EncryptionContext:aws:cloudtrail:arn"
      values   = ["arn:aws:cloudtrail:*:${local.account_id}:trail/*"]
    }
  }

  statement {
    sid       = "CloudTrailDescribesKey"
    actions   = ["kms:DescribeKey"]
    resources = ["*"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.trail_arn]
    }
  }

  # The apply role may manage KMS keys in general; never this one.
  statement {
    sid    = "CiRolesCannotBreakAuditKey"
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

resource "aws_kms_key" "trail" {
  description             = "Encrypts CloudTrail log files for zpp-trail (ZPP-112)"
  enable_key_rotation     = true
  deletion_window_in_days = 30
  policy                  = data.aws_iam_policy_document.trail_key.json

  # Locked logs stay unreadable without this key.
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_kms_alias" "trail" {
  name          = "alias/zen-pharma-cloudtrail"
  target_key_id = aws_kms_key.trail.key_id
}

# ---------- Bucket ----------

resource "aws_s3_bucket" "trail" {
  bucket              = local.trail_bucket
  object_lock_enabled = true

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_ownership_controls" "trail" {
  bucket = aws_s3_bucket.trail.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "trail" {
  bucket                  = aws_s3_bucket.trail.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "trail" {
  bucket = aws_s3_bucket.trail.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_object_lock_configuration" "trail" {
  bucket = aws_s3_bucket.trail.id
  rule {
    default_retention {
      mode = "COMPLIANCE"
      days = local.trail_retention_days
    }
  }
  depends_on = [aws_s3_bucket_versioning.trail]
}

resource "aws_s3_bucket_server_side_encryption_configuration" "trail" {
  bucket = aws_s3_bucket.trail.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.trail.arn
    }
    bucket_key_enabled = true
  }
}

# After the lock ends: hide a log after a year, remove it 30 days later.
# S3 does not remove a version while it is still locked.
resource "aws_s3_bucket_lifecycle_configuration" "trail" {
  bucket = aws_s3_bucket.trail.id

  rule {
    id     = "expire-after-retention"
    status = "Enabled"
    filter {}

    expiration {
      days = local.trail_retention_days
    }
    noncurrent_version_expiration {
      noncurrent_days = 30
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  depends_on = [aws_s3_bucket_versioning.trail]
}

data "aws_iam_policy_document" "trail_bucket" {
  statement {
    sid       = "CloudTrailChecksAcl"
    actions   = ["s3:GetBucketAcl"]
    resources = [local.trail_bucket_arn]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.trail_arn]
    }
  }

  statement {
    sid       = "CloudTrailWritesThisAccountsLogs"
    actions   = ["s3:PutObject"]
    resources = ["${local.trail_bucket_arn}/AWSLogs/${local.account_id}/*"]
    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.trail_arn]
    }
  }

  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [local.trail_bucket_arn, "${local.trail_bucket_arn}/*"]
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

  # Object Lock already stops deletes; this also keeps the pipeline away
  # from the bucket's settings and contents.
  statement {
    sid       = "CiRolesCannotTouchAuditLogs"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [local.trail_bucket_arn, "${local.trail_bucket_arn}/*"]
    principals {
      type        = "AWS"
      identifiers = local.ci_roles_without_log_access
    }
  }

  # The evidence role may read settings only, never a log file.
  statement {
    sid       = "EvidenceRoleNeverReadsLogs"
    effect    = "Deny"
    actions   = ["s3:GetObject*", "s3:PutObject*", "s3:DeleteObject*", "s3:ListBucket*"]
    resources = [local.trail_bucket_arn, "${local.trail_bucket_arn}/*"]
    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${local.account_id}:role/${local.ci_role_names.evidence_read}"]
    }
  }
}

resource "aws_s3_bucket_policy" "trail" {
  bucket     = aws_s3_bucket.trail.id
  policy     = data.aws_iam_policy_document.trail_bucket.json
  depends_on = [aws_s3_bucket_public_access_block.trail]
}

# ---------- Trail (imported, then repointed) ----------

import {
  to = aws_cloudtrail.main
  id = local.trail_arn
}

resource "aws_cloudtrail" "main" {
  name                          = local.trail_name
  s3_bucket_name                = aws_s3_bucket.trail.id
  kms_key_id                    = aws_kms_key.trail.arn
  is_multi_region_trail         = true
  include_global_service_events = true
  enable_log_file_validation    = true
  enable_logging                = true

  advanced_event_selector {
    name = "Management events selector"
    field_selector {
      field  = "eventCategory"
      equals = ["Management"]
    }
  }

  # CloudTrail checks it can write before it accepts the new bucket and key.
  depends_on = [
    aws_s3_bucket_policy.trail,
    aws_s3_bucket_object_lock_configuration.trail,
    aws_s3_bucket_server_side_encryption_configuration.trail,
    aws_cloudwatch_event_target.trail_changes_to_alerts,
  ]

  lifecycle {
    prevent_destroy = true
  }
}

# ---------- Alert on any change to the trail ----------
# GuardDuty's finding for a stopped trail is Low severity, below the
# findings rule's threshold, so trail changes get their own rule on the
# same encrypted alerts topic (guardduty.tf). The apply that repoints the
# trail sends the first one.

resource "aws_cloudwatch_event_rule" "trail_changes" {
  name        = local.trail_changes_rule
  description = "Any change to a CloudTrail trail (stop, delete, update, selectors) to the security alerts topic (ZPP-112)"
  event_pattern = jsonencode({
    source        = ["aws.cloudtrail"]
    "detail-type" = ["AWS API Call via CloudTrail"]
    detail = {
      eventSource = ["cloudtrail.amazonaws.com"]
      eventName = [
        "StopLogging",
        "DeleteTrail",
        "UpdateTrail",
        "PutEventSelectors",
        "PutInsightSelectors",
      ]
    }
  })
}

resource "aws_cloudwatch_event_target" "trail_changes_to_alerts" {
  rule      = aws_cloudwatch_event_rule.trail_changes.name
  target_id = "security-alerts"
  arn       = aws_sns_topic.alerts.arn

  input_transformer {
    input_paths = {
      event  = "$.detail.eventName"
      who    = "$.detail.userIdentity.arn"
      when   = "$.detail.eventTime"
      region = "$.region"
    }
    input_template = "\"CloudTrail changed: <event> at <when> in <region> by <who>. If this was not a planned bootstrap apply, treat it as an incident (docs/runbooks/audit-logs.md).\""
  }

  depends_on = [aws_sns_topic_policy.alerts]
}
