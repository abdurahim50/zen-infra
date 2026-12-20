#!/usr/bin/env bash
# S9: destroy envs/dev and prove nothing is left. Safe to run from any state
# (it is also the stop-rule exit). The shared stack (ECR) is not destroyed.
# ZPP-41: Kyverno and its guard go with the cluster (nothing to remove in
# it first); the ECR interface endpoints and Kyverno's role are checked gone.
# No deploy key is used since ZPP-99: the App's repository Secret lives only
# in the cluster and goes with it; the check at the end proves zen-gitops
# still has no deploy key.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
D="$INFRA/envs/dev"
terraform -chdir="$D" init -input=false -backend-config=backend.hcl > "$EV/08-init.log" 2>&1 || { tail -20 "$EV/08-init.log" | mask; stop "terraform init"; }
terraform -chdir="$D" plan -destroy -input=false -no-color -lock-timeout=5m -out=destroy.tfplan > "$EV/08-destroy-plan.log" 2>&1 \
  || { tail -30 "$EV/08-destroy-plan.log" | mask; stop "destroy plan failed"; }
summary=$(grep -E '^(Plan:|No changes)' "$EV/08-destroy-plan.log" | head -1); echo "destroy plan: $summary"
nothing=no
case "$summary" in
  "Plan: 0 to add, 0 to change, $DEV_ADD to destroy.") ;;
  "No changes."*) nothing=yes; echo "nothing to destroy";;
  *) [ "${CONFIRM_DESTROY_COUNT:-}" = yes ] || stop "destroy count is not $DEV_ADD: read $EV/08-destroy-plan.log; if it is right, rerun with CONFIRM_DESTROY_COUNT=yes";;
esac
if [ "$nothing" = no ]; then
  terraform -chdir="$D" apply -input=false -no-color -lock-timeout=5m destroy.tfplan > "$EV/08-destroy.log" 2>&1; s=$?
  tail -3 "$EV/08-destroy.log" | mask
  [ "$s" -eq 0 ] || stop "destroy failed: read $EV/08-destroy.log and rerun S9 (never leave it running)"
fi
rm -f "$D/destroy.tfplan"
echo "== leftover checks (all must be empty)"
fails=0
chk() { local out; out=$(eval "$2" 2>&1); if [ -z "$out" ]; then echo "PASS  $1"; else say "FAIL  $1: $out"; fails=$((fails + 1)); fi; }
chk "EKS clusters"  "aws eks list-clusters --query 'clusters' --output text"
chk "RDS instances" "aws rds describe-db-instances --query 'DBInstances[].DBInstanceIdentifier' --output text"
chk "RDS secrets"   "aws secretsmanager list-secrets --query \"SecretList[?starts_with(Name,'rds!')].Name\" --output text"
chk "NAT gateways"  "aws ec2 describe-nat-gateways --filter Name=state,Values=available,pending --query 'NatGateways[].NatGatewayId' --output text"
chk "Elastic IPs"   "aws ec2 describe-addresses --query 'Addresses[].AllocationId' --output text"
chk "VPC interface endpoints" "aws ec2 describe-vpc-endpoints --filters Name=vpc-endpoint-type,Values=Interface Name=vpc-endpoint-state,Values=pendingAcceptance,pending,available,deleting --query 'VpcEndpoints[].VpcEndpointId' --output text"
for role in zen-pharma-dev-inventory-pod zen-pharma-dev-inventory-migrate-pod zen-pharma-dev-kyverno-pod; do
  iam=$(aws iam get-role --role-name "$role" 2>&1)
  if printf '%s' "$iam" | grep -q NoSuchEntity; then echo "PASS  $role (NoSuchEntity)"
  else say "FAIL  $role: $(printf '%s' "$iam" | head -2)"; fails=$((fails + 1)); fi
done
if left=$(key_ids ""); then
  if [ -z "$left" ]; then echo "PASS  zen-gitops deploy keys (none: the App is used)"
  else say "FAIL  zen-gitops deploy keys: $(grep -c . <<< "$left") key(s) on the repository: none should exist; delete in the repository settings"; fails=$((fails + 1)); fi
else say "FAIL  zen-gitops deploy keys: cannot list (gh auth?): rerun S9"; fails=$((fails + 1)); fi
[ "$fails" -eq 0 ] || stop "$fails leftover check(s) failed: fix before ending the session"
save S9_DONE "$(now)"
pass "destroyed; nothing left"
elapsed
