"""Run the checks in controls.yaml and write a dated, masked report (ZPP-42).

    python -m control_checks.collector --out reports/

Writes evidence-<UTC date>.json and .md. Exit code 0 when every FAIL is a
listed known gap and nothing errored; 1 otherwise (an unexpected FAIL or an
ERROR); 2 when the controls file itself is wrong.
"""

from __future__ import annotations

import argparse
import json
import sys
from collections.abc import Mapping
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

import yaml

from .aws import Aws
from .checks import CHECKS
from .mask import assert_clean, mask
from .model import Control, Outcome, Result, Status

CONTROLS_FILE = Path(__file__).resolve().parent.parent / "controls.yaml"


class ControlsError(ValueError):
    """controls.yaml is malformed or names a check that does not exist."""


def load_controls(path: Path = CONTROLS_FILE) -> list[Control]:
    data = yaml.safe_load(path.read_text())
    rows = data.get("controls") if isinstance(data, Mapping) else None
    if not isinstance(rows, list) or not rows:
        raise ControlsError("controls.yaml has no controls list")
    controls, seen = [], set()
    for row in rows:
        missing = {"id", "title", "check", "nist", "ticket"} - set(row)
        if missing:
            raise ControlsError(f"{row.get('id', '?')}: missing {', '.join(sorted(missing))}")
        if row["id"] in seen:
            raise ControlsError(f"{row['id']}: duplicate id")
        if row["check"] not in CHECKS:
            raise ControlsError(f"{row['id']}: unknown check {row['check']}")
        if not row["nist"]:
            raise ControlsError(f"{row['id']}: no NIST control mapped")
        seen.add(row["id"])
        controls.append(
            Control(
                id=row["id"],
                title=row["title"],
                check=row["check"],
                nist=tuple(row["nist"]),
                ticket=str(row["ticket"]),
                adr=str(row.get("adr", "")),
                known_gap=row.get("known_gap"),
            )
        )
    return controls


def run(aws: Aws, controls: list[Control]) -> list[Result]:
    results = []
    for c in controls:
        try:
            outcome = CHECKS[c.check](aws)
        except Exception as exc:  # report, never crash: one broken check must not hide the rest
            outcome = Outcome(Status.ERROR, f"{type(exc).__name__}: {exc}")
        notes: tuple[str, ...] = ()
        if c.known_gap and outcome.status is Status.PASS:
            notes = (f"listed as a known gap ({c.known_gap}) but now passes: remove known_gap",)
        results.append(Result(c, Outcome(outcome.status, mask(outcome.detail)), notes))
    return results


def to_json(results: list[Result], when: datetime) -> str:
    doc: dict[str, Any] = {
        "generated_at": when.isoformat(timespec="seconds"),
        "region": "us-east-1",
        "summary": summary(results),
        "results": [
            {
                "id": r.control.id,
                "title": r.control.title,
                "status": r.outcome.status.value,
                "known_gap": r.control.known_gap,
                "unexpected": r.unexpected,
                "detail": r.outcome.detail,
                "nist": list(r.control.nist),
                "adr": r.control.adr,
                "ticket": r.control.ticket,
                "notes": list(r.notes),
            }
            for r in results
        ],
    }
    return json.dumps(doc, indent=2) + "\n"


def summary(results: list[Result]) -> dict[str, int]:
    return {
        "total": len(results),
        "pass": sum(r.outcome.status is Status.PASS for r in results),
        "fail": sum(r.outcome.status is Status.FAIL for r in results),
        "error": sum(r.outcome.status is Status.ERROR for r in results),
        "known_gaps_failing": sum(r.outcome.status is Status.FAIL and r.control.known_gap is not None for r in results),
        "unexpected": sum(r.unexpected for r in results),
    }


def to_markdown(results: list[Result], when: datetime) -> str:
    s = summary(results)
    lines = [
        f"# Security evidence report ({when.date().isoformat()})",
        "",
        f"Generated {when.isoformat(timespec='seconds')} by `tools/control-checks` (ZPP-42), read-only. "
        f"{s['pass']} pass, {s['fail']} fail ({s['known_gaps_failing']} known gaps), {s['error']} error. "
        f"Unexpected: {s['unexpected']}.",
        "",
        "| Control | Status | Detail | NIST SP 800-53 | ADR | Ticket |",
        "|---|---|---|---|---|---|",
    ]
    for r in results:
        status = r.outcome.status.value
        if r.control.known_gap and r.outcome.status is Status.FAIL:
            status += f" (known gap, {r.control.known_gap})"
        detail = r.outcome.detail.replace("|", "\\|")
        if r.notes:
            detail += " **Note:** " + " ".join(r.notes)
        lines.append(
            f"| {r.control.id} {r.control.title} | {status} | {detail} | {', '.join(r.control.nist)} | "
            f"{r.control.adr or '-'} | {r.control.ticket} |"
        )
    return "\n".join(lines) + "\n"


def write_reports(results: list[Result], out: Path, when: datetime) -> tuple[Path, Path]:
    js, md = to_json(results, when), to_markdown(results, when)
    assert_clean(js)
    assert_clean(md)
    out.mkdir(parents=True, exist_ok=True)
    stem = f"evidence-{when.date().isoformat()}"
    jp, mp = out / f"{stem}.json", out / f"{stem}.md"
    jp.write_text(js)
    mp.write_text(md)
    return jp, mp


def main(argv: list[str] | None = None, aws: Aws | None = None) -> int:
    parser = argparse.ArgumentParser(description="Collect read-only security evidence (ZPP-42).")
    parser.add_argument("--out", type=Path, default=Path("reports"))
    parser.add_argument("--controls", type=Path, default=CONTROLS_FILE)
    args = parser.parse_args(argv)
    try:
        controls = load_controls(args.controls)
    except ControlsError as exc:
        print(f"controls.yaml: {exc}", file=sys.stderr)
        return 2
    results = run(aws or Aws(), controls)
    when = datetime.now(UTC)
    jp, mp = write_reports(results, args.out, when)
    for r in results:
        flag = "  <-- unexpected" if r.unexpected else ""
        gap = f" (known gap, {r.control.known_gap})" if r.control.known_gap and r.outcome.status is Status.FAIL else ""
        print(f"{r.outcome.status.value:5}  {r.control.id:8} {r.outcome.detail}{gap}{flag}")
        for n in r.notes:
            print(f"       note: {n}")
    s = summary(results)
    print(f"{s['pass']}/{s['total']} pass; {s['unexpected']} unexpected. Reports: {jp.name}, {mp.name}")
    return 1 if s["unexpected"] else 0


if __name__ == "__main__":
    sys.exit(main())
