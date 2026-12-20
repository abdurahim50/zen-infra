"""The collector: read-only guard, masking, exit codes, controls file,
generated matrix (ZPP-42)."""

from __future__ import annotations

import ast
import json
from pathlib import Path
from typing import Any

import boto3
import pytest

from control_checks import collector, matrix
from control_checks.aws import READ_PREFIXES, NotReadOnlyError, ensure_read_only
from control_checks.collector import CONTROLS_FILE, ControlsError, load_controls, main, run
from control_checks.mask import LeakError, assert_clean, mask
from control_checks.model import Status

from .conftest import FakeAws

ROOT = Path(__file__).resolve().parents[3]
CHECKS_SRC = Path(collector.__file__).resolve().parent / "checks.py"
ACCOUNT = str(10**11 + 7)  # a 12-digit number, built so no literal account ID sits in the repository
# Addresses and emails are built at run time too, so the repository holds none.
IP_PRIVATE = ".".join(["10", "1", "2", "3"])
IP_DOC = ".".join(["192", "0", "2", "10"])
EMAIL = "someone" + "@" + "example.com"
EMAIL2 = "a" + "@" + "b.example"


# ---------- read-only guard ----------


@pytest.mark.parametrize("op", ["put_object", "create_user", "delete_bucket", "update_budget", "tag_resource", "start_logging"])
def test_guard_refuses_writes(op: str) -> None:
    with pytest.raises(NotReadOnlyError):
        ensure_read_only(op)


@pytest.mark.parametrize("op", ["get_bucket_versioning", "list_users", "describe_trails", "simulate_principal_policy"])
def test_guard_allows_reads(op: str) -> None:
    ensure_read_only(op)


def test_a_write_is_refused_before_any_client_call(aws: FakeAws) -> None:
    with pytest.raises(NotReadOnlyError):
        aws.call("s3", "put_object", Bucket="x", Key="y", Body=b"")
    assert ("s3", "put_object") not in aws.calls


def test_checks_name_only_read_operations() -> None:
    """Every operation name the checks pass to call/paginate is a read."""
    tree = ast.parse(CHECKS_SRC.read_text())
    ops = []
    for node in ast.walk(tree):
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr in ("call", "paginate"):
            ops.append(node.args[1])
    assert ops, "no AWS calls found in checks.py"
    for arg in ops:
        assert isinstance(arg, ast.Constant) and isinstance(arg.value, str), "operation must be a literal"
        assert arg.value.startswith(READ_PREFIXES), arg.value


def test_checks_do_not_reach_boto3_directly() -> None:
    src = CHECKS_SRC.read_text()
    assert "boto3" not in src and ".client(" not in src


# ---------- masking ----------


def test_mask_removes_identifiers() -> None:
    text = (
        f"account {ACCOUNT} arn:aws:iam::{ACCOUNT}:role/x {IP_PRIVATE} {EMAIL} "
        "vpc-0abc12345def67890 ssoins-0123456789abcdef 0a1b2c3d-1111-2222-3333-aaaabbbbcccc"
    )
    out = mask(text)
    assert ACCOUNT not in out and "arn:aws" not in out and IP_PRIVATE not in out and "@" not in out
    assert "vpc-0abc" not in out and "ssoins-" not in out and "0a1b2c3d-" not in out
    assert_clean(out)


@pytest.mark.parametrize("leak", [ACCOUNT, f"arn:aws:s3:::b-{ACCOUNT}", IP_DOC, EMAIL2, "d-1234567890ab"])
def test_assert_clean_refuses_a_leak(leak: str) -> None:
    with pytest.raises(LeakError):
        assert_clean(f"detail {leak} end")


def test_a_detail_with_an_identifier_is_masked_in_the_report(aws: FakeAws, tmp_out: Path, monkeypatch: Any) -> None:
    from control_checks import checks
    from control_checks.model import Outcome

    monkeypatch.setitem(
        checks.CHECKS, "iam_no_users", lambda _aws: Outcome(Status.FAIL, f"user arn:aws:iam::{ACCOUNT}:user/x in {ACCOUNT}")
    )
    controls = load_controls()
    results = run(aws, controls)
    jp, mp = collector.write_reports(results, tmp_out, collector.datetime.now(collector.UTC))
    for p in (jp, mp):
        text = p.read_text()
        assert ACCOUNT not in text and "arn:aws" not in text


def test_the_real_account_id_never_reaches_a_report(aws: FakeAws, tmp_out: Path) -> None:
    rc = main(["--out", str(tmp_out)], aws=aws)
    assert rc == 0
    account = aws.account_id()
    for p in tmp_out.iterdir():
        assert account not in p.read_text()


# ---------- exit codes and known gaps ----------


@pytest.fixture
def gap_controls(tmp_path: Path) -> Path:
    """controls.yaml with DET-01 marked as a known gap.

    No control is a known gap since ZPP-111; this copy keeps the known-gap
    behaviour tested.
    """
    text = CONTROLS_FILE.read_text()
    marked = text.replace("ticket: ZPP-111\n", "ticket: ZPP-111\n    known_gap: ZPP-9\n", 1)
    assert marked != text
    path = tmp_path / "controls.yaml"
    path.write_text(marked)
    return path


def test_compliant_account_exits_0_with_no_notes(aws: FakeAws, tmp_out: Path) -> None:
    assert main(["--out", str(tmp_out)], aws=aws) == 0
    report = json.loads(next(tmp_out.glob("*.json")).read_text())
    assert report["summary"]["pass"] == report["summary"]["total"]
    assert all(not r["notes"] for r in report["results"])


def test_a_passing_known_gap_is_flagged(aws: FakeAws, tmp_out: Path, gap_controls: Path) -> None:
    assert main(["--out", str(tmp_out), "--controls", str(gap_controls)], aws=aws) == 0
    report = json.loads(next(tmp_out.glob("*.json")).read_text())
    det = next(r for r in report["results"] if r["id"] == "DET-01")
    assert det["status"] == "PASS" and "remove known_gap" in det["notes"][0]


def test_a_known_gap_failing_does_not_fail_the_run(aws: FakeAws, tmp_out: Path, gap_controls: Path) -> None:
    gd = boto3.client("guardduty")
    for d in gd.list_detectors()["DetectorIds"]:
        gd.delete_detector(DetectorId=d)
    assert main(["--out", str(tmp_out), "--controls", str(gap_controls)], aws=aws) == 0
    report = json.loads(next(tmp_out.glob("*.json")).read_text())
    det = next(r for r in report["results"] if r["id"] == "DET-01")
    assert det["status"] == "FAIL" and det["known_gap"] == "ZPP-9" and det["unexpected"] is False
    assert "known gap, ZPP-9" in next(tmp_out.glob("*.md")).read_text()


def test_guardduty_off_fails_the_run_since_zpp_111(aws: FakeAws, tmp_out: Path) -> None:
    # DET-01 is no longer a known gap: a missing detector must fail the run.
    gd = boto3.client("guardduty")
    for d in gd.list_detectors()["DetectorIds"]:
        gd.delete_detector(DetectorId=d)
    assert main(["--out", str(tmp_out)], aws=aws) == 1
    report = json.loads(next(tmp_out.glob("*.json")).read_text())
    det = next(r for r in report["results"] if r["id"] == "DET-01")
    assert det["status"] == "FAIL" and det["known_gap"] is None and det["unexpected"] is True


def test_an_unexpected_fail_fails_the_run(aws: FakeAws, tmp_out: Path) -> None:
    boto3.client("iam").create_user(UserName="leftover")
    assert main(["--out", str(tmp_out)], aws=aws) == 1
    report = json.loads(next(tmp_out.glob("*.json")).read_text())
    assert report["summary"]["unexpected"] == 1


def test_an_api_error_is_reported_as_error_and_fails_the_run(aws: FakeAws, tmp_out: Path) -> None:
    def denied(**_: Any) -> Any:
        raise PermissionError("AccessDenied")

    aws.overrides[("iam", "get_account_summary")] = denied
    assert main(["--out", str(tmp_out)], aws=aws) == 1
    report = json.loads(next(tmp_out.glob("*.json")).read_text())
    errs = [r for r in report["results"] if r["status"] == "ERROR"]
    assert {r["id"] for r in errs} == {"IAM-02", "IAM-03"}
    assert all(r["unexpected"] for r in errs)


# ---------- controls.yaml ----------


def _controls(tmp_path: Path, body: str) -> Path:
    p = tmp_path / "controls.yaml"
    p.write_text(body)
    return p


@pytest.mark.parametrize(
    ("body", "msg"),
    [
        ("controls: []\n", "no controls"),
        ("controls:\n  - {id: A, title: t, check: nope, nist: [AC-2], ticket: Z}\n", "unknown check"),
        ("controls:\n  - {id: A, title: t, check: guardduty, nist: [], ticket: Z}\n", "no NIST"),
        ("controls:\n  - {id: A, title: t, check: guardduty, ticket: Z}\n", "missing nist"),
        (
            "controls:\n  - {id: A, title: t, check: guardduty, nist: [SI-4], ticket: Z}\n"
            "  - {id: A, title: u, check: budget, nist: [SA-2], ticket: Z}\n",
            "duplicate",
        ),
    ],
)
def test_bad_controls_are_refused(tmp_path: Path, body: str, msg: str) -> None:
    with pytest.raises(ControlsError, match=msg):
        load_controls(_controls(tmp_path, body))


def test_bad_controls_exit_2(tmp_path: Path) -> None:
    assert main(["--controls", str(_controls(tmp_path, "controls: []\n")), "--out", str(tmp_path)]) == 2


def test_every_check_is_mapped_in_controls_yaml() -> None:
    from control_checks.checks import CHECKS

    assert {c.check for c in load_controls()} == set(CHECKS)


# ---------- generated matrix ----------


def test_committed_matrix_matches_controls_yaml() -> None:
    committed = ROOT / "docs" / "compliance" / "control-matrix.md"
    assert committed.read_text() == matrix.render(load_controls())


def test_matrix_check_detects_drift(tmp_path: Path) -> None:
    stale = tmp_path / "m.md"
    stale.write_text(matrix.render(load_controls()).replace("IAM-01", "IAM-99"))
    assert matrix.main(["--check", str(stale)]) == 1
    stale.write_text(matrix.render(load_controls()))
    assert matrix.main(["--check", str(stale)]) == 0
