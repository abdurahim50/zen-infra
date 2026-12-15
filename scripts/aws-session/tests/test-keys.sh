#!/usr/bin/env bash
# Tests for zpp-87/keys.sh (ZPP-87): the deploy-key helpers with a stand-in gh,
# so no request reaches GitHub. Each helper must pass its good case and fail
# each bad case for the stated reason; above all, a GitHub error is never read
# as "no key". KEYS_NOOP=1 replaces the helpers with ones that accept
# everything: run-tests.sh asserts this test then fails.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../zpp-87/keys.sh
. "$here/../zpp-87/keys.sh"
if [ "${KEYS_NOOP:-}" = 1 ]; then
  # shellcheck disable=SC2329  # replaces the helpers called below
  key_create() { echo 1; }
  # shellcheck disable=SC2329
  key_ids() { :; }
  # shellcheck disable=SC2329
  key_delete() { :; }
fi
GITOPS_REPO=example/repo
KEY_RETRY_SLEEP=0
T=$(mktemp -d) || exit 2
trap 'rm -rf "$T"' EXIT
printf 'ssh-ed25519 AAAAtest stand-in\n' > "$T/key.pub"
# Stand-in gh: POST answers $T/post (rc in $T/post.rc); each DELETE takes the
# next rc from $T/del.rcs; a list prints $T/list (rc in $T/list.rc).
gh() {
  local m=GET a; for a in "$@"; do [ "$a" = DELETE ] && m=DELETE; [ "$a" = POST ] && m=POST; done
  case $m in
    POST) cat "$T/post"; return "$(cat "$T/post.rc")";;
    DELETE) echo x >> "$T/del.calls"; local rc; rc=$(head -1 "$T/del.rcs"); sed -i 1d "$T/del.rcs"; return "${rc:-0}";;
    GET) cat "$T/list"; return "$(cat "$T/list.rc")";;
  esac
}
setup() {  # setup <post answer> <post rc> <delete rcs> <list> <list rc>
  printf '%s' "$1" > "$T/post"; echo "$2" > "$T/post.rc"; tr ' ' '\n' <<< "$3" > "$T/del.rcs"
  printf '%s' "$4" > "$T/list"; echo "$5" > "$T/list.rc"; : > "$T/del.calls"
}
fails=0; n=0
pass_case() { local name=$1; shift; n=$((n + 1))
  if out=$("$@" 2>&1); then echo "PASS  $name"; else echo "FAIL  $name: rejected ($out)"; fails=$((fails + 1)); fi; }
fail_case() { local name=$1 why=$2; shift 2; n=$((n + 1))
  if out=$("$@" 2>&1); then echo "FAIL  $name: accepted"; fails=$((fails + 1))
  elif [[ $out != *"$why"* ]]; then echo "FAIL  $name: wrong reason ($out)"; fails=$((fails + 1))
  else echo "PASS  $name (rejected: $why)"; fi; }

setup "42 true" 0 "" "" 0
pass_case "create: read-only key, id returned" key_create t "$T/key.pub"
n=$((n + 1))
if [ "$(key_create t "$T/key.pub" 2> /dev/null)" = 42 ]; then echo "PASS  create: printed the id"; else echo "FAIL  create printed the wrong id"; fails=$((fails + 1)); fi
setup "42 false" 0 "" "" 0
fail_case "create: key not read-only" "not read-only" key_create t "$T/key.pub"
setup "" 1 "" "" 0
fail_case "create: GitHub error" "add failed" key_create t "$T/key.pub"
setup "" 0 "" "" 0
fail_case "create: empty answer" "unexpected" key_create t "$T/key.pub"

setup "" 0 "" "7" 0
pass_case "ids: listed" key_ids zpp87-session-
setup "" 0 "" "" 1
fail_case "ids: GitHub error is not 'no key'" "" key_ids zpp87-session-
fail_case "ids: unsafe prefix refused" "bad title prefix" key_ids 'x")|.'

setup "" 0 "0" "" 0
pass_case "delete: removed and confirmed" key_delete 42
setup "" 0 "1 1 0" "" 0
pass_case "delete: retried after two failures" key_delete 42
n=$((n + 1))
if [ "$(grep -c . "$T/del.calls")" -eq 3 ]; then echo "PASS  delete: 3 attempts made"; else echo "FAIL  delete did not retry 3 times"; fails=$((fails + 1)); fi
setup "" 0 "0" "42" 0
fail_case "delete: still listed after delete" "still present" key_delete 42
setup "" 0 "1 1 1" "42" 0
fail_case "delete: every attempt failed" "still present" key_delete 42
setup "" 0 "0" "" 1
fail_case "delete: cannot list to confirm" "cannot list" key_delete 42
fail_case "delete: non-numeric id refused" "bad key id" key_delete '1)|.'

echo
[ "$fails" -eq 0 ] && { echo "test-keys: all $n passed"; exit 0; }
echo "test-keys: $fails of $n failed"
exit 1
