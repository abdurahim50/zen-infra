#!/usr/bin/env bash
# S4c (ZPP-91): switch dev to strict network policy mode. Every policy strict
# mode needs must exist first (CoreDNS from S2, dbadmin from S3, Argo CD and
# inventory from S4): strict denies a pod every flow no policy allows. Then a
# manual run of terraform-deploy (main, envs/dev only, input
# network_policy_mode=strict): its review job plans first, and this script
# checks that plan (the vpc-cni add-on and nothing else) before it asks you
# to approve (ZPP-94); the apply job refuses any other plan by fingerprint. Afterwards: strict as EKS reports it
# and as aws-node runs it; CoreDNS, Argo CD and inventory still healthy;
# Kyverno still decides (ZPP-41).
# Re-runnable: a successful run already recorded is checked, not repeated.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S4_DONE:-}" ] || stop "run S4 first"
need_cluster

echo "== before the switch: the policies strict mode needs"
names() { kubectl -n "$1" get networkpolicy -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort | paste -sd,; }
[ "$(names kube-system)" = "coredns-egress,coredns-ingress" ] || stop "kube-system lacks the CoreDNS policies (S2)"
[ "$(names dbadmin)" = "session-control,session-dbadmin" ] || stop "dbadmin lacks its session policies (S3)"
[ "$(kubectl -n argocd get networkpolicy -o name | grep -c .)" = 9 ] || stop "argocd lacks its 9 policies (S4)"
[ "$(names egress-proxy)" = "allow-dns,allow-https-out,allow-kyverno-in,allow-repo-server-in,default-deny-all" ] || stop "egress-proxy lacks its 5 policies (S4)"
[ "$(names kyverno)" = "allow-admission-controller-to-egress-proxy,allow-api-server,allow-dns,allow-ecr-endpoints,allow-pod-identity-agent,allow-webhook-from-api-server,default-deny-all" ] \
  || stop "kyverno lacks its 7 policies (S4)"
[ "$(names inventory)" = "allow-database,allow-dns,allow-pod-identity,default-deny-all,session-probe-egress" ] \
  || stop "inventory lacks the chart policies or the session probe policy (S4)"
[ "$(app root-dev '{.status.sync.status}/{.status.health.status}')" = Synced/Healthy ] || stop "root-dev is not Synced/Healthy"
pass "CoreDNS, dbadmin, argocd, egress-proxy, kyverno and inventory policies in place; root-dev Synced/Healthy"

echo "== main still has exactly the infrastructure of $INFRA_COMMIT (the manual run plans main)"
git -C "$INFRA" fetch -q origin < /dev/null || stop "git fetch"
[ -z "$(git -C "$INFRA" diff --name-only "$INFRA_COMMIT" origin/main -- envs modules shared .github/workflows/terraform-deploy.yml)" ] \
  || stop "infrastructure changed on main since $INFRA_COMMIT: the manual run would apply more than the mode"
pass "no infrastructure change between $INFRA_COMMIT and main"

echo "== manual run: terraform-deploy, envs/dev, network_policy_mode=strict"
if [ -z "${STRICT_RUN:-}" ]; then
  since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  gh workflow run terraform-deploy.yml --repo "$REPO" --ref main -f network_policy_mode=strict < /dev/null > /dev/null || stop "gh workflow run"
  run=""; for _ in $(seq 1 24); do
    run=$(gh api "repos/$REPO/actions/workflows/terraform-deploy.yml/runs?event=workflow_dispatch&branch=main&per_page=5" \
      --jq "[.workflow_runs[] | select(.created_at >= \"$since\")] | sort_by(.id) | last | .id // empty" < /dev/null 2> /dev/null) || run=""
    [ -n "$run" ] && break; sleep 5
  done
  [ -n "$run" ] || stop "the manual run did not appear within 2 minutes"
  save STRICT_RUN "$run"
fi
st=""; for _ in $(seq 1 60); do
  st=$(gh api "repos/$REPO/actions/runs/$STRICT_RUN" --jq '.status' < /dev/null) || stop "read run"
  case "$st" in waiting|completed) break ;; esac; sleep 5
done
if [ "$st" = waiting ]; then
  why=$(review_plan "$STRICT_RUN" envs/dev "$EV/04c-review.log") || stop "$why: REJECT run $STRICT_RUN at the gate"
  n=$(check_strict_plan "$EV/04c-review.log" plan) \
    || stop "review plan: $n: REJECT run $STRICT_RUN at the gate (https://github.com/$REPO/actions/runs/$STRICT_RUN), read $EV/04c-review.log"
  pass "review plan: one in-place change, the vpc-cni mode to strict (checked before the approval)"
  echo "APPROVE NOW (dev environment): https://github.com/$REPO/actions/runs/$STRICT_RUN"
fi
gh run watch "$STRICT_RUN" --repo "$REPO" --exit-status < /dev/null > "$EV/04c-watch.log" 2>&1; s=$?
gh run view "$STRICT_RUN" --repo "$REPO" --json jobs -q '.jobs[] | "\(.name) \(.conclusion)"' < /dev/null > "$EV/04c-jobs.txt"
show "$EV/04c-jobs.txt"
[ "$s" -eq 0 ] || stop "the strict run did not succeed: read it; the cluster is still in standard mode"
[ "$(grep -c '^apply ' "$EV/04c-jobs.txt")" = 1 ] || stop "the manual run must have one apply job"
grep -qx 'apply (envs/dev) success' "$EV/04c-jobs.txt" || stop "the manual run must apply envs/dev alone"
jid=$(gh run view "$STRICT_RUN" --repo "$REPO" --json jobs -q '.jobs[] | select(.name=="apply (envs/dev)") | .databaseId' < /dev/null)
gh run view "$STRICT_RUN" --repo "$REPO" --job "$jid" --log < /dev/null > "$EV/04c-apply.log" 2> /dev/null || stop "cannot read the apply log"
# check_strict_plan (plan.sh): the vpc-cni mode change and nothing else
# (the rds.force_ssl drift seen on Dec 17 is fixed at the source, ZPP-95).
n=$(check_strict_plan "$EV/04c-apply.log") || stop "$n: read $EV/04c-apply.log (the apply ran: record it on ZPP-91, then decide: S9, or back to standard)"
pass "manual run $STRICT_RUN: one in-place change, the vpc-cni add-on"

echo "== after the switch"
why=$(mode_is strict "$EV/04c-mode") || stop "$why"
kubectl -n kube-system rollout status deploy/coredns --timeout=180s > /dev/null 2>&1 || stop "CoreDNS not available after the switch"
for a in root-dev inventory-dev; do
  ok=no; for _ in $(seq 1 60); do [ "$(app "$a" '{.status.sync.status}/{.status.health.status}')" = Synced/Healthy ] && { ok=yes; break; }; sleep 5; done
  [ "$ok" = yes ] || stop "$a is not Synced/Healthy within 5 minutes of the switch"
done
pass "strict: as EKS reports it and as aws-node runs it; CoreDNS available; root-dev and inventory-dev Synced/Healthy"
# ZPP-41: under strict the API server must still reach Kyverno's webhook
# (dev ingress rule), and Kyverno must still decide.
why=$(kv_expect policy 120 inventory kv-strict "$PG_IMAGE") || stop "under strict, Kyverno does not refuse a public image: $why"
why=$(kv_expect admitted 60 inventory c-inventory "$PG_IMAGE" init "$AWSCLI_IMAGE") || stop "under strict, a named probe pod is not admitted: $why"
pass "under strict: Kyverno still refuses a public image and admits a named probe pod"
save S4C_DONE "$(now)"
echo "Next: bash S5-credentials.sh"
elapsed
