# Control matrix

Generated from `tools/control-checks/controls.yaml` by `python -m control_checks.matrix`;
do not edit by hand (CI fails when this file and the YAML disagree). Each row
is checked automatically by the evidence collector (ZPP-42), read-only.
NIST SP 800-53 Rev. 5 mappings show which controls each check supports; they
are not a certification. A known gap is an expected FAIL with the ticket that
will close it.

| Control | What is checked | NIST SP 800-53 | ADR | Ticket | Known gap |
|---|---|---|---|---|---|
| IAM-01 | No IAM users; people sign in only through IAM Identity Center | AC-2, IA-2 | - | ZPP-110 | - |
| IAM-02 | Root user has MFA | IA-2(1) | - | ZPP-14 | - |
| IAM-03 | Root user has no access keys | AC-6(5), IA-5 | - | ZPP-14 | - |
| IAM-04 | The pipeline's apply role is explicitly denied creating long-lived credentials | AC-6, AC-2 | ADR-002 | ZPP-25 | - |
| IAM-05 | A read-only permission set exists for checks, with 4-hour sessions | AC-6, AC-12 | - | ZPP-82 | - |
| IAM-06 | The pipeline's plan role reads resource settings only, never data | AC-6, AC-3 | ADR-002 | ZPP-116 | - |
| DATA-01 | Terraform state bucket is versioned, KMS-encrypted, private and ACL-free | SC-28, CP-9, AC-3 | - | ZPP-19 | - |
| DATA-02 | State and ECR KMS keys rotate automatically | SC-12 | ADR-003 | ZPP-19, ZPP-27 | - |
| SUP-01 | Application ECR repositories use immutable tags, scan on push and KMS | CM-14, SI-7, RA-5 | ADR-003 | ZPP-27 | - |
| LOG-01 | A multi-region CloudTrail trail is logging, with log file validation, KMS encryption and Object Lock in compliance mode for at least 365 days | AU-2, AU-9, AU-11, AU-12 | - | ZPP-14, ZPP-112 | - |
| DET-01 | GuardDuty is enabled | SI-4 | - | ZPP-111 | - |
| GOV-01 | The monthly budget exists, at most 30 USD, with its 3 alerts | SA-2 | ADR-000 | ZPP-14 | - |
