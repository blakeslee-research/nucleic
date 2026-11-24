#!/usr/bin/env bash
# GW container. (Re)starts the gateway prototype in the background; log in /tmp/gw.log, pid in /tmp/gw.pid.
#   gw-up.sh <challenge: dns01|alpn01> [extra gw flags...]
# Env: STATEDIR (default /tmp/gw-state), LISTEN (default :443; empty disables the direct listener),
#      TUNNEL=1 to dial out to the forwarder at $VPS_IP:7443 (needs $STATE/edge.pub from edge-up.sh).
set -euo pipefail
source "$(dirname "$0")/env.sh"
CH=${1:-dns01}; shift || true
if [ -f /tmp/gw.pid ]; then kill "$(cat /tmp/gw.pid)" 2>/dev/null || true; sleep 0.3; fi
mkdir -p "$STATE"
if [ ! -f /tmp/gw.key ]; then "$BIN/gw" -keygen /tmp/gw.key > "$STATE/gw.pub"; fi
ARGS=(-name "$NAME" -state "${STATEDIR:-/tmp/gw-state}" -directory "$ACME_DIR" -ca-bundle "$STATE/dir-ca.pem"
      -challenge "$CH" -challtest "$CHALLTEST" -listen "${LISTEN-:443}")
if [ "${TUNNEL:-0}" = 1 ]; then
  ARGS+=(-edge "$VPS_IP:7443" -key /tmp/gw.key -edge-pub "$(cat "$STATE/edge.pub")")
fi
nohup "$BIN/gw" "${ARGS[@]}" "$@" > /tmp/gw.log 2>&1 &
echo $! > /tmp/gw.pid
echo "gw started pid $(cat /tmp/gw.pid) challenge=$CH tunnel=${TUNNEL:-0}"
