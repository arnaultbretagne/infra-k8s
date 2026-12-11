#!/bin/bash
# orcad on the pod IP, behind oauth2-proxy (the only ingress, networkpolicy.yaml). The browser
# reaches it as wss://orca.bretagne.dev, the address every pairing link carries. No pairing at
# start: a pairing link is a credential and would land in the pod's logs; pair with
# `kubectl exec` (README.md). Orca reaps its own children (serve re-execs under an init reaper).
set -euo pipefail
exec "$HOME/.orca-server/current/bin/orca-ide" serve \
  --bind 0.0.0.0 \
  --port 6768 \
  --pairing-address wss://orca.bretagne.dev \
  --no-pairing

