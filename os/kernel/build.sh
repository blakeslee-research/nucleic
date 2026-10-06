#!/usr/bin/env bash
# Build Nucleic's own sandbox guest kernel: Linux 6.18.15 + the built-in
# hydrangeaos_gate LSM, configured from config-base-arm64 + the hydrangeaOS
# fragment. See docs/HYDRANGEAOS_KERNEL_GATE.md.
#
# Runs in a scratch linux_container (heavy build — never the session container).
# Toolchain (Debian trixie): gcc make flex bison bc libssl-dev libelf-dev
# xz-utils cpio. On a non-arm64 host also install gcc-aarch64-linux-gnu.
#
#   os/kernel/build.sh                 # build → os/kernel/.work/vmlinux-arm64
#   KBUILD_OUT=/build os/kernel/build.sh   # build tree on fast local disk
#
# The source tarball is fetched to $WORK and sha256-verified against the value
# below (kernel.org's published sum for 6.18.15).
set -euo pipefail

KVER=6.18.15
KSHA=7c716216c3c4134ed0de69195701e677577bbcdd3979f331c182acd06bf2f170
# LOCALVERSION (-hydrangeaos26.07) is carried by config-hydrangeaos.fragment's
# CONFIG_LOCALVERSION, not passed to make (that would append it twice).

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="${WORK:-$HERE/.work}"
# Kernel trees don't build on the worktree's virtiofs mount (it refuses some of
# the tree's symlinks); default the build tree to fast local disk.
KBUILD_OUT="${KBUILD_OUT:-$WORK/linux-$KVER}"
OUT="${OUT:-$WORK/vmlinux-arm64}"
JOBS="${JOBS:-$(( $(nproc) > 1 ? $(nproc) - 1 : 1 ))}"

case "$(uname -m)" in
aarch64|arm64) CROSS="" ;;
*)             CROSS="aarch64-linux-gnu-" ;;
esac

mkdir -p "$WORK"
tarball="$WORK/linux-$KVER.tar.xz"
if [ ! -f "$tarball" ]; then
	echo "==> fetching linux-$KVER"
	curl -fSsL -o "$tarball" \
		"https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-$KVER.tar.xz"
fi
echo "$KSHA  $tarball" | sha256sum -c -

if [ ! -f "$KBUILD_OUT/Makefile" ]; then
	echo "==> extracting to $KBUILD_OUT"
	mkdir -p "$KBUILD_OUT"
	tar -xf "$tarball" -C "$KBUILD_OUT" --strip-components=1
fi

echo "==> splicing hydrangeaos_gate into the tree"
mkdir -p "$KBUILD_OUT/security/hydrangeaos_gate"
cp "$HERE/hydrangeaos_gate/hydrangeaos_gate.c" \
   "$HERE/hydrangeaos_gate/Kconfig" \
   "$HERE/hydrangeaos_gate/Makefile" \
   "$KBUILD_OUT/security/hydrangeaos_gate/"

# --- in-tree wiring (idempotent) ---------------------------------------------
sec_kconfig="$KBUILD_OUT/security/Kconfig"
if ! grep -q 'security/hydrangeaos_gate/Kconfig' "$sec_kconfig"; then
	sed -i 's|^source "security/ipe/Kconfig"|&\nsource "security/hydrangeaos_gate/Kconfig"|' \
		"$sec_kconfig"
fi

sec_makefile="$KBUILD_OUT/security/Makefile"
if ! grep -q 'hydrangeaos_gate/' "$sec_makefile"; then
	printf 'obj-$(CONFIG_SECURITY_HYDRANGEAOS_GATE)\t+= hydrangeaos_gate/\n' \
		>> "$sec_makefile"
fi

# uapi LSM id (next after LSM_ID_IPE 113).
lsm_uapi="$KBUILD_OUT/include/uapi/linux/lsm.h"
if ! grep -q 'LSM_ID_HYDRANGEAOS_GATE' "$lsm_uapi"; then
	sed -i 's|^#define LSM_ID_IPE\s*113|&\n#define LSM_ID_HYDRANGEAOS_GATE\t114|' \
		"$lsm_uapi"
fi

# MAX_LSM_COUNT must account for the extra built-in LSM or the static-call
# arrays are sized one short.
lsm_count="$KBUILD_OUT/include/linux/lsm_count.h"
if ! grep -q 'HYDRANGEAOS_GATE_ENABLED' "$lsm_count"; then
	python3 - "$lsm_count" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
block = (
    '#if IS_ENABLED(CONFIG_SECURITY_IPE)\n'
    '#define IPE_ENABLED 1,\n'
    '#else\n'
    '#define IPE_ENABLED\n'
    '#endif\n'
)
add = (
    '\n#if IS_ENABLED(CONFIG_SECURITY_HYDRANGEAOS_GATE)\n'
    '#define HYDRANGEAOS_GATE_ENABLED 1,\n'
    '#else\n'
    '#define HYDRANGEAOS_GATE_ENABLED\n'
    '#endif\n'
)
assert block in s, "IPE_ENABLED block not found"
s = s.replace(block, block + add, 1)
assert 'IPE_ENABLED)' in s, "COUNT_LSMS list tail not found"
s = s.replace('IPE_ENABLED)', 'IPE_ENABLED\t\t\\\n\t\tHYDRANGEAOS_GATE_ENABLED)', 1)
open(p, 'w').write(s)
PY
fi

# --- config ------------------------------------------------------------------
echo "==> configuring"
cp "$HERE/config-base-arm64" "$KBUILD_OUT/.config"
make -C "$KBUILD_OUT" ARCH=arm64 ${CROSS:+CROSS_COMPILE=$CROSS} olddefconfig
"$KBUILD_OUT/scripts/kconfig/merge_config.sh" -m -O "$KBUILD_OUT" \
	"$KBUILD_OUT/.config" "$HERE/config-hydrangeaos.fragment"
make -C "$KBUILD_OUT" ARCH=arm64 ${CROSS:+CROSS_COMPILE=$CROSS} olddefconfig

# Fail loudly if the fragment didn't take (olddefconfig can drop a symbol whose
# deps are unmet).
for sym in CONFIG_SECURITYFS=y CONFIG_SECURITY_PATH=y \
	   CONFIG_SECURITY_HYDRANGEAOS_GATE=y; do
	if ! grep -qx "$sym" "$KBUILD_OUT/.config"; then
		echo "ERROR: expected $sym in .config" >&2
		grep "${sym%=*}" "$KBUILD_OUT/.config" || true
		exit 1
	fi
done
if ! grep -q '^CONFIG_LSM="hydrangeaos_gate,' "$KBUILD_OUT/.config"; then
	echo "ERROR: hydrangeaos_gate not first in CONFIG_LSM" >&2
	grep '^CONFIG_LSM=' "$KBUILD_OUT/.config" >&2 || true
	exit 1
fi

# LOCALVERSION comes from CONFIG_LOCALVERSION (the fragment). Passing it on the
# make line too would append it twice (-hydrangeaos26.07-hydrangeaos26.07).
echo "==> building (-j$JOBS)"
make -C "$KBUILD_OUT" ARCH=arm64 ${CROSS:+CROSS_COMPILE=$CROSS} -j"$JOBS" Image

cp "$KBUILD_OUT/arch/arm64/boot/Image" "$OUT"
echo "==> built $OUT"
ls -la "$OUT"
