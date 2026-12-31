#!/usr/bin/env bash
# Puts the monitoring.coreos.com CRDs back exactly as prometheus-operator-crds VERSION ships them: whole objects
# (kubectl replace), whatever state a partial update left them in and whatever Helm's release record says. The
# recovery of README.md (Rollback) for a partial CRD update, and how ci.sh makes one. CRs are untouched: the CRDs are
# replaced, never deleted. Helm's ownership metadata is kept, so the HelmRelease goes on managing them.
#
#   replace-crds.sh VERSION [CRD name...]     all ten CRDs, or only those named
set -euo pipefail
[ $# -ge 1 ] || { sed -n 's/^#   //p' "$0" >&2; exit 2; }
kubectl=${KUBECTL:-kubectl}
version=$1; shift
dir=$(mktemp -d)
helm template prometheus-operator-crds prometheus-operator-crds --repo https://prometheus-community.github.io/helm-charts \
  --version "$version" > "$dir/crds.yaml"
yq 'select(.kind == "CustomResourceDefinition")
  | .metadata.labels["app.kubernetes.io/managed-by"] = "Helm"
  | .metadata.annotations["meta.helm.sh/release-name"] = "prometheus-operator-crds"
  | .metadata.annotations["meta.helm.sh/release-namespace"] = "flux-system"' "$dir/crds.yaml" > "$dir/owned.yaml"
names=("$@")
[ ${#names[@]} -gt 0 ] || mapfile -t names < <(yq -N '.metadata.name' "$dir/owned.yaml")
for name in "${names[@]}"; do
  yq "select(.metadata.name == \"$name\")" "$dir/owned.yaml" | grep -q . || { echo "no CRD $name in $version" >&2; exit 1; }
  # kubectl replace takes the live resourceVersion when the manifest has none.
  yq "select(.metadata.name == \"$name\")" "$dir/owned.yaml" | "$kubectl" replace -f -
done
