#!/usr/bin/env bash
# check_strict_plan <log> [plan] (ZPP-91): the strict-mode run may change
# exactly what the switch needs. Every change line between "Terraform will
# perform the following actions:" and "Plan:" must be one of the lines
# allowed below, in order, and the Plan and Apply lines must agree.
# Allowed: the vpc-cni mode from standard to strict, and nothing else; any
# other change, create, destroy, replace or data read is refused. (Until
# ZPP-95 it also allowed the rds.force_ssl apply_method drift.)
# With "plan" the log is a plan alone (the review job's, ZPP-94): no Apply
# line is expected. Prints the reason on failure, the number of changes (1)
# on success.

STRICT_PLAN_VPC_CNI='# module.eks.aws_eks_addon.before_nodes["vpc-cni"] will be updated in-place
~ resource "aws_eks_addon" "before_nodes" {
~ configuration_values = jsonencode(
~ {
~ env = {
~ NETWORK_POLICY_ENFORCING_MODE = "standard" -> "strict"'

check_strict_plan() {
  local f=$1 mode=${2:-apply} body changes n
  [ -s "$f" ] || { echo "no $mode log"; return 1; }
  # Strip the "job <TAB> step <TAB> timestamp " prefix of gh run view --log.
  body=$(sed -E 's/^([^\t]*\t){0,2}[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z ?//' "$f")
  grep -q '^Terraform will perform the following actions:$' <<< "$body" || { echo "no plan actions in the log"; return 1; }
  changes=$(awk '/^Terraform will perform the following actions:$/{f=1; next} /^Plan: /{f=0} f' <<< "$body" \
    | grep -E '^[[:space:]]*([~+<-]|# .* (will be|must be) )' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+/ /g')
  if [ "$changes" = "$STRICT_PLAN_VPC_CNI" ]; then n=1
  else
    echo "plan changes more than the mode: $(grep -c . <<< "$changes") change line(s); first unexpected: $(diff <(printf '%s\n' "$STRICT_PLAN_VPC_CNI") <(printf '%s\n' "$changes") | grep -m1 '^>' | cut -c3-)"
    return 1
  fi
  grep -qx "Plan: 0 to add, $n to change, 0 to destroy." <<< "$body" || { echo "Plan line is not 0 to add, $n to change, 0 to destroy"; return 1; }
  if [ "$mode" = apply ]; then
    grep -qx "Apply complete! Resources: 0 added, $n changed, 0 destroyed." <<< "$body" || { echo "Apply line is not 0 added, $n changed, 0 destroyed"; return 1; }
  elif grep -q '^Apply complete!' <<< "$body"; then
    echo "a review plan must not contain an apply"; return 1
  fi
  echo "$n"
}
