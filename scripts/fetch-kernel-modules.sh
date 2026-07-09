#!/usr/bin/env bash
# Fetch the kernel modules matching the Nucleic Linux base's **external** kernel and pack them into a
# tarball the bootstrap bakes into the rootfs (docs/LINUX_VM.md §base build).
#
#   scripts/fetch-kernel-modules.sh <IMAGE_MANIFEST_URL> <OUT_DIR>
#   # e.g. …/ubuntu-26.04-server-cloudimg-arm64.manifest  /tmp/payload
#
# Why: the base boots an external `vmlinuz` (unwrapped from EFI-zboot) against Ubuntu's **minimal cloud
# rootfs, which ships NO /lib/modules**. On 24.04 the essential virtio drivers (vsock, virtiofs, gpu…)
# were built into the kernel, so this didn't matter. Modern Ubuntu kernels (≥24.10, incl. 26.04's 7.0)
# ship them as MODULES — so without them the in-guest agent can't bind AF_VSOCK and the desktop has no
# virtio_gpu. We fetch the `linux-modules{,-extra}-<ver>-generic` debs whose version the cloud image's
# manifest pins (so it tracks point-release drift), extract `/lib/modules/<ver>`, and emit
# `<OUT_DIR>/modules.tar.gz` (+ `<OUT_DIR>/kernel-release` with the `uname -r`). The bootstrap `/init`
# untars it into the rootfs so the drivers are present from the very first boot.
#
# Needs: curl, ar, tar, gzip, and a zstd decoder (Debian debs use data.tar.zst) — all present on a dev
# Mac with Homebrew zstd and on an ubuntu-latest CI runner.
set -euo pipefail

MANIFEST_URL="${1:?usage: fetch-kernel-modules.sh <manifest-url> <out-dir>}"
OUT_DIR="${2:?usage: fetch-kernel-modules.sh <manifest-url> <out-dir>}"
mkdir -p "$OUT_DIR"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

echo "==> reading kernel version from manifest"
manifest="$work/manifest"
curl -fSL "$MANIFEST_URL" -o "$manifest"
# Line: "linux-modules-<ver>-generic\t<pkgver>". Take the first.
line="$(grep -E '^linux-modules-[0-9].*-generic[[:space:]]' "$manifest" | head -1 || true)"
[ -n "$line" ] || { echo "no linux-modules-<ver>-generic in manifest" >&2; exit 2; }
pkgname="$(printf '%s' "$line" | awk '{print $1}')"          # linux-modules-7.0.0-27-generic
pkgver="$(printf '%s' "$line" | awk '{print $2}')"           # 7.0.0-27.27
kver="${pkgname#linux-modules-}"                             # 7.0.0-27-generic
echo "    kernel=$kver pkgver=$pkgver"
printf '%s' "$kver" > "$OUT_DIR/kernel-release"

POOL="http://ports.ubuntu.com/ubuntu-ports/pool/main/l/linux"
debs="linux-modules-${kver}_${pkgver}_arm64.deb linux-modules-extra-${kver}_${pkgver}_arm64.deb"

extract_root="$work/root"
mkdir -p "$extract_root"
for deb in $debs; do
    echo "==> fetching $deb"
    if ! curl -fSL "$POOL/$deb" -o "$work/pkg.deb"; then
        # -extra is optional (not all releases ship it); core is required.
        case "$deb" in
            linux-modules-extra-*) echo "    (no -extra package; skipping)"; continue ;;
            *) echo "required modules package $deb not found" >&2; exit 3 ;;
        esac
    fi
    ( cd "$work" && ar x pkg.deb )
    echo "    extracting data payload"
    if [ -f "$work/data.tar.zst" ]; then
        ( cd "$extract_root" && { zstd -dc "$work/data.tar.zst" | tar -x; } )
    elif [ -f "$work/data.tar.xz" ]; then
        tar -C "$extract_root" -xJf "$work/data.tar.xz"
    elif [ -f "$work/data.tar.gz" ]; then
        tar -C "$extract_root" -xzf "$work/data.tar.gz"
    else
        echo "unexpected .deb layout (no data.tar.*)" >&2; exit 4
    fi
    rm -f "$work/data.tar."* "$work/control.tar."* "$work/pkg.deb" "$work/debian-binary"
done

[ -d "$extract_root/lib/modules/$kver" ] || { echo "no /lib/modules/$kver extracted" >&2; exit 5; }

echo "==> packing modules.tar.gz"
# Pack just the module tree (paths relative to the rootfs root: ./lib/modules/<ver>/…).
tar -C "$extract_root" -czf "$OUT_DIR/modules.tar.gz" "lib/modules/$kver"
echo "    wrote $OUT_DIR/modules.tar.gz ($(wc -c < "$OUT_DIR/modules.tar.gz") bytes) for $kver"
