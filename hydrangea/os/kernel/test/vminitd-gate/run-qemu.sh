#!/usr/bin/env bash
# Build the vminitd gate-client suite (HydrangeaGate.swift + main.swift) as a
# musl-static binary — the same Swift 6.3 + static-linux SDK the shipping
# vminitd uses — and run it as PID 1 under QEMU against the locally built
# kernel. Runs in a scratch linux_container with:
#   /opt/swift (Swift 6.3 linux toolchain), the 6.3 static-linux SDK installed,
#   qemu-system-arm, gcc, cpio.
#
#   KERNEL=/build/vmlinux-arm64 hydrangea/os/kernel/test/vminitd-gate/run-qemu.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../../../../.." && pwd)"
KERNEL="${KERNEL:-/build/vmlinux-arm64}"
WORK="${WORK:-/build/vminitd-gate}"
export PATH="/opt/swift/usr/bin:$PATH"

[ -f "$KERNEL" ] || { echo "no kernel at $KERNEL" >&2; exit 1; }
mkdir -p "$WORK/pkg/Sources/gatetest"
cp "$HERE/main.swift" "$WORK/pkg/Sources/gatetest/main.swift"
cp "$REPO/hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/HydrangeaGate.swift" \
   "$WORK/pkg/Sources/gatetest/HydrangeaGate.swift"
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
gcc -O2 -static -o "$WORK/root/bin/gate_child" "$HERE/gate_child.c"
( cd "$WORK/root" && find . | cpio -o -H newc 2>/dev/null | gzip ) > "$WORK/initramfs.cpio.gz"

echo "==> booting"
log="$WORK/qemu.log"
timeout 240 qemu-system-aarch64 -M virt -cpu max -smp 2 -m 1024 -nic none \
	-kernel "$KERNEL" -initrd "$WORK/initramfs.cpio.gz" \
	-append "console=ttyAMA0 hydrangeaos_gate.mode=off panic=1" \
	-nographic -no-reboot > "$log" 2>&1 || true

grep -E "^(PASS|FAIL|gate-log|=== )|Fatal error|Kernel panic" "$log" || { echo "no results — log tail:"; tail -40 "$log"; exit 1; }
fail=$(grep -c '^FAIL' "$log" || true)
pass=$(grep -c '^PASS' "$log" || true)
echo "==> $pass passed, $fail failed"
[ "${RESOLVER:-1}" = 0 ] || KERNEL="$KERNEL" "$HERE/run-resolver-qemu.sh"  # patch #22 suite
[ "$fail" = "0" ] && [ "$pass" -gt 0 ]
