"""Masking for anything the collector writes (ZPP-42).

Reports are uploaded as workflow artifacts of a public repository, so no
account ID, ARN, AWS resource ID, address or email may appear in them.
``assert_clean`` is the last gate before a report is written.
"""

from __future__ import annotations

import re

_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    # Order matters: longer shapes first, so a UUID or ARN is not cut up by
    # the 12-digit account pattern.
    (re.compile(r"arn:aws[a-z-]*:[^\s\"',)]+"), "<arn>"),
    (re.compile(r"\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b"), "<uuid>"),
    (re.compile(r"\b(?:ssoins|d)-[0-9a-f]{10,}\b"), "<sso-id>"),
    (re.compile(r"\b(?:vpc|subnet|sg|eni|i|nat|eipalloc|vpce|igw|rtb|key)-[0-9a-f]{8,17}\b"), "<resource-id>"),
    (re.compile(r"\b\d{12}\b"), "<account>"),
    (re.compile(r"\b(?:\d{1,3}\.){3}\d{1,3}(?:/\d{1,2})?\b"), "<ip>"),
    (re.compile(r"[\w.+-]+@[\w-]+\.[\w.-]+"), "<email>"),
)

# What assert_clean refuses even after masking.
_LEAKS = re.compile(r"\b\d{12}\b|arn:aws|\b(?:\d{1,3}\.){3}\d{1,3}\b|[\w.+-]+@[\w-]+\.[\w.-]+|\b(?:ssoins|d)-[0-9a-f]{10,}\b")


def mask(text: str) -> str:
    for pattern, replacement in _PATTERNS:
        text = pattern.sub(replacement, text)
    return text


class LeakError(RuntimeError):
    """Raised when text about to be written still holds an identifier."""


def assert_clean(text: str) -> None:
    found = _LEAKS.search(text)
    if found:
        raise LeakError("report would leak an identifier; refusing to write it")
