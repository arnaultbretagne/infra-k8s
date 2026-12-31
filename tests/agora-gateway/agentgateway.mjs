// The agentgateway binary every agora-gateway suite runs (tests/agora-gateway*): the release of the version
// apps/agora-gateway/gateway.yaml deploys, checked against its sha256. One pin for the five suites, and it must be
// the Deployment's version: a test of another version than the one deployed proves nothing, so a mismatch fails.
//
// $AGENTGATEWAY is taken when it is that release. Otherwise it is fetched here, into the system's temporary
// directory, and checked the same way: the agora-gateway*-e2e workflows fetch the version they name in their own
// env, which only the operator can move (AGENTS.md), and the suites must still run the version deployed.
// Only node's own modules: the kubernetes and previews suites import it from their own folders.
import { createHash } from 'node:crypto'
import { chmodSync, existsSync, readFileSync, renameSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

export const VERSION = '1.9.0'
export const SHA256 = '7116cbf0095f142ed3c614aea80fb6738c917097038282fc30b0e30654d7c72c' // agentgateway-linux-amd64 v1.9.0
const RELEASE = `https://github.com/agentgateway/agentgateway/releases/download/v${VERSION}/agentgateway-linux-amd64`

const sha256 = (file) => createHash('sha256').update(readFileSync(file)).digest('hex')

/**
 * The configuration written as the cluster mounts it: read-only (a ConfigMap). agentgateway 1.7.0 and later write a
 * generated MCP session key into a writable configuration file and then encrypt the session IDs; the cluster's copy
 * cannot be written, so they stay base64 there (apps/agora-gateway/config/config.yaml). The tests run that way too.
 */
export function writeConfig(file, text) {
  writeFileSync(file, text, { mode: 0o444 })
  chmodSync(file, 0o444)
}

/** The version of the image the gateway's Deployment runs: `ghcr.io/agentgateway/agentgateway:v<version>@sha256:…`. */
export function deployedVersion(repo) {
  const images = [...readFileSync(join(repo, 'apps/agora-gateway/gateway.yaml'), 'utf8').matchAll(/image: ghcr\.io\/agentgateway\/agentgateway:v([0-9][^@\s]*)@sha256:[0-9a-f]{64}\s/g)]
  if (images.length !== 1) throw new Error(`apps/agora-gateway/gateway.yaml: ${images.length} agentgateway images pinned by tag and digest, not one`)
  return images[0][1]
}

/** The binary's path, and a note when it is not $AGENTGATEWAY. */
export async function agentgateway(repo) {
  const deployed = deployedVersion(repo)
  if (deployed !== VERSION) throw new Error(`apps/agora-gateway/gateway.yaml deploys agentgateway ${deployed}, the tests pin ${VERSION} (tests/agora-gateway/agentgateway.mjs): move them together`)
  const given = process.env.AGENTGATEWAY
  const givenSha = given && existsSync(given) ? sha256(given) : null
  if (givenSha === SHA256) return { binary: given, note: null }
  const binary = join(tmpdir(), `agentgateway-${VERSION}-${SHA256.slice(0, 12)}`)
  if (!existsSync(binary) || sha256(binary) !== SHA256) {
    let body
    for (let attempt = 1; ; attempt++) {
      try {
        const res = await fetch(RELEASE, { signal: AbortSignal.timeout(120_000) })
        if (!res.ok) throw new Error(`${res.status} ${res.statusText}`)
        body = Buffer.from(await res.arrayBuffer())
        break
      } catch (error) {
        if (attempt === 5) throw new Error(`${RELEASE}: ${error.message}`)
        await new Promise((ok) => setTimeout(ok, 2_000 * attempt))
      }
    }
    const got = createHash('sha256').update(body).digest('hex')
    if (got !== SHA256) throw new Error(`${RELEASE}: sha256 ${got}, not ${SHA256}`)
    const partial = `${binary}.${process.pid}`
    writeFileSync(partial, body)
    chmodSync(partial, 0o755)
    renameSync(partial, binary)
  }
  const why = given ? `$AGENTGATEWAY (${given}) is not it: sha256 ${givenSha ?? 'none, no such file'}` : '$AGENTGATEWAY unset'
  return { binary, note: `agentgateway ${VERSION}, the version deployed, fetched by the test and its sha256 checked: ${why}` }
}
