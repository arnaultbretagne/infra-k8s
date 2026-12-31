# shellcheck shell=bash disable=SC2015,SC2034,SC2001 # ok() and ko() never fail; the variables are read by the ci.sh that sources this
# Shared by tests/observability-upgrade/ci.sh and tests/observability-webhook-recovery/ci.sh: the tools at pinned
# versions, the versions and values read from the repository (never restated), a kind cluster on the cluster's
# Kubernetes minor, the stand-ins for what the other layers provide, and helm runs the way helm-controller does them
# (hooks, --wait).
set -euo pipefail

lib=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$lib/../.." && pwd)
kubectl=${KUBECTL:-kubectl}
export KUBECTL=$kubectl
work="${RUNNER_TEMP:-$(mktemp -d)}/${TEST_NAME:?}"
bin="$work/bin"
mkdir -p "$bin"
export PATH="$bin:$PATH"
started=$(date +%s)
failed=0
ok() { echo "✔ $*"; }
ko() { echo "✖ $*"; failed=1; }
info() { echo "ℹ $*"; }
step() { echo; echo "── $* ($(( $(date +%s) - started ))s)"; }
check() { "$lib/live-check.sh" "$@" || failed=1; }
# A live-check that must report a ✖: a detection under test. Its ✖ lines are printed as ℹ.
detects() { # what... -- live-check args
  local what=$1 out; shift
  if out=$("$lib/live-check.sh" "$@"); then
    ko "$what: live-check $* passed, a ✖ was expected"; sed 's/^/    /' <<<"$out"
  else
    ok "$what: live-check $* reports it"; grep '✖' <<<"$out" | sed 's/^✖/    ℹ ✖/'
  fi
}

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
# The cluster's Kubernetes (v1.36.4, k0s), the node image the other kind tests run.
node_image='kindest/node:v1.36.4@sha256:099e049362a1526b2db71494e1947aae99bd16290d7c895f2b7ea312e3cbfaed'

# shellcheck source=from.env
. "$lib/from.env"
release() { yq '.spec.chart.spec.version' "$repo/$1"; }
to_crds=$(release infrastructure/controllers/prometheus-operator-crds/release.yaml)
to_kps=$(release observability/kube-prometheus-stack.yaml)
to_blackbox=$(release observability/blackbox-exporter.yaml)
to_alloy=$(release observability/alloy.yaml)
to_loki=$(release observability/loki.yaml)
pc_repo=$(yq '.spec.url' "$repo/infrastructure/sources/prometheus-community.yaml")
grafana_repo=$(yq '.spec.url' "$repo/infrastructure/sources/grafana.yaml")
for f in kube-prometheus-stack blackbox-exporter alloy loki; do
  yq '.spec.values' "$repo/observability/$f.yaml" > "$work/values-$f.yaml"
done
app_version() { helm show chart "$1" --repo "$pc_repo" --version "$2" | yq '.appVersion' | sed 's/^v//'; }
from_op=$(app_version prometheus-operator-crds "$FROM_CRDS")
to_op=$(app_version prometheus-operator-crds "$to_crds")
echo "ℹ from: CRDs $FROM_CRDS (operator $from_op), kube-prometheus-stack $FROM_KPS, blackbox $FROM_BLACKBOX, alloy $FROM_ALLOY, loki $FROM_LOKI"
echo "ℹ to:   CRDs $to_crds (operator $to_op), kube-prometheus-stack $to_kps, blackbox $to_blackbox, alloy $to_alloy, loki $to_loki"
[ "$(app_version kube-prometheus-stack "$to_kps")" = "$to_op" ] \
  && ok "kube-prometheus-stack $to_kps and prometheus-operator-crds $to_crds carry the same operator, v$to_op" \
  || ko "kube-prometheus-stack $to_kps is operator v$(app_version kube-prometheus-stack "$to_kps"), the CRDs $to_crds are v$to_op"

cluster() { # name
  kind create cluster --name "$1" --image "$node_image" --wait 180s > "$work/kind.txt" 2>&1 || { cat "$work/kind.txt"; exit 1; }
  # shellcheck disable=SC2064 # the name is fixed now
  trap "kind delete cluster --name $1 >/dev/null 2>&1 || true" EXIT
  # What the other layers provide: the namespaces, the local-path StorageClass (kind runs the same provisioner as
  # infrastructure/configs, under another class name), and the SOPS Secrets the values name, with stand-in values.
  # Flux's CRDs, as clusters/bretagne/flux-system installs them: kube-state-metrics' values watch them.
  yq 'select(.kind == "CustomResourceDefinition")' "$repo/clusters/bretagne/flux-system/gotk-components.yaml" \
    | "$kubectl" apply --server-side -f - >/dev/null
  # The directory host scripts write node-exporter's textfiles to (bootstrap/grub-guard).
  docker exec "$1-control-plane" mkdir -p /var/lib/node_exporter/textfile
  "$kubectl" create namespace flux-system >/dev/null
  "$kubectl" create namespace observability >/dev/null
  "$kubectl" apply -f - >/dev/null <<'EOF'
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: local-path
provisioner: rancher.io/local-path
reclaimPolicy: Delete
volumeBindingMode: WaitForFirstConsumer
EOF
  "$kubectl" -n observability create secret generic grafana-admin --from-literal=admin-user=admin \
    --from-literal=admin-password="$(openssl rand -hex 16)" >/dev/null
  "$kubectl" -n observability create secret generic grafana-oidc --from-literal=GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET=kind >/dev/null
  printf 'route:\n  receiver: "null"\nreceivers:\n  - name: "null"\n' > "$work/alertmanager.yaml"
  "$kubectl" -n observability create secret generic alertmanager-config --from-file=alertmanager.yaml="$work/alertmanager.yaml" >/dev/null
}

# helm upgrade --install with hooks and --wait, as helm-controller runs a HelmRelease.
helm_release() { # name chart repo version namespace [helm args...]
  local log="$work/helm-$1-$4.txt"
  if ! helm upgrade --install "$1" "$2" --repo "$3" --version "$4" --namespace "$5" "${@:6}" --wait --timeout 10m > "$log" 2>&1; then
    ko "helm $1 $4 failed:"; sed 's/^/    /' "$log"; return 1
  fi
  ok "helm $1 $4 deployed and Ready"
}
crds_release() { helm_release prometheus-operator-crds prometheus-operator-crds "$pc_repo" "$1" flux-system; }
# The operator rolls Prometheus and Alertmanager itself, after helm returns: wait for their StatefulSets to carry the
# image of their resource, then to be rolled out.
operated() { # resource statefulset container
  local want have deadline=$(( $(date +%s) + 600 ))
  want=$("$kubectl" -n observability get "$1" kps -o jsonpath='{.spec.image}')
  while :; do
    have=$("$kubectl" -n observability get sts "$2" -o jsonpath="{.spec.template.spec.containers[?(@.name==\"$3\")].image}" 2>/dev/null || true)
    [ "$have" = "$want" ] && break
    [ "$(date +%s)" -ge "$deadline" ] && { ko "$2: still on ${have:-nothing}, $want expected"; return 1; }
    sleep 5
  done
  "$kubectl" -n observability rollout status "sts/$2" --timeout 5m >/dev/null && ok "$2 rolled out on $want" \
    || { ko "$2 not rolled out on $want"; return 1; }
}
kps_release() { # version [helm args...]
  helm_release kube-prometheus-stack kube-prometheus-stack "$pc_repo" "$1" observability \
    -f "$work/values-kube-prometheus-stack.yaml" "${@:2}" || return 1
  operated prometheus prometheus-kps prometheus && operated alertmanager alertmanager-kps alertmanager
}
from_kps_args=(-f "$lib/from-kps-values.yaml")

# Wait until Prometheus has scraped every active target once (no "unknown" health left).
settled() {
  local data deadline=$(( $(date +%s) + 300 ))
  while :; do
    data=$("$kubectl" get --raw '/api/v1/namespaces/observability/services/http:kps-prometheus:9090/proxy/api/v1/targets?state=active' 2>/dev/null || true)
    if jq -e '.data.activeTargets | length > 0 and all(.health != "unknown")' <<<"$data" >/dev/null 2>&1; then return 0; fi
    [ "$(date +%s)" -ge "$deadline" ] && { ko "Prometheus has not scraped every target within 300s"; return 1; }
    sleep 10
  done
}

# Secret entries and CA as a digest, never the values.
secret_layout() { "$kubectl" -n observability get secret kps-admission -o json | jq -r '"\(.type) \(.data | keys | join(","))"'; }
ca_digest() { "$kubectl" -n observability get secret kps-admission -o json | jq -r '.data["ca.crt"] // .data.ca' | sha256sum | cut -c1-16; }
operator_cert_file() { "$kubectl" -n observability get deploy kps-operator -o json \
  | jq -r '.spec.template.spec.containers[0].args[] | select(startswith("--web.cert-file="))'; }

finish() {
  echo
  echo "ℹ $(( $(date +%s) - started ))s"
  exit "$failed"
}
