#!/usr/bin/env bash
# S7: remove test objects, then mask the evidence and prove nothing sensitive is left.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
need_cluster
admin_sql "REVOKE CONNECT ON DATABASE pharmadb FROM svc_other; DROP USER svc_other;" > "$EV/07-cleanup.txt" 2>&1 || echo "note: svc_other cleanup failed (the destroy removes it anyway)"
kubectl delete namespace inventory dbadmin --wait=true > /dev/null 2>&1 || echo "note: namespace delete failed (the destroy removes them anyway)"
M="$P/masked"; rm -rf "$M"; mkdir -p "$M"
# shellcheck disable=SC2094  # reads $EV, writes $M: never the same file
for f in "$EV"/*; do [ -f "$f" ] && mask < "$f" > "$M/$(basename "$f")"; done
ip=$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')
leak=$(grep -rlE '[0-9]{12}|rds\.amazonaws\.com' "$M"; [ -n "$ip" ] && grep -rlF "$ip" "$M"); unset ip
[ -z "$leak" ] || { echo "$leak"; stop "unmasked value found in the files above: do not paste them"; }
pass "$(find "$M" -maxdepth 1 -type f | wc -l) masked evidence files in $M; no account id, RDS host or public IP"
save S7_DONE "$(now)"
echo "Next: bash S8-destroy.sh"
elapsed
