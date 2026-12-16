# shellcheck shell=bash
# check_reach <file> "<name>=<want> ..." (ZPP-39): reach.sh output must hold
# exactly the expected targets, each with the expected result, and nothing
# else. Prints the reason on failure. Tested by tests/test-netpol.sh.
check_reach() {
  local f=$1 want=$2 w n e got lines
  lines=$(grep -c . "$f" 2> /dev/null)
  [ "${lines:-0}" -gt 0 ] || { echo "no output"; return 1; }
  [ "$lines" = "$(wc -w <<< "$want" | tr -d ' ')" ] || { echo "$lines result line(s), expected $(wc -w <<< "$want" | tr -d ' ')"; return 1; }
  for w in $want; do
    n=${w%%=*}; e=${w#*=}
    got=$(grep -E "^${n}=" "$f" | head -1)
    [ -n "$got" ] || { echo "$n: missing"; return 1; }
    [ "${got#*=}" = "$e" ] || { echo "$n: ${got#*=}, expected $e"; return 1; }
  done
  return 0
}
