// Pocket-ID v2.18.0 -> the image apps/pocket-id/deployment.yaml pins, for real: a v2 install seeded with every
// group and client of apps/pocket-id/oidc-reconciler/spec.json, the client secrets the reconciler owns, and a
// personal API key of an admin (as the reconciler's is), then the Deployment's image started on the same
// database with the Deployment's own env, user, read-only root, writable mounts and memory limit. Then: the
// upgrade ran, the probes' paths answer, the signing keys and the v2 client secrets still give the tokens the
// vault MCP and the preview gates accept, the v2 API key still works, and apps/pocket-id/oidc-reconciler/
// reconcile.py, unchanged, finds nothing to change on the upgraded install, corrects drift by a patch that keeps
// what it does not manage, creates, mints and prunes.
//
// Inputs (environment):
//   KUBECTL, kubectl (default `kubectl`).
//   Default: Docker, the real images (`ghcr.io/pocket-id/pocket-id:v2.18.0`, then the Deployment's).
//   POCKET_ID_FROM_BIN, POCKET_ID_TO_BIN, POCKET_ID_TEST_PG: by hand without Docker, the two releases' binaries
//   and a PostgreSQL admin URL (a database `pidtest` is created there, then dropped). No memory limit then.
import assert from 'node:assert/strict'
import { execFileSync, spawn, spawnSync } from 'node:child_process'
import { createHash, randomUUID } from 'node:crypto'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:http'
import { tmpdir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import { after, before, describe, it } from 'node:test'
import { fileURLToPath } from 'node:url'
import { parseAllDocuments } from 'yaml'

const REPO = resolve(dirname(fileURLToPath(import.meta.url)), '../..')
const KUBECTL = process.env.KUBECTL || 'kubectl'
const RECONCILER = join(REPO, 'apps/pocket-id/oidc-reconciler/reconcile.py')
const SPEC = JSON.parse(readFileSync(join(REPO, 'apps/pocket-id/oidc-reconciler/spec.json'), 'utf8'))
// What runs today, and the upgrade tool v3 pins (backend/internal/bootstrap/upgrade_tool_bootstrap.go).
const FROM_IMAGE = 'ghcr.io/pocket-id/pocket-id:v2.18.0'
const PG_IMAGE = 'postgres:17.4' // the server version of pocket-id-pg (CNPG postgresql:17.4)
const LOCAL = Boolean(process.env.POCKET_ID_FROM_BIN)
const PORT = 1411
const BASE = `http://127.0.0.1:${PORT}`
const STARTUP_BUDGET_MS = 5 * 60_000

// ---- what is deployed ----
const objects = parseAllDocuments(execFileSync(KUBECTL, ['kustomize', join(REPO, 'apps/pocket-id')], { encoding: 'utf8' }))
  .map(d => d.toJS()).filter(Boolean)
const find = (kind, name) => {
  const o = objects.find(x => x.kind === kind && x.metadata.name === name)
  assert.ok(o, `${kind}/${name} is rendered`)
  return o
}
const deployment = find('Deployment', 'pocket-id')
const podSpec = deployment.spec.template.spec
const container = podSpec.containers.find(c => c.name === 'pocket-id')
const TO_IMAGE = container.image
const APP_URL = container.env.find(e => e.name === 'APP_URL').value
const ENCRYPTION_KEY = 'test-encryption-key-0123456789abcdef'
const STATIC_API_KEY = 'static-seed-key-0123456789abcdef' // v2 seeding only; production holds none
const OPERATOR_API_KEY = 'v2-personal-api-key-0123456789abcdef'
const memoryLimit = container.resources.limits.memory
const toBytes = q => {
  const m = /^(\d+)(Ki|Mi|Gi)?$/.exec(q)
  assert.ok(m, `memory quantity ${q}`)
  return Number(m[1]) * { undefined: 1, Ki: 1024, Mi: 1024 ** 2, Gi: 1024 ** 3 }[m[2]]
}

// ---- processes ----
const run = (cmd, args, opts = {}) => execFileSync(cmd, args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], ...opts })
const sleep = ms => new Promise(r => setTimeout(r, ms))
const docker = (...args) => run('docker', args).trim()
const NET = 'pidtest'
const work = mkdtempSync(join(tmpdir(), 'pidtest-'))
let dbUrl

function dbEnv() {
  // The Deployment's env, with its two Secrets replaced by the test's: any other secretKeyRef is new and must
  // be added here, so a change of the Deployment cannot slip past this test.
  const env = {}
  for (const e of container.env) {
    if (e.value !== undefined) env[e.name] = e.value
    else if (e.name === 'DB_CONNECTION_STRING') env[e.name] = dbUrl
    else if (e.name === 'ENCRYPTION_KEY') env[e.name] = ENCRYPTION_KEY
    else assert.fail(`env ${e.name} comes from ${JSON.stringify(e.valueFrom)}: give the test a value for it`)
  }
  return env
}

async function startPostgres() {
  if (LOCAL) {
    const admin = process.env.POCKET_ID_TEST_PG
    run('psql', [admin, '-qc', 'DROP DATABASE IF EXISTS pidtest'])
    run('psql', [admin, '-qc', "DO $$BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='pidtest') THEN CREATE ROLE pidtest LOGIN PASSWORD 'pidtest'; END IF; END$$"])
    run('psql', [admin, '-qc', 'CREATE DATABASE pidtest OWNER pidtest'])
    const u = new URL(admin)
    dbUrl = `postgres://pidtest:pidtest@${u.hostname}:${u.port || 5432}/pidtest?sslmode=disable`
    return
  }
  try { docker('network', 'create', NET) } catch { /* already there */ }
  docker('run', '-d', '--name', 'pidtest-pg', '--network', NET, '-e', 'POSTGRES_USER=pocketid', '-e', 'POSTGRES_PASSWORD=pocketid',
    '-e', 'POSTGRES_DB=pocketid', PG_IMAGE)
  for (let i = 0; i < 60; i++) {
    try { docker('exec', 'pidtest-pg', 'pg_isready', '-U', 'pocketid', '-d', 'pocketid', '-h', '127.0.0.1'); break } catch { await sleep(1000) }
  }
  dbUrl = 'postgres://pocketid:pocketid@pidtest-pg:5432/pocketid?sslmode=disable'
}

function sql(query) {
  if (LOCAL) return run('psql', [dbUrl.replace(/\?.*$/, ''), '-tAc', query]).trim()
  return docker('exec', 'pidtest-pg', 'psql', '-U', 'pocketid', '-d', 'pocketid', '-tAc', query)
}

// One Pocket-ID at a time, as the Deployment's Recreate strategy runs them.
let app = null
function startPocketId(which, extraEnv = {}) {
  const env = { ...dbEnv(), ...extraEnv }
  if (LOCAL) {
    const dir = join(work, which)
    mkdirSync(join(dir, 'tmp'), { recursive: true })
    const bin = which === 'from' ? process.env.POCKET_ID_FROM_BIN : process.env.POCKET_ID_TO_BIN
    const log = []
    // A proxy of the machine it runs on, if any, is how the binary reaches GitHub for the upgrade tool.
    const passed = Object.fromEntries(Object.entries(process.env).filter(([k]) => /^(https?_proxy|no_proxy|ssl_cert_file)$/i.test(k)))
    const child = spawn(bin, [], { cwd: dir, env: { PATH: process.env.PATH, ...passed, TMPDIR: join(dir, 'tmp'), PORT: String(PORT), ...env } })
    child.stdout.on('data', d => log.push(d)); child.stderr.on('data', d => log.push(d))
    app = { which, child, logs: () => Buffer.concat(log).toString() }
    return app
  }
  const sc = { ...podSpec.securityContext, ...container.securityContext }
  const args = ['run', '-d', '--name', `pidtest-${which}`, '--network', NET, '-p', `127.0.0.1:${PORT}:1411`,
    '--user', `${sc.runAsUser}:${sc.runAsGroup}`, '--group-add', String(sc.fsGroup), '--cap-drop', 'ALL',
    '--security-opt', 'no-new-privileges']
  if (which === 'to') {
    // The Deployment's own: read-only root, an emptyDir per mount (tmpfs here, which the memory limit counts too:
    // stricter than the node's disk), the memory limit with no swap.
    assert.equal(sc.readOnlyRootFilesystem, true)
    args.push('--read-only', '--memory', String(toBytes(memoryLimit)), '--memory-swap', String(toBytes(memoryLimit)))
    for (const m of container.volumeMounts) {
      args.push('--tmpfs', `${m.mountPath}:rw,exec,nosuid,nodev,size=256m,uid=${sc.runAsUser},gid=${sc.fsGroup},mode=${m.mountPath === '/tmp' ? '1777' : '0770'}`)
    }
  } else {
    args.push('--read-only', '--tmpfs', `/app/data:rw,size=256m,uid=${sc.runAsUser},gid=${sc.fsGroup}`, '--tmpfs', '/tmp:rw,exec,size=256m,mode=1777')
  }
  for (const [k, v] of Object.entries(env)) args.push('-e', `${k}=${v}`)
  args.push(which === 'from' ? FROM_IMAGE : TO_IMAGE)
  const id = docker(...args)
  app = { which, id, logs: () => { const r = spawnSync('docker', ['logs', id], { encoding: 'utf8' }); return r.stdout + r.stderr } }
  return app
}

async function stopPocketId() {
  if (!app) return
  if (LOCAL) {
    app.child.kill('SIGTERM')
    await new Promise(r => app.child.exitCode !== null ? r() : app.child.on('exit', r))
  } else {
    docker('stop', '-t', '30', app.id)
  }
  app = null
}

function containerState() {
  if (LOCAL) return { running: app.child.exitCode === null, oomKilled: false }
  const s = JSON.parse(docker('inspect', '-f', '{{json .State}}', app.id))
  return { running: s.Running, oomKilled: s.OOMKilled }
}

function memoryPeak() {
  if (LOCAL) return null
  for (const path of [`/sys/fs/cgroup/system.slice/docker-${app.id}.scope/memory.peak`, `/sys/fs/cgroup/docker/${app.id}/memory.peak`]) {
    if (existsSync(path)) return Number(readFileSync(path, 'utf8'))
  }
  return null
}

// ---- HTTP ----
async function http(method, path, { body, headers = {}, form } = {}) {
  const init = { method, headers: { accept: 'application/json', ...headers }, signal: AbortSignal.timeout(15_000) }
  if (body !== undefined) { init.body = JSON.stringify(body); init.headers['content-type'] = 'application/json' }
  if (form) { init.body = new URLSearchParams(form) }
  const res = await fetch(BASE + path, init)
  const text = await res.text()
  let json = null
  try { json = text ? JSON.parse(text) : null } catch { /* not JSON */ }
  return { status: res.status, json, text }
}
const ok = async (method, path, opts) => {
  const r = await http(method, path, opts)
  assert.ok(r.status >= 200 && r.status < 300, `${method} ${path}: ${r.status} ${r.text.slice(0, 300)}`)
  return r.json
}
const staticKey = { 'X-API-Key': STATIC_API_KEY }
const operatorKey = { 'X-API-Key': OPERATOR_API_KEY }

async function waitFor(path, status, budget) {
  const start = Date.now()
  let last
  while (Date.now() - start < budget) {
    if (!containerState().running) assert.fail(`Pocket-ID exited while waiting for ${path}:\n${app.logs().slice(-4000)}`)
    try { last = (await http('GET', path)).status; if (last === status) return Date.now() - start } catch (e) { last = e.message }
    await sleep(500)
  }
  assert.fail(`${path} never answered ${status} in ${budget} ms (last: ${last}):\n${app.logs().slice(-4000)}`)
}

const basic = (id, secret) => `Basic ${Buffer.from(`${encodeURIComponent(id)}:${encodeURIComponent(secret)}`).toString('base64')}`
const claims = jwt => JSON.parse(Buffer.from(jwt.split('.')[1], 'base64url').toString())
const header = jwt => JSON.parse(Buffer.from(jwt.split('.')[0], 'base64url').toString())
async function clientCredentials(id, secret) {
  // As apps/agora-gateway/vault-refresher.yaml and previews-refresher.yaml ask: Basic, no resource.
  return http('POST', '/api/oidc/token', { headers: { authorization: basic(id, secret) }, form: { grant_type: 'client_credentials' } })
}

// ---- the API server the reconciler writes client secrets to ----
const kubeSecrets = new Map()
const kubeWrites = []
const SA_TOKEN = 'the-sa-token'
const kube = createServer((req, res) => {
  let raw = ''
  req.on('data', c => { raw += c })
  req.on('end', () => {
    const send = (status, body) => { res.writeHead(status, { 'content-type': 'application/json' }); res.end(JSON.stringify(body)) }
    if (req.headers.authorization !== `Bearer ${SA_TOKEN}`) return send(401, { reason: 'Unauthorized' })
    const m = /^\/api\/v1\/namespaces\/([^/]+)\/secrets\/([^/?]+)$/.exec(req.url)
    if (!m || !kubeSecrets.has(`${m[1]}/${m[2]}`)) return send(404, { reason: 'NotFound' })
    const key = `${m[1]}/${m[2]}`
    if (req.method === 'GET') return send(200, kubeSecrets.get(key))
    if (req.method === 'PUT') { const body = JSON.parse(raw); kubeWrites.push(key); kubeSecrets.set(key, body); return send(200, body) }
    send(405, { reason: 'MethodNotAllowed' })
  })
})
const b64 = s => Buffer.from(s).toString('base64')
const unb64 = s => Buffer.from(s || '', 'base64').toString()
const emptySecret = (ns, name) => kubeSecrets.set(`${ns}/${name}`, { apiVersion: 'v1', kind: 'Secret', metadata: { namespace: ns, name }, data: {} })

function reconcile(spec = SPEC) {
  const dir = mkdtempSync(join(work, 'reconcile-'))
  writeFileSync(join(dir, 'spec.json'), JSON.stringify(spec))
  writeFileSync(join(dir, 'token'), SA_TOKEN + '\n')
  return new Promise((resolveRun) => {
    const child = spawn('python3', [RECONCILER], {
      env: { PATH: process.env.PATH, POCKET_ID_URL: `${BASE}/api`, POCKET_ID_API_KEY: OPERATOR_API_KEY, MODE: 'enforce',
        SPEC_PATH: join(dir, 'spec.json'), KUBE_API: `http://127.0.0.1:${kube.address().port}`, SA_DIR: dir, PYTHONDONTWRITEBYTECODE: '1' },
    })
    let out = ''
    child.stdout.on('data', d => { out += d }); child.stderr.on('data', d => { out += d })
    child.on('exit', code => resolveRun({ code, out }))
  })
}

// ---- v2: the install as it is today ----
const held = {} // client name -> { id, secret, secretId }, minted on v2
let v2Kids = []
let upgrade = {}

async function seedV2() {
  startPocketId('from', { STATIC_API_KEY })
  await waitFor('/.well-known/openid-configuration', 200, 120_000)
  const groupIds = {}
  for (const g of SPEC.groups) {
    groupIds[g.name] = (await ok('POST', '/api/user-groups', { headers: staticKey, body: { name: g.name, friendlyName: g.friendlyName } })).id
  }
  // The operator: an admin, in `admin`, with a personal API key as the reconciler's (the static key's synthetic
  // user is deleted by the upgrade, a personal key is what production holds).
  const user = await ok('POST', '/api/users', { headers: staticKey, body: { username: 'operator', email: 'operator@example.test', firstName: 'Op', lastName: 'Erator', isAdmin: true } })
  await ok('PUT', `/api/user-groups/${groupIds.admin}/users`, { headers: staticKey, body: { userIds: [user.id] } })
  sql(`INSERT INTO api_keys (id, name, key, expires_at, created_at, user_id) VALUES ('${randomUUID()}', 'oidc-reconciler', '${createHash('sha256').update(OPERATOR_API_KEY).digest('hex')}', now() + interval '300 days', now(), '${user.id}')`)
  await ok('GET', '/api/oidc/clients', { headers: operatorKey })

  // Every client of the spec as the v2 reconciler left it, and the secrets it owns, held in their Secrets.
  for (const c of SPEC.clients) {
    const body = { name: c.name, callbackURLs: c.callbackURLs || [], logoutCallbackURLs: [], isPublic: c.isPublic || false,
      pkceEnabled: c.pkceEnabled || false, requiresReauthentication: false,
      isGroupRestricted: Boolean(c.isGroupRestricted ?? (c.allowedGroups || []).length) }
    if (c.id) body.id = c.id
    if (c.accessTokenDurationMinutes) body.accessTokenDurationMinutes = c.accessTokenDurationMinutes
    const created = await ok('POST', '/api/oidc/clients', { headers: staticKey, body })
    const ids = (c.allowedGroups || []).map(n => groupIds[n])
    if (ids.length) await ok('PUT', `/api/oidc/clients/${created.id}/allowed-user-groups`, { headers: staticKey, body: { userGroupIds: ids } })
    if (c.secret) {
      const minted = await ok('POST', `/api/oidc/clients/${created.id}/secrets`, { headers: staticKey, body: {} })
      for (const s of await ok('GET', `/api/oidc/clients/${created.id}/secrets`, { headers: staticKey })) {
        if (s.id !== minted.id) await ok('DELETE', `/api/oidc/clients/${created.id}/secrets/${s.id}`, { headers: staticKey })
      }
      held[c.name] = { id: created.id, secret: minted.secret, secretId: minted.id }
      kubeSecrets.set(`${c.secret.namespace}/${c.secret.name}`, { apiVersion: 'v1', kind: 'Secret', metadata: { namespace: c.secret.namespace, name: c.secret.name },
        data: { client_id: b64(created.id), client_secret: b64(minted.secret), secret_id: b64(minted.id) } })
    }
  }
  v2Kids = (await ok('GET', '/.well-known/jwks.json')).keys.map(k => k.kid)
  const v2Token = await clientCredentials(held.agora_gateway_vault.id, held.agora_gateway_vault.secret)
  assert.equal(v2Token.status, 200, `v2 gives the vault client a token: ${v2Token.text}`)
  await stopPocketId()
}

before(async () => {
  await new Promise(r => kube.listen(0, '127.0.0.1', r))
  await startPostgres()
  await seedV2()
  assert.equal(sql("SELECT to_regclass('schema_migrations') IS NOT NULL"), 't', 'a v2 database still has golang-migrate\'s table')
  startPocketId('to')
  upgrade.livezMs = await waitFor('/livez', 204, STARTUP_BUDGET_MS)
  upgrade.healthzMs = await waitFor('/healthz', 204, STARTUP_BUDGET_MS)
  upgrade.peak = memoryPeak()
}, { timeout: 15 * 60_000 })

after(async () => {
  if (app && process.env.KEEP !== '1') {
    const logs = app.logs()
    writeFileSync(join(work, 'pocket-id.log'), logs)
  }
  await stopPocketId().catch(() => {})
  kube.close()
  if (LOCAL) { try { run('psql', [process.env.POCKET_ID_TEST_PG, '-qc', 'DROP DATABASE IF EXISTS pidtest']) } catch { /* left */ } }
  else { for (const c of ['pidtest-to', 'pidtest-from', 'pidtest-pg']) { try { docker('rm', '-f', c) } catch { /* gone */ } } }
  rmSync(work, { recursive: true, force: true })
})

describe(`the first start of ${TO_IMAGE} on the v2.18.0 database`, () => {
  it('upgrades the database once, with the tool it downloads and checks, and drops golang-migrate\'s table', () => {
    const logs = app.logs()
    for (const line of ['Upgrading to Pocket ID v3', 'Upgraded to Pocket ID v3', 'The database is up to date']) {
      assert.ok(logs.includes(line), `the log says "${line}":\n${logs.slice(-3000)}`)
    }
    assert.equal(sql("SELECT to_regclass('schema_migrations') IS NOT NULL"), 'f')
    assert.equal(sql("SELECT to_regclass('clients') IS NOT NULL AND to_regclass('oidc_clients') IS NULL"), 't', 'oidc_clients is renamed to clients')
  })

  it(`fits the Deployment's memory limit (${memoryLimit}), as its user, on a read-only root`, (t) => {
    const s = containerState()
    assert.equal(s.oomKilled, false)
    assert.equal(s.running, true)
    if (upgrade.peak !== null) {
      t.diagnostic(`memory peak of the first start: ${(upgrade.peak / 1024 ** 2).toFixed(1)} MiB of ${memoryLimit}`)
      assert.ok(upgrade.peak < toBytes(memoryLimit))
    }
    t.diagnostic(`/livez after ${upgrade.livezMs} ms, /healthz after ${upgrade.healthzMs} ms`)
  })

  it('answers the probes\' paths: /livez and /healthz 204, as the Deployment asks them', async () => {
    assert.equal(container.livenessProbe.httpGet.path, '/livez')
    assert.equal(container.readinessProbe.httpGet.path, '/healthz')
    assert.equal((await http('GET', '/livez')).status, 204)
    assert.equal((await http('GET', '/healthz')).status, 204)
  })
})

describe('what the apps rely on, kept through the upgrade', () => {
  it('the discovery document names the same endpoints (Grafana, oauth2-proxy, Home Assistant, the gates)', async () => {
    const d = await ok('GET', '/.well-known/openid-configuration')
    assert.equal(d.issuer, APP_URL)
    assert.equal(d.authorization_endpoint, `${APP_URL}/authorize`)
    assert.equal(d.token_endpoint, `${APP_URL}/api/oidc/token`)
    assert.equal(d.userinfo_endpoint, `${APP_URL}/api/oidc/userinfo`)
    assert.equal(d.jwks_uri, `${APP_URL}/.well-known/jwks.json`)
  })

  it('the signing keys are the v2 ones, so no token nor cached JWKS breaks', async () => {
    const kids = (await ok('GET', '/.well-known/jwks.json')).keys.map(k => k.kid)
    for (const kid of v2Kids) assert.ok(kids.includes(kid), `v2 key ${kid} is still published (${kids})`)
  })

  for (const name of ['agora_gateway_vault', 'agora_gateway_previews']) {
    it(`the client secret v2 minted for ${name} still gives the token its refresher writes`, async () => {
      const c = SPEC.clients.find(x => x.name === name)
      const r = await clientCredentials(held[name].id, held[name].secret)
      assert.equal(r.status, 200, r.text)
      const jwt = claims(r.json.access_token)
      assert.equal(jwt.iss, APP_URL)
      assert.equal(jwt.sub, `client-${c.id}`)
      assert.ok([jwt.aud].flat().includes(c.id), `aud ${JSON.stringify(jwt.aud)} holds ${c.id}`)
      assert.ok(r.json.expires_in >= 10 * 60 && r.json.expires_in <= c.accessTokenDurationMinutes * 60, `expires_in ${r.json.expires_in}`)
      const kids = (await ok('GET', '/.well-known/jwks.json')).keys.map(k => k.kid)
      assert.ok(kids.includes(header(r.json.access_token).kid))
    })
  }

  it('the admin\'s v2 API key still reads and writes clients (the reconciler\'s)', async () => {
    await ok('GET', '/api/admin/clients', { headers: operatorKey })
    const scopes = JSON.parse(sql("SELECT scopes FROM api_keys WHERE name = 'oidc-reconciler'"))
    for (const s of ['clients:read', 'clients:write', 'groups:read', 'groups:write']) assert.ok(scopes.includes(s), `${s} in ${scopes}`)
  })

  it('v2\'s admin paths are gone: what the v2 reconciler called answers 404', async () => {
    assert.equal((await http('GET', '/api/oidc/clients', { headers: operatorKey })).status, 404)
  })
})

describe('apps/pocket-id/oidc-reconciler/reconcile.py on the upgraded install', () => {
  it('finds every group and client of spec.json as v2 left them: nothing to change, no Secret written', async () => {
    const { code, out } = await reconcile()
    assert.equal(code, 0, out)
    assert.match(out, /=== done \| changes=0 errors=0 mode=enforce ===/, out)
    assert.deepEqual(kubeWrites, [], out)
  })

  it('corrects drift with a patch, and keeps what it does not manage (notes, logout URLs, lifetimes)', async () => {
    const id = (await ok('GET', '/api/admin/clients?pagination[limit]=100', { headers: operatorKey })).data.find(c => c.name === 'grafana').id
    await ok('PATCH', `/api/admin/clients/${id}`, { headers: operatorKey, body: {
      callbackURLs: ['https://drifted.example/cb'], notes: 'set by hand', logoutCallbackURLs: ['https://grafana.bretagne.dev/logout'], refreshTokenDurationMinutes: 600 } })
    const { code, out } = await reconcile()
    assert.equal(code, 0, out)
    assert.match(out, /\[client\] UPDATE {2}grafana {2}\(drift: callbackURLs\)/)
    const after = await ok('GET', `/api/admin/clients/${id}`, { headers: operatorKey })
    assert.deepEqual(after.callbackURLs, SPEC.clients.find(c => c.name === 'grafana').callbackURLs)
    assert.equal(after.notes, 'set by hand')
    assert.deepEqual(after.logoutCallbackURLs, ['https://grafana.bretagne.dev/logout'])
    assert.equal(after.refreshTokenDurationMinutes, 600)
    assert.equal(after.pkceEnabled, true)
    assert.deepEqual(after.allowedUserGroups.map(g => g.name), ['admin'])
  })

  it('creates a new client, writes its minted secret, which gives a token, and prunes what the spec does not list', async () => {
    await ok('POST', '/api/admin/user-groups', { headers: operatorKey, body: { name: 'stray', friendlyName: 'stray' } })
    await ok('POST', '/api/admin/clients', { headers: operatorKey, body: { name: 'stray', callbackURLs: ['https://stray.example/cb'] } })
    emptySecret('v3test', 'new-client')
    const spec = { ...SPEC, clients: [...SPEC.clients, { name: 'v3-new', secret: { namespace: 'v3test', name: 'new-client' },
      callbackURLs: ['https://new.example/oidc/callback'], allowedGroups: ['admin'], pkceEnabled: false }] }
    const { code, out } = await reconcile(spec)
    assert.equal(code, 0, out)
    for (const line of ['[group ] PRUNE   stray', '[client] CREATE  v3-new', '[client] GROUPS  v3-new', '[secret] MINT    v3-new', '[client] PRUNE   stray']) {
      assert.ok(out.includes(line), `"${line}" in:\n${out}`)
    }
    const data = kubeSecrets.get('v3test/new-client').data
    const clients = (await ok('GET', '/api/admin/clients?pagination[limit]=100', { headers: operatorKey })).data
    const created = clients.find(c => c.name === 'v3-new')
    assert.equal(unb64(data.client_id), created.id)
    assert.deepEqual((await ok('GET', `/api/admin/clients/${created.id}/secrets`, { headers: operatorKey })).map(s => s.id), [unb64(data.secret_id)])
    assert.equal((await clientCredentials(created.id, unb64(data.client_secret))).status, 200)
    assert.equal(clients.find(c => c.name === 'stray'), undefined)
    assert.ok(!out.includes(unb64(data.client_secret)), 'the secret is never logged')
  })

  it('rotates a held secret once its Secret is emptied, and the v2 one stops working', async () => {
    const c = SPEC.clients.find(x => x.name === 'agora_gateway_previews')
    emptySecret(c.secret.namespace, c.secret.name)
    const { code, out } = await reconcile()
    assert.equal(code, 0, out)
    const data = kubeSecrets.get(`${c.secret.namespace}/${c.secret.name}`).data
    assert.equal((await clientCredentials(c.id, unb64(data.client_secret))).status, 200)
    assert.notEqual((await clientCredentials(c.id, held.agora_gateway_previews.secret)).status, 200)
  })

  it('a second run of the spec changes nothing', async () => {
    const { code, out } = await reconcile()
    assert.equal(code, 0, out)
    assert.match(out, /changes=0 errors=0/, out)
  })
})
