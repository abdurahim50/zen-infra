"""Generate docs/compliance/control-matrix.md from controls.yaml (ZPP-42).

python -m control_checks.matrix            # print the matrix
python -m control_checks.matrix --check F  # exit 1 if file F is not up to date
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

from .collector import CONTROLS_FILE, load_controls
from .model import Control

HEADER = """# Control matrix

Generated from `tools/control-checks/controls.yaml` by `python -m control_checks.matrix`;
do not edit by hand (CI fails when this file and the YAML disagree). Each row
is checked automatically by the evidence collector (ZPP-42), read-only.
NIST SP 800-53 Rev. 5 mappings show which controls each check supports; they
are not a certification. A known gap is an expected FAIL with the ticket that
will close it.

| Control | What is checked | NIST SP 800-53 | ADR | Ticket | Known gap |
|---|---|---|---|---|---|
"""


def render(controls: list[Control]) -> str:
    rows = [
        f"| {c.id} | {c.title} | {', '.join(c.nist)} | {c.adr or '-'} | {c.ticket} | {c.known_gap or '-'} |" for c in controls
    ]
    return HEADER + "\n".join(rows) + "\n"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", type=Path, help="compare with this file instead of printing")
    parser.add_argument("--controls", type=Path, default=CONTROLS_FILE)
    args = parser.parse_args(argv)
    text = render(load_controls(args.controls))
    if args.check is None:
        sys.stdout.write(text)
        return 0
    if args.check.read_text() != text:
        print(f"{args.check} is out of date: regenerate with python -m control_checks.matrix", file=sys.stderr)
        return 1
    print(f"{args.check} matches controls.yaml")
    return 0


if __name__ == "__main__":
    sys.exit(main())
