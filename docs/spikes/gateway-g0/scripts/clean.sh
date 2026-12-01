#!/usr/bin/env bash
# Remove run-time material from the shared state directory (keys, certificates, public key exchange files).
# Run in any container; per container /tmp files vanish with the container.
set -euo pipefail
source "$(dirname "$0")/env.sh"
rm -rf "$STATE"
echo "removed $STATE"
