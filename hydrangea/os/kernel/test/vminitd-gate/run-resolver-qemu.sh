#!/usr/bin/env bash
# Vendored patch #22: build the vminitd resolver-shim + binding-record suite
# (HydrangeaGate.swift + HydrangeaResolverShim.swift + resolver_main.swift) as a
# musl-static binary with the production guest toolchain and run it as PID 1 under
# QEMU against the locally built kernel. Same container prerequisites as run-qemu.sh.
# run-qemu.sh calls this after its own suite (RESOLVER=0 skips it); it also runs alone:
#
#   KERNEL=/build/vmlinux-arm64 hydrangea/os/kernel/test/vminitd-gate/run-resolver-qemu.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../../../.." && pwd)"
KERNEL="${KERNEL:-/build/vmlinux-arm64}"
WORK="${WORK:-/build/vminitd-resolver}"
SRC="$REPO/hydrangea/third_party/containerization/vminitd/Sources/VminitdCore"
export PATH="/opt/swift/usr/bin:$PATH"

[ -f "$KERNEL" ] || { echo "no kernel at $KERNEL" >&2; exit 1; }
rm -rf "$WORK/pkg"; mkdir -p "$WORK/pkg/Sources/gatetest"
cp "$HERE/resolver_main.swift" "$WORK/pkg/Sources/gatetest/main.swift"
cp "$SRC/HydrangeaGate.swift" "$SRC/HydrangeaResolverShim.swift" "$WORK/pkg/Sources/gatetest/"
cat > "$WORK/pkg/Package.swift" <<'EOF'
// swift-tools-version:6.0
import PackageDescription
let package = Package(
    name: "gatetest",
    targets: [.executableTarget(name: "gatetest", swiftSettings: [.swiftLanguageMode(.v5)])]
)
EOF

echo "==> swift build (musl static)"
( cd "$WORK/pkg" && swift build -c release --swift-sdk aarch64-swift-linux-musl 2>&1 | tail -20 )
bin="$WORK/pkg/.build/aarch64-swift-linux-musl/release/gatetest"

echo "==> initramfs"
rm -rf "$WORK/root"; mkdir -p "$WORK/root/bin" "$WORK/root/proc" "$WORK/root/sys" "$WORK/root/dev" "$WORK/root/tmp"
cp "$bin" "$WORK/root/gatetest"
gcc -O2 -static -o "$WORK/root/init" "$HERE/shim_init.c"
gcc -O2 -static -o "$WORK/root/bin/resolver_child" "$HERE/resolver_child.c"
( cd "$WORK/root" && find . | cpio -o -H newc 2>/dev/null | gzip ) > "$WORK/initramfs.cpio.gz"

echo "==> booting"
log="$WORK/qemu.log"
timeout 240 qemu-system-aarch64 -M virt -cpu max -smp 2 -m 1024 -nic none \
	-kernel "$KERNEL" -initrd "$WORK/initramfs.cpio.gz" \
	-append "console=ttyAMA0 hydrangeaos_gate.mode=off panic=1" \
	-nographic -no-reboot > "$log" 2>&1 || true

grep -E "^(PASS|FAIL|gate-log|shim-log|=== )|Fatal error|Kernel panic" "$log" || { echo "no results — log tail:"; tail -40 "$log"; exit 1; }
fail=$(grep -c '^FAIL' "$log" || true)
pass=$(grep -c '^PASS' "$log" || true)
echo "==> resolver suite: $pass passed, $fail failed"
[ "$fail" = "0" ] && [ "$pass" -gt 0 ]
