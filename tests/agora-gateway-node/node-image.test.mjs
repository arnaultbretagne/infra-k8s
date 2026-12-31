// The refreshers' Node: run by ci.sh inside the very image apps/agora-gateway pins for node (README.md), so
// process.execPath is that image's own node. One image for every container that runs node; this test on it; every
// refresher's script parsed by it; and the three refreshers no other suite runs (chatgpt, claude, previews) run on it
// as their CronJob runs them — their env, the ServiceAccount's files where the kubelet puts them — against a stand-in
// API server over HTTPS that only NODE_EXTRA_CA_CERTS makes trusted, as the cluster's CA is. The other three
// (vault, github, antigravity) are their own suites, which ci.sh runs on the same node.
//
// Inputs (environment): NODE_IMAGE, the image ci.sh runs this in; KUBECTL. Mounted by ci.sh: the run's
// ServiceAccount files (/var/run/secrets/kubernetes.io/serviceaccount: ca.crt, token, namespace), the stand-in API
// server's certificate and key (/tls), previews-client's secret (/etc/previews-client/client_secret).
import assert from 'node:assert/strict'
import { execFileSync, spawn } from 'node:child_process'
import { existsSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:https'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { after, before, describe, it } from 'node:test'
import { parseAllDocuments } from 'yaml'

const ROOT = new URL('../../', import.meta.url).pathname
const SA = '/var/run/secrets/kubernetes.io/serviceaccount'
const SA_TOKEN = readFileSync(`${SA}/token`, 'utf8').trim()
const rendered = parseAllDocuments(execFileSync(process.env.KUBECTL ?? 'kubectl', ['kustomize', join(ROOT, 'apps/agora-gateway')], { encoding: 'utf8' })).map((d) => d.toJS())
const podSpecs = rendered.flatMap((o) => (o.kind === 'Deployment' ? [[o.metadata.name, o.spec.template.spec]] : o.kind === 'CronJob' ? [[o.metadata.name, o.spec.jobTemplate.spec.template.spec]] : []))
const nodeContainers = podSpecs.flatMap(([owner, spec]) => [...(spec.initContainers ?? []), ...spec.containers].filter((c) => /^node:/.test(c.image)).map((c) => ({ owner, ...c })))
const cronJobs = rendered.filter((o) => o.kind === 'CronJob')

/** A CronJob's script (the ConfigMap mounted at /app, as `node /app/refresh.mjs` reads it), its env and container. */
function refresher(name) {
  const cron = cronJobs.find((o) => o.metadata.name === name)
  assert.ok(cron, `a CronJob ${name}`)
  const spec = cron.spec.jobTemplate.spec.template.spec
  const container = spec.containers[0]
  assert.deepEqual(container.command, ['node', '/app/refresh.mjs'], `${name}: node /app/refresh.mjs`)
  const mount = container.volumeMounts.find((m) => m.mountPath === '/app')
  const configMap = spec.volumes.find((v) => v.name === mount.name).configMap.name
  const script = rendered.find((o) => o.kind === 'ConfigMap' && o.metadata.name === configMap).data['refresh.mjs']
  const env = Object.fromEntries((container.env ?? []).filter((e) => 'value' in e).map((e) => [e.name, e.value]))
  return { cron, container, script, env }
}

function run(script, env) {
  const dir = mkdtempSync(join(tmpdir(), 'refresher-'))
  writeFileSync(join(dir, 'refresh.mjs'), script)
  // Only what the CronJob gives the container: no NODE_OPTIONS nor proxy of the runner's.
  const child = spawn(process.execPath, [join(dir, 'refresh.mjs')], { env: { PATH: process.env.PATH, HOME: '/tmp', ...env } })
  let output = ''
  child.stdout.on('data', (chunk) => (output += chunk))
  child.stderr.on('data', (chunk) => (output += chunk))
  return new Promise((resolve) => child.on('close', (code) => resolve({ code, output })))
}

describe('one node image, the one this test runs on', () => {
  it('every container of apps/agora-gateway that runs node runs one image, pinned by tag and digest', () => {
    const images = [...new Set(nodeContainers.map((c) => c.image))]
    assert.equal(images.length, 1, images.join(', '))
    assert.match(images[0], /^node:\d+-alpine@sha256:[0-9a-f]{64}$/)
    assert.equal(images[0], process.env.NODE_IMAGE, 'ci.sh runs this test in the image the manifests pin')
    const owners = new Set(nodeContainers.map((c) => c.owner))
    for (const cron of cronJobs) assert.ok(owners.has(cron.metadata.name), `${cron.metadata.name} runs node`)
    assert.ok(nodeContainers.some((c) => c.owner === 'gateway' && c.name === 'antigravity-login'), "the gateway's init container")
    console.log(`ℹ ${images[0]}: ${nodeContainers.length} containers (${[...owners].join(', ')})`)
  })

  it("this test runs on that image's node", () => {
    const major = process.env.NODE_IMAGE.match(/^node:(\d+)-/)[1]
    assert.ok(existsSync('/etc/alpine-release'), 'inside the alpine image')
    assert.equal(process.versions.node, process.env.NODE_VERSION, "the image's own NODE_VERSION")
    assert.equal(process.versions.node.split('.')[0], major, `node ${major}, as the tag says`)
    console.log(`ℹ node ${process.version}, alpine ${readFileSync('/etc/alpine-release', 'utf8').trim()}, openssl ${process.versions.openssl}`)
  })

  it("every refresher's script parses on it", async () => {
    assert.equal(cronJobs.length, 6, cronJobs.map((c) => c.metadata.name).join(', '))
    for (const cron of cronJobs) {
      const { script } = refresher(cron.metadata.name)
      const dir = mkdtempSync(join(tmpdir(), 'check-'))
      writeFileSync(join(dir, 'refresh.mjs'), script)
      execFileSync(process.execPath, ['--check', join(dir, 'refresh.mjs')], { stdio: 'pipe' })
    }
  })
})

describe('chatgpt, claude and previews refreshers, as their CronJobs run them, against an API server over HTTPS', () => {
  const day = 86_400_000
  const b64 = (value) => Buffer.from(typeof value === 'string' ? value : JSON.stringify(value)).toString('base64')
  const jwt = (claims) => `${b64({ alg: 'none' })}.${Buffer.from(JSON.stringify(claims)).toString('base64url')}.sig`
  let api
  before(async () => {
    const secrets = {
      'chatgpt-session': { metadata: { name: 'chatgpt-session', namespace: 'agora-gateway' }, data: { 'auth.json': b64({ tokens: { access_token: jwt({ exp: Math.floor((Date.now() + 9 * day) / 1000) }), refresh_token: 'r' } }) } },
      'claude-session': { metadata: { name: 'claude-session', namespace: 'agora-gateway' }, data: { 'credentials.json': b64({ claudeAiOauth: { accessToken: 'a', refreshToken: 'r', expiresAt: Date.now() + 7 * 3_600_000, refreshTokenExpiresAt: Date.now() + 20 * day } }) } },
      'previews-session': { metadata: { name: 'previews-session', namespace: 'agora-gateway' }, data: { access_token: '', other: 'a2VwdA==' } },
    }
    const seen = []
    const server = createServer({ key: readFileSync('/tls/server.key'), cert: readFileSync('/tls/server.crt') }, (req, res) => {
      let body = ''
      req.on('data', (chunk) => (body += chunk))
      req.on('end', () => {
        seen.push({ method: req.method, url: req.url, authorization: req.headers.authorization ?? null })
        if (req.url === '/token' && req.method === 'POST') return res.writeHead(200, { 'content-type': 'application/json' }).end(JSON.stringify({ access_token: 'eyJ.previews.sig', token_type: 'Bearer', expires_in: 3600 }))
        const name = req.url.match(/^\/api\/v1\/namespaces\/agora-gateway\/secrets\/([a-z-]+)$/)?.[1]
        if (!secrets[name] || req.headers.authorization !== `Bearer ${SA_TOKEN}`) return res.writeHead(404).end()
        if (req.method === 'PUT') Object.assign(secrets[name], JSON.parse(body))
        return res.writeHead(200, { 'content-type': 'application/json' }).end(JSON.stringify(secrets[name]))
      })
    })
    await new Promise((ok) => server.listen(0, '127.0.0.1', ok))
    const env = { KUBERNETES_SERVICE_HOST: '127.0.0.1', KUBERNETES_SERVICE_PORT: String(server.address().port) }
    api = { env, seen, secrets, url: `https://127.0.0.1:${server.address().port}`, close: () => new Promise((ok) => { server.closeAllConnections(); server.close(ok) }) }
  })
  after(() => api?.close())

  it('each trusts the API server through NODE_EXTRA_CA_CERTS, the ServiceAccount CA, and nothing else', () => {
    for (const name of ['chatgpt-refresher', 'claude-refresher', 'previews-refresher']) {
      assert.equal(refresher(name).env.NODE_EXTRA_CA_CERTS, `${SA}/ca.crt`, name)
    }
  })

  it('chatgpt: reads chatgpt-session over TLS with its token, nothing to do; without the CA, refused', async () => {
    const { env, script } = refresher('chatgpt-refresher')
    const ok = await run(script, { ...env, ...api.env })
    assert.equal(ok.code, 0, ok.output)
    assert.match(ok.output, /access token valid until \d{4}-.*: nothing to do/)
    assert.ok(api.seen.some((s) => s.url.endsWith('/secrets/chatgpt-session') && s.authorization === `Bearer ${SA_TOKEN}`))
    const { NODE_EXTRA_CA_CERTS, ...withoutCa } = env
    const refused = await run(script, { ...withoutCa, ...api.env })
    assert.notEqual(refused.code, 0, refused.output)
    assert.match(refused.output, /fetch failed|certificate|UNABLE_TO_VERIFY|SELF_SIGNED/i, refused.output)
  })

  it('claude: reads claude-session over TLS with its token, nothing to do', async () => {
    const { env, script } = refresher('claude-refresher')
    const { code, output } = await run(script, { ...env, ...api.env })
    assert.equal(code, 0, output)
    assert.match(output, /access token valid until \d{4}-.*, login ends \d{4}-.*: nothing to do/)
    assert.ok(api.seen.some((s) => s.url.endsWith('/secrets/claude-session') && s.authorization === `Bearer ${SA_TOKEN}`))
  })

  it('previews: mints with its client secret, writes previews-session over TLS keeping its other keys', async () => {
    const { env, script } = refresher('previews-refresher')
    const { code, output } = await run(script, { ...env, ...api.env, TOKEN_URL: `${api.url}/token` })
    assert.equal(code, 0, output)
    assert.match(output, /written: token valid until \d{4}-/)
    const token = api.seen.find((s) => s.url === '/token')
    assert.equal(token.authorization, `Basic ${Buffer.from(`${env.CLIENT_ID}:${readFileSync('/etc/previews-client/client_secret', 'utf8').trim()}`).toString('base64')}`)
    assert.equal(Buffer.from(api.secrets['previews-session'].data.access_token, 'base64').toString(), 'eyJ.previews.sig')
    assert.equal(api.secrets['previews-session'].data.other, 'a2VwdA==')
    assert.ok(!output.includes('eyJ.previews.sig'), output)
  })
})
