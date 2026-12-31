# agora-gateway-node: the refreshers' Node, in the image deployed

Every container of `apps/agora-gateway` that runs node — the six refreshers' CronJobs and the gateway's
`antigravity-login` init container — runs one image, `node:<major>-alpine@sha256:…`. This test runs inside that very
image (pulled by digest, `docker run`), so the node under test is the image's own, musl and all, not the runner's.
Run by the `tests` workflow (`ci.sh`) when `apps/agora-gateway` or the refresher suites change.

| Case | Expected |
| --- | --- |
| The images | One `node:` image across every Deployment and CronJob of the render, pinned by tag and digest; the one `ci.sh` runs. |
| The node | `/etc/alpine-release` present; `process.versions.node` is the image's `NODE_VERSION`, its major the tag's. |
| The six scripts | Each ConfigMap's `refresh.mjs`, as `node /app/refresh.mjs` reads it, parses (`node --check`). |
| `chatgpt-refresher`, `claude-refresher`, `previews-refresher` (no other suite runs them) | Run with their CronJob's env, the ServiceAccount's files at the kubelet's path, against a stand-in API server over HTTPS whose CA only `NODE_EXTRA_CA_CERTS` (the ServiceAccount's `ca.crt`) makes trusted. chatgpt and claude: their session read with the ServiceAccount token, nothing to do, exit 0; chatgpt without `NODE_EXTRA_CA_CERTS`: refused. previews: minted with `previews-client`'s secret, written to `previews-session` keeping its other keys, the token never logged, exit 0. |
| `vault-refresher`, `github-refresher` (`tests/agora-gateway`), `antigravity-refresher` (`tests/agora-gateway-antigravity`) | Their own suites, on this same node. |

No real secret: the CA, the API server's certificate, the ServiceAccount token and the client secret are made by
`ci.sh` for the run.

Locally (linux-amd64, Docker, kubectl, openssl, Node 24 for `npm ci`): `bash ci.sh`.
