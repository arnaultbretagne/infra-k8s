// The AIOStreams head-shim (apps/stremio/head-shim.yaml), live: the nginx.conf that
// `kubectl kustomize apps/stremio` renders, run by the image and command of the Deployment's
// head-shim container, in front of a stand-in AIOStreams on 127.0.0.1:3000 (the config's
// upstream). Proves the HEAD->GET rewrite on the playback route and nowhere else, the forwarded
// headers, and the WebSocket upgrades of the v2.39 web client (Jellyfin socket, party relay),
// including one left idle past the 65 s timeout of the catch-all.
//
//   cd tests/stremio-head-shim && npm ci && npm test        nginx in Docker, as on CI
//   HEAD_SHIM_NGINX=/path/to/sbin/nginx HEAD_SHIM_MIME_TYPES=/path/to/mime.types \
//     [HEAD_SHIM_PORT=18080] npm test                        a local nginx binary instead
// Locally, two lines of the config change: the mime.types include (the image's path) and, with
// HEAD_SHIM_PORT, the listen port (when 8080 is taken). In Docker it runs byte for byte.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import { chmodSync, mkdtempSync, openSync, readFileSync, writeFileSync } from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { parseAllDocuments } from 'yaml';

const here = dirname(fileURLToPath(import.meta.url));
const repo = resolve(here, '../..');
const kubectl = process.env.KUBECTL ?? 'kubectl';
const SHIM = Number(process.env.HEAD_SHIM_PORT ?? 8080);
const APP = 3000;
const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

// --- what kustomize renders -------------------------------------------------------------------
const rendered = parseAllDocuments(
  execFileSync(kubectl, ['kustomize', join(repo, 'apps/stremio')], { encoding: 'utf8' }),
).map((d) => d.toJS());
const configMap = rendered.find((o) => o?.kind === 'ConfigMap' && o.metadata.name === 'aiostreams-head-shim');
const deployment = rendered.find((o) => o?.kind === 'Deployment' && o.metadata.name === 'aiostreams');
const container = deployment.spec.template.spec.containers.find((c) => c.name === 'head-shim');
const nginxConf = configMap.data['nginx.conf'];
const confMount = container.volumeMounts.find((m) => m.name === 'head-shim-conf').mountPath;

// --- nginx, as the pod runs it ----------------------------------------------------------------
const confDir = mkdtempSync(join(tmpdir(), 'head-shim-'));
chmodSync(confDir, 0o755);
const local = process.env.HEAD_SHIM_NGINX;
const containerName = `head-shim-test-${process.pid}`;
let nginxProc;
const nginxLog = join(confDir, 'nginx.log');

function nginxArgs(extra) {
  // The Deployment's command, its config path pointed at our copy when nginx runs locally.
  const [, ...args] = container.command;
  return local ? args.map((a) => (a === `${confMount}/nginx.conf` ? join(confDir, 'nginx.conf') : a)).concat(extra)
    : args.concat(extra);
}
function nginxCommand(extra) {
  if (local) return [local, nginxArgs(extra)];
  return ['docker', [
    'run', '--rm', '--name', containerName, '--network', 'host',
    '--user', `${container.securityContext.runAsUser}:${container.securityContext.runAsGroup}`,
    // The pod's emptyDirs are 0777: a bare --tmpfs is root's 0755, and uid 101 can't write it.
    '--read-only', '--tmpfs', '/tmp:mode=1777', '--tmpfs', '/var/cache/nginx:mode=1777',
    '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges',
    '-v', `${confDir}:${confMount}:ro`,
    '--entrypoint', container.command[0], container.image, ...nginxArgs(extra),
  ]];
}

// --- the stand-in AIOStreams ------------------------------------------------------------------
const seen = [];
const app = http.createServer((req, res) => {
  seen.push({ method: req.method, url: req.url, headers: req.headers });
  if (req.url.startsWith('/api/v1/debrid/playback/')) {
    // As AIOStreams: HEAD blocked (405), GET resolves to a redirect with a body.
    if (req.method === 'HEAD') { res.writeHead(405).end(); return; }
    res.writeHead(307, { Location: 'https://cdn.example/file.mkv', 'Content-Type': 'text/plain' });
    res.end('Temporary Redirect. Redirecting to https://cdn.example/file.mkv');
    return;
  }
  res.writeHead(200, { 'Content-Type': 'text/plain' }).end('ok');
});
app.on('upgrade', (req, socket) => {
  seen.push({ method: req.method, url: req.url, headers: req.headers, upgrade: true });
  const key = req.headers['sec-websocket-key'];
  socket.write([
    'HTTP/1.1 101 Switching Protocols', 'Upgrade: websocket', 'Connection: Upgrade',
    `Sec-WebSocket-Accept: ${createHash('sha1').update(key + WS_GUID).digest('base64')}`, '', '',
  ].join('\r\n'));
  readFrames(socket, (text) => socket.write(frame(`echo:${req.url}:${text}`, false)));
});

// Minimal RFC 6455 text frames, payloads under 126 bytes.
function frame(text, masked) {
  const payload = Buffer.from(text);
  assert.ok(payload.length < 126);
  if (!masked) return Buffer.concat([Buffer.from([0x81, payload.length]), payload]);
  const mask = randomBytes(4);
  return Buffer.concat([Buffer.from([0x81, 0x80 | payload.length]), mask, payload.map((b, i) => b ^ mask[i % 4])]);
}
function readFrames(socket, onText) {
  let buf = Buffer.alloc(0);
  socket.on('data', (chunk) => {
    buf = Buffer.concat([buf, chunk]);
    while (buf.length >= 2) {
      const masked = (buf[1] & 0x80) !== 0;
      const len = buf[1] & 0x7f;
      const total = 2 + (masked ? 4 : 0) + len;
      if (buf.length < total) return;
      let payload = buf.subarray(2 + (masked ? 4 : 0), total);
      if (masked) { const m = buf.subarray(2, 6); payload = payload.map((b, i) => b ^ m[i % 4]); }
      const opcode = buf[0] & 0x0f;
      buf = buf.subarray(total);
      if (opcode === 0x1) onText(Buffer.from(payload).toString());
    }
  });
  socket.on('error', () => {});
}

// A WebSocket client: the 101 and its accept key checked, then one message there and back.
function wsOpen(path) {
  const key = randomBytes(16).toString('base64');
  return new Promise((ok, fail) => {
    const req = http.request({
      host: '127.0.0.1', port: SHIM, path,
      headers: {
        Host: 'stremio.bretagne.dev', Connection: 'Upgrade', Upgrade: 'websocket',
        'Sec-WebSocket-Key': key, 'Sec-WebSocket-Version': '13', 'X-Forwarded-Proto': 'https',
      },
    });
    req.on('response', (res) => fail(new Error(`${path}: no upgrade, HTTP ${res.statusCode}`)));
    req.on('upgrade', (res, socket) => {
      const accept = createHash('sha1').update(key + WS_GUID).digest('base64');
      const messages = [];
      let waiter;
      readFrames(socket, (t) => { messages.push(t); waiter?.(); });
      let closed = false;
      socket.on('close', () => { closed = true; waiter?.(); });
      ok({
        status: res.statusCode, accept: res.headers['sec-websocket-accept'] === accept,
        socket, isClosed: () => closed,
        async exchange(text) {
          socket.write(frame(text, true));
          const deadline = Date.now() + 5000;
          while (!messages.length && !closed && Date.now() < deadline) {
            await new Promise((r) => { waiter = r; setTimeout(r, 200); });
          }
          return messages.shift();
        },
      });
    });
    req.on('error', fail);
    req.end();
  });
}

function request(method, path, headers = {}) {
  return new Promise((ok, fail) => {
    const req = http.request({ host: '127.0.0.1', port: SHIM, method, path, headers: { Host: 'stremio.bretagne.dev', ...headers } }, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => ok({ status: res.statusCode, headers: res.headers, body: Buffer.concat(chunks).toString() }));
    });
    req.on('error', fail);
    req.end();
  });
}
const lastSeen = (url) => seen.findLast((r) => r.url === url);

async function waitForPort(port, ms) {
  const deadline = Date.now() + ms;
  for (;;) {
    const up = await new Promise((r) => {
      const s = net.connect(port, '127.0.0.1', () => { s.end(); r(true); });
      s.on('error', () => r(false));
    });
    if (up) return;
    if (Date.now() > deadline) throw new Error(`nothing listens on ${port}`);
    await new Promise((r) => setTimeout(r, 250));
  }
}

before(async () => {
  let conf = nginxConf;
  if (local) {
    // The image's /etc/nginx/mime.types, from the local nginx instead: the only line changed.
    assert.ok(process.env.HEAD_SHIM_MIME_TYPES, 'HEAD_SHIM_MIME_TYPES is needed with HEAD_SHIM_NGINX');
    conf = conf.replace('include /etc/nginx/mime.types;', `include ${process.env.HEAD_SHIM_MIME_TYPES};`);
    conf = conf.replace('listen 8080;', `listen 127.0.0.1:${SHIM};`);
  }
  writeFileSync(join(confDir, 'nginx.conf'), conf, { mode: 0o644 });
  await new Promise((r) => app.listen(APP, '127.0.0.1', r));
  if (!local) execFileSync('docker', ['pull', '--quiet', container.image], { stdio: 'inherit' });
  const [cmd, args] = nginxCommand([]);
  // A file, not a pipe: nginx opens /dev/stderr, which fails on the socketpair Node's 'pipe'
  // stdio is (ENXIO). Printed when nginx exits early, and kept in the temp dir.
  const log = openSync(nginxLog, 'w');
  nginxProc = spawn(cmd, args, { stdio: ['ignore', log, log] });
  nginxProc.on('exit', (code) => { if (code) console.error(`nginx exited ${code}:\n${readFileSync(nginxLog, 'utf8')}`); });
  await waitForPort(SHIM, 120_000);
});

after(async () => {
  if (local) nginxProc?.kill('SIGQUIT');
  else { try { execFileSync('docker', ['rm', '-f', containerName], { stdio: 'ignore' }); } catch {} }
  await new Promise((r) => app.close(r));
  app.closeAllConnections?.();
});

test('the rendered config is what the pod runs: nginx -t accepts it', () => {
  console.log(`ℹ head-shim ${local ? `local ${local}` : container.image}, command: ${container.command.join(' ')}`);
  const [cmd, args] = nginxCommand(['-t']);
  const out = join(confDir, 'nginx-t.log');
  const fd = openSync(out, 'w');
  try {
    execFileSync(cmd, local ? args : args.map((a) => (a === containerName ? `${containerName}-t` : a)),
      { stdio: ['ignore', fd, fd] });
  } finally {
    console.log(readFileSync(out, 'utf8').trim().split('\n').map((l) => `ℹ ${l}`).join('\n'));
  }
  assert.match(nginxConf, new RegExp(`proxy_pass http://127\\.0\\.0\\.1:${APP};`));
  assert.match(nginxConf, /listen 8080;/); // the Service targetPort and the CNP ports
});

test('HEAD on the playback route reaches the app as GET, and the client gets a HEAD-shaped 307', async () => {
  const res = await request('HEAD', '/api/v1/debrid/playback/test', {
    'X-Forwarded-For': '203.0.113.7', 'X-Forwarded-Proto': 'https',
  });
  const up = lastSeen('/api/v1/debrid/playback/test');
  assert.equal(up.method, 'GET');
  assert.equal(res.status, 307);
  assert.equal(res.headers.location, 'https://cdn.example/file.mkv');
  assert.equal(res.body, '');
  assert.equal(up.headers.host, 'stremio.bretagne.dev');
  assert.equal(up.headers['x-forwarded-for'], '203.0.113.7, 127.0.0.1');
  assert.equal(up.headers['x-forwarded-proto'], 'https');
});

test('GET on the playback route stays GET, body and all', async () => {
  const res = await request('GET', '/api/v1/debrid/playback/test');
  assert.equal(lastSeen('/api/v1/debrid/playback/test').method, 'GET');
  assert.equal(res.status, 307);
  assert.match(res.body, /Redirecting/);
});

test('HEAD anywhere else is NOT rewritten', async () => {
  for (const path of ['/api/v1/debrid/other', '/manifest.json', '/jellyfin/web/index.html']) {
    await request('HEAD', path);
    assert.equal(lastSeen(path).method, 'HEAD', path);
  }
});

test('plain requests are not upgraded: the app sees neither Upgrade nor Connection: upgrade', async () => {
  await request('GET', '/stremio/manifest.json', { 'X-Forwarded-Proto': 'https' });
  const up = lastSeen('/stremio/manifest.json');
  // No Connection header at all: what the shim sent before WebSockets were proxied.
  assert.equal(up.headers.connection, undefined);
  assert.equal(up.headers.upgrade, undefined);
  assert.equal(up.headers['x-forwarded-proto'], 'https');
});

for (const path of ['/jellyfin/socket', '/jellyfin/u/alias/socket', '/jellyfin/p/CODE/emby/websocket', '/party/v1']) {
  test(`WebSocket ${path}: 101 Switching Protocols and a message both ways`, async () => {
    const ws = await wsOpen(path);
    assert.equal(ws.status, 101);
    assert.ok(ws.accept, 'Sec-WebSocket-Accept matches the key');
    assert.equal(await ws.exchange('hello'), `echo:${path}:hello`);
    const up = seen.findLast((r) => r.upgrade && r.url === path);
    assert.equal(up.headers.upgrade, 'websocket');
    assert.match(up.headers.connection, /upgrade/i);
    assert.equal(up.headers.host, 'stremio.bretagne.dev');
    assert.equal(up.headers['x-forwarded-proto'], 'https');
    assert.equal(up.headers['x-forwarded-for'], '127.0.0.1');
    ws.socket.destroy();
  });
}

test('WebSockets left idle 70 s (past the catch-all 65 s) still carry messages', async () => {
  const paths = ['/jellyfin/socket', '/party/v1'];
  const sockets = await Promise.all(paths.map(wsOpen));
  await new Promise((r) => setTimeout(r, 70_000));
  for (const [i, ws] of sockets.entries()) {
    assert.equal(ws.isClosed(), false, `${paths[i]} closed while idle`);
    assert.equal(await ws.exchange('still there'), `echo:${paths[i]}:still there`);
    ws.socket.destroy();
  }
});
