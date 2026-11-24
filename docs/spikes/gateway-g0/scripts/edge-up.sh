#!/usr/bin/env bash
# VPS container. (Re)starts the forwarder in the background; log in /tmp/edge.log, pid in /tmp/edge.pid.
#   edge-up.sh [extra edge flags...]
# Needs $STATE/gw.pub (written by gw-up.sh) so the gateway's static key can be authorised. Holds no certificate or TLS key:
# its only secret is the Noise static key for the tunnel (/tmp/edge.key, generated here).
set -euo pipefail
source "$(dirname "$0")/env.sh"
if [ -f /tmp/edge.pid ]; then kill "$(cat /tmp/edge.pid)" 2>/dev/null || true; sleep 0.3; fi
mkdir -p "$STATE"
if [ ! -f /tmp/edge.key ]; then "$BIN/edge" -keygen /tmp/edge.key > "$STATE/edge.pub"; fi
ulimit -n 65536
nohup "$BIN/edge" -key /tmp/edge.key -authorized "$(cat "$STATE/gw.pub")" -sni "$NAME" -listen :443 -tunnel-listen :7443 "$@" > /tmp/edge.log 2>&1 &
echo $! > /tmp/edge.pid
sleep 0.5
echo "edge started pid $(cat /tmp/edge.pid)"; head -3 /tmp/edge.log
