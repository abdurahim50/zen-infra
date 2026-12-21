# -----------------------------------------------------------------------------
# Alert on IAM trust and identity-provider changes (ZPP-114, from ZPP-45)
#
# The apply role may update the trust policy of zen-pharma-* roles, because
# Terraform needs it. A compromised apply could use that to let an outside
# principal assume a bounded role (persistence). Removing the permission
# would block normal trust updates (decision Nov 10), so every trust change,
# and every change to an identity provider (a new way in), is emailed
# through the encrypted alerts topic (guardduty.tf). A planned bootstrap or
# pipeline apply that changes a trust policy sends one too.
# -----------------------------------------------------------------------------

locals {
  trust_changes_rule = "zen-pharma-iam-trust-changes"
}

resource "aws_cloudwatch_event_rule" "trust_changes" {
  name        = local.trust_changes_rule
  description = "IAM role trust policy and identity provider changes to the security alerts topic (ZPP-114)"
  event_pattern = jsonencode({
    source        = ["aws.iam"]
    "detail-type" = ["AWS API Call via CloudTrail"]
    detail = {
      eventSource = ["iam.amazonaws.com"]
      eventName = [
        "UpdateAssumeRolePolicy",
        "CreateOpenIDConnectProvider",
        "UpdateOpenIDConnectProviderThumbprint",
        "AddClientIDToOpenIDConnectProvider",
        "DeleteOpenIDConnectProvider",
        "CreateSAMLProvider",
        "UpdateSAMLProvider",
        "DeleteSAMLProvider",
      ]
    }
  })
}

resource "aws_cloudwatch_event_target" "trust_changes_to_alerts" {
  rule      = aws_cloudwatch_event_rule.trust_changes.name
  target_id = "security-alerts"
  arn       = aws_sns_topic.alerts.arn

  input_transformer {
    input_paths = {
      event = "$.detail.eventName"
      role  = "$.detail.requestParameters.roleName"
      who   = "$.detail.userIdentity.arn"
      when  = "$.detail.eventTime"
    }
    input_template = "\"IAM trust changed: <event> on role <role> at <when> by <who>. If this was not a planned apply, treat it as an incident: check the new trust policy in CloudTrail.\""
  }

  depends_on = [aws_sns_topic_policy.alerts]
}
