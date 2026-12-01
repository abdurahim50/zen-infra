# shellcheck shell=bash
# Shared helpers for the ZPP-70 session (runbook: docs/runbooks/pod-identity-db-login-proof.md).
# Sourced by S0 to S8. Rules: stop on the first unexpected result; every exit
# code is checked on its own line; the master password is only ever in a
# shell variable and on stdin, never printed, logged or put in a file.
# Nothing shown on screen carries an account ID, IP or host (ZPP-74): every
# display goes through show, say or mask from ../lib/mask.sh.
set -uo pipefail

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../lib" && pwd)"
# shellcheck source=../lib/mask.sh
. "$LIB_DIR/mask.sh"
# shellcheck source=../lib/identity.sh
. "$LIB_DIR/identity.sh"

# Second layer: run the whole stage with stdout and stderr through mask, so an
# unexpected error message (for example an AWS CLI error that quotes the
# caller ARN) is masked too. The stage's exit code is kept.
if [ -z "${ZPP_MASKED:-}" ]; then
  export ZPP_MASKED=1
  bash "$0" "$@" 2>&1 | mask
  exit "${PIPESTATUS[0]}"
fi

# Session data lives outside the repository: evidence, state and local.env.
P="${ZPP_SESSION_DIR:-$HOME/zpp-proof/zpp70}"
EV="$P/evidence"
STATE="$P/state.env"
# shellcheck disable=SC2034  # INFRA, REPO and RERUN_ID are used by the stages that source this file
INFRA="${ZPP_INFRA_DIR:-$HOME/code/DevSecOps-Project/zen-infra}"
# shellcheck disable=SC2034
REPO=abdurahim50/zen-infra
# shellcheck disable=SC2034
RERUN_ID=45466484896
DB_ID=zen-pharma-dev-postgres
export AWS_PROFILE=zpp-admin AWS_REGION=us-east-1
mkdir -p "$EV"
touch "$STATE"
# shellcheck source=/dev/null
. "$STATE"
# local.env (never committed): EXPECTED_ACCOUNT_ID for check_identity.
# shellcheck source=/dev/null
[ -f "$P/local.env" ] && . "$P/local.env"

stop()  { say "STOP: $*"; echo "Stop rule: not understood in 15 min, or past 2 h 30 since S1 -> run S8 (destroy)."; exit 1; }
pass()  { say "PASS  $*"; }
save()  { echo "$1=$(printf '%q' "$2")" >> "$STATE"; eval "$1=$(printf '%q' "$2")"; }   # persist for later stages
now()   { date -u +%Y-%m-%dT%H:%M:%SZ; }
elapsed() { [ -n "${SESSION_START_EPOCH:-}" ] && echo "session time: $(( ($(date +%s) - SESSION_START_EPOCH) / 60 )) min of 150"; }

same_network() {  # silent unless it stops; the IP is never printed
  check_network "$P/session-ip.hash" > /dev/null || stop "public IP differs from the one allowed at S1 (network changed): go back to that network, or run S8"
}

need_cluster() {
  same_network
  [ -n "${PGHOST:-}" ] && [ -n "${SECRET_ARN:-}" ] || stop "cluster values missing: run S2 first"
  kubectl get nodes > /dev/null 2>&1 || stop "kubectl cannot reach the cluster (network changed? see runbook troubleshooting)"
  # shellcheck source=/dev/null
  . "$HOME/zpp-proof/images.env"
}

# admin_sql "<sql>": runs as pharma_admin in the dbadmin pod; password on stdin only.
admin_sql() {
  local pw rc
  pw=$(aws secretsmanager get-secret-value --secret-id "$SECRET_ARN" \
        --query SecretString --output text | jq -r .password) || { unset pw; return 1; }
  [ -n "$pw" ] && [ "$pw" != null ] || { unset pw; echo "no password in secret" >&2; return 1; }
  # shellcheck disable=SC2016  # $1 and $PGPASSWORD expand in the pod, not here
  printf '%s\n' "$pw" | kubectl -n dbadmin exec -i dbadmin -- sh -c \
    'read -r PGPASSWORD; export PGPASSWORD; psql "host='"$PGHOST"' port=5432 dbname=pharmadb user=pharma_admin sslmode=verify-full sslrootcert=/certs/global-bundle.pem" -v ON_ERROR_STOP=1 -Atc "$1"' sh "$1"
  rc=$?
  unset pw
  return $rc
}

# probe <name> <service-account> <db-user> <mode: login|load|privs>  (runbook step 4)
probe() {
  kubectl -n inventory delete pod "$1" --ignore-not-found --wait=true > /dev/null
  kubectl apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: inventory}
spec:
  serviceAccountName: $2
  restartPolicy: Never
  securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, seccompProfile: {type: RuntimeDefault}}
  volumes:
  - {name: shared, emptyDir: {medium: Memory}}
  - {name: home, emptyDir: {}}
  - {name: ca, configMap: {name: rds-ca}}
  - {name: scripts, configMap: {name: z1-script, optional: true}}
  initContainers:
  - name: token
    image: ${AWSCLI_IMAGE}
    env: [{name: HOME, value: /home/probe}, {name: AWS_REGION, value: ${AWS_REGION}}, {name: PGHOST, value: ${PGHOST}}, {name: PGUSER, value: $3}]
    command: ["sh", "-c", "aws sts get-caller-identity --query Arn --output text > /shared/caller && aws rds generate-db-auth-token --hostname \$PGHOST --port 5432 --region \$AWS_REGION --username \$PGUSER > /shared/token"]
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
      export PGPASSWORD="\$(cat /shared/token)"
      CONN="host=\$PGHOST port=5432 dbname=pharmadb user=\$PGUSER sslmode=verify-full sslrootcert=/certs/global-bundle.pem"
      if [ "\$MODE" = login ]; then
        psql "\$CONN" -v ON_ERROR_STOP=1 -Atc "SELECT current_user, ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()"
      elif [ "\$MODE" = privs ]; then
        sh /scripts/z1.sh
      else
        pids=""
        for i in \$(seq 1 40); do
          psql "\$CONN application_name=load\$i" -Atc "SELECT pg_sleep(600)" >/dev/null 2>/tmp/err\$i &
          pids="\$pids \$!"
        done
        ok=0; fail=0
        for p in \$pids; do if wait \$p; then ok=\$((ok+1)); else fail=\$((fail+1)); fi; done
        echo "sessions ok=\$ok failed=\$fail"; cat /tmp/err* 2>/dev/null | sort | uniq -c  # mask-ok: inside the pod; its log is shown through show
      fi
    securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}}
    volumeMounts: [{name: shared, mountPath: /shared, readOnly: true}, {name: ca, mountPath: /certs, readOnly: true}, {name: scripts, mountPath: /scripts, readOnly: true}]
EOF
}

# wait_phase <pod> <Succeeded|Failed|Init:Error> <seconds>: prints the final phase
pod_phase() { kubectl -n inventory get pod "$1" -o jsonpath='{.status.phase}' 2>/dev/null; }
wait_done() {  # wait until the pod is Succeeded or Failed (or init failed), max $2 seconds
  local t=0 ph init
  while [ "$t" -lt "$2" ]; do
    # A failed init container also turns the pod phase to Failed: check it first.
    init=$(kubectl -n inventory get pod "$1" -o jsonpath='{.status.initContainerStatuses[0].state.terminated.exitCode}' 2>/dev/null)
    [ -n "$init" ] && [ "$init" != 0 ] && { echo "InitFailed"; return 0; }
    ph=$(pod_phase "$1")
    case "$ph" in Succeeded|Failed) echo "$ph"; return 0;; esac
    sleep 5; t=$((t + 5))
  done
  echo "Timeout"
}

# mem <start> <end>: FreeableMemory minimum per minute, "timestamp bytes" lines
mem() {
  aws cloudwatch get-metric-statistics --namespace AWS/RDS --metric-name FreeableMemory \
    --dimensions Name=DBInstanceIdentifier,Value="$DB_ID" --start-time "$1" --end-time "$2" \
    --period 60 --statistics Minimum --query 'sort_by(Datapoints,&Timestamp)[].[Timestamp,Minimum]' --output text
}
