#!/usr/bin/env bash
# Tests for zpp-39/reach.sh and zpp-39/netpol.sh (ZPP-39). reach.sh runs with
# a stand-in nc, so no network is used: it must report open, timeout (3 s or
# more) and error (sooner) exactly, and never call a fast failure (refused,
# DNS) "timeout". check_reach must pass the expected results and fail every
# other result for the stated reason. NETPOL_NOOP=1 replaces both with
# versions that accept everything: run-tests.sh asserts this test then fails.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../zpp-39/netpol.sh
. "$here/../zpp-39/netpol.sh"
REACH="$here/../zpp-39/reach.sh"
T=$(mktemp -d) || exit 2
trap 'rm -rf "$T"' EXIT
if [ "${NETPOL_NOOP:-}" = 1 ]; then
  # shellcheck disable=SC2329  # replaces the check called below
  check_reach() { return 0; }
  # shellcheck disable=SC2016  # the stand-in script expands at run time
  printf '#!/bin/sh\nfor t in "$@"; do echo "${t%%%%:*}=open"; done\n' > "$T/reach-noop.sh"
  REACH="$T/reach-noop.sh"
fi
# Stand-in nc on PATH: host "up" accepts, "refused" fails at once, "dropped"
# fails after 3 seconds (a NetworkPolicy drop), "slowrefuse" after 1 second.
mkdir -p "$T/bin"
cat > "$T/bin/nc" <<'NC'
#!/bin/sh
[ "$1" = -z ] || exit 9
h=$4
case "$h" in
  up) exit 0 ;;
  refused) exit 1 ;;
  dropped) sleep 3; exit 1 ;;
  slowrefuse) sleep 1; exit 1 ;;
  *) exit 1 ;;
esac
NC
chmod +x "$T/bin/nc"
fails=0; n=0
pass_case() { local name=$1; shift; n=$((n + 1))
  if out=$("$@"); then echo "PASS  $name"; else echo "FAIL  $name: rejected ($out)"; fails=$((fails + 1)); fi; }
fail_case() { local name=$1 why=$2; shift 2; n=$((n + 1))
  if out=$("$@"); then echo "FAIL  $name: accepted"; fails=$((fails + 1))
  elif [[ $out != *"$why"* ]]; then echo "FAIL  $name: wrong reason ($out)"; fails=$((fails + 1))
  else echo "PASS  $name (rejected: $why)"; fi; }
put() { printf '%s\n' "$2" > "$T/$1"; }
same() { [ "$(cat "$1")" = "$2" ] || { echo "got: $(paste -sd' ' "$1")"; return 1; }; }

echo "== reach.sh (stand-in nc)"
PATH="$T/bin:$PATH" sh "$REACH" a:up:1 b:refused:1 c:dropped:1 d:slowrefuse:1 > "$T/r" 2>&1
n=$((n + 1)); if same "$T/r" "a=open
b=error
c=timeout
d=error" > "$T/why"; then echo "PASS  open, refused, dropped, slow refusal reported as open, error, timeout, error"
else echo "FAIL  reach.sh results: $(cat "$T/why")"; fails=$((fails + 1)); fi
PATH="$T/bin:$PATH" sh -s c:dropped:1 a:up:1 < "$REACH" > "$T/r2" 2>&1
n=$((n + 1)); if same "$T/r2" "c=timeout
a=open" > "$T/why"; then echo "PASS  under sh -s (script on stdin, as in S7's control run) every target is still checked"
else echo "FAIL  reach.sh under sh -s: $(cat "$T/why")"; fails=$((fails + 1)); fi

echo "== check_reach"
W="db=open internet=timeout other-ns=timeout"
put ok $'db=open\ninternet=timeout\nother-ns=timeout'; pass_case "expected results" check_reach "$T/ok" "$W"
put order $'other-ns=timeout\ndb=open\ninternet=timeout'; pass_case "any order" check_reach "$T/order" "$W"
put open $'db=open\ninternet=open\nother-ns=timeout'; fail_case "internet answered (policy not enforced)" "internet: open, expected timeout" check_reach "$T/open" "$W"
put err $'db=open\ninternet=timeout\nother-ns=error'; fail_case "a fast failure is not a block" "other-ns: error, expected timeout" check_reach "$T/err" "$W"
put dbto $'db=timeout\ninternet=timeout\nother-ns=timeout'; fail_case "database dropped too" "db: timeout, expected open" check_reach "$T/dbto" "$W"
put miss $'db=open\ninternet=timeout\nother=timeout'; fail_case "a target missing" "other-ns: missing" check_reach "$T/miss" "$W"
put extra $'db=open\ninternet=timeout\nother-ns=timeout\nimds=open'; fail_case "an extra line" "4 result line(s), expected 3" check_reach "$T/extra" "$W"
put empty ''; fail_case "no output" "no output" check_reach "$T/empty" "$W"
put junk $'error: unable to upgrade connection'; fail_case "kubectl error text" "1 result line(s), expected 3" check_reach "$T/junk" "$W"

echo
[ "$fails" -eq 0 ] && { echo "test-netpol: all $n passed"; exit 0; }
echo "test-netpol: $fails of $n failed"; exit 1
