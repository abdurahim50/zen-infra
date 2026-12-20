#!/usr/bin/env bash
# Tests for zpp-41/kyverno.sh (ZPP-41): each helper must accept what the
# session expects and refuse everything else, for the stated reason. Fake
# values only (addresses from the documentation range, built at run time).
# KYVERNO_NOOP=1 replaces the
# helpers with versions that accept everything: run-tests.sh asserts this
# test then fails an exact number of cases.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../zpp-41/kyverno.sh
. "$here/../zpp-41/kyverno.sh"
if [ "${KYVERNO_NOOP:-}" = 1 ]; then
  # shellcheck disable=SC2329  # these replace the helpers called below
  kv_classify() { echo admitted; }
  # shellcheck disable=SC2329
  kv_path_ok() { return 0; }
  # shellcheck disable=SC2329
  kv_pod_identity() { return 0; }
  # shellcheck disable=SC2329
  kv_tunnels() { :; }
  # shellcheck disable=SC2329
  kv_webhook_lines() { cat > /dev/null; }
  # shellcheck disable=SC2329
  kv_pod() { :; }
fi
T=$(mktemp -d) || exit 2
trap 'rm -rf "$T"' EXIT
fails=0; n=0
eq_case() { local name=$1 want=$2 got; shift 2; n=$((n + 1)); got=$("$@")
  if [ "$got" = "$want" ]; then echo "PASS  $name"; else echo "FAIL  $name: got '$got', want '$want'"; fails=$((fails + 1)); fi; }
pass_case() { local name=$1; shift; n=$((n + 1))
  if out=$("$@"); then echo "PASS  $name"; else echo "FAIL  $name: rejected ($out)"; fails=$((fails + 1)); fi; }
fail_case() { local name=$1 why=$2; shift 2; n=$((n + 1))
  if out=$("$@"); then echo "FAIL  $name: accepted"; fails=$((fails + 1))
  elif [[ $out != *"$why"* ]]; then echo "FAIL  $name: wrong reason ($out)"; fails=$((fails + 1))
  else echo "PASS  $name (rejected: $why)"; fi; }
put() { printf '%s\n' "$2" > "$T/$1"; }

echo "== kv_classify"
put ok 'pod/x created (server dry run)'
put deny 'Error from server: admission webhook "ivpol.validate.kyverno.svc-fail" denied the request: image verification failed'
put psa 'Error from server (Forbidden): pods "x" is forbidden: violates PodSecurity "restricted:latest": privileged'
put down 'Error from server (InternalError): Internal error occurred: failed calling webhook "ivpol.validate.kyverno.svc-fail": no endpoints available for service "kyverno-svc"'
put auth 'error: You must be logged in to the server (Unauthorized)'
eq_case "exit 0 is admitted" admitted kv_classify 0 "$T/ok"
eq_case "a webhook denial is the policy" policy kv_classify 1 "$T/deny"
eq_case "Pod Security is not the policy" podsecurity kv_classify 1 "$T/psa"
eq_case "an unreachable webhook is down (fail closed)" down kv_classify 1 "$T/down"
eq_case "an expired login is other, never a refusal" other kv_classify 1 "$T/auth"

echo "== kv_pod"
n=$((n + 1)); if [ "$(kv_pod ns p img | grep -c 'initContainers')" = 0 ] && kv_pod ns p img | grep -q 'image: "img"'; then echo "PASS  pod without init container"
else echo "FAIL  kv_pod without init"; fails=$((fails + 1)); fi
n=$((n + 1)); if kv_pod ns p img init other | grep -q 'image: "other"' && kv_pod ns p img | grep -q 'runAsNonRoot: true'; then echo "PASS  pod with init container, restricted settings"
else echo "FAIL  kv_pod with init"; fails=$((fails + 1)); fi

echo "== kv_tunnels and kv_path_ok"
K="192.0.2.$((7))"; O="192.0.2.$((9))"
B=$KV_LAYER_BUCKET; U=$KV_TUF
log() { local ip=$1; shift; for l in "$@"; do echo "1700000000.000 12 $ip $l"; done; }
log "$K" "TCP_TUNNEL/200 5000 CONNECT $U:443 - HIER_DIRECT/x -" "TCP_TUNNEL/200 9000 CONNECT $B:443 - HIER_DIRECT/x -" \
  "TCP_TUNNEL/200 9000 CONNECT $B:443 - HIER_DIRECT/x -" > "$T/good.log"
log "$O" "TCP_TUNNEL/200 100 CONNECT github.com:443 - HIER_DIRECT/x -" >> "$T/good.log"
kv_tunnels "$T/good.log" "$K" > "$T/good.t"
eq_case "tunnels of one client, counted" "$B:443 TCP_TUNNEL/200 2
$U:443 TCP_TUNNEL/200 1" cat "$T/good.t"
pass_case "TUF and the layer bucket only: path ok" kv_path_ok "$T/good.t"
kv_tunnels "$T/good.log" "$O" > "$T/other.t"
fail_case "another client's tunnels are not Kyverno's" "no tunnel to $U" kv_path_ok "$T/other.t"
: > "$T/empty.t"
fail_case "no tunnel at all" "no tunnel from Kyverno" kv_path_ok "$T/empty.t"
grep -v "$U" "$T/good.t" > "$T/notuf.t"
fail_case "no TUF tunnel" "no tunnel to $U" kv_path_ok "$T/notuf.t"
grep -v "$B" "$T/good.t" > "$T/nobucket.t"
fail_case "no layer bucket tunnel" "no tunnel to ECR's layer bucket" kv_path_ok "$T/nobucket.t"
sed 's/TCP_TUNNEL/TCP_TUNNEL_ABORTED/' "$T/good.t" > "$T/aborted.t"
pass_case "tunnels closed by the client (TCP_TUNNEL_ABORTED/200) count" kv_path_ok "$T/aborted.t"
sed "s|^$B:443 TCP_TUNNEL/200|$B:443 TCP_TUNNEL/503|" "$T/good.t" > "$T/b503.t"
fail_case "a layer bucket tunnel that failed (503) is not a tunnel" "no tunnel to ECR's layer bucket" kv_path_ok "$T/b503.t"
{ cat "$T/good.t"; echo "other-bucket.s3.amazonaws.com:443 TCP_DENIED_ABORTED/403 1"; } > "$T/denied.t"
fail_case "squid refused something" "squid refused" kv_path_ok "$T/denied.t"
{ cat "$T/good.t"; echo "api.ecr.us-east-1.amazonaws.com:443 TCP_TUNNEL/200 3"; } > "$T/ecr.t"
fail_case "ECR through squid, not the endpoints" "not the interface endpoints" kv_path_ok "$T/ecr.t"
{ cat "$T/good.t"; echo "rekor.sigstore.dev:443 TCP_TUNNEL/200 1"; } > "$T/extra.t"
fail_case "a name not on Kyverno's list" "not on Kyverno's list" kv_path_ok "$T/extra.t"

echo "== kv_webhook_lines"
cat > "$T/wh.json" <<'J'
{"items":[{"kind":"ValidatingWebhookConfiguration","metadata":{"name":"kyverno-resource-validating-webhook-cfg"},
 "webhooks":[{"name":"ivpol.validate.kyverno.svc-fail","failurePolicy":"Fail",
  "namespaceSelector":{"matchExpressions":[{"key":"kubernetes.io/metadata.name","operator":"In","values":["inventory","notification"]}]},
  "rules":[{"resources":["pods"]},{"resources":["pods/ephemeralcontainers"]}],
  "clientConfig":{"service":{"namespace":"kyverno","name":"kyverno-svc","path":"/ivpol"}},"matchConditions":[{"name":"m1"}]}]},
 {"kind":"MutatingWebhookConfiguration","metadata":{"name":"kyverno-policy-mutating-webhook-cfg"},
 "webhooks":[{"name":"mutate-policy.kyverno.svc","failurePolicy":"Ignore","rules":[{"resources":["policies"]}],
  "clientConfig":{"service":{"namespace":"kyverno","name":"kyverno-svc"}}}]}]}
J
kv_webhook_lines < "$T/wh.json" > "$T/wh.txt"
eq_case "one line per webhook, sorted, with what decides admission" "M kyverno-policy-mutating-webhook-cfg | mutate-policy.kyverno.svc | Ignore | ns= | policies | svc=kyverno/kyverno-svc | mc=
V kyverno-resource-validating-webhook-cfg | ivpol.validate.kyverno.svc-fail | Fail | ns=kubernetes.io/metadata.name In inventory,notification | pods;pods/ephemeralcontainers | svc=kyverno/kyverno-svc/ivpol | mc=m1" cat "$T/wh.txt"
jq '.items[0].webhooks[0].failurePolicy = "Ignore"' "$T/wh.json" | kv_webhook_lines > "$T/wh2.txt"
n=$((n + 1)); if ! cmp -s "$T/wh.txt" "$T/wh2.txt"; then echo "PASS  a failure policy change shows as a difference"
else echo "FAIL  a changed failure policy was not seen"; fails=$((fails + 1)); fi
jq '.items = [.items[1]]' "$T/wh.json" | kv_webhook_lines > "$T/wh3.txt"
n=$((n + 1)); if ! cmp -s "$T/wh.txt" "$T/wh3.txt"; then echo "PASS  a deleted webhook shows as a difference"
else echo "FAIL  a deleted webhook was not seen"; fails=$((fails + 1)); fi

echo "== kv_pod_identity"
uri="http://169.254.170.$((23))/v1/credentials"
jq -n --arg u "$uri" '{spec: {containers: [{name: "kyverno", env: [
  {name: "AWS_CONTAINER_CREDENTIALS_FULL_URI", value: $u},
  {name: "AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE", value: "/var/run/secrets/pods.eks.amazonaws.com/serviceaccount/eks-pod-identity-token"}]}]}}' > "$T/pi.json"
pass_case "Pod Identity URI and token file, no pull Secret" kv_pod_identity "$T/pi.json"
jq '.spec.containers[0].env |= map(select(.name != "AWS_CONTAINER_CREDENTIALS_FULL_URI"))' "$T/pi.json" > "$T/pi-nouri.json"
fail_case "no credentials URI" "no Pod Identity credentials URI" kv_pod_identity "$T/pi-nouri.json"
jq --arg u "http://169.254.169.$((254))/latest/meta-data/" '.spec.containers[0].env[0].value = $u' "$T/pi.json" > "$T/pi-imds.json"
fail_case "the instance metadata address is not Pod Identity" "no Pod Identity credentials URI" kv_pod_identity "$T/pi-imds.json"
jq '.spec.containers[0].env |= map(select(.name != "AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE"))' "$T/pi.json" > "$T/pi-notoken.json"
fail_case "no token file" "no Pod Identity token file" kv_pod_identity "$T/pi-notoken.json"
jq '.spec.imagePullSecrets = [{name: "ecr-pull"}]' "$T/pi.json" > "$T/pi-secret.json"
fail_case "an image pull Secret" "image pull Secret" kv_pod_identity "$T/pi-secret.json"
jq '.spec.containers[0].name = "other"' "$T/pi.json" > "$T/pi-other.json"
fail_case "the settings on another container only" "no Pod Identity credentials URI" kv_pod_identity "$T/pi-other.json"

echo
[ "$fails" -eq 0 ] && { echo "test-kyverno: $n passed"; exit 0; }
echo "test-kyverno: $fails of $n failed"; exit 1
