#!/usr/bin/env bash
# check_strict_plan <apply log> (ZPP-91): the strict-mode run may change
# exactly what the switch needs. Every change line between "Terraform will
# perform the following actions:" and "Plan:" must be one of the lines
# allowed below, in order, and the Plan and Apply lines must agree.
# Allowed: the vpc-cni mode from standard to strict, alone, or together with
# the known RDS parameter group drift (ZPP-95: rds.force_ssl removed and
# re-added with the same value 1, only apply_method differs). Anything else,
# including any create, destroy, replace or data read, is refused.
# Remove the RDS case when ZPP-95 is fixed.
# Prints the reason on failure.

STRICT_PLAN_VPC_CNI='# module.eks.aws_eks_addon.before_nodes["vpc-cni"] will be updated in-place
~ resource "aws_eks_addon" "before_nodes" {
~ configuration_values = jsonencode(
~ {
~ env = {
~ NETWORK_POLICY_ENFORCING_MODE = "standard" -> "strict"'
STRICT_PLAN_RDS_DRIFT='# module.rds.aws_db_parameter_group.this will be updated in-place
~ resource "aws_db_parameter_group" "this" {
- parameter {
- apply_method = "pending-reboot" -> null
- name = "rds.force_ssl" -> null
- value = "1" -> null
+ parameter {
+ apply_method = "immediate"
+ name = "rds.force_ssl"
+ value = "1"'

check_strict_plan() {
  local f=$1 body changes n
  [ -s "$f" ] || { echo "no apply log"; return 1; }
  # Strip the "job <TAB> step <TAB> timestamp " prefix of gh run view --log.
  body=$(sed -E 's/^([^\t]*\t){0,2}[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z ?//' "$f")
  grep -q '^Terraform will perform the following actions:$' <<< "$body" || { echo "no plan actions in the log"; return 1; }
  changes=$(awk '/^Terraform will perform the following actions:$/{f=1; next} /^Plan: /{f=0} f' <<< "$body" \
    | grep -E '^[[:space:]]*([~+<-]|# .* (will be|must be) )' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+/ /g')
  if [ "$changes" = "$STRICT_PLAN_VPC_CNI" ]; then n=1
  elif [ "$changes" = "$STRICT_PLAN_VPC_CNI"$'\n'"$STRICT_PLAN_RDS_DRIFT" ]; then n=2
  else
    echo "plan changes more than the mode (and the known ZPP-95 drift): $(grep -c . <<< "$changes") change line(s); first unexpected: $(diff <(printf '%s\n' "$STRICT_PLAN_VPC_CNI" "$STRICT_PLAN_RDS_DRIFT") <(printf '%s\n' "$changes") | grep -m1 '^>' | cut -c3-)"
    return 1
  fi
  grep -qx "Plan: 0 to add, $n to change, 0 to destroy." <<< "$body" || { echo "Plan line is not 0 to add, $n to change, 0 to destroy"; return 1; }
  grep -qx "Apply complete! Resources: 0 added, $n changed, 0 destroyed." <<< "$body" || { echo "Apply line is not 0 added, $n changed, 0 destroyed"; return 1; }
  echo "$n"
}
