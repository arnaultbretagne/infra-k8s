# Run by the tests workflow from this folder (README.md). A disposable kind cluster: the CloudNativePG and
# Barman Cloud plugin charts pinned in infrastructure/controllers/cloudnativepg/, with their values. The three
# pairings a Flux rollout of those pins goes through archive WAL; the two with the pinned operator (old plugin,
# then pinned plugin) also recover a new Cluster from the object store.
set -euo pipefail

# Tools, checked against their sha256 (the previews e2e pins the same kind, node image and helm).
KIND_URL=https://github.com/kubernetes-sigs/kind/releases/download/v0.33.0/kind-linux-amd64
KIND_SHA256=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d
KIND_NODE_IMAGE=kindest/node:v1.36.4@sha256:099e049362a1526b2db71494e1947aae99bd16290d7c895f2b7ea312e3cbfaed
HELM_URL=https://get.helm.sh/helm-v3.19.0-linux-amd64.tar.gz
HELM_SHA256=a7f81ce08007091b86d8bd696eb4d86b8d0f2e1b9f6c714be62f82f96a594496
YQ_URL=https://github.com/mikefarah/yq/releases/download/v4.47.2/yq_linux_amd64
YQ_SHA256=1bb99e1019e23de33c7e6afc23e93dad72aad6cf2cb03c797f068ea79814ddb0

# Where the cluster starts: the pair that ran on the cluster when this test was written (2026-12-31),
# before the upgrade to the pins. Move them with the pins once the upgrade has rolled out.
FROM_CNPG_CHART=0.29.1
FROM_PLUGIN_CHART=0.8.1

REPO=$(git rev-parse --show-toplevel)
CTRL=$REPO/infrastructure/controllers
dir="${RUNNER_TEMP:-$(mktemp -d)}/cnpg-barman"
mkdir -p "$dir/bin"
export PATH="$dir/bin:$PATH"
curl -fsSL --retry 5 -o "$dir/bin/kind" "$KIND_URL"
echo "$KIND_SHA256  $dir/bin/kind" | sha256sum -c -
curl -fsSL --retry 5 -o "$dir/helm.tgz" "$HELM_URL"
echo "$HELM_SHA256  $dir/helm.tgz" | sha256sum -c -
tar -xzf "$dir/helm.tgz" -C "$dir" linux-amd64/helm && mv "$dir/linux-amd64/helm" "$dir/bin/helm"
curl -fsSL --retry 5 -o "$dir/bin/yq" "$YQ_URL"
echo "$YQ_SHA256  $dir/bin/yq" | sha256sum -c -
chmod +x "$dir/bin/"*

pin() { yq -e '.spec.chart.spec.version' "$1"; }
values() { yq '.spec.values' "$1" > "$2"; }
CM_CHART=$(pin "$CTRL/cert-manager/release.yaml")
CNPG_CHART=$(pin "$CTRL/cloudnativepg/release.yaml")
PLUGIN_CHART=$(pin "$CTRL/cloudnativepg/plugin-barman-cloud.yaml")
values "$CTRL/cert-manager/release.yaml" "$dir/cm.yaml"
values "$CTRL/cloudnativepg/release.yaml" "$dir/cnpg.yaml"
values "$CTRL/cloudnativepg/plugin-barman-cloud.yaml" "$dir/plugin.yaml"
echo "ℹ cert-manager $CM_CHART; cloudnative-pg $FROM_CNPG_CHART -> $CNPG_CHART; plugin-barman-cloud $FROM_PLUGIN_CHART -> $PLUGIN_CHART"

ok() { echo "✔ $*"; }
fail() {
  echo "✖ $*"
  kubectl get pods -A -o wide || true
  kubectl -n test get clusters.postgresql.cnpg.io,backups.postgresql.cnpg.io,pods -o wide || true
  kubectl -n test describe clusters.postgresql.cnpg.io || true
  for p in $(kubectl -n test get pods -o name 2>/dev/null); do kubectl -n test logs "$p" --all-containers --tail=40 || true; done
  kubectl -n cnpg-system logs deploy/cloudnative-pg --tail=60 || true
  kubectl -n cnpg-system logs deploy/plugin-barman-cloud --tail=60 || true
  exit 1
}
# until <seconds> <description> <command...>
until_ok() {
  local deadline=$((SECONDS + $1)) what=$2; shift 2
  until "$@" >/dev/null 2>&1; do
    [ $SECONDS -lt $deadline ] || fail "timed out: $what"
    sleep 3
  done
}
psql_on() { kubectl -n test exec "$1" -c postgres -- psql -XtAq -v ON_ERROR_STOP=1 -c "$2"; }
primary() { kubectl -n test get clusters.postgresql.cnpg.io "$1" -o jsonpath='{.status.currentPrimary}'; }
ready() { [ "$(kubectl -n test get clusters.postgresql.cnpg.io "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ]; }
plugin_sidecar() { kubectl -n cnpg-system get configmap -o json | yq -p json -e '[.items[].data.SIDECAR_IMAGE | select(. != null)][0]'; }
image_of() { kubectl -n test get pod "$1" -o json | yq -p json -e "[(.spec.initContainers[], .spec.containers[]) | select(.name == \"$2\") | .image][0]"; }

kind create cluster --name cnpg-barman --image "$KIND_NODE_IMAGE" --wait 180s

helm repo add jetstack https://charts.jetstack.io >/dev/null
helm repo add cnpg https://cloudnative-pg.github.io/charts >/dev/null
helm repo update >/dev/null
# The cluster's values, but Gateway API support off: kind has no Gateway API CRDs.
helm install cert-manager jetstack/cert-manager -n cert-manager --create-namespace --version "$CM_CHART" \
  -f "$dir/cm.yaml" --set config.enableGatewayAPI=false --wait --timeout 5m
helm install cloudnative-pg cnpg/cloudnative-pg -n cnpg-system --create-namespace --version "$FROM_CNPG_CHART" \
  -f "$dir/cnpg.yaml" --wait --timeout 5m
helm install plugin-barman-cloud cnpg/plugin-barman-cloud -n cnpg-system --version "$FROM_PLUGIN_CHART" \
  -f "$dir/plugin.yaml" --wait --timeout 5m
ok "cert-manager $CM_CHART, cloudnative-pg $FROM_CNPG_CHART, plugin-barman-cloud $FROM_PLUGIN_CHART installed"

kubectl create namespace test >/dev/null
kubectl -n test apply -f s3.yaml >/dev/null
kubectl -n test rollout status deploy/s3 --timeout=180s
kubectl -n test apply -f cluster.yaml >/dev/null
until_ok 420 "Cluster pg ready" ready pg
P=$(primary pg)
psql_on "$P" "create table t (step text); insert into t values ('start')"

# Insert a row, switch WAL and wait until the archiver has shipped that segment, from this Pod.
archived() {
  local pod=$1 step=$2 seg
  psql_on "$pod" "insert into t values ('$step')"
  seg=$(psql_on "$pod" "select pg_walfile_name(pg_switch_wal())")
  until_ok 180 "WAL $seg archived by $pod" \
    bash -c "[ \"\$(kubectl -n test exec $pod -c postgres -- psql -XtAqc \"select coalesce(last_archived_wal,'') >= '$seg' and (last_failed_time is null or last_failed_time < last_archived_time) from pg_stat_archiver\")\" = t ]"
  ok "$step: WAL $seg archived by $pod"
}
# Base backup through the plugin, a row after it (only in the WAL archive), then a new Cluster recovered from
# the object store must hold every row: restore of the base backup and replay of the archived WAL.
recovered() {
  local stage=$1 want
  kubectl -n test apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata: {name: backup-$stage}
spec:
  cluster: {name: pg}
  method: plugin
  pluginConfiguration: {name: barman-cloud.cloudnative-pg.io}
EOF
  until_ok 300 "Backup backup-$stage completed" \
    bash -c "[ \"\$(kubectl -n test get backups.postgresql.cnpg.io backup-$stage -o jsonpath='{.status.phase}')\" = completed ]"
  ok "$stage: base backup completed"
  archived "$(primary pg)" "after-backup-$stage"
  want=$(psql_on "$(primary pg)" "select string_agg(step, ',' order by step) from t")
  local sidecar seen="" jobs="" j deadline=$((SECONDS + 600))
  sidecar=$(plugin_sidecar)
  sed "s/NAME/restore-$stage/" restore.yaml | kubectl -n test apply -f - >/dev/null
  # Watched while it bootstraps: once recovered, CNPG replaces the Pod with a plain instance Pod.
  until ready "restore-$stage"; do
    [ $SECONDS -lt $deadline ] || fail "timed out: Cluster restore-$stage ready"
    if [ -z "$seen" ]; then
      seen=$(kubectl -n test get pod "restore-$stage-1" -o json 2>/dev/null \
        | yq -p json '[.spec.initContainers[] | .name + "=" + .image] | join(" ")' 2>/dev/null) || seen=""
    fi
    j=$(kubectl -n test get jobs -o name 2>/dev/null) || j=""
    [ -z "$j" ] || jobs="$jobs $j"
    sleep 2
  done
  echo "ℹ $stage: restore-$stage-1 bootstrapped with init containers: ${seen:-none seen}"
  [[ " $seen " == *" bootstrap-instance="* ]] || fail "$stage: restore-$stage-1 did not bootstrap in a bootstrap-instance init container"
  [[ " $seen " == *" plugin-barman-cloud=$sidecar "* ]] || fail "$stage: restore-$stage-1 did not run the $sidecar sidecar during recovery"
  [ -z "$jobs" ] || fail "$stage: bootstrap Job(s) seen:$jobs"
  local rp got
  rp=$(primary "restore-$stage")
  got=$(psql_on "$rp" "select string_agg(step, ',' order by step) from t")
  [ "$got" = "$want" ] || fail "$stage: restore-$stage holds '$got', the source '$want'"
  ok "$stage: restore-$stage recovered every row ($got), in restore-$stage-1's bootstrap-instance init container with sidecar $sidecar, no Job"
  kubectl -n test delete clusters.postgresql.cnpg.io "restore-$stage" --wait=true >/dev/null
}

# 1. Today's pair.
archived "$P" "live-pair"

# 2. The operator upgrade: plugin-barman-cloud dependsOn cloudnative-pg, so this pairing runs first.
helm upgrade cloudnative-pg cnpg/cloudnative-pg -n cnpg-system --version "$CNPG_CHART" -f "$dir/cnpg.yaml" --wait --timeout 5m
op_image=$(kubectl -n cnpg-system get deploy cloudnative-pg -o jsonpath='{.spec.template.spec.containers[0].image}')
until_ok 420 "pg rolled to $op_image" \
  bash -c "p=\$(kubectl -n test get clusters.postgresql.cnpg.io pg -o jsonpath='{.status.currentPrimary}'); [ \"\$(kubectl -n test get pod \$p -o jsonpath='{.spec.initContainers[?(@.name==\"bootstrap-controller\")].image}')\" = '$op_image' ]"
until_ok 300 "Cluster pg ready after the operator upgrade" ready pg
P=$(primary pg)
ok "operator upgrade: $P rolled to $op_image, sidecar $(image_of "$P" plugin-barman-cloud)"
archived "$P" "new-operator-old-plugin"
recovered mixed

# 3. The plugin upgrade: the pins.
helm upgrade plugin-barman-cloud cnpg/plugin-barman-cloud -n cnpg-system --version "$PLUGIN_CHART" -f "$dir/plugin.yaml" --wait --timeout 5m
sidecar=$(plugin_sidecar)
until_ok 420 "pg rolled to $sidecar" bash -c "[ \"\$(kubectl -n test get pod \$(kubectl -n test get clusters.postgresql.cnpg.io pg -o jsonpath='{.status.currentPrimary}') -o json | yq -p json '[(.spec.initContainers[], .spec.containers[]) | select(.name == \"plugin-barman-cloud\") | .image][0]')\" = '$sidecar' ]"
until_ok 300 "Cluster pg ready after the plugin upgrade" ready pg
P=$(primary pg)
ok "plugin upgrade: $P rolled to sidecar $sidecar"
archived "$P" "pins"
recovered pins

echo "ℹ all three pairings archived WAL; the two with the pinned operator (old plugin, pinned plugin) recovered from it"
