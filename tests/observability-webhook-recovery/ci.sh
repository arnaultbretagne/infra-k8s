# shellcheck shell=bash disable=SC2015,SC2001 # ok() and ko() never fail: A && ok || ko is an if-then-else
# Run by the tests workflow from this folder (tests/README.md); by hand, README.md.
# The admission Secret lost during the upgrade (the pre-upgrade hook deleted it and did not recreate it), detected,
# recovered by running the hooks again; then a rollback on the Secret the recovery created afresh: what fails if it is
# not deleted first, and the procedure of tests/observability-upgrade/README.md (Rollback) that works.
TEST_NAME=observability-webhook-recovery
# shellcheck source=../observability-upgrade/lib.sh
. "$(cd "$(dirname "$0")" && pwd)/../observability-upgrade/lib.sh"

operator_pod() { # the newest operator pod, as JSON
  "$kubectl" -n observability get pods -l app=kube-prometheus-stack-operator -o json | jq -c '.items | sort_by(.metadata.creationTimestamp) | last'
}
until_pod() { # seconds jq-condition description
  local deadline=$(( $(date +%s) + $1 )) pod
  while :; do
    pod=$(operator_pod)
    if jq -e "$2" <<<"$pod" >/dev/null 2>&1; then ok "$3 ($(jq -r .metadata.name <<<"$pod"))"; return 0; fi
    [ "$(date +%s)" -ge "$deadline" ] && { ko "$3: not within $1s"; jq -c '{name: .metadata.name, status: .status.containerStatuses}' <<<"$pod" | sed 's/^/    /'; return 1; }
    sleep 5
  done
}

cluster observability-webhook-recovery

step "from: CRDs $FROM_CRDS, kube-prometheus-stack $FROM_KPS"
crds_release "$FROM_CRDS"
kps_release "$FROM_KPS" "${from_kps_args[@]}"
[ "$(secret_layout)" = "Opaque ca,cert,key" ] && ok "admission Secret: Opaque ca,cert,key" || ko "admission Secret: $(secret_layout)"
ca_from=$(ca_digest)
check webhook
settled
check snapshot "$work/targets.json"

step "CRDs $to_crds"
crds_release "$to_crds"
check crds "$to_op"

step "the admission Secret lost: the pre-upgrade hook deleted it and did not recreate it"
"$kubectl" -n observability delete secret kps-admission >/dev/null
detects "the Secret gone" secret
# The running operator keeps the certificate it loaded, so admission goes on until it restarts.
if out=$("$lib/live-check.sh" webhook); then info "the running operator still answers the webhook with the certificate it loaded"
else info "the webhook already fails:"; sed 's/^/    /' <<<"$out"; fi
"$kubectl" -n observability rollout restart deploy/kps-operator >/dev/null
until_pod 120 '.status.phase == "Pending" or any(.status.containerStatuses[]?; .state.waiting.reason == "ContainerCreating")' \
  "a restarted operator cannot start without the Secret"
pod=$(operator_pod | jq -r .metadata.name)
"$kubectl" -n observability get events --field-selector "involvedObject.name=$pod,reason=FailedMount" -o json \
  | jq -e '[.items[] | select(.message | test("kps-admission"))] | length > 0' >/dev/null \
  && ok "its events say FailedMount on kps-admission (how it shows: kubectl -n observability get events --field-selector reason=FailedMount)" \
  || ko "no FailedMount event naming kps-admission on $pod"

step "recovery: the HelmRelease upgraded again, hooks included (flux reconcile helmrelease kube-prometheus-stack -n observability --force)"
kps_release "$to_kps"
[ "$(secret_layout)" = "kubernetes.io/tls ca.crt,tls.crt,tls.key" ] \
  && ok "admission Secret created afresh: kubernetes.io/tls ca.crt,tls.crt,tls.key, no legacy entries" || ko "admission Secret: $(secret_layout)"
[ "$(ca_digest)" != "$ca_from" ] && info "admission Secret: a new CA, and the webhooks patched to it (checked below)"
out=$("$lib/live-check.sh" secret) && rc=0 || rc=$?
if [ "$rc" -ne 0 ] && grep -q '^✔ secret: holds what the deployed operator reads' <<<"$out" \
    && grep -q '^✔ secret: every kps-admission webhook trusts' <<<"$out" && grep -q '^✖ secret: no legacy' <<<"$out"; then
  ok "live-check secret: what the operator reads present, the webhooks trust it, and the missing legacy entries reported"
else
  ko "live-check secret:"; sed 's/^/    /' <<<"$out"
fi
check webhook
check targets "$work/targets.json"

step "rollback on that fresh Secret without deleting it first: operator $from_op cannot start"
helm upgrade kube-prometheus-stack kube-prometheus-stack --repo "$pc_repo" --version "$FROM_KPS" -n observability \
  -f "$work/values-kube-prometheus-stack.yaml" "${from_kps_args[@]}" > "$work/helm-no-wait.txt" 2>&1 || { cat "$work/helm-no-wait.txt"; ko "helm upgrade $FROM_KPS"; }
until_pod 180 ".spec.containers[0].image | endswith(\"v$from_op\")" "the $from_op operator pod created"
until_pod 180 'any(.status.containerStatuses[]?; .restartCount > 0 or .state.waiting.reason == "CrashLoopBackOff")' \
  "operator $from_op crash-loops on the fresh Secret"
pod=$(operator_pod | jq -r .metadata.name)
"$kubectl" -n observability logs "$pod" --previous 2>/dev/null | grep -qi 'cert' \
  && info "its log: $("$kubectl" -n observability logs "$pod" --previous 2>/dev/null | grep -i cert | tail -n 1 | cut -c1-200)"
"$lib/live-check.sh" secret | grep -q '^✖ secret: lacks what the deployed operator reads' \
  && ok "live-check secret reports the Secret lacks what operator $from_op reads" || ko "live-check secret did not report the missing entries"

step "rollback on a fresh Secret as README.md says: delete it, reconcile again, restart the operator"
"$kubectl" -n observability delete secret kps-admission >/dev/null
kps_release "$FROM_KPS" "${from_kps_args[@]}" &
release=$!
# The pre-upgrade hook recreates the Secret; the crash-looping pod then needs a restart rather than its back-off.
deadline=$(( $(date +%s) + 300 ))
until "$kubectl" -n observability get secret kps-admission >/dev/null 2>&1 || [ "$(date +%s)" -ge "$deadline" ]; do sleep 3; done
"$kubectl" -n observability delete pod -l app=kube-prometheus-stack-operator --wait=false >/dev/null
wait "$release" || failed=1
[ "$(secret_layout)" = "Opaque ca,cert,key" ] && ok "admission Secret recreated by $FROM_KPS: Opaque ca,cert,key" || ko "admission Secret: $(secret_layout)"
[ "$(operator_cert_file)" = "--web.cert-file=/cert/cert" ] && ok "operator $from_op reads $(operator_cert_file)" || ko "operator: $(operator_cert_file)"
check secret
check webhook
check crds "$to_op"
check targets "$work/targets.json"

finish
