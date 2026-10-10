# hydrangeaOS — the Nucleic Agent Runtime OS

**Status: N2 implemented (image layer + host-side swap), pending its first CI build +
the M3 dogfood gates; N3 (runner) implemented in-tree, pending the same CI sequencing.**
N3 state: `containers/nucleic-runner/Dockerfile` is rebased `FROM
ghcr.io/blakeslee-research/hydrangeaos-agent:${HYDRANGEAOS_VERSION}` (default = `hydrangea/os/VERSION`, amd64 slice) — it
keeps the `nucleicd` COPY/ENTRYPOINT + `WITH_TAILSCALE` arg (tailscale suite bumped
bookworm→trixie; the not-yet-live `hydrangeaos.sources` hosted-repo entry is parked around its
`apt-get update`), and stamps the runner tier directly (`VARIANT_ID=runner` + manifest
`.tier`, since the `hydrangeaos-tier-runner` meta needs the hosted repo). `runner-image.yml` now
preflights BOTH the `HYDRANGEAOS_VERSION` ↔ `hydrangea/os/VERSION` lockstep and the published-base
availability (fails fast with the N2 sequencing message when `hydrangeaos.yml` hasn't pushed the
tag yet); a Swift test (`hydrangeaosVersionLockstepAcrossPins`) holds `hydrangea/os/VERSION`,
`Project.swift`'s pin, and the runner `ARG` in lockstep locally. **HYDRASHELL ride-along**
(HYDRASHELL.md §7.3): on a hydrangeaOS host (`/etc/os-release` `ID=hydrangeaos` —
`CommandInterceptor.hostIsHydrangeaOS`), host-run Claude sessions (`RunSpec.container = nil`,
exactly the runner's mode) now register the git/gh/command/shell report routes and wire
`hookEnv` at the loopback approval server, so hydrashell — already `/bin/sh` via the base divert
— streams exec/data-flow events into the feed with no shim seeding; git/gh observation
returns via `observeShellEvent`'s argv convergence. Codex/Grok host runs still start no
approval server (observation there is a follow-up). Remaining for N3 exit: hydrangeaos.yml green
→ rerun runner-image.yml (preflight enforces the order) → Cloudflare push + Worker roll →
a Hydrangea session end-to-end on hydrangeaOS with the amd64 event stream in the feed.

Prior status (N2): the agent tier now exists end-to-end in-tree: `hydrangea/os/images/agent/`
builds `hydrangeaos-agent` as an OCI **layer** FROM the imported hydrangeaos-base (hydrangeaos-tier-agent
meta = the Debian half incl. sudo/gh/yq; NodeSource Node 22; rustup + stable; Go 1.26.5
pinned+checksummed; mise; warm caches under `/opt/cache` wired via
`/etc/profile.d/hydrangeaos-env.sh`; `agent` uid 501 + NOPASSWD sudoers; claude/codex/grok/yarn
CLIs; Playwright+Chromium; manifest/VARIANT stamped) — deliberate dogfood: every RUN
executes under the diverted hydrashell. CI (`hydrangeaos.yml`) builds/smokes/pushes it per arch and
gates on `hydrangea/os/tests/parity-sweep.sh` vs `nucleic-sandbox:v7` (allowlist:
`hydrangea/os/tests/parity-allowlist.txt`, expected to need iteration on the first runs). Host side
is swapped: `ProjectSandbox.defaultImage` → `ghcr.io/blakeslee-research/hydrangeaos-agent:26.07`
(`legacyImage` = v7 kept as the image rollback), PID 1 prefers `/usr/sbin/hydrangeaos-init`
(HYDRANGEAOS_BRIDGE=1; sleep-loop fallback for non-hydrangeaOS images), the bridge probe fast-paths
on `ID=hydrangeaos` + agent/runner VARIANT_ID, seeded passwd entries get hydrashell where present,
and the **`legacyShell` rollback lever** is live
(`ContainerServiceSettings.legacyShell`: execs prefer `bash.real` + the seeded
`/etc/nucleic/hydrashell.conf` carries `disable=1` — HYDRASHELL.md §4.3, which moved the lever off the
agent-writable environment). Also fixed: the base rootfs no longer keeps the
build-time `copy://` pool in sources.list (runtime `apt update` was broken). Validated
locally: package layer builds, full Swift build green, ContainerSandboxTests 38/38 (new:
argv lever, hook-env lever, uid lockstep, pin). **Sequencing caution: the app's default
image pin now points at `hydrangeaos-agent:26.07`, which exists only after `hydrangeaos.yml` runs
green on dev — land/CI-build this branch before cutting any app build from it.**
Remaining for N2 exit: first agent-tier CI run green (parity allowlist iteration
included), then the hydrashell **M3 gates** — ≥99% corpus parity in-image, <3% overhead, one
clean dogfood week — plus the still-open N0/N1 operator infra (apt signing key + R2
bucket + apt domain).

Prior status (N0–N1, built and validated end-to-end, arm64 local): The `os/` build tree
works for real: hydrashell 0.4.0 + hydrangeaos-init compiled musl-static from `shell/`, all nine
buildable packages produced as `.deb`s, the apt tree published
(`dists/edge` + per-arch indexes), and `mmdebstrap` assembled a **289 MB `hydrangeaos-base`
rootfs from the pinned trixie snapshot + pool in 127 s** — smoke-tested in chroot:
`ID=hydrangeaos`, `/bin/{sh,bash,dash} → hydrashell` with `.real` preserved, `NUCLEIC_HYDRASHELL=1` under
`/bin/sh`, `hydrangeaos version`/`info` green, every package configured. Two findings baked
into the build: the **divert must be the image's final configure step** (apt's configure
order otherwise runs remaining Debian postinsts under hydrashell — hence
`profiles/<tier>.late-pkgs` + the dpkg-i finish hook), and a real hydrashell byte-mangling
divergence (**D2**, `hydrangea/shell/corpus/DIVERGENCES.md`: non-ASCII bytes re-encoded through
`read` — found when `ca-certificates`' postinst broke). **D2 is fixed in the fork**
(incremental UTF-8 decode in the read builtin; corpus now 97/97 incl. three new
`utf8-*` cases; compat-suite failure set identical to pristine baseline;
`update-ca-certificates` green under hydrashell). Remaining for N0/N1 exit — operator
infra only: first CI run green (incl. amd64), apt signing key + repo secrets, R2
bucket + apt domain provisioned. hydrangeaOS ("**n**ucleic **a**gent **r**untime OS") is a Debian-derived Linux
distribution purpose-built as the home for Nucleic's agents: the OS inside sandbox
containers, the cloud runner, agent-created `linux_container`s, and (in a later phase) the
Linux VM guest. It ships **hydrashell** ([HYDRASHELL.md](HYDRASHELL.md)) as the forced default shell, a
first-class `agent` user, a curated dev toolchain, and a Nucleic-owned package layer — and
it replaces today's arrangement where each surface is a differently-decorated third-party
base image (`node:22-bookworm-slim` + Dockerfile layers, plus a separately-provisioned
Ubuntu VM guest).

Related docs: [HYDRASHELL.md](HYDRASHELL.md) (the shell hydrangeaOS forces; hydrangeaOS v1 is the vehicle for its
M3 milestone), [CONTAINER_ISOLATION.md](CONTAINER_ISOLATION.md),
[VSOCK_CONTROL_PLANE.md](VSOCK_CONTROL_PLANE.md), [LINUX_VM.md](LINUX_VM.md),
[HYDRANGEA_RUNNER.md](HYDRANGEA_RUNNER.md) / [CLOUD_RUNTIME.md](CLOUD_RUNTIME.md) (runner
image consumers), [OBSERVABILITY_AND_TESTING.md](OBSERVABILITY_AND_TESTING.md).

## Locked decisions

| Decision | Choice |
| --- | --- |
| Lineage | **Debian-derived**, from **trixie (Debian 13)** — apt-native, keeps HYDRASHELL.md's `dpkg-divert` forcing design, fresh base with long runway |
| Scope | **All Linux surfaces** — sandbox image, runner image, `linux_container` default, and the Linux VM guest (VM is a later phase, §7.4) |
| VM desktop GNOME | **GNOME 50 forced** — the hydrangeaos-vm desktop flavor ships GNOME 50/Mutter (the semantic agent's target), sourced from a pinned Debian forky/testing snapshot, with a self-built `hydrangeaos-desktop` backport pocket as fallback (§7.4) |
| Mutability | **Fully mutable** — agents keep root-capable apt + language package managers; Nucleic-critical paths protected by diverts/holds, not immutability |
| Rootfs build | **mmdebstrap against a pinned snapshot.debian.org date** + Nucleic apt overlay — a real distro build, not a Dockerfile on someone else's base |
| Init | **Custom `hydrangeaos-init`** (small Rust supervisor) on every container surface; VM desktop flavor keeps systemd with hydrangeaos-init as a supervised role unit (§5) |
| Image family | **Tiered**: `hydrangeaos-base` → `hydrangeaos-agent` → `hydrangeaos-runner`, plus `hydrangeaos-vm` bootable artifacts (§4) |
| Own components | **Signed Nucleic apt repository** — hydrashell, hydrangeaos-init, bridge, agents, keyring, metas as real `.deb`s; boot-time seed override remains the fast channel (§3) |
| hydrashell timing | **hydrangeaOS v1 = hydrashell M3 vehicle** — first release forces hydrashell (`/bin/sh`, `/bin/bash`, `$SHELL` diverted) per HYDRASHELL.md §7.1; M3 gates become hydrangeaOS v1 ship gates |
| Versioning | **Date-based + channels** — `hydrangeaos 26.MM` from a pinned snapshot date; `stable` (app-pinned) and `edge` (weekly dogfood) channels (§8) |
| User model | **`agent` user + passwordless sudo** — fixed uid, home `/home/agent`, login shell hydrashell, `NOPASSWD` sudoers drop-in (§6.1) |
| Agent UX layer | **All of**: modern CLI kit, warm shared caches, `hydrangeaos` introspection surface, mise toolchain manager (§6) |
| Baked toolchains | **Node + Python + Rust + Go + Swift** (JDK and others on demand via mise/apt) (§6.2) |
| apt repo hosting | **Cloudflare R2 + custom domain** (static apt tree, CI-published, signed; public key ships as `hydrangeaos-keyring`) (§3.2) |
| Code home | **In-repo under `os/`** — mmdebstrap profiles, package sources, image recipes, publishing tooling beside `shell/` and `containers/` |

---

## 1. Goals and non-goals

**Goals**

1. **One OS identity across every Linux surface Nucleic controls.** `/etc/os-release` says
   `ID=hydrangeaos` everywhere an agent lands; same package set, same defaults, same release
   train. The sandbox image, runner image, `linux_container` default, and (phase 2) the VM
   guest stop being four separately-maintained decorations of third-party bases.
2. **hydrashell by construction.** hydrangeaOS ships hydrashell installed and *forced* (divert of
   `/bin/sh` / `/bin/bash` / `/bin/dash`, `$SHELL`, `.real` preservation) as part of the
   distro build — not as a patch applied to someone else's image. Installing hydrangeaOS **is**
   completing HYDRASHELL.md M3.
3. **The best possible home for an agent.** Zero-turn availability of the tools agents
   constantly reach for; warm caches so installs are fast; a first-class non-root user with
   frictionless escalation; machine-readable introspection of what the box can do; a
   toolchain manager for anything not baked in. An agent should almost never burn turns on
   environment yak-shaving.
4. **A real distro spine.** Reproducible-ish rootfs builds pinned to a Debian snapshot
   date, our own signed apt repository for Nucleic components, tiered images, channels, and
   a single version constant replacing today's four-place lockstep tag bump.
5. **Drop-in adoption.** Each surface adopts hydrangeaOS by swapping an image reference (or, for
   the VM, a rootfs artifact) — no protocol changes to the control plane, approval server,
   shims, or seeding paths.

**Non-goals**

- **The macOS VM and the user's real Mac.** hydrangeaOS is Linux-only; macOS surfaces follow
  HYDRASHELL.md §7.5 independently.
- **A general-purpose public distribution** (in v1). hydrangeaOS is built for Nucleic's agent
  surfaces; publishing it more broadly is a possible later story, not a requirement.
- **Building our own kernel.** Containers use the host-provided kernel
  (`hydrangea/third_party/containerization`); the VM continues to use the externally-sourced
  kernel/initrd flow of [LINUX_VM.md](LINUX_VM.md). hydrangeaOS owns the *rootfs*.
- **Replacing the container engine or isolation model.** hydrangeaOS is the contents of the
  rootfs, not the runtime around it ([CONTAINER_ISOLATION.md](CONTAINER_ISOLATION.md)
  unchanged).
- **Immutability / image-based OS updates.** Locked: fully mutable. Agents may
  `apt install` anything; resets come from the container/VM lifecycle (fresh rootfs per
  session), not from an ostree-style base.

---

## 2. Base and build system

### 2.1 Debian trixie, snapshot-pinned

hydrangeaOS derives from **Debian 13 (trixie)**. Rationale: apt is what agents know; the entire
hydrashell forcing design (HYDRASHELL.md §7.1) is built on `dpkg-divert`; trixie is the current stable
with the longest runway (gcc 14, Python 3.13) and adopting it now folds the
bookworm→trixie migration into hydrangeaOS validation (corpus replay + dogfood) instead of a
separate future flag day. (The one deliberate exception: the VM desktop flavor's GNOME
stack, which is forced to GNOME 50 and sourced newer than trixie — §7.4.)

Every hydrangeaOS release builds against a **pinned `snapshot.debian.org` date**. The pin is the
release's identity: two builds of `hydrangeaos 26.07` see byte-identical Debian package lists.
Security updates arrive by cutting a new release with a newer snapshot date (cheap — CI
does it for `edge` weekly), never by silent base drift.

### 2.2 mmdebstrap rootfs build

The rootfs is built from scratch with **mmdebstrap** (runs unprivileged in CI, fast,
reproducible-friendly):

1. `mmdebstrap --variant=minbase` against the pinned snapshot mirror + the Nucleic apt
   repo (§3.2), installing the tier's package list (§4).
2. Post-build hooks apply hydrangeaOS identity (§2.3), the hydrashell divert block, the `agent` user,
   profile.d environment, and the capability manifest (§6.3).
3. The resulting rootfs is emitted two ways:
   - **OCI image** (via `mmdebstrap`'s tar → `skopeo`/`crane` push): per-arch images +
     multi-arch index to GHCR (`ghcr.io/blakeslee-research/hydrangeaos-{base,agent,vm-desktop}`), exactly where
     `ContainerEngine` and the Cloudflare push pipeline already pull from.
   - **Rootfs tarball artifact** for the VM two-phase build (§7.4), replacing the Ubuntu
     cloud tarball download.

Architectures: **arm64 + amd64** for all container tiers (Apple-silicon sandboxes +
Cloudflare's amd64 runners — the same dual-arch requirement that forced sandbox `v6`);
**arm64 only** for `hydrangeaos-vm` (Virtualization.framework guests).

### 2.3 Identity

- `/etc/os-release`: `ID=hydrangeaos`, `ID_LIKE=debian`, `NAME="hydrangeaOS"`,
  `PRETTY_NAME="hydrangeaOS 26.07 (Nucleic Agent Runtime OS)"`, `VERSION_ID`, `VARIANT`
  (`base`/`agent`/`runner`/`vm`), `HOME_URL`. Debian's own release files remain intact so
  tooling that sniffs `ID_LIKE` keeps working.
- `/etc/hydrangeaos/` — distro-owned config root: `manifest.json` (§6.3), `channel`,
  `snapshot-date`.
- A short, useful MOTD/issue for interactive debugging (which images, versions, where the
  manifest lives) — informational only; agents get the same via `hydrangeaos info`.

#### Kernel identity (`hydrangeaos-identity`)

The files above are only found by a caller that knows to read them. Anything deriving an OS
string from `uname(2)` — including the `OS Version:` line agent harnesses put in their
environment block, which is `os.type()` + `os.release()` — sees the *host* kernel and no
hydrangeaOS at all. On Cloudflare Containers that surfaces as `Linux 6.x-cloudflare-firecracker`,
which is what the runner reports to a Claude agent.

hydrangeaOS builds no kernel to fix this at the source: containers share the host's, and the VM
tiers boot an externally-fetched `vmlinux` (`scripts/fetch-kernel.sh`), so there is no
`CONFIG_LOCALVERSION` to set. Instead `hydrangeaos-identity` ships
`/usr/lib/hydrangeaos/libhydrangeaos-uname.so`, registered in `/etc/ld.so.preload` by its postinst, and
appends a release tag the way a distro kernel package does — Debian's own kernels report
`6.1.0-18-amd64`:

```
$ uname -sr
Linux 6.18.15-hydrangeaos26.07
```

The tag is recorded as `kernel_tag` in `manifest.json` so a reader can tell it from the
host kernel's own version and strip it.

Deliberately narrow, and the constraints are the design:

- **`sysname` stays `Linux`.** It is the most-switched-on `uname` field in build tooling —
  `config.guess`, `CMAKE_SYSTEM_NAME`, node-gyp, the Go and rustup installers all compare it
  against `Linux`. Only `release` is tagged; `version` is untouched.
- **`HYDRANGEAOS_UNAME_PASSTHROUGH=1` returns the kernel's answer verbatim.** Required because
  `/lib/modules/$(uname -r)` is a real path that kmod, depmod and udev resolve through.
  `hydrangeaos-identity-modules.service` uses it at boot to symlink the tagged name onto the real
  module directory, so autoloading works on the VM tiers without per-caller plumbing. Inert
  on container tiers, which run hydrangeaos-init as PID 1 and load no modules.
- **Static binaries and Go programs that issue the raw syscall bypass it.** The tag is an
  identity marker, never a security or correctness boundary.

Because a bad `.so` in `/etc/ld.so.preload` would make the loader warn on *every* exec, the
base and agent smoke tests (§10) assert the tag, the untouched `sysname`, and the
passthrough — and every other command in those tests runs under the preload already.

---

## 3. The Nucleic package layer

### 3.1 Packages

Nucleic components become real Debian packages, built in CI from in-repo sources
(`hydrangea/os/packages/*/debian/`):

| Package | Contents | Source |
| --- | --- | --- |
| `hydrashell` | `/usr/local/bin/hydrashell` (static musl, per-arch) | `hydrangea/shell/hydrashell` (existing build) |
| `hydrashell-default-shell` | The HYDRASHELL.md §7.1 divert block as maintainer scripts: divert `bash`/`dash`/`sh` → `.real`, symlink to hydrashell; ships the root-owned `/etc/nucleic/hydrashell.conf` operator policy (HYDRASHELL.md §4.3) — no `NUCLEIC_REAL_BASH` export, since an env lever is one the agent can rewrite; `prerm` cleanly reverts. Depends: `hydrashell` | new |
| `hydrangeaos-init` | PID-1 supervisor (§5) | new crate, `hydrangea/shell/hydrangeaos-init` |
| `hydrangeaos` (CLI) | `hydrangeaos info/version` introspection tool (§6.3); may ship as a multi-call binary with hydrangeaos-init | new |
| `hydrangeaos-identity` | `uname(2)` release-tag interposer + `/etc/ld.so.preload` registration and the `/lib/modules` alias unit (§2.3) — the one artifact in `hydrangea/os/` that is a dynamic glibc `.so`, since it must interpose glibc processes | `hydrangea/os/src/hydrangeaos-identity` |
| `nucleic-bridge` | `/opt/nucleic/control-bridge.js` (Depends: `nodejs`) | `containers/nucleic-sandbox/control-bridge.js` |
| `nucleic-linux-agent` | the vsock exec agent (VM tier) | `guest/nucleic-linux-agent` |
| `hydrangeaos-keyring` | apt signing public key + sources.list.d entry | new |
| `hydrangeaos-tier-base` / `-agent` / `-runner` / `-vm` | meta-packages pinning each tier's package list (§4) — the tier definitions live in `debian/control`, not in image scripts | new |

**Deliberately *not* packaged**: the agent CLIs (`@anthropic-ai/claude-code`,
`@openai/codex`, grok) stay npm/vendor installs in the `hydrangeaos-agent` image layer, pinned
`@latest` at build — they update independently via image rebuilds and the existing
in-place updater (`ContainerManager.updateAgentCLIs`), and wrapping fast-moving
third-party installers in debs would add lag for no control. `nucleicd` also stays a
direct image `COPY` in the runner tier (it's our binary, versioned with the app, built by
`scripts/build-nucleicd-linux.sh` — a deb adds ceremony without benefit).

The **git/gh shims** remain host-seeded per session (they carry per-session tokens/config)
— hydrangeaOS guarantees their prerequisites (node on PATH, seed paths writable) but does not
bake them. The HYDRASHELL.md §8 **boot-time seed override** likewise continues unchanged as the
fast channel for hydrashell fixes; the deb is the deterministic baseline being overridden.

### 3.2 The apt repository

A static, signed apt tree published to the **`hydrangeaos-apt` Cloudflare R2 bucket** behind a
custom domain (`apt.os.hydrangea.blakeslee.xyz`), fronted by Cloudflare's CDN:

- CI builds `.deb`s → `aptly`/`reprepro` generates the pool + `InRelease` (signed with a
  CI-held key; public half ships in `hydrangeaos-keyring` and is embedded in the mmdebstrap
  profile for bootstrap trust) → synced to R2.
- Suites mirror channels: `hydrangeaos stable` and `hydrangeaos edge` (§8).
- Image builds install from it; **running systems can `apt upgrade` Nucleic components in
  place** — the third update channel alongside image releases and boot-time seeding.
- Until the domain is live, CI falls back to a `file://` local pool during image builds so
  N-milestones aren't blocked on DNS/hosting (§9, N1).

---

## 4. Image tiers

```
hydrangeaos-base                       minimal trixie rootfs + hydrangeaos identity
  + hydrashell, hydrashell-default-shell     ← the forced shell (HYDRASHELL.md §7.1 lives HERE)
  + hydrangeaos-init, hydrangeaos CLI, hydrangeaos-keyring
  + ca-certificates, curl, git, openssh-client, iproute2

hydrangeaos-agent        (FROM hydrangeaos-base; replaces containers/nucleic-sandbox)
  + build-essential, pkg-config, python3/pip/venv
  + Node 22 (NodeSource), rustup+cargo, Go, Swift   (§6.2)
  + modern CLI kit, mise, warm caches               (§6)
  + nucleic-bridge
  + claude-code / codex / grok CLIs (npm/vendor layers, as today)
  + Playwright + Chromium at /opt/playwright-browsers (as today)
  + `agent` user + sudoers drop-in                  (§6.1)

hydrangeaos-runner       (FROM hydrangeaos-agent; replaces containers/nucleic-runner)
  + nucleicd (COPY), NUCLEIC_RUNNER_DATA_DIR, optional tailscale (WITH_TAILSCALE arg)
  ENTRYPOINT unchanged: nucleicd

hydrangeaos-vm           (artifact set, not an OCI image — §7.4)
  hydrangeaos-base rootfs tarball + hydrangeaos-tier-vm (nucleic-linux-agent, systemd,
  firstboot provisioning, desktop stack in the desktop flavor)
```

`hydrangeaos-base` exists so `linux_container` has a light default and so the divert + identity
layer is testable in isolation, but **`hydrangeaos-agent` is the default image** everywhere an
agent works (sandbox sessions, `linux_container` default), exactly as `nucleic-sandbox`
is today. Tiers are OCI layers (agent FROM base), so pulls dedupe.

---

## 5. hydrangeaos-init

A small Rust binary (new crate in the `shell/` cargo workspace, sharing its musl
static-build CI) that becomes the uniform Nucleic boot story:

- **Containers (PID 1)**: `ContainerEngine` today keeps sandboxes alive with a `sh -c`
  sleep loop (`ContainerEngine.swift:547`) and launches the control bridge conditionally.
  hydrangeaos-init replaces that: proper zombie reaping, signal forwarding, and supervision of
  the in-container services (control bridge when a control socket is relayed in; future
  spool drains). It reads the same env contract the engine already injects and requires
  **no new host↔guest protocol** — the engine just execs `/usr/sbin/hydrangeaos-init` instead of
  the sleep loop. The runner keeps `nucleicd` as its entrypoint (nucleicd is already a
  competent PID 1 for that role); adopting hydrangeaos-init there is optional later.
- **VM**: the desktop flavor realistically requires systemd (GNOME/gdm/logind/dbus are
  hard-wired to it), so there systemd stays PID 1 and **hydrangeaos-init runs as a systemd
  unit** owning the Nucleic role duties: launch `nucleic-linux-agent`, apply boot-time
  seed overrides, drain the hydrashell spool (`/var/spool/nucleic-hydrashell`, HYDRASHELL.md §6.2), write
  readiness. A future *headless* VM flavor (exec-only, no GUI) can run hydrangeaos-init as true
  PID 1.
- Behavior is role-driven (`/etc/hydrangeaos/role` or env), so one binary serves every surface;
  it is deliberately boring — supervision and plumbing only, no policy.

---

## 6. The agent-experience layer

What makes hydrangeaOS a home rather than a base image. All of it lives in the `hydrangeaos-agent`
tier.

### 6.1 The `agent` user

- Fixed identity baked into the distro: user `agent`, a stable uid/gid chosen to match
  what `ContainerEngine+Rootfs.swift` seeds today (one constant, asserted by a test so
  host seeding and the image can never disagree), home `/home/agent`, login shell
  `/usr/local/bin/hydrashell`.
- `/etc/sudoers.d/hydrangeaos-agent`: `agent ALL=(ALL) NOPASSWD:ALL` — mirroring the Linux VM's
  existing drop-in. Agents escalate for `apt install` without running everything as root,
  and the class of /root-permission hacks (see the Grok relocation dance in the current
  Dockerfile) is designed out: anything installed for the agent installs to system paths
  or `/opt`, world-readable, by build-time convention.
- `/etc/passwd` seeding in `ContainerEngine+Rootfs.swift:184` simplifies to matching what
  the image already contains (and per HYDRASHELL.md §7.2 the seeded shell becomes hydrashell).

### 6.2 Baked toolchains

Node 22 (NodeSource apt repo — hydrangeaOS no longer inherits node from a base image), Python
3.13 (trixie) + pip/venv, **rustup + stable Rust**, **Go** (upstream tarball, pinned),
**Swift** (swift.org release tarball, pinned + checksummed, at `/opt/swift`) — plus
`build-essential`, `pkg-config`. Versions are pinned in the tier meta/build recipe
and recorded in the manifest (§6.3). Everything else (JDK, .NET, Ruby, Zig, …) is
on-demand via **mise** or apt.

Swift is Linux Swift, not a Mac: swiftc/SwiftPM/swift-testing/sourcekit-lsp/swift-format
build and test pure-Swift targets in-container, while anything Apple-SDK (SwiftUI, AppKit,
UIKit, `xcodebuild`) still belongs on the host or in a macOS VM. Two Swift sources coexist
by necessity — the container takes the swift.org build (Debian's trixie `swiftlang` is
6.0.3, too old for a `swift-tools-version: 6.2` package), the VM desktop flavor takes
forky's `swiftlang` (every swift.org slice links `libxml2.so.2`, which forky no longer
ships; §7.4). The container layer strips upstream's LLDB — it links `libpython3.11`,
absent on trixie, so it could never load.

### 6.3 mise, CLI kit, caches, introspection

- **mise** preinstalled and preconfigured system-wide (`MISE_DATA_DIR=/opt/mise`,
  world-readable, activated in profile.d for hydrashell `-l`): "get me Java 21" is
  `mise use java@21` — one line, no apt archaeology, per-project versions.
- **Modern CLI kit** (apt, from the snapshot): `ripgrep fd-find jq yq sqlite3 htop tree
  zip unzip zstd xz-utils moreutils rsync less procps file bsdextrautils` (+ `fd`
  symlinked from Debian's `fdfind`). The tools agents reach for every session, present on
  turn zero.
- **Warm shared caches** at fixed world-readable paths, wired via
  `/etc/profile.d/hydrangeaos-env.sh`: `npm_config_cache=/opt/cache/npm`,
  `PIP_CACHE_DIR=/opt/cache/pip`, `UV_CACHE_DIR=/opt/cache/uv`,
  `CARGO_HOME=/opt/cache/cargo` (registry index pre-fetched),
  `GOMODCACHE=/opt/cache/gomod`, `PLAYWRIGHT_BROWSERS_PATH=/opt/playwright-browsers`
  (unchanged). Build-time pre-seeding keeps common installs network-light; per-session
  container rootfs cloning makes the caches copy-on-write private per session.
- **Introspection**: `/etc/hydrangeaos/manifest.json` — generated at image build; lists tier,
  version/channel/snapshot-date, arch, every baked toolchain + version, cache paths, cap
  abilities (playwright: yes, hydrashell: version, bridge: version). `hydrangeaos info [--json]`
  prints it. Agent CLIs' system prompts (and the host, e.g. for the §7.6 custom-image
  probe) can consume one file instead of probing binary-by-binary.

---

## 7. Per-surface adoption

### 7.1 Sandbox containers

`ghcr.io/blakeslee-research/hydrangeaos-agent:<stable>` replaces `nucleic-sandbox:v7` as
`ProjectSandbox.defaultImage` (`Sources/NucleicCore/Project.swift:119`). Because hydrangeaOS v1
bakes the hydrashell divert, **this single image swap executes HYDRASHELL.md §7.1** — the v8-lockstep
step of hydrashell M3 becomes "bump to hydrangeaos-agent". The Swift-side changes are exactly HYDRASHELL.md
§7.2 (exec argv → hydrashell, passwd seed → hydrashell/agent, `hookEnv` already done in M1) plus the
PID-1 swap to hydrangeaos-init (§5). `containers/nucleic-sandbox/` is retired in favor of
`hydrangea/os/images/agent/`.

### 7.2 Runner

`containers/nucleic-runner/Dockerfile` rebases `FROM hydrangeaos-agent` (amd64 slice), keeping
its `nucleicd` COPY/ENTRYPOINT and the `WITH_TAILSCALE` arg; the Cloudflare
managed-registry push pipeline (`runner-image.yml`) is unchanged. The runner inherits
hydrashell, hydrangeaos identity, and the agent-UX layer with zero further work.

Implemented (N3): the base pin is `ARG HYDRANGEAOS_VERSION` (default = `hydrangea/os/VERSION`; the §8
lockstep is asserted by a `runner-image.yml` preflight AND a Swift test), the image stamps
`VARIANT_ID=runner` + manifest `.tier = "runner"` directly (the `hydrangeaos-tier-runner` meta
waits on the hosted repo), and the preflight also verifies the base tag is published with
an amd64 slice before the expensive build — encoding the "hydrangeaos.yml first" sequencing.
Host-side, nucleicd detects its hydrangeaOS home via `CommandInterceptor.hostIsHydrangeaOS` and wires
hydrashell observation for host-run sessions (see HYDRASHELL.md §7.3).

### 7.3 `linux_container`

Default image → `hydrangeaos-agent`. The custom-image probe (HYDRASHELL.md §7.6,
`ContainerEngine+Rootfs.swift:200-207`) gains a cheap first check: if
`/etc/os-release` says `ID=hydrangeaos`, everything (hydrashell, bridge, node) is known-present —
probe done. Non-hydrangeaOS custom images keep the existing degrade path, and gain a new
upgrade path: `apt install hydrangeaos-keyring && apt install hydrangeaos-tier-agent` converts any
Debian-family container into a hydrangeaOS-equivalent environment.

### 7.4 Linux VM (phase 2, flavored)

The two-phase in-guest build ([LINUX_VM.md](LINUX_VM.md)) keeps its mechanics — bootstrap
boot, payload disk, firstboot provisioning — but the payload rootfs tarball becomes
**hydrangeaOS** and `provision-linux-guest.sh` shrinks toward `apt install hydrangeaos-tier-vm` (the
meta-package encodes what the script hand-installs today: agent, sudoers, toolchain,
desktop stack, AT-SPI switches, Firefox-from-Mozilla-apt).

**GNOME 50 is forced (locked).** The semantic agent targets GNOME 50/Mutter
([LINUX_VM_SEMANTIC_AGENT.md](LINUX_VM_SEMANTIC_AGENT.md)) — it's why the current guest
pins Ubuntu 26.04 — and **trixie only ships GNOME 48**, so the hydrangeaOS desktop flavor does
not wait for Debian stable to catch up; it ships GNOME 50 from day one and the Ubuntu pin
retires on the hydrangeaOS schedule, not GNOME's migration schedule. Sourcing, in order of
preference:

1. **Primary — pinned forky/testing snapshot for the desktop flavor.** The hydrangeaos-vm
   desktop rootfs builds from a pinned `snapshot.debian.org` date of **Debian forky
   (testing)** whose GNOME stack is at 50 (mutter, gnome-shell, gjs, gtk4, libadwaita,
   gdm3, at-spi). Same reproducibility discipline as trixie builds — a testing *snapshot*
   is frozen, so "testing churn" doesn't apply within a release; churn is absorbed
   deliberately at each new snapshot pin. The whole desktop rootfs comes from one
   coherent pocket (no trixie/forky ABI mixing — pulling GNOME alone into trixie would
   drag glibc and half the library stack anyway).
2. **Fallback — `hydrangeaos-desktop` backport pocket.** If the pinned-date forky GNOME stack
   is not yet fully at 50 (or a forky freeze stalls it), CI rebuilds the GNOME 50 stack
   (from Debian experimental / Ubuntu 26.04 sources) into a dedicated `hydrangeaos-desktop`
   component of our apt repo, layered onto the forky base. This is a maintenance cost we
   accept only for the delta packages, only until the primary path covers them.

Flavor split, restated:

- **Headless flavor** (exec-only guests): pure trixie, identical base to the container
  tiers — lands first (N4).
- **Desktop flavor**: forky-snapshot base + GNOME 50 as above (N5). The container tiers
  are *never* affected by the forky pocket — trixie stays their base. Divergence between
  the two flavors is limited to the base snapshot; the Nucleic layer (hydrashell, hydrangeaos-init,
  agent, tier metas, identity) is the same packages from the same repo.

  The one-pocket rule also decides where this flavor's Swift comes from: forky's
  `swiftlang` (6.2.3 at the current pin), not the swift.org tarball the container bakes.
  Upstream's builds all link `libxml2.so.2` and forky ships only `libxml2-16`
  (soname `.so.16`, no versioned symbols to alias), so a swift.org toolchain dropped in
  here fails in the loader on the first `swift build`. Debian's package is built against
  the pocket's own `libxml2-16`/`python3.14`, which also gets the flavor a working LLDB.

Semantic-agent validation (AT-SPI tree parity, `mutter-geometry-helper` against forky's
Mutter build) moves from being a *gate on shipping* to being N5's **acceptance test**.

---

## 8. Versioning, channels, release engineering

- **Version**: `hydrangeaos 26.MM[.p]` — year.month of the release, patch for rebuilds inside a
  month. Each release records its snapshot date and the versions of every Nucleic package
  in the manifest. Nucleic packages carry their own semver independently.
- **Channels**: `stable` — what `Project.swift` pins; moves deliberately, at milestone
  quality gates, with the M3-style checklist. `edge` — CI-built weekly (fresh snapshot
  date, latest Nucleic packages, latest agent CLIs) for dogfood sessions; promotion to
  stable is a tag, not a rebuild.
- **The lockstep collapses**: today's four-place `v7→v8` bump (Dockerfile, workflow
  `IMAGE_TAG`, `Project.swift`, runner base pin) becomes one version constant in
  `hydrangea/os/VERSION` propagated by CI, with a CI assertion that `Project.swift`'s pin matches a
  published stable tag (extending the existing tag-lockstep check in HYDRASHELL.md §12).
- **CI** (`.gitea/workflows/hydrangeaos.yml`): package builds → Gitea Debian registry plus signed
  legacy apt repo publish to R2 → mmdebstrap per tier × arch → OCI images publish to GHCR
  (primary) + VM rootfs tarballs publish to GHCR as single-blob OCI artifacts (what the app
  pulls) and mirror to R2 under `images/` (the plain-URL escape hatch) → test suites (§10).
  Runner image CI continues in `runner-image.yml`, now FROM hydrangeaos-agent.
- **GHCR namespace**: every Nucleic package lives in the `blakeslee-research` **org**
  (`ghcr.io/blakeslee-research/…`), matching the Gitea owner and the hydrashell artifact. That org
  is *not* the GitHub mirror's repo owner, so the `.github/` workflows hardcode the namespace and
  authenticate with the `GHCR_USER`/`GHCR_TOKEN` PAT rather than the ambient `GITHUB_TOKEN` —
  `packages: write`/`read` on `GITHUB_TOKEN` only reaches the repo owner's own namespace. GHCR has
  no rename: moving a package means re-pushing it (`oras copy ghcr.io/<old>/<pkg>:<tag>
  ghcr.io/blakeslee-research/<pkg>:<tag>`), and each re-pushed package starts **private** until its
  visibility is set in the org's package settings.

## Repo layout

```
os/
  VERSION                      # single source of truth for the release version (26.MM)
  SNAPSHOT                     # pinned snapshot.debian.org timestamp for this release
  README.md                    # build-tree guide
  mkimage/
    build-rootfs.sh            # mmdebstrap driver: <tier> <arch> [--pool] → rootfs tar
    hooks/00-identity.sh       # /etc/os-release (ID=hydrangeaos) + /etc/hydrangeaos/{manifest,…}
    profiles/<tier>.pkgs       # Debian package list per tier
    profiles/<tier>.hydrangeaos-pkgs # Nucleic packages per tier (from the pool)
  packages/                    # one dir per package: control (+files/, stage.sh,
    build-all.sh               #   maintainer scripts); built with dpkg-deb into dist/pool
  src/hydrangeaos-identity/          # uname(2) release-tag interposer (§2.3) + its boot unit;
                               #   build.sh → dist/bin/libhydrangeaos-uname-<arch>.so
  repo/
    publish.sh                 # pool → apt tree (dists/<channel>), signs when keyed
    r2-sync.sh                 # apt tree → Cloudflare R2 (apt.os.hydrangea.blakeslee.xyz)
  images/                      # (N2) per-tier extras: agent CLI layer, playwright layer,
                               #   runner Dockerfile once rebased
shell/hydrangeaos-init/              # init crate, in the existing cargo workspace
.gitea/workflows/hydrangeaos.yml     # binaries → Gitea debs → rootfs → smoke → GHCR images + rootfs artifacts (mirrored to R2)
docs/HYDRANGEAOS.md                  # this doc
```

---

## 9. Milestones

| Phase | Deliverable | Exit criteria |
| --- | --- | --- |
| **N0 — spike** | `os/` scaffold; mmdebstrap builds a snapshot-pinned trixie `hydrangeaos-base` (arm64+amd64) with os-release identity; pushed to GHCR; boots as a `linux_container` | Container runs, `ID=hydrangeaos`, rebuild from same snapshot → identical package manifest |
| **N1 — packaging** | hydrashell / hydrashell-default-shell / hydrangeaos-init / hydrangeaos / nucleic-bridge / keyring / tier metas as debs; CI package pipeline; local `file://` pool wired into image builds; R2 apt repo live | `apt install hydrangeaos-tier-agent` works from the hosted repo in a stock trixie container |
| **N2 — hydrangeaos-agent ≙ hydrashell M3** | Full agent tier (toolchains, CLI kit, mise, caches, agent user, agent CLIs, Playwright); hydrashell forced via divert; hydrangeaos-init as container PID 1; host-side swap (`Project.swift` pin, HYDRASHELL.md §7.2 argv/passwd changes, §7.6 probe fast-path); `legacyShell` rollback lever live | Tool-inventory parity vs `nucleic-sandbox:v7`; **hydrashell M3 gates**: ≥99% corpus parity in-image, <3% overhead, one clean dogfood week, zero unresolved fallback regressions |
| **N3 — runner** | `nucleic-runner` rebased FROM hydrangeaos-agent (amd64); Cloudflare push; a Hydrangea session end-to-end on hydrangeaOS | Runner enrolls, pairs, runs a session; amd64 event stream in feed |
| **N4 — VM (headless scope)** | hydrangeaos-vm rootfs artifact + `hydrangeaos-tier-vm`; two-phase build consumes it; provisioning script reduced to the meta-package + firstboot glue; hydrashell forced in guest (HYDRASHELL.md M4 alignment) | `linux_vm_exec` on a hydrangeaOS guest with feed events; provisioning script <25% of current size |
| **N5 — VM desktop (GNOME 50)** | Desktop flavor on the pinned forky snapshot with GNOME 50 (fallback: `hydrangeaos-desktop` backport pocket, §7.4); Ubuntu pin retired | GNOME 50/Mutter running in-guest; semantic agent + `mutter-geometry-helper` parity vs the Ubuntu guest; computer-use screenshot/input flows green |
| **N6 — distro polish** | edge channel cadence automated; in-place `apt upgrade` of Nucleic components exercised in dogfood; manifest consumed by agent prompts/host probe; SBOM emission | Two consecutive stable releases shipped purely through the channel machinery |

Sequencing with hydrashell: N0–N1 can proceed **now** (they don't depend on hydrashell M2's data-flow
taps); N2 lands after hydrashell M2, because N2's ship gate *is* the M3 gate set. hydrangeaOS replaces
the hypothetical `nucleic-sandbox:v8` — there is no separate v8.

---

## 10. Testing

1. **Distro conformance (CI-gating)**: boot each tier; assert os-release identity,
   divert integrity (`/bin/sh`→hydrashell, `bash.real` present and functional), agent
   uid/sudoers, manifest completeness/accuracy (every listed tool runs `--version`),
   profile.d env (caches, mise) visible through `hydrashell -lc`.
2. **hydrashell corpus replay in-image** (HYDRASHELL.md §10.3): the transcript-replay corpus runs
   inside `hydrangeaos-agent` — the same ≥99% parity bar, now also catching trixie-vs-bookworm
   toolchain drift, not just shell drift.
3. **Parity sweep vs `nucleic-sandbox:v7`**: scripted inventory diff (binaries on PATH,
   npm globals, Python modules, Playwright launch) so nothing agents rely on silently
   vanishes in the base swap.
4. **apt-layer tests**: repo signature verification from a clean container;
   `apt install hydrangeaos-tier-agent` on stock trixie (the §7.3 conversion path);
   `apt upgrade` of hydrashell from stable→edge in a running container; `apt full-upgrade`
   does **not** clobber the divert (dpkg-divert holds).
5. **Reproducibility check**: two CI builds from the same snapshot date + package set →
   identical package manifests (full bit-reproducibility is aspirational, manifest-level
   is gated).
6. **Swift-side**: `ContainerSandboxTests` extended for hydrangeaos-init PID 1 (signal/reap
   behavior, bridge launch), the seeded-passwd/uid constant assertion (§6.1), the probe
   fast-path (§7.3); runner smoke via the existing qemu-x86_64 flow.

---

## 11. Risks and mitigations

| Risk | Mitigation |
| --- | --- |
| trixie base bump breaks agent workflows (tool versions, python 3.13, gcc 14) | Corpus replay + parity sweep run *in the new image* before any pin flip; `edge` dogfood week; rollback = repoint one image pin (old v7 image remains published) |
| Two risky changes ride one release (base bump + hydrashell forcing) | Deliberate (one migration, locked); mitigated by hydrashell's independent M0–M2 validation, the policy-file kill switch / `legacyShell` levers (HYDRASHELL.md §4.3) isolating shell regressions from image regressions, and v7 rollback isolating the rest |
| Desktop flavor rides Debian testing (forky) to force GNOME 50 | Snapshot pinning freezes each release (testing churn only enters at a deliberate re-pin); the forky pocket is confined to the desktop VM flavor — containers/headless stay trixie; N5 acceptance = semantic-agent parity vs the Ubuntu guest; the pinned Ubuntu image remains a published rollback until N5 exits |
| GNOME 50 not fully migrated in forky at pin time (or a freeze stalls it) | Fallback pocket (§7.4): CI rebuilds the missing GNOME 50 packages from experimental/Ubuntu sources into `hydrangeaos-desktop`; scope limited to the delta and retired once forky catches up |
| apt signing key compromise / repo hygiene | Key in CI secrets only, scoped publish credentials, key rotation drill in N6; images pin the key via `hydrangeaos-keyring` so a repo hijack alone can't inject packages |
| Image size creep (rust + go + caches + chromium) | Size budget asserted in CI per tier with a diff report per release; caches pre-seeded selectively (registry indexes, not the world); tiering keeps `hydrangeaos-base` small for `linux_container` cold pulls |
| hydrangeaos-init PID-1 subtleties (reaping, signal forwarding, tty) | Tiny scope by design (supervise + reap, no policy); Rust; dedicated `ContainerSandboxTests`; fallback: engine can revert to the sleep-loop keepalive per session |
| snapshot.debian.org availability/slowness in CI | CI-side mirror cache of the pinned snapshot in R2 (fetched once per release), so builds don't hammer or depend on snapshot uptime |
| R2/domain outage blocks image builds | Repo is also mirrored into a CI artifact per release; mmdebstrap can build from the `file://` pool fallback (kept from N1) |
| Node-from-NodeSource drift vs today's node:22 base | Pin the NodeSource major (22.x) in the tier meta; parity sweep covers `node --version`; agent CLIs re-verified per release |
| Four surfaces adopt at different speeds → mixed fleet | os-release + manifest make the running variant observable per session (`SessionController` logs it, as it will hydrashell's version); probe fast-path/degrade paths already handle mixed images |
