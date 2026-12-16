# shellcheck shell=bash
# Shared helpers for the ZPP-39 session (runbook:
# docs/runbooks/netpol-dev-session.md): as the ZPP-88 session, with the vpc-cni
# network policy agent on (ADR-008) and the chart's default-deny
# NetworkPolicies proven on EKS. Built from the ZPP-88 session (deploy-key
# helpers: ../zpp-87/keys.sh; reach checks: netpol.sh); the database SQL and the
# output checks are those of zpp-73 (sql/, checks.sh), tested in CI against
# PostgreSQL by tests/test-sql.sh. Sourced by every stage. Same rules as
# zpp-70: stop on the first unexpected result; the master password is only in
# a shell variable and on stdin; nothing on screen carries an account
# ID, IP or host (every display goes through show, say or mask).
set -uo pipefail

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)"
# shellcheck source=../lib/mask.sh
. "$LIB_DIR/mask.sh"
# shellcheck source=../lib/identity.sh
. "$LIB_DIR/identity.sh"
# shellcheck source=../zpp-73/checks.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../zpp-73" && pwd)/checks.sh"
# shellcheck source=netpol.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/netpol.sh"
# shellcheck disable=SC2034  # used by the stages that source this file
SQL="$(cd "$(dirname "${BASH_SOURCE[0]}")/../zpp-73" && pwd)/sql"

# Second layer: the whole stage runs through mask; the exit code is kept.
if [ -z "${ZPP_MASKED:-}" ]; then
  export ZPP_MASKED=1
  bash "$0" "$@" 2>&1 | mask
  exit "${PIPESTATUS[0]}"
fi

P="${ZPP_SESSION_DIR:-$HOME/zpp-proof/zpp39}"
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
# The deployment rejected at the dev gate when zen-infra #43 merged (2d7ecf4);
# re-run here (GitHub allows re-runs for 30 days after the run started).
# No infrastructure change since: S1 proves it.
# shellcheck disable=SC2034
RERUN_ID=49680149529
# shellcheck disable=SC2034
INFRA_COMMIT=2d7ecf4
# shellcheck disable=SC2034
GITOPS_COMMIT=ac9f7d5
# shellcheck disable=SC2034
GITOPS_REPO=abdurahim50/zen-gitops
# Built with printf so the file holds no user@host text (the identifier check
# would read it as an email address); the value equals the AppProject's repo.
# shellcheck disable=SC2034
printf -v GITOPS_URL '%s@%s' git github.com:abdurahim50/zen-gitops.git
# shellcheck disable=SC2034
DEV_ADD=61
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
    command: ["sh", "-c", "aws sts get-caller-identity --query Arn --output text > /shared/caller && { [ \"\$MODE\" = caller ] || aws rds generate-db-auth-token --hostname \$PGHOST --port 5432 --region \$AWS_REGION --username \$PGUSER > /shared/token; }"]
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

# shellcheck source=../zpp-87/keys.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../zpp-87" && pwd)/keys.sh"
app() { kubectl -n argocd get application "$1" -o jsonpath="$2" 2> /dev/null; }
