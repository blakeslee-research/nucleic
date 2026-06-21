#!/usr/bin/env bash
#
# Stage the bundled Linux kernel that ContainerEngine boots its VMs from.
#
#   scripts/fetch-kernel.sh
#
# The kernel is the ONE container-runtime asset shipped in the app (it's stable and rarely
# changes). Everything else is pulled at runtime: the vminitd initfs (ghcr apple/containerization)
# and the sandbox image (our registry — see containers/nucleic-sandbox/). So this needs NO build
# toolchain — just curl + tar. Output:
#
#   Resources/vmlinux-arm64   uncompressed arm64 Linux kernel (Kata-static, VZ-compatible)
#
# package-app.sh copies it into the .app bundle; for a `swift run` dev build, point
# NUCLEIC_KERNEL_PATH at it (or reuse Apple `container`'s kernel if you have the CLI installed).

set -euo pipefail

# Kata static release providing a VZ-compatible vmlinux.container (kernel ≥ 6.12). Matches the
# version apple/containerization's `make fetch-default-kernel` uses; bump deliberately.
KATA_VERSION="3.17.0"
KATA_URL="https://github.com/kata-containers/kata-containers/releases/download/${KATA_VERSION}/kata-static-${KATA_VERSION}-arm64.tar.xz"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RES="$ROOT/Resources"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$RES"

echo "▸ Downloading Kata static ${KATA_VERSION} (arm64) …"
curl -SsL -o "$TMP/kata.tar.xz" "$KATA_URL"

echo "▸ Extracting vmlinux.container …"
# bsdtar on macOS handles .xz. The kernel lives at opt/kata/share/kata-containers/vmlinux.container.
tar -xJf "$TMP/kata.tar.xz" -C "$TMP" "./opt/kata/share/kata-containers/vmlinux.container" \
    || tar -xJf "$TMP/kata.tar.xz" -C "$TMP" "opt/kata/share/kata-containers/vmlinux.container"

SRC="$(find "$TMP" -name 'vmlinux.container' -type f | head -1)"
[ -n "$SRC" ] || { echo "vmlinux.container not found in archive" >&2; exit 1; }
cp "$SRC" "$RES/vmlinux-arm64"

echo "✓ Staged $RES/vmlinux-arm64 ($(du -h "$RES/vmlinux-arm64" | cut -f1))"
echo "  Bundled into the .app by scripts/package-app.sh."
echo "  For \`swift run\`: export NUCLEIC_KERNEL_PATH=\"$RES/vmlinux-arm64\""
