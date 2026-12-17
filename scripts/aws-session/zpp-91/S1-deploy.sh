#!/usr/bin/env bash
# S1: preview the plan locally, set the endpoint allow-list to this network,
# re-run the rejected deployment. Ends when the run waits for your approval.
# Usage: CONFIRM_HOME_NETWORK=yes bash S1-deploy.sh
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ "${CONFIRM_HOME_NETWORK:-}" = yes ] || stop "run as: CONFIRM_HOME_NETWORK=yes bash S1-deploy.sh (the whole session must stay on this network)"
[ -z "${S1_DONE:-}" ] || stop "S1 already ran ($STATE). Delete that file only if no deployment is running."

echo "== identity (values never printed)"
check_identity || stop "wrong or unknown AWS identity (check local.env and aws sso login --profile zpp-admin)"
echo "== account empty"
c=$(aws eks list-clusters --query 'length(clusters)' --output text) || stop "aws eks list-clusters failed (SSO expired? aws sso login --profile zpp-admin)"
r=$(aws rds describe-db-instances --query 'length(DBInstances)' --output text) || stop "aws rds failed"
[ "$c" = 0 ] && [ "$r" = 0 ] || stop "EKS or RDS already exists (eks=$c rds=$r)"
pass "no EKS or RDS running"

echo "== local main has exactly the infrastructure of the re-run commit"
git -C "$INFRA" fetch -q origin < /dev/null || stop "git fetch"
{ git -C "$INFRA" switch -q main < /dev/null && git -C "$INFRA" pull -q --ff-only < /dev/null; } || stop "update local main"
git -C "$INFRA" merge-base --is-ancestor "$INFRA_COMMIT" HEAD || stop "main does not contain $INFRA_COMMIT"
[ -z "$(git -C "$INFRA" diff --name-only "$INFRA_COMMIT" HEAD -- envs modules shared .github/workflows/terraform-deploy.yml)" ] \
  || stop "infrastructure changed since $INFRA_COMMIT: the re-run would not match main"
pass "no infrastructure change between $INFRA_COMMIT and main"

echo "== local preview plans (read-only; same code the re-run will plan after approval)"
# The preview, like a push to main, plans standard mode: never a strict
# value left in this shell (S4c asks for strict through the pipeline).
unset TF_VAR_network_policy_enforcing_mode
for stack in envs/dev shared; do
  log="$EV/01-preview-${stack//\//-}.log"
  [ -s "$INFRA/$stack/backend.hcl" ] || stop "$stack/backend.hcl missing"
  terraform -chdir="$INFRA/$stack" init -input=false -backend-config=backend.hcl > "$log.init" 2>&1 || { tail -20 "$log.init" | mask; stop "terraform init $stack"; }
  terraform -chdir="$INFRA/$stack" plan -input=false -no-color -lock-timeout=5m > "$log" 2>&1; s=$?
  [ "$s" -eq 0 ] || { tail -30 "$log" | mask; stop "terraform plan $stack exited $s"; }
  summary=$(grep -E '^(Plan:|No changes)' "$log" | head -1)
  echo "  $stack: $summary"
done
grep -q "^Plan: $DEV_ADD to add, 0 to change, 0 to destroy\." "$EV/01-preview-envs-dev.log" || stop "dev preview is not $DEV_ADD to add, 0 to change, 0 to destroy"
grep -qE 'instance_class +[=] "db\.t4g\.small"' "$EV/01-preview-envs-dev.log" || stop "dev preview does not create db.t4g.small"
grep -qE 'enableNetworkPolicy +[=] "true"' "$EV/01-preview-envs-dev.log" || stop "dev preview does not turn on the vpc-cni network policy agent (ADR-008)"
# A new cluster starts in standard: strict comes later, by the approved manual
# run in S4c, once the platform policies exist (ADR-008 amendment).
grep -qE 'NETWORK_POLICY_ENFORCING_MODE +[=] "standard"' "$EV/01-preview-envs-dev.log" || stop "dev preview does not create the cluster in standard mode"
grep -qE "service_ipv4_cidr +[=] \"${SVC_CIDR//./\\.}\"" "$EV/01-preview-envs-dev.log" || stop "dev preview does not pin the Service CIDR read in S0"
grep -q '^No changes' "$EV/01-preview-shared.log" || stop "shared preview is not 'No changes': read $EV/01-preview-shared.log before going on"
pass "dev: $DEV_ADD to add with db.t4g.small, enableNetworkPolicy and standard mode on vpc-cni, the pinned Service CIDR; shared: no changes"

echo "== EKS endpoint allow-list = this network (value never printed)"
ip=$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')
[[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { unset ip; stop "could not read a valid public IPv4"; }
printf '["%s/32"]' "$ip" | gh secret set EKS_PUBLIC_ACCESS_CIDRS --repo "$REPO"; s=$?
printf '%s' "$ip" | sha256sum | cut -c1-12 > "$P/session-ip.hash"; unset ip
[ "$s" -eq 0 ] || stop "gh secret set failed"
pass "secret updated (a hash of the IP is kept in session-ip.hash to detect a network change later)"

echo "== re-run the rejected deployment"
save SESSION_START_EPOCH "$(date +%s)"
save S1_START "$(now)"
gh run rerun "$RERUN_ID" --repo "$REPO" < /dev/null || stop "gh run rerun failed (older than 30 days?)"
for _ in $(seq 1 60); do
  st=$(gh run view "$RERUN_ID" --repo "$REPO" --json status -q .status < /dev/null)
  [ "$st" = waiting ] && break
  [ "$st" = completed ] && stop "run completed without waiting for approval: read it now"
  sleep 10
done
[ "$st" = waiting ] || stop "run did not reach the approval gate in 10 min (status $st)"
save S1_DONE yes
echo
echo "APPROVE NOW: https://github.com/$REPO/actions/runs/$RERUN_ID"
echo "Review deployments -> dev -> Approve. The preview above is what the apply will plan."
echo "Then: bash S1b-wait.sh"
elapsed
