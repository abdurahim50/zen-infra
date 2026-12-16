#!/bin/sh
# reach.sh <name>:<host>:<port> ...  (ZPP-39). Runs inside a pod (busybox sh
# and nc, from the pinned PostgreSQL Alpine image) and prints one line per
# target: <name>=open | timeout | error.
#   open     the TCP connection was accepted
#   timeout  no answer within 3 seconds: what a NetworkPolicy drop looks like
#   error    failed in under 3 seconds: refused, no route or a DNS failure;
#            never read as "blocked", so a typo cannot pass as a block
# A name that resolves (the database target) also proves DNS works in the pod.
for t in "$@"; do
  n=${t%%:*}; r=${t#*:}; h=${r%:*}; p=${r##*:}
  s=$(date +%s)
  # stdin from /dev/null: under "sh -s" the script itself arrives on stdin.
  if nc -z -w 3 "$h" "$p" < /dev/null > /dev/null 2>&1; then
    echo "$n=open"
  elif [ $(( $(date +%s) - s )) -ge 3 ]; then
    echo "$n=timeout"
  else
    echo "$n=error"
  fi
done
