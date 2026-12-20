#!/usr/bin/env bash
# S8: record the Argo CD state, remove the session-only objects, then mask
# the evidence and prove nothing sensitive is left in the masked copies.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S7K_DONE:-}" ] || echo "note: S7k has not passed; S8 still removes the session objects and masks the evidence"
need_cluster
kubectl delete namespace dbadmin imdscheck notification --ignore-not-found --wait=false > /dev/null 2>&1 || echo "note: session namespace delete failed (the destroy removes them)"
kubectl -n inventory delete pod -l zen-pharma.io/probe=true --wait=false > /dev/null 2>&1
kubectl -n inventory delete pod invprobe --ignore-not-found --wait=false > /dev/null 2>&1
kubectl -n argocd delete pod argoprobe --ignore-not-found --wait=false > /dev/null 2>&1
kubectl -n inventory delete configmap reach-script --ignore-not-found > /dev/null 2>&1
kubectl -n argocd delete configmap reach-script --ignore-not-found > /dev/null 2>&1
kubectl get policyendpoints -A -o yaml > "$EV/08-policyendpoints.yaml" 2>&1
kubectl -n inventory delete networkpolicy -l zen-pharma.io/session=zpp-41 > /dev/null 2>&1 || echo "note: session probe policy not removed (the destroy removes it)"
[ -z "$(kubectl -n inventory get networkpolicy -l zen-pharma.io/session -o name 2> /dev/null)" ] || stop "the session probe policy is still in inventory"
kubectl -n inventory get networkpolicy -o name > "$EV/08-networkpolicies.txt" 2>&1
pass "session-only objects removed; only the chart's NetworkPolicies remain"
# S7k deletes it; again here in case S7k stopped first (full resource name,
# REH-41 v2).
kubectl -n kyverno delete policyexceptions.policies.kyverno.io session-probes --ignore-not-found > /dev/null 2>&1
[ -z "$(kubectl get policyexceptions.policies.kyverno.io -A -o name 2> /dev/null)" ] || stop "a PolicyException is left"
kubectl get imagevalidatingpolicies.policies.kyverno.io -o yaml > "$EV/08-kyverno-policy.yaml" 2>&1
kubectl get validatingadmissionpolicies,validatingadmissionpolicybindings -o yaml > "$EV/08-kyverno-guard.yaml" 2>&1
kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations -o json | kv_webhook_lines > "$EV/08-webhooks.txt" 2>&1
kubectl -n kyverno logs deploy/kyverno-admission-controller --tail=200 > "$EV/08-kyverno.log" 2>&1
pass "no PolicyException left; Kyverno's policy, guard, webhooks and log recorded"
kubectl -n argocd get applications -o json > "$EV/08-applications.json" 2>&1 || stop "read Applications"
kubectl -n argocd get pods -o wide > "$EV/08-argocd-pods.txt" 2>&1
pass "Argo CD Applications and pods recorded"
M="$P/masked"; rm -rf "$M"; mkdir -p "$M"
# shellcheck disable=SC2094  # reads $EV, writes $M: never the same file
for f in "$EV"/*; do [ -f "$f" ] && mask < "$f" > "$M/$(basename "$f")"; done
ip=$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')
[ -n "$ip" ] || stop "could not read the public IP for the leak scan"
# Raw values only (checks.sh): masked text and AWS label keys are not findings (ZPP-86).
leak=$(scan_unmasked "$M" "$ip"); s=$?; unset ip
[ "$s" -eq 0 ] || { echo "$leak"; stop "raw identifier in the masked files above (file:type): do not paste them"; }
pass "$(find "$M" -maxdepth 1 -type f | wc -l) masked evidence files in $M; no account ID, host, registry or public IP"
save S8_DONE "$(now)"
echo "Next: bash S9-destroy.sh"
elapsed
