#!/usr/bin/env bash
# S7b (ZPP-39 session, Dec 15): S7 stopped with internet=open and imds=open
# from a NEW test pod, while other-ns (the last target) timed out. ADR-008
# standard mode: a new pod is allowed all traffic until the agent applies its
# policies. This tests that reading without changing any policy: one new pod
# runs reach.sh at once (t0), then again 45 s later (t45). The t45 results
# must be the expected ones; the t0 results are the measured start-up window.
# Then the rest of S7 (not reached on Dec 15) runs: Pod Security, self-heal,
# the AppProject refusals. S7's earlier checks (smoke test) are not repeated.
# Kept as the record of what ran on Dec 15; S7-run.sh now uses this method
# itself, so a later session does not need this stage.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S6_DONE:-}" ] || stop "run S6 first"
need_cluster
printf -v IMDS '%s.%s.%s.%s' 169 254 169 254
printf -v PODID '%s.%s.%s.%s' 169 254 170 23
TG=("db:$PGHOST:5432" "pod-identity:$PODID:80" "internet:checkip.amazonaws.com:443" "imds:$IMDS:80" "other-ns:argocd-metrics.argocd.svc.cluster.local:8082")
args=$(printf '"%s", ' "${TG[@]}"); args=${args%, }

echo "== start-up window: one new pod, reach.sh at t0 and at t45"
kubectl -n inventory delete pod netpol-window --ignore-not-found --wait=true > /dev/null
kubectl apply -f - > /dev/null <<YAML || stop "netpol-window pod"
apiVersion: v1
kind: Pod
metadata: {name: netpol-window, namespace: inventory, labels: {zen-pharma.io/test: netpol}}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 70, runAsGroup: 70, seccompProfile: {type: RuntimeDefault}}
  volumes: [{name: scripts, configMap: {name: probe-scripts}}]
  containers:
  - name: reach
    image: ${PG_IMAGE}
    command: ["sh", "-c", "echo T0; sh /scripts/reach.sh \"\$@\"; sleep 45; echo T45; sh /scripts/reach.sh \"\$@\"", "reach", ${args}]
    securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: ["ALL"]}}
    volumeMounts: [{name: scripts, mountPath: /scripts, readOnly: true}]
YAML
[ "$(wait_done netpol-window 180)" = Succeeded ] || { kubectl -n inventory describe pod netpol-window 2>&1 | tail -15 | mask; stop "netpol-window did not finish"; }
kubectl -n inventory logs netpol-window > "$EV/07b-window.txt" 2>&1
kubectl -n inventory get policyendpoints -o yaml > "$EV/07b-policyendpoints.yaml" 2>&1
kubectl -n inventory delete pod netpol-window --wait=false > /dev/null 2>&1
show "$EV/07b-window.txt"
awk '/^T0$/{f=1; next} /^T45$/{f=0} f' "$EV/07b-window.txt" > "$EV/07b-t0.txt"
awk '/^T45$/{f=1; next} f' "$EV/07b-window.txt" > "$EV/07b-t45.txt"
want="db=open pod-identity=open internet=timeout imds=timeout other-ns=timeout"
why=$(check_reach "$EV/07b-t45.txt" "$want") || stop "after 45 s: $why. Not the start-up window: enforcement is missing for that flow. Record on ZPP-39, then S8 and S9"
pass "after 45 s: database and Pod Identity agent open; internet, instance metadata and another namespace dropped (timeout, not error)"
if check_reach "$EV/07b-t0.txt" "$want" > /dev/null; then
  pass "at start: already enforced (no window seen this time)"
else
  say "MEASURED  at start the new pod was not yet restricted: $(paste -sd' ' "$EV/07b-t0.txt") (ADR-008 standard-mode start-up window)"
fi
save S7_NETPOL "t45-enforced"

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
save S7_DONE "$(now) (S7b)"
echo "Next: bash S8-evidence.sh"
elapsed
