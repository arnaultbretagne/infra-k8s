# Run by the tests workflow from this folder (tests/README.md); by hand, README.md. The refreshers' Node, inside the
# image apps/agora-gateway pins: every node:*-alpine there is one image, pulled by digest and run with docker, and
# this folder's test and the three refresher suites (tests/agora-gateway, tests/agora-gateway-antigravity) run on its
# own node. No secret: the CA, the ServiceAccount token and the client secret are made for the run.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
kubectl_bin=$(command -v "${KUBECTL:-kubectl}")
work="${RUNNER_TEMP:-$(mktemp -d)}/agora-gateway-node"
rm -rf "$work"
mkdir -p "$work/sa" "$work/tls" "$work/previews-client"

mapfile -t images < <("$kubectl_bin" kustomize "$repo/apps/agora-gateway" | sed -n 's/^ *image: \(node:[^ ]*\)$/\1/p' | sort -u)
if [ "${#images[@]}" -ne 1 ]; then
  echo "✖ apps/agora-gateway runs ${#images[@]} node images, not one: ${images[*]}"
  exit 1
fi
image=${images[0]}
docker pull -q "$image"
echo "ℹ $image: node $(docker run --rm "$image" node -p process.version)"

# The run's cluster CA (the ServiceAccount's ca.crt), and the stand-in API server's certificate for 127.0.0.1.
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=test cluster CA' -keyout "$work/tls/ca.key" \
  -out "$work/sa/ca.crt" -addext basicConstraints=critical,CA:true -addext keyUsage=critical,keyCertSign,cRLSign 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj '/CN=kubernetes' -keyout "$work/tls/server.key" -out "$work/tls/server.csr" 2>/dev/null
printf 'subjectAltName=IP:127.0.0.1\nextendedKeyUsage=serverAuth\n' > "$work/tls/server.ext"
openssl x509 -req -in "$work/tls/server.csr" -CA "$work/sa/ca.crt" -CAkey "$work/tls/ca.key" -CAcreateserial -days 1 \
  -extfile "$work/tls/server.ext" -out "$work/tls/server.crt" 2>/dev/null
echo agora-gateway > "$work/sa/namespace"
echo the-service-account-token > "$work/sa/token"
echo the-client-secret > "$work/previews-client/client_secret"
chmod -R a+rX "$work"

for dir in agora-gateway-node agora-gateway agora-gateway-antigravity; do
  (cd "$repo/tests/$dir" && npm ci --no-audit --no-fund)
done

# The repository read-only, kubectl (static) for `kubectl kustomize`, the host's network for the stand-ins.
docker run --rm --network host --user "$(id -u):$(id -g)" -e HOME=/tmp -e KUBECTL=/usr/local/bin/kubectl -e NODE_IMAGE="$image" \
  -v "$repo:/repo:ro" -v "$kubectl_bin:/usr/local/bin/kubectl:ro" \
  -v "$work/sa:/var/run/secrets/kubernetes.io/serviceaccount:ro" -v "$work/tls:/tls:ro" \
  -v "$work/previews-client:/etc/previews-client:ro" \
  -w /repo/tests/agora-gateway-node "$image" \
  node --test --test-concurrency=1 node-image.test.mjs \
  ../agora-gateway/vault-refresher.test.mjs ../agora-gateway/github-refresher.test.mjs \
  ../agora-gateway-antigravity/antigravity-refresher.test.mjs
