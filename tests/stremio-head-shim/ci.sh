# Run by the tests workflow from this folder (tests/README.md); by hand, README.md.
# 1. kubeconform on `kubectl kustomize apps/stremio`, strict, every object against a schema
#    (Kubernetes 1.36 and the CRDs), schemas pinned to commits. The SOPS Secrets are skipped:
#    their `sops:` key is stripped by Flux on decryption, never applied.
# 2. The Tam-Taro templates against AIOStreams' resolver at the tag deployment.yaml deploys.
# 3. The shim, live (npm test).
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
kubectl=${KUBECTL:-kubectl}

version=0.8.0
sha256=9bc2bffbf71f261128533edaf912153948b7ff238f9a531ae6d34466ec287883
k8s_schemas=d1c4696e4196b30341bd6831f1eaead0585ce936   # yannh/kubernetes-json-schema
crd_schemas=3b743852b824013b4c6f16fbe7668882adb3e9af   # datreeio/CRDs-catalog
dir="${RUNNER_TEMP:-$(mktemp -d)}/kubeconform"
mkdir -p "$dir"
curl -fsSL --retry 5 -o "$dir/kubeconform.tar.gz" \
  "https://github.com/yannh/kubeconform/releases/download/v$version/kubeconform-linux-amd64.tar.gz"
echo "$sha256  $dir/kubeconform.tar.gz" | sha256sum -c -
tar -xzf "$dir/kubeconform.tar.gz" -C "$dir" kubeconform

"$kubectl" kustomize "$repo/apps/stremio" > "$dir/stremio.yaml"
echo "ℹ kubectl kustomize apps/stremio: $(grep -c '^kind:' "$dir/stremio.yaml") objects"
if "$dir/kubeconform" -strict -summary -kubernetes-version 1.36.0 -skip Secret \
  -schema-location "https://raw.githubusercontent.com/yannh/kubernetes-json-schema/$k8s_schemas/{{.NormalizedKubernetesVersion}}-standalone{{.StrictSuffix}}/{{.ResourceKind}}{{.KindSuffix}}.json" \
  -schema-location "https://raw.githubusercontent.com/datreeio/CRDs-catalog/$crd_schemas/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
  "$dir/stremio.yaml" > "$dir/kubeconform.txt" 2>&1; then
  echo "✔ kubeconform v$version: $(tail -n 1 "$dir/kubeconform.txt")"
else
  cat "$dir/kubeconform.txt"
  echo "✖ kubeconform v$version: $(tail -n 1 "$dir/kubeconform.txt")"
  exit 1
fi

tag=$(grep -oE 'viren070/aiostreams:v[0-9]+\.[0-9]+\.[0-9]+' "$repo/apps/stremio/deployment.yaml" | head -n 1)
if node "$repo/apps/stremio/templates/tamtaro-fr/generate.mjs" --check > "$dir/generate.txt" 2>&1; then
  sed 's/^/ℹ /' "$dir/generate.txt"
  echo "✔ generate.mjs --check against the resolver of $tag: every overlay up to date"
else
  cat "$dir/generate.txt"
  echo "✖ generate.mjs --check against the resolver of $tag (stale template, or the resolver broke)"
  exit 1
fi

npm ci --no-audit --no-fund
npm test
