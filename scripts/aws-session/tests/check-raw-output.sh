#!/usr/bin/env bash
# Fails if a session script shows a file or log on screen without masking it
# (ZPP-74). Flags cat, tail, head and kubectl logs unless the line pipes to
# mask, uses show, captures the output with $( ), redirects it to a file or
# /dev/null, or carries a "# mask-ok: <reason>" comment.
# Heuristic by design: lib.sh also runs every stage through mask, so this
# check guards intent and review, and the wrapper catches what it misses.
# Usage: check-raw-output.sh <file-or-dir>...   Exit: 0 clean, 1 findings, 2 usage.
set -uo pipefail
[ "$#" -gt 0 ] || { echo "usage: $0 <file-or-dir>..."; exit 2; }
mapfile -t files < <(find "$@" -type f -name '*.sh' | sort)
[ "${#files[@]}" -gt 0 ] || { echo "no .sh files under: $*"; exit 2; }
found=0
for f in "${files[@]}"; do
  while IFS=: read -r n line; do
    [[ $line =~ ^[[:space:]]*# ]] && continue
    [[ $line == *"mask-ok:"* ]] && continue
    [[ $line =~ \|[[:space:]]*mask([[:space:]]|$|\;) ]] && continue
    [[ $line =~ (^|[[:space:];{])show[[:space:]] ]] && continue
    # shellcheck disable=SC2016  # a literal "$(": output captured, not shown
    [[ $line == *'$('* ]] && continue
    [[ $line =~ \>[[:space:]]*(\"?\$|/dev/null) ]] && continue
    echo "$f:$n: output shown without mask"
    found=$((found + 1))
  done < <(grep -nE '(^|[[:space:];&|({])(cat|tail|head)[[:space:]]|kubectl[^#]*[[:space:]]logs[[:space:]]' "$f")
done
[ "$found" -eq 0 ] && { echo "check-raw-output: ${#files[@]} files, no unmasked output"; exit 0; }
echo "check-raw-output: $found finding(s)"
exit 1
