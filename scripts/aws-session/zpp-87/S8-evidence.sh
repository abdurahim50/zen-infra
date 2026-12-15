#!/usr/bin/env bash
# S8: record the Argo CD state, remove the session-only objects, then mask
# the evidence and prove nothing sensitive is left in the masked copies.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
need_cluster
kubectl delete namespace dbadmin --wait=false > /dev/null 2>&1 || echo "note: dbadmin delete failed (the destroy removes it)"
kubectl -n inventory delete pod -l zen-pharma.io/probe=true --wait=false > /dev/null 2>&1
kubectl -n argocd get applications -o json > "$EV/08-applications.json" 2>&1 || stop "read Applications"
kubectl -n argocd get pods -o wide > "$EV/08-argocd-pods.txt" 2>&1
pass "Argo CD Applications and pods recorded"
M="$P/masked"; rm -rf "$M"; mkdir -p "$M"
# shellcheck disable=SC2094  # reads $EV, writes $M: never the same file
for f in "$EV"/*; do [ -f "$f" ] && mask < "$f" > "$M/$(basename "$f")"; done
ip=$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')
[ -n "$ip" ] || stop "could not read the public IP for the leak scan"
# Raw values only (checks.sh): masked text and AWS label keys are not findings (ZPP-86).
leak=$(scan_unmasked "$M" "$ip"); s=$?; unset ip
[ "$s" -eq 0 ] || { echo "$leak"; stop "raw identifier in the masked files above (file:type): do not paste them"; }
pass "$(find "$M" -maxdepth 1 -type f | wc -l) masked evidence files in $M; no account ID, host, registry or public IP"
save S8_DONE "$(now)"
echo "Next: bash S9-destroy.sh"
elapsed
