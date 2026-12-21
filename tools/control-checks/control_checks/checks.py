"""The checks behind controls.yaml (ZPP-42).

Each check takes the read-only ``Aws`` wrapper and returns an ``Outcome``.
Details name what was found in words and counts, never identifiers; they
are masked again before anything is written. A check that cannot decide
(an API error, missing permission) raises, and the collector reports ERROR.
"""

from __future__ import annotations

from collections.abc import Callable

from botocore.exceptions import ClientError

from .aws import Aws
from .model import Outcome, Status

Check = Callable[[Aws], Outcome]
CHECKS: dict[str, Check] = {}

# Names fixed by the infrastructure code (bootstrap/, shared/).
STATE_BUCKET = "zen-pharma-tfstate-{account}-{region}"
STATE_KEY_ALIAS = "alias/zen-pharma-tfstate"
ECR_KEY_ALIAS = "alias/zen-pharma-ecr"
ECR_PREFIX = "zen-pharma/"
APPLY_ROLE = "zen-infra-apply"
PLAN_ROLE = "zen-infra-plan"
AUDIT_LOG_BUCKET = "zen-pharma-cloudtrail-{account}-{region}"
BUDGET_NAME = "zpp-monthly"
BUDGET_MAX_USD = 30.0
BUDGET_MIN_ALERTS = 3  # ZPP-14: alerts at 15, 24 and 30 USD
READONLY_PERMISSION_SET = "ZppReadOnly"
READONLY_SESSION = "PT4H"
# Audit logs (ZPP-112): locked in compliance mode for at least this long.
TRAIL_MIN_RETENTION_DAYS = 365
# Identity actions the pipeline's apply role must be explicitly denied (ADR-002).
APPLY_DENIED_ACTIONS = ("iam:CreateUser", "iam:CreateAccessKey", "iam:CreateLoginProfile")
# IAM-06 (ZPP-116): data reads AWS ReadOnlyAccess allowed and the plan role
# must not have. s3:GetObject is simulated on an audit log object, because
# the plan role may read Terraform state objects.
PLAN_DATA_READS = (
    "logs:GetLogEvents",
    "logs:FilterLogEvents",
    "ssm:GetParameter",
    "ssm:GetParameters",
    "secretsmanager:GetSecretValue",
    "dynamodb:GetItem",
    "dynamodb:Scan",
    "ecr:BatchGetImage",
    "ecr:GetDownloadUrlForLayer",
    "lambda:GetFunction",
)


def check(name: str) -> Callable[[Check], Check]:
    def register(fn: Check) -> Check:
        CHECKS[name] = fn
        return fn

    return register


def _ok(detail: str) -> Outcome:
    return Outcome(Status.PASS, detail)


def _fail(detail: str) -> Outcome:
    return Outcome(Status.FAIL, detail)


@check("iam_no_users")
def iam_no_users(aws: Aws) -> Outcome:
    n = sum(1 for _ in aws.paginate("iam", "list_users", "Users"))
    if n == 0:
        return _ok("no IAM users; people sign in through IAM Identity Center")
    return _fail(f"{n} IAM user(s) exist")


@check("root_mfa")
def root_mfa(aws: Aws) -> Outcome:
    summary = aws.call("iam", "get_account_summary")["SummaryMap"]
    if summary.get("AccountMFAEnabled") == 1:
        return _ok("root user has MFA")
    return _fail("root user has no MFA")


@check("root_no_keys")
def root_no_keys(aws: Aws) -> Outcome:
    summary = aws.call("iam", "get_account_summary")["SummaryMap"]
    if summary.get("AccountAccessKeysPresent", 0) == 0:
        return _ok("root user has no access keys")
    return _fail("root user has access keys")


@check("apply_role_denies")
def apply_role_denies(aws: Aws) -> Outcome:
    role_arn = f"arn:aws:iam::{aws.account_id()}:role/{APPLY_ROLE}"
    results = aws.call("iam", "simulate_principal_policy", PolicySourceArn=role_arn, ActionNames=list(APPLY_DENIED_ACTIONS))[
        "EvaluationResults"
    ]
    decisions = {r["EvalActionName"]: r["EvalDecision"] for r in results}
    not_denied = [a for a in APPLY_DENIED_ACTIONS if decisions.get(a) != "explicitDeny"]
    if not not_denied:
        return _ok(f"{APPLY_ROLE} is explicitly denied {', '.join(APPLY_DENIED_ACTIONS)}")
    return _fail(f"{APPLY_ROLE} is not explicitly denied: {', '.join(not_denied)}")


@check("plan_role_no_data_reads")
def plan_role_no_data_reads(aws: Aws) -> Outcome:
    account = aws.account_id()
    role_arn = f"arn:aws:iam::{account}:role/{PLAN_ROLE}"
    log_object = f"arn:aws:s3:::{AUDIT_LOG_BUCKET.format(account=account, region=aws.region)}/AWSLogs/probe"
    results = aws.call("iam", "simulate_principal_policy", PolicySourceArn=role_arn, ActionNames=list(PLAN_DATA_READS))[
        "EvaluationResults"
    ]
    results += aws.call(
        "iam", "simulate_principal_policy", PolicySourceArn=role_arn, ActionNames=["s3:GetObject"], ResourceArns=[log_object]
    )["EvaluationResults"]
    decisions = {r["EvalActionName"]: r["EvalDecision"] for r in results}
    allowed = [a for a in (*PLAN_DATA_READS, "s3:GetObject") if decisions.get(a) not in ("implicitDeny", "explicitDeny")]
    if not allowed:
        return _ok(
            f"{PLAN_ROLE} cannot read objects, log events, parameter or secret values, table items, image layers or function code"
        )
    return _fail(f"{PLAN_ROLE} can read data: {', '.join(allowed)}")


@check("state_bucket")
def state_bucket(aws: Aws) -> Outcome:
    bucket = STATE_BUCKET.format(account=aws.account_id(), region=aws.region)
    problems = []
    if aws.call("s3", "get_bucket_versioning", Bucket=bucket).get("Status") != "Enabled":
        problems.append("versioning not enabled")
    rules = aws.call("s3", "get_bucket_encryption", Bucket=bucket)["ServerSideEncryptionConfiguration"]["Rules"]
    if not any(r["ApplyServerSideEncryptionByDefault"]["SSEAlgorithm"] == "aws:kms" for r in rules):
        problems.append("default encryption is not KMS")
    block = aws.call("s3", "get_public_access_block", Bucket=bucket)["PublicAccessBlockConfiguration"]
    if not all(block.get(k) for k in ("BlockPublicAcls", "IgnorePublicAcls", "BlockPublicPolicy", "RestrictPublicBuckets")):
        problems.append("public access block not complete")
    owner = aws.call("s3", "get_bucket_ownership_controls", Bucket=bucket)["OwnershipControls"]["Rules"]
    if not any(r.get("ObjectOwnership") == "BucketOwnerEnforced" for r in owner):
        problems.append("ACLs not disabled (ownership not enforced)")
    if problems:
        return _fail("state bucket: " + "; ".join(problems))
    return _ok("state bucket: versioned, KMS-encrypted, public access blocked, ACLs disabled")


@check("kms_rotation")
def kms_rotation(aws: Aws) -> Outcome:
    off = []
    for alias in (STATE_KEY_ALIAS, ECR_KEY_ALIAS):
        key_id = aws.call("kms", "describe_key", KeyId=alias)["KeyMetadata"]["KeyId"]
        if not aws.call("kms", "get_key_rotation_status", KeyId=key_id).get("KeyRotationEnabled"):
            off.append(alias)
    if off:
        return _fail(f"key rotation off for {', '.join(off)}")
    return _ok(f"automatic rotation on for {STATE_KEY_ALIAS} and {ECR_KEY_ALIAS}")


@check("ecr_repositories")
def ecr_repositories(aws: Aws) -> Outcome:
    repos = [
        r for r in aws.paginate("ecr", "describe_repositories", "repositories") if r["repositoryName"].startswith(ECR_PREFIX)
    ]
    if not repos:
        return _fail(f"no {ECR_PREFIX}* repositories found")
    bad = []
    for r in repos:
        why = []
        if r.get("imageTagMutability") != "IMMUTABLE":
            why.append("tags mutable")
        if not r.get("imageScanningConfiguration", {}).get("scanOnPush"):
            why.append("no scan on push")
        if r.get("encryptionConfiguration", {}).get("encryptionType") != "KMS":
            why.append("not KMS-encrypted")
        if why:
            bad.append(f"{r['repositoryName']} ({', '.join(why)})")
    if bad:
        return _fail("; ".join(bad))
    return _ok(f"{len(repos)} {ECR_PREFIX}* repositories: immutable tags, scan on push, KMS")


@check("cloudtrail_trail")
def cloudtrail_trail(aws: Aws) -> Outcome:
    """A multi-region trail is logging, validated, KMS-encrypted and locked (ZPP-112).

    Passes when at least one trail meets every condition; otherwise lists
    what the logging multi-region trail(s) lack.
    """
    trails = aws.call("cloudtrail", "describe_trails")["trailList"]
    logging = [
        t
        for t in trails
        if t.get("IsMultiRegionTrail") and aws.call("cloudtrail", "get_trail_status", Name=t["TrailARN"]).get("IsLogging")
    ]
    if not logging:
        return _fail(f"no multi-region trail logging ({len(trails)} trail(s)); only the 90-day event history exists")
    gaps = []
    for t in logging:
        why = []
        if not t.get("LogFileValidationEnabled"):
            why.append("log file validation off")
        if not t.get("KmsKeyId"):
            why.append("logs not KMS-encrypted")
        why.extend(_bucket_lock_problems(aws, t["S3BucketName"]))
        if not why:
            return _ok(
                "a multi-region trail is logging with log file validation, KMS encryption "
                f"and Object Lock in compliance mode for at least {TRAIL_MIN_RETENTION_DAYS} days"
            )
        gaps.append("; ".join(why))
    return _fail("multi-region trail logging, but " + " | ".join(gaps))


def _bucket_lock_problems(aws: Aws, bucket: str) -> list[str]:
    try:
        lock = aws.call("s3", "get_object_lock_configuration", Bucket=bucket)["ObjectLockConfiguration"]
    except ClientError as exc:
        if exc.response.get("Error", {}).get("Code") == "ObjectLockConfigurationNotFoundError":
            return ["log bucket has no Object Lock"]
        raise
    if lock.get("ObjectLockEnabled") != "Enabled":
        return ["log bucket has no Object Lock"]
    retention = lock.get("Rule", {}).get("DefaultRetention", {})
    if retention.get("Mode") != "COMPLIANCE":
        return [f"log bucket lock is {retention.get('Mode', 'not set by default')}, not COMPLIANCE"]
    days = retention.get("Days") or 365 * retention.get("Years", 0)
    if days < TRAIL_MIN_RETENTION_DAYS:
        return [f"log bucket lock is {days} days, want at least {TRAIL_MIN_RETENTION_DAYS}"]
    return []


@check("guardduty")
def guardduty(aws: Aws) -> Outcome:
    detectors = aws.call("guardduty", "list_detectors")["DetectorIds"]
    for d in detectors:
        if aws.call("guardduty", "get_detector", DetectorId=d).get("Status") == "ENABLED":
            return _ok("GuardDuty detector enabled in this region")
    return _fail("no enabled GuardDuty detector in this region")


@check("budget")
def budget(aws: Aws) -> Outcome:
    account = aws.account_id()
    budgets = aws.call("budgets", "describe_budgets", AccountId=account).get("Budgets", [])
    found = next((b for b in budgets if b["BudgetName"] == BUDGET_NAME), None)
    if found is None:
        return _fail(f"budget {BUDGET_NAME} not found")
    limit = found["BudgetLimit"]
    amount = float(limit["Amount"])
    if limit["Unit"] != "USD" or amount > BUDGET_MAX_USD:
        return _fail(f"budget {BUDGET_NAME} limit is {amount:g} {limit['Unit']} (want at most {BUDGET_MAX_USD:g} USD)")
    notes = aws.call("budgets", "describe_notifications_for_budget", AccountId=account, BudgetName=BUDGET_NAME)
    if len(notes.get("Notifications", [])) < BUDGET_MIN_ALERTS:
        return _fail(
            f"budget {BUDGET_NAME} has {len(notes.get('Notifications', []))} alert(s), want at least {BUDGET_MIN_ALERTS}"
        )
    return _ok(f"budget {BUDGET_NAME}: {amount:g} USD with {len(notes['Notifications'])} alert(s)")


@check("sso_readonly")
def sso_readonly(aws: Aws) -> Outcome:
    instances = aws.call("sso-admin", "list_instances")["Instances"]
    if len(instances) != 1:
        return _fail(f"{len(instances)} Identity Center instance(s) visible, want 1")
    arn = instances[0]["InstanceArn"]
    for ps in aws.paginate("sso-admin", "list_permission_sets", "PermissionSets", InstanceArn=arn):
        p = aws.call("sso-admin", "describe_permission_set", InstanceArn=arn, PermissionSetArn=ps)["PermissionSet"]
        if p["Name"] == READONLY_PERMISSION_SET:
            if p.get("SessionDuration") == READONLY_SESSION:
                return _ok(f"permission set {READONLY_PERMISSION_SET} exists, sessions {READONLY_SESSION}")
            return _fail(f"permission set {READONLY_PERMISSION_SET} session is {p.get('SessionDuration')}")
    return _fail(f"permission set {READONLY_PERMISSION_SET} not found")
