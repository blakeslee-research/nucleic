# os/kernel — Nucleic's own sandbox guest kernel

Nucleic builds the Linux kernel that boots inside the sandbox container VMs
(replacing the fetched Kata blob), so it can ship the built-in `hydrangeaos_gate`
LSM. Rationale and roadmap: [docs/HYDRANGEAOS_KERNEL_GATE.md](../../../docs/HYDRANGEAOS_KERNEL_GATE.md).

## Layout

| Path | What |
| --- | --- |
| `config-base-arm64` | Base config captured from the shipping sandbox kernel (6.18.15). |
| `config-hydrangeaos.fragment` | Overlay: `SECURITYFS`, `SECURITY_PATH`, the gate, `CONFIG_LSM` order, `LOCALVERSION=-hydrangeaos26.07`. |
| `hydrangeaos_gate/` | The LSM source (`hydrangeaos_gate.c`, `Kconfig`, `Makefile`) + its securityfs ABI (`README.md`). |
| `build.sh` | Fetch 6.18.15, splice the LSM into the tree, merge config, build `Image`. |
| `test/` | `gate_test.c` (runs as PID 1) + `run-qemu.sh` (boots the built kernel under QEMU and runs the suite); `vminitd-gate/` runs vminitd's gate client the same way. |

## Build

Heavy build — run in a scratch `linux_container` (Debian trixie), never the
session container. Toolchain: `gcc make flex bison bc libssl-dev libelf-dev
xz-utils cpio` (plus `gcc-aarch64-linux-gnu` on a non-arm64 host). The kernel
tree does not build on the worktree's virtiofs mount (it refuses some of the
tree's symlinks), so build on the container's local disk:

```sh
WORK=/build KBUILD_OUT=/build/linux-6.18.15 OUT=/build/vmlinux-arm64 \
    os/kernel/build.sh
```

Output: `vmlinux-arm64` (the arm64 `Image`). `build.sh` asserts the gate and its
deps are in `.config` and that `hydrangeaos_gate` is first in `CONFIG_LSM`.

## Test

```sh
KERNEL=/build/vmlinux-arm64 os/kernel/test/run-qemu.sh      # needs qemu-system-arm
```

Boots the kernel with `gate_test` as init, twice. The first boot (the original
cmdline) registers two session cgroups and asserts the specified behaviors:
PID-1-only control plane, activity attribution (write/cred-read/connect/exec),
lock enforcement (non-holder `EPERM` + one event, holder allowed, rename-over
denied, release re-allows), that `off` mode and unregistered processes produce
nothing, and that without `hydrangeaos_gate.writer=` every non-PID-1 caller is
still rejected. The second boot adds `hydrangeaos_gate.writer=/hgw` and checks
the writer rule: a task in `/hgw` (or below) with `CAP_MAC_ADMIN` drives every
control-plane node, the same task without the capability gets `EPERM`, and a
task outside the cgroup (the root cgroup, or the prefix twin `/hgwx`) gets
`EPERM`. Either boot failing fails the run. `BOOTS=default` runs only the first
boot (the single-boot run from before the writer rule), `BOOTS=writer` only the
second; `WRITER=` changes the writer cgroup.

```sh
KERNEL=/build/vmlinux-arm64 os/kernel/test/vminitd-gate/run-qemu.sh
```

Exercises vminitd's gate client (`vminitd/Sources/VminitdCore/HydrangeaGate.swift`,
vendored patch #21) against the same kernel, built with the production guest
toolchain (Swift 6.3 at `/opt/swift` + the 6.3 static-linux SDK). A C shim mounts
`/proc` (the static Swift runtime needs it before `main`) and execs the suite, which
stays PID 1. It checks subject registration timing (bind before the cgroup exists,
register on creation), attribution of a whole-container binding's descendants,
enforcement and release through `apply`, teardown unregistering, and that a kernel
without the gate reports `supported=false`.

## Shipping

Not wired yet. `kernel-image.yml` still fetches the stock kernel and
`ProjectSandbox.kernelImage` still points at the stock tag; building from this
source and bumping the pin is a later phase and a **user-approved GHCR publish**
(the `nucleic-kernel` package may still need re-pushing after the org move — see
the `NucleicGHCRPackageInventory` note in the knowledge graph).
