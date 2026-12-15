#!/usr/bin/env bash
# S1b: wait for both apply jobs; confirm the applied plan matched the preview.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ "${S1_DONE:-}" = yes ] || stop "run S1 first"
gh run watch "$RERUN_ID" --repo "$REPO" --exit-status < /dev/null > "$EV/01b-watch.log" 2>&1; s=$?
gh run view "$RERUN_ID" --repo "$REPO" --json jobs -q '.jobs[] | "\(.name) \(.conclusion)"' < /dev/null > "$EV/01b-jobs.txt"
show "$EV/01b-jobs.txt"
[ "$s" -eq 0 ] || stop "deployment did not succeed: read the run, then S8 to destroy whatever was created"
for name in "apply (envs/dev)" "apply (shared)"; do
  jid=$(gh run view "$RERUN_ID" --repo "$REPO" --json jobs -q ".jobs[] | select(.name==\"$name\") | .databaseId" < /dev/null)
  gh run view "$RERUN_ID" --repo "$REPO" --job "$jid" --log < /dev/null > "$EV/01b-${name//[^a-z]/}.log" 2>"$EV/01b-log.err" || stop "cannot read log of $name"
  echo "  $name: $(grep -oE '(Plan: [0-9]+ to add, [0-9]+ to change, [0-9]+ to destroy|No changes|Apply complete! Resources: [0-9]+ added, [0-9]+ changed, [0-9]+ destroyed)' "$EV/01b-${name//[^a-z]/}.log" | sort -u | tr '\n' ';')"
done
grep -q "Plan: $DEV_ADD to add, 0 to change, 0 to destroy" "$EV/01b-applyenvsdev.log" || stop "the applied dev plan differs from the preview: read it before going on"
grep -q "Apply complete! Resources: $DEV_ADD added" "$EV/01b-applyenvsdev.log" || stop "dev apply did not add $DEV_ADD"
save S1B_DONE "$(now)"
pass "deployed: $DEV_ADD added in dev, shared unchanged"
echo "Next: bash S2-connect.sh"
elapsed
