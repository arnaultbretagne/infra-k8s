# shellcheck shell=bash disable=SC2015,SC2001 # ok() and ko() never fail: A && ok || ko is an if-then-else
# Run by the tests workflow from this folder (tests/README.md); by hand, README.md.
# The prometheus-operator CRDs and the observability stack upgraded in kind, from what the cluster runs (from.env,
# from-kps-values.yaml) to what this branch pins, in the order Flux applies them, then rolled back in the staged order
# of README.md, with live-check.sh's checks at every phase; then a partial CRD update, detected and recovered.
TEST_NAME=observability-upgrade
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"

cluster observability-upgrade
for ns in $(yq -N '.metadata.namespace' "$lib/live-monitors.yaml" | sort -u); do
  "$kubectl" create namespace "$ns" --dry-run=client -o yaml | "$kubectl" apply -f - >/dev/null
done
# The monitoring objects of the observability Flux Kustomization, rendered as it applies them. The Probes target the
# public vhosts: they are validated (dry-run), not run from CI.
"$kubectl" kustomize "$repo/observability" > "$work/observability.yaml"
yq 'select(.apiVersion | test("^monitoring.coreos.com/")) | select(.kind != "Probe")' "$work/observability.yaml" > "$work/monitors.yaml"
yq 'select(.kind == "Probe")' "$work/observability.yaml" > "$work/probes.yaml"
# Every monitoring object on the CRDs installed: the repository's, applied (the PrometheusRules through the webhook),
# its Probes and the live ones not rendered here (live-monitors.yaml) server-side.
objects() { # apply | dry-run
  local f mode out args
  for f in "$work/monitors.yaml" "$work/probes.yaml" "$lib/live-monitors.yaml"; do
    mode=$1
    [ "$f" = "$work/probes.yaml" ] && mode=dry-run
    args=(--server-side --force-conflicts)
    [ "$mode" = dry-run ] && args+=(--dry-run=server)
    if out=$("$kubectl" apply "${args[@]}" -f "$f" 2>&1); then
      ok "$(basename "$f"): $(grep -c . <<<"$out") object(s) accepted by the API server ($mode)"
    else
      ko "$(basename "$f") refused ($mode):"; sed 's/^/    /' <<<"$out"
    fi
  done
}
# Returns non-zero when one of the three failed: run in the background, its ko() cannot set $failed.
others() { # blackbox alloy loki versions
  local b a rc=0
  helm_release blackbox-exporter prometheus-blackbox-exporter "$pc_repo" "$1" observability -f "$work/values-blackbox-exporter.yaml" &
  b=$!
  helm_release alloy alloy "$grafana_repo" "$2" observability -f "$work/values-alloy.yaml" &
  a=$!
  helm_release loki loki "$grafana_repo" "$3" observability -f "$work/values-loki.yaml" || rc=1
  wait "$b" || rc=1
  wait "$a" || rc=1
  return "$rc"
}
render_crds() { # version -> file
  helm template prometheus-operator-crds prometheus-operator-crds --repo "$pc_repo" --version "$1" > "$work/crds-$1.yaml"
  echo "$work/crds-$1.yaml"
}
# The schemas the API server serves, against the chart's: equal when every CRD was fully applied.
schemas_are() { # version
  local want have
  want=$(yq -o=json -I=0 'select(.kind == "CustomResourceDefinition") | {"name": .metadata.name, "v": .spec.versions}' "$(render_crds "$1")" \
    | jq -S -s 'sort_by(.name)' | sha256sum)
  have=$("$kubectl" get crd -o json | jq -S '[.items[] | select(.spec.group == "monitoring.coreos.com") | {name: .metadata.name, v: .spec.versions}] | sort_by(.name)' | sha256sum)
  [ "$want" = "$have" ] && ok "the served CRD schemas are exactly those of prometheus-operator-crds $1" \
    || ko "the served CRD schemas differ from those of prometheus-operator-crds $1"
}
# Rejected by the API server with this message: the CRDs' CEL and enum rules, enforced.
refused() { # message-substring kind spec-yaml
  local out
  if out=$(printf 'apiVersion: monitoring.coreos.com/%s\nkind: %s\nmetadata:\n  name: cel-check\n  namespace: observability\nspec:\n%b\n' \
      "$([ "$2" = AlertmanagerConfig ] && echo v1alpha1 || echo v1)" "$2" "$3" | "$kubectl" create --dry-run=server -f - 2>&1); then
    echo "admitted"; return 1
  fi
  grep -qF "$1" <<<"$out" || { echo "$out"; return 1; }
}
cel() { # expectation: enforced | absent
  local out
  if out=$(refused 'minShards must be less than or equal to maxShards' Prometheus \
      '  remoteWrite:\n    - url: http://remote.invalid/api/v1/write\n      queueConfig: {minShards: 10, maxShards: 5}' 2>&1); then
    [ "$1" = enforced ] && ok "CEL: Prometheus remoteWrite minShards > maxShards refused" || ko "CEL: minShards > maxShards refused on the old CRDs"
  else
    [ "$1" = absent ] && info "CEL: minShards > maxShards admitted on CRDs $FROM_CRDS (the rule is new in $to_crds)" \
      || ko "CEL: minShards > maxShards: $out"
  fi
  [ "$1" = enforced ] || return 0
  out=$(refused "requires messageVersion to be 'V2.0'" Prometheus \
    '  remoteWrite:\n    - url: http://remote.invalid/api/v1/write\n      mode: Stateless' 2>&1) \
    && ok "CEL: Prometheus remoteWrite mode Stateless without messageVersion V2.0 refused" || ko "CEL: remoteWrite mode: $out"
  out=$(refused 'httpConfig.authorization or httpConfig.bearerTokenSecret is required' AlertmanagerConfig \
    '  receivers:\n    - name: webex\n      webexConfigs:\n        - roomID: room' 2>&1) \
    && ok "CEL: AlertmanagerConfig webex receiver without credentials refused" || ko "CEL: webex: $out"
  out=$(refused 'Unsupported value' Alertmanager '  web:\n    tlsConfig:\n      clientAuthType: Sometimes' 2>&1) \
    && ok "enum: Alertmanager web.tlsConfig.clientAuthType Sometimes refused" || ko "enum: clientAuthType: $out"
  out=$(printf 'apiVersion: monitoring.coreos.com/v1\nkind: Prometheus\nmetadata:\n  name: cel-check\n  namespace: observability\nspec:\n  remoteWrite:\n    - url: http://remote.invalid/api/v1/write\n      mode: Stateless\n      messageVersion: V2.0\n      queueConfig: {minShards: 1, maxShards: 5}\n' \
    | "$kubectl" create --dry-run=server -f - 2>&1) && ok "CEL: the same Prometheus, valid, admitted" || ko "CEL: a valid Prometheus refused: $out"
}

step "from: CRDs $FROM_CRDS, kube-prometheus-stack $FROM_KPS, blackbox $FROM_BLACKBOX, alloy $FROM_ALLOY, loki $FROM_LOKI"
crds_release "$FROM_CRDS"
check crds "$from_op"
others "$FROM_BLACKBOX" "$FROM_ALLOY" "$FROM_LOKI" &
others_pid=$!
kps_release "$FROM_KPS" "${from_kps_args[@]}"
wait "$others_pid" || failed=1
[ "$(secret_layout)" = "Opaque ca,cert,key" ] && ok "admission Secret as 92.1.0 creates it: Opaque ca,cert,key" \
  || ko "admission Secret: $(secret_layout), Opaque ca,cert,key expected"
ca_from=$(ca_digest)
objects apply
cel absent
check webhook
settled
check snapshot "$work/targets.json"
# The blocking finding, rendered: the values main ran, on the new chart, pass node-exporter's filters twice.
dups() { helm template kube-prometheus-stack kube-prometheus-stack --repo "$pc_repo" --version "$to_kps" -n observability \
  -f "$work/values-kube-prometheus-stack.yaml" "$@" | yq 'select(.kind == "DaemonSet" and .metadata.name == "node-exporter") | .spec.template.spec.containers[0].args[]' \
  | sed 's/=.*//' | sort | uniq -d | paste -sd' ' -; }
d=$(dups "${from_kps_args[@]}")
[ -n "$d" ] && ok "control: main's node-exporter values on chart $to_kps pass flags twice ($d)" || ko "control: main's values on $to_kps pass no flag twice"
d=$(dups)
[ -z "$d" ] && ok "the branch's node-exporter values on chart $to_kps pass no flag twice" || ko "the branch's values pass flags twice: $d"

step "CRDs $to_crds under the old stack (what infrastructure-controllers applies first)"
crds_release "$to_crds"
check crds "$to_op"
schemas_are "$to_crds"
"$kubectl" get crd -o json | jq -e '[.items[] | select(.spec.group == "monitoring.coreos.com") | .status.conditions[] | select(.type == "NonStructuralSchema" or .type == "NamesAccepted" and .status != "True")] | length == 0' >/dev/null \
  && ok "no CRD with a NonStructuralSchema or unaccepted names condition" || ko "a CRD reports NonStructuralSchema or unaccepted names"
cel enforced
objects dry-run
check verify "$work/targets.json" "$from_op" "$to_op"

step "to: kube-prometheus-stack $to_kps, blackbox $to_blackbox, alloy $to_alloy, loki $to_loki"
others "$to_blackbox" "$to_alloy" "$to_loki" &
others_pid=$!
kps_release "$to_kps"
wait "$others_pid" || failed=1
[ "$(secret_layout)" = "kubernetes.io/tls ca,ca.crt,cert,key,tls.crt,tls.key" ] \
  && ok "admission Secret migrated: kubernetes.io/tls ca,ca.crt,cert,key,tls.crt,tls.key" || ko "admission Secret: $(secret_layout)"
[ "$(ca_digest)" = "$ca_from" ] && ok "admission Secret: the same CA as before the migration" || ko "admission Secret: the CA changed"
[ "$(operator_cert_file)" = "--web.cert-file=/cert/tls.crt" ] && ok "operator reads $(operator_cert_file)" || ko "operator: $(operator_cert_file)"
check verify "$work/targets.json" "$to_op"

step "rollback 1/2: the old stack, CRDs $to_crds kept (README.md, Rollback)"
others "$FROM_BLACKBOX" "$FROM_ALLOY" "$FROM_LOKI" &
others_pid=$!
kps_release "$FROM_KPS" "${from_kps_args[@]}"
wait "$others_pid" || failed=1
[ "$(operator_cert_file)" = "--web.cert-file=/cert/cert" ] && ok "operator $from_op reads $(operator_cert_file) from the migrated Secret" \
  || ko "operator: $(operator_cert_file)"
[ "$(ca_digest)" = "$ca_from" ] && ok "admission Secret: still the same CA" || ko "admission Secret: the CA changed"
check verify "$work/targets.json" "$from_op" "$to_op"
# The gate before the CRDs go back: nothing live holds a field the old CRDs would prune. Control: one that does.
"$kubectl" apply -f - >/dev/null <<'EOF'
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: newer-field
  namespace: observability
spec:
  extraScrapeMetrics: true
  selector:
    matchLabels: {app: none}
  endpoints:
    - port: metrics
EOF
detects "control: a ServiceMonitor with extraScrapeMetrics (new in operator 0.95)" newer-fields "$FROM_CRDS"
"$kubectl" -n observability delete servicemonitor newer-field >/dev/null
check newer-fields "$FROM_CRDS"

step "rollback 2/2: CRDs $FROM_CRDS"
crds_release "$FROM_CRDS"
check crds "$from_op"
schemas_are "$FROM_CRDS"
objects dry-run
check verify "$work/targets.json" "$from_op"

step "a partial CRD update going forward (some CRDs at $FROM_CRDS, the rest at $to_crds), and its recovery"
crds_release "$to_crds"
partial=(prometheuses.monitoring.coreos.com alertmanagers.monitoring.coreos.com servicemonitors.monitoring.coreos.com)
"$lib/replace-crds.sh" "$FROM_CRDS" "${partial[@]}" >/dev/null
detects "3 CRDs back at $FROM_CRDS" crds "$to_op"
# What Flux does on its next attempt, or `flux reconcile helmrelease prometheus-operator-crds -n flux-system --force`.
crds_release "$to_crds"
check crds "$to_op"
schemas_are "$to_crds"

step "a partial CRD update going back (some CRDs still at $to_crds), and its recovery"
crds_release "$FROM_CRDS"
"$lib/replace-crds.sh" "$to_crds" "${partial[@]}" >/dev/null
detects "3 CRDs still at $to_crds" crds "$from_op"
# Whole objects, whatever Helm's release record says (README.md, Rollback).
"$lib/replace-crds.sh" "$FROM_CRDS" >/dev/null && ok "replace-crds.sh $FROM_CRDS" || ko "replace-crds.sh $FROM_CRDS"
check crds "$from_op"
schemas_are "$FROM_CRDS"
# Helm, and so the HelmRelease, still manage them.
crds_release "$FROM_CRDS"
schemas_are "$FROM_CRDS"
check verify "$work/targets.json" "$from_op"

finish
