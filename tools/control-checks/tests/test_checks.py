"""Each check passes on a compliant account and fails, for its own reason,
when its control is deliberately broken (ZPP-42 acceptance: a broken control
shows FAIL)."""

from __future__ import annotations

from collections.abc import Callable

import boto3
import pytest

from control_checks.aws import REGION
from control_checks.checks import CHECKS, STATE_BUCKET
from control_checks.model import Status

from .conftest import FakeAws, simulate, summary


def test_every_check_passes_on_a_compliant_account(aws: FakeAws) -> None:
    for name, check in CHECKS.items():
        outcome = check(aws)
        assert outcome.status is Status.PASS, f"{name}: {outcome.detail}"


def _bucket(aws: FakeAws) -> str:
    return STATE_BUCKET.format(account=aws.account_id(), region=REGION)


def _break_iam_user(aws: FakeAws) -> None:
    boto3.client("iam").create_user(UserName="leftover")


def _break_root_mfa(aws: FakeAws) -> None:
    aws.overrides[("iam", "get_account_summary")] = summary(mfa=0)


def _break_root_keys(aws: FakeAws) -> None:
    aws.overrides[("iam", "get_account_summary")] = summary(keys=1)


def _break_apply_deny(aws: FakeAws) -> None:
    aws.overrides[("iam", "simulate_principal_policy")] = simulate("implicitDeny")


def _plan_role_reads_data(aws: FakeAws) -> None:
    # What AWS ReadOnlyAccess gave the plan role before ZPP-116.
    aws.overrides[("iam", "simulate_principal_policy")] = simulate("allowed")


def _plan_role_reads_log_objects(aws: FakeAws) -> None:
    deny = simulate("implicitDeny")

    def fn(ActionNames: list[str], **kw: object) -> dict[str, object]:
        if ActionNames == ["s3:GetObject"]:
            return simulate("allowed")(ActionNames=ActionNames)
        return deny(ActionNames=ActionNames)

    aws.overrides[("iam", "simulate_principal_policy")] = fn


def _break_versioning(aws: FakeAws) -> None:
    boto3.client("s3").put_bucket_versioning(Bucket=_bucket(aws), VersioningConfiguration={"Status": "Suspended"})


def _break_encryption(aws: FakeAws) -> None:
    boto3.client("s3").put_bucket_encryption(
        Bucket=_bucket(aws),
        ServerSideEncryptionConfiguration={"Rules": [{"ApplyServerSideEncryptionByDefault": {"SSEAlgorithm": "AES256"}}]},
    )


def _break_public_block(aws: FakeAws) -> None:
    boto3.client("s3").put_public_access_block(
        Bucket=_bucket(aws),
        PublicAccessBlockConfiguration={
            "BlockPublicAcls": True,
            "IgnorePublicAcls": True,
            "BlockPublicPolicy": False,
            "RestrictPublicBuckets": True,
        },
    )


def _break_ownership(aws: FakeAws) -> None:
    boto3.client("s3").put_bucket_ownership_controls(
        Bucket=_bucket(aws), OwnershipControls={"Rules": [{"ObjectOwnership": "ObjectWriter"}]}
    )


def _break_rotation(aws: FakeAws) -> None:
    kms = boto3.client("kms")
    key = kms.describe_key(KeyId="alias/zen-pharma-ecr")["KeyMetadata"]["KeyId"]
    kms.disable_key_rotation(KeyId=key)


def _break_ecr_mutable(aws: FakeAws) -> None:
    boto3.client("ecr").put_image_tag_mutability(repositoryName="zen-pharma/pharma-ui", imageTagMutability="MUTABLE")


def _break_ecr_scan(aws: FakeAws) -> None:
    boto3.client("ecr").put_image_scanning_configuration(
        repositoryName="zen-pharma/pharma-ui", imageScanningConfiguration={"scanOnPush": False}
    )


def _break_ecr_aes(aws: FakeAws) -> None:
    boto3.client("ecr").create_repository(
        repositoryName="zen-pharma/new-service",
        imageTagMutability="IMMUTABLE",
        imageScanningConfiguration={"scanOnPush": True},
        encryptionConfiguration={"encryptionType": "AES256"},
    )


def _break_trail(aws: FakeAws) -> None:
    boto3.client("cloudtrail").stop_logging(Name="org-trail")


def _break_trail_validation(aws: FakeAws) -> None:
    boto3.client("cloudtrail").update_trail(Name="org-trail", EnableLogFileValidation=False)


def _break_trail_kms(aws: FakeAws) -> None:
    boto3.client("cloudtrail").update_trail(Name="org-trail", KmsKeyId="")


def _unlocked_trail_bucket(aws: FakeAws) -> None:
    s3 = boto3.client("s3")
    s3.create_bucket(Bucket="trail-logs-unlocked")
    boto3.client("cloudtrail").update_trail(Name="org-trail", S3BucketName="trail-logs-unlocked")


def _lock(mode: str, days: int) -> dict[str, object]:
    return {"ObjectLockEnabled": "Enabled", "Rule": {"DefaultRetention": {"Mode": mode, "Days": days}}}


def _governance_lock(aws: FakeAws) -> None:
    boto3.client("s3").put_object_lock_configuration(Bucket="trail-logs", ObjectLockConfiguration=_lock("GOVERNANCE", 365))


def _short_lock(aws: FakeAws) -> None:
    boto3.client("s3").put_object_lock_configuration(Bucket="trail-logs", ObjectLockConfiguration=_lock("COMPLIANCE", 90))


def _break_guardduty(aws: FakeAws) -> None:
    gd = boto3.client("guardduty")
    for d in gd.list_detectors()["DetectorIds"]:
        gd.update_detector(DetectorId=d, Enable=False)


def _break_budget_limit(aws: FakeAws) -> None:
    # moto has no update_budget: recreate the budget with a 300 USD limit and its 3 alerts.
    b = boto3.client("budgets")
    account = aws.account_id()
    notes = b.describe_notifications_for_budget(AccountId=account, BudgetName="zpp-monthly")["Notifications"]
    b.delete_budget(AccountId=account, BudgetName="zpp-monthly")
    b.create_budget(
        AccountId=account,
        Budget={
            "BudgetName": "zpp-monthly",
            "BudgetLimit": {"Amount": "300", "Unit": "USD"},
            "TimeUnit": "MONTHLY",
            "BudgetType": "COST",
        },
        NotificationsWithSubscribers=[
            {"Notification": n, "Subscribers": [{"SubscriptionType": "EMAIL", "Address": "alerts" + "@" + "example.invalid"}]}
            for n in notes
        ],
    )


def _break_budget_missing(aws: FakeAws) -> None:
    boto3.client("budgets").delete_budget(AccountId=aws.account_id(), BudgetName="zpp-monthly")


def _break_budget_alerts(aws: FakeAws) -> None:
    b = boto3.client("budgets")
    n = b.describe_notifications_for_budget(AccountId=aws.account_id(), BudgetName="zpp-monthly")["Notifications"]
    b.delete_notification(AccountId=aws.account_id(), BudgetName="zpp-monthly", Notification=n[0])


def _break_readonly_set(aws: FakeAws) -> None:
    sso = boto3.client("sso-admin")
    inst = sso.list_instances()["Instances"][0]["InstanceArn"]
    for ps in sso.list_permission_sets(InstanceArn=inst)["PermissionSets"]:
        if sso.describe_permission_set(InstanceArn=inst, PermissionSetArn=ps)["PermissionSet"]["Name"] == "ZppReadOnly":
            sso.delete_permission_set(InstanceArn=inst, PermissionSetArn=ps)


BROKEN: list[tuple[str, Callable[[FakeAws], None], str]] = [
    ("iam_no_users", _break_iam_user, "1 IAM user(s) exist"),
    ("root_mfa", _break_root_mfa, "root user has no MFA"),
    ("root_no_keys", _break_root_keys, "root user has access keys"),
    ("apply_role_denies", _break_apply_deny, "is not explicitly denied: iam:CreateUser"),
    ("plan_role_no_data_reads", _plan_role_reads_data, "can read data: logs:GetLogEvents"),
    ("plan_role_no_data_reads", _plan_role_reads_log_objects, "can read data: s3:GetObject"),
    ("state_bucket", _break_versioning, "versioning not enabled"),
    ("state_bucket", _break_encryption, "default encryption is not KMS"),
    ("state_bucket", _break_public_block, "public access block not complete"),
    ("state_bucket", _break_ownership, "ACLs not disabled"),
    ("kms_rotation", _break_rotation, "key rotation off for alias/zen-pharma-ecr"),
    ("ecr_repositories", _break_ecr_mutable, "zen-pharma/pharma-ui (tags mutable)"),
    ("ecr_repositories", _break_ecr_scan, "zen-pharma/pharma-ui (no scan on push)"),
    ("ecr_repositories", _break_ecr_aes, "zen-pharma/new-service (not KMS-encrypted)"),
    ("cloudtrail_trail", _break_trail, "no multi-region trail logging"),
    ("cloudtrail_trail", _break_trail_validation, "log file validation off"),
    ("cloudtrail_trail", _break_trail_kms, "logs not KMS-encrypted"),
    ("cloudtrail_trail", _unlocked_trail_bucket, "log bucket has no Object Lock"),
    ("cloudtrail_trail", _governance_lock, "lock is GOVERNANCE, not COMPLIANCE"),
    ("cloudtrail_trail", _short_lock, "lock is 90 days, want at least 365"),
    ("guardduty", _break_guardduty, "no enabled GuardDuty detector"),
    ("budget", _break_budget_limit, "limit is 300 USD"),
    ("budget", _break_budget_missing, "budget zpp-monthly not found"),
    ("budget", _break_budget_alerts, "has 2 alert(s), want at least 3"),
    ("sso_readonly", _break_readonly_set, "permission set ZppReadOnly not found"),
]


@pytest.mark.parametrize(("name", "breaker", "reason"), BROKEN, ids=[f"{n}-{b.__name__}" for n, b, _ in BROKEN])
def test_a_broken_control_fails_for_its_reason(aws: FakeAws, name: str, breaker: Callable[[FakeAws], None], reason: str) -> None:
    breaker(aws)
    outcome = CHECKS[name](aws)
    assert outcome.status is Status.FAIL
    assert reason in outcome.detail


def test_every_check_has_a_broken_case() -> None:
    assert {n for n, _, _ in BROKEN} == set(CHECKS)
