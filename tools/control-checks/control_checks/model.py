"""Result types for the evidence collector."""

from __future__ import annotations

from dataclasses import dataclass, field
from enum import StrEnum


class Status(StrEnum):
    PASS = "PASS"  # noqa: S105 (a status word, not a password)
    FAIL = "FAIL"
    ERROR = "ERROR"


@dataclass(frozen=True)
class Outcome:
    """What one check found. ``detail`` is masked before it is reported."""

    status: Status
    detail: str


@dataclass(frozen=True)
class Control:
    """One row of controls.yaml."""

    id: str
    title: str
    check: str
    nist: tuple[str, ...]
    ticket: str
    adr: str = ""
    known_gap: str | None = None  # ticket that will close it, when FAIL is expected


@dataclass(frozen=True)
class Result:
    control: Control
    outcome: Outcome
    notes: tuple[str, ...] = field(default=())

    @property
    def unexpected(self) -> bool:
        """A failure the run must alert on: an ERROR, or a FAIL not listed as a known gap."""
        if self.outcome.status is Status.ERROR:
            return True
        return self.outcome.status is Status.FAIL and self.control.known_gap is None
