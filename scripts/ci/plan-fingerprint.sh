#!/usr/bin/env bash
# plan-fingerprint.sh (ZPP-94): a keyed fingerprint of what a Terraform plan
# changes, so the plan an approver reviewed can be matched to the plan the
# apply job makes after approval, without the plan file leaving a runner.
#
#   plan-fingerprint.sh <plan.json>                  prints the fingerprint
#   plan-fingerprint.sh --check <plan.json> <expected>
#                                                    exit 0 if equal, 1 if not
#
# <plan.json> is `terraform show -json <saved plan>`. The fingerprint covers
# every resource change that is not a no-op (address, actions, before, after,
# unknown and sensitive markers, replace paths) and every output change,
# sorted and canonical, so the order Terraform lists them in does not matter.
# It is HMAC-SHA256 with PLAN_FINGERPRINT_KEY (an environment secret, at least
# 32 characters, read from the environment, never from the command line): a
# published fingerprint cannot be used to guess low-entropy values in the plan
# (an IP address, say). Exit 2 on bad input or a missing key.
set -uo pipefail
die() { echo "plan-fingerprint: $*" >&2; exit 2; }

fingerprint() {
  local f=$1
  [ "${#PLAN_FINGERPRINT_KEY}" -ge 32 ] || die "PLAN_FINGERPRINT_KEY missing or shorter than 32 characters"
  [ -s "$f" ] || die "no plan JSON: $f"
  jq -e 'type == "object" and has("format_version") and ((.resource_changes // []) | type == "array")' "$f" > /dev/null 2>&1 \
    || die "not the JSON of a saved plan (terraform show -json): $f"
  jq -cS '{
      resources: [ (.resource_changes // [])[]
        | select(.change.actions != ["no-op"])
        | { address, actions: .change.actions,
            before: .change.before, after: .change.after,
            after_unknown: .change.after_unknown,
            before_sensitive: .change.before_sensitive, after_sensitive: .change.after_sensitive,
            replace_paths: .change.replace_paths } ]
        | sort_by(.address),
      outputs: ((.output_changes // {}) | with_entries(select(.value.actions != ["no-op"])))
    }' "$f" \
    | python3 -c 'import hashlib, hmac, os, sys; print(hmac.new(os.environ["PLAN_FINGERPRINT_KEY"].encode(), sys.stdin.buffer.read(), hashlib.sha256).hexdigest())' \
    || die "could not compute the fingerprint"
}

PLAN_FINGERPRINT_KEY=${PLAN_FINGERPRINT_KEY:-}
case "${1:-}" in
  --check)
    [ "$#" -eq 3 ] || die "usage: $0 --check <plan.json> <expected fingerprint>"
    [[ $3 =~ ^[0-9a-f]{64}$ ]] || die "expected fingerprint is not 64 hex characters"
    got=$(fingerprint "$2") || exit 2
    if [ "$got" = "$3" ]; then echo "plan matches the reviewed plan (${got:0:12})"; exit 0; fi
    echo "plan differs from the reviewed plan (reviewed ${3:0:12}, now ${got:0:12})"; exit 1 ;;
  ""|-*) die "usage: $0 <plan.json> | --check <plan.json> <expected fingerprint>" ;;
  *) [ "$#" -eq 1 ] || die "usage: $0 <plan.json>"; fingerprint "$1" ;;
esac
