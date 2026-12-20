"""A compliant account in moto, plus overrides for the calls moto lacks.

``FakeAws`` keeps the read-only guard of the real wrapper: an override is
used only after ensure_read_only has accepted the operation name.
"""

from __future__ import annotations

import os
from collections.abc import Callable, Iterator
from typing import Any

import boto3
import pytest
from moto import mock_aws

from control_checks.aws import REGION, Aws, ensure_read_only
from control_checks.checks import ECR_KEY_ALIAS, STATE_BUCKET, STATE_KEY_ALIAS

Override = Callable[..., dict[str, Any]]


class FakeAws(Aws):
    def __init__(self) -> None:
        super().__init__(boto3.session.Session(region_name=REGION))
        self.overrides: dict[tuple[str, str], Override] = {}
        self.calls: list[tuple[str, str]] = []

    def call(self, service: str, operation: str, **kwargs: Any) -> dict[str, Any]:
        ensure_read_only(operation)
        self.calls.append((service, operation))
        fn = self.overrides.get((service, operation))
        if fn is not None:
            return fn(**kwargs)
        return super().call(service, operation, **kwargs)


def summary(mfa: int = 1, keys: int = 0) -> Override:
    return lambda **_: {"SummaryMap": {"AccountMFAEnabled": mfa, "AccountAccessKeysPresent": keys}}


def simulate(decision: str = "explicitDeny") -> Override:
    def fn(ActionNames: list[str], **_: Any) -> dict[str, Any]:
        return {"EvaluationResults": [{"EvalActionName": a, "EvalDecision": decision} for a in ActionNames]}

    return fn


@pytest.fixture(autouse=True)
def _aws_env(monkeypatch: pytest.MonkeyPatch) -> None:
    # Fake credentials only: moto never reaches AWS.
    for k, v in {
        "AWS_ACCESS_KEY_ID": "testing",
        "AWS_SECRET_ACCESS_KEY": "testing",
        "AWS_SESSION_TOKEN": "testing",
        "AWS_DEFAULT_REGION": REGION,
    }.items():
        monkeypatch.setenv(k, v)
    monkeypatch.delenv("AWS_PROFILE", raising=False)


@pytest.fixture
def aws() -> Iterator[FakeAws]:
    """An account that passes every check."""
    with mock_aws():
        fake = FakeAws()
        account = fake.account_id()
        s3 = boto3.client("s3", region_name=REGION)
        kms = boto3.client("kms", region_name=REGION)
        bucket = STATE_BUCKET.format(account=account, region=REGION)
        s3.create_bucket(Bucket=bucket)
        s3.put_bucket_versioning(Bucket=bucket, VersioningConfiguration={"Status": "Enabled"})
        state_key = kms.create_key()["KeyMetadata"]["KeyId"]
        kms.enable_key_rotation(KeyId=state_key)
        kms.create_alias(AliasName=STATE_KEY_ALIAS, TargetKeyId=state_key)
        s3.put_bucket_encryption(
            Bucket=bucket,
            ServerSideEncryptionConfiguration={
                "Rules": [{"ApplyServerSideEncryptionByDefault": {"SSEAlgorithm": "aws:kms", "KMSMasterKeyID": state_key}}]
            },
        )
        s3.put_public_access_block(
            Bucket=bucket,
            PublicAccessBlockConfiguration={
                "BlockPublicAcls": True,
                "IgnorePublicAcls": True,
                "BlockPublicPolicy": True,
                "RestrictPublicBuckets": True,
            },
        )
        s3.put_bucket_ownership_controls(Bucket=bucket, OwnershipControls={"Rules": [{"ObjectOwnership": "BucketOwnerEnforced"}]})
        ecr_key = kms.create_key()["KeyMetadata"]["KeyId"]
        kms.enable_key_rotation(KeyId=ecr_key)
        kms.create_alias(AliasName=ECR_KEY_ALIAS, TargetKeyId=ecr_key)
        ecr = boto3.client("ecr", region_name=REGION)
        for name in ("inventory-service", "pharma-ui"):
            ecr.create_repository(
                repositoryName=f"zen-pharma/{name}",
                imageTagMutability="IMMUTABLE",
                imageScanningConfiguration={"scanOnPush": True},
                encryptionConfiguration={"encryptionType": "KMS", "kmsKey": ecr_key},
            )
        ct = boto3.client("cloudtrail", region_name=REGION)
        s3.create_bucket(Bucket="trail-logs", ObjectLockEnabledForBucket=True)
        s3.put_object_lock_configuration(
            Bucket="trail-logs",
            ObjectLockConfiguration={
                "ObjectLockEnabled": "Enabled",
                "Rule": {"DefaultRetention": {"Mode": "COMPLIANCE", "Days": 365}},
            },
        )
        trail_key = kms.create_key()["KeyMetadata"]["Arn"]
        ct.create_trail(
            Name="org-trail",
            S3BucketName="trail-logs",
            IsMultiRegionTrail=True,
            EnableLogFileValidation=True,
            KmsKeyId=trail_key,
        )
        ct.start_logging(Name="org-trail")
        boto3.client("guardduty", region_name=REGION).create_detector(Enable=True)
        budgets = boto3.client("budgets", region_name=REGION)
        budgets.create_budget(
            AccountId=account,
            Budget={
                "BudgetName": "zpp-monthly",
                "BudgetLimit": {"Amount": "30", "Unit": "USD"},
                "TimeUnit": "MONTHLY",
                "BudgetType": "COST",
            },
            NotificationsWithSubscribers=[
                {
                    "Notification": {
                        "NotificationType": "ACTUAL",
                        "ComparisonOperator": "GREATER_THAN",
                        "Threshold": t,
                        "ThresholdType": "ABSOLUTE_VALUE",
                    },
                    "Subscribers": [{"SubscriptionType": "EMAIL", "Address": "alerts" + "@" + "example.invalid"}],
                }
                for t in (15.0, 24.0, 30.0)
            ],
        )
        sso = boto3.client("sso-admin", region_name=REGION)
        inst = sso.list_instances()["Instances"][0]["InstanceArn"]
        sso.create_permission_set(Name="ZppReadOnly", InstanceArn=inst, SessionDuration="PT4H")
        sso.create_permission_set(Name="AdministratorAccess", InstanceArn=inst, SessionDuration="PT4H")
        fake.overrides[("iam", "get_account_summary")] = summary()
        fake.overrides[("iam", "simulate_principal_policy")] = simulate()
        yield fake


@pytest.fixture
def tmp_out(tmp_path: Any) -> Any:
    return tmp_path / "reports"


os.environ.setdefault("AWS_DEFAULT_REGION", REGION)
