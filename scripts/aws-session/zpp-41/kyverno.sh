# shellcheck shell=bash
# Kyverno helpers for the ZPP-41 session (ADR-011). Pure functions on files
# and text, so tests/test-kyverno.sh can prove each accepts what it must and
# refuses everything else, for the stated reason. No kubectl or AWS calls.

# The S3 bucket ECR serves image layers from in us-east-1, and Sigstore's TUF
# repository: the only names Kyverno may reach through squid on EKS (ECR
# itself goes to the interface endpoints, NO_PROXY).
KV_LAYER_BUCKET=prod-us-east-1-starport-layer-bucket.s3.us-east-1.amazonaws.com
KV_TUF=tuf-repo-cdn.sigstore.dev

# kv_pod <namespace> <name> <image> [init <image>]: a pod that passes Pod
# Security "restricted", for server-side dry runs (nothing is pulled or run).
kv_pod() {
  cat <<EOF  # mask-ok: YAML built from the arguments, no cluster or AWS data
apiVersion: v1
kind: Pod
metadata: {name: $2, namespace: $1}
spec:
  securityContext: {runAsNonRoot: true, runAsUser: 10001, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: app
      image: "$3"
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
EOF
  [ "${4:-}" = init ] && cat <<EOF  # mask-ok: YAML built from the arguments
  initContainers:
    - name: init
      image: "$5"
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
EOF
  return 0
}

# kv_classify <exit code> <output file>: how the API server answered a
# server-side dry run of a pod. Prints one word:
#   admitted     the request succeeded
#   policy       refused by an admission webhook (Kyverno's policy)
#   podsecurity  refused by Pod Security
#   down         the webhook could not be called (fail closed)
#   other        anything else (a typo, an expired login, a timeout)
kv_classify() {
  local rc=$1 f=$2
  if [ "$rc" -eq 0 ]; then echo admitted; return 0; fi
  if grep -q 'violates PodSecurity' "$f"; then echo podsecurity
  elif grep -q 'failed calling webhook' "$f"; then echo down
  elif grep -qE 'admission webhook "[^"]+" denied the request' "$f"; then echo policy
  else echo other; fi
}

# kv_tunnels <squid access log> <client IP>: the CONNECTs one client made,
# one line per "<host:port> <squid code/status>", with a count, sorted.
# Squid's native format: $3 client, $4 code/status, $6 method, $7 host:port.
kv_tunnels() {
  awk -v ip="$2" '$3 == ip && $6 == "CONNECT" {print $7, $4}' "$1" | sort | uniq -c | awk '{print $2, $3, $1}'
}

# kv_path_ok <tunnels file from kv_tunnels>: Kyverno's network path on EKS.
# Passes only if it tunnelled to Sigstore's TUF repository and to ECR's layer
# bucket (each at least once, status 200; squid writes TCP_TUNNEL_ABORTED
# when the client closed first, as Kyverno's deleted pod does), squid refused
# nothing (TCP_DENIED, also TCP_DENIED_ABORTED: ZPP-100 deviation 1), and no
# tunnel went to ECR's own names (they must go to the interface endpoints).
# Prints the reason on failure.
kv_path_ok() {
  local f=$1
  [ -s "$f" ] || { echo "no tunnel from Kyverno in squid's log"; return 1; }
  grep -qE "^$KV_TUF:443 TCP_TUNNEL(_ABORTED)?/200 [0-9]+$" "$f" || { echo "no tunnel to $KV_TUF"; return 1; }
  grep -qE "^${KV_LAYER_BUCKET//./\\.}:443 TCP_TUNNEL(_ABORTED)?/200 [0-9]+$" "$f" || { echo "no tunnel to ECR's layer bucket"; return 1; }
  if grep -qE '^[^ ]+ [^ ]*DENIED' "$f"; then echo "squid refused a tunnel Kyverno asked for"; return 1; fi
  if grep -qE '^[^ ]*(api\.ecr\.|\.dkr\.ecr\.)[^ ]* ' "$f"; then echo "ECR went through squid, not the interface endpoints"; return 1; fi
  if grep -vqE "^($KV_TUF|${KV_LAYER_BUCKET//./\\.}):443 " "$f"; then echo "a tunnel to a name not on Kyverno's list"; return 1; fi
  return 0
}

# kv_webhook_lines: read validating and mutating webhook configurations as
# JSON (kubectl get ... -o json) on stdin; print one sorted line per webhook
# with what decides admission (name, failure policy, namespace selector,
# resources, service, match conditions). Compared before and during an
# outage: a webhook that changes or disappears shows as a difference.
kv_webhook_lines() {
  jq -r '.items[] | .kind as $k | .metadata.name as $c | .webhooks[]? |
    "\($k|.[0:1]) \($c) | \(.name) | \(.failurePolicy) | ns=\(.namespaceSelector.matchExpressions // [] | map("\(.key) \(.operator) \(.values // [] | join(","))") | join(";")) | \(.rules // [] | map(.resources | join(",")) | unique | join(";")) | svc=\(.clientConfig.service.namespace // "-")/\(.clientConfig.service.name // "-")\(.clientConfig.service.path // "") | mc=\(.matchConditions // [] | map(.name) | join(","))"' | sort
}

# kv_pod_identity <pod JSON>: the admission controller's pod carries the EKS
# Pod Identity settings (the agent's credentials URI and the token file
# EKS injects) and no image pull Secret. Prints the reason on failure.
kv_pod_identity() {
  local f=$1 uri
  uri=$(jq -r '.spec.containers[] | select(.name == "kyverno") | .env // [] | .[] | select(.name == "AWS_CONTAINER_CREDENTIALS_FULL_URI") | .value' "$f")
  # The agent's link-local address, written as a pattern (no literal address
  # in a public repository, check-identifiers.sh).
  [[ $uri =~ ^http://169\.254\.170\.23/v1/credentials$ ]] || { echo "no Pod Identity credentials URI on the kyverno container"; return 1; }
  jq -e '.spec.containers[] | select(.name == "kyverno") | .env // [] | any(.name == "AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE")' "$f" > /dev/null \
    || { echo "no Pod Identity token file on the kyverno container"; return 1; }
  jq -e '(.spec.imagePullSecrets // []) | length == 0' "$f" > /dev/null || { echo "the pod has an image pull Secret"; return 1; }
  return 0
}
