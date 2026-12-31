# pocket-id-v3-upgrade: Pocket-ID v2.18.0 upgraded to the pinned v3 image, then the OIDC reconciler against it

Run by the `tests` workflow (`ci.paths`; `tests/README.md`) on every pull request touching `apps/pocket-id/`. It
reads what this repository deploys (`kubectl kustomize apps/pocket-id`) and runs the real images with Docker:

1. PostgreSQL 17.4 (the server version of `pocket-id-pg`), and `ghcr.io/pocket-id/pocket-id:v2.18.0` on it (what
   ran before v3), seeded with every group and client of `apps/pocket-id/oidc-reconciler/spec.json` as the v2
   reconciler left them, the client secrets it owns held in their Secrets (a stand-in API server), and an admin
   with a personal API key, as the reconciler's is.
2. The Deployment's image on the same database, with the Deployment's env (its two Secrets replaced by the
   test's), its user, a read-only root, a tmpfs per mount (`/tmp`, `/app/data`, `/app/cache`) and its memory
   limit without swap. Its first start downloads the upgrade tool from GitHub, checks it and runs it.
3. `apps/pocket-id/oidc-reconciler/reconcile.py`, unchanged, with `MODE=enforce`, against it.

| Case | Expected |
| --- | --- |
| The first start | The log says `Upgrading to Pocket ID v3`, `Upgraded to Pocket ID v3`, `The database is up to date`; `schema_migrations` is gone, `oidc_clients` is `clients`. Not OOM-killed under the Deployment's limit (the peak is printed); `/livez` and `/healthz` answer 204, the paths the probes ask. |
| What the apps rely on | The discovery document names the same issuer, `/authorize`, `/api/oidc/token`, `/api/oidc/userinfo`, `/.well-known/jwks.json`. The v2 signing keys are still published. The secrets v2 minted for `agora_gateway_vault` and `agora_gateway_previews` still give, by `client_credentials` as their refreshers ask, a token with `iss` the APP_URL, `sub` `client-<id>`, `aud` the id, 10 to 15 minutes, signed by a published key. The admin's v2 API key holds `clients:*` and `groups:*`. `/api/oidc/clients` (v2's path) is a 404. |
| The reconciler | First run on the upgraded install: `changes=0 errors=0`, no Secret written. Drift on `grafana`'s callback URLs: corrected, and the notes, logout URLs and refresh token lifetime set by hand are kept (a PATCH, not a PUT). A new client with a `secret`: created, its minted secret written and good for a token; a stray group and client: pruned. An emptied Secret: a new secret minted, the old one refused. A second run: `changes=0`. |

```sh
cd tests/pocket-id-v3-upgrade
npm ci
npm test   # Docker; KUBECTL=/path/to/kubectl to use another kubectl

# Without Docker: the two releases' binaries and a PostgreSQL admin URL (no memory limit then).
POCKET_ID_FROM_BIN=/path/v2.18.0/pocket-id POCKET_ID_TO_BIN=/path/v3.6.0/pocket-id \
  POCKET_ID_TEST_PG=postgresql://postgres@127.0.0.1:5432/postgres npm test
```

The simulated-API unit tests of the same script are `tests/pocket-id-reconciler` (`pocket-id-reconciler.yml`).
