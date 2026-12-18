#!/usr/bin/env bash
# shellcheck disable=SC2329  # the test predicates are called through t()
# Tests the workflow lint (ZPP-97). Every workflow in .github/workflows must
# pass actionlint, with ShellCheck checking their run: scripts. A fixture with
# four known mistakes (a misspelled permission scope, untrusted input in a
# script, an unquoted variable, an undefined step output) must produce exactly
# those four findings, which proves the lint and its ShellCheck link work.
# AL_NOOP=1 swaps in an actionlint that reports nothing: CI asserts this test
# then fails (exactly 6 of 7).
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
FIX="$here/fixtures/actionlint-bad.yml"
T=$(mktemp -d) || exit 2
trap 'rm -rf "$T"' EXIT
AL=actionlint
if [ "${AL_NOOP:-}" = 1 ]; then
  printf '#!/bin/sh\necho "[]"\nexit 0\n' > "$T/actionlint"; chmod +x "$T/actionlint"
  AL="$T/actionlint"
fi
command -v "$AL" > /dev/null || { echo "test-actionlint: actionlint not found"; exit 2; }
command -v shellcheck > /dev/null || { echo "test-actionlint: shellcheck not found (actionlint would skip run: scripts)"; exit 2; }
[ -f "$FIX" ] || { echo "test-actionlint: fixture missing"; exit 2; }
fails=0; n=0
t() { local name=$1; shift; n=$((n + 1)); if "$@"; then echo "PASS  $name"; else echo "FAIL  $name"; fails=$((fails + 1)); fi; }

# Findings as "line:kind", one per line.
findings() { "$AL" -format '{{json .}}' "$@" 2> /dev/null | jq -r '.[] | "\(.line):\(.kind)"'; }

echo "== the real workflows"
mapfile -t wf < <(cd "$root" && ls .github/workflows/*.yml .github/workflows/*.yaml 2> /dev/null)
[ "${#wf[@]}" -ge 3 ] || { echo "test-actionlint: expected at least 3 workflows, found ${#wf[@]}"; exit 2; }
real_clean() { (cd "$root" && "$AL" "${wf[@]}" > "$T/real.txt" 2>&1) || { cat "$T/real.txt"; return 1; }; }
t "all ${#wf[@]} workflows pass actionlint (ShellCheck on run: scripts)" real_clean

echo "== the fixture: exactly the four planted mistakes"
fixture_fails() { local rc=0; "$AL" "$FIX" > /dev/null 2>&1 || rc=$?; [ "$rc" -eq 1 ]; }
t "actionlint exits 1 on the fixture" fixture_fails
findings "$FIX" > "$T/fix.txt"
has() { grep -qx "$1" "$T/fix.txt"; }
t "misspelled permission scope reported (line 10, permissions)" has '10:permissions'
t "untrusted input in a script reported (line 16, expression)" has '16:expression'
t "unquoted variable reported by ShellCheck (line 20, shellcheck)" has '20:shellcheck'
t "undefined step output reported (line 22, expression)" has '22:expression'
exactly_four() { [ "$(grep -c . "$T/fix.txt")" -eq 4 ]; }
t "no other findings (exactly 4)" exactly_four

echo
[ "$fails" -eq 0 ] && { echo "test-actionlint: all $n passed"; exit 0; }
echo "test-actionlint: $fails of $n failed"; exit 1
