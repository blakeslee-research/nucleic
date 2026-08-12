#!/bin/sh
# mmdebstrap customize-hook: stamp hydrangeaOS identity into the rootfs (HYDRANGEAOS.md §2.3).
# $1 = rootfs dir; HYDRANGEAOS_* env exported by build-rootfs.sh. Debian's own
# /usr/lib/os-release stays intact (ID_LIKE tooling keeps working); we replace only the
# /etc/os-release symlink with the hydrangeaOS file.
set -eu
R="$1"

# VARIANT is the os-release identity class (base/agent/runner/vm, §2.3); the build passes it
# separately from HYDRANGEAOS_TIER so the two VM flavors (vm, vm-desktop) both report VARIANT=vm and
# carry the headless/desktop distinction in HYDRANGEAOS_FLAVOR. Fallback to the tier for older callers.
VARIANT="${HYDRANGEAOS_VARIANT:-$HYDRANGEAOS_TIER}"
FLAVOR="${HYDRANGEAOS_FLAVOR:-}"
# hydrangeaos-init/systemd role: the VM tiers boot as a guest (systemd PID 1, §5); everything else is
# a container surface.
case "$VARIANT" in vm) ROLE="vm" ;; *) ROLE="container" ;; esac

# mmdebstrap writes every build source into the target's sources.list — including the
# CI-local [trusted=yes] copy:// pool, which doesn't exist at runtime and would fail
# every `apt update` in a running container. Keep only the real mirrors (the pinned
# snapshot); the hosted Nucleic repo arrives via hydrangeaos-keyring's sources.list.d entry.
sed -i '\#copy://#d' "$R/etc/apt/sources.list"

rm -f "$R/etc/os-release"
cat > "$R/etc/os-release" <<EOF
NAME="hydrangeaOS"
PRETTY_NAME="hydrangeaOS $HYDRANGEAOS_VERSION (Hydrangea Agent Runtime OS)"
ID=hydrangeaos
ID_LIKE=debian
VERSION_ID="$HYDRANGEAOS_VERSION"
VERSION="$HYDRANGEAOS_VERSION ($HYDRANGEAOS_CHANNEL)"
VERSION_CODENAME=$HYDRANGEAOS_SUITE
VARIANT="$VARIANT"
VARIANT_ID=$VARIANT
HOME_URL="https://github.com/abkslm/nucleic"
DOCUMENTATION_URL="https://github.com/abkslm/nucleic/blob/main/docs/HYDRANGEAOS.md"
EOF

mkdir -p "$R/etc/hydrangeaos"
echo "$HYDRANGEAOS_CHANNEL" > "$R/etc/hydrangeaos/channel"
echo "$HYDRANGEAOS_SNAPSHOT" > "$R/etc/hydrangeaos/snapshot-date"
echo "$ROLE" > "$R/etc/hydrangeaos/role"

# Capability manifest (HYDRANGEAOS.md §6.3). Base fields here; toolchain entries are appended
# by the tiers that install them (agent-tier hook, N2). Versions of Nucleic packages are
# queryable via dpkg, listed here for one-stop reads.
#
# kernel_tag is the suffix hydrangeaos-identity's preloaded shim appends to uname(2)'s release
# (§2.3) — recorded so a reader can tell the hydrangeaOS marker apart from the host kernel's own
# version, and strip it. hydrangeaOS builds no kernel; the tag is identity, not a kernel build.
hydrashell_ver="$(chroot "$R" dpkg-query -W -f '${Version}' hydrashell 2>/dev/null || echo null)"
[ "$hydrashell_ver" = null ] || hydrashell_ver="\"$hydrashell_ver\""
cat > "$R/etc/hydrangeaos/manifest.json" <<EOF
{
  "os": "hydrangeaos",
  "version": "$HYDRANGEAOS_VERSION",
  "channel": "$HYDRANGEAOS_CHANNEL",
  "tier": "$HYDRANGEAOS_TIER",
  "variant": "$VARIANT",
  "flavor": "$FLAVOR",
  "arch": "$HYDRANGEAOS_ARCH",
  "kernel_tag": "-hydrangeaos$HYDRANGEAOS_VERSION",
  "debian": { "suite": "$HYDRANGEAOS_SUITE", "snapshot": "$HYDRANGEAOS_SNAPSHOT" },
  "hydrashell": $hydrashell_ver,
  "toolchains": {},
  "caches": {}
}
EOF

echo "hydrangeaOS identity: $(. "$R/etc/os-release" && echo "$PRETTY_NAME [$VARIANT/$HYDRANGEAOS_ARCH]")"
