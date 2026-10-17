#!/usr/bin/env bash
# Boot the locally built hydrangeaOS kernel under QEMU with gate_test.c as PID 1
# and run the behavior suite. Runs in a scratch linux_container (needs
# qemu-system-arm, a static-capable gcc, cpio). See docs/HYDRANGEAOS_KERNEL_GATE.md §7.
#
#   KERNEL=/build/vmlinux-arm64 os/kernel/test/run-qemu.sh
#
# Two boots by default: the original cmdline (the PID-1-only suite plus the
# check that the writer rule is off without its parameter), then the same
# cmdline with hydrangeaos_gate.writer=$WRITER (the writer-rule suite). Either
# boot failing fails the run. BOOTS=default runs only the first boot — the
# script's behaviour before the writer rule — and BOOTS=writer only the second.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KERNEL="${KERNEL:-$HERE/../.work/vmlinux-arm64}"
WORK="${WORK:-/build/gate-test}"
MODE="${MODE:-off}" # initial boot mode; the suite flips it at runtime
BOOTS="${BOOTS:-both}" # both | default | writer
WRITER="${WRITER:-/hgw}" # writer cgroup for the second boot

case "$BOOTS" in
both|default|writer) ;;
*) echo "BOOTS must be both, default or writer (got $BOOTS)" >&2; exit 2 ;;
esac

[ -f "$KERNEL" ] || { echo "no kernel at $KERNEL" >&2; exit 1; }
rm -rf "$WORK"
mkdir -p "$WORK/root/bin" "$WORK/root/proc" "$WORK/root/sys" "$WORK/root/dev"

echo "==> compiling gate_test (static)"
gcc -O2 -static -Wall -o "$WORK/root/init" "$HERE/gate_test.c"
# A trivial program for the exec-attribution check.
printf 'int main(void){return 0;}\n' > "$WORK/true.c"
gcc -O2 -static -o "$WORK/root/bin/true_prog" "$WORK/true.c"

echo "==> packing initramfs"
( cd "$WORK/root" && find . | cpio -o -H newc 2>/dev/null | gzip ) > "$WORK/initramfs.cpio.gz"

# boot <name> <extra cmdline>: one QEMU boot; prints its results and returns
# non-zero when the boot reported a FAIL or no results at all.
boot() {
	local name="$1" extra="$2" log="$WORK/qemu-$1.log" fail pass
	echo "==> booting ($name)"
	timeout 180 qemu-system-aarch64 -M virt -cpu max -smp 2 -m 1024 -nic none \
		-kernel "$KERNEL" -initrd "$WORK/initramfs.cpio.gz" \
		-append "console=ttyAMA0 hydrangeaos_gate.mode=$MODE${extra:+ $extra} panic=1" \
		-nographic -no-reboot > "$log" 2>&1 || true

	echo "==> results ($name)"
	grep -E "^(PASS|FAIL|cg1=|writer=|=== )" "$log" || {
		echo "no results — full log:"; cat "$log"; return 1; }
	fail=$(grep -c '^FAIL' "$log" || true)
	pass=$(grep -c '^PASS' "$log" || true)
	echo "==> ($name) $pass passed, $fail failed"
	[ "$fail" = "0" ] && [ "$pass" != "0" ]
}

status=0
if [ "$BOOTS" != "writer" ]; then
	boot default "" || status=1
fi
if [ "$BOOTS" != "default" ]; then
	boot writer "hydrangeaos_gate.writer=$WRITER" || status=1
fi
exit "$status"
