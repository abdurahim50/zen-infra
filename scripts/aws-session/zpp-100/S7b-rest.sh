#!/usr/bin/env bash
# S7b (ZPP-100 session, Dec 18): the rest of S7 after its first run stopped
# on a too-narrow log pattern (squid logs a refused CONNECT as
# TCP_DENIED_ABORTED/403 when the client closes first). Everything before it
# passed in that first run; a full re-run is not possible because the
# privilege probe and the smoke test write fixed rows (R2 gave 23505, a
# duplicate key, on the second run). So this runs only what had not run: the
# squid log check (fixed pattern), IMDS, Pod Security, self-heal and the
# AppProject refusals, then marks S7 done. Copied from S7-run.sh unchanged
# from the IMDS section on.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S6_DONE:-}" ] || stop "run S6 first"
need_cluster
[ -s "$EV/07-repoprobe.txt" ] || stop "the first S7 run's egress probe evidence is missing"
why=$(check_reach "$EV/07-repoprobe.txt" "gh=200 api=200 example=403 gh22=403 direct443=timeout direct22=timeout") \
  || stop "the first S7 run's egress probe evidence differs: $why"
pass "first S7 run's egress probe evidence on file: gh=200 api=200 example=403 gh22=403 direct443=timeout direct22=timeout"
printf -v IMDS '%s.%s.%s.%s' 169 254 169 254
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
metadata: {name: session-imds-allowed, namespace: imdscheck, labels: {zen-pharma.io/session: zpp-100}}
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
echo "Next: bash S8-evidence.sh"
elapsed
