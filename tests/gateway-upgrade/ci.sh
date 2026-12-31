# shellcheck shell=bash disable=SC2015,SC2317 # until_true calls functions indirectly; ok() never fails: A && ok || ko is an if-then-else
# Run by the tests workflow from this folder (tests/README.md); by hand, README.md.
# The Gateway API CRDs and Traefik moved in kind by the cluster's own Flux (clusters/bretagne/flux-system): the
# gateway-api GitRepository and the infrastructure-crds Kustomization for the CRDs, the traefik HelmRepository and
# HelmRelease for Traefik, every one of them read from the repository with only its version changed. Two scenarios:
# the upgrade (from.env -> the branch), and the rollback pull request once from.env has caught up (the branch ->
# from.env). Each runs the versions in the orders Flux can apply them, and back.
set -euo pipefail
# Any exit errexit forces says where, rather than ending the run silently.
set -o errtrace
trap 'echo "✖ stopped at line $LINENO: $BASH_COMMAND (exit $?)"' ERR

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
kubectl_bin=${KUBECTL:-kubectl}
work="${RUNNER_TEMP:-$(mktemp -d)}/gateway-upgrade"
bin="$work/bin"
mkdir -p "$bin"
export PATH="$bin:$PATH"
# A kubeconfig of the run's own: kind writes it, every command reads it with the kind context named. Nothing here
# reads or writes the operator's kubeconfig, whatever its current context.
export KUBECONFIG="$work/kubeconfig"
rm -f "$KUBECONFIG"
cluster=
k() { "$kubectl_bin" --kubeconfig "$KUBECONFIG" --context "kind-$cluster" "$@"; }

fetch() { # name url sha256
  curl -fsSL --retry 5 --retry-all-errors -o "$work/$1.dl" "$2"
  echo "$3  $work/$1.dl" | sha256sum -c - >/dev/null
}
fetch kind https://github.com/kubernetes-sigs/kind/releases/download/v0.33.0/kind-linux-amd64 \
  aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d
install -m 0755 "$work/kind.dl" "$bin/kind"
fetch yq https://github.com/mikefarah/yq/releases/download/v4.55.1/yq_linux_amd64 \
  6e92be74575f4a03255b0aff9f7fcba37071a26c955387d4f62ca21ed4e190e9
install -m 0755 "$work/yq.dl" "$bin/yq"
# The cluster's Kubernetes minor (v1.36, k0s), the node image the previews e2e test runs.
node_image='kindest/node:v1.36.4@sha256:099e049362a1526b2db71494e1947aae99bd16290d7c895f2b7ea312e3cbfaed'
backend_image='registry.k8s.io/e2e-test-images/agnhost:2.53'

# shellcheck source=from.env
. "$here/from.env"
branch_gateway_api=$(yq '.spec.ref.tag' "$repo/infrastructure/sources/gateway-api.yaml")
branch_traefik_chart=$(yq '.spec.chart.spec.version' "$repo/infrastructure/gateway/release.yaml")
echo "ℹ from.env: Gateway API $FROM_GATEWAY_API, Traefik chart $FROM_TRAEFIK_CHART"
echo "ℹ branch:   Gateway API $branch_gateway_api, Traefik chart $branch_traefik_chart"

failed=0
ok() { echo "✔ $*"; }
ko() { echo "✖ $*"; failed=1; }
until_true() { # tries command...: every 2 s
  local n=$1; shift
  for _ in $(seq 1 "$n"); do if "$@"; then return 0; fi; sleep 2; done
  return 1
}

# --- Flux, as the cluster runs it ----------------------------------------------------------------------------------

flux_install() {
  # clusters/bretagne/flux-system without its sync (a GitRepository on the deploy key, and the root Kustomization).
  "$kubectl_bin" kustomize "$repo/clusters/bretagne/flux-system" \
    | yq 'select(((.kind == "GitRepository" or .kind == "Kustomization") and .metadata.name == "flux-system") | not)' \
    > "$work/flux.yaml"
  # Twice: the first apply establishes the CRDs the rest of the file may need.
  k apply --server-side -f "$work/flux.yaml" >/dev/null 2>"$work/flux.txt" || k apply --server-side -f "$work/flux.yaml" >/dev/null
  k -n flux-system wait --for condition=Available deploy/source-controller deploy/kustomize-controller deploy/helm-controller --timeout 5m >/dev/null
  k apply --server-side -f "$repo/infrastructure/sources/traefik.yaml" >/dev/null
}
reconcile() { # kind name
  k -n flux-system annotate --overwrite "$1/$2" "reconcile.fluxcd.io/requestedAt=$(date +%s%N)" >/dev/null
}
ks() { k -n flux-system get kustomization infrastructure-crds -o json; }
ks_at() { # tag ready-status: the Kustomization attempted the tag, with that Ready status
  ks | jq -e --arg t "$1@" --arg s "$2" '(.status.lastAttemptedRevision // "" | startswith($t))
    and ([.status.conditions[]? | select(.type == "Ready")][0].status == $s)' >/dev/null
}
source_at() { k -n flux-system get gitrepository gateway-api -o json | jq -e --arg t "$1@" '.status.artifact.revision // "" | startswith($t)' >/dev/null; }
bundle() { k get crd httproutes.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}' 2>/dev/null || true; }
guard() { # the safe-upgrades policy and its binding: "<policy bundle> <binding bundle>", or "absent"
  local p b
  p=$(k get validatingadmissionpolicy safe-upgrades.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}' 2>/dev/null || true)
  b=$(k get validatingadmissionpolicybinding safe-upgrades.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}' 2>/dev/null || true)
  if [ -z "$p$b" ]; then echo absent; else echo "${p:-none} ${b:-none}"; fi
}
floor() { # the oldest bundle the active policy admits, from its own message ("... before v1.7.0 is prohibited")
  k get validatingadmissionpolicy safe-upgrades.gateway.networking.k8s.io -o json 2>/dev/null \
    | jq -r '[.spec.validations[].message | capture("before (?<v>v[0-9]+\\.[0-9]+\\.[0-9]+)") | .v][0] // empty' || true
}
older() { [ "$1" != "$2" ] && [ "$(printf '%s\n' "$1" "$2" | sort -V | head -n 1)" = "$1" ]; } # $1 < $2

# The CRDs to a tag, as a pull request moving infrastructure/sources/gateway-api.yaml does. When the active
# safe-upgrades policy forbids the tag, the rollback procedure of README.md, in its order: the source at the tag
# first, so that nothing can apply the newer policy again; then the policy and binding deleted; then a reconcile.
crds_to() { # phase tag
  local phase=$1 tag=$2 lowest
  lowest=$(floor)
  yq ".spec.ref.tag = \"$tag\"" "$repo/infrastructure/sources/gateway-api.yaml" | k apply --server-side -f - >/dev/null
  # infrastructure-crds as the cluster declares it, its dependency on infrastructure-sources aside (applied above).
  yq 'del(.spec.dependsOn)' "$repo/clusters/bretagne/infrastructure-crds.yaml" | k apply --server-side -f - >/dev/null
  reconcile gitrepository gateway-api
  if ! until_true 90 source_at "$tag"; then ko "$phase: GitRepository gateway-api never reached $tag"; return; fi
  reconcile kustomization infrastructure-crds
  if [ -n "$lowest" ] && older "$tag" "$lowest"; then
    if until_true 90 ks_at "$tag" False && ks | jq -r '.status.conditions[] | select(.type == "Ready") | .message' | grep -q 'safe-upgrades.gateway.networking.k8s.io'; then
      ok "$phase: infrastructure-crds refused $tag by safe-upgrades (floor $lowest), the source already at $tag"
    else
      ko "$phase: infrastructure-crds not refused on $tag under a floor of $lowest"; ks | jq '.status.conditions' || true
    fi
    k delete validatingadmissionpolicybinding safe-upgrades.gateway.networking.k8s.io >/dev/null
    k delete validatingadmissionpolicy safe-upgrades.gateway.networking.k8s.io >/dev/null
    reconcile kustomization infrastructure-crds
  fi
  if until_true 120 ks_at "$tag" True; then
    ok "$phase: infrastructure-crds Ready at $tag ($(ks | jq -r '.status.lastAppliedRevision'))"
  else
    ko "$phase: infrastructure-crds not Ready at $tag"; ks | jq '.status' || true
  fi
  [ "$(bundle)" = "$tag" ] && ok "$phase: CRDs at $tag" || ko "$phase: CRDs at $(bundle), not $tag"
  [ "$(guard)" = "$tag $tag" ] && ok "$phase: safe-upgrades policy and binding at $tag" || ko "$phase: safe-upgrades policy and binding: $(guard)"
}

# Traefik to a chart version, as a pull request moving infrastructure/gateway/release.yaml does: the HelmRelease
# itself (crds: Skip, its values, its remediation), reconciled by helm-controller.
hr() { k -n traefik get helmrelease traefik -o json; }
hr_at() {
  hr | jq -e --arg v "$1" '.status.observedGeneration == .metadata.generation
    and ([.status.conditions[]? | select(.type == "Ready")][0].status == "True")
    and (.status.history[0].chartVersion == $v) and (.status.history[0].status == "deployed")' >/dev/null
}
traefik_to() { # phase version
  local phase=$1 version=$2
  yq ".spec.chart.spec.version = \"$version\"" "$repo/infrastructure/gateway/release.yaml" | k apply --server-side -f - >/dev/null
  if until_true 180 hr_at "$version"; then
    ok "$phase: HelmRelease traefik Ready, $version deployed, $(hr | jq -r '"\(.status.installFailures // 0) install and \(.status.upgradeFailures // 0) upgrade failures"')"
  else
    ko "$phase: HelmRelease traefik not Ready at $version"; hr | jq '.status' || true
  fi
  k -n traefik rollout status deploy/traefik --timeout 3m >/dev/null
}
image() { k -n traefik get deploy traefik -o jsonpath='{.spec.template.spec.containers[0].image}'; }
restart_traefik() { # as after any reschedule
  k -n traefik rollout restart deploy/traefik >/dev/null
  k -n traefik rollout status deploy/traefik --timeout 3m >/dev/null
}

# --- What is served ------------------------------------------------------------------------------------------------

backend() {
  cat <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: demo
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: echo
  namespace: demo
spec:
  selector:
    matchLabels: { app: echo }
  template:
    metadata:
      labels: { app: echo }
    spec:
      containers:
        - name: echo
          image: $backend_image
          args: [netexec, --http-port=8080]
          ports: [{ containerPort: 8080 }]
          readinessProbe:
            httpGet: { path: /healthz, port: 8080 }
---
apiVersion: v1
kind: Service
metadata:
  name: echo
  namespace: demo
spec:
  selector: { app: echo }
  ports:
    - name: http
      port: 80
      targetPort: 8080
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: echo
  namespace: demo
spec:
  parentRefs:
    - name: bretagne-gateway
      namespace: traefik
      sectionName: https-cv
  hostnames: [arnault.bretagne.dev]
  rules:
    - backendRefs:
        - name: echo
          port: 80
      filters:
        - type: ResponseHeaderModifier
          responseHeaderModifier:
            set:
              - name: X-Gateway-Upgrade
                value: routed
---
# https-obsidian admits routes from the obsidian namespace only: this one must stay refused.
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: claims-obsidian
  namespace: demo
spec:
  parentRefs:
    - name: bretagne-gateway
      namespace: traefik
      sectionName: https-obsidian
  hostnames: [obsidian.bretagne.dev]
  rules:
    - backendRefs:
        - name: echo
          port: 80
EOF
}

port() { k -n traefik get svc traefik -o jsonpath="{.spec.ports[?(@.name==\"$1\")].nodePort}"; }
request() { # host scheme path -> code
  local p
  if [ "$2" = https ]; then p=$(port websecure); else p=$(port web); fi
  curl -sk -o /dev/null --max-time 5 --resolve "$1:$p:$node_ip" -D "$work/headers.txt" -w '%{http_code}' "$2://$1:$p$3" || true
}
eventually() { # description expected-code host scheme path [header]
  local code
  for _ in $(seq 1 60); do
    code=$(request "$3" "$4" "$5")
    if [ "$code" = "$2" ] && { [ -z "${6:-}" ] || grep -qi "^$6" "$work/headers.txt"; }; then ok "$1: $2"; return 0; fi
    sleep 2
  done
  ko "$1: expected $2${6:+ with $6}, got $code"; cat "$work/headers.txt" 2>/dev/null || true
}
route_condition() { # namespace name -> Accepted status/reason, as Traefik reports it
  k -n "$1" get httproute "$2" -o json \
    | jq -r '[.status.parents[]? | select(.controllerName=="traefik.io/gateway-controller") | .conditions[] | select(.type=="Accepted") | .status+"/"+.reason] | first // "none"'
}
programmed() { k -n traefik get gateway bretagne-gateway -o json | jq -e '.status.conditions[] | select(.type=="Programmed" and .status=="True")' >/dev/null; }
routes_settled() { [ "$(route_condition demo echo)" = True/Accepted ] && [ "$(route_condition demo claims-obsidian | cut -d/ -f1)" = False ]; }
# Sampled once the phase has converged (its traffic during the transition is probe_*'s).
serves() { # phase
  local phase=$1 refused
  until_true 30 programmed || true
  programmed && ok "$phase: Gateway bretagne-gateway Programmed, $(k -n traefik get gateway bretagne-gateway -o json | jq '.status.listeners | length') listeners" \
    || { ko "$phase: Gateway bretagne-gateway not Programmed"; k -n traefik get gateway bretagne-gateway -o json | jq '.status' || true; }
  until_true 30 routes_settled || true
  [ "$(route_condition demo echo)" = True/Accepted ] && ok "$phase: HTTPRoute demo/echo Accepted" || ko "$phase: HTTPRoute demo/echo $(route_condition demo echo)"
  refused=$(route_condition demo claims-obsidian)
  [ "${refused%%/*}" = False ] && ok "$phase: HTTPRoute demo/claims-obsidian refused by https-obsidian ($refused)" \
    || ko "$phase: HTTPRoute demo/claims-obsidian admitted by https-obsidian ($refused)"
  [ "$(route_condition traefik http-to-https-redirect)" = True/Accepted ] && ok "$phase: HTTPRoute traefik/http-to-https-redirect Accepted" \
    || ko "$phase: HTTPRoute traefik/http-to-https-redirect $(route_condition traefik http-to-https-redirect)"
  eventually "$phase: https://arnault.bretagne.dev/hostname, through the route and its filter" 200 arnault.bretagne.dev https /hostname 'x-gateway-upgrade: routed'
  eventually "$phase: http://arnault.bretagne.dev/ redirected to https" 301 arnault.bretagne.dev http / 'location: https://arnault.bretagne.dev'
  eventually "$phase: https://stremio.bretagne.dev/, a listener with no route here" 404 stremio.bretagne.dev https /
  eventually "$phase: https://obsidian.bretagne.dev/, the refused route not served" 404 obsidian.bretagne.dev https /
  log_errors "$phase"
}

# Requests through the edge every 200 ms while a phase moves, measured: how many, how many not 200, and the longest
# run of failures. Reported, not asserted: README.md states what was measured.
probe_start() {
  local p
  p=$(port websecure)
  ( while :; do
      printf '%s %s\n' "$(date +%s.%N)" "$(curl -sk -o /dev/null --max-time 2 --resolve "arnault.bretagne.dev:$p:$node_ip" \
        -w '%{http_code}' "https://arnault.bretagne.dev:$p/hostname" || true)"
      sleep 0.2
    done ) > "$work/probe.txt" 2>/dev/null &
  probe_pid=$!
}
probe_stop() { # phase
  sleep 5
  kill "$probe_pid" 2>/dev/null || true; wait "$probe_pid" 2>/dev/null || true
  awk -v phase="$1" '
    { n++; if ($2 == "200") { if (run > worst) { worst = run; wfrom = start; wto = $1 } run = 0 }
      else { bad++; codes[$2]++; if (run == 0) start = $1; run++ } }
    END { if (run > worst) { worst = run; wfrom = start; wto = $1 }
      c = ""; for (k in codes) c = c " " k "×" codes[k]
      printf "ℹ %s: traffic during the transition: %d requests, %d not 200%s%s\n", phase, n, bad,
        (bad ? " (" substr(c, 2) ")" : ""), (worst ? sprintf(", longest outage %d requests, %.1f s", worst, wto - wfrom) : "") }' "$work/probe.txt"
}

# Traefik's own log, in the format the values give it (log.format unset: "common", "<time> <LVL> <message>", colored; json
# also understood). Fails when the log cannot be read or holds no line in a known format, and checks first that the
# detector finds an error in this very format: one of the log's own lines, its level rewritten to ERR.
error_lines() { grep -E '^[^ ]+ (ERR|FTL|PNC) |"level":"(error|fatal|panic)"' || true; }
log_errors() { # phase
  local phase=$1 pods pod restarts sample n
  pods=$(k -n traefik get pods -l app.kubernetes.io/name=traefik -o json)
  restarts=$(jq '[.items[].status.containerStatuses[]?.restartCount] | add // 0' <<<"$pods")
  [ "$restarts" = 0 ] && ok "$phase: Traefik never restarted" || ko "$phase: Traefik restarted $restarts times"
  : > "$work/traefik.log"
  for pod in $(jq -r '.items[] | select(.metadata.deletionTimestamp == null) | .metadata.name' <<<"$pods"); do
    # Colored, as Traefik writes it without log.noColor: the ANSI sequences dropped before the format is read.
    if ! k -n traefik logs "$pod" --tail=-1 2>"$work/logs.err" | sed -E 's/\x1b\[[0-9;]*m//g' >> "$work/traefik.log"; then
      ko "$phase: Traefik's log unreadable ($pod): $(cat "$work/logs.err")"; return
    fi
  done
  sample=$(grep -E -m 1 '^[^ ]+ (TRC|DBG|INF|WRN) ' "$work/traefik.log" || true)
  if [ -z "$sample" ]; then ko "$phase: no line of Traefik's log in the common format ($(wc -l < "$work/traefik.log") lines)"; head -5 "$work/traefik.log"; return; fi
  if [ "$(sed -E 's/^([^ ]+) (TRC|DBG|INF|WRN) /\1 ERR /' <<<"$sample" | error_lines | wc -l)" != 1 ]; then
    ko "$phase: the error detector misses an ERR line in Traefik's format"; return
  fi
  n=$(error_lines < "$work/traefik.log" | wc -l)
  if [ "$n" = 0 ]; then ok "$phase: no error in Traefik's log ($(image), $(grep -cE '^[^ ]+ (TRC|DBG|INF|WRN|ERR|FTL|PNC) ' "$work/traefik.log") lines read)"
  else ko "$phase: $n errors in Traefik's log ($(image))"; error_lines < "$work/traefik.log" | head -20; fi
  grep -E '^[^ ]+ WRN ' "$work/traefik.log" | cut -d' ' -f3- | sed -E 's/ [a-zA-Z]+=.*//' | sort | uniq -c | sort -rn | head -5 \
    | while read -r count message; do echo "ℹ $phase: WRN ×$count: $message"; done || true
}

# --- A scenario ----------------------------------------------------------------------------------------------------

scenario() { # name from-gateway-api from-chart to-gateway-api to-chart
  local name=$1 fg=$2 fc=$3 tg=$4 tc=$5
  cluster="gateway-upgrade-$name"
  echo "ℹ scenario $name: Gateway API $fg -> $tg, Traefik chart $fc -> $tc"
  kind create cluster --name "$cluster" --image "$node_image" --kubeconfig "$KUBECONFIG" --wait 180s > "$work/kind.txt" 2>&1 \
    || { cat "$work/kind.txt"; exit 1; }
  trap 'kind delete cluster --name "$cluster" --kubeconfig "$KUBECONFIG" >/dev/null 2>&1 || true' EXIT
  # Every write below goes to this kind cluster: the context is named on each command, and checked once here.
  [ "$(k config current-context)" = "kind-$cluster" ] || { echo "✖ not on kind-$cluster"; exit 1; }
  node_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$cluster-control-plane")

  flux_install
  # What infrastructure-configs provides before the gateway layer: the PriorityClass the values name.
  k apply -f "$repo/infrastructure/configs/priorityclasses/priorityclasses.yaml" >/dev/null
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=bretagne.dev' \
    -addext 'subjectAltName=DNS:*.bretagne.dev,DNS:*.preview.bretagne.dev' \
    -keyout "$work/tls.key" -out "$work/tls.crt" 2>/dev/null

  local p="$name, from ($fg, $fc)"
  crds_to "$p" "$fg"
  # The gateway layer as kubectl kustomize renders it, the HelmRelease applied by traefik_to.
  "$kubectl_bin" kustomize "$repo/infrastructure/gateway" | yq 'select(.kind != "HelmRelease")' | k apply --server-side -f - >/dev/null
  k -n traefik create secret tls bretagne-tls --cert "$work/tls.crt" --key "$work/tls.key" >/dev/null
  k -n traefik create secret tls bretagne-preview-wildcard-tls --cert "$work/tls.crt" --key "$work/tls.key" >/dev/null
  traefik_to "$p" "$fc"
  backend | k apply --server-side -f - >/dev/null
  k -n demo rollout status deploy/echo --timeout 3m >/dev/null
  serves "$p"

  # The chart before the CRDs: what one merge can do, as infrastructure-gateway waits on infrastructure-crds being
  # Ready, not on it having applied the new tag (they read different sources).
  p="$name, chart first ($fg, $tc)"
  probe_start; traefik_to "$p" "$tc"; probe_stop "$p"
  serves "$p"

  p="$name, to ($tg, $tc)"
  probe_start; crds_to "$p" "$tg"; restart_traefik; probe_stop "$p"
  serves "$p"

  # Back, in README.md's order: the chart, then the CRDs.
  p="$name, back: the chart ($tg, $fc)"
  probe_start; traefik_to "$p" "$fc"; probe_stop "$p"
  serves "$p"

  p="$name, back: the CRDs ($fg, $fc)"
  probe_start; crds_to "$p" "$fg"; restart_traefik; probe_stop "$p"
  serves "$p"

  kind delete cluster --name "$cluster" --kubeconfig "$KUBECONFIG" >/dev/null 2>&1 || true
  trap - EXIT
}

# The upgrade this branch makes, from what runs.
scenario upgrade "$FROM_GATEWAY_API" "$FROM_TRAEFIK_CHART" "$branch_gateway_api" "$branch_traefik_chart"
# The pull request that would take it back, once it is live and from.env says so.
if [ "$FROM_GATEWAY_API $FROM_TRAEFIK_CHART" != "$branch_gateway_api $branch_traefik_chart" ]; then
  scenario rollback "$branch_gateway_api" "$branch_traefik_chart" "$FROM_GATEWAY_API" "$FROM_TRAEFIK_CHART"
fi

exit "$failed"
