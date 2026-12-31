#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2001 # ok() and ko() never fail: A && ok || ko is an if-then-else; sed reads better than ${//} here
# Checks of the observability stack on a running cluster: the rollout and rollback checks of README.md, run by ci.sh
# on kind at every phase, and by hand on the cluster with an admin kubeconfig. Read-only, apart from server-side
# dry-runs (nothing is persisted).
#
# Every check prints ✔ or ✖. A command that fails — no credentials, an API error, a Service that does not answer, a
# query Prometheus rejects — is a ✖, never a pass and never skipped. Exit status: 0 all ✔, 1 any ✖, 2 usage.
#
#   live-check.sh snapshot FILE                Prometheus' active targets, per scrape pool, into FILE (before a change)
#   live-check.sh verify FILE OPERATOR_VERSION [CRDS_VERSION]
#                                              every check below (CRDs at CRDS_VERSION, OPERATOR_VERSION by default),
#                                              the workloads, and the targets against FILE
#   live-check.sh targets FILE                 the targets against FILE: no pool lost, no target lost, none newly down
#   live-check.sh crds OPERATOR_VERSION        the 10 monitoring.coreos.com CRDs Established, all at OPERATOR_VERSION
#   live-check.sh secret                       the admission Secret kubernetes.io/tls, legacy entries equal to the TLS
#                                              ones, both webhook caBundles equal to its ca.crt
#   live-check.sh webhook                      the admission webhook rejects an invalid PrometheusRule, admits a valid one
#   live-check.sh newer-fields CRD_CHART_VERSION
#                                              live monitoring objects hold no spec field the CRDs of
#                                              prometheus-operator-crds CRD_CHART_VERSION would prune
#
# KUBECTL, NAMESPACE (observability), TARGET_WAIT (seconds to wait for the targets, 300) override the defaults.
set -uo pipefail

kubectl=${KUBECTL:-kubectl}
ns=${NAMESPACE:-observability}
here=$(cd "$(dirname "$0")" && pwd)
failed=0
ok() { echo "✔ $*"; }
ko() { echo "✖ $*"; failed=1; }
info() { echo "ℹ $*"; }
usage() { sed -n '/^#   live-check/,/^# KUBECTL/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

# GET through the API server's service proxy: the Service answers, or the caller sees why not.
proxy() { # service:port path
  "$kubectl" get --raw "/api/v1/namespaces/$ns/services/http:$1/proxy$2" 2>&1
}
# A Prometheus API call: stdout is the response's data, only when Prometheus answered status "success".
prom() { # path
  local out
  out=$(proxy kps-prometheus:9090 "$1") || { echo "$out" >&2; return 1; }
  jq -e '.status == "success"' <<<"$out" >/dev/null 2>&1 || { echo "$out" | head -c 400 >&2; return 1; }
  jq -c '.data' <<<"$out"
}
# Active targets, per scrape pool: {pool: {total, up}}.
inventory() {
  local data
  data=$(prom '/api/v1/targets?state=active') || return 1
  jq -S '.activeTargets | group_by(.scrapePool)
    | map({key: .[0].scrapePool, value: {total: length, up: (map(select(.health == "up")) | length)}})
    | from_entries' <<<"$data"
}

snapshot() { # file
  local inv
  if ! inv=$(inventory 2>&1); then ko "targets: Prometheus did not answer: $inv"; return; fi
  if [ "$(jq 'length' <<<"$inv")" -eq 0 ]; then ko "targets: Prometheus answered with no active target"; return; fi
  echo "$inv" > "$1"
  ok "targets: $(jq 'length' <<<"$inv") scrape pools, $(jq '[.[].total] | add' <<<"$inv") targets, $(jq '[.[].up] | add' <<<"$inv") up, saved to $1"
  jq -r 'to_entries[] | select(.value.up < .value.total) | "ℹ   already down before: \(.key) \(.value.up)/\(.value.total) up"' <<<"$inv"
}

# Every pool of the snapshot still discovered with as many targets, and at least as many of them up. A target that
# disappears has no `up` series at all, so `up == 0` cannot see it: the count per pool can.
targets() { # snapshot file
  local deadline problems inv err errf
  [ -s "$1" ] || { ko "targets: no snapshot at $1"; return; }
  deadline=$(( $(date +%s) + ${TARGET_WAIT:-300} ))
  errf=$(mktemp)
  while :; do
    if inv=$(inventory 2>"$errf"); then
      problems=$(jq -rn --slurpfile was "$1" --argjson now "$inv" '$was[0] | to_entries[]
        | .key as $p | .value as $w | ($now[$p] // {total: 0, up: 0}) as $n
        | if $n.total == 0 then "\($p): pool gone (\($w.total) target(s) before)"
          elif $n.total != $w.total then "\($p): \($w.total) target(s) before, \($n.total) now"
          elif $n.up < $w.up then "\($p): \($w.up)/\($w.total) up before, \($n.up)/\($n.total) now"
          else empty end')
      err=
    else
      err=$(head -c 400 "$errf"); problems=
    fi
    if [ -z "$err" ] && [ -z "$problems" ]; then break; fi
    [ "$(date +%s)" -ge "$deadline" ] && break
    sleep 15
  done
  if [ -n "$err" ]; then ko "targets: Prometheus did not answer: $err"; return; fi
  if [ -n "$problems" ]; then
    ko "targets: differ from the snapshot after ${TARGET_WAIT:-300}s"
    sed 's/^/    /' <<<"$problems"
    return
  fi
  ok "targets: every pool of the snapshot discovered with as many targets, none newly down ($(jq '[.[].up] | add' <<<"$inv")/$(jq '[.[].total] | add' <<<"$inv") up)"
  jq -rn --slurpfile was "$1" --argjson now "$inv" '$now | keys[] as $k | select($was[0] | has($k) | not) | "ℹ   new pool: \($k)"'
}

crds() { # operator version, without the v
  local out bad n
  if ! out=$("$kubectl" get crd -o json 2>&1); then ko "crds: $out"; return; fi
  out=$(jq -c '[.items[] | select(.spec.group == "monitoring.coreos.com") | {name: .metadata.name,
    version: (.metadata.annotations["operator.prometheus.io/version"] // "none"),
    established: ([.status.conditions[]? | select(.type == "Established") | .status][0] // "none")}]' <<<"$out")
  n=$(jq 'length' <<<"$out")
  bad=$(jq -r --arg v "$1" '.[] | select(.version != $v or .established != "True")
    | "\(.name): version \(.version), Established \(.established)"' <<<"$out")
  if [ "$n" -ne 10 ]; then ko "crds: $n monitoring.coreos.com CRDs, 10 expected"; fi
  if [ -n "$bad" ]; then
    ko "crds: not all at $1 and Established (a partial CRD update: README.md, Rollback)"
    sed 's/^/    /' <<<"$bad"
  elif [ "$n" -eq 10 ]; then ok "crds: the 10 monitoring.coreos.com CRDs Established, all at $1"; fi
}

secret() {
  local s v m
  local args files
  if ! s=$("$kubectl" -n "$ns" get secret kps-admission -o json 2>&1); then ko "secret: $s"; return; fi
  if ! args=$("$kubectl" -n "$ns" get deploy kps-operator -o jsonpath='{.spec.template.spec.containers[0].args}' 2>&1); then
    ko "secret: $args"; return
  fi
  # The entries the deployed operator mounts: --web.cert-file=/cert/<entry>, --web.key-file=/cert/<entry>.
  files=$(jq -c '[.[] | select(test("^--web\\.(cert|key)-file=")) | sub(".*/"; "")]' <<<"$args")
  # Compared inside jq: no Secret value is ever printed.
  info "secret: kps-admission is $(jq -r .type <<<"$s"), entries $(jq -r '.data | keys | join(", ")' <<<"$s")"
  jq -e --argjson f "$files" '($f | length) == 2 and (.data as $d | all($f[]; $d[.] != null))' <<<"$s" >/dev/null \
    && ok "secret: holds what the deployed operator reads ($(jq -r 'join(", ")' <<<"$files"))" \
    || ko "secret: lacks what the deployed operator reads ($(jq -r 'join(", ")' <<<"$files")): it cannot start on it"
  if jq -e '.data | has("ca") and has("cert") and has("key")' <<<"$s" >/dev/null; then
    jq -e '.data | (has("ca.crt") | not) or (.ca == .["ca.crt"] and .cert == .["tls.crt"] and .key == .["tls.key"])' <<<"$s" >/dev/null \
      && ok "secret: legacy ca, cert, key present (and equal to ca.crt, tls.crt, tls.key): the 92.1.0 operator can start on it" \
      || ko "secret: legacy ca, cert, key differ from ca.crt, tls.crt, tls.key"
  else
    ko "secret: no legacy ca, cert, key: the Secret was created afresh, not migrated, and the 92.1.0 operator cannot start on it. Before going back to 92.1.0, delete it (README.md, Rollback)"
  fi
  info "secret: CA certificate sha256 $(jq -r '.data["ca.crt"] // .data.ca' <<<"$s" | base64 -d | sha256sum | cut -c1-16) (a certificate, public)"
  if ! v=$("$kubectl" get validatingwebhookconfiguration kps-admission -o json 2>&1); then ko "secret: $v"; return; fi
  if ! m=$("$kubectl" get mutatingwebhookconfiguration kps-admission -o json 2>&1); then ko "secret: $m"; return; fi
  jq -e --argjson s "$s" --argjson m "$m" '[.webhooks[], $m.webhooks[]] | length > 0 and
    all(.clientConfig.caBundle == ($s.data["ca.crt"] // $s.data.ca))' <<<"$v" >/dev/null \
    && ok "secret: every kps-admission webhook trusts the Secret's CA (caBundle == ca.crt)" \
    || ko "secret: a kps-admission webhook caBundle differs from the Secret's CA: the webhook is not trusted, and with failurePolicy Ignore rules go in unvalidated"
}

webhook() {
  local out rule
  rule=$(cat <<EOF
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: live-check-webhook
  namespace: $ns
spec:
  groups:
    - name: live-check
      rules:
        - alert: LiveCheck
          expr: EXPR
EOF
)
  # failurePolicy is Ignore: when the API server cannot reach or trust the webhook, an invalid rule is admitted. Only
  # its rejection shows the webhook was called.
  if out=$(sed 's/EXPR/sum(/' <<<"$rule" | "$kubectl" create --dry-run=server -f - 2>&1); then
    ko "webhook: an invalid PrometheusRule was admitted: the webhook was not called (unreachable or untrusted)"
  elif grep -qE 'could not parse expression|denied the request' <<<"$out"; then
    # The CRD schema does not parse PromQL: a parse error can only come from the operator's webhook.
    ok "webhook: an invalid PrometheusRule is denied by the operator's webhook ($(grep -oE 'could not parse expression[^,]*|denied the request' <<<"$out" | head -n 1))"
  else
    ko "webhook: the dry-run failed without the webhook's denial: $out"
  fi
  out=$(sed 's/EXPR/vector(1) > 0/' <<<"$rule" | "$kubectl" create --dry-run=server -f - 2>&1) \
    && ok "webhook: a valid PrometheusRule is admitted" || ko "webhook: a valid PrometheusRule was refused: $out"
}

newer_fields() { # CRD chart version
  local dir list out
  dir=$(mktemp -d)
  if ! out=$(helm template prometheus-operator-crds prometheus-operator-crds --repo https://prometheus-community.github.io/helm-charts \
    --version "$1" 2>&1 > "$dir/crds.yaml"); then ko "newer-fields: helm template $1: $out"; return; fi
  yq -o=json -I=0 'select(.kind == "CustomResourceDefinition")' "$dir/crds.yaml" > "$dir/crds.jsonl"
  list=$(jq -r '.spec.names.plural' "$dir/crds.jsonl" | paste -sd, -)
  if ! "$kubectl" get "$list" -A -o json > "$dir/objects.json" 2>"$dir/err"; then ko "newer-fields: $(head -c 400 "$dir/err")"; return; fi
  if out=$(node "$here/newer-fields.mjs" "$dir/crds.jsonl" < "$dir/objects.json"); then
    ok "newer-fields: $(tail -n 1 <<<"$out") against prometheus-operator-crds $1: nothing would be pruned"
  else
    ko "newer-fields: live objects hold fields the CRDs of $1 do not declare (they would be pruned):"
  fi
  sed '$d; s/^/    /' <<<"$out"
}

workloads() { # operator version
  local pods out since args
  if ! pods=$("$kubectl" -n "$ns" get pods -o json 2>&1); then ko "pods: $pods"; return; fi
  out=$(jq -r '.items[] | select(.status.phase != "Succeeded") | select(any(.status.conditions[]?; .type == "Ready" and .status == "True") | not)
    | .metadata.name' <<<"$pods")
  [ -z "$out" ] && ok "pods: every pod in $ns Ready" || ko "pods: not Ready: $(paste -sd' ' <<<"$out")"
  since=$(date -u -d '-1 hour' +%Y-%m-%dT%H:%M:%SZ)
  out=$(jq -r --arg since "$since" '.items[] | .metadata.name as $p | .status.containerStatuses[]?
    | select(.lastState.terminated != null and .lastState.terminated.finishedAt > $since)
    | "\($p)/\(.name) \(.lastState.terminated.reason) at \(.lastState.terminated.finishedAt)"' <<<"$pods")
  [ -z "$out" ] && ok "pods: no container terminated in the last hour (OOMKilled, Error, ...)" \
    || ko "pods: containers terminated in the last hour: $(paste -sd';' <<<"$out")"
  while read -r container _; do
    [ -n "$container" ] || continue
    info "  ${container}, its last log lines before: $("$kubectl" -n "$ns" logs "${container%%/*}" -c "${container#*/}" --previous --tail=3 2>&1 | tr '\n' ' ' | cut -c1-300)"
  done <<<"$out"

  out=$(jq -r '.items[] | select(.metadata.name | startswith("kps-operator-")) | .spec.containers[0].image' <<<"$pods" | sort -u)
  [ "$out" = "quay.io/prometheus-operator/prometheus-operator:v$1" ] && ok "operator: $out" \
    || ko "operator: image ${out:-none}, v$1 expected"
  if out=$("$kubectl" -n "$ns" logs deploy/kps-operator --since=30m 2>&1); then
    info "operator: $(grep -c 'level=error' <<<"$out") level=error line(s) in its last 30 minutes of log"
  else
    ko "operator: its log could not be read: $(head -c 300 <<<"$out")"
  fi

  if ! args=$("$kubectl" -n "$ns" get ds node-exporter -o jsonpath='{.spec.template.spec.containers[0].args}' 2>&1); then
    ko "node-exporter: $args"
  else
    out=$(jq -r '.[] | sub("=.*"; "")' <<<"$args" | sort | uniq -d)
    [ -z "$out" ] && ok "node-exporter: no flag passed twice" || ko "node-exporter: flags passed twice: $out"
  fi
  if out=$("$kubectl" -n "$ns" logs ds/node-exporter 2>&1); then
    if grep -q 'cannot be repeated' <<<"$out"; then ko "node-exporter: refused its flags (cannot be repeated)"
    elif grep -q 'Listening on' <<<"$out"; then ok "node-exporter: listening"
    else ko "node-exporter: no 'Listening on' in its log"; fi
  else
    ko "node-exporter: its log could not be read: $(head -c 300 <<<"$out")"
  fi

  out=$(proxy kps-alertmanager:9093 /api/v2/status) && jq -e '.config.original | length > 0' <<<"$out" >/dev/null \
    && ok "alertmanager: answers, configuration loaded ($(jq -r .versionInfo.version <<<"$out"))" \
    || ko "alertmanager: $(head -c 300 <<<"$out")"
  out=$(proxy grafana:80 /api/health) && jq -e '.database == "ok"' <<<"$out" >/dev/null \
    && ok "grafana: /api/health database ok ($(jq -r .version <<<"$out"))" || ko "grafana: $(head -c 300 <<<"$out")"
  # Dashboards Grafana holds, asked from its dashboard sidecar with the credentials that sidecar is given; at least
  # one per dashboard file of the ConfigMaps it watches. The reload call can fail while Grafana starts: the file
  # provider rescans every 30s, so what counts is what is loaded.
  local want have
  if ! want=$("$kubectl" get configmaps -A -l grafana_dashboard=1 -o json 2>&1); then ko "grafana: $want"
  else
    want=$(jq '[.items[].data // {} | keys[] | select(endswith(".json"))] | length' <<<"$want")
    if have=$("$kubectl" -n "$ns" exec deploy/grafana -c grafana-sc-dashboard -- python -c '
import base64, json, os, urllib.request
user = os.environ.get("GRAFANA_API_USERNAME") or os.environ["REQ_USERNAME"]
password = os.environ.get("GRAFANA_API_PASSWORD") or os.environ["REQ_PASSWORD"]
request = urllib.request.Request("http://localhost:3000/api/search?type=dash-db&limit=5000")
request.add_header("Authorization", "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode())
print(len(json.load(urllib.request.urlopen(request, timeout=10))))' 2>&1) && [ "$have" -ge "$want" ] 2>/dev/null; then
      ok "grafana: $have dashboards loaded, for $want dashboard files in labelled ConfigMaps"
    else
      ko "grafana: dashboards loaded: $(head -c 300 <<<"$have"), at least $want expected"
    fi
  fi
  if out=$("$kubectl" -n "$ns" logs deploy/grafana -c grafana-sc-dashboard 2>&1); then
    info "grafana: dashboard sidecar log, last reload: $(grep -E 'sidecar-reload|reload' <<<"$out" | tail -n 1 | cut -c1-160)"
  else
    ko "grafana: the dashboard sidecar log could not be read: $(head -c 300 <<<"$out")"
  fi
  out=$(proxy loki:3100 /ready) && grep -q ready <<<"$out" && ok "loki: ready" || ko "loki: $(head -c 300 <<<"$out")"
  out=$(proxy loki:3100 '/loki/api/v1/query?query=sum(count_over_time(%7Bnamespace%3D%22'"$ns"'%22%7D%5B10m%5D))') \
    && jq -e '.status == "success" and (.data.result[0].value[1] // "0" | tonumber) > 0' <<<"$out" >/dev/null \
    && ok "loki: $(jq -r '.data.result[0].value[1]' <<<"$out") log lines from $ns in the last 10 minutes (Alloy -> Loki)" \
    || ko "loki: no log line from $ns in the last 10 minutes: $(head -c 300 <<<"$out")"
  out=$(proxy blackbox-exporter:9115 /-/healthy) && ok "blackbox-exporter: healthy" || ko "blackbox-exporter: $(head -c 300 <<<"$out")"
  if out=$(prom '/api/v1/query?query=ALERTS%7Balertstate%3D%22firing%22%7D' 2>&1); then
    info "alerts firing: $(jq -r '[.result[].metric.alertname] | unique | join(", ")' <<<"$out")"
  else
    ko "alerts: Prometheus did not answer: $(head -c 300 <<<"$out")"
  fi
}

case "${1:-}" in
  snapshot) [ $# -eq 2 ] || usage; snapshot "$2" ;;
  targets) [ $# -eq 2 ] || usage; targets "$2" ;;
  crds) [ $# -eq 2 ] || usage; crds "$2" ;;
  secret) [ $# -eq 1 ] || usage; secret ;;
  webhook) [ $# -eq 1 ] || usage; webhook ;;
  newer-fields) [ $# -eq 2 ] || usage; newer_fields "$2" ;;
  verify) [ $# -eq 3 ] || [ $# -eq 4 ] || usage; crds "${4:-$3}"; secret; webhook; workloads "$3"; targets "$2" ;;
  *) usage ;;
esac
exit "$failed"
