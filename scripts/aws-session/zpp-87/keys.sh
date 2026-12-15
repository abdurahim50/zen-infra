# shellcheck shell=bash
# Read-only deploy key on zen-gitops for Argo CD (ADR-007 amendment), sourced
# by lib.sh and tested by tests/test-keys.sh with a stand-in gh. Created
# through the REST API, whose answer carries the id and read_only flag (a list
# right after an add can miss the key); deleted by id, retried, and confirmed
# by listing. Every function fails closed: an error from GitHub is never read
# as "no key". Needs GITOPS_REPO.
KEY_RETRY_SLEEP="${KEY_RETRY_SLEEP:-5}"

key_create() {  # key_create <title> <public key file>: prints the id
  local out
  out=$(gh api -X POST "repos/$GITOPS_REPO/keys" -f title="$1" -f key="$(cat "$2")" -F read_only=true \
    --jq '"\(.id) \(.read_only)"' < /dev/null) || { echo "deploy key add failed" >&2; return 1; }
  [[ $out =~ ^[0-9]+\ true$ ]] || { echo "deploy key answer unexpected or not read-only" >&2; return 1; }
  echo "${out%% *}"
}

key_ids() {  # key_ids <title prefix>: ids of keys whose title starts with it; non-zero if GitHub cannot be read
  [[ $1 =~ ^[A-Za-z0-9_-]*$ ]] || { echo "bad title prefix" >&2; return 2; }
  gh api "repos/$GITOPS_REPO/keys" --jq ".[] | select(.title | startswith(\"$1\")) | .id" < /dev/null
}

key_delete() {  # key_delete <id>: retried; returns 0 only if a listing shows the key gone
  local i left
  [[ $1 =~ ^[0-9]+$ ]] || { echo "bad key id" >&2; return 2; }
  for i in 1 2 3; do
    gh api -X DELETE "repos/$GITOPS_REPO/keys/$1" < /dev/null > /dev/null 2>&1 && break
    sleep $((i * KEY_RETRY_SLEEP))
  done
  left=$(gh api "repos/$GITOPS_REPO/keys" --jq ".[] | select(.id == $1) | .id" < /dev/null 2> /dev/null) \
    || { echo "deploy key $1: cannot list keys to confirm" >&2; return 1; }
  [ -z "$left" ] || { echo "deploy key $1 still present" >&2; return 1; }
}
