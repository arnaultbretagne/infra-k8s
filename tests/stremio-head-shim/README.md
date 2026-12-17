# stremio-head-shim: apps/stremio validated, its templates current, its nginx shim live

Run by the `tests` workflow (`ci.paths`; `tests/README.md`) on every pull request touching
`apps/stremio/`. `ci.sh` does three things:

1. **kubeconform v0.8.0** (sha256 checked) on `kubectl kustomize apps/stremio`: `-strict`, Kubernetes
   1.36, every object against a schema (no `-ignore-missing-schemas`): Kubernetes' from
   `yannh/kubernetes-json-schema`, the CRDs' (HTTPRoute, CiliumNetworkPolicy, CNPG…) from
   `datreeio/CRDs-catalog`, both pinned to a commit. The two SOPS Secrets are skipped: Flux strips
   their `sops:` key when it decrypts them.
2. **`generate.mjs --check`**: every Tam-Taro overlay resolved by AIOStreams' resolver at the tag
   `deployment.yaml` deploys. A failure is a resolver that broke at that tag, or a template gone
   stale upstream (run `generate.mjs`, as the daily `tamtaro-template` workflow does).
3. **The shim, live** (`npm test`): it renders
`kubectl kustomize apps/stremio`, takes the `aiostreams-head-shim` ConfigMap's `nginx.conf` and the
`head-shim` container's image and command, and runs them in Docker as the pod does (uid 101,
read-only root, tmpfs `/tmp` and `/var/cache/nginx`, all capabilities dropped, the config mounted
read-only at its mount path), in front of a stand-in AIOStreams on `127.0.0.1:3000`.

| Case | Expected |
| --- | --- |
| `nginx -t` | The rendered config is valid for the image the Deployment runs. |
| `HEAD /api/v1/debrid/playback/test` | The app sees `GET` (AIOStreams answers `HEAD` there with 405); the client gets the 307 and its `Location`, no body. `Host`, `X-Forwarded-Proto` kept; the client first in `X-Forwarded-For`. |
| `GET` on the playback route | Stays `GET`, body and all. |
| `HEAD` elsewhere | Not rewritten (`/api/v1/debrid/other`, `/manifest.json`, `/jellyfin/web/…`). |
| Plain requests | No `Upgrade`, no `Connection` header: as before WebSockets were proxied. |
| WebSockets `/jellyfin/socket`, `/jellyfin/u/<alias>/socket`, `/jellyfin/p/<code>/emby/websocket`, `/party/v1` | `101 Switching Protocols`, a valid `Sec-WebSocket-Accept`, a text frame there and back; the app sees `Upgrade: websocket`, `Connection: upgrade`, `Host`, `X-Forwarded-*`. |
| Idle WebSockets | A Jellyfin socket and a party socket left idle 70 s, past the 65 s of the catch-all, still carry a message (their own locations: 1 h). |

```sh
cd tests/stremio-head-shim
bash ci.sh   # all three; Docker, kubectl, curl and network on PATH
npm ci && npm test   # the shim only; KUBECTL=/path/to/kubectl to use another kubectl
```

Without Docker, a local nginx (built with PCRE for the regex locations):

```sh
HEAD_SHIM_NGINX=/path/to/sbin/nginx HEAD_SHIM_MIME_TYPES=/path/to/conf/mime.types \
  HEAD_SHIM_PORT=18080 npm test
```

Locally two lines of the config change, said in the test: the `mime.types` include (the image's
path) and, with `HEAD_SHIM_PORT`, the listen port. Ports 3000 (the config's upstream) and 8080
(or `HEAD_SHIM_PORT`) must be free. The run takes about 75 s, most of it the idle case.
