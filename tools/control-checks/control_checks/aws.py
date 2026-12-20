"""Read-only access to AWS for the evidence collector (ZPP-42).

Every call goes through ``Aws.call`` or ``Aws.paginate``, which refuse any
operation that is not a read: the collector must never change the account it
reports on, whatever identity runs it. The guard is enforced in code, not
only by the IAM role (defence in depth), and tests prove it refuses writes.
"""

from __future__ import annotations

from collections.abc import Iterator
from typing import Any

import boto3

# Operation name prefixes (boto3 snake_case) that only read.
READ_PREFIXES = ("get_", "list_", "describe_", "simulate_")

REGION = "us-east-1"


class NotReadOnlyError(RuntimeError):
    """Raised when a check tries an operation that could change the account."""


def ensure_read_only(operation: str) -> None:
    if not operation.startswith(READ_PREFIXES):
        raise NotReadOnlyError(f"refused non-read operation: {operation}")


class Aws:
    """Thin read-only wrapper over boto3 clients, one per service."""

    def __init__(self, session: boto3.session.Session | None = None, region: str = REGION) -> None:
        self._session = session or boto3.session.Session(region_name=region)
        self.region = region
        self._clients: dict[str, Any] = {}

    def client(self, service: str) -> Any:
        if service not in self._clients:
            self._clients[service] = self._session.client(service, region_name=self.region)
        return self._clients[service]

    def call(self, service: str, operation: str, **kwargs: Any) -> dict[str, Any]:
        ensure_read_only(operation)
        result: dict[str, Any] = getattr(self.client(service), operation)(**kwargs)
        return result

    def paginate(self, service: str, operation: str, key: str, **kwargs: Any) -> Iterator[Any]:
        ensure_read_only(operation)
        paginator = self.client(service).get_paginator(operation)
        for page in paginator.paginate(**kwargs):
            yield from page.get(key, [])

    def account_id(self) -> str:
        return str(self.call("sts", "get_caller_identity")["Account"])
