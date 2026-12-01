#!/usr/bin/env bash
# Build the prototypes into /tmp/bin of THIS container. Usage: build.sh [gw] [edge] [probe] (default: all three)
set -euo pipefail
source "$(dirname "$0")/env.sh"
mkdir -p "$BIN"; cd "$SPIKE_DIR"
if [ $# -eq 0 ]; then set -- gw edge probe; fi
for p in "$@"; do go build -o "$BIN/$p" "./cmd/$p"; done
