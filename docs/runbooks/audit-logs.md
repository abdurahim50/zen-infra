# Audit logs: CloudTrail and its locked bucket (ZPP-112)

The trail `zpp-trail` records management events in every region, with log
file validation. Since ZPP-112 it delivers to
`zen-pharma-cloudtrail-<account>-us-east-1`, a bucket created with S3
Object Lock in **compliance mode for 365 days**, encrypted with
`alias/zen-pharma-cloudtrail`. Everything is in `bootstrap/cloudtrail.tf`,
applied by hand (ADR-002); the pipeline's roles are denied the trail, the
bucket and the key.

## What compliance mode means

- For 365 days after a log file is delivered, no one (root included) can
  delete that version, overwrite it or shorten its lock.
- `s3 rm` or a delete without a version ID only adds a delete marker: the
  locked version stays and can still be read.
- The bucket cannot be deleted while it holds a locked version, so it stays
  for at least a year after the last delivery. That is the point.
- After 365 days the lifecycle rule hides each log, and removes it 30 days
  later. Storage is about 1 to 2 GB a year: a few cents a month.

## Read the logs

Recent events: CloudTrail > Event history (90 days, no bucket needed).
Older: the bucket, as an admin (the key policy lets IAM admins decrypt):

```bash
aws s3 ls s3://zen-pharma-cloudtrail-<account>-us-east-1/AWSLogs/<account>/CloudTrail/us-east-1/ --recursive --profile zpp-admin | tail
```

## Prove the logs were not changed

Log file validation writes a signed digest every hour. To check a period:

```bash
aws cloudtrail validate-logs --profile zpp-admin \
  --trail-arn arn:aws:cloudtrail:us-east-1:<account>:trail/zpp-trail \
  --start-time 2026-12-21T00:00:00Z
```

Every file should say `valid`. Do this before trusting logs in an
investigation.

## If delivery stops

- CloudTrail > Trails > zpp-trail: check "Last log file delivered" and any
  delivery error.
- `InsufficientS3BucketPolicyException` or a KMS error: the bucket or key
  policy changed. Compare with `bootstrap/cloudtrail.tf` and re-apply
  bootstrap by hand.
- Any change to a trail (StopLogging, DeleteTrail, UpdateTrail, event or
  insight selectors) is emailed through the security alerts topic by the
  EventBridge rule `zen-pharma-audit-trail-changes`. GuardDuty's own finding
  for a stopped trail is Low severity, below the findings email threshold,
  which is why this rule exists. A planned bootstrap apply that changes the
  trail sends one too; anything else is an incident.

## Old bucket

The console-made bucket `aws-cloudtrail-logs-<account>-<suffix>` holds the
logs from Oct 21 to Dec 2026, unlocked. Keep it until the new bucket has 90
days of history, then decide in a ticket whether to copy it into the locked
bucket or delete it.
