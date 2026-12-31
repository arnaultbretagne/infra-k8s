# shellcheck shell=bash disable=SC2015 # ok() never fails: A && ok || ko is an if-then-else
# Run by the tests workflow from this folder (tests/README.md); by hand, README.md.
# The Gateway API CRDs and Traefik, upgraded in kind from what the cluster runs (from.env) to what this branch pins
# (infrastructure/sources/gateway-api.yaml, infrastructure/gateway/release.yaml), in the order Flux can apply them,
# then rolled back. Read from the repository, never restated: the CRD tag and path, the chart version and its
# values, the Gateway and its routes (`kubectl kustomize infrastructure/gateway`, the HelmRelease aside).
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
kubectl=${KUBECTL:-kubectl}
work="${RUNNER_TEMP:-$(mktemp -d)}/gateway-upgrade"
bin="$work/bin"
mkdir -p "$bin"
export PATH="$bin:$PATH"

fetch() { # name url sha256
  curl -fsSL --retry 5 -o "$work/$1.dl" "$2"
  echo "$3  $work/$1.dl" | sha256sum -c - >/dev/null
}
fetch kind https://github.com/kubernetes-sigs/kind/releases/download/v0.33.0/kind-linux-amd64 \
  aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d
install -m 0755 "$work/kind.dl" "$bin/kind"
fetch helm https://get.helm.sh/helm-v3.19.0-linux-amd64.tar.gz \
  a7f81ce08007091b86d8bd696eb4d86b8d0f2e1b9f6c714be62f82f96a594496
tar -xzf "$work/helm.dl" -C "$work" linux-amd64/helm && install -m 0755 "$work/linux-amd64/helm" "$bin/helm"
fetch yq https://github.com/mikefarah/yq/releases/download/v4.55.1/yq_linux_amd64 \
  6e92be74575f4a03255b0aff9f7fcba37071a26c955387d4f62ca21ed4e190e9
install -m 0755 "$work/yq.dl" "$bin/yq"
# The cluster's Kubernetes minor (v1.36, k0s), the node image the previews e2e test runs.
node_image='kindest/node:v1.36.4@sha256:099e049362a1526b2db71494e1947aae99bd16290d7c895f2b7ea312e3cbfaed'
backend_image='registry.k8s.io/e2e-test-images/agnhost:2.53'

# shellcheck source=from.env
. "$here/from.env"
to_gateway_api=$(yq '.spec.ref.tag' "$repo/infrastructure/sources/gateway-api.yaml")
crd_path=$(yq '.spec.path' "$repo/clusters/bretagne/infrastructure-crds.yaml")
to_traefik_chart=$(yq '.spec.chart.spec.version' "$repo/infrastructure/gateway/release.yaml")
chart_repo=$(yq '.spec.url' "$repo/infrastructure/sources/traefik.yaml")
yq '.spec.values' "$repo/infrastructure/gateway/release.yaml" > "$work/values.yaml"
# The HelmRelease's `crds: Skip`, as helm-controller runs it.
yq -e '.spec.install.crds == "Skip" and .spec.upgrade.crds == "Skip"' "$repo/infrastructure/gateway/release.yaml" >/dev/null
echo "ℹ from: Gateway API $FROM_GATEWAY_API, Traefik chart $FROM_TRAEFIK_CHART"
echo "ℹ to:   Gateway API $to_gateway_api ($crd_path), Traefik chart $to_traefik_chart ($chart_repo)"

failed=0
ok() { echo "✔ $*"; }
ko() { echo "✖ $*"; failed=1; }

# The CRDs as infrastructure-crds applies them: the kustomization at the tag's path, server-side.
crds() { # tag -> rendered file
  local dir="$work/gateway-api-$1"
  [ -d "$dir" ] || git clone -q --depth 1 -b "$1" https://github.com/kubernetes-sigs/gateway-api.git "$dir" 2>/dev/null
  "$kubectl" kustomize "$dir/$crd_path" > "$work/crds-$1.yaml"
  echo "$work/crds-$1.yaml"
}
traefik() { # chart version
  helm upgrade --install traefik traefik --repo "$chart_repo" --version "$1" --namespace traefik \
    --skip-crds -f "$work/values.yaml" --wait --timeout 5m > "$work/helm.txt" 2>&1 || { cat "$work/helm.txt"; return 1; }
  "$kubectl" -n traefik rollout status deploy/traefik --timeout 3m >/dev/null
}
bundle() { "$kubectl" get crd httproutes.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}'; }
image() { "$kubectl" -n traefik get deploy traefik -o jsonpath='{.spec.template.spec.containers[0].image}'; }

kind create cluster --name gateway-upgrade --image "$node_image" --wait 180s > "$work/kind.txt" 2>&1 || { cat "$work/kind.txt"; exit 1; }
trap 'kind delete cluster --name gateway-upgrade >/dev/null 2>&1 || true' EXIT
node_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' gateway-upgrade-control-plane)

# What infrastructure-configs provides before the gateway layer: the PriorityClass the values name.
"$kubectl" apply -f "$repo/infrastructure/configs/priorityclasses/priorityclasses.yaml" >/dev/null

# A self-signed stand-in for cert-manager's certificates, on the Secrets the listeners reference.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=bretagne.dev' \
  -addext 'subjectAltName=DNS:*.bretagne.dev,DNS:*.preview.bretagne.dev' \
  -keyout "$work/tls.key" -out "$work/tls.crt" 2>/dev/null

# One backend, routed like the apps are: a namespace of its own, a ResponseHeaderModifier, one listener.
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

port() { "$kubectl" -n traefik get svc traefik -o jsonpath="{.spec.ports[?(@.name==\"$1\")].nodePort}"; }
request() { # host scheme path -> "code header"
  local p host=$1 scheme=$2 path=$3
  if [ "$scheme" = https ]; then p=$(port websecure); else p=$(port web); fi
  curl -sk -o /dev/null --max-time 5 --resolve "$host:$p:$node_ip" -D "$work/headers.txt" \
    -w '%{http_code}' "$scheme://$host:$p$path" || true
}
eventually() { # description expected-code host scheme path [header]
  local code
  for _ in $(seq 1 60); do
    code=$(request "$3" "$4" "$5")
    if [ "$code" = "$2" ] && { [ -z "${6:-}" ] || grep -qi "^$6" "$work/headers.txt"; }; then
      ok "$1: $2"; return 0
    fi
    sleep 2
  done
  ko "$1: expected $2${6:+ with $6}, got $code"; cat "$work/headers.txt" 2>/dev/null || true
}
route_condition() { # namespace name -> Accepted status/reason from Traefik
  "$kubectl" -n "$1" get httproute "$2" -o json \
    | jq -r '[.status.parents[]? | select(.controllerName=="traefik.io/gateway-controller") | .conditions[] | select(.type=="Accepted") | .status+"/"+.reason] | first // "none"'
}
serves() { # phase
  local phase=$1 accepted refused
  for _ in $(seq 1 30); do
    if "$kubectl" -n traefik get gateway bretagne-gateway -o json \
      | jq -e '.status.conditions[] | select(.type=="Programmed" and .status=="True")' >/dev/null; then break; fi
    sleep 2
  done
  if "$kubectl" -n traefik get gateway bretagne-gateway -o json \
    | jq -e '.status.conditions[] | select(.type=="Programmed" and .status=="True")' >/dev/null; then
    ok "$phase: Gateway bretagne-gateway Programmed, $("$kubectl" -n traefik get gateway bretagne-gateway -o json | jq '.status.listeners | length') listeners"
  else
    ko "$phase: Gateway bretagne-gateway not Programmed"; "$kubectl" -n traefik get gateway bretagne-gateway -o yaml | yq '.status'
  fi
  for _ in $(seq 1 30); do
    accepted=$(route_condition demo echo); refused=$(route_condition demo claims-obsidian)
    [ "$accepted" = True/Accepted ] && [ "${refused%%/*}" = False ] && break
    sleep 2
  done
  [ "$accepted" = True/Accepted ] && ok "$phase: HTTPRoute demo/echo Accepted" || ko "$phase: HTTPRoute demo/echo $accepted"
  [ "${refused%%/*}" = False ] && ok "$phase: HTTPRoute demo/claims-obsidian refused by https-obsidian ($refused)" \
    || ko "$phase: HTTPRoute demo/claims-obsidian admitted by https-obsidian ($refused)"
  [ "$(route_condition traefik http-to-https-redirect)" = True/Accepted ] && ok "$phase: HTTPRoute traefik/http-to-https-redirect Accepted" \
    || ko "$phase: HTTPRoute traefik/http-to-https-redirect $(route_condition traefik http-to-https-redirect)"
  eventually "$phase: https://arnault.bretagne.dev/hostname, through the route and its filter" 200 arnault.bretagne.dev https /hostname 'x-gateway-upgrade: routed'
  eventually "$phase: http://arnault.bretagne.dev/ redirected to https" 301 arnault.bretagne.dev http / 'location: https://arnault.bretagne.dev'
  eventually "$phase: https://stremio.bretagne.dev/, a listener with no route here" 404 stremio.bretagne.dev https /
  eventually "$phase: https://obsidian.bretagne.dev/, the refused route not served" 404 obsidian.bretagne.dev https /
}
errors() { # Traefik's own error lines since its pod started, in the phase $phase_name
  "$kubectl" -n traefik logs deploy/traefik --tail=-1 > "$work/traefik.log" 2>&1 || true
  local n
  n=$(grep -c '"level":"error"' "$work/traefik.log" || true)
  if [ "$n" = 0 ]; then ok "$phase_name: no error in Traefik's log ($(image))"
  else ko "$phase_name: $n errors in Traefik's log ($(image))"; grep '"level":"error"' "$work/traefik.log" | head -20; fi
  grep '"level":"warn"' "$work/traefik.log" | jq -r '.message' 2>/dev/null | sort | uniq -c | sort -rn | head -10 \
    | while read -r count message; do echo "ℹ $phase_name: warn ×$count: $message"; done || true
}

# 1. What the cluster runs.
phase_name="from ($FROM_GATEWAY_API, $FROM_TRAEFIK_CHART)"
"$kubectl" apply --server-side -f "$(crds "$FROM_GATEWAY_API")" >/dev/null
"$kubectl" wait --for condition=Established crd --all --timeout 60s >/dev/null
"$kubectl" kustomize "$repo/infrastructure/gateway" | yq 'select(.kind != "HelmRelease")' > "$work/gateway.yaml"
"$kubectl" apply --server-side -f "$work/gateway.yaml" >/dev/null
"$kubectl" -n traefik create secret tls bretagne-tls --cert "$work/tls.crt" --key "$work/tls.key" >/dev/null
"$kubectl" -n traefik create secret tls bretagne-preview-wildcard-tls --cert "$work/tls.crt" --key "$work/tls.key" >/dev/null
traefik "$FROM_TRAEFIK_CHART"
backend | "$kubectl" apply --server-side -f - >/dev/null
"$kubectl" -n demo rollout status deploy/echo --timeout 3m >/dev/null
echo "ℹ $phase_name: CRDs $(bundle), $(image)"
serves "$phase_name"

# 2. The race one merge can produce: infrastructure-gateway waits on infrastructure-crds being Ready, not on it having
#    applied the new tag (they read different sources), so the new Traefik can start on the old CRDs.
phase_name="new Traefik on old CRDs ($FROM_GATEWAY_API, $to_traefik_chart)"
traefik "$to_traefik_chart"
echo "ℹ $phase_name: CRDs $(bundle), $(image)"
serves "$phase_name"

# 3. The CRDs follow: what the branch pins.
phase_name="to ($to_gateway_api, $to_traefik_chart)"
"$kubectl" apply --server-side -f "$(crds "$to_gateway_api")" >/dev/null
"$kubectl" wait --for condition=Established crd --all --timeout 60s >/dev/null
[ "$(bundle)" = "$to_gateway_api" ] && ok "$phase_name: CRDs at $to_gateway_api" || ko "$phase_name: CRDs at $(bundle)"
# Traefik restarted on the new CRDs, as after any reschedule.
"$kubectl" -n traefik rollout restart deploy/traefik >/dev/null
"$kubectl" -n traefik rollout status deploy/traefik --timeout 3m >/dev/null
serves "$phase_name"
errors

# 4. Rollback, step 1: the chart alone, on the new CRDs (the same served and stored versions).
phase_name="rollback of the chart ($to_gateway_api, $FROM_TRAEFIK_CHART)"
traefik "$FROM_TRAEFIK_CHART"
echo "ℹ $phase_name: CRDs $(bundle), $(image)"
serves "$phase_name"

# 5. Rollback, step 2: the CRDs. infrastructure-crds applies the CRDs first and stops on an error, so the old tag alone
#    meets the new safe-upgrades ValidatingAdmissionPolicy, which refuses any bundle older than itself.
phase_name="rollback of the CRDs ($FROM_GATEWAY_API, $FROM_TRAEFIK_CHART)"
from_crds=$(crds "$FROM_GATEWAY_API")
if [ "$FROM_GATEWAY_API" != "$to_gateway_api" ]; then
  sleep 5 # the policy, compiled
  if yq 'select(.kind == "CustomResourceDefinition")' "$from_crds" | "$kubectl" apply --server-side -f - > "$work/downgrade.txt" 2>&1; then
    ko "$phase_name: the CRDs of $FROM_GATEWAY_API were accepted over $to_gateway_api without removing safe-upgrades (README.md's rollback is wrong)"
  elif grep -q 'safe-upgrades.gateway.networking.k8s.io' "$work/downgrade.txt"; then
    ok "$phase_name: $FROM_GATEWAY_API refused over $to_gateway_api by safe-upgrades, as the rollback plan says"
  else
    ko "$phase_name: $FROM_GATEWAY_API refused for another reason"; cat "$work/downgrade.txt"
  fi
  # The rollback plan's manual step, then what infrastructure-crds applies.
  "$kubectl" delete validatingadmissionpolicybinding safe-upgrades.gateway.networking.k8s.io >/dev/null
  "$kubectl" delete validatingadmissionpolicy safe-upgrades.gateway.networking.k8s.io >/dev/null
  sleep 5
fi
if "$kubectl" apply --server-side -f "$from_crds" > "$work/downgrade.txt" 2>&1; then
  ok "$phase_name: CRDs back at $(bundle)"
else
  ko "$phase_name: CRDs of $FROM_GATEWAY_API not applied"; cat "$work/downgrade.txt"
fi
"$kubectl" -n traefik rollout restart deploy/traefik >/dev/null
"$kubectl" -n traefik rollout status deploy/traefik --timeout 3m >/dev/null
serves "$phase_name"

exit "$failed"
