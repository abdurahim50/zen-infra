#!/usr/bin/env bash
# Tests for review_plan in zpp-91/plan.sh (ZPP-94), with a stand-in gh on
# PATH and a made-up review job log shaped like the real one (timestamps,
# colour codes, carriage returns, the step's own echo lines). It must read
# the plan for a stack while the run still waits at the gate, with newer gh
# (refuses escape sequences unless allowed) and older gh (no such flag).
# REVIEW_OLD=1 runs the first version, which read gh run view --log (empty
# while a run is in progress): run-tests asserts it fails (exactly 5 of 8).
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../zpp-91/plan.sh
. "$here/../zpp-91/plan.sh"
if [ "${REVIEW_OLD:-}" = 1 ]; then
  # shellcheck disable=SC2329  # replaces the function called below
  review_plan() {
    local run=$1 stack=$2 out=$3 jid
    jid=$(gh run view "$run" --repo "$REPO" --json jobs -q '.jobs[] | select(.name == "review plan" and .conclusion == "success") | .databaseId' < /dev/null | sed -n '$p')
    [ -n "$jid" ] || { echo "run $run has no successful review job"; return 1; }
    gh run view "$run" --repo "$REPO" --job "$jid" --log < /dev/null 2> /dev/null \
      | sed -E 's/^([^\t]*\t){0,2}[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z ?//' \
      | awk -v b="REVIEW-PLAN $stack BEGIN" -v e="REVIEW-PLAN $stack END" '$0 == b {f = 1; next} $0 == e {f = 0} f' > "$out"
    grep -qE '^(Plan:|No changes)' "$out" || { echo "the review job's log has no plan for $stack"; return 1; }
  }
fi
REPO=example/repo
T=$(mktemp -d) || exit 2
trap 'rm -rf "$T"' EXIT
E=$'\x1b'; R=$'\r'; TS='2026-12-18T00:57:03.6896682Z'
{
  echo "$TS ${E}[36;1m  echo \"REVIEW-PLAN \${STACK} BEGIN\"${E}[0m"
  echo "$TS ${E}[36;1m  echo \"REVIEW-PLAN \${STACK} END\"${E}[0m"
  echo "$TS REVIEW-PLAN shared BEGIN$R"
  echo "$TS No changes. Your infrastructure matches the configuration.$R"
  echo "$TS REVIEW-PLAN shared END$R"
  echo "$TS ${E}[0mREVIEW-PLAN envs/dev BEGIN$R"
  echo "$TS   ${E}[1m# module.eks.aws_eks_addon.before_nodes[\"vpc-cni\"]${E}[0m will be updated in-place$R"
  echo "$TS Plan: 0 to add, 1 to change, 0 to destroy.$R"
  echo "$TS REVIEW-PLAN envs/dev END$R"
} > "$T/job.log"
# Stand-in gh. GH_KIND: new (refuses escapes unless allowed) | old (no such
# flag) | broken (both fail). GH_JOB: the review job id, empty for none.
mkdir -p "$T/bin"
cat > "$T/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$1 $2" in
  "run view")
    for a in "$@"; do [ "$a" = --log ] && exit 0; done   # in progress: empty
    [ -n "${GH_JOB:-}" ] && echo "$GH_JOB"; exit 0 ;;
esac
[ "$1" = api ] || exit 9
allow=no; [ "$2" = --allow-escape-sequences ] && allow=yes
case "${GH_KIND:-new}" in
  new) [ "$allow" = yes ] || { echo "the response contains terminal escape sequences" >&2; exit 1; } ;;
  old) [ "$allow" = no ] || { echo "unknown flag: --allow-escape-sequences" >&2; exit 1; } ;;
  *) exit 1 ;;
esac
cat "$JOB_LOG"
GH
chmod +x "$T/bin/gh"
export PATH="$T/bin:$PATH" JOB_LOG="$T/job.log"
fails=0; n=0
ok() { echo "PASS  $1"; }
no() { echo "FAIL  $1"; fails=$((fails + 1)); }
clean() { ! grep -q $'\x1b\|\r\|2026-12-18T' "$1" && ! grep -q 'echo "REVIEW-PLAN' "$1"; }

n=$((n + 1)); if GH_KIND=new GH_JOB=42 review_plan 7 envs/dev "$T/dev" > /dev/null && grep -qx 'Plan: 0 to add, 1 to change, 0 to destroy.' "$T/dev" && [ "$(grep -c . "$T/dev")" = 2 ]; then ok "newer gh: dev plan read while the run waits (only its 2 lines)"; else no "newer gh: dev plan"; fi
n=$((n + 1)); if clean "$T/dev" && grep -q '# module.eks.aws_eks_addon.before_nodes\["vpc-cni"\] will be updated in-place' "$T/dev"; then ok "colour codes, carriage returns and timestamps removed"; else no "the extract still holds escapes, CRs, timestamps or echo lines"; fi
n=$((n + 1)); if GH_KIND=new GH_JOB=42 review_plan 7 shared "$T/shared" > /dev/null && grep -qx 'No changes. Your infrastructure matches the configuration.' "$T/shared" && [ "$(grep -c . "$T/shared")" = 1 ]; then ok "newer gh: shared plan alone"; else no "newer gh: shared plan"; fi
n=$((n + 1)); if GH_KIND=old GH_JOB=42 review_plan 7 envs/dev "$T/old" > /dev/null && clean "$T/old" && grep -qx 'Plan: 0 to add, 1 to change, 0 to destroy.' "$T/old"; then ok "older gh (no --allow-escape-sequences): same plan"; else no "older gh"; fi
n=$((n + 1)); if [ "$(GH_KIND=new GH_JOB=42 review_plan 7 envs/dev "$T/dev2"; cat "$T/dev2")" = "$(cat "$T/dev")" ]; then ok "the marker after a colour code still counts"; else no "marker after a colour code"; fi
# refused <name> <reason> <gh kind> <job id> <stack>: must fail with that reason.
refused() { local out; n=$((n + 1))
  if out=$(GH_KIND=$3 GH_JOB=$4 review_plan 7 "$5" "$T/r"); then no "$1: accepted"
  elif [ "$out" = "$2" ]; then ok "refused: $1"
  else no "$1: wrong reason '$out'"; fi; }
refused "a stack the log does not hold" "the review job's log has no plan for qa" new 42 qa
refused "no successful review job" "run 7 has no successful review job" new "" envs/dev
refused "the log cannot be read" "the review job's log has no plan for envs/dev" broken 42 envs/dev
echo
[ "$fails" -eq 0 ] && { echo "test-review-plan: all $n passed"; exit 0; }
echo "test-review-plan: $fails of $n failed"; exit 1
