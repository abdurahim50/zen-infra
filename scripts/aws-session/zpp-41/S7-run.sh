#!/usr/bin/env bash
# S7 (strict mode, ZPP-91): new inventory pods start under strict and become
# ready; hardening as admitted; runtime privileges; smoke test; IAM sessions
# over TLS; the NetworkPolicies enforced (control pod allowed everything;
# inventory pod judged at T45 and at T0, where strict must close the start-up
# window; a pod in argocd, ZPP-90); IMDS hop limit where policy allows the
# path; Pod Security refuses a privileged pod; Argo CD self-heal and the
# AppProject refusals. Probes and port-forward come from the node.
# ZPP-100 adds the egress proxy on EKS (ZPP-98, ZPP-99, ADR-010): a pod
# labelled as the repo server opens tunnels through the proxy to the two
# listed names only, and reaches nothing directly; another argocd pod cannot
# reach the proxy; squid logs the refusals.
# ZPP-41: the same checks with Kyverno enforcing in inventory; the probe
# pods run under the session PolicyException (S4). Kyverno's own proofs are
# in S7k.
# ZPP-102: safe to run again. The privilege probe skips the session item if
# it exists, and the smoke test checks the quantity it read first, plus 5.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S6_DONE:-}" ] || stop "run S6 first"
need_cluster
[ "$(kubectl -n inventory get deploy inventory -o jsonpath='{.metadata.labels.argocd\.argoproj\.io/instance}{.metadata.annotations.argocd\.argoproj\.io/tracking-id}' 2> /dev/null)" != "" ] \
  || stop "the inventory Deployment is not tracked by Argo CD"
# Strict mode (ZPP-91): the running pods started in standard. Delete them so
# the ReplicaSet starts new ones under strict (no spec change, so Argo CD sees
# nothing to heal): they start denied, then must reach the database and the
# Pod Identity agent once their policies apply, and pass their probes.
old=$(kubectl -n inventory get pod -l app.kubernetes.io/name=inventory -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort | paste -sd,)
[ -n "$old" ] || stop "no inventory pods to replace"
kubectl -n inventory delete pod -l app.kubernetes.io/name=inventory --wait=true > /dev/null || stop "delete inventory pods"
ok=no; for _ in $(seq 1 60); do
  new=$(kubectl -n inventory get pod -l app.kubernetes.io/name=inventory -o jsonpath='{range .items[?(@.status.containerStatuses[0].ready==true)]}{.metadata.name}{"\n"}{end}' | sort | paste -sd,)
  [ -n "$new" ] && [ "$new" != "$old" ] && { ok=yes; break; }; sleep 5
done
if [ "$ok" != yes ] || ! kubectl -n inventory rollout status deploy/inventory --timeout=60s > /dev/null 2>&1; then
  kubectl -n inventory logs -l app.kubernetes.io/name=inventory --tail=40 > "$EV/07-app.log" 2>&1; show "$EV/07-app.log"
  stop "new inventory pods not ready under strict mode within 5 minutes"
fi
pass "new inventory pods started under strict mode and became ready (probes from the node; database and Pod Identity once policies applied)"
spec=$(kubectl -n inventory get deploy/inventory -o jsonpath='{.spec.template.spec.securityContext.runAsUser},{.spec.template.spec.containers[0].securityContext.readOnlyRootFilesystem},{.spec.template.spec.containers[0].securityContext.allowPrivilegeEscalation},{.spec.template.spec.serviceAccountName}')
[ "$spec" = "65532,true,false,inventory" ] || stop "hardening differs: $spec"
pod=$(kubectl -n inventory get pod -l app.kubernetes.io/name=inventory -o jsonpath='{.items[0].metadata.name}')
[ -z "$(kubectl -n inventory get pod "$pod" -o jsonpath='{.spec.containers[0].volumeMounts[?(@.mountPath=="/var/run/secrets/kubernetes.io/serviceaccount")].name}')" ] || stop "an API token is mounted"
pass "uid 65532, read-only root, no escalation, SA inventory, no API token"

echo "== runtime privileges (svc_inventory over IAM)"
probe privs inventory svc_inventory privs > /dev/null || stop "probe privs"
[ "$(wait_done privs 180)" = Succeeded ] || { kubectl -n inventory logs privs --all-containers 2>&1 | mask; stop "privilege probe failed"; }
kubectl -n inventory logs privs -c psql > "$EV/07-privs.txt" 2>&1; show "$EV/07-privs.txt"
want="R1 rc=0 sqlstate=none
R2 rc=0 sqlstate=none
R3 rc=1 sqlstate=42501
R4 rc=1 sqlstate=42501
R5 rc=1 sqlstate=42501
R6 rc=1 sqlstate=42501"
[ "$(grep '^R' "$EV/07-privs.txt")" = "$want" ] || stop "runtime privileges differ (record this as a finding)"
pass "SELECT and INSERT work; ALTER, CREATE, DELETE on stock history and DROP refused with 42501"

echo "== smoke test through the Service"
kubectl -n inventory port-forward svc/inventory 18080:80 > /dev/null 2>&1 & pf=$!; sleep 4
id=$(curl -fsS -m 10 http://localhost:18080/api/inventory/items | jq -r '.. | objects | select(.sku? == "ZPP73-1") | .id' | head -1)
before=$(curl -fsS -m 10 "http://localhost:18080/api/inventory/items/${id:-0}" | jq -r '.quantity // empty')
code=$(curl -s -o /dev/null -w '%{http_code}' -m 10 -H 'Content-Type: application/json' -d '{"delta":5,"reason":"ZPP-77 session smoke test"}' "http://localhost:18080/api/inventory/items/${id:-0}/adjustments")
qty=$(curl -fsS -m 10 "http://localhost:18080/api/inventory/items/${id:-0}" | jq -r '.quantity // empty')
kill "$pf" 2>/dev/null
echo "item id ${id:-none}; quantity before ${before:-none}; POST $code; quantity ${qty:-none}" | tee "$EV/07-smoke.txt" > /dev/null; show "$EV/07-smoke.txt"
[ -n "$id" ] && [[ $before =~ ^[0-9]+$ ]] && [ "$before" -ge 10 ] && [ "$code" = 201 ] && [ "$qty" = "$((before + 5))" ] || stop "smoke test failed"
pass "GET finds the item; POST adjustment 201; quantity $before + 5 = $qty"

echo "== the application's own database sessions"
admin_sql "$(< "$SQL/s7-sessions.sql")" > "$EV/07-sessions.txt" 2>&1 \
  || { show "$EV/07-sessions.txt"; stop "sessions query"; }
show "$EV/07-sessions.txt"
why=$(check_sessions "$EV/07-sessions.txt") || stop "$why (pool max 5)"
pass "the pool logs in as svc_inventory over TLS, within its limit of 5"

echo "== NetworkPolicies enforced in strict mode (ZPP-39, ZPP-90, ZPP-91; ADR-008)"
# Targets (names, ports): the database by its host name (proves DNS too), the
# Pod Identity agent, a public endpoint, GitHub SSH, the API server (the
# kubernetes Service), the instance metadata service, and Argo CD's metrics
# Service, whose own policy accepts every namespace. Addresses are built here
# so the public repository holds no IP literal. Test pods get names with
# unique prefixes: the VPC CNI keys a standalone pod by its name up to the
# last hyphen (ADR-008 amendment).
printf -v IMDS '%s.%s.%s.%s' 169 254 169 254
printf -v PODID '%s.%s.%s.%s' 169 254 170 23
T_DB="db:$PGHOST:5432"; T_PODID="pod-identity:$PODID:80"; T_NET="internet:checkip.amazonaws.com:443"
T_IMDS="imds:$IMDS:80"; T_NS="other-ns:argocd-metrics.argocd.svc.cluster.local:8082"
T_GIT="github:github.com:22"; T_API="api:$API_IP:443"
T_PX="proxy:squid.egress-proxy.svc.cluster.local:3128"

# reach_pod <ns> <name> <labels> <wait> <targets...>: a new pod runs reach.sh
# at T0 and again after <wait> seconds (T1); prints the log into $EV/07-<name>.txt
reach_pod() {
  local ns=$1 name=$2 labels=$3 w=$4; shift 4
  local args; args=$(printf '"%s", ' "$@"); args=${args%, }
  kubectl -n "$ns" create configmap reach-script --from-file=reach.sh="$(cd "$(dirname "$0")" && pwd)/reach.sh" --dry-run=client -o yaml \
    | kubectl apply -f - > /dev/null || stop "reach script in $ns"
  kubectl -n "$ns" delete pod "$name" --ignore-not-found --wait=true > /dev/null
  kubectl apply -f - > /dev/null <<YAML || stop "$name pod"
apiVersion: v1
kind: Pod
metadata: {name: $name, namespace: $ns, labels: {$labels}}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 70, runAsGroup: 70, seccompProfile: {type: RuntimeDefault}}
  volumes: [{name: scripts, configMap: {name: reach-script}}]
  containers:
  - name: reach
    image: ${PG_IMAGE}
    command: ["sh", "-c", "echo T0; sh /scripts/reach.sh \"\$@\"; sleep $w; echo T1; sh /scripts/reach.sh \"\$@\"", "reach", $args]
    securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
    volumeMounts: [{name: scripts, mountPath: /scripts, readOnly: true}]
YAML
  kubectl -n "$ns" wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$name" --timeout=240s > /dev/null 2>&1 \
    || { kubectl -n "$ns" describe pod "$name" 2>&1 | tail -15 | mask; stop "$name did not finish"; }
  kubectl -n "$ns" logs "$name" > "$EV/07-$name.txt" 2>&1
  kubectl -n "$ns" delete pod "$name" --wait=false > /dev/null 2>&1
  show "$EV/07-$name.txt"
  awk '/^T0$/{f=1; next} /^T1$/{f=0} f' "$EV/07-$name.txt" > "$EV/07-$name-t0.txt"
  awk '/^T1$/{f=1; next} f' "$EV/07-$name.txt" > "$EV/07-$name-t1.txt"
}

# 1. Control: a pod in dbadmin whose session policy allows any egress. Every
#    target must answer there (after 30 s), or a "timeout" below proves nothing.
reach_pod dbadmin ctlprobe 'zen-pharma.io/control: "true"' 30 "$T_DB" "$T_NET" "$T_NS" "$T_GIT" "$T_API"
why=$(check_reach "$EV/07-ctlprobe-t1.txt" "db=open internet=open other-ns=open github=open api=open") \
  || stop "control: $why (every target must answer from a pod allowed everything)"
pass "control (allowed everything): database, internet, Argo CD metrics, GitHub SSH and the API server all answer"

# 2. Inventory: a new pod with only the chart's policies. Strict mode must
#    close the start-up window: at T0 neither the internet nor IMDS may answer.
reach_pod inventory invprobe 'zen-pharma.io/test: netpol' 45 "$T_DB" "$T_PODID" "$T_NET" "$T_IMDS" "$T_NS"
want="db=open pod-identity=open internet=timeout imds=timeout other-ns=timeout"
why=$(check_reach "$EV/07-invprobe-t1.txt" "$want") \
  || stop "inventory after 45 s: $why (enforcement missing for that flow: record it on ZPP-91; do not change the policies by hand)"
pass "inventory after 45 s: database and Pod Identity agent open; internet, instance metadata and another namespace dropped"
[ "$(grep -c '=' "$EV/07-invprobe-t0.txt")" = 5 ] || stop "inventory at start: expected 5 result lines at T0"
grep -qE '^(internet|imds)=open$' "$EV/07-invprobe-t0.txt" \
  && stop "inventory at start: $(paste -sd' ' "$EV/07-invprobe-t0.txt"): strict mode did not close the start-up window"
pass "inventory at start (T0): neither the internet nor IMDS answered: $(paste -sd' ' "$EV/07-invprobe-t0.txt") (strict mode, ADR-008 amendment)"

# 3. Argo CD (ZPP-90 on EKS): a pod in argocd with none of Argo CD's labels
#    gets DNS only; the API server is for the controller alone, the egress
#    proxy for the repo server alone (ZPP-98).
reach_pod argocd argoprobe 'zen-pharma.io/test: netpol' 45 "$T_NET" "$T_GIT" "$T_API" "$T_IMDS" "$T_PX"
why=$(check_reach "$EV/07-argoprobe-t1.txt" "internet=timeout github=timeout api=timeout imds=timeout proxy=timeout") \
  || stop "argocd after 45 s: $why (record it on ZPP-90)"
pass "argocd after 45 s: internet, GitHub SSH, the API server, IMDS and the egress proxy dropped for a pod that is not Argo CD's"

echo "== the egress proxy on EKS (ZPP-98, ZPP-99, ADR-010)"
# 4. A pod with the repo server's label gets the repo server's policies: the
#    proxy and DNS only. Through the proxy it opens tunnels to the two listed
#    names and is refused anything else; directly it reaches nothing (the
#    control above reached the internet and GitHub SSH, so a timeout here is
#    policy). It waits 45 s first: strict mode denies a new pod until its
#    policies apply.
kubectl -n argocd create configmap egress-probe --from-file=connect.sh="$GITOPS/scripts/connect.sh" \
  --from-file=reach.sh="$(cd "$(dirname "$0")" && pwd)/reach.sh" --dry-run=client -o yaml | kubectl apply -f - > /dev/null || stop "egress probe scripts"
kubectl -n argocd delete pod repoprobe --ignore-not-found --wait=true > /dev/null
kubectl apply -f - > /dev/null <<YAML || stop "repoprobe pod"
apiVersion: v1
kind: Pod
metadata: {name: repoprobe, namespace: argocd, labels: {app.kubernetes.io/name: argocd-repo-server, zen-pharma.io/test: egress}}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 70, runAsGroup: 70, seccompProfile: {type: RuntimeDefault}}
  volumes: [{name: scripts, configMap: {name: egress-probe}}]
  containers:
  - name: probe
    image: ${PG_IMAGE}
    command: ["sh", "-c", "sleep 45; sh /scripts/connect.sh $PROXY_HOSTPORT gh:github.com:443 api:api.github.com:443 example:example.com:443 gh22:github.com:22; sh /scripts/reach.sh direct443:github.com:443 direct22:github.com:22"]
    securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
    volumeMounts: [{name: scripts, mountPath: /scripts, readOnly: true}]
YAML
kubectl -n argocd wait --for=jsonpath='{.status.phase}'=Succeeded pod/repoprobe --timeout=240s > /dev/null 2>&1 \
  || { kubectl -n argocd describe pod repoprobe 2>&1 | tail -15 | mask; stop "repoprobe did not finish"; }
kubectl -n argocd logs repoprobe > "$EV/07-repoprobe.txt" 2>&1
kubectl -n argocd delete pod repoprobe --wait=false > /dev/null 2>&1
kubectl -n argocd delete configmap egress-probe --wait=false > /dev/null 2>&1
show "$EV/07-repoprobe.txt"
why=$(check_reach "$EV/07-repoprobe.txt" "gh=200 api=200 example=403 gh22=403 direct443=timeout direct22=timeout") \
  || stop "repo server's egress: $why (record it on ZPP-100; do not change the policies by hand)"
pass "repo server: tunnels to github.com and api.github.com open (200); example.com and port 22 refused (403); direct 443 and 22 dropped"
kubectl -n egress-proxy logs deploy/squid < /dev/null > "$EV/07-squid.log" 2>&1
grep -qE 'TCP_DENIED[A-Z_]*/403 .*CONNECT example\.com:443' "$EV/07-squid.log" || stop "squid's log does not show the refusal of example.com"
pass "squid logged the refusal (TCP_DENIED/403 for CONNECT example.com:443)"

echo "== IMDS: the hop limit holds even where policy allows the path (ZPP-91, ADR-004)"
# A session namespace whose only policy ALLOWS 80 to the metadata service.
# A GET without a token must come back 401 (the path is open), and the IMDSv2
# token request must fail: its reply may cross one hop only (node setting).
kubectl create namespace imdscheck > /dev/null 2>&1
kubectl label namespace imdscheck pod-security.kubernetes.io/enforce=restricted --overwrite > /dev/null || stop "label imdscheck"
kubectl apply -f - > /dev/null <<YAML || stop "imdscheck policy"
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: session-imds-allowed, namespace: imdscheck, labels: {zen-pharma.io/session: zpp-41}}
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
  egress:
    - to: [{ipBlock: {cidr: $IMDS/32}}]
      ports: [{protocol: TCP, port: 80}]
YAML
kubectl -n imdscheck delete pod imdsprobe --ignore-not-found --wait=true > /dev/null
kubectl apply -f - > /dev/null <<YAML || stop "imdsprobe pod"
apiVersion: v1
kind: Pod
metadata: {name: imdsprobe, namespace: imdscheck}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 1000, runAsGroup: 1000, seccompProfile: {type: RuntimeDefault}}
  containers:
  - name: curl
    image: ${AWSCLI_IMAGE}
    command: ["sh", "-c", "sleep 30; g=\$(curl -s -o /dev/null -m 5 -w '%{http_code}' http://$IMDS/latest/meta-data/); echo get=\$g; t=\$(curl -s -m 5 -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' http://$IMDS/latest/api/token); echo put-rc=\$?; [ -n \"\$t\" ] && echo token=received || echo token=none"]
    securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
YAML
kubectl -n imdscheck wait --for=jsonpath='{.status.phase}'=Succeeded pod/imdsprobe --timeout=120s > /dev/null 2>&1 \
  || { kubectl -n imdscheck describe pod imdsprobe 2>&1 | tail -15 | mask; stop "imdsprobe did not finish"; }
kubectl -n imdscheck logs imdsprobe > "$EV/07-imds.txt" 2>&1
show "$EV/07-imds.txt"
grep -qx 'get=401' "$EV/07-imds.txt" || stop "a GET without a token did not return 401: the path to IMDS is not proven open, so the hop limit cannot be judged"
grep -qx 'token=none' "$EV/07-imds.txt" || stop "A POD GOT AN IMDSv2 TOKEN: the hop limit does not hold. Record it on ZPP-91 now, then S8 and S9"
pass "IMDS path open (GET 401) but no token reached the pod: the hop limit holds on its own"

echo "== Pod Security refuses a privileged pod"
out=$(kubectl -n inventory run psa-probe --image="${PG_IMAGE}" --restart=Never \
  --overrides='{"spec":{"containers":[{"name":"psa-probe","image":"'"${PG_IMAGE}"'","securityContext":{"privileged":true}}]}}' \
  --dry-run=server -o name 2>&1)
grep -q 'violates PodSecurity "restricted' <<< "$out" || { say "$out"; stop "a privileged pod was not refused"; }
pass "privileged pod refused by Pod Security restricted"

echo "== Argo CD self-heal: a manual change is reverted"
kubectl -n inventory scale deploy/inventory --replicas=0 > /dev/null || stop "scale"
back=no; for _ in $(seq 1 36); do [ "$(kubectl -n inventory get deploy inventory -o jsonpath='{.spec.replicas}')" = 1 ] && { back=yes; break; }; sleep 5; done
[ "$back" = yes ] || stop "self-heal did not revert a manual scale to 0 within 3 minutes"
pass "manual scale to 0 reverted to 1 by self-heal"

echo "== the AppProject refuses what it does not allow"
bad_app() {  # bad_app <name> <repoURL> <path> <namespace>
  kubectl apply -f - > /dev/null <<APP
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata: {name: $1, namespace: argocd}
spec:
  project: zen-pharma-dev
  source: {repoURL: "$2", targetRevision: main, path: $3}
  destination: {server: "https://kubernetes.default.svc", namespace: $4}
APP
}
refused() {  # refused <app> <reason>: within 2 minutes
  for _ in $(seq 1 24); do app "$1" '{.status.conditions[?(@.type=="InvalidSpecError")].message}' | grep -qF -- "$2" && return 0; sleep 5; done; return 1
}
bad_app s7-bad-namespace "$GITOPS_URL" charts/zen-service kube-system || stop "apply bad-namespace app"
bad_app s7-bad-repo https://github.com/argoproj/argocd-example-apps.git guestbook inventory || stop "apply bad-repo app"
r1=no; refused s7-bad-namespace "do not match any of the allowed destinations in project 'zen-pharma-dev'" && r1=yes
r2=no; refused s7-bad-repo "is not permitted in project 'zen-pharma-dev'" && r2=yes
kubectl -n argocd delete application s7-bad-namespace s7-bad-repo --wait=false > /dev/null 2>&1
[ "$r1" = yes ] || stop "an Application aimed at kube-system was not refused for its destination"
[ "$r2" = yes ] || stop "an Application from another repository was not refused"
[ -z "$(kubectl -n kube-system get deploy,job -l app.kubernetes.io/part-of=zen-pharma -o name 2> /dev/null)" ] || stop "something was deployed to kube-system"
pass "AppProject refused a wrong namespace and a wrong repository, each for its own reason; nothing in kube-system"
save S7_DONE "$(now)"
echo "Next: bash S7k-kyverno.sh"
elapsed
