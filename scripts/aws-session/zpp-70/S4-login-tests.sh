#!/usr/bin/env bash
# S4: P1, P2 (positive) and N1, N2, N3 (negative).
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S3_DONE:-}" ] || stop "run S3 first"
need_cluster
probe p1-inventory inventory svc_inventory login > /dev/null || stop "probe p1"
[ "$(wait_done p1-inventory 180)" = Succeeded ] || { kubectl -n inventory logs p1-inventory --all-containers 2>&1 | mask; stop "P1/P2 pod did not succeed"; }
kubectl -n inventory logs p1-inventory -c psql > "$EV/04-positive.txt" 2>&1
show "$EV/04-positive.txt"
grep -q 'assumed-role/zen-pharma-dev-inventory-pod/' "$EV/04-positive.txt" || stop "P1: not the inventory role"
grep -qx 'svc_inventory|t' "$EV/04-positive.txt" || stop "P2: not svc_inventory over TLS"
pass "P1 inventory role; P2 svc_inventory with ssl=t (verify-full)"

probe n1-other-sa other svc_inventory login > /dev/null || stop "probe n1"
r=$(wait_done n1-other-sa 120)
kubectl -n inventory logs n1-other-sa -c token > "$EV/05-n1.txt" 2>&1
[ "$r" = InitFailed ] || stop "N1: expected the token step to fail, got $r"
grep -qi 'credentials' "$EV/05-n1.txt" || { show "$EV/05-n1.txt"; stop "N1: failure is not about missing credentials"; }
pass "N1 other service account: no credentials"

for t in "n2-master pharma_admin N2" "n3-other-user svc_other N3"; do
  # shellcheck disable=SC2086  # split on purpose: "<pod> <db-user> <check>"
  set -- $t
  probe "$1" inventory "$2" login > /dev/null || stop "probe $1"
  r=$(wait_done "$1" 120)
  kubectl -n inventory logs "$1" -c psql > "$EV/05-$1.txt" 2>&1
  [ "$r" = Failed ] || { show "$EV/05-$1.txt"; stop "$3: expected the login to fail, got $r"; }
  grep -qE '(PAM|password) authentication failed' "$EV/05-$1.txt" || { show "$EV/05-$1.txt"; stop "$3: refused for another reason"; }
  pass "$3 inventory role cannot log in as $2"
done
cat "$EV/04-positive.txt"
save S4_DONE "$(now)"
echo "Next: bash S5-zpp60.sh"
elapsed
