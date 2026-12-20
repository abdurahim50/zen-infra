# shellcheck shell=bash
# Shared helpers for the ZPP-41 session (runbook:
# docs/runbooks/kyverno-session.md): the ZPP-100 session (strict mode,
# platform policies, IMDS proofs, Argo CD over HTTPS with the read-only
# GitHub App through the egress proxy), run again as a full regression with
# Kyverno admission control in front of the application namespaces (ADR-011):
# S4 installs Kyverno, its guard and the signed-image policy before Argo CD
# creates any workload, and a session-only PolicyException lets the named
# probe pods (public images) run; S7k proves the policy, its credentials and
# network path, the guard and fail-closed on EKS. Copied from zpp-100;
# kyverno.sh holds the Kyverno helpers (tested by tests/test-kyverno.sh).
# zpp-91's plan.sh and netpol.sh are used from there, unchanged. The database
# SQL and the output checks are those of zpp-73 (sql/, checks.sh), tested in
# CI against PostgreSQL by tests/test-sql.sh. Sourced by every stage. Same
# rules as zpp-70: stop on the first unexpected result; the master password
# is only in a shell variable and on stdin; nothing on screen carries an
# account ID, IP or host (every display goes through show, say or mask).
set -uo pipefail

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)"
# shellcheck source=../lib/mask.sh
. "$LIB_DIR/mask.sh"
# shellcheck source=../lib/identity.sh
. "$LIB_DIR/identity.sh"
# shellcheck source=../zpp-73/checks.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../zpp-73" && pwd)/checks.sh"
# shellcheck source=../zpp-91/netpol.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../zpp-91" && pwd)/netpol.sh"
# shellcheck source=../zpp-91/plan.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../zpp-91" && pwd)/plan.sh"
# shellcheck source=kyverno.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/kyverno.sh"
# shellcheck disable=SC2034  # used by the stages that source this file
SQL="$(cd "$(dirname "${BASH_SOURCE[0]}")/../zpp-73" && pwd)/sql"

# Second layer: the whole stage runs through mask; the exit code is kept.
if [ -z "${ZPP_MASKED:-}" ]; then
  export ZPP_MASKED=1
  bash "$0" "$@" 2>&1 | mask
  exit "${PIPESTATUS[0]}"
fi

P="${ZPP_SESSION_DIR:-$HOME/zpp-proof/zpp41}"
EV="$P/evidence"
STATE="$P/state.env"
# shellcheck disable=SC2034  # used by the stages that source this file
INFRA="${ZPP_INFRA_DIR:-$HOME/code/DevSecOps-Project/zen-infra}"
# shellcheck disable=SC2034
GITOPS="${ZPP_GITOPS_DIR:-$HOME/code/DevSecOps-Project/zen-gitops}"
# shellcheck disable=SC2034
BACKEND="${ZPP_BACKEND_DIR:-$HOME/code/DevSecOps-Project/zen-pharma-backend}"
# shellcheck disable=SC2034
REPO=abdurahim50/zen-infra
# The deployment rejected at the dev gate when zen-infra #63 merged (d053fe7,
# ZPP-107: the ECR interface endpoints and Kyverno's read-only Pod Identity
# role), re-run here (GitHub allows re-runs for 30 days after the run
# started: until about January 18). Its review job planned dev at 68 to add
# and shared at no changes; S1 checks both again before the approval. No
# infrastructure change since (#64 and #65 touched bootstrap/ and docs/):
# S1 proves it. GITOPS_COMMIT: the zen-gitops merge of PR #24 (ZPP-41 step
# 3: the proxy split, the guard); S0 refuses a placeholder.
# shellcheck disable=SC2034
RERUN_ID=50563198599
# shellcheck disable=SC2034
INFRA_COMMIT=d053fe7
# shellcheck disable=SC2034
GITOPS_COMMIT=b122027
# shellcheck disable=SC2034
GITOPS_REPO=abdurahim50/zen-gitops
# The value equals the AppProject's repo (ZPP-99).
# shellcheck disable=SC2034
GITOPS_URL=https://github.com/abdurahim50/zen-gitops.git
# The GitHub App (ZPP-99): key and IDs on this machine only, never printed.
# shellcheck disable=SC2034
APP_DIR="$HOME/.config/zen-pharma"
# shellcheck disable=SC2034
PROXY_URL=http://squid.egress-proxy.svc.cluster.local:3128
# shellcheck disable=SC2034
PROXY_HOSTPORT=squid.egress-proxy.svc.cluster.local:3128
# Kyverno's own squid port (ZPP-41 step 3, ADR-010 amendment).
# shellcheck disable=SC2034
KYVERNO_PROXY_URL=http://squid.egress-proxy.svc.cluster.local:3129
# The probe pods S5 and S7 create in inventory (public images): the only
# names the session PolicyException admits (S4), with PG_IMAGE and
# AWSCLI_IMAGE only. psa-probe is refused by Pod Security either way.
# shellcheck disable=SC2034
PROBE_PODS=c-inventory,c-migrate,c-default,l-inv-ok,l-mig-ok,l-inv-as-owner,l-mig-as-runtime,privs,invprobe,psa-probe
# shellcheck disable=SC2034
DEV_ADD=68
export AWS_PROFILE=zpp-admin AWS_REGION=us-east-1
mkdir -p "$EV"
touch "$STATE"
# shellcheck source=/dev/null
. "$STATE"
# shellcheck source=/dev/null
[ -f "$P/local.env" ] && . "$P/local.env"

stop()  { say "STOP: $*"; echo "Stop rule: not understood in 15 min, or past 2 h 30 since S1 -> run S9-destroy.sh."; exit 1; }
pass()  { say "PASS  $*"; }
save()  { echo "$1=$(printf '%q' "$2")" >> "$STATE"; eval "$1=$(printf '%q' "$2")"; }
now()   { date -u +%Y-%m-%dT%H:%M:%SZ; }
elapsed() { [ -n "${SESSION_START_EPOCH:-}" ] && echo "session time: $(( ($(date +%s) - SESSION_START_EPOCH) / 60 )) min of 150"; }

same_network() {
  check_network "$P/session-ip.hash" > /dev/null || stop "public IP differs from the one allowed at S1: go back to that network, or run S9-destroy.sh"
}

need_cluster() {
  same_network
  [ -n "${PGHOST:-}" ] && [ -n "${SECRET_ARN:-}" ] || stop "cluster values missing: run S2 first"
  kubectl get nodes > /dev/null 2>&1 || stop "kubectl cannot reach the cluster"
  # shellcheck source=/dev/null
  . "$HOME/zpp-proof/images.env"
}

# admin_sql "<sql>": as pharma_admin in the dbadmin pod; password on stdin only.
admin_sql() {
  local pw rc
  pw=$(aws secretsmanager get-secret-value --secret-id "$SECRET_ARN" \
        --query SecretString --output text | jq -r .password) || { unset pw; return 1; }
  [ -n "$pw" ] && [ "$pw" != null ] || { unset pw; echo "no password in secret" >&2; return 1; }
  # shellcheck disable=SC2016  # $1 and $PGPASSWORD expand in the pod
  printf '%s\n' "$pw" | kubectl -n dbadmin exec -i dbadmin -- sh -c \
    'read -r PGPASSWORD; export PGPASSWORD; psql "host='"$PGHOST"' port=5432 dbname=pharmadb user=pharma_admin sslmode=verify-full sslrootcert=/certs/global-bundle.pem" -v ON_ERROR_STOP=1 -Atc "$1"' sh "$1"
  rc=$?
  unset pw
  return $rc
}

# probe <name> <service-account> <db-user> <mode: caller|login|privs>
# Runs in the inventory namespace, so it must pass Pod Security "restricted".
# Default-deny applies to it too: the chart allows DNS, the database and the
# Pod Identity agent; the session-only policy from S4 adds 443 for STS, for
# pods labelled zen-pharma.io/probe=true only.
# The service account's own automountServiceAccountToken setting applies.
probe() {
  kubectl -n inventory delete pod "$1" --ignore-not-found --wait=true > /dev/null
  kubectl apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: inventory, labels: {zen-pharma.io/probe: "true"}}
spec:
  serviceAccountName: $2
  restartPolicy: Never
  securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, seccompProfile: {type: RuntimeDefault}}
  volumes:
  - {name: shared, emptyDir: {medium: Memory}}
  - {name: home, emptyDir: {}}
  - {name: ca, configMap: {name: probe-rds-ca}}
  - {name: scripts, configMap: {name: probe-scripts}}
  initContainers:
  - name: token
    image: ${AWSCLI_IMAGE}
    env: [{name: HOME, value: /home/probe}, {name: AWS_REGION, value: ${AWS_REGION}}, {name: PGHOST, value: ${PGHOST}}, {name: PGUSER, value: $3}, {name: MODE, value: $4}]
    # Strict mode starts a new pod denied until its policies apply (ADR-008
    # amendment): wait before the first call.
    command: ["sh", "-c", "sleep 20 && aws sts get-caller-identity --query Arn --output text > /shared/caller && { [ \"\$MODE\" = caller ] || aws rds generate-db-auth-token --hostname \$PGHOST --port 5432 --region \$AWS_REGION --username \$PGUSER > /shared/token; }"]
    securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}}
    volumeMounts: [{name: shared, mountPath: /shared}, {name: home, mountPath: /home/probe}]
  containers:
  - name: psql
    image: ${PG_IMAGE}
    env: [{name: PGHOST, value: ${PGHOST}}, {name: PGUSER, value: $3}, {name: MODE, value: $4}]
    command: ["sh", "-c"]
    args:
    - |
      echo "caller: \$(cat /shared/caller)"
      [ "\$MODE" = caller ] && exit 0
      export PGPASSWORD="\$(cat /shared/token)"
      CONN="host=\$PGHOST port=5432 dbname=pharmadb user=\$PGUSER sslmode=verify-full sslrootcert=/certs/global-bundle.pem"
      if [ "\$MODE" = login ]; then
        psql "\$CONN" -v ON_ERROR_STOP=1 -Atc "SELECT current_user, ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()"
      else
        sh /scripts/privs.sh
      fi
    securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}}
    volumeMounts: [{name: shared, mountPath: /shared, readOnly: true}, {name: ca, mountPath: /certs, readOnly: true}, {name: scripts, mountPath: /scripts, readOnly: true}]
YAML
}

pod_phase() { kubectl -n inventory get pod "$1" -o jsonpath='{.status.phase}' 2>/dev/null; }
wait_done() {  # Succeeded | Failed | InitFailed | Timeout, max $2 seconds
  local t=0 ph init
  while [ "$t" -lt "$2" ]; do
    init=$(kubectl -n inventory get pod "$1" -o jsonpath='{.status.initContainerStatuses[0].state.terminated.exitCode}' 2>/dev/null)
    [ -n "$init" ] && [ "$init" != 0 ] && { echo "InitFailed"; return 0; }
    ph=$(pod_phase "$1")
    case "$ph" in Succeeded|Failed) echo "$ph"; return 0;; esac
    sleep 5; t=$((t + 5))
  done
  echo "Timeout"
}

# kv_dry <namespace> <name> <image> [init <image>]: ask the API server to
# create a restricted pod with a server-side dry run (admission decides,
# nothing runs); prints kv_classify's word. The answer is in $P/kv-dry.out.
kv_dry() {
  local rc
  kv_pod "$@" | kubectl create --dry-run=server --request-timeout=60s -f - > "$P/kv-dry.out" 2>&1; rc=$?
  kv_classify "$rc" "$P/kv-dry.out"
}
# kv_expect <want> <max seconds> <kv_dry args...>: poll every 5 s until the
# answer is <want>; on failure prints what came instead (masked, short).
kv_expect() {
  local want=$1 lim=$2 t=0 got; shift 2
  while :; do
    got=$(kv_dry "$@"); [ "$got" = "$want" ] && return 0
    [ "$t" -ge "$lim" ] && break; sleep 5; t=$((t + 5))
  done
  echo "$got ($(head -2 "$P/kv-dry.out" | mask | cut -c1-220 | paste -sd' '))"; return 1
}

# shellcheck source=../zpp-87/keys.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../zpp-87" && pwd)/keys.sh"
app() { kubectl -n argocd get application "$1" -o jsonpath="$2" 2> /dev/null; }

# mode_is <standard|strict> <evidence prefix>: the vpc-cni network policy mode
# as EKS reports it (add-on configuration) and as aws-node runs it (the
# NETWORK_POLICY_ENFORCING_MODE value in its containers), after the DaemonSet
# has rolled out (ADR-008 amendment, ZPP-91). Prints the reason on failure.
mode_is() {
  local want=$1 ev=$2 got
  aws eks describe-addon --cluster-name "$CLUSTER" --addon-name vpc-cni --query 'addon.configurationValues' --output text > "$ev-config.json" 2>&1 \
    || { echo "describe-addon vpc-cni failed"; return 1; }
  jq -e '.enableNetworkPolicy == "true"' "$ev-config.json" > /dev/null 2>&1 || { echo "enableNetworkPolicy is not \"true\""; return 1; }
  got=$(jq -r '.env.NETWORK_POLICY_ENFORCING_MODE // "unset"' "$ev-config.json" 2> /dev/null)
  [ "$got" = "$want" ] || { echo "add-on mode is $got, not $want"; return 1; }
  kubectl -n kube-system rollout status ds/aws-node --timeout=300s > /dev/null 2>&1 || { echo "aws-node not rolled out"; return 1; }
  kubectl -n kube-system get ds aws-node -o json > "$ev-aws-node.json" || { echo "cannot read aws-node"; return 1; }
  got=$(jq -r '[.spec.template.spec.containers[].env // [] | .[] | select(.name == "NETWORK_POLICY_ENFORCING_MODE") | .value] | unique | join(",")' "$ev-aws-node.json")
  [ "$got" = "$want" ] || { echo "aws-node runs with NETWORK_POLICY_ENFORCING_MODE=${got:-unset}, not $want"; return 1; }
}
