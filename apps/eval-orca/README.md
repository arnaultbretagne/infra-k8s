# eval-orca — Orca, under evaluation

[Orca](https://github.com/stablyai/orca) (`stablyai/orca`) at `https://orca.bretagne.dev`, evaluated as a
possible replacement for Agora. A **disposable micro-POC**: no database, no backup, no monitors or
alerts, no preview. `runc`, not Kata, as `code-server` (the operator's choice).

## What runs

```
Traefik (https-orca) → oauth2-proxy :4180 (Pocket-ID, group admin) → orcad :6768 (HTTP + WebSocket)
```

- **orcad** — Orca's headless server (`orca-ide serve`), from the release's server-only tarball
  `orca-server-linux-x64.tar.gz` (orcad, its own Node, the `orca-ide` CLI; no GTK, X11 or Electron).
- **The browser client** — that tarball does not carry it ("A server-only install has no … paired web
  client", upstream `remote-servers.mdx`). It is `out/renderer` of the same release's
  `orca-ide_<ver>_amd64.deb`, unpacked to `<install>/out/web`, where `orca-ide serve` finds it and
  hands it to orcad (`--web-client-root`). orcad serves only the files that bundle's
  `.orca-web-client-files.json` lists. Nothing else of the `.deb` is unpacked.
- Both artifacts are pinned to one release and checked against their sha256 in `install.sh` (the
  `install` initContainer). Claude Code and Codex are pinned there too and
  installed with npm into `~/.local` on the PVC. Each one is installed only when it is missing, so a
  restart downloads nothing.
- `--pairing-address wss://orca.bretagne.dev`: the address every pairing link carries, so the
  browser dials the WebSocket through Traefik and oauth2-proxy, never orcad's port directly.
- `--no-pairing`: a pairing link is a credential; printed at start it would sit in the pod's logs
  (Loki). Pair by hand instead (below).
- `ORCA_INSTANCE_ID=g4-eval-orca`: stable. Changing it gives orcad a new identity and drops every
  paired client.

The home PVC (`orca-home`, local-path) holds Orca's profile, the repos, the CLIs and their logins.

## First rollout

1. Merge. Flux applies the namespace, the app, the gateway listener (cert-manager adds
   `orca.bretagne.dev` to `bretagne-tls`) and the Pocket-ID client.
2. The `install` initContainer downloads ~275 MB and installs the CLIs (~1 min measured):
   `kubectl -n eval-orca logs deploy/orca -c install`.
3. oauth2-proxy restarts with `missing setting: client-id` until the Pocket-ID reconciler's next run
   (every 15 min) writes `oauth2-proxy-client`. To skip the wait:
   `kubectl -n pocket-id create job --from=cronjob/oidc-reconciler oidc-reconciler-manual`.

## Is it working?

```sh
kubectl -n eval-orca get pods                                   # orca and oauth2-proxy Ready
kubectl -n eval-orca logs deploy/orca -c orca | head -20        # "Orca server ready", "PTY self-test passed"
kubectl -n eval-orca get secret oauth2-proxy-client -o jsonpath='{.data.client_id}' | base64 -d; echo
curl -sI https://orca.bretagne.dev/ | head -3                   # 302 to id.bretagne.dev, never 200
```

A Pocket-ID user outside `admin` must be refused (403), not just you let in.

## Pair a browser

```sh
kubectl -n eval-orca exec deploy/orca -c orca -- orca-ide pair --address wss://orca.bretagne.dev
```

It prints `https://orca.bretagne.dev/web-index.html#pairing=…`. Open it while signed in to Pocket-ID.
The link is a password: don't paste it anywhere else. Clients that already paired keep their access.
`orca-ide pair --rotate` replaces an unused link, `orca-ide pair devices` lists paired clients and
`orca-ide pair revoke <id>` removes one (same `kubectl exec` prefix).

Agent logins, from a terminal in Orca or by exec:
`kubectl -n eval-orca exec -it deploy/orca -c orca -- claude` (then `/login`) and
`kubectl -n eval-orca exec -it deploy/orca -c orca -- codex login --device-auth`.

## Upgrade Orca

Change `ORCA_VERSION` and both sha256 in `install.sh` (from the release's asset digests), then
merge. The ConfigMap's name is hashed, so the change rolls the pod. The initContainer installs the
new release beside the old one, then removes the old. Upstream: "paired
clients cannot update it".

## Roll back / remove

- **A bad change**: revert the PR. Downgrading Orca re-downloads the older release and checks it
  against the checksums in git. Orca's profile is kept, but an older orcad may refuse a profile a newer one
  migrated. If it does, remove and redeploy.
- **The evaluation is over**: one PR that deletes `apps/eval-orca/`, its line in
  `apps/kustomization.yaml`, the `https-orca` listener in `infrastructure/gateway/gateway.yaml` and
  the `eval-orca` client in `apps/pocket-id/oidc-reconciler/spec.json`. Flux prunes the namespace
  and, with it, the PVC (reclaim `Delete`: Orca's state and every login on it are gone). The
  reconciler then deletes the Pocket-ID client.
