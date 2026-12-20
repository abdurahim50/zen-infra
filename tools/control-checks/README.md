# Security evidence collector (ZPP-42)

Read-only checks of the AWS account against the control matrix. Each control
in `controls.yaml` names its check (`control_checks/checks.py`), the NIST SP
800-53 Rev. 5 controls it supports (mapped, not certified), its ADR and its
ticket. `docs/compliance/control-matrix.md` is generated from that file.

## Guarantees, each proven by a test

- **Read-only.** Every AWS call goes through `control_checks/aws.py`, which refuses
  any operation that is not `get_`, `list_`, `describe_` or `simulate_`. A test
  also reads the checks' source and fails on any other operation name.
- **No identifiers in reports.** Details are masked (account IDs, ARNs,
  resource IDs, addresses, emails), and a report that still holds one is
  refused. Reports may be uploaded from a public repository.
- **A broken control shows FAIL.** For every check, at least one test breaks
  its control on purpose (moto, or stubs where moto has no support) and
  expects FAIL with that check's reason.
- **Known gaps.** A control with `known_gap: <ticket>` still reports FAIL;
  the run fails (exit 1) only on a FAIL that is not a known gap, or on an
  ERROR. A known gap that starts passing is flagged so it can be removed.

## Run it

```bash
cd tools/control-checks
python3 -m venv .venv
.venv/bin/pip install --require-hashes --no-deps -r requirements.txt
AWS_PROFILE=<a profile with the read permissions> .venv/bin/python -m control_checks.collector --out reports
```

Writes `reports/evidence-<date>.json` and `.md`. Exit code: 0 (no
unexpected result), 1 (an unexpected FAIL or an ERROR), 2 (`controls.yaml`
is wrong).

## Develop

```bash
.venv/bin/pip install --require-hashes --no-deps -r requirements-dev.txt
.venv/bin/ruff check . && .venv/bin/ruff format --check . && .venv/bin/mypy && .venv/bin/python -m pytest
.venv/bin/python -m control_checks.matrix > ../../docs/compliance/control-matrix.md   # after editing controls.yaml
```

Pinned dependencies: edit `requirements.in` or `requirements-dev.in`, then
regenerate the `.txt` files with `pip-compile --generate-hashes --allow-unsafe --strip-extras`.
