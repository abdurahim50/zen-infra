#!/usr/bin/env bash
# S6b: 40 svc_inventory sessions for 10 minutes; L1 pass or fail against THRESH.
# An L1 fail is a result, not an error: it is reported and the session goes on.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S6A_DONE:-}" ] || stop "run S6a first"
[ "${THRESHOLD_RECORDED:-}" = yes ] || stop "record the threshold in ZPP-70 first, then: THRESHOLD_RECORDED=yes bash S6b-load.sh"
need_cluster
save LOAD_START "$(now)"; start_ms=$(( $(date +%s) * 1000 ))
probe l1-load inventory svc_inventory load > /dev/null || stop "probe l1"
sleep 120
admin_sql "SELECT count(*) FROM pg_stat_activity WHERE usename = 'svc_inventory';" > "$EV/06-active-sessions.txt" 2>&1 || stop "session count"
say "active svc_inventory sessions after 2 min: $(cat "$EV/06-active-sessions.txt")"
r=$(wait_done l1-load 720)
save LOAD_END "$(now)"
kubectl -n inventory logs l1-load -c psql > "$EV/06-load-result.txt" 2>&1
show "$EV/06-load-result.txt"
echo "waiting 3 min for the last metric points"; sleep 180
mem "$LOAD_START" "$LOAD_END" > "$EV/06-mem-load.txt" || stop "cloudwatch read"
load_min=$(sort -k2 -g "$EV/06-mem-load.txt" | head -1 | awk '{printf "%d", $2}')
aws logs filter-log-events --log-group-name "/aws/rds/instance/$DB_ID/postgresql" \
  --start-time "$start_ms" --filter-pattern '"authentication failed"' \
  --query 'events[].message' --output text > "$EV/06-failed-logins.txt" || stop "log read"
f=0
[ "$r" = Succeeded ] || { echo "L1 check: load pod $r"; f=1; }
[ "$(tr -d '[:space:]' < "$EV/06-active-sessions.txt")" = 40 ] || { echo "L1 check: active sessions not 40"; f=1; }
grep -q 'sessions ok=40 failed=0' "$EV/06-load-result.txt" || { echo "L1 check: not ok=40 failed=0"; f=1; }
[ -n "$load_min" ] && [ "$load_min" -ge "$THRESH" ] || { echo "L1 check: load minimum below threshold"; f=1; }
grep -q svc_inventory "$EV/06-failed-logins.txt" && { echo "L1 check: failed svc_inventory logins"; f=1; }
echo
echo "baseline min $((BASE_MIN / 1048576)) MiB | load min $((${load_min:-0} / 1048576)) MiB | threshold $((THRESH / 1048576)) MiB | cost of 40 sessions about $(( (BASE_MIN - ${load_min:-0}) / 1048576 )) MiB"
if [ "$f" -eq 0 ]; then save L1_RESULT PASS; echo "L1: PASS (pool limit for golden path step 9: 40)"
else save L1_RESULT FAIL; echo "L1: FAIL (a result: record it; follow-up ticket per ADR-005)"; fi
save S6B_DONE "$(now)"
echo "Next: bash S7-cleanup-evidence.sh"
elapsed
