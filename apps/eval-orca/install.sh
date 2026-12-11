#!/bin/bash
# Idempotent: what is already installed at the pinned version is left alone, so a restart
# downloads nothing. Any failure fails the initContainer (Init:Error), never a half-installed
# app. Runs as node (1000), writes only under $HOME (the PVC) and /tmp (an emptyDir).
set -euo pipefail

# Orca, one release, two artifacts of it, each checked against the sha256 published with the
# v1.4.305 release (GitHub asset digests; the server's also in orca-server-sha256sums.txt).
ORCA_VERSION=1.4.305
ORCA_BASE=https://github.com/stablyai/orca/releases/download/v${ORCA_VERSION}
# The server alone (orcad, its own Node 24.22.3, the orca-ide CLI): no GTK, no X11, no Electron.
SERVER_TGZ=orca-server-linux-x64.tar.gz
SERVER_SHA256=2a381c9c0601c531f167a7b79b09e66f1b7b2530bb3b00c17aeca1c0cda77e3b
# The desktop package, used ONLY for its browser client (out/renderer: web-index.html, assets and
# the .orca-web-client-files.json allow-list), which the server tarball does not carry
# (docs/site/content/docs/remote-servers.mdx: "A server-only install has no ... paired web client").
# Nothing else of it is unpacked: no Electron binary lands on disk.
DEB=orca-ide_${ORCA_VERSION}_amd64.deb
DEB_SHA256=ebb3a1dc95db827de66fe40daa2a1edb520032d4f4ad388014a83c225d1ecf95

# Agent CLIs, pinned; npm checks each tarball against the registry's integrity hash.
CLAUDE_CODE_VERSION=2.1.341
CODEX_VERSION=0.177.1

ROOT="$HOME/.orca-server"
DEST="$ROOT/$ORCA_VERSION"
mkdir -p "$ROOT" "$HOME/.local/bin"

if [ -f "$DEST/.installed" ]; then
  echo "orca $ORCA_VERSION: already installed"
else
  work=$(mktemp -d /tmp/orca-install.XXXXXX)
  trap 'rm -rf "$work"' EXIT
  echo "orca $ORCA_VERSION: downloading"
  curl -fsSL --connect-timeout 20 --retry 3 -o "$work/$SERVER_TGZ" "$ORCA_BASE/$SERVER_TGZ"
  curl -fsSL --connect-timeout 20 --retry 3 -o "$work/$DEB" "$ORCA_BASE/$DEB"
  printf '%s  %s\n%s  %s\n' "$SERVER_SHA256" "$work/$SERVER_TGZ" "$DEB_SHA256" "$work/$DEB" \
    | sha256sum --check --strict
  rm -rf "$DEST.partial"
  mkdir -p "$DEST.partial/out/web"
  tar -xzf "$work/$SERVER_TGZ" -C "$DEST.partial" --strip-components=1
  # The CLI serves <app root>/out/web when it holds web-index.html (findBundledWebClientRoot);
  # the allow-list file keeps the HTTP server to the files it names.
  dpkg-deb --fsys-tarfile "$work/$DEB" \
    | tar -x -C "$DEST.partial/out/web" --strip-components=7 \
        ./opt/Orca/resources/app.asar.unpacked/out/renderer
  test -f "$DEST.partial/out/web/web-index.html"
  test -f "$DEST.partial/out/web/.orca-web-client-files.json"
  "$DEST.partial/bin/orca-ide" --version
  touch "$DEST.partial/.installed"
  rm -rf "$DEST"
  mv "$DEST.partial" "$DEST"
  echo "orca $ORCA_VERSION: installed"
fi
ln -sfn "$DEST" "$ROOT/current"
ln -sfn "$ROOT/current/bin/orca-ide" "$HOME/.local/bin/orca-ide"
# Earlier versions go: a rollback re-downloads its own (checksums are in git).
find "$ROOT" -mindepth 1 -maxdepth 1 -type d ! -name "$ORCA_VERSION" -exec rm -rf {} +

installed() { node -p "require('$HOME/.local/lib/node_modules/$1/package.json').version" 2>/dev/null || true; }
want=()
[ "$(installed @anthropic-ai/claude-code)" = "$CLAUDE_CODE_VERSION" ] || want+=("@anthropic-ai/claude-code@$CLAUDE_CODE_VERSION")
[ "$(installed @openai/codex)" = "$CODEX_VERSION" ] || want+=("@openai/codex@$CODEX_VERSION")
if [ "${#want[@]}" -gt 0 ]; then
  echo "agent CLIs: installing ${want[*]}"
  npm install --global --prefix "$HOME/.local" --cache /tmp/npm-cache --no-fund --no-audit "${want[@]}"
fi
claude --version
codex --version

# shellcheck disable=SC2016 # written for the shell that reads .bashrc to expand
grep -qF '.local/bin' "$HOME/.bashrc" 2>/dev/null \
  || echo 'export PATH="$HOME/.local/bin:$PATH"' >> "$HOME/.bashrc"
mkdir -p "$HOME/projects"

