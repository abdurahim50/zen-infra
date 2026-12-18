#!/usr/bin/env bash
# Tests for zpp-91/plan.sh check_strict_plan (ZPP-91, ZPP-95). The fixtures
# copy the structure of the Dec 17 strict-mode apply log, with made-up names.
# The check must accept the mode change alone (in an apply log, and in a
# review plan before approval, ZPP-94) and refuse every other change
# for the stated reason, including the rds.force_ssl apply_method drift
# seen on Dec 17 (fixed at the source, ZPP-95). PLAN_NOOP=1 replaces the check with one that accepts
# everything: run-tests.sh asserts this test then fails.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../zpp-91/plan.sh
. "$here/../zpp-91/plan.sh"
if [ "${PLAN_NOOP:-}" = 1 ]; then
  # shellcheck disable=SC2329  # replaces the check called below
  check_strict_plan() { echo 1; return 0; }
fi
T=$(mktemp -d) || exit 2
trap 'rm -rf "$T"' EXIT
fails=0; n=0
pass_case() { local name=$1 want=$2 f=$3 out; n=$((n + 1))
  if out=$(check_strict_plan "$f" "${4:-apply}") && [ "$out" = "$want" ]; then echo "PASS  $name"
  else echo "FAIL  $name: rejected or wrong count ($out)"; fails=$((fails + 1)); fi; }
fail_case() { local name=$1 why=$2 f=$3 out; n=$((n + 1))
  if out=$(check_strict_plan "$f" "${4:-apply}"); then echo "FAIL  $name: accepted"; fails=$((fails + 1))
  elif [[ $out != *"$why"* ]]; then echo "FAIL  $name: wrong reason ($out)"; fails=$((fails + 1))
  else echo "PASS  $name (rejected: $why)"; fi; }

VPC='  # module.eks.aws_eks_addon.before_nodes["vpc-cni"] will be updated in-place
  ~ resource "aws_eks_addon" "before_nodes" {
      ~ configuration_values        = jsonencode(
          ~ {
              ~ env                 = {
                  ~ NETWORK_POLICY_ENFORCING_MODE = "standard" -> "strict"
                }
                # (1 unchanged attribute hidden)
            }
        )
        id                          = "example-cluster:vpc-cni"
        # (11 unchanged attributes hidden)
    }
'
RDS='  # module.rds.aws_db_parameter_group.this will be updated in-place
  ~ resource "aws_db_parameter_group" "this" {
        id           = "example-postgres18-0000"
        # (7 unchanged attributes hidden)

      - parameter {
          - apply_method = "pending-reboot" -> null
          - name         = "rds.force_ssl" -> null
          - value        = "1" -> null
        }
      + parameter {
          + apply_method = "immediate"
          + name         = "rds.force_ssl"
          + value        = "1"
        }
    }
'
# log <file> <actions> <plan n> <apply n>
log() { printf 'Terraform used the selected providers.\n\nTerraform will perform the following actions:\n\n%s\nPlan: 0 to add, %s to change, 0 to destroy.\nmodule.eks: Modifying...\n\nApply complete! Resources: 0 added, %s changed, 0 destroyed.\n' "$2" "$3" "$4" > "$T/$1"; }

echo "== accepted"
log one "$VPC" 1 1; pass_case "the mode change alone" 1 "$T/one"
awk '{print "apply (envs/dev)\tUNKNOWN STEP\t2026-12-17T22:55:01.1234567Z " $0}' "$T/one" > "$T/gh"
pass_case "the same, as gh run view --log prints it (job, step, timestamp)" 1 "$T/gh"
sed 's/^/2026-12-17T22:55:01.1234567Z /' "$T/one" > "$T/rest"
pass_case "the same, as the REST job log prints it (timestamp)" 1 "$T/rest"
grep -v '^Apply complete!' "$T/one" > "$T/review"
pass_case "the review job's plan alone, before approval (plan mode, ZPP-94)" 1 "$T/review" plan

echo "== refused"
log two "$VPC$RDS" 2 2; fail_case "the rds.force_ssl apply_method drift (fixed at the source, ZPP-95)" "first unexpected: # module.rds.aws_db_parameter_group.this will be updated in-place" "$T/two"
log value "$VPC${RDS//\"1\"/\"0\"}" 2 2; fail_case "force_ssl value changes" "first unexpected: # module.rds.aws_db_parameter_group.this will be updated in-place" "$T/value"
log back "${VPC//\"standard\" -> \"strict\"/\"strict\" -> \"standard\"}" 1 1; fail_case "mode goes the other way" "first unexpected: ~ NETWORK_POLICY_ENFORCING_MODE = \"strict\" -> \"standard\"" "$T/back"
log rdsonly "$RDS" 1 1; fail_case "the drift alone, without the mode change" "plan changes more than the mode" "$T/rdsonly"
X='  # module.eks.aws_eks_node_group.this will be updated in-place
  ~ resource "aws_eks_node_group" "this" {
      ~ desired_size = 2 -> 3
    }
'
log extra "$VPC$X" 2 2; fail_case "a third resource changes" "first unexpected: # module.eks.aws_eks_node_group.this will be updated in-place" "$T/extra"
C='  # module.x.aws_security_group_rule.new will be created
  + resource "aws_security_group_rule" "new" {
      + description = "example"
    }
'
log create "$VPC$C" 1 1; fail_case "a resource is created" "first unexpected: # module.x.aws_security_group_rule.new will be created" "$T/create"
D='  # module.rds.aws_db_instance.this will be destroyed
  - resource "aws_db_instance" "this" {
      - id = "example" -> null
    }
'
log destroy "$VPC$D" 1 1; fail_case "a resource is destroyed" "first unexpected: # module.rds.aws_db_instance.this will be destroyed" "$T/destroy"
R='  # module.eks.aws_eks_cluster.this must be replaced
-/+ resource "aws_eks_cluster" "this" {
      ~ id = "example" -> (known after apply)
    }
'
log replace "$VPC$R" 1 1; fail_case "a resource is replaced" "first unexpected: # module.eks.aws_eks_cluster.this must be replaced" "$T/replace"
log plann "$VPC" 2 1; fail_case "Plan line disagrees with the changes" "Plan line is not 0 to add, 1 to change" "$T/plann"
log applyn "$VPC" 1 0; fail_case "Apply line disagrees (the apply did not complete as planned)" "Apply line is not 0 added, 1 changed" "$T/applyn"
printf 'Error: creating something\n' > "$T/noactions"; fail_case "no plan in the log (the job failed early)" "no plan actions in the log" "$T/noactions"
: > "$T/empty"; fail_case "empty log" "no apply log" "$T/empty"
log rplan "$VPC$X" 2 2; grep -v '^Apply complete!' "$T/rplan" > "$T/rplan2"
fail_case "review plan with a third resource (plan mode)" "first unexpected: # module.eks.aws_eks_node_group.this will be updated in-place" "$T/rplan2" plan
fail_case "review log that already holds an apply (plan mode)" "a review plan must not contain an apply" "$T/one" plan

echo
[ "$fails" -eq 0 ] && { echo "test-plan: all $n passed"; exit 0; }
echo "test-plan: $fails of $n failed"; exit 1
