#!/usr/bin/env bash
# S6a: read the idle baseline and compute the L1 threshold with the rule fixed
# in ZPP-70 before the session: max(300 MiB, 50% of the baseline minimum).
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S5_DONE:-}" ] || stop "run S5 first"
need_cluster
mem "$BASE_START" "$BASE_END" > "$EV/06-mem-baseline.txt" || stop "cloudwatch read"
show "$EV/06-mem-baseline.txt"
n=$(grep -c . "$EV/06-mem-baseline.txt")
[ "$n" -ge 3 ] || stop "only $n baseline points (metrics lag a few minutes: retry S6a shortly)"
base_min=$(sort -k2 -g "$EV/06-mem-baseline.txt" | head -1 | awk '{printf "%d", $2}')
floor=314572800                       # 300 MiB
half=$(( base_min / 2 ))
thresh=$(( half > floor ? half : floor ))
save BASE_MIN "$base_min"; save THRESH "$thresh"
echo
echo "baseline minimum: $((base_min / 1048576)) MiB over $n points ($BASE_START to $BASE_END)"
echo "threshold: $((thresh / 1048576)) MiB = max(300 MiB, 50% of baseline = $((half / 1048576)) MiB)"
echo
echo "Record both numbers in ZPP-70 BEFORE the load (paste this output to the mentor), then:"
echo "  THRESHOLD_RECORDED=yes bash S6b-load.sh"
save S6A_DONE "$(now)"
elapsed
