# Security alerts: GuardDuty, audit trail and IAM trust (ZPP-111, ZPP-112, ZPP-114)

GuardDuty watches this account in us-east-1. Findings of severity 4 and up
(Medium, High, Critical) are emailed through the `zen-pharma-security-alerts`
SNS topic. Everything here is in `bootstrap/guardduty.tf`, applied by hand
(ADR-002); the pipeline cannot change it.

## What is on

| Plan | Status | Why |
|---|---|---|
| Base detection (CloudTrail management events, VPC flow logs, DNS logs) | On | Always on while the detector is enabled |
| EKS audit logs | On | The dev cluster is where workloads run |
| S3 data events | On | State and log buckets hold the most sensitive data |
| RDS login events | Off | Cost; RDS is private and uses IAM authentication |
| Lambda network logs | Off | No Lambda functions |
| EBS malware scans | Off | Cost; nodes are short-lived |
| Runtime monitoring | Off | Needs an agent on every node; revisit for prod |
| AI Protection, AI Analyst | Off | No Bedrock or SageMaker in this account (set explicitly in ZPP-112) |

Terraform sets every plan explicitly, because a new detector turns on most
paid plans by default.

## When an alert arrives

1. Open the finding in the GuardDuty console (us-east-1) by the finding ID
   in the email. Read the type, the resource and the actor.
2. If it is a sample (the title starts with `[SAMPLE]`), archive it.
3. Otherwise treat it as an incident: if an EKS session is running, stop it
   and destroy the environment; if the actor is an IAM role, check
   CloudTrail for what it did; if it is your SSO session, sign out
   everywhere and re-register MFA.
4. Record what happened and what was done in a Jira bug under ZPP-9.

## Other emails on the same topic

| Email starts with | Sent when | Expected? |
|---|---|---|
| `CloudTrail changed:` | Any trail is stopped, deleted, updated, or its selectors change (ZPP-112) | Only during a bootstrap apply that changes the trail |
| `IAM trust changed:` | A role's trust policy is updated, or an OIDC or SAML identity provider is created, changed or deleted (ZPP-114) | Only during an apply that changes a trust policy |

Anything not explained by a planned apply is an incident: open the event in
CloudTrail > Event history, read the new trust policy or trail settings,
and revert by re-applying the stack that owns the resource.

## Test the alert path

Generates one High sample finding; it should arrive by email
within about 5 minutes. Sample findings cost nothing and change nothing.

```bash
D=$(aws guardduty list-detectors --profile zpp-admin --query 'DetectorIds[0]' --output text)
aws guardduty create-sample-findings --profile zpp-admin --detector-id "$D" \
  --finding-types 'CryptoCurrency:EC2/BitcoinTool.B!DNS'
```

## Cost

The free trial covers the first 30 days. Before day 25, open GuardDuty >
Usage, note the projected monthly cost, and compare it with the $30
budget. If it does not fit, turn off EKS audit logs or S3 data events in
`bootstrap/guardduty.tf` first.

## If the email stops

- Check the subscription is confirmed:
  `aws sns list-subscriptions-by-topic --topic-arn <topic ARN> --profile zpp-admin`
  (`PendingConfirmation` means the link was never clicked).
- Check the EventBridge rule `zen-pharma-guardduty-findings` is enabled and
  its target is the topic.
- CloudWatch metric `AWS/Events FailedInvocations` for the rule shows
  delivery failures, usually the key or topic policy.
