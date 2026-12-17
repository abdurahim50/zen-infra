#!/usr/bin/env bash
# S9: remove the deploy key, destroy envs/dev and prove nothing is left. Safe
# to run from any state (it is also the stop-rule exit). The shared stack (ECR)
# is not destroyed.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
echo "== deploy key on zen-gitops (removed first: it outlives the cluster)"
# A GitHub problem never blocks the destroy below; the leftover checks at the
# end fail instead, so the session cannot end with a key left behind.
if ids=$(key_ids zpp91-session-); then
  for id in $ids; do key_delete "$id" || say "deploy key $id: not removed yet (checked again at the end)"; done
else
  say "cannot list deploy keys now (checked again at the end); destroying first"
fi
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
for role in zen-pharma-dev-inventory-pod zen-pharma-dev-inventory-migrate-pod; do
  iam=$(aws iam get-role --role-name "$role" 2>&1)
  if printf '%s' "$iam" | grep -q NoSuchEntity; then echo "PASS  $role (NoSuchEntity)"
  else say "FAIL  $role: $(printf '%s' "$iam" | head -2)"; fails=$((fails + 1)); fi
done
if left=$(key_ids zpp91-session-); then
  if [ -z "$left" ]; then echo "PASS  zen-gitops deploy keys (no zpp91-session key)"
  else say "FAIL  zen-gitops deploy keys: $(grep -c . <<< "$left") zpp91-session key(s) left: delete in the repository settings, rerun S9"; fails=$((fails + 1)); fi
else say "FAIL  zen-gitops deploy keys: cannot list (gh auth?): rerun S9"; fails=$((fails + 1)); fi
[ "$fails" -eq 0 ] || stop "$fails leftover check(s) failed: fix before ending the session"
save S9_DONE "$(now)"
pass "destroyed; nothing left"
elapsed
