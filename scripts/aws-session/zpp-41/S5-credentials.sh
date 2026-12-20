#!/usr/bin/env bash
# S5: Pod Identity per service account (no API token mounted), and the login
# matrix: each service account can log in only as its own database user.
# Argo CD is syncing meanwhile; these probe pods are not part of any
# Application and are deleted at the end.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S4C_DONE:-}" ] || stop "run S4c (strict mode) first"
need_cluster
check_caller() {  # check_caller <pod> <sa> <expected role or "none">
  probe "$1" "$2" svc_inventory caller > /dev/null || stop "probe $1"
  r=$(wait_done "$1" 120)
  kubectl -n inventory logs "$1" -c token > "$EV/05-$1-token.txt" 2>&1
  kubectl -n inventory logs "$1" -c psql > "$EV/05-$1.txt" 2>&1
  if [ "$3" = none ]; then
    if [ "$r" != InitFailed ] || ! grep -qi credentials "$EV/05-$1-token.txt"; then show "$EV/05-$1-token.txt"; stop "$2: expected no credentials, got $r"; fi
    pass "service account $2: no AWS credentials"
  else
    [ "$r" = Succeeded ] || { show "$EV/05-$1-token.txt"; stop "$2 got no credentials ($r). If this is $2 with automountServiceAccountToken false, that is the ZPP-77 open question: record it, then decide on the field"; }
    grep -q "assumed-role/$3/" "$EV/05-$1.txt" || { show "$EV/05-$1.txt"; stop "$2 assumed the wrong role"; }
    pass "service account $2 (no API token mounted): role $3"
  fi
}
check_caller c-inventory inventory zen-pharma-dev-inventory-pod
check_caller c-migrate inventory-migrate zen-pharma-dev-inventory-migrate-pod
check_caller c-default default none
login() {  # login <pod> <sa> <db-user> <expect: ok|refused>
  probe "$1" "$2" "$3" login > /dev/null || stop "probe $1"
  r=$(wait_done "$1" 120); kubectl -n inventory logs "$1" -c psql > "$EV/05-$1.txt" 2>&1
  if [ "$4" = ok ]; then
    if [ "$r" != Succeeded ] || ! grep -qx "$3|t" "$EV/05-$1.txt"; then show "$EV/05-$1.txt"; stop "$2 as $3: expected login over TLS"; fi
    pass "$2 logs in as $3 over TLS (verify-full)"
  else
    if [ "$r" != Failed ] || ! grep -qE '(PAM|password) authentication failed' "$EV/05-$1.txt"; then show "$EV/05-$1.txt"; stop "$2 as $3: expected an authentication refusal, got $r"; fi
    pass "$2 refused as $3 (IAM policy allows its own user only)"
  fi
}
login l-inv-ok inventory svc_inventory ok
login l-mig-ok inventory-migrate svc_inventory_migrate ok
login l-inv-as-owner inventory svc_inventory_migrate refused
login l-mig-as-runtime inventory-migrate svc_inventory refused
kubectl -n inventory delete pod -l zen-pharma.io/probe=true --wait=false > /dev/null
save S5_DONE "$(now)"
echo "Next: bash S6-sync.sh"
elapsed
