# Hydrangea C1: workspace engines into the SDK

Status: APPROVED, 2026-10-14 (proposed and decided the same day). Item C1 of
[HYDRANGEA_PLATFORM_PLAN.md](HYDRANGEA_PLATFORM_PLAN.md#track-c-workspaces-and-tracing-second-priority-c2-can-start-now).
The owner decided all eight §9 items on 2026-10-14. Six follow the recommendation. Two widen C1:
the macOS base-image (MDM) pipeline moves into the SDK (§2.3, slices M1–M3), and the hydrangeaOS
host-OS gate writer rule ships in C1 rather than C4 (§4.3, slices K1–K2). W1 and W2 are built
(§8.2). D1 (`hydrangead`) waits for this item (owner decision 2026-10-09), so the order of §8 is
chosen to unblock D1 as early as possible without breaking the app between slices.

Inputs:

- The 2026-10-08 owner decisions: container and VM engines, workspace leases and shell-to-kernel
  tracing move into the SDK; the kernel gaps close with **KVM microVMs on Linux hosts** (fallbacks:
  install hydrangeaOS as the host OS, else shell-only shown as lower coverage), a **Hyper-V utility
  VM on Windows** (the user's own WSL untouched), and **Endpoint Security in macOS VM guests**.
- The 2026-10-09 owner decisions: the [§10.9 purity gate](HYDRANGEA_SDK_DESIGN.md#109-hydrangea-purity-gate)
  is a lint on Nucleic product words (not a Foundation-only rule); `ContainerSpec.claudeHome*` is
  renamed `agentHome*`; `hydrangead` waits for C1 so it ships with the full tool set; the tool
  endpoint's generic server core moves into the SDK in D1, after C1.
- A1's workspace-exec port ([HYDRANGEA_RUNTIME_PORT.md §3.3](HYDRANGEA_RUNTIME_PORT.md)), landed as
  `HydrangeaWorkspaceExecPort` with the app adapter `NucleicWorkspaceExec`, and A2's lease
  contract ([HYDRANGEA_PLUGINS_A2_PLAN.md](HYDRANGEA_PLUGINS_A2_PLAN.md) §2.3, §3.2, decision 1).
- C3's engine-side capture items E1–E3 ([HYDRANGEA_TRACE_C3_PLAN.md](HYDRANGEA_TRACE_C3_PLAN.md)
  §7 "Waits for C1"), which wait for this item.
- The kernel gate G0–G3 ([docs/HYDRANGEAOS_KERNEL_GATE.md](../../docs/HYDRANGEAOS_KERNEL_GATE.md)),
  [docs/CONTAINER_ISOLATION.md](../../docs/CONTAINER_ISOLATION.md),
  [docs/LINUX_VM.md](../../docs/LINUX_VM.md), [docs/WINDOWS_PORT.md](../../docs/WINDOWS_PORT.md) and
  [docs/HYDRANGEAOS.md](../../docs/HYDRANGEAOS.md).

"Foundation-only" in this document means **no platform framework imports** (Containerization,
Virtualization, NIO, AppKit, `os`): a target may import `Foundation` and other Foundation-only SDK
targets (`HydrangeaProtocol`). The purity gate is a separate check, on words (§1.9).

---

## 0. What the survey found

Paths are as of `073c00d27`.

1. **The engines are about 25,000 lines in three directories.**

   | Area | Files | Lines | Biggest |
   |---|---|---|---|
   | `Sources/NucleicCore/Container/` | 12 | ~5,900 | `ContainerManager` 1,749; `ContainerEngine` 1,368; `ContainerEngine+Rootfs` 1,090 |
   | `Sources/NucleicCore/Container/Windows/` | 3 | ~820 | `WslcContainerEngine` 443 |
   | `Sources/NucleicCore/MacVM/` | 30 | ~15,400 | `MacVMEngine` 1,931; `+MDM` 1,837; `+Provision` 1,277 |
   | `Sources/NucleicCore/LinuxSupport.swift` | 1 | 433 | stubs mirroring `ContainerManager`/`MacVMManager` |
   | `Sources/NucleicCore/Runtime/NucleicWorkspaceExec.swift` | 1 | 142 | the A1 workspace-exec adapter |
   | `Sources/NucleicCore/Runtime/NucleicPlatformTools.swift` | 1 | 3,394 | the VM and container tools (A2 P3) |

2. **The mechanism/policy split already exists for containers.** `SandboxEngine`
   (`Container/SandboxEngine.swift`) is the platform-neutral mechanism surface; `ContainerEngine`
   (Apple Containerization) and `WslcContainerEngine` (Windows broker) both conform, and
   `ContainerManager` is the policy actor over it (busy ref-counts, idle timers, shared naming,
   reconcile, lifecycle barriers). The manager imports only `Foundation`, `HydrangeaCore` and `os`.
   It is portable code that has never been built on Linux, because `LinuxSupport.swift` replaces it
   with a hand-mirrored stub there.

3. **There is no such split for VMs.** `MacVMEngine` is one actor with 24 extension files. The
   generic VM mechanism (bundle, VZ configuration, boot/stop/suspend, vsock exec channel, agent
   client, Linux guest config) is interleaved with Nucleic's macOS base-image pipeline: MDM
   enrollment through the separate `NucleicMDM` module (`MacVMEngine+MDM*.swift`), consent and
   policy grants driven by Vision OCR, quiet notifications, app and package installs. It reads
   `MacVMSettings` (UserDefaults) 96 times across ~35 keys.

4. **The vendored Containerization is already half-portable.** `LinuxContainer` is generic over the
   `VirtualMachineManager` and `VirtualMachineInstance` protocols
   (`third_party/containerization/Sources/Containerization/VirtualMachine*.swift`). Only the VZ
   conformers (`VZVirtualMachineInstance`, `VZVirtualMachineManager`, `VmnetNetwork`,
   `VsockListener`'s Darwin leg) are behind `#if os(macOS)`. Because `VminitdCore` depends on the
   `Containerization` target, that target **already compiles on Linux** (it is how the guest
   `vminitd` is built). So the host-side `Vminitd` gRPC client, `LinuxContainer`, `LinuxProcess` and
   the gate RPCs (`HydrangeaGate.swift`, vendored patch #21) can run on a Linux host the moment a
   non-VZ `VirtualMachineManager` exists. This is the fact §4 builds on.

5. **Engine code reads product state directly.** By symbol (counts in the three engine files):
   `ProjectSandbox.*` 13, `ContainerServiceSettings.*` 9, `CommandInterceptor.*` 7 (the hydrashell
   policy install, the agent lockdown, the git/gh shim installer), `HydrangeaGateCoordinator.shared`
   4, `GitHubCredentialStore.loadToken()` 1, plus `ContainerSpawnPhaseHooks.shared`, which is
   defined in `Claude/ClaudeCodeBackend.swift:248`. `ContainerEngine.exec` finds the session by
   sniffing `NUCLEIC_SESSION_ID` in the child env to bind the gate subject.

6. **Guest ABI literals are product-named.** `/run/nucleic/control.sock`,
   `/run/nucleic/proxy.sock`, `/opt/nucleic/control-bridge.js`, `NUCLEIC_PROXY_BRIDGE_*`,
   `NUCLEIC_GIT_HOOK_*`/`NUCLEIC_GH_*`, the guest agent `nucleic-linux-agent` on vsock port 2035, the
   `nucleic-<short>`/`nucleic-scr-`/`nucleic-mac-`/`nucleic-lin-` names, the `Nucleic/containers` and
   `Nucleic/macvms` storage roots, and the kernel package `nucleic-kernel`. Several are baked into
   published images (hydrangeaOS agent image, the v7 rollback image), so they cannot simply change.

7. **Everything reaches the engines through `AppStore` or `NucleicPlatformTools`.** `AppStore` makes
   about 75 distinct calls into `containerManager`/`macVMManager` (§2.4). The engines are built
   twice, in `Sources/NucleicApp/NucleicApp.swift:104,135` and
   `Sources/NucleicCore/NucleicHeadless.swift:92-106`, and the wslc engine a third time in
   `Sources/nucleic-hostd/Hostd.swift:53`. The gate is wired by `AppStore.activateHydrangeaGate()`
   (`AppStore+HydrangeaGate.swift:17`).

8. **The presence-side profile already exists.** `AppStore.localEnvironmentProfile()`
   (`AppStore+EnvironmentProfile.swift`) builds the wire `EnvironmentProfile` from VM admission and a
   container count. C1 does not change the wire; it moves the producer.

---

## 1. The portable model: `HydrangeaWorkspaces`

### 1.1 Targets

```
HydrangeaProtocol ─┬─ HydrangeaWorkspaces ──────────────┬─ HydrangeaWorkspacesDarwin  (#if os(macOS))
                   │   model, engine protocols, the     │     Containerization + Virtualization
                   │   portable managers, gate core     ├─ HydrangeaWorkspacesLinux   (#if os(Linux))
                   │                                    │     Containerization (Linux-compilable part)
                   └─ HydrangeaRuntime ─────────────────┤     + cloud-hypervisor driver
                       (ports; @_exported import        └─ HydrangeaWorkspacesWindows (#if os(Windows))
                        HydrangeaWorkspaces)                  broker client only
                              │
                              └─ HydrangeaWorkspaceRuntime  the exec-port adapter (§5.1)
```

| Target | Imports | Builds on | Notes |
|---|---|---|---|
| `HydrangeaWorkspaces` | `Foundation`, `HydrangeaProtocol`, `HydrangeaCore` (portable logging shim only) | all | Foundation-only, gated by an import allowlist (§1.9) |
| `HydrangeaWorkspacesDarwin` | the above, `Containerization`, `ContainerizationOCI`, `ContainerizationExtras`, `NIOPosix`, `Virtualization` | macOS | sources wrapped in `#if os(macOS)`; consumers depend on it with `.when(platforms: [.macOS])` |
| `HydrangeaWorkspacesLinux` | `HydrangeaWorkspaces`, `Containerization`, `ContainerizationOCI`, `NIOPosix` | Linux | `#if os(Linux)`; no Darwin frameworks |
| `HydrangeaWorkspacesWindows` | `HydrangeaWorkspaces`, `HydrangeaProtocol` | Windows | the broker client; no Containerization (it does not build on Windows) |
| `HydrangeaWorkspaceRuntime` | `HydrangeaRuntime`, `HydrangeaWorkspaces` | all | implements `HydrangeaWorkspaceExecPort` over a `WorkspaceHost` |
| `HydrangeaWorkspacesMDM` | `Foundation`, the crypto it uses today; `Network` behind `#if canImport(Network)` | all (server: macOS) | today's `NucleicMDM` module, renamed and de-branded (§2.3, M1) |

`HydrangeaWorkspacesDarwin` also gains `MacOSBase/`, the macOS base-image pipeline (§2.3, M3).

**As built (W1, 2026-10-14).** `HydrangeaWorkspaces` depends on `HydrangeaProtocol` only, and
`HydrangeaRuntime` depends on it and re-exports it (`@_exported import HydrangeaWorkspaces` in
`HydrangeaRuntime/Workspace/ContainerSpec.swift`). `ContainerSpec`, `ProcessHandle`, `StdinMode`
and the four workspace values `WorkspaceUser`, `WorkspaceResourceSample`, `WorkspaceExitDiagnosis`
and `WorkspaceRunAttachment` moved down verbatim, so no importer of `HydrangeaRuntime` changed. It
does not depend on `HydrangeaCore` yet: the portable logging shim arrives with the first actor that
logs (W3/W5).

**Name rule while the app keeps its types.** A module that imports both `NucleicCore` and
`HydrangeaRuntime` must never see two public types with one name, so until the slice that moves an
app type, the SDK's version carries a `Workspace` prefix and the moving slice turns the app type into
a typealias of it:

| App type today | SDK type (W1) | Aliased in |
|---|---|---|
| `GuestOS` | `WorkspaceGuestOS` (same raw values) | D4 |
| `SandboxDNSProbe` | `WorkspaceDNSProbe` | W5 |
| `HydrangeaGateMode` | `WorkspaceGateMode` (same raw values, so the setting's stored strings do not change) | W3 |
| `ContainerResourceSample`, `MacVMResourceSample` | `WorkspaceUsageSample` (`WorkspaceResourceSample` is the moved memory-only exit sample) | D2, D4 |
| `ContainerDownloadProgress`, `ImageUpdateStatus` | `WorkspaceDownloadProgress`, `WorkspaceImageUpdateStatus` | D2 |
| `ContainerEngine.ControlPlaneProbe` | `WorkspaceControlPlaneProbe` | D2 |

`hydrangea/Package.swift` gains `.package(path: "third_party/containerization")`. The app already
reaches the same path (`Package.swift:263`), so SwiftPM sees one package identity. The app's direct
dependency is dropped in the last Darwin slice (§8, D4).

**Cost on Linux.** `HydrangeaWorkspacesLinux` pulls grpc-swift-2, swift-nio, swift-crypto,
async-http-client and zstd into the SDK's Linux graph. The pure SDK targets do not depend on it, so
the existing `swift test` legs still build only what they use. `hydrangead` links it.

`ProcessHandle` (today `HydrangeaRuntime/Process/ProcessHandle.swift`, Foundation-only) moves down
into `HydrangeaWorkspaces`, because engines return it. `HydrangeaRuntime` re-exports
`HydrangeaWorkspaces`, so plugin sources that say `ContainerSpec` or `ProcessHandle` keep compiling
unchanged.

### 1.2 Workspace classes

```swift
/// What kind of place a process runs in. The role decides privilege, gate subjects and lifetime;
/// the engine that serves it is the host's business.
public enum WorkspaceClass: String, Sendable, Codable, CaseIterable {
    case host               // the host itself (host_exec, host-placed runs)
    case sessionContainer   // one session's own Linux container (per-session sandbox)
    case controlContainer   // a shared Linux container that several sessions exec into
    case scratchContainer   // an agent-created throwaway box (linux_container); root inside
    case macOSVM            // a macOS guest (Virtualization; Apple silicon only)
    case linuxVM            // a full Linux guest with a desktop (computer use)
}
```

| Class | Agent privilege | Gate subject | Lifetime | Wire class (`EnvironmentProfile`, RUNNER §4.1) |
|---|---|---|---|---|
| `host` | the host user | none (no kernel control) | process | — |
| `sessionContainer` | uid from spec, no caps, `no_new_privs` | the session's lock identity | idle-stopped, removed with the session | `linuxContainer` |
| `controlContainer` | same, per exec | per exec, by lock identity | ref-counted across sessions | `linuxContainer` |
| `scratchContainer` | root (AgentContainerPrivilege) | observed; lock-enforced on shared worktree/git mounts | scratch retention window | `linuxContainer` |
| `macOSVM` | the guest's agent user | none until C4's ES client | idle suspend, done reap | `macVM` |
| `linuxVM` | the guest's agent user | hydrangeaOS gate after C4 | idle suspend, done reap | `linuxVM` |

A `windowsVM` class is not in C1. RUNNER §4.1 names it as a Hyper-V guest a Windows member serves;
it is additive later and needs nothing from this model beyond a new case.

### 1.3 Profile

```swift
/// What this host's engines can serve. Built by the WorkspaceHost from its engines' probes; the
/// host turns it into the wire EnvironmentProfile for presence (no wire change in C1).
public struct WorkspaceHostProfile: Sendable, Equatable {
    public struct ClassOffer: Sendable, Equatable {
        public let workspaceClass: WorkspaceClass
        public let engine: WorkspaceEngineKind      // opaque: "darwin.containerization", "linux.cloudHypervisor", ...
        public let nativeArchitectures: [String]    // "arm64", "x86_64"
        public let emulatedArchitectures: [String]
        public let capacity: Int?                   // nil = unbounded by policy
        public let inUse: Int
        public let coverage: HydrangeaTraceCoverage  // C3 §6 facets this engine can deliver
        public let kernelGate: WorkspaceGateAvailability  // .available, .unavailable(reason), .notApplicable
    }
    public let offers: [ClassOffer]
    public let unavailable: [WorkspaceClass: String]  // class → actionable reason ("requires Apple silicon", "no /dev/kvm")
}
```

`coverage` reuses `HydrangeaTraceCoverage` from `HydrangeaProtocol/Trace` so C3, C4 and the UI agree
on one vocabulary. `localEnvironmentProfile()` moves into the SDK as
`WorkspaceHost.environmentProfile()`; the app keeps only the memory-pressure and expose-by-default
inputs, which it passes in. *As built (D6, 2026-10-18):* `environmentProfile(inputs:
WorkspaceEnvironmentInputs)` is a `WorkspaceHost` requirement (the SDK default counts the running
containers from `inventory(.containers)` and lists no VM class); the app's host reads the VM
admission and the container count and folds them with the unchanged pure
`AppStore.environmentProfile(admission:…)`, and `localEnvironmentProfile()` only builds the inputs.

### 1.4 Spec

```swift
public enum WorkspaceSpec: Sendable, Equatable {
    case host
    case container(ContainerSpec)   // session, control or scratch, by ContainerSpec.role
    case vm(VMSpec)                 // macOS or Linux guest
}
```

**`ContainerSpec` moves** from `HydrangeaRuntime/Workspace/ContainerSpec.swift` into
`HydrangeaWorkspaces`. W1 moved it verbatim; A2 P6 had already done the `agentHome*` rename. The
other changes below land with the slice whose engine first reads them (D1 for `relayedSockets`,
`extensions` and `role`; D2 for the guest-contract statics), all source-compatible for the app
through deprecated accessors in an app extension:

| Today | After C1 | Why |
|---|---|---|
| `claudeHomeStaging`, `claudeHomeWritable` | `agentHomeStaging`, `agentHomeWritable` | owner-approved rename. If A2 P6 lands first it has done this; C1's W1 then only moves the file |
| `controlSocketHostPath`, `proxySocketHostPath` | `relayedSockets: [RelayedSocket]` (`name`, `hostPath`, `guestPath`) | A2 §3.2; one mechanism for any number of host sockets |
| `static controlSocketGuestPath`, `controlBridgePort`, `proxySocketGuestPath`, `proxyBridgePort` | values on `WorkspaceGuestContract` (§1.8) | guest ABI is host-supplied, not SDK literals |
| `installGitInterceptor`, `installCloudflared` | `extensions: WorkspaceExtensions` (typed bag, like `RunExtensions`) | product provisioning; read by the host's provisioner (§2.2) |
| — | `role: WorkspaceClass` (`.sessionContainer`, `.controlContainer`, `.scratchContainer`) | privilege and gate policy derive from it instead of from `runAsUID != nil` |
| `hydrangeaosAgentUID` | unchanged | hydrangeaOS is SDK-owned |
| `mergingEnvironment`, `renamed`, `withEnvironment(merging:)` | unchanged (one memberwise copy helper replaces the three hand-written copies) | |

**`VMSpec`** is `MacVMSpec` renamed and generalized: `guestOS` (`macOS`/`linux`), `mounts`
(the existing `Mount` with `recreateHostPath`/`guestPath`), `cpus`, `memoryGiB`, `diskGiB`,
`baseImage: VMBaseImageRef`, `display: VMDisplay?`, `idleTimeout`. `MacVMSpec` stays as an app
typealias until the last caller is renamed. `GuestOS` moves with it as `WorkspaceGuestOS` (§1.1 name
rule). As built in W1, `VMSpec` also carries `workdir`, `env` and `guestUser` because today's
`MacVMSpec` has them, and `display` is `VMDisplay?` with `nil` meaning an exec-only guest (today's
`computerUse == false`).

### 1.5 Exec

```swift
public struct WorkspaceExec: Sendable {
    public var argv: [String]                  // argv[0] is the executable
    public var env: [String: String]
    public var workdir: String
    public var user: WorkspaceUser?            // nil → the workspace's default (spec role)
    public var memoryLimitBytes: UInt64?
    public var stdin: ProcessSpec.StdinMode
    /// Who this exec is for. Replaces the NUCLEIC_SESSION_ID env sniff (gate binding, trace)
    /// and ContainerSpawnPhaseHooks' env key (spawn diagnostics).
    public var attribution: WorkspaceExecAttribution?
    public var onPhase: (@Sendable (WorkspaceExecPhase) -> Void)?  // reserving, dialing, started
}

public struct WorkspaceExecAttribution: Sendable, Hashable {
    public let sessionID: SessionID
    public let spawnAttemptID: String?
}
```

The exec result is `any ProcessHandle` (unchanged protocol). `runCapturing` keeps its shape as a
convenience over `exec`. A maintenance exec (seeding, probes) passes `attribution: nil` and is never
bound to a session subject, which is today's rule expressed as a type instead of an env convention.

### 1.6 Lease

A **local** lease is today's ref-count made explicit. `ContainerManager.ensureRunning` /
`finished(name:)` and `MacVMManager`'s busy/done marks become:

```swift
public struct WorkspaceLease: Sendable, Hashable, Codable {
    public let id: UUID
    public let workspace: WorkspaceID          // logical name + class
    public let physicalName: String            // randomized for shared control containers
    public let generation: UInt64              // engine generation; a restart bumps it
    public let owner: SessionID
    public let ownerGeneration: UInt64?        // the session fence (C5 carries it across hosts)
    public let acquiredAt: Date
}

public protocol WorkspaceLeasing: Sendable {
    func acquire(_ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?)
        async throws -> WorkspaceLease
    func release(_ lease: WorkspaceLease) async
    func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
        -> WorkspaceRunAttachment?
}
```

C1 ships only local leases. The type is `Codable` and carries the owner generation so that C5's
`EnvironmentLease` (`envOpen`/`envExec`/`envRelease`) can wrap it without reshaping it: a remote lease
is a local lease on the serving host plus a wire handle. Background-wait pins
(`holdForBackgroundWait`) become a second lease kind, `.pin`, so a monitor's hold and a turn's hold
are counted the same way.

### 1.7 Policy

```swift
public struct WorkspacePolicy: Sendable, Equatable {
    public var lifecycle: Lifecycle        // idle timeouts per class, done-reap grace, scratch retention
    public var capacity: Capacity          // max concurrent VMs per guest OS and in total, queue timeout
    public var resources: Resources        // per-class cpus/memory defaults, per-exec memory cap in shared containers
    public var memory: MemoryReclaim       // the balloon policy (today ContainerServiceSettings.memoryManagement)
    public var privilege: Privilege        // agent execs: no caps + no_new_privs; scratch: root
    public var gate: WorkspaceGatePolicy   // mode + projection inputs
    public var images: Images              // auto-check image updates, prefetch on launch
}

public struct WorkspaceGatePolicy: Sendable, Equatable {
    public var mode: WorkspaceGateMode     // off | observe | enforce (the app's HydrangeaGateMode aliases it in W3)
    public var observeScratchSharedMounts: Bool  // owner-approved: scratch boxes are observed and lock-enforced on worktree/git mounts
    public var execPushBudget: Duration    // 1.5 s today, fail-open
    public var lockDebounce: Duration      // 50 ms today
}
```

Policy is a **value** the host passes and may replace at any time (`WorkspaceHost.update(policy:)`).
The app builds it from `ContainerServiceSettings`/`MacVMSettings`; `hydrangead` from its config file.
Engines never read UserDefaults.

What is **not** a value is a decision that needs product state. Those are delegate calls (§5.4):
which done session's VM to evict, which sessions are active for reconcile, which lock identity a
session maps to.

### 1.8 Naming, artifacts and the guest contract

Three host-supplied values replace every product literal in §0.6:

```swift
public struct WorkspaceNaming: Sendable, Equatable {
    public let prefix: String          // app: "nucleic"
    public let channelSuffix: String   // app: ContainerManager.channelSuffix ("", "-beta", ...)
    public let nonReleaseSuffixes: [String]
    // derived: sessionContainer(for:), scratchPrefix(for:), sharedControl(for: BackendID?),
    // vm(for:os:), owns(_:) — today's ContainerManager/MacVMManager statics, same output
}

public struct WorkspaceArtifacts: Sendable, Equatable {
    public var defaultImage: String    // app: ProjectSandbox.defaultImage
    public var kernel: String          // hydrangeaOS kernel package (§7.1)
    public var initfs: String          // vminit image (§7.1)
    public var storageRoot: URL        // app: locations.containers
    public var vmStorageRoot: URL      // app: the macvms root
}

public struct WorkspaceGuestContract: Sendable, Equatable {
    public var controlSocketGuestPath: String   // app: "/run/nucleic/control.sock"
    public var controlBridgePort: UInt16        // 9099
    public var controlBridgeGuestPath: String   // "/opt/nucleic/control-bridge.js"
    public var bridgeEnv: [String: String]      // NUCLEIC_PROXY_BRIDGE_* today, per relayed socket
    public var vmAgentPort: UInt32              // 2035
}
```

The app's values equal today's bytes exactly, so no published image changes. A future hydrangeaOS
image may ship a neutral contract (`/run/hydrangea/…`); the host then selects it per image. That is
not in C1.

### 1.9 Purity and portability gates

- **Words** (owner decision 2026-10-14, §9 item 3). `tools/hydrangea-purity/check.py` applies the
  brand stem `nucleic`, until now applied only to `hydrangea/Plugins` (`PLUGIN_BRAND_STEMS`), to
  every directory under `hydrangea/Sources` and `hydrangea/Tests` whose name starts with
  `HydrangeaWorkspace`. That prefix covers `HydrangeaWorkspaces*`, `HydrangeaWorkspaceRuntime`,
  `HydrangeaWorkspacesMDM` and their test targets. The check runs on the path, so the rule also covers
  workspace targets that do not exist yet. These are new roots with a zero baseline, so every hit is
  a new hit and fails. Built in W2. The design stems (`orchestra`, `nvrsion`, …)
  apply everywhere as today. One consequence is designed in: the gate projection's
  `orchestraLockOwner` provider becomes `lockIdentity(of:)` (it is only a comment mention today, which
  the lint ignores, but the provider name must stay neutral).
- **Imports.** A second rule in the same script: files under `HydrangeaWorkspaces/` and
  `HydrangeaWorkspaceRuntime/` may import only `Foundation`, `HydrangeaProtocol`, `HydrangeaCore`,
  `HydrangeaRuntime` (runtime adapter only) and `HydrangeaWorkspaces`. `import os` is replaced by the
  `#if canImport(os)` + `PortableLogging.swift` shim pattern already used by `HydrangeaLockFence`.
  Not built yet: W1's files import only `Foundation` and `HydrangeaProtocol`, and the rule is its own
  slice (W2b) with tests in `test_check.py`.
- **Platform targets** (`…Darwin`, `…Linux`, `…Windows`) are word-gated too, but import-free.
- **Not a word hit:** `ghcr.io/blakeslee-research/…` pins and `hydrangeaos` names. **Is a word hit:**
  `nucleic-kernel`, which is why §7.1 renames the gate kernel package. So is the deployed initfs tag
  `vminit:0.34.0-nucleic5` (and `-nucleic6`/`-nucleic7`). The SDK therefore cannot hold today's pins:
  `HydrangeaOSPins` lands only with neutral references (§7.1), and until then the host supplies every
  pin through `WorkspaceArtifacts`.

### 1.10 The engine protocols

`SandboxEngine` is the template. It is generalized, not replaced, so `WslcContainerEngine` keeps
conforming with a rename only.

```swift
/// Every engine, whatever it serves.
public protocol WorkspaceEngine: Sendable {
    var kind: WorkspaceEngineKind { get }
    /// What this engine can serve on this machine right now; cheap, no I/O beyond a stat or two.
    func probe() async -> [WorkspaceHostProfile.ClassOffer]
    var localStorageRoot: URL? { get }
    func reconcileDisk(keep: WorkspaceKeepSet) async
    func reclaimMemoryNow() async
    func stopAllForRelocation() async
    /// Engine-side observation (C3 E1). Nil sink = no tracing.
    func setObservationSink(_ sink: (any WorkspaceObservationSink)?) async
}

/// Linux containers: today's SandboxEngine, renamed, minus the product calls.
public protocol ContainerWorkspaceEngine: WorkspaceEngine {
    func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted  // name, gateway, generation, control channel
    func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle
    func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
        async -> (exitCode: Int32, output: String)?
    func stop(name: String) async
    @discardableResult func restart(name: String) async -> Bool
    @discardableResult func remove(name: String) async -> Bool
    func isRunning(_ name: String) async -> Bool
    func containerExists(_ name: String) async -> Bool
    func list() async -> [String]
    func sampleResourceUsage(name: String) async -> WorkspaceResourceSample?
    func currentDownloadProgress() async -> WorkspaceDownloadProgress?
    func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe
    func probeDNS(name: String, hostname: String) async -> SandboxDNSProbe
    func resetNetwork() async
    func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis
    func removeDefaultRootfs() async
    func prefetchDefaultImage() async
    func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus
    /// When the guest reaches the host's control endpoint, and how (§5.2).
    var controlChannelOrder: WorkspaceControlChannelOrder { get }
    func sessionHostGateway() async throws -> String?
    /// The kernel-gate transport for a running container, nil when this engine has none (§5.3).
    func gateTransport(name: String) async -> (any HydrangeaGateTransport)?
}

/// Full VMs (macOS and Linux guests).
public protocol VMWorkspaceEngine: WorkspaceEngine {
    func ensureRunning(_ spec: VMSpec) async throws -> WorkspaceStarted
    func exec(_ name: String, _ exec: WorkspaceExec, longRunning: VMLongRunning?) async throws
        -> any ProcessHandle
    func suspend(name: String) async throws
    func resume(name: String) async throws
    func stop(name: String) async
    func remove(name: String) async -> Bool
    func runningVMs() async -> [VMEntry]
    func changes() async -> AsyncStream<[VMEntry]>
    func sampleResourceUsage(name: String) async -> WorkspaceResourceSample?
    func baseStatus(_ os: GuestOS) async -> VMBaseStatus
    /// Computer use. Engines without a screen return nil.
    var surface: (any VMWorkspaceSurface)? { get }
}
```

`WorkspaceDownloadProgress`, `WorkspaceImageUpdateStatus`, `WorkspaceControlPlaneProbe`,
`WorkspaceResourceSample` and `WorkspaceExitDiagnosis` are the SDK homes of today's
`ContainerDownloadProgress`, `ImageUpdateStatus` (both `ControlPanel.swift`),
`ContainerEngine.ControlPlaneProbe`, `ContainerResourceSample`/`MacVMResourceSample` and
`ContainerKillDiagnosis`. The app keeps typealiases, so the Control panel does not change.

**As built (W1).** The three protocols are in `HydrangeaWorkspaces/Engine/`, with the signatures
above, apart from these changes:
- `probe()` returns a whole `WorkspaceHostProfile`, so an engine can report its `unavailable`
  reasons. `WorkspaceHostProfile.merging(_:)` combines several engines' profiles.
- The full CPU/memory/IO reading is `WorkspaceUsageSample`, because the moved
  `WorkspaceResourceSample` is the memory-only exit sample and could not change.
- The DNS probe is `WorkspaceDNSProbe`.
- `WorkspaceExitDiagnosis` is the moved value (`running` rather than `containerRunning`). D2 maps
  `ContainerKillDiagnosis` onto it.
- `ContainerWorkspaceEngine.probeDNS` keeps `SandboxEngine`'s default (a `node` `dns.lookup` over
  `runCapturing`).
- `gateTransport(name:)` arrived with `HydrangeaGateTransport` in W3, as a requirement with a nil
  default, so engines written before it still conform. Since D6 the Containerization transport
  (`LinuxContainerGateTransport`) sits in `ContainerEngine.swift` and moves with the engine.
- `controlChannelOrder` defaults to `.relayAfterStart`, `sessionHostGateway()` to nil and
  `setObservationSink` to a no-op. `surface` is `VMWorkspaceSurface`, a marker protocol for now that
  D4 fills in.
- `WorkspaceKeepSet` carries `SandboxEngine.reconcileDisk`'s two sets (`names`, `prefixes`)
  unchanged.

**The portable managers.** `ContainerManager`'s policy (ref-counts → leases, idle timers, randomized
physical names for shared containers, `pendingLifecycle`/`pendingGlobalLifecycle` barriers,
recovery, reconcile, clone reclamation) moves into `HydrangeaWorkspaces` as
**`ContainerWorkspaceManager`**. The VM half of `MacVMManager` (admission and the concurrent ceiling,
queueing, idle suspend, done reap, the registry change stream, the background log ring) moves as
**`VMWorkspaceManager`**. Both are Foundation-only and run against fakes on Linux. A **`WorkspaceHost`**
actor owns one of each plus the gate coordinator, and is the only thing a host constructs.

`VMWorkspaceSurface` is today's `MacVMSurfaceHost` split in two: the protocol (capture, input,
cursor) is SDK; the AppKit implementation over `VZVirtualMachineView` stays in the app. The surface
attach call keeps passing the VM boxed as `UncheckedSendableBox<AnyObject>`, so the protocol does not
name Virtualization.

---

## 2. Darwin: `HydrangeaWorkspacesDarwin`

### 2.1 What moves

| From `Sources/NucleicCore/` | To | Disposition |
|---|---|---|
| `Container/SandboxEngine.swift` | `HydrangeaWorkspaces/Engine/ContainerWorkspaceEngine.swift` | generalized (§1.10); `SandboxEngine` typealias in the app |
| `Container/ContainerManager.swift` | `HydrangeaWorkspaces/Container/ContainerWorkspaceManager.swift` | product parts split out first (§2.2). **Moved (W5 move, 2026-10-17)**: `git mv`, type renamed `ContainerWorkspaceManager`, portable (Windows runs it over wslc); the app keeps `typealias ContainerManager` (`#if !os(Linux)`) and `ContainerManager+Product.swift` |
| `Container/ContainerControlPlane.swift` | `HydrangeaWorkspaces/Container/WorkspaceControlPlane.swift` | over the binder port (§5.2). **Done (D6/X1, 2026-10-18):** the sequencing is `WorkspaceControlPlane.bringUp(_:order:binding:gatewayEnvironment:ensureRunning:sessionHostGateway:)` in `HydrangeaWorkspaces/Container/WorkspaceControlPlane+Container.swift` (an extension of D5's enum, which lives in `Lease/WorkspaceExecProvider.swift`), with `Ready` and a typed `BringUpFailure` whose `message` is the old wording. The app file keeps `typealias ContainerControlPlane = WorkspaceControlPlane` and the two `bringUp(spec:manager:…)` entry points, which supply the order (bind-first on Windows only), the `NUCLEIC_CONTROL_HOST`/`PORT` env names and the manager, and map a failure to `BackendError.spawnFailed` with the same text; `ApprovalServerBinder` stays app-side. No call site changed |
| `Container/ContainerEngine.swift`, `+Rootfs.swift` | `HydrangeaWorkspacesDarwin/Container/` | configuration-injected (§2.2); the git/gh shim sources stay in the app's provisioner. **Moved (W5 move)** as `ContainerizationWorkspaceEngine{,+Rootfs}.swift`, type `ContainerizationWorkspaceEngine`; the app keeps `typealias ContainerEngine` (Container/ContainerEngine+Product.swift) |
| `Container/ContainerizedProcessHandle.swift`, `MemoryBalloon.swift`, `OCIArtifact.swift` | `HydrangeaWorkspacesDarwin/Container/` | verbatim. **Moved (W5 move)**; `OCIArtifact` became `OCIBlobArtifact`, which takes the credential as a value (the app's precedence is `NucleicArtifactCredentials`, and an app `OCIArtifact` wrapper keeps the VM artifact cache's calls). Module-internal copies of `LineSplitter`, `ActivityClock` and `withTimeout` came along (ProcessOutputFraming.swift, AbandoningTimeout.swift) |
| `Container/HydrangeaGateProjection.swift`, `HydrangeaGateCoordinator.swift` | `HydrangeaWorkspaces/Gate/` | portable; `.shared` removed (§5.3) |
| `Container/HydrangeaGateContainerTransport.swift` | `HydrangeaWorkspacesDarwin/Gate/` | verbatim (it is generic over `LinuxContainer`, so Linux reuses it, §4.2). D6: the struct now sits at the end of `ContainerEngine.swift` and moves with the engine. **Moved (W5 move)** to `HydrangeaWorkspacesDarwin/Gate/LinuxContainerGateTransport.swift`. **Unified (X1, 2026-10-18):** one transport, `HydrangeaGateGuestTransport<Dialer>` in `HydrangeaWorkspaces/Gate/HydrangeaGateGuestTransport.swift`, generic over `HydrangeaGateGuestDialer` (the guest agent's two gate RPCs in SDK terms: `applyGatePolicy(HydrangeaGateWirePolicy)`, `streamGateEvents`). Each engine supplies a dialer, a ~20-line `LinuxContainer` adapter that converts to and from the vendored `GatePolicy`/`GateEvent`: `LinuxContainerGateDialer` (Darwin, same file; `LinuxContainerGateTransport` is now a typealias) and `MicroVMGateDialer` (`HydrangeaWorkspacesLinux/MicroVM/MicroVMGateTransport.swift`; `MicroVMGateTransport` is a public typealias, the old struct left `MicroVMProcessHandle.swift`). The conversion stays in the engine targets because `HydrangeaWorkspaces` must not depend on Containerization: a conditional dependency would make `#if canImport(Containerization)` true in the Linux NucleicCore build (KG `PortableTargetContainerizationCanImportHazard`). Gate goldens and fixtures unchanged |
| `Container/CommandInterceptor.swift` | **stays** | product instrumentation; reached through the provisioner port |
| `MacVM/MacVMEngine.swift`, `+Base`, `+Readiness`, `+HostPaths`, `+ShellDrain`, `+Linux{Base,Config,Provision,ArtifactCache}`, `MacVMExecChannel`, `MacVMAgentClient`, `MacVMSpec`, `MacVMBackgroundLog` | `HydrangeaWorkspacesDarwin/VM/` as `VZWorkspaceEngine` | the generic VM mechanism. **Not moved yet (2026-10-20):** it moves in one slice with the pipeline row below, because each half calls the other (§2.3.3). Its product reads go through `VMEngineSettings` and `VMGuestBranding` on the engine configuration first |
| `MacVM/MacVMManager.swift` | split: VM policy → `HydrangeaWorkspaces/VM/VMWorkspaceManager.swift`; base-image controls stay | §2.3 |
| `MacVM/MacVMSurface.swift` | protocol + key map → `HydrangeaWorkspaces/VM/`; `Notification.Name` and the AppKit side stay | |
| `MacVM/MacVMEngine+{MDM,MDMDiagnostics,MDMPolicyPass,ConsentGrant,PolicyGrants,QuietNotifications,InstallApps,InstallPackages,Computer,ComputerAgent,GitCredentials,Provision,Provision27,Reprovision}`, `MacVMPackage` | `HydrangeaWorkspacesDarwin/MacOSBase/` as `MacOSBaseImageBuilder` | **moves** (owner decision 2026-10-14). Its product inputs come through `MacOSBaseImageBranding` and `MacOSBaseImageHostPort` (§2.3, slices M2–M3) |
| `Sources/NucleicMDM/**` (module) | `HydrangeaWorkspacesMDM` | moved and de-branded (M1); the app keeps a `NucleicMDM` shim module until X1 |
| `Runtime/NucleicWorkspaceExec.swift` | `HydrangeaWorkspaceRuntime/WorkspaceExecAdapter.swift` | §5.1 |
| `LinuxSupport.swift` (container and VM stubs) | **deleted** | the real portable managers compile on Linux with an `UnavailableWorkspaceEngine` |

`MacVMEngine+Computer` and `+ComputerAgent` are listed as staying because they carry the macOS
semantic (AX) agent and OCR loops. The pixel-level computer-use path (capture and input through the
surface) is generic and moves with the engine; the exact split line is drawn in D3.

### 2.2 Container entanglements, by symbol, and the port each becomes

| Symbol (file) | What it does today | Port after C1 |
|---|---|---|
| `ProjectSandbox.defaultImage`, `.legacyImage` (`ContainerEngine+Rootfs.swift:187,322,402,434`; `ContainerEngine.swift:664`) | default image, cache GC, private-host detection | `WorkspaceArtifacts.defaultImage` |
| `ProjectSandbox.kernelImage` (`ContainerEngine.swift:493`) | kernel pull | `WorkspaceArtifacts.kernel` |
| `ContainerEngine.vminitReference` (static) | initfs pull | `WorkspaceArtifacts.initfs`; the pin moves to the SDK (§7.1) |
| `ContainerEngine.defaultStorageRoot()` → `Nucleic/containers` | storage | `WorkspaceArtifacts.storageRoot` (required; both callers already pass `locations.containers`) |
| `ContainerServiceSettings.registryUsername`, `GitHubCredentialStore.loadToken()`, `NUCLEIC_REGISTRY_TOKEN/USER` (`ContainerEngine.registryAuth`) | private registry auth | `WorkspaceRegistryCredentials` port: `credentials(forHost:) async -> (user: String, token: String)?`. App: today's precedence. `hydrangead`: the runtime credentials port |
| `NUCLEIC_KERNEL_PATH`, `NUCLEIC_KERNEL_NO_REUSE` | dev overrides | `WorkspaceArtifacts.kernelOverride: URL?`, `reuseLocalKernel: Bool`; the app maps the env vars |
| `ContainerServiceSettings.legacyShell` (seed key, `+Rootfs.swift:96`), `CommandInterceptor.hydrashellPolicyInstallScript/agentLockdownScript/hydrashellPath/installScript` (`+Rootfs.swift:267-289`), the git/gh shim sources (`+Rootfs.swift:605-1090`) | seeding a fresh clone | `WorkspaceProvisioner` port: `seed(for: ContainerSpec) -> WorkspaceSeed { recipe: String, script: String }`. The engine only runs it and keys the clone on `recipe`. App: `NucleicWorkspaceProvisioner` holding all of today's scripts |
| `ContainerServiceSettings.autoCheckImageUpdates` | launch image check | `WorkspacePolicy.images` |
| `ContainerServiceSettings.memoryManagement` (`ContainerEngine.swift:744,1254`) | balloon on/off and targets | `WorkspacePolicy.memory`; the pure target math (`Project.swift`, `target(workingSetBytes:ceilingBytes:)`) moves to `HydrangeaWorkspaces` |
| `HydrangeaGateCoordinator.shared` (`ContainerEngine.swift:915,1018`; `ContainerManager.swift:583,594`) | gate push and status | coordinator injected by `WorkspaceHost` (§5.3). Done: W3 removed `.shared`, and D6 made the coordinator a stored property of each host (`WorkspaceHost.kernelGateCoordinator`) |
| `NUCLEIC_SESSION_ID` sniff (`ContainerEngine.swift:914`) | gate binding | `WorkspaceExec.attribution` |
| `ContainerSpawnPhaseHooks.shared` + its env key (`ContainerEngine.swift:894-918`; defined `ClaudeCodeBackend.swift:248`) | spawn-phase diagnostics | `WorkspaceExec.onPhase`; the app's watchdog subscribes through the exec adapter |
| `controlBridgeGuestPath`, `NUCLEIC_PROXY_BRIDGE_*` (`ContainerEngine.swift:334,771`) | bridge start | `WorkspaceGuestContract` |
| background-activity reason "Nucleic sandbox container running" (`ContainerEngine.swift:1043`) | App Nap assertion | `WorkspaceHost` init parameter `activityReason` |
| `ContainerManager.channelSuffix`, `containerName(for:)`, `agentContainerPrefix`, `agentContainerNamePrefix`, `sharedControlContainerName`, the seven per-backend names, `ownsContainer(named:)` | naming | `WorkspaceNaming` (app values unchanged); the statics stay as app shims that read the app's naming value |
| `ContainerServiceSettings.controlPerSessionMemoryGiB` (`ContainerManager.swift:645`) | per-exec cap in shared containers | `WorkspacePolicy.resources.perExecMemoryCap` |
| the cloudflared install path (`ContainerManager.swift:597-624`) | install on demand | `WorkspaceProvisioner.onReady(spec:run:)`, keyed on `ContainerSpec.extensions` |
| `ContainerManager.updateAgentCLIs` (`:1648`) | `npm i -g` agent CLIs | stays app-side, an extension over `runCapturing` |
| `onSharedContainerRemoved` closure (`ContainerManager.init`) | release the container-scoped approval server | `WorkspaceHostDelegate.sharedWorkspaceRemoved(_:)` |
| `ControlContainerEntry`, `AgentCLIUpdateResult` (`ControlPanel.swift`) | Control panel rows | stay app-side, built from `WorkspaceInventoryEntry` |
| `containerHealthLog` (`os.Logger`) | logging | the portable logging pattern. As built (W5 move): the SDK port `WorkspaceLog` (Host/WorkspaceLog.swift; levels debug…fault, `os.Logger`'s interpolation spelling with `privacy:` accepted and ignored, a `Double` rendered `%f`), passed as the manager's `log:`; the app's `WorkspaceLog.nucleicContainerHealth` writes each line public to the same `com.nucleic` / `container.health` logger. `HydrangeaWorkspaces` gained no HydrangeaCore dependency |

**As built (W4 and D1, 2026-10-14, uncommitted).** Seams in place, no file moved, no behaviour
change intended; the 1,749-line manager was wrapped, not restructured.

Validation:
- SDK leg (Linux): HydrangeaWorkspacesTests 32 (4 new in `WorkspaceSeamTests`), 131 with
  HydrangeaRuntimeTests; purity 178/8 with zero workspace hits; convergence 549/0.
- macOS VM: the root `swift build --build-tests` and `NUCLEIC_CHANNEL=dev … nucleic-local` are
  green. The container suites (`Container|Sandbox|Reclamation|NetworkRecovery|Naming|Provision|
  HydrangeaGateKernelCache`) ran 193 tests with one failure, the known pre-existing
  `sandboxBuildGuidanceSaysSwiftUnavailableWithoutHostExec`. `ContainerNamingGoldenTests` passed
  7/7.
- Real-container e2e (`container-spike`, signed): it got through the kernel and initfs pulls from
  the configured pins, the image pull, the unpack and the clone, then failed at VM boot with
  `VZErrorDomain 2` because the VM leg has no nested virtualization (`kern.hv_support = 0`). The
  e2e is an owner step on a physical Mac (§8.1).

- **Manager (W4).** `ContainerManager.init(engine:naming:policy:delegate:provisioner:)`. Every name
  the actor derives comes from `naming` (`WorkspaceNaming`); `policy` is a provider,
  `@Sendable () -> WorkspacePolicy`, read at each decision (the per-exec cap in shared containers,
  the fallback idle timeout), because the app's settings are read live today; `WorkspaceHost` (D5)
  supplies its current value the same way. `onSharedContainerRemoved` became
  `WorkspaceHostDelegate.sharedWorkspaceRemoved(_:)`. The cloudflared memo became a generic
  per-logical-name set of settled `WorkspaceProvisioner.onReady` steps, cleared where the old memo
  was. Two internal primitives replace private-state access from the product file:
  `sharedControlInventory()` and `beginMaintenance(_:)`/`endMaintenance(_:)`.
- **Product file (W4).** `ContainerManager+Product.swift` holds `WorkspaceNaming.nucleic`, the
  channel suffix, every name static as a shim over it, `controlTypeLabel`, the logger declaration
  (subsystem `com.nucleic`), the app's `init(engine:onSharedContainerRemoved:)` (unchanged call
  sites; tests untouched), `controlContainers()`, `pruneUnusedImages(projectImages:)` and
  `updateAgentCLIs()`. It is `#if !os(Linux)`, matching where `ContainerManager.swift` compiles.
- **Policy builder (W4).** `ContainerServiceSettings.workspacePolicy()` maps the session and control
  sizes, `controlPerSessionMemoryGiB` (0 → `nil`), the memory level (field for field from
  `BalloonPolicy`), `autoCheckImageUpdates` and `kernelGateMode`. VM fields keep SDK defaults until D3.
- **Engine (D1).** `ContainerEngine(configuration:)`, with `Configuration` nested in the engine (it
  moves with it in D2): artifacts, naming (disk GC's `owns`), guest contract, provisioner, registry
  credentials, policy provider, gate, `activityReason`, `probeHostName`. The app's value is
  `.nucleic(storageRoot:)`; `ContainerEngine(storageRoot:)` stays as an app shim, so
  `NucleicHeadless`, tests and `container-spike` are unchanged. The engine conforms to
  `ContainerWorkspaceEngine` through overloads that map its app-typed readouts onto the SDK twins;
  D2's typealiases collapse them. Its native exec is `exec(_:_: WorkspaceExec)`; the app's
  env-convention `exec(name:workdir:env:argv:uid:gid:memoryLimitBytes:)` and the `SandboxEngine`
  conformance moved to `NucleicWorkspaceProvisioner.swift`, where `NucleicExecConventions` turns
  `NUCLEIC_SESSION_ID` into `attribution` and the spawn-attempt key into `onPhaseReport`.
- **Provisioner (D1).** `NucleicWorkspaceProvisioner` holds the seed script and the git/gh shim
  sources (moved verbatim), `seedRecipe` (6) and `seedRecipeStamp` (`6`, `6+legacyShell`), and the
  cloudflared ready step. The engine computes the seed once per start, keys clone reuse on its
  recipe and records it after seeding, so the recipe string is unchanged and no clone is reseeded.
- **Port shapes that differ from the table above.** `WorkspaceRegistryCredentials` is
  `credential(for reference:) -> WorkspaceRegistryCredential?`, synchronous and by reference (the
  owner-segment username fallback needs the reference, and pulls ask synchronously). The gate is
  injected as `WorkspaceExecGate` (`willStartExec`, `containerStopped`); the app's coordinator
  conforms and `.nucleic` passed `.shared` (since D6: the host's own coordinator, `host.execGate`). `WorkspaceExec` gained `onPhaseReport`
  (`WorkspaceExecPhaseReport`: phase plus engine generation, which the emergency-replacement quorum
  matches on) and the phase `.starting`; `ContainerSpawnPhaseHooks.phaseObserver(attemptID:)`
  subscribes to it. `RelayedSocket` gained `bridgeEnv` (rendered sorted, so the init command's bytes
  are today's). `WorkspacePolicy.MemoryReclaim` gained the balloon target math.
- **Deferred to D2 (found in D1).** The `ContainerSpec` reshape (`relayedSockets`, `extensions`,
  `role`) touches every spec builder outside D1's scope; the engine maps the two host-path fields
  onto the contract's `control`/`proxy` sockets meanwhile. Product strings still in the engine
  file: the kernel-pull error hints (`NUCLEIC_KERNEL_PATH`, "Settings → Git access") and doc
  comments; D2 makes the hints host-supplied before the purity lint sees the file.
- **What W5 inherits.** `ContainerManager.swift` names no product literal, setting or label, but
  still names app types: `HydrangeaGateCoordinator.shared` (attach and status; gone after W3/D6),
  `engine as? ContainerEngine` for the emergency lane and gate transport, `ContainerResourceSample`,
  `ContainerKillDiagnosis`, `ContainerDownloadProgress`, `ImageUpdateStatus`,
  `MaterializedContainerEntry`, the D2/D4 recovery types (`ContainerRestartOutcome`,
  `ContainerTurnActivityRecord`, `SpawnAttemptPhaseTimeoutEvents`, …) and `withCancellingTimeout`.
  W5 moves or aliases them, and switches the manager from `SandboxEngine` to
  `ContainerWorkspaceEngine` calls.

**As built (W5 and D2 shed steps, 2026-10-15, uncommitted).** Still no file moved and no behaviour
change intended; the manager was wrapped, not restructured. What W4 and D1 left behind is now an SDK
type, an SDK port or an app-side alias, so the two moves in the §8.2 rows are renames.

- **Manager (W5).** `ContainerManager` stores `any ContainerWorkspaceEngine` and calls only that
  protocol. The designated init is `init(engine:naming:policy:delegate:provisioner:gate:spawnTimeouts:)`.
  The app's `init(engine: any SandboxEngine, onSharedContainerRemoved:)` is unchanged at every call
  site: it passes `ContainerEngine` natively and wraps any other `SandboxEngine` (the wslc engine,
  the test fakes) in `SandboxEngineWorkspaceAdapter` (ContainerManager+Product.swift). What each
  inherited item became:
  - `HydrangeaGateCoordinator.shared` and the `as? ContainerEngine` gate-transport cast became the
    SDK port `ContainerGateAttachment.containerStarted(_:physicalName:)`. The app implements it as
    `NucleicKernelGateAttachment` over its engine (still `kind: .session`). `kernelGateStatus(name:)`
    moved to the product file over an internal `physicalName(of:)`. Both waited for W3 to become
    `gateTransport(name:)` plus an injected coordinator. D6 finished this: the attachment is the
    SDK's `HydrangeaGateEngineAttachment` (`NucleicKernelGateAttachment` remains as an alias), and
    `kernelGateStatus` asks the coordinator of the manager's engine.
  - The `as? ContainerEngine` emergency-lane casts became `as? any ContainerEmergencyLane`, an SDK
    protocol refining `ContainerWorkspaceEngine` (`emergencyGeneration`, `freshChannelPing`,
    `requestEmergencyStop`, `waitForEmergencyStop`, `retireEmergencyGeneration`). `ContainerEngine`
    conforms, and the `#if canImport(Containerization)` legs in the manager are gone. An engine
    without a lane falls into the old non-Darwin branch.
  - `SpawnAttemptPhaseTimeoutEvents.shared` became the SDK port `ContainerSpawnTimeoutSource`
    (`ContainerSpawnTimeoutEvent`, with the phase as a string). The app's `NucleicSpawnTimeoutSource`
    relays the backend's stream.
  - The recovery vocabulary (`ContainerEmergencyGeneration`, `ContainerAttachedRunRegistration`,
    `ContainerRestartOutcome`, `ContainerTurnActivityKind`/`Record`, `ContainerGenerationEvidence`,
    `FreshChannelPingResult`) and `withCancellingTimeout` moved to
    `HydrangeaWorkspaces/Container/ContainerRecovery.swift` with their names and fields unchanged.
    No app twin remains, so the §1.1 name rule needed no prefix.
  - `MaterializedContainerEntry` is the SDK's `WorkspaceInventoryEntry`, aliased in the app.
  - The readouts: the manager returns `WorkspaceUsageSample`, `WorkspaceDownloadProgress`,
    `WorkspaceImageUpdateStatus` and `WorkspaceControlPlaneProbe`, all identical to the app names
    through D2's aliases. The exit post-mortem is `diagnoseExit(name:) -> WorkspaceExitDiagnosis`.
    The app's `diagnoseContainerKill(name:)` maps it back in the product file, and the mapping is
    lossless because both engines report a memory-only sample with CPU 0.
  - The env-convention `exec(name:workdir:env:argv:uid:gid:)` moved to the product file over the
    manager's `exec(_:_: WorkspaceExec)`, which owns the shared-container memory cap.
    `NucleicExecConventions.sandboxArguments(for:)` inverts the conventions for adapted engines,
    putting the spawn-attempt key back in their env.
  - `WorkspaceNaming.nucleic` moved to the new ContainerSpecBuilders.swift, which compiles on
    every platform.

  Still app-named in the manager: `containerHealthLog`, the `os` logger declared in the product
  file. It waits for the portable logging shim.
- **Spec reshape (D2).** The SDK `ContainerSpec` stores three new fields in place of
  `installGitInterceptor`, `installCloudflared`, `controlSocketHostPath` and `proxySocketHostPath`:
  - `role: WorkspaceClass`, default `.sessionContainer`;
  - `relayedSockets: [RelayedSocket]`, each a `name` and a `hostPath`;
  - `extensions: WorkspaceExtensions`, a typed bag whose default values are not stored.

  A relayed socket carries no guest path. The engine pairs each one by name with the guest
  contract's socket, so the image ABI has one source. One private copy helper replaces the three
  hand-written copies. Every app builder (SessionController, NucleicPlatformTools, container-spike,
  the tests) compiles unchanged through ContainerSpecBuilders.swift, whose pieces are:
  - the legacy init, with a frozen signature (A2's SessionController edits target it);
  - the four accessors;
  - the keys `InstallGitInterceptor` and `InstallCloudflared`.

  The legacy init derives `role` from `WorkspaceNaming.containerRole(ofLogicalName:)` (new, SDK):
  shared control, scratch, else session. Swift resolves a builder that names none of the legacy labels
  to the SDK init (the overload with fewer defaulted parameters), which gives `.sessionContainer`
  whatever the name; nothing reads `role` yet. The engine builds the init command's bridge env and
  `config.sockets` from the relays in contract order, so the bytes are the same.
- **Engine (D2).** The kernel-pull failure messages are `Configuration.kernelPullHints`
  (`KernelPullHints`, two closures over the reference): `.generic` is the default and `.nucleic`
  holds today's bytes, pinned. ContainerEngine.swift and +Rootfs.swift now hold no brand-stem token
  outside comments. The doc comments that named `NUCLEIC_KERNEL_*` and `.nucleic(...)` are neutral
  too.
- **Readout typealiases (D2).** These overloads collapsed: `ContainerResourceSample` =
  `WorkspaceUsageSample`, `ContainerDownloadProgress` = `WorkspaceDownloadProgress` (the app keeps
  `label`/`byteDetail` in an extension), `ImageUpdateStatus` = `WorkspaceImageUpdateStatus`,
  `ContainerEngine.ControlPlaneProbe` = `WorkspaceControlPlaneProbe`, and `SandboxDNSProbe` =
  `WorkspaceDNSProbe` (the §1.1 table put that one in W5). The LinuxSupport mirrors alias the same
  types, so Windows (which compiles the real manager) sees one type. One side effect: on Linux and
  Windows, `ContainerResourceSample` now clamps CPU to 0…100, as Darwin always did.
  `ContainerKillDiagnosis` stays an app struct, because its full-reading `sample` feeds the app's
  kill messages; it moved to NucleicWorkspaceProvisioner.swift. The engine's native `diagnoseKill`
  returns `WorkspaceExitDiagnosis`, and the `SandboxEngine` conformance maps it.
  `ContainerEngine` now implements `probeDNS` itself, because both protocols default it.
- **Doc links (D2).** MCPApprovalServer.swift and CommandInterceptor.swift link to
  `NucleicWorkspaceProvisioner`'s shim sources, `seed(for:)` and `seedRecipeStamp`.
- **Left for the moves.**
  - The four guest-ABI statics stay in `HydrangeaRuntime/Workspace/ContainerSpec.swift`. They are
    still read by `WorkspaceGuestContract.nucleic` and by the backend, control-plane, tool-endpoint
    and wslc code.
  - The `SandboxEngine` protocol itself stays, for the wslc engine and the fakes, until N1 and the
    fake migration.
  - D5 builds `WorkspaceHost` over these ports.

Validation (W5 and D2):
- **SDK leg (Linux scratch).** Run against HEAD plus only this slice's files, because sibling slices
  had test targets mid-edit in the shared tree. HydrangeaWorkspacesTests ran 38 tests in 7 suites:
  the new `Container recovery ports (C1 W5)` suite, the reshaped spec test, and the extensions and
  role tests. With HydrangeaRuntimeTests the total is 141 in 23 suites, all passing. Purity is
  unchanged at 178 / 8 UNCLASSIFIED, with zero hits under the workspace roots. Convergence is 549/0
  and the protocol-abi corpora are byte-identical.
- **NucleicCoreTests additions.** `ContainerNamingGoldenTests` gains three tests, with every existing
  pin left unchanged:
  - `kernelPullHintsArePinned`;
  - `legacySpecBuilderDerivesRoleAndRelays`, covering the three naming shapes, the relays, the
    flags, the physical rename and SDK-init resolution;
  - `adaptedEnginesSeeTheEnvConventionsBack`.
- **Darwin: unverified.** The macOS VM was at the host's VM cap for 45 minutes (12 attempts,
  `VZErrorDomain 6`). The commands to run, from a VM-local copy with `GIT_CONFIG_COUNT=0`,
  `GIT_SSH_COMMAND` unset and `-j 2`:
  - the root `swift build --build-tests`;
  - `NUCLEIC_CHANNEL=dev swift build --product nucleic-local`;
  - `swift test --skip-build --filter 'Container|Sandbox|Reclamation|NetworkRecovery|Naming|Provision|HydrangeaGateKernelCache|Seam'`.

  The bar is W4/D1's: 193 tests, and only the known
  `sandboxBuildGuidanceSaysSwiftUnavailableWithoutHostExec` failure. The real-container e2e stays
  an owner step.
- **Windows: unverified** (owner hardware). The LinuxSupport aliases keep the real manager's readout
  types identical there.
- **Linux app type-check (the `nucleicd` leg, as a stand-in until Darwin runs).**
  `NUCLEIC_CHANNEL=dev swift build --target NucleicCore` completes, run against HEAD plus this slice.
  It covers the legacy builder, the LinuxSupport/ControlPanel/SandboxEngine aliases, the provisioner,
  and SessionController and NucleicPlatformTools through the legacy init. It printed no warnings
  from these files. HEAD itself does not build NucleicCore on Linux:
  - `MacVM/MacVMEngine+QuietNotifications.swift` imports `os` unguarded;
  - `MCP/Client/MCPHTTPTransport.swift` uses `URLSession.bytes`.

  Both were stubbed in the temporary copy only. They are not this slice's, but D5's Linux app leg
  needs them fixed.

### 2.3 VM entanglements, by symbol

| Symbol | Port after C1 |
|---|---|
| `MacVMSettings.vmCPUs`, `vmMemoryGiB`, `baseDiskGiB`, `defaultVM*` | `WorkspacePolicy.resources`. As built (D4 groundwork, 2026-10-20): `VMEngineSettings.hardware` on the engine configuration; the prebuilt-base, restore-image, Linux-artifact, debug, carry and bundled-app reads are the same port (§2.3.3) |
| `maxConcurrentVMs`, `maxConcurrentTotalVMs`, `vmQueueTimeoutSeconds`, `doneReapGraceSeconds`, `defaultIdleTimeoutSeconds` | `WorkspacePolicy.capacity` / `.lifecycle` |
| `sshUser`, `defaultSSHUser`, `agentPassword` | `VMGuestCredentials` (a host-supplied value; the password stays where the app keeps it and is passed in) |
| `basePrebuiltPath`, `linuxBasePrebuiltPath`, `linuxKernelURL`, `linuxInitrdURL`, `linuxRootfsURL/Image`, `linuxModulesManifestURL`, `restoreImageURL/Path`, `defaultLinuxOSVersion` | `VMBaseImageRef` / `WorkspaceArtifacts` |
| `selectedPackageIDs`, `bundledAppPaths` | `MacOSBaseImageHostPort.packageSelection()` / `.bundledApps()` |
| `pendingBaseCarry*`, `policyLane`, `holdBaseOnMDMFailure*` | `MacOSBaseBuildOptions`, a value the host passes with each build |
| `linuxBaseBuildDebug*` | a `VMBaseImageRef` build option |
| `MacVMManager.setEvictionPolicy` (`AppStore.swift:4661`) | `WorkspaceHostDelegate.rankEvictableVMs(_:)` |
| `MacVMManager.setSurfaceHost` (`AppStore.swift:7031`) | `WorkspaceHost.setSurface(_:)`, app implementation unchanged |
| `setBaseProvisionObserver`, `presentOperatorAssist` (`AppStore.swift:7205,7287`) | `WorkspaceHostDelegate.presentVM(_:visible:reason:)` |
| `MacVMManager.vmName`, `linuxVMName` (read `ContainerManager.channelSuffix`) | `WorkspaceNaming.vm(for:os:)` |
| `MacVMEngine.defaultStorageRoot` → `Nucleic/macvms` | `WorkspaceArtifacts.vmStorageRoot` |
| `buildBaseImage`, `deleteBaseImage`, `revalidateBaseMDMPolicy`, `forceCancelBaseWork`, `installAppsIntoBase`, `installPackagesIntoBase`, `reprovisionStaleBaseImagesIfNeeded`, `baseMaintenanceVM` | `VMBaseImageProvisioner` port; the SDK's `MacOSBaseImageBuilder` implements it for macOS guests (M3) |

**Decision (owner, 2026-10-14): the macOS base-image (MDM) pipeline moves into the SDK in C1.**
The plan had recommended keeping it in Nucleic. The owner chose to move it so that a `hydrangead` Mac
can build its own macOS base rather than only boot one an app built. The engine still needs only a
ready bundle (`VMBaseImageProvisioner.readyBase(for: .macOS) -> VMBundleRef?`); what changes is
that the provisioner behind it is SDK code. The **Linux** guest base build (`+LinuxBase`,
`+LinuxProvision`, `+LinuxArtifactCache`) moves with the engine as before.

#### 2.3.1 The port surface for what the host supplies

The pipeline reads three kinds of product input today: brand strings baked into what it writes, the
user's choices and secrets, and UI hand-offs. Each becomes host-supplied:

```swift
/// Every string the pipeline writes into a guest or a profile that names the product. Nucleic's
/// value reproduces today's literals byte for byte (§2.3.2); hydrangead uses neutral ones.
public struct MacOSBaseImageBranding: Sendable, Equatable, Codable {
    public var mdmServerDNSName: String           // app: "mdm.nucleic.internal"
    public var mdmPort: Int                       // 8443
    public var organization: String               // "Nucleic" (CA subject, profile org, UAMDM prompt)
    public var deviceName: String                 // "Nucleic macOS Guest"
    public var rootCACommonName: String           // "Nucleic MDM Root CA"
    public var signingCommonName: String          // "Nucleic Profile Signing"
    public var deviceIdentityCommonName: String   // "Nucleic Managed Device"
    public var enrollmentProfileIdentifier: String  // "xyz.blakeslee.nucleic.mdm.enroll"
    public var payloadDisplayNames: [String: String]  // keyed by payload role
    public var artifactFileNames: [String: String]    // "nucleic-mdm-ca.cer", "nucleic-mdm-enroll.mobileconfig", ...
    public var generatedFileHeader: String          // "# Nucleic common-package installer ..."
}

/// The user's choices, secrets and UI. Implemented by the app (NucleicMacOSBaseHost) or hydrangead.
public protocol MacOSBaseImageHostPort: Sendable {
    func guestCredentials() async throws -> VMGuestCredentials       // agent user + password (keychain)
    func authorizedKeys() async -> [String]                         // host SSH public key(s)
    func packageSelection() async -> [MacOSBasePackage]             // Settings → Common packages
    func bundledApps() async -> [URL]                               // apps copied into the base
    func gitCredentials() async -> WorkspaceGitCredentials?         // GitHubCredentialStore today
    func identityStore() -> any MDMIdentityStore                     // persisted CA + topic per base, under vmStorageRoot
    func presentVM(_ name: String, visible: Bool, reason: String) async  // UAMDM approval, operator assist
}
```

- **Apple-account and MDM specifics.** No step signs in to an Apple account today. UAMDM approval,
  and any future step that needs the user's Apple account, is an operator-assist hand-off through
  `presentVM`. The MDM identity (CA, topic, device identity) is persisted per base by the
  `identityStore`, under the host's `vmStorageRoot` as today. It is never regenerated by the move.
- **Per-build options** (`policyLane`, `holdBaseOnMDMFailure*`, `pendingBaseCarry*`,
  `linuxBaseBuildDebug*`) are a `MacOSBaseBuildOptions` value passed with each build, not a port
  call.
- **Vision OCR** (consent and policy grants) and the semantic AX agent stay in the moved code. They
  are Darwin frameworks inside `HydrangeaWorkspacesDarwin`, behind `#if os(macOS)` like the rest.

**As built (M1, 2026-10-15, uncommitted).** The three types live in
`HydrangeaWorkspaces/VM/MacOSBase/` with these differences from the sketch above:

- `MacOSBaseImageBranding` uses typed nested values instead of dictionaries:
  `payloadDisplayNames` is `PayloadDisplayNames { profile, rootCertificate, deviceIdentity,
  management }` and `artifactFileNames` is `ArtifactFileNames { caCertificate, enrollmentProfile,
  enrollScript, deviceIdentityPKCS12 }`. The capture found four more chosen strings, which became
  fields: `enrollmentProfileDescription`, `pkcs12FriendlyName` (both PKCS#12 bags, and the label of
  the keychain item an import creates), `enrollScriptHeader` (the comment line after the shebang),
  and `packageInstallerHeader` (the plan's `generatedFileHeader`; unused until M2). There are no
  defaults and no SDK-side value; the app's `MacOSBaseImageBranding.nucleic` lives in the
  `NucleicMDM` shim.
- `MacOSBaseImageHostPort` is as sketched, except `guestCredentials()` returns
  `MacOSBaseGuestCredentials { user, password }` (password required). D3 added
  `VMGuestCredentials { user, password? }` for the engine at the same time; a later slice (M2 at the
  latest) unifies the two. `WorkspaceGitCredentials { guestDirectory, files, environment }` carries
  what `MacVMEngine+GitCredentials` stages today. `MacOSBasePackage { id, name, installScript }` is
  the installable projection of the app's `MacVMPackage`. `MDMIdentityStore` stores the controller's
  opaque persisted state (`Data`) keyed by base bundle URL.
- `MacOSBaseBuildOptions { policyLane (.datastore | .mdm), holdBaseOnMDMFailure,
  carryForwardAppPaths, carryForwardPackageIDs }`. `linuxBaseBuildDebug*` is not in it: it belongs
  to the Linux base build, which moves with the engine.
- The MDM module takes the branding explicitly: `MDMServerController` stores it
  (`makeFresh(branding:config:now:)`, `init(…, branding:, …)`, `init(persisted:branding:)`,
  `loadPersistedState(from:branding:)`, `artifactFileNames` instead of the static `Artifact`
  enum); `MDMConfiguration.generate(branding:port:topicUUID:)`;
  `MDMCertificateAuthority.generate(branding:)`; `issueDeviceCertificate(fromCSR:fallbackCommonName:)`;
  `MDMDeviceIdentity.issue(from:branding:)` and `pkcs12(friendlyName:)`;
  `MDMEnrollmentProfile.make(…, branding:, uuids:)`; `PKCS12.export(…, friendlyName:)`;
  `MDMProfileSigner.sign(profile:using:branding:)`. `NucleicMDMServer` is `MDMServer`, which takes
  an `identityLabel` for its TLS identity's import. The persisted `mdm-state.json` format is
  unchanged, and a loaded base keeps its own persisted server name, port, topic, organization and
  device name whatever the branding says.
- The app gains `NucleicMacOSBaseImageHost` (`Sources/NucleicCore/MacVM/`, macOS only): package
  selection and bundled apps from `MacVMSettings`, `BundleMDMIdentityStore` over each bundle's
  `mdm-state.json`, `MacOSBaseBuildOptions.nucleicCurrent()`, and closures for the three answers the
  engine owns today (agent password, host SSH key, managed-git staging) and for `presentVM`. Nothing
  calls it yet; M2 wires it.

**As built (M2, 2026-10-16, uncommitted).** Seams in place, no behaviour change; the pipeline files
stay `extension MacVMEngine` until M3 moves them.

- **Branding is passed explicitly.** `MacVMEngine.baseImageBranding` (= `.nucleic`, in
  `NucleicMacOSBaseImageHost.swift`) is the one app-side choice. `+MDM` passes it to
  `makeFresh(branding:)` and `loadPersistedState(from:branding:)`, reads staged names from
  `controller.artifactFileNames` and the CA's common name from `controller.branding`, derives the
  enrollment row (`payloadDisplayNames.profile`) from it, and `uamdmApprovalAction(in:profile:branding:)`
  recognizes the review sheet by `payloadDisplayNames.management` / `organization` instead of
  literals. `+Provision`'s `minimalAgentBootstrapScript(user:branding:)` names the staged CA root
  and its keychain common name from it (`minimalAgentCACertName` is gone) and the package installer
  takes its header. `+MDMDiagnostics` had only stale `NucleicMDMServer` comments.
- **The shim is the re-export plus `MacOSBaseImageBranding.nucleic`** (86 → 42 lines):
  `makeFresh()`, `loadPersistedState(from:)`, `MDMConfiguration.generate(port:…)`, `.Artifact` and
  the `NucleicMDMServer` alias are removed; `mdm-spike` passes `.nucleic` explicitly.
- **`MacVMPackage.installShell(for: [MacOSBasePackage], header:)`** is the installer; the
  `forIDs:` form maps the catalog and defaults the header to `.nucleic`'s `packageInstallerHeader`.
- **`MacOSBaseGuestCredentials` is a typealias of `VMGuestCredentials`** (`user`, `password?`): one
  type, no field lost; the port's contract is that a base build's host returns a password.
- **`NucleicMacOSBaseImageHost` is wired** through `MacVMEngine.baseImageHost` (nonisolated):
  credentials = `configuration.guestCredentials().user` + the engine's `resolveAgentPassword()`;
  authorized keys `[]` (the control plane is vsock, there is no host SSH key); git =
  `MacVMEngine.stagedGitCredentials()`, the host-side staging `gitCredentialEnv(name:)` does, read
  back as `WorkspaceGitCredentials`; `presentVM` = a computer-use VM's operator-assist viewer or a
  base surface's observer window. `provisionBase` reads its package selection through it, and
  `installMinimalAgent`/`provisionBase` read the account through `configuration.guestCredentials()`.
  `policyLane`, bundled apps and the carry lists still come from `MacVMSettings` (M3, with
  `MacOSBaseBuildOptions`), and `resolveAgentPassword()` (`+Provision27`) still reads
  `MacVMSettings.agentPassword`.
- **One pass is on `VMBaseMaintenance`**: `installAppsIntoBase` boots, waits, streams, shuts down
  and stops through the protocol. It needed one defaulted requirement,
  `runMaintenance(_:command:workdir:env:stdin:stdinTimeout:)` (default throws
  `VMMaintenanceError.unsupported`), implemented by the engine over the same stdin pump the
  live-clone copy uses (`pumpStdinAndDrain`). The pass still sets `baseAppInstalling` and the App
  Nap assertion itself, since the maintenance boot does neither. Behaviour difference: a
  `makeConfiguration` failure is now reported as "could not boot the base image: …" like a start
  failure. No surface capture/input was added; the HID passes wait for M3 (see the M2 row).

#### 2.3.2 Nucleic keeps producing the same image

A macOS base image is not bit-reproducible: the installer stamps dates and UUIDs, so two builds of
unchanged code already differ. The guarantee is therefore on **every byte the pipeline chooses**:
the provisioner scripts, the enrollment and policy profiles (before signing), the CA and device
subjects, the package installer script, the quiet-notification plist, the consent-grant targets
and the artifact file names.

- **Before anything moves**, M1 captures a golden corpus from today's app code,
  `hydrangea/fixtures/macos-base/v1/`. Each file is generated with a fixed clock, fixed UUIDs and a
  fixed test CA, so signing is deterministic.
- **After each of M1–M3**, a test renders the same inputs through the SDK with
  `MacOSBaseImageBranding.nucleic` (an app-side constant) and the app's host port fakes, and
  compares byte for byte. Any difference fails the slice.
- **The base stamp is unchanged.** `reprovisionStaleBaseImagesIfNeeded` keys staleness on the
  provisioner recipe version, and that string moves verbatim. No existing base is rebuilt or
  re-enrolled because of the move, and a live clone's Mode B pushes still match the topic and
  `Mdm-Signature` baked into its profile.
- **`hydrangead`** uses neutral branding. Its bases differ from the app's only in the strings above.
  It cannot share a base with an app on the same Mac: the identity stores differ, as the storage
  roots already do.

**As built (M1, 2026-10-15, uncommitted).** The corpus was captured from the unmodified
`NucleicMDM` sources (a scratch package over them, before the `git mv`) and holds 11 files, about
16 KB (`README.md` lists them). It differs from the plan in one deliberate way, approved by the
supervisor:

- **No fixed test CA, and no key material at all.** `hydrangea/` is subtree-synced through gitleaks
  and trufflehog (`.gitea/workflows/subtree-sync.yml`), so a committed CA private key would trip the
  scanners on the public repository. The CA is generated fresh at the fixed clock instead, and the
  outputs that carry key-dependent bytes are normalized before comparison: the CA certificate, the
  device PKCS#12 and its password become `PLACEHOLDER:` values in the enrollment profile and the
  persisted-state shape; the trust-settings fingerprint key is replaced; certificates are pinned by
  subject (text and DER), issuer, validity offsets from the clock, serial length, signature
  algorithm and extension shape rather than by their DER; the PKCS#12's friendly names are
  extracted. Every chosen byte is still pinned. Signing needs no determinism today because the
  enrollment profile is staged unsigned.
- **Two tests split the check.** The SDK's `MacOSBaseGoldenCorpusTests` (gated directory, so it
  holds no brand string) renders all MDM files from the corpus's own `branding.json` and compares
  byte for byte; a second case renders with a neutral branding and finds none of the corpus's brand
  strings in any output, so no literal survives in the module. The app's `MacOSBaseImageGoldenTests`
  pins that `MacOSBaseImageBranding.nucleic` encodes to exactly `branding.json`, that the pre-move
  entry points the app still calls (`MDMServerController.makeFresh()`, `.Artifact.*`,
  `MDMConfiguration.generate(port:)`) render the corpus bytes, the base stamp
  (`macOSProvisioningRecipe` 20, `linuxProvisioningRecipe` 3, unchanged) and the common-package
  catalog. Regeneration is opt-in: `HYDRANGEA_UPDATE_MACOS_BASE_FIXTURES=1` for the SDK files,
  `NUCLEIC_UPDATE_MACOS_BASE_FIXTURES=1` for the app's (`branding.json`, `base-stamp.json`,
  `common-packages.json`, and the shared files it checks).
- **The SDK pins swift-certificates 1.19.3**, the root's version, in `hydrangea/Package.resolved`;
  the certificate descriptions in `certificates.json` come from that version.

**As built (M2, 2026-10-16, uncommitted).** Eleven app-owned files join the corpus (README lists
them): `provision-bootstrap.sh` and `provision-bootstrap-remount.sh`, `minimal-agent-bootstrap.sh`,
`minimal-agent-launch-agent.plist`, `provisioner-names.json`, `package-installer.sh` (two synthetic
packages; the shipped catalog has nothing installable), `mdm-policy-vmagent-pppc.json` (the PPPC
grants after the designated-requirement rewrite, as JSON because the rewrite re-serializes the
plist), `quiet-notifications.mobileconfig` (queued byte for byte), `quiet-notifications-remote-body.txt`,
`consent-grant-targets.json` (approval and recovery lexicons, Device Management pane ids, the
enrollment row, TCC services, consent share and surface names) and `pipeline-resources.json`
(SHA-256 of the five shipped guest scripts and profiles). No key material. With the macOS VM leg
disabled, they were rendered on Linux from HEAD's own source text (the string functions and
constants extracted verbatim and compiled in a scratch program), and the same extraction over the
post-M2 sources rendered identical bytes; `MacOSBaseImageGoldenTests` re-renders them through the
real code on Darwin. The app test dropped M1's source-text check of the installer header. Base stamp
unchanged (macOS recipe 20, Linux 3).

#### 2.3.3 The D4+M3 move brief (written 2026-10-20)

The VM engine and the base pipeline move **together, in one slice**, after the host-data
groundwork (D4 row). Three facts make this a single slice, and also a slice that cannot be done
blind:

- Core engine files call functions the pipeline extensions define, and the pipeline extensions read
  engine internals. A cross-module `extension MacVMEngine` sees only public members, and SDK code
  cannot call app code, so every `extension MacVMEngine` file has to leave at once.
- Not one of these files type-checks on Linux (Virtualization, AppKit, Vision and CoreGraphics; the
  root manifest excludes them off macOS).
- **Requirement: an iterative Darwin loop.** Plan for about eight single-target type-checks
  (`GIT_CONFIG_COUNT=0 swift build --build-system native --target HydrangeaWorkspacesDarwin`, then
  `--target NucleicCore`, errors only), followed by the final `--build-tests` run and the filter
  below. The SDK target has to compile before any app-side error shows up, so two builds cannot
  converge. Dispatch the move only when the owner can sit with the approvals, or when a macOS VM
  leg is allowed.

**Files (31, by `git mv` into `hydrangea/Sources/HydrangeaWorkspacesDarwin/`).**

- `VM/`: `MacVMEngine.swift` (type `VZWorkspaceEngine`, with the app keeping
  `typealias MacVMEngine`), `+Base`, `+Readiness`, `+HostPaths`, `+ShellDrain`, `+Workspace` (the
  wrapper is dropped once the readout aliases collapse it), `+LinuxBase`, `+LinuxConfig`,
  `+LinuxProvision`, `+LinuxArtifactCache`, `MacVMExecChannel`, `MacVMAgentClient`,
  `MacVMBackgroundLog`, `MacVMSpec`, the protocol and key-map half of `MacVMSurface`, and
  `NucleicVMBaseImageProvisioner` (renamed: it is generic over `ensureBaseBundle`).
- `MacOSBase/`: `+MDM`, `+MDMDiagnostics`, `+MDMPolicyPass`, `+ConsentGrant`, `+PolicyGrants`,
  `+QuietNotifications`, `+InstallApps`, `+InstallPackages`, `+Computer`, `+ComputerAgent`,
  `+GitCredentials`, `+Provision`, `+Provision27`, `+Reprovision`, and `MacVMPackage`'s installer.
- **Stay in the app:** `MacVMManager.swift` (its VM-policy half splits later),
  `MacVMManager+Product.swift` (gains the `MacVMEngine`/`MacVMInstance`/`MacVMSpec` aliases and a
  `MacVMSpec` convenience init with the `MacVMSettings` defaults), `NucleicMacOSBaseImageHost.swift`
  (gains `MacOSBaseImageBranding.nucleic` from the shim), `MacVMWorkspaceExecProvider.swift`,
  `NucleicVMHostData.swift`, `MacVMPackage`'s catalog, `MacVMSurface`'s `Notification.Name` and
  AppKit side.
- **Manifests:** root `Package.swift` drops the 25 `MacVM/` excludes it no longer needs and the
  `NucleicMDM` target. `hydrangea/Package.swift` gives `HydrangeaWorkspacesDarwin` a `Virtualization`
  linker setting and `HydrangeaWorkspacesMDM`. `mdm-spike` and `MacOSBaseImageGoldenTests` import
  `HydrangeaWorkspacesMDM` plus the app's `.nucleic`. `LinuxSupport.swift`'s VM mirrors are unchanged.

**Literals → host data (about 130 non-comment hits; every target field exists after the
groundwork).** `B` = `configuration.guestBranding` (`VMGuestBranding`), `S` =
`configuration.settings` (`VMEngineSettings`), `M` = the host's `MacOSBaseImageBranding`.

| Literal class (files) | Field |
|---|---|
| `Logger(subsystem: "com.nucleic", …)` (`+Readiness`, `+HostPaths`, `+GitCredentials`, `+ConsentGrant`, `+Provision`, `+PolicyGrants`, `+QuietNotifications`, `+MDMPolicyPass`; `macvmLog` in `+Product`) | `B.logSubsystem`, or the W5 `WorkspaceLog` port as the container engine did |
| `NucleicVMAgent.app`, `/Applications/…`, `…/Contents/MacOS/NucleicVMAgent` (`+Provision` ×20, `+ConsentGrant` ×3) | `B.agent.appBundleName` / `.installedAppPath` / `.executablePath` |
| `xyz.blakeslee.nucleic.vmagent` and `….plist`, `/Library/LaunchAgents/….plist` (`+Provision` ×10, `+MDM`, `+ConsentGrant`) | `B.agent.bundleIdentifier` / `.launchAgentPlistName` / `.launchAgentPlistPath` |
| `/tmp/nucleic-vmagent.log` (`+Provision` ×2, `+ConsentGrant`) | `B.agent.logPath` |
| sudoers `nucleic-agent` (`+Provision` ×2) and `"Nucleic Agent"` | `B.agent.sudoersFileName`, `B.agent.accountFullName` |
| `/mnt/nucleic`, `/var/lib/nucleic` (state; done in `+LinuxProvision`), `/tmp/.nucleic-git`, Linux desktop user `nucleic` (`+HostPaths`, `+LinuxProvision`, `+GitCredentials`, `+Computer`) | `B.guestPaths.*` |
| `nucleicshare`, `nucleicprov` (`+LinuxConfig`) | `B.shareTags.linuxShare` / `.linuxProvision` |
| `nucleic-mount-<i>`, `nucleic-provision` and `/Volumes/nucleic-provision`, `nucleic-consent` (`+HostPaths`, `+Provision`, `+MDMPolicyPass`, `+ConsentGrant`) | `B.macOSMountTag(index:)`, `B.provisionShareName`/`.provisionMountPoint`, `B.fileName("consent")` |
| generated names: `nucleic-bootstrap.sh`, `nucleic-mdm-trust-admin.plist`, `nucleic-vmagent-fda.mobileconfig`, `nucleic-suppress-notifications.mobileconfig`, `nucleic-{firstboot,modsetup,bootdebug}.service`/`.sh`, `nucleic-debug`, `nucleic-bootstrap-<digest>.cpio.gz`, `nucleic-readiness-probe`, `[nucleic-modsetup]`/`[nucleic-bootdebug]` markers, the MDM lexicon word `nucleic` | `B.fileName(_:)` |
| temp names: host `nucleic-vmgit-`, `-consent-`, `-mdm-policy-`, `-minimal-agent-`, `-provision-`; guest `/tmp/nucleic-shot-$$.jpg`, `/tmp/nucleic-ident-XXXXXX`, keychain password `nucleic-probe` | `B.fileName(_:)` |
| `NUCLEIC_READY_{WORKSPACE,HYDRASHELL,EXEC}`, `NUCLEIC_GIT_EOF_`, `__NUCLEIC_PKG_OK__`, `NUCLEIC_{VMAGENT_CSREQ_HEX,REQUIRE_CSREQ,POLICY_GRANTS_VERIFY_ONLY,AGENT_USER,AGENT_PW,PROVISION_NO_SHUTDOWN,PROVISION_SHARE}` | `B.marker(_:)` (the shipped guest scripts read the same names) |
| `"Nucleic"` in messages and reports: the suspend-hardware message (`MacVMSpec`), the debug-report title (done), the consent-probe text | `B.productName` |
| `"the Nucleic MDM root"`, the consent OCR probe word `"Nucleic"` | `M.organization` |
| `nucleic.macvm.policyLane=mdm` hint, `holdBaseOnMDMFailureKey`, `linuxBaseBuildDebugKey`, `linuxRootfsURLKey` | `S.keys.*` (the last two done) |
| host asset locations `macvm/NucleicVMAgent.app` (bundle resource), `guest/NucleicVMAgent/dist/…`, `guest/linux-base/provision/…`, `NUCLEIC_LINUX_ASSETS` | a host asset-locator closure on `Configuration` (new in the move; it returns the same URLs) |
| VZ queue label `xyz.blakeslee.nucleic.macvm.` | `Configuration.queueLabelPrefix`, made required, with the pipeline's `MacVMInstance(...)` calls passing it |
| `import NucleicMDM` (`+MDM`, `+MDMDiagnostics`, `+Provision`, `MacVMPackage`, `NucleicMacOSBaseImageHost`) and `MacOSBaseImageBranding.nucleic` | `import HydrangeaWorkspacesMDM` plus `WorkspaceHost.macOSBaseImageBranding` (the M3 routing entry); the shim retires |

**Settings reads → `S` (the remaining ~55, all in the pipeline or in static or default contexts).**
`vmCPUs`/`vmMemoryGiB` → `S.hardware.cpus`/`.memoryGiB`; `sshUser` →
`configuration.guestCredentials().user`; `agentPassword` → `S.storedAgentPassword`; `policyLane`,
`holdBaseOnMDMFailure` and the carry lists → `S.baseBuildOptions`; `bundledAppPaths` →
`S.bundledAppPaths`; `MacVMPackage` selection → `MacOSBaseImageHostPort.packageSelection()`;
`OCIArtifact` (`+LinuxArtifactCache`, `+LinuxBase`) → `OCIBlobArtifact` plus a
`Configuration.artifactCredentials` like the container engine's, which retires the app's `OCIArtifact`
wrapper and, if nothing else uses it, the `ContainerError` alias. `MacVMSpec`'s init defaults
(`defaultVMCPUs`, `defaultVMMemoryGiB`, `defaultIdleTimeoutSeconds`, `defaultSSHUser`) become
required parameters, with the app keeping a defaulted convenience init.

**Public surface (measured 2026-10-20).** Outside the moving files, 25 files reference them: the
four staying MacVM files, `NucleicApp.swift`, `Panels/MacVMComputerSurface.swift`,
`SettingsView.swift`, `AppStore.swift`, `CommandInterceptor.swift`, `NucleicWorkspaceHost.swift`,
`NucleicWorkspaceProvisioner.swift`, `LinuxSupport.swift`, `NucleicHeadless.swift`, `Project.swift`,
`NucleicPlatformTools.swift`, `StorageDomain.swift`, `macvm-spike` (2) and 7 test files.

- They use about 230 distinct engine members. Most of them come from tests, as static helpers:
  `uamdmApprovalAction`, `hostPathRecreationScript`, `ocrFold`, `fuzzyEquals`,
  `baseStatusReadyForRecipe`, `validatedMDMGateway`, `normalizedBrowserURL` and the computer-use
  command builders. Those need `@testable import HydrangeaWorkspacesDarwin` in the tests, not
  `public`.
- The product call sites need `public`. Lifecycle: `ensureRunning`, `run`, `exec`, `stop`,
  `suspend`, `resume`, `restart`, `remove`, `isRunning`, `runningVMs`, `changes`,
  `sampleResourceUsage`, `reconcileDisk`. Base: `buildBaseImage`, `buildLinuxBaseImage`,
  `deleteBaseImage`, `deleteLinuxBaseImage`, `currentBaseStatus`, `currentLinuxBaseStatus`,
  `currentBaseProgress`, `currentBaseBuildGuest`, `baseImageOSVersion`, `forceCancelBaseWork`,
  `revalidateBaseMDMPolicy`, `installAppsIntoBase`, `installPackagesIntoBase`,
  `reprovisionStaleBaseIfNeeded`, `baseMaintenanceVM`. Surface: `setSurfaceHost`,
  `setBaseProvisionObserver`, `presentOperatorAssist`, `captureScreen*`, `performComputerAction`,
  `setEvictionRanker`, `admission`, `admissionChanges`. Plus `takeRestoreFailure`, `backgroundLog`,
  `resetBackgroundLog`, `configuration`, the store directories `StorageDomain` measures, and the
  types `MacVMSpec`, `MacVMBaseStatus`, `MacVMBaseProgress`, `MacVMBundle`, `MacVMError`,
  `MacVMAdmission`, `MacVMLogLine`, `MacVMSurfaceHost`, `MacVMKeyMap`, `MacVMAgentWire`'s replies,
  `MacVMSavedStateManifest`.
- `MacVMManager` calls 53 engine members, all methods or lets, never the actor's stored registry.
  Beyond the lists above, these also become public: `vmExists`, `isPaused`, `storageRoot`,
  `retainedInstanceNames`, `holdsRestorableState`, `contendedVMs`, `drainShellEvents`,
  `installApps`, `installPackages`, `baseImageHost` and `baseImageProvisioner`.

**Validation for the move.** Darwin root `--build-tests` green; filter
`MacVM|Naming|MacOSBaseImage|Container|Sandbox|Provision|HydrangeaGate|Seam|WorkspaceHost|GateGolden|Control|MDM`
with `MacVMNamingGoldenTests`, `MacOSBaseImageGoldenTests` (the corpus re-rendered through the moved
code), `ContainerNamingGoldenTests` and `GateGoldenTests` unchanged; `nucleic-local`, `macvm-spike`
and `mdm-spike` build; purity 180 / 8 or lower with zero hits under the workspace roots; corpora
byte-identical; convergence 549/0. A base build with UAMDM and a `mac_vm_computer` screenshot of a
clone remain owner steps.

**Guest-agent rename (decided 2026-10-21; part of this move, not a separate slice).** The macOS VM
guest agent moves from `NucleicVMAgent` and `xyz.blakeslee.nucleic.vmagent` to
`xyz.blakeslee.hydrangea.vmagent`. Its Endpoint Security system extension becomes
`xyz.blakeslee.hydrangea.vmagent.<segment>` (suggested `.es`; see the platform plan's decisions). The
rename rides this move because the agent's branding values are routed through `VMGuestBranding` here,
and every base image is rebuilt, with its TCC grants re-keyed, at the same point. Files in this move:
- `VMGuestBranding` values for the Nucleic host (`NucleicVMHostData.swift`) and for `hydrangead`: the
  agent app name, bundle identifier, launch-agent plist name and install path.
- `guest/NucleicVMAgent` package and its `Info.plist` (bundle identifier and the extension's identifier).
- The launch-agent plist (label, file name, and its `/Library/LaunchAgents/` path).
- `scripts/build-vm-agent.sh`, `scripts/provision-macos-guest.sh` and `scripts/macvm-policy-grants.sh`
  (the PPPC grants are keyed by bundle identifier).
- `MacOSBaseImageGoldenTests`, regenerated deliberately in the same change as the rename: the corpus
  files that carry the identifiers (`mdm-policy-vmagent-pppc.json` and `minimal-agent-launch-agent.plist`,
  §2.3.2) are re-captured from the renamed sources and the diff is reviewed as the rename. This is the
  only corpus change the move makes; the byte-identical check above holds for everything else.

**Base-image rebuild and TCC.** A base image built before the rename keeps the old identifiers, so none
is patched in place. Each base is rebuilt once after the rename, and its TCC grants (PPPC and the
consent and Full Disk Access approvals) are re-keyed to the new identifiers in that rebuild. The UAMDM
base build follows the rename and stays an owner step, because the approvals need the owner present.

**SystemExtensions pre-approval (2026-10-21).** The UAMDM base image also carries a SystemExtensions
pre-approval payload (an MDM system-extension policy entry) for the guest's Endpoint Security extension,
so the extension is allowed on first boot without a prompt. The entry names team `L7UDTQ6F5W` and the
extension's bundle ID, `xyz.blakeslee.hydrangea.vmagent.<segment>` (suggested `.es`). Approval is often
development-only first, so the development-approved stage serves the real-guest acceptance and Developer ID
distribution is re-applied for separately. Until the grant, macOS guests keep shell coverage (platform
plan C4). The payload goes into the same owner-present base build as the UAMDM approval.

**As built (D4+M3, 2026-10-23 to 2026-10-25; commits b083c061a, 0193ea591, 6c538403c, cc7dda657,
158530712, 71c795c8a, 7dd31b447, 67a4ee704).** The move ran as nine steps, each Darwin-green before
the next, with 13 host approvals. Four corrections to the brief above shaped it:

- **Portable types stay portable.** `MacVMSpec`, `MacVMBackgroundLog`, the protocol and key-map
  half of `MacVMSurface` (`Point` is `VMSurfacePoint`), `UncheckedSendableBox` and
  `MacVMMaintenanceInfo` went to `HydrangeaWorkspaces/VM/Engine/`, not the Darwin target, because
  the Linux build uses them. `MacVMPackage`'s installer is `HydrangeaWorkspaces/VM/MacOSBase/
  MacOSBasePackageInstaller.swift`. The spec's hardware, idle-timeout and account defaults are
  required; the app keeps a defaulted init in `MacVM/MacVMValues+Product.swift`, with `GuestOS`,
  `MacVMResourceSample` and `Point` aliases. Its parameters are Optional, so it never has the SDK
  init's exact signature.
- **`MDMOrchestrationError` is `MDMBringUpError`** (the old name holds the gated `orchestra` stem).
  The app keeps `MacVMEngine.MDMOrchestrationError` as an alias.
- **The rename changed 7 corpus files, not 2**, and recipe 21 is what forces the one rebuild.
- **The ES extension has no code yet**, so its ID is recorded, not wired (see below).

The engine is `VZWorkspaceEngine` in `HydrangeaWorkspacesDarwin`: `VM/` holds the core, the exec
channel, the agent client and `VZBaseImageProvisioner` (formerly `NucleicVMBaseImageProvisioner`);
`MacOSBase/` holds the pipeline. Every file is `#if os(macOS)`, with scoped imports of
`HydrangeaRuntime.withTimeout` and `.ActivityClock`. The target gains `HydrangeaWorkspacesMDM`,
`HydrangeaCore` and the Virtualization framework.

- **Configuration.** Every product value on `VZWorkspaceEngine.Configuration` is required (queue
  prefix, settings, `guestBranding`, `baseImageBranding`). Four host ports are new:
  - `basePackages`, the installable catalog;
  - `assetLocator`, `(HostAsset) -> [URL]` for the provisioners, the agent, hydrashell, the MDM
    profile directories and the Linux asset tree;
  - `artifactCredentials`, through `OCIBlobArtifact` (the app's `OCIArtifact` wrapper is gone);
  - `baseImageHost`, `(VZWorkspaceEngine) -> any MacOSBaseImageHostPort`, through which guest git
    credentials now arrive.
- **Statics take branding.** Static helpers take the guest and base-image branding explicitly.
  Loggers are instance loggers over `logSubsystem`. Share tags, readiness markers and temp names
  come from `VMGuestBranding`.
- **What the app keeps.** `MacVM/VZWorkspaceEngine+Product.swift` (the `MacVMEngine`,
  `MacVMBundle`, `MacVMWorkspaceEngineError` and `NucleicVMBaseImageProvisioner` aliases),
  `MacVM/NucleicVMHostAssets.swift` (the bundle and dev-tree lookups, verbatim) and
  `MacVMEngine.nucleicBaseImageHost(engine:)`.
- **Gates.** The 27 moved files scan clean: purity is 180 / 8 with 0 hits under the workspace roots
  and 641 files scanned. Convergence is 549/0, the protocol-ABI corpora 541/541.
- **Agent identity.** The agent is `HydrangeaVMAgent.app`, `xyz.blakeslee.hydrangea.vmagent`, with
  `/Library/LaunchAgents/xyz.blakeslee.hydrangea.vmagent.plist` and `/tmp/hydrangea-vmagent.log`
  (`guest/NucleicVMAgent` keeps its directory). `macOSProvisioningRecipe` is 21. A clone records
  the recipe it was cut under; a macOS clone with an older recipe, or none, is re-cut on its next
  boot (`cloneIsStale(_:os:)`).
- **Corpus.** Regenerated deliberately: `base-stamp.json`, `mdm-policy-vmagent-pppc.json`,
  `minimal-agent-bootstrap.sh`, `minimal-agent-launch-agent.plist`, both `provision-bootstrap`
  scripts and `pipeline-resources.json`. No other byte moved.
- **ES extension.** Reserved as `xyz.blakeslee.hydrangea.vmagent.es` (team `L7UDTQ6F5W`). Its MDM
  system-extension policy builder and payload are deferred to C4.
- **NucleicMDM.** The shim is retired. `MacOSBaseImageBranding.nucleic` lives in
  `NucleicMacOSBaseImageHost.swift`, compiled on every platform.
- **Validation (correction).** Steps 2a to 5 were first reported from `swift test --skip-build`,
  which used the default build system's stale bundle under `.build/out/Products/Debug`. A native
  re-run at the step-5 commit (`swift test --build-system native --skip-build`) passed 559 tests in
  75 suites. Every later run is native. The final run passed filter F with 561 tests in 75 suites,
  plus the SDK's Darwin, MDM and VM suites (20 tests). `nucleic-local`, `macvm-spike` and
  `mdm-spike` build, and so does `scripts/build-vm-agent.sh`.
- **Owner steps.** A UAMDM base build under recipe 21, with the owner present for the approvals;
  the SystemExtensions pre-approval payload is still deferred to C4. And a `mac_vm_computer`
  screenshot of a clone on a physical Mac.
- **Left.** The Darwin and microVM process-handle twins, and splitting `MacVMManager`'s VM half
  into `VMWorkspaceManager`.

### 2.4 `AppStore` entanglements, by symbol

| `AppStore` site | Today | After C1 |
|---|---|---|
| `NucleicApp.swift:104,135`, `NucleicHeadless.swift:92-106` | build `ContainerEngine`/`ContainerManager`/`MacVMManager` (twice) | one `WorkspaceHost.make(configuration:delegate:)` call, shared by both |
| `activateHydrangeaGate()` (`AppStore+HydrangeaGate.swift:17`) | installs `HydrangeaGateProviders` on `.shared` | `WorkspaceHost.gate.install(providers)`. As built (W3, D6): installs `NucleicGateDelegate` into the host's coordinator, which it reaches as `containerManager.gateCoordinator`; the lock-event wiring is `NucleicWorkspaceHost.gateLockEventHandler(_:)` |
| `hydrangeaGateEventsDidArrive`, `surfaceHydrangeaGateEventsInFeed` (`+HydrangeaGate.swift:49,74`) | event sink → shell viewer | unchanged consumers of `WorkspaceHost.gate.sink` |
| `orchestraLockOwner(of:)` (`AppStore.swift:14318`) | lock identity for the projection | the app's implementation of `lockIdentity(of:)` |
| `reconcile(activeSessions:)` (`AppStore.swift:4912-4913`) | disk GC with keep sets | `WorkspaceHost.reconcile(keep:)`; keep sets from the delegate. **Done (D6, 2026-10-18):** `reconcile(keep: WorkspaceOwnerKeep(containers:vms:))`, both families concurrently as before; the store still computes the keep sets |
| `teardown(_:waitForActive:)` (`:7418, :7839, :16273, :16573, :26565`) | per-session teardown on archive/delete | `WorkspaceHost.teardown(owner:)`. **Done (D6):** `teardown(owner:in:waitForActive:)` returns a `WorkspaceTeardownResidue` (`container`, `vm`: what survived). Each family is its own call, so archive/delete keep their order: container, then `clearMCPContainerStatus`, then VM. All eight sites, including `cleanupProjectContainers`, the moved-away exit and `releaseSandboxIfCompleted` |
| `stopAllForRelocation` (`:18075-18083`) | storage relocation | `WorkspaceHost.stopAllForRelocation()`. **Done (D6):** `stopAllForRelocation(_ families:)`, with the same per-domain choice |
| `runStorageReclamation` (`:18087`), `reclaimIdleClones` (`:17444, :18185`) | disk reclamation | `WorkspaceHost.reclaim(keep:scratchRetention:)`. **Done (D6):** `reclaim(_ families:keep:scratchRetention:)`. The periodic sweep still reclaims only containers, and the manual pass reclaims VMs after its container measurement, as before. The byte measurement still reads `containerManager.sandboxStorageRoot` / `macVMManager.storageRoot` |
| `prefetchSandboxImageIfNeeded` (`:6836`) | launch prefetch | `WorkspaceHost.prefetch()`. **Done (D6)** |
| `localEnvironmentProfile` (`+EnvironmentProfile.swift:13`) | presence profile | `WorkspaceHost.environmentProfile(inputs:)`. **Done (D6)**, see §1.3 |
| `refreshMacVMUsageInBackground` (`:12634`), `materializedContainers` (`:12497`), `controlContainers`, `controlContainerUsages`, `controlDownloadProgress`, `vmChanges` (`:7051`), `baseStatus`/`baseProgress`/`baseBuildGuest`/`baseImageOSVersion`/`linuxBaseStatus` | Control panel and settings readouts | `WorkspaceHost.inventory()`, `.changes()`, `.downloadProgress()`; base readouts through the app's provisioner. **Partly done (D6):** `inventory(_ families:) -> WorkspaceInventory` (`containers: [WorkspaceInventoryEntry]`, `vms: [VMEntry]`) serves `controlSnapshot`'s session-container and VM lists and `runningMacVMs()`. **Remaining on the managers:** `controlContainerStatus`, `controlContainers`, `controlContainerUsages`, `controlDownloadProgress`, the VM usage sample, `baseMaintenanceVM`, `vmChanges` and the base readouts |
| `holdForBackgroundWait`/`releaseBackgroundWait` (both managers) | monitor pins | `.pin` leases (§1.6). **Done (D6):** `pin(_:ownerGeneration:) -> WorkspacePinLease` (new `Lease/WorkspacePinLease.swift`: id, owner, ownerGeneration, acquiredAt, `kind == .pin`, `Codable`, `isFenced(by:)`) and `releasePins(of:)` / `release(_:)`. A pin is per owner on a host and covers every workspace the owner has; pinning twice and releasing once unpins, as the managers' marks always did. The release sites hold no lease value, so they release by owner |
| `requestControlPlaneRecovery`, `restartShared`, `recreateShared`, `teardownShared`, `reclaimMemoryNow`, `pruneUnusedImages`, `checkImageUpdate`, `updateAgentCLIs` | Settings → Control buttons | `WorkspaceHost` methods (the last stays app-side). **Remaining (D6):** still direct manager calls, as are the VM-specific operations (`suspendIfIdle`, `scheduleDoneReap`, `stop(name:)`, the app/package installs, screen capture, base build/delete/revalidate) |

`NucleicPlatformTools` keeps calling the managers through its configuration. Its 30-odd
`macVMManager`/`containerManager` sites switch to `WorkspaceHost` in the same slice as the exec
adapter (D5), and the actor itself becomes a candidate for D1's SDK `HydrangeaPlatformTools`, as the
A2 plan already records.

---

## 3. Windows: `HydrangeaWorkspacesWindows`

### 3.1 The wslc engine moves

`WslcContainerEngine`, `WslcBrokerClient` and `WslcProcessHandle` move verbatim into
`HydrangeaWorkspacesWindows` (they import only `Foundation` and `HydrangeaProtocol`). The engine
conforms to `ContainerWorkspaceEngine` with `controlChannelOrder = .bindBeforeStart` and
`gateTransport → nil`. `nucleic-hostd/Hostd.swift:53` builds a `WorkspaceHost` instead of a bare
manager. The broker (`windows/NucleicBroker`, C#) does not change for this step. Its existing gaps
(no container listing after a broker restart, no TTY, `session_exists` on reattach; WINDOWS_PORT
§3.3, §13.2) are unchanged and out of scope.

AgentContainerPrivilege's lockdown does not cover wslc execs (KG observation 3519). C1 does not fix
that: the wslc engine is the **coverage fallback** once the utility VM exists (§3.2), and C4 closes it
by routing session execs through the gated engine.

### 3.2 The Hyper-V utility VM (new engine)

**What it is.** A small Linux VM that Hydrangea owns, created through the Host Compute Service (HCS,
`computecore.dll`), booting the **hydrangeaOS kernel (x86_64 build, §4.2)** with the same `vminitd`
initfs as macOS. The guest runs `vminitd` as PID 1 and the session containers inside it, exactly as a
macOS session container's VM does. The user's WSL distributions and the WSL utility VM are untouched:
this is a separate compute system with its own name (`hydrangea-uvm<channel>`).

**Why not WSL.** WSL supplies its own kernel and init, so the gate LSM and `vminitd`'s gate RPCs are
unavailable there (WINDOWS_PORT §1.4: the kernel artifact and patched vminitd initfs "are microVM
concepts — NOT needed on WSL"). The kernel-gate decision needs our kernel.

**The broker boundary** (owner decision 2026-10-14, §9 item 5: the broker owns HCS). HCS is a C/COM API; `vminitd` speaks gRPC over vsock, which on Hyper-V is
hvsocket (`AF_HYPERV` on the host, the `hv_sock` transport in the guest). Swift on Windows has neither
a usable HCS binding nor a gRPC-over-hvsocket transport today, and the C# broker already owns every
OS-mechanism call on Windows (WINDOWS_PORT §2.2, decision D3). So:

- **The broker gains an `hcs.*` and `vm.*` RPC family** (NDJSON JSON-RPC, same framing, versioned in
  `hello`, advertised as capability `hcsUtilityVM`):
  `hcs.ensure({name, kernel, initfs, rootfsVhdx, cpus, memoryMB}) → {vmID, gateway}`,
  `hcs.terminate`, `vm.share({hostPath, guestPath, readOnly})` (Plan 9 or virtiofs; see below), and
  the container/process verbs of WINDOWS_PORT §3.3 re-targeted at this VM's `vminitd`
  (`container.create/start/stop/delete`, `proc.exec/stdin/signal`, `proc.stdout/stderr/exit`).
- **The broker speaks `vminitd`'s gRPC** over hvsocket with a C# client generated from the vendored
  `SandboxContext` protos (`third_party/containerization/Sources/Containerization/SandboxContext`),
  including `SetGatePolicy` and the streaming `GateEvents` (vendored patch #21).
- **Gate pass-through:** `gate.setPolicy({container, plan})` and a `gate.events {container, batch}`
  notification. `HcsWorkspaceEngine.gateTransport` returns a transport over those two, so the
  portable coordinator (§5.3) drives the Windows VM exactly as it drives a Mac one.
- **Swift side:** `HcsWorkspaceEngine: ContainerWorkspaceEngine` in `HydrangeaWorkspacesWindows`, a
  thin client over the broker like `WslcContainerEngine`. `controlChannelOrder = .relayAfterStart`:
  the broker listens on the guest's hvsocket service for the control port and relays to the approval
  server's loopback TCP port, so the guest sees the same loopback bridge contract (9099) as on macOS.

**File sharing.** The worktree must appear at the same path inside the guest. HCS offers Plan 9
shares (what WSL uses) and, on recent builds, virtiofs. **UNVERIFIED:** which one HCS exposes to a
third-party Linux compute system on current Windows 11, and whether Plan 9's performance is
acceptable for builds. The first owner step on hardware measures both (§8, N3).

**Privilege and SKU.** **UNVERIFIED:** whether creating an HCS compute system requires membership in
"Hyper-V Administrators" (or elevation), and whether it works on Windows Home with only "Virtual
Machine Platform" enabled. If it needs the Hyper-V feature, the onboarding flow (WINDOWS_PORT §8)
gains a feature check; where it is unavailable, the host falls back to wslc and reports
`shellOnly` coverage (C3 §6).

**Selection.** With the utility VM available, `WorkspaceHost` on Windows serves `sessionContainer`
and `controlContainer` from `HcsWorkspaceEngine` and keeps wslc only as the fallback. A setting
selects the wslc engine explicitly for diagnosis.

---

## 4. Linux: `HydrangeaWorkspacesLinux`

### 4.1 cloud-hypervisor, not Firecracker

**Decision (owner, 2026-10-14): cloud-hypervisor.** It was the recommendation.

| Need | cloud-hypervisor | Firecracker |
|---|---|---|
| Share the worktree at its host path (every session container depends on it) | **virtio-fs** via `virtiofsd` (vhost-user-fs) | no virtio-fs; block devices only. A worktree would have to be synced or served over the network |
| vsock for `vminitd` | hybrid vsock over a Unix socket (`CONNECT <port>\n` handshake); host listens on `<socket>_<port>` | the same hybrid vsock design |
| Memory balloon (today's `MemoryBalloon` on VZ) | virtio-balloon with free-page reporting | balloon, yes |
| Hotplug (Containerization's `hotplug`/`hotplugVirtioFS`) | CPU, memory, PCI device and virtio-fs hotplug | none |
| Snapshot / restore and live migration (C6) | both | snapshot/restore; no live migration |
| aarch64 and x86_64 | both | both |
| Control API | REST over a Unix socket | REST over a Unix socket |

Firecracker's smaller attack surface does not pay for the missing virtio-fs: without it the
identical-path worktree mount that git worktrees, cwd hashes and the gate's lexical path rules all
rely on (KG observation 3628) would have to be redesigned. The platform plan already names
cloud-hypervisor for C6's microVM snapshot and migration. Firecracker remains the cloud runner's
outer hypervisor (C3 §6, "Cloud runner (Firecracker)"), which is not ours to change.

### 4.2 The design

- **One VM per container, as on macOS.** `CloudHypervisorVirtualMachineManager` and
  `CloudHypervisorInstance` implement the vendored `VirtualMachineManager`/`VirtualMachineInstance`
  protocols. `LinuxContainer`, `LinuxProcess`, the `Vminitd` client, the Unix-socket relay
  (`UnixSocketRelayManager`) and the gate RPCs are reused unchanged (§0.4).
  - `dial(port)` writes `CONNECT <port>\n` on the hybrid-vsock socket and reads `OK <n>`.
  - `listen(port)` binds `<vsock-socket>_<port>` for guest-initiated connections (the relay's
    reverse leg).
  - `hotplugVirtioFS` spawns one `virtiofsd` per share and adds it through the API (`vm.add-fs`).
  - `start` posts `vm.create` with direct kernel boot (kernel, the vminit initfs as initramfs, a
    cmdline with `lockdown=integrity` as on macOS), shared memory (virtio-fs needs it), the balloon
    with free-page reporting, and a vsock device bound to a per-VM socket.
- **`MicroVMContainerEngine: ContainerWorkspaceEngine`** mirrors `ContainerEngine`: the same rootfs
  cache, clone and seed path (the rootfs code is Containerization/OCI, which is portable), the same
  exec privilege rules (empty capabilities and `noNewPrivileges` for non-root execs), and the same
  gate transport file as Darwin (it only needs a `LinuxContainer`). The two engines share their non-VZ
  code through helpers extracted in L2 rather than through copies.
- **Networking.** Each VM gets a TAP device on a host bridge with nftables masquerade, created by
  `hydrangead` holding `CAP_NET_ADMIN` (systemd `AmbientCapabilities=`). DNS is the bridge gateway, so
  C3's resolver shim (patch #22) forwards there unchanged. A rootless mode over `passt`'s vhost-user
  backend is a later option. **UNVERIFIED:** cloud-hypervisor's compatibility with `passt`'s
  vhost-user-net.
- **Access.** `hydrangead` needs `/dev/kvm` (the `kvm` group). `/dev/vhost-vsock` is **not** needed
  (hybrid vsock is userspace). `virtiofsd` runs unprivileged with `--sandbox namespace` where user
  namespaces are allowed, else `--sandbox none` under the daemon's own confinement.
- **Binaries.** `cloud-hypervisor` and `virtiofsd` ship as dependencies of the `hydrangead` `.deb`
  (D1) from the hydrangeaOS apt repo, version-pinned like everything else there (HYDRANGEAOS §3.2).
- **Kernel and initfs.** The hydrangeaOS kernel build (`os/kernel/build.sh`) is arm64-only today
  (`config-base-arm64`, `vmlinux-arm64`). C1 adds an x86_64 configuration and an `ARCH` parameter;
  cloud-hypervisor boots an uncompressed `vmlinux` (PVH) on x86_64 and the `Image` on arm64. The
  `vminitd` musl static build gains an x86_64 target. Both are published to GHCR with the same
  publish-then-pin rule as today (§7.1).
- **The Linux VM class on a Linux host** is a cloud-hypervisor VM booting the hydrangeaOS VM-tier
  rootfs (HYDRANGEAOS §7.4) with `nucleic-linux-agent` on vsock 2035, served by
  `CloudHypervisorVMEngine: VMWorkspaceEngine`. Its computer-use surface (virtio-gpu over VNC or a
  framebuffer socket) is **not** in C1: C1 ships `linuxVM` exec-only on Linux hosts (owner decision
  2026-10-14, §9 item 7) and reports the computer-use tool as unsupported there. The RUNNER §4.1
  broker then serves it from another member.

**As built (L2, 2026-10-16; uncommitted).** L2 also covers L1's VMM, because the engine needs it.
Everything is in `HydrangeaWorkspacesLinux/MicroVM/`, behind `#if os(Linux)`.

- **The dependency.** The target now depends on the vendored `Containerization`,
  `ContainerizationOCI` and `ContainerizationExtras` products, on Linux only.
  - `hydrangea/Package.resolved` gains only the vendored package's pins.
  - SwiftPM now warns "Conflicting identity for swift-nio-ssl" in the SDK as well; the fork pinned
    in the SDK manifest wins, as it does at the monorepo root.
  - The vendored `CArchive` links system libraries, so a Linux build (and the `hydrangead` `.deb`)
    needs `libarchive-dev`, `libbz2-dev`, `liblzma-dev`, `zlib1g-dev` and `libssl-dev`.
  - **Vendored patch #23** (host-side, additive): `VsockListener.init` is public, and
    `accept(_:) -> Bool` feeds it. `LinuxProcess.start()` takes every exec's stdio from
    `vm.listen(port)`, and before this patch only the package's own VZ delegate could feed a
    listener.
- **`CloudHypervisorVirtualMachineManager` / `CloudHypervisorInstance`** conform to the vendored
  protocols, with `Agent == Vminitd`. There is one VM per container, and its run directory is
  `<runRoot>/<hash>`, which keeps socket paths under 108 bytes.
  - `start()` launches `virtiofsd`, waits for its socket, launches `cloud-hypervisor --api-socket`,
    pings it, then sends `vm.create` and `vm.boot`. It then dials vsock 1024 until vminitd answers.
  - The `vm.create` body:
    - direct kernel boot, with the vendored defaults plus the VZ instance's
      `init=/sbin/vminitd ro rootfstype=ext4 root=/dev/vda`;
    - the vminitd initfs as a read-only disk (`/dev/vda`). This differs from §4.2: it is not an
      initramfs, because the vendored initfs is an ext4 image and vminitd expects it as root;
    - each workload's block mounts as the following disks, in VZ's allocation order;
    - `memory.shared`, one `fs` device tagged `virtiofs`, and vsock CID 3 on `<run>/vsock.sock`;
    - an optional balloon with free-page reporting, an rng device, the `hvc0` console to
      `<run>/console.log`, and the serial port off.
  - The guest contract is the VZ one: one `virtiofs` tag mounted at `/run/virtiofs`, with each share
    at `/run/virtiofs/<Mount.tagHash>`. `virtiofsd` serves exactly one directory, so one daemon per VM
    serves a staging directory. Each share is bind-mounted under its name inside the daemon's own
    private mount namespace, through `unshare --mount` and a tiny `sh` that `exec`s virtiofsd.
    - The host sees only empty directories.
    - `hotplugVirtioFS` binds one more share with `nsenter --target <pid> --mount`.
    - This replaces §4.2's "one virtiofsd per share and `vm.add-fs`", which could not give the
      guest one tag holding many directories.
    - `VirtioFSSandbox.userNamespace` (`unshare --user --map-root-user` plus virtiofsd's
      `--translate-uid/gid squash-guest`) is the mode for a daemon without `CAP_SYS_ADMIN`.
  - Hybrid vsock (`HybridVsock`): `dial` writes `CONNECT <port>\n` and reads `OK …\n` byte by byte,
    so no guest bytes are consumed. `listen` binds `<vsock>_<port>` and feeds a vendored
    `VsockListener` from an accept thread.
  - `stop()` sends `vm.shutdown` and `vmm.shutdown`, then SIGTERM, and SIGKILL after the grace
    period. It then stops virtiofsd and unlinks the sockets.
  - When cloud-hypervisor exits before its API socket appears, the child's log is classified.
    cloud-hypervisor v54.0's no-KVM wording ("no supported hypervisor" / "Failed to open hypervisor
    interface") becomes `MicroVMError.hypervisorUnavailable`, which tells the user to check
    `/dev/kvm` and the kvm group.
  - Children are spawned with K2's `posix_spawn` and reaped on a thread.
  - `CloudHypervisorLauncher` is the seam the tests' fake fills.
- **`MicroVMContainerEngine`** is an actor and a `ContainerWorkspaceEngine` of kind
  `linux.cloudHypervisor`.
  - `ensureRunning` builds the manager once, from the kernel and initfs (pulled by reference, or the
    local overrides). It clones the cached rootfs ext4 per container (`cp --reflink=auto
    --sparse=always`, kept across stops) and runs `LinuxContainer.create()` and `start()`.
  - The init is the Darwin engine's (`hydrangeaos-init`, the supervised bridge when the control
    socket is relayed).
  - Spec mounts become virtio-fs shares at their identical paths.
  - Relayed sockets cross hybrid vsock through the vendored relay, which stages the guest socket
    under `/run/sockets/` and binds it at the contract's path. `controlChannelOrder` is the default,
    `.relayAfterStart`.
  - Execs follow the Darwin engine's rules. A non-root exec gets empty capabilities and
    `noNewPrivileges`. Phases are reserving, dialing, starting and started, and the exec gate binds
    an attributed exec first.
  - `MicroVMProcessHandle` and `MicroVMGateTransport` are SDK twins of the app's
    `ContainerizedProcessHandle` and `LinuxContainerGateTransport`. §4.2 wanted helpers extracted
    from the Darwin engine; they are not, because `Sources/NucleicCore` is outside L2's scope. The
    Darwin engine should adopt these twins when it moves into the SDK. *X1 (2026-10-18):* the gate
    half is one transport now (`HydrangeaGateGuestTransport`, §2.1's gate row), and
    `MicroVMGateTransport` is a typealias over it with `MicroVMGateDialer`. The process handles are
    still twins.
  - The seed runs on a fresh clone, and again only when its recipe changes.
  - Readouts come from the guest's `statistics()`.
  - `resetNetwork` stops every VM, then resets the provider.
  - `reclaimMemoryNow` does nothing, because free-page reporting returns memory continuously.
- **Artifacts (`MicroVMArtifactCache`).** It caches `.kernel`, `.initfs`, `.rootfs` and `.layout`
  under `<root>/<kind>/<readable ref>-<fnv64>/`, keyed by the exact reference.
  - Each entry records its `reference` and `digest`.
  - Each fetch is staged and then renamed into place, and concurrent fetches of one artifact
    coalesce.
  - `updateStatus` compares the recorded digest with the registry's (`.unknown` when offline).
  - The real `MicroVMRegistryFetcher` uses the vendored `ImageStore`:
    - the kernel package's single layer is fetched raw;
    - the initfs is materialized with `getInitImage` and `initBlock`;
    - the rootfs is pulled and unpacked with `EXT4Unpacker` into an 8 GiB sparse ext4;
    - `.layout` is pulled and exported as an OCI layout with `ImageStore.save`.
  - **Reconciled with K2:** the new `HostKernelRegistryRootfs` pulls `.layout` through the same
    cache, then unpacks it with K2's own `HostKernelOCILayoutRootfs`. One registry client and one
    content store serve both rungs, and K2's two sources are unchanged.
- **Networking (`MicroVMBridgeNetwork`).** It creates bridge `hgbr0` at `172.31.250.1/24` with
  nftables masquerade (table `hydrangea_microvm`) and `ip_forward`.
  - It adds one TAP per container (`ip tuntap add … user <uid>`, a bridge member) and leases the next
    free `.2`–`.254`.
  - Each TAP has a stable, locally administered MAC, and the gateway is the resolver.
  - A host forwarder on the bridge address is `hydrangead`'s job.
  - `passt` is not implemented: §4.2 lists it as a later option.
- **The ladder.** `LinuxHostEngines` gained a defaulted `microVMBlocker`. `MicroVMRung` supplies it:
  `cloud-hypervisor`, `virtiofsd` and `unshare` must be installed, and `KVM_GET_API_VERSION` must
  answer 12. `LinuxHostProbe(view:microVM:hostKernel:linuxVM:)` fills the slot, so a host with
  `/dev/kvm` but no cloud-hypervisor falls past rung 1 with the install advice.
- **What ran for real (aarch64 scratch box, no `/dev/kvm`).**
  - cloud-hypervisor v54.0 (static release binary) answers `--version`. Started with
    `--api-socket`, it exits 1 before the socket exists ("no supported hypervisor"). The instance
    reports that as `hypervisorUnavailable` and leaves nothing running.
  - virtiofsd 1.13.2 starts in its namespace with the binds: visible through `/proc/<pid>/root`,
    empty on the host. It takes a hotplug bind, enforces a read-only share, and drops the share
    again.
  - `ip link add … type bridge` works. `ip tuntap` cannot run (no `/dev/net/tun`), and nftables is
    refused by this kernel ("Operation not supported").
  - Every other path runs against the tests' fake cloud-hypervisor: its REST subset over the API
    socket, the hybrid-vsock device, and a gRPC vminitd stand-in implementing the vendored
    `SimpleServiceProtocol`. The fake dials exec stdio back over `<vsock>_<port>`, records gate
    policies and streams a gate event.
- **UNVERIFIED (needs a host with `/dev/kvm`, an owner step).**
  - A real guest boot: cmdline, PCI order giving `/dev/vda`, `/dev/vdb`, `hvc0`, and virtio-fs with
    shared memory.
  - vminitd answering over real hybrid vsock, and the vendored relay against a real guest.
  - A session turn with gate events in `observe`.
  - `vm.shutdown` against a live guest.
  - The balloon.
  - TAP and nftables NAT and guest DNS.
  - The real `MicroVMRegistryFetcher` against GHCR: the kernel package's media types, and
    `getInitImage`/`EXT4Unpacker` on glibc Linux.
  - `VirtioFSSandbox.userNamespace` ownership as the agent sees it.
  - x86_64 (only aarch64 was built), and the hydrangeaOS kernel and initfs for cloud-hypervisor,
    which are not published (`os/kernel/build.sh` is arm64-only).

### 4.3 No KVM: the fallback ladder

`WorkspaceHost` probes at start and on demand (`probe()`), and the result goes into the profile:

1. **`/dev/kvm` usable** → `MicroVMContainerEngine`; coverage `full`.
2. **No KVM, but the host kernel is hydrangeaOS with the gate built in** → the host-OS fallback. The
   gate LSM is in the host kernel, so containers can run as namespaces and cgroups on the host. This
   needs a kernel change: `hydrangeaos_gate` accepts policy writes only from the init-namespace PID 1
   (`hg_caller_is_init`, KG observation 3522), which on a host OS is systemd, not `hydrangead`.
   **Owner decision 2026-10-14 (§9 item 6): the writer-rule change ships in C1, not C4.** The plan
   had recommended deferring it. C1 therefore builds this rung (§4.3.1, slices K1–K2) instead of
   leaving an empty slot.
3. **Neither** → **shell-only.** Sessions run in place (`WorkspaceSpec.host`, the cloud runner's
   tier 0 today) with hydrashell as the shell; coverage `shellOnly`, shown as a lower level in the UI
   and recorded on every trace event (C3 §6). The scratch-container tool is unavailable and falls
   through to the RUNNER §4.1 lease broker.

The UI and `EnvironmentProfile` show which rung a host is on, with the actionable reason ("no
`/dev/kvm`: enable nested virtualization on this instance, or install hydrangeaOS").

**As built (L3, 2026-10-15; uncommitted).** The new `HydrangeaWorkspacesLinux` target holds only
`Probe/`. It depends on `HydrangeaWorkspaces` and `HydrangeaProtocol`, imports only Foundation and
Glibc, and wraps every source in `#if os(Linux)`, so on Darwin and Windows it is an empty module.
L1 adds the Containerization dependency. L3 adds no container runtime, by design. The crun
`HostKernelContainerEngine` and its gate transport are K2. Until L2 or K2 fill a slot,
`hydrangead` (after D5 + L3) runs shell-only on every Linux host.

- **What the probe reads.** `LinuxHostFileView` is the injectable view: file contents, `stat`
  kind, open-and-close, and the machine name. `LinuxHostFileSystem(root:)` is the real one. It
  reads the release from `/proc/sys/kernel/osrelease`, not `uname(2)`, because the agent image's
  `libhydrangeaos-uname` preload reports `-hydrangeaos26.07` on a stock 6.12 kernel.
- **Rung 1 (`LinuxKVMStatus`).** `/dev/kvm` must be a character device that this process can open
  read-write. The result is usable, absent, not a device, denied ("add its user to the kvm group")
  or failed. The KVM API-version ioctl is left to L1.
- **Rung 2: the gate-probe slot `LinuxHostGateProbing`.** The default is `LinuxHostGateProbe`.
  - Presence comes from `/sys/kernel/security/hydrangeaos_gate/` and its world-readable `mode`. A
    readable `/sys/kernel/security/lsm` tells "absent" apart from "securityfs not mounted".
  - `LinuxKernelCommandLine` splits `/proc/cmdline` the way the kernel's `next_arg` does: quotes
    are stripped, and parsing stops at `--`. `hydrangeaos_gate.writer=` resolves as
    `hg_setup_writer` does: trailing `/` are trimmed, the K1 validity rule applies, an invalid
    value is ignored, and the last accepted value wins.
  - `LinuxProcessCredentials` reads the `0::` cgroup v2 path, the effective uid, `CapEff` and
    whether `uid_map` is the identity map. Matching against the writer is bytewise and
    componentwise. A `/..` path means the process is in a cgroup namespace, which is reported as
    such.
  - Rung 2 also needs `CAP_MAC_ADMIN` in the initial user namespace, and DAC access (uid 0 or
    `CAP_DAC_OVERRIDE`). Only when every static check passes does the probe open `rules`
    read-only once: the kernel's own verdict. Nothing is ever written.
  - Each blocker is an actionable sentence. K2 may supply its own probe without touching the
    ladder.
- **The ladder (`LinuxHostProbe`).** The engine slots are `LinuxHostEngines` (`microVM` for L2,
  `hostKernel` for K2, `linuxVM` for the later VM engine). All are empty in L3.
  - The probe takes rung 1 when KVM is usable and the `microVM` slot is filled. Otherwise it takes
    rung 2 when the gate's writer is ready and the `hostKernel` slot is filled. Otherwise it takes
    rung 3, `shellOnly`.
  - A rung whose facts pass but whose slot is empty is skipped with "this build has no … container
    engine". A hydrangeaOS host without KVM therefore reports rung 2 as unavailable until K2.
  - `report()` returns the facts, the rung, why each better rung was skipped, and the reason for
    container classes. A host with neither KVM nor a hydrangeaOS kernel gets the one-line advice
    above.
- **The profile (`profile(hostInUse:)`).** It always offers `.host` (engine `host`, the
  normalized architecture, coverage `shellOnly`, gate `.notApplicable`), then merges the chosen
  rung's engine probe and the Linux VM engine's probe when KVM allows. Every class that nothing
  serves gets its reason: the container classes, `linuxVM`, and `macOSVM` ("macOS guests need an
  Apple silicon Mac").
- **No change to `HydrangeaWorkspaces/Engine`.** The slots take existing
  `ContainerWorkspaceEngine`/`VMWorkspaceEngine` values, and the rung's coverage reuses
  `HydrangeaTraceCoverage.containerWithShell`/`.shellOnly`.

### 4.3.1 Rung 2: the host-OS gate writer rule (K1–K2)

**The rule (K1, kernel).** The writer is sealed at boot, and the default is unchanged:

- A new boot parameter, `hydrangeaos_gate.writer=<cgroup path>`, names one init-namespace cgroup v2
  path, for example `/system.slice/hydrangead.service`.
- `hg_caller_is_init()` becomes `hg_caller_may_write()`. A caller may write when it is the
  init-namespace tgid 1, as today, **or** when both of these hold:
  - its task's cgroup in the init cgroup namespace is the named path or below it;
  - it holds `CAP_MAC_ADMIN` in the initial user namespace.
- With the parameter absent, the behaviour is exactly today's PID-1-only rule. Every microVM guest
  (where `vminitd` is PID 1) and every published kernel keep their current semantics.
- The cmdline is fixed for the boot, and `lockdown=integrity` stays on. Only the host's root can
  change the parameter, and only by rebooting; host root is trusted on this rung, as it is for the
  daemon. An agent cannot widen the writer set: it runs in a container with no capabilities and
  `no_new_privs`, so it can neither gain `CAP_MAC_ADMIN` nor move itself into the daemon's cgroup.
- `README.md`'s ABI section records the new predicate. The securityfs record layouts do not change,
  so the G2 host decoders do not either.

QEMU tests are added to `os/kernel/test/gate_test.c`:
- a non-PID-1 writer in the named cgroup with `CAP_MAC_ADMIN` succeeds;
- the same writer without the capability is rejected with EPERM;
- a writer outside the cgroup is rejected with EPERM;
- with the parameter unset, every non-PID-1 writer is rejected, as today.

**As built (K1, 2026-10-14; uncommitted, not published).** `hg_caller_may_write()` in
`hydrangeaos_gate.c` replaces `hg_caller_is_init()` at all seven gated sites (events open, rules and
subjects read/write, roots write, mode write; `roots` read stays any-root as before). The cgroup
test builds the caller's default-hierarchy path with `cgroup_path_ns(…, &init_cgroup_ns)` and
matches it componentwise (`/hgw/sub` is under `/hgw`, `/hgwx` is not). It runs before `capable()`,
so callers outside the cgroup leave no capability audit record. The parameter is stored
`__ro_after_init`. A value that is not absolute, is `/` itself, is 256 bytes or longer, or has an
empty, `.` or `..` component is ignored with a warning, and the gate stays PID-1-only. Trailing
`/` are trimmed. Without the parameter the code path is the old one plus one `hg_writer_len`
test, and the boot log is unchanged; with it, one extra `writer cgroup … may drive the control
plane` line. `run-qemu.sh` now boots twice: the original cmdline (the 21 cases plus the unset case,
23 checks), then `hydrangeaos_gate.writer=/hgw` (the three set cases plus "PID 1 still writes", 7
checks). `BOOTS=default` keeps the old single boot. Each case drives every gated node from a forked
uid-0 child, and the result must be all-succeed or all-`EPERM`. The no-capability child drops only
`CAP_MAC_ADMIN` with `capset`, so the capability is the only thing that differs. 30/30 passed
under QEMU TCG (no `/dev/kvm` in the scratch container or the Linux VM) on 6.18.15-hydrangeaos26.07
built by `build.sh`.

This replaces the earlier idea of a writer identity handed over by PID 1. On a host OS, PID 1 is
systemd, which cannot write securityfs on the daemon's behalf, and a hand-over at runtime would be a
race that a boot parameter does not have.

**The engine (K2, SDK).** `HostKernelContainerEngine: ContainerWorkspaceEngine` in
`HydrangeaWorkspacesLinux/HostKernel/` and the `HostKernelGateTransport` beside it:

- The engine runs session containers as OCI bundles under `crun`, from the same rootfs cache, clone
  and seed path as L2. **UNVERIFIED:** `crun` packaging in the hydrangeaOS apt repo.
- `hydrangead` itself creates each exec's cgroup (`exec-<execID>`) and registers it as a subject,
  which is what `vminitd` does in a guest.
- The transport writes the same `rules`/`subjects`/`roots`/`mode` records and reads `events`
  directly from `/sys/kernel/security/hydrangeaos_gate/` on the host, so the portable coordinator
  (§5.3) drives it unchanged.
- The probe (L3) reports rung 2 only when the running kernel has the gate, the cmdline carries
  `hydrangeaos_gate.writer`, and the daemon's own cgroup matches it. Otherwise it falls to rung 3
  with the reason.

**As built (K2, 2026-10-16; uncommitted).** Everything is in `HydrangeaWorkspacesLinux/HostKernel/`,
`#if os(Linux)`, with Foundation and Glibc only.

- **The engine.** `HostKernelContainerEngine` is an actor conforming to `ContainerWorkspaceEngine`,
  of kind `linux.hostKernel`. Its `Configuration` holds the state root, `HostKernelCgroups`, a
  rootfs source, the runtime, the default image, the init argv, the network, the guest contract,
  the host gate and the exec gate.
  - `ensureRunning` clones the image's rootfs template per container (`cp -a --reflink=auto`, kept
    across stops). It then writes `config.json` and runs `crun create` and `crun start`.
  - The bundle bind-mounts every spec mount at its identical host path. Each relayed socket is
    bind-mounted as a file at the guest contract's path, so `controlChannelOrder` is
    `.bindBeforeStart`: the socket must exist first.
  - Namespaces are pid, ipc, uts, mount and cgroup. The network is the host's by default (`.none`
    gives a loopback-only namespace).
  - Memory, CPU and pids limits are written only when the parent cgroup's `subtree_control` offers
    the controller.
  - Container root gets the OCI default capability set, never `CAP_MAC_ADMIN` or `CAP_SYS_ADMIN`.
    A non-root exec gets no capabilities, and every process has `noNewPrivileges`.
- **Execs.** Each exec gets its own cgroup, `<parent>/<name>/exec-<id>`, which the engine creates
  first. The host gate learns of it, the exec gate (the coordinator) binds attributed execs, and
  then `crun exec --process <typed WorkspaceExec JSON> --cgroup exec-<id> --pid-file` runs it.
  - Phases are reported as reserving, dialing, starting and started.
  - The handle signals the container process's real host pid, from the pid file, and supports host
    CPU sampling.
  - On exit, the exec's files, its cgroup and its subject are removed.
- **Readouts.** `cpu.stat`, `memory.current`/`max`/`events` and `io.stat` back the usage sample and
  the kill diagnosis. Disk GC keeps running, starting or kept containers.
- **The host gate.** There is one `HostKernelGate` per host.
  - In a microVM every guest has its own kernel. On the host all containers share one, so the gate
    keeps each container's latest plan and writes their union. Roots and rules are deduplicated and
    capped as the projection caps them, and the mode comes from the latest push.
  - It writes roots, then subjects, then rules, then mode: the guest client's order.
  - It binds a cgroup once both its binding and the cgroup exist, in either order.
  - It reads the destructive `events` ring once (`poll` with `O_NONBLOCK`, reassembling partial
    records) and routes each record to the container whose registered cgroup it matched.
  - `HostKernelGateTransport` is one container's view of it, generation `<name>-<start count>`, so
    `HydrangeaGateCoordinator` and `HydrangeaGateEngineAttachment` drive rung 2 unchanged.
  - `HostKernelGateWire` is the host twin of the guest client's encoder. A test pins its bytes to
    that encoder's output.
- **The probe.** `HostKernelGateProbe` fills the `LinuxHostGateProbing` slot. It runs L3's probe,
  then three more checks, reported through the new defaulted
  `LinuxHostGateStatus.configurationBlocker`:
  - The daemon's configured writer must equal the kernel's writer **as the kernel trimmed it at
    boot**, so `/a/b/` on the cmdline and `/a/b` in the unit agree.
  - The workspace cgroup parent must be outside the writer's subtree (componentwise), so no
    container process sits in the cgroup the kernel trusts.
  - `crun` must be installed.

  `HostKernelRung` bundles the gate, the engine and the probe. `LinuxHostProbe(view:hostKernel:)`
  fills the `hostKernel` slot.
- **Rootfs.** L2 is not built yet, so K2 carries two sources of its own behind
  `HostKernelRootfsSource`: `HostKernelDirectoryRootfs` (plain directories) and
  `HostKernelOCILayoutRootfs`. The second unpacks a local OCI image layout per manifest digest with
  `tar`, choosing by platform and applying `.wh.`/opaque whiteouts. There is no registry pull
  (L2's), and the two are to be reconciled with L2's helpers. *(L2, 2026-10-16: reconciled by a
  third source, `HostKernelRegistryRootfs`, which pulls an OCI layout through L2's cache and unpacks
  it with this one; see §4.2's as-built.)*
- **Gotcha.** swift-corelibs `Process` detects a child's exit through a socket the child inherits.
  `crun create` hands it to the container init, so `waitUntilExit` never returns. Runtime commands
  and exec handles therefore use `posix_spawn` (closing every descriptor above 2) and `waitpid`, and
  a command's output goes through a file, never a pipe.

**Ordering against W3.** K1 is kernel-only and touches no file that W3 or C3 A1 edits, so it can
start now. K2 needs the `HydrangeaGateTransport` protocol in the SDK (W3, which waits for C3 A1),
the probe slot (L3) and the rootfs helpers L2 extracts. So K2 is scheduled after W3, L2 and L3
(§8.3). Until K2 lands, a Linux host without KVM takes rung 3, as before. `hydrangead`'s start
(after D5 + L3) does not wait for K2.

### 4.4 `hydrangead` on a rented VM

1. The `.deb` installs `hydrangead`, `cloud-hypervisor`, `virtiofsd`, the unit file with
   `SupplementaryGroups=kvm` and `AmbientCapabilities=CAP_NET_ADMIN`, and the bridge setup.
2. On start, `hydrangead` builds a `WorkspaceHost` with `HydrangeaWorkspacesLinux` engines,
   `WorkspaceNaming(prefix: "hydrangea", channelSuffix: …)`, artifacts from its config (the same GHCR
   pins), and a delegate backed by its node (lock state from `HydrangeaLockManager`, active sessions
   from the runtime). It has no app and no UserDefaults.
3. The probe picks a rung (§4.3). Nested-virtualization availability varies by provider and
   instance type. **UNVERIFIED, to be measured, not assumed:** which of the providers the owner uses
   expose `/dev/kvm` on ordinary instances. The plan's position is only that the ladder handles every
   answer.
4. The first session pulls the kernel, initfs and agent image (anonymous GHCR pulls for public
   packages; the credentials port for private ones), then runs exactly as a Mac's session container
   does, with the control socket relayed into the guest over hybrid vsock (§5.2).
5. Presence publishes the profile, so dispatch can place container-needing chats on this host and
   VM-needing chats elsewhere.

---

## 5. Ports that move onto the new targets, and what the app keeps

### 5.1 The workspace-exec port

`NucleicWorkspaceExec` becomes `WorkspaceExecAdapter` in `HydrangeaWorkspaceRuntime`, implementing
`HydrangeaWorkspaceExecPort` over a `WorkspaceHost` and a `ProcessLauncher` (A2 P11 moves
`ProcessHost` into the SDK; until then the app injects its `ProcessHost` through that protocol).

- `WorkspacePlacement` gains `.vm(VMSpec)` (additive, as RUNTIME_PORT §3.3 planned). `.lease(…)` is C5.
- `prepare` acquires a `WorkspaceLease` instead of calling `ensureRunning`, then runs the control
  plane (§5.2). The private `NUCLEIC_RUNTIME_SESSION_ID` env key that carried the session from
  `prepare` to `attachRun` goes away: the lease carries the owner.
- `launch` builds a `WorkspaceExec` with `attribution` from the lease, so the gate binding and the
  trace no longer depend on the hook env containing `NUCLEIC_SESSION_ID`.
- `attachRun`/`release` are `WorkspaceLeasing.attach`/`release`. The `#if os(macOS)` split in today's
  adapter disappears because attached-run registration is portable manager code.
- `diagnoseAbnormalExit` maps the engine's `WorkspaceExitDiagnosis`, with the app's `remedyHint`
  (A2 §3.2) supplied by the host delegate.

### 5.2 The tool-endpoint control-socket bind

Today `NucleicWorkspaceExec.prepare` reaches the concrete server
(`NucleicToolEndpoint.server(forToken:)`), and `ContainerControlPlane.bringUp` calls
`MCPApprovalServer.start(unixSocketPath:)` and `isUnixSocketListening` (macOS) or
`start(host: gateway)` and bakes `NUCLEIC_CONTROL_HOST/PORT` into the spec (Windows).

After C1:

```swift
public enum WorkspaceControlChannel: Sendable, Equatable {
    case unixSocket(hostPath: String)        // relayed into the guest after start (VZ vsock, CH hybrid vsock)
    case tcp(host: String, port: UInt16)     // reached over a gateway (wslc), or relayed by the broker (HCS)
}

public enum WorkspaceControlChannelOrder: Sendable, Equatable {
    case relayAfterStart                     // macOS, Linux microVM, Hyper-V utility VM
    case bindBeforeStart                     // wslc: the guest reads the endpoint from env at create
}

/// Implemented by whoever serves the run's tool endpoint: today NucleicToolEndpoint, after D1 the
/// SDK endpoint. The workspace side never sees a server type.
public protocol WorkspaceEndpointBinder: Sendable {
    func bind(_ lease: ToolEndpointLease, to channel: WorkspaceControlChannel) async throws
        -> WorkspaceControlChannel      // the bound channel (tcp returns the chosen port)
    func isListening(_ lease: ToolEndpointLease, on channel: WorkspaceControlChannel) async -> Bool
    func noteHostShellSocket(_ lease: ToolEndpointLease, path: String) async
}
```

`WorkspaceControlPlane.bringUp(spec:host:binder:lease:)` keeps today's ordering rules and its loud
failures ("the vsock control plane is mandatory", "not listening"), but asks the engine for its order
instead of `#if os(Windows)`. The `Ready.hostShellSocketPath` handoff becomes the binder's
`noteHostShellSocket`. The bridge env the guest reads (`NUCLEIC_CONTROL_HOST/PORT` on wslc) comes
from `WorkspaceGuestContract`. **What moves in D1 is only the binder implementation**, which is
exactly A2 decision 1's promise that "an SDK endpoint pairs with an SDK workspace adapter the same
way".

### 5.3 The kernel-gate coordinator

- `HydrangeaGateProjection` (pure) and `HydrangeaGateCoordinator` (actor) move to
  `HydrangeaWorkspaces/Gate/`. `HydrangeaGateCoordinator.shared` is removed: the `WorkspaceHost` owns
  one and injects it into every container engine at construction.
- **Mode** comes from `WorkspacePolicy.gate.mode` instead of a `@Sendable () -> HydrangeaGateMode`
  over UserDefaults. The app maps `nucleic.container.kernelGateMode` (default `observe`) into the
  policy and pushes a policy update when the setting changes; the coordinator already re-reads mode at
  every push, so behaviour is identical.
- **Providers** (`lockState`, `session`, `scratchOwner`, and C3 A3's `writableMounts`,
  `credentialPaths`) come from the `WorkspaceHostDelegate`. In the app they are today's closures. In
  `hydrangead`, `lockState` reads `HydrangeaLockManager` directly (it is SDK code), and `session` comes
  from the runtime's session table.
- **Transports** are per engine (`gateTransport(name:)`): the Containerization one for macOS and
  Linux microVMs (the same file), the broker pass-through for the Hyper-V utility VM, nil for wslc
  and the shell-only rung. A nil transport is `HydrangeaGateStatus.unavailable` with a reason, never
  an error.
- **Lock events** keep their single entry point, `HydrangeaLockManager.setLockEventHandler`, now
  wired by the `WorkspaceHost` builder rather than `AppStore`.

**As built (W3, 2026-10-16).**

*What moved.* The gate core is in `HydrangeaWorkspaces/Gate/`, as four files:
- `HydrangeaGateProjection.swift`: inputs, plan, rules, subjects, the projection;
- `HydrangeaGateEvent.swift`: raw and attributed events, the bounded sink;
- `HydrangeaGateDelegate.swift`: the delegate, the closure conformer, the log port;
- `HydrangeaGateCoordinator.swift`: the transport protocol, status, environment change, the actor and
  the engine attachment.

Every type keeps its name. No app twin remains, so no `Workspace` prefix was needed. The exception
is `HydrangeaGateMode`, which is now an app typealias of `WorkspaceGateMode`; its raw values are
the same, so the stored setting strings read back unchanged. `join`, `normalizedAbsolute`, `covers`
and the kernel caps are now public, because the app's trace feed reads `normalizedAbsolute`.

*No plan byte changed.* Before the move, `GateGolden.text` was rendered by the unmodified app files
(compiled in a single module with stubs for the session id, logger and settings). It covers:
- 20 projection scenarios: the lock sequence, the worker identity, scratch boxes, off, the roots and
  credential evidence, duplicates and unknown members, malformed paths, both caps;
- the path helpers, the subjects and scratch-name parsing;
- 150 event decodings;
- six coordinator flows: start, exec, lock and mode changes; scratch classification; before
  install; unavailable and failing guests; the 256-binding window; events and replacement.

That 576-line text is pinned as `GateGoldenText.v1` (sha256 `b94a7f3b…`). `GateGoldenTests` renders
it again from the SDK core through both coordinator initializers.

*`.shared` is removed; there is no SDK default instance.* The coordinator is built from
`init(scratchNamePrefix:sink:lockDebounce:log:mode:)` or
`init(naming:policy:sink:log:)`. The second takes the scratch prefix from
`WorkspaceNaming.scratchNamePrefix`, reads the mode from `policy().gate.mode` at every push, and
reads the debounce from the policy.

The app's single instance is `NucleicWorkspaceHost.gateCoordinator`. It is a `static let` built
over `.nucleic` and `NucleicWorkspaceHost.policy()`, because every construction path builds its own
host value and all of them must share one coordinator. D6 makes a single host own it.
`NucleicWorkspaceHost.execGate`, `NucleicKernelGateAttachment`, `kernelGateStatus` and `AppStore`
reach it there. `HydrangeaGateCoordinator: WorkspaceExecGate` is now declared in the SDK, and the
app's conformance is deleted.

*The delegate is the gate's own, not `WorkspaceHostDelegate`.* `HydrangeaGateDelegate` has three
required members (`lockState()`, `session(_:)`, `scratchOwner(short:)`) and three defaulted ones
(`credentialPaths(for:)`, `sharedRoots(of:)`, `environmentChanged(_:)`). It is installed late
(`install(_:)`), because the store that answers it is built after the managers. Until then the
coordinator pushes only `off`, as before. `HydrangeaGateProviders` is the closure conformer, so the
existing closure call sites still compile. The app implements the protocol as `NucleicGateDelegate`
(`Container/HydrangeaGateDelegate.swift`), which holds `AppStore` weakly.

*Logging goes through a port.* The `GATETRACE` lines go through `HydrangeaGateLog`. The default
`.silent` drops them, because `HydrangeaWorkspaces` cannot see HydrangeaCore's logger shim. The
app's `.nucleic` writes them to the `com.nucleic`/`gate` log at the same levels, with the same text,
all public.

*The engine seam is in place.* `ContainerWorkspaceEngine.gateTransport(name:)` is a requirement,
defaulting to nil. `ContainerEngine`'s method became `public` to witness it.
`HydrangeaGateEngineAttachment` is the SDK's `ContainerGateAttachment` over it, with the descriptor
helper `HydrangeaGateContainerDescriptor.started(_:physicalName:)`. A nil transport still attaches
nothing, so the container's status stays nil, as today; it does not become `.unavailable`.

*Left for D6:*
- the Darwin transport file, `HydrangeaGateContainerTransport.swift`, which also needs G1/A5's
  `gateRecords`;
- the app attachment, which should switch to `HydrangeaGateEngineAttachment`;
- the lock-event wiring, which `AppStore` still owns;
- the `static let`.

### 5.4 What the app keeps

- **UI:** Settings → Control/Sandbox/VMs, the Control panel inventory and meters, the shell viewer's
  "Kernel events" feed, the VM screen monitor and the AppKit `VMWorkspaceSurface` implementation,
  operator-assist presentation.
- **Capacity and lifecycle policy that needs product state, via `WorkspaceHostDelegate`:**
  `rankEvictableVMs` (only `AppStore` knows which chats are done), `keepSet()` for reconcile and
  reclamation (from the session list and the scratch-owner map), `lockIdentity(of:)` (Orchestra
  workers share their supervisor's identity), `sharedWorkspaceRemoved` (release a container-scoped
  approval server), `presentVM` and `remedyHint`.
- **Settings storage:** `ContainerServiceSettings` and `MacVMSettings` stay as UserDefaults-backed
  enums; they now produce `WorkspacePolicy`, `WorkspaceArtifacts` and `WorkspaceNaming` values.
- **Product provisioning:** `NucleicWorkspaceProvisioner` (git/gh shims, the command tracer,
  hydrashell policy, agent lockdown, cloudflared), `updateAgentCLIs`, and `NucleicMacOSBaseHost`
  (the macOS base build's branding, settings, keychain and UI, §2.3.1; the pipeline itself is SDK
  code). As built (W4, D1): `Container/NucleicWorkspaceProvisioner.swift` (with the registry
  credentials, the exec conventions, the guest contract and `ContainerEngine.Configuration.nucleic`)
  and `Container/ContainerManager+Product.swift` (names, labels, `updateAgentCLIs`,
  `pruneUnusedImages`).
- **The MCP approval server** until D1, behind `WorkspaceEndpointBinder`.

---

## 6. C3's engine-side capture (E1–E3) as SDK seams

C3's ingest takes `HydrangeaTraceObservation`, which already lives in
`HydrangeaProtocol/Trace/HydrangeaTraceObservation.swift`, so the seam needs no new vocabulary:

```swift
public protocol WorkspaceObservationSink: Sendable {
    /// Nonisolated, non-blocking, bounded; drops are counted and reported as .loss.
    func observe(_ observation: HydrangeaTraceObservation)
}
```

- **E1, the engines feed the trace.** Every engine takes the sink via `setObservationSink` and emits:
  - `kernel(container, generation, records, atMs)` from the gate coordinator's event stream (moved
    from `AppStore.hydrangeaGateEventsDidArrive`, C3 §3.7);
  - `binding(container, generation, execID, cgroupID, subjectID)` at exec start, where the engine
    already awaits the binding push;
  - `resolver(container, generation, answer)` once G1 (patch #22) ships;
  - `environment(sessionID, environment, …)` on lease acquire, gate status change, coverage change
    (for example a gate going `unavailable` mid-session) and at the agent exec's start, with the
    engine's `HydrangeaTraceCoverage`;
  - `loss(source, count)` from the coordinator sink's drop counter and the kernel's `dropped`.

  The `WorkspaceHost` wires the sink to `HydrangeaNodeTrace.ingest` when it is built with a node
  (both the app and `hydrangead` are). C3's app taps A1 (kernel half), A3 (providers) and A5 (DNS
  wiring) are written against the app files first and carried by W3, D2 and D6 here; slice E1 then
  deletes the app-side kernel taps.
- **E2, `hydrangead` traces without the app.** The runtime port's `shellObserved` callback, the
  runtime's agent events and the engines' sink all reach the same ingest inside one process; nothing
  in this path names the app. C1 provides the engine half; D1 assembles it.
- **E3, C4's sources.** Each new source is an engine, or an engine-adjacent observer, that emits the
  same observations with its own coverage:
  - Linux microVM: the gate transport is the Darwin one, so E1 covers it with no extra code;
  - Hyper-V utility VM: the broker's `gate.events` pass-through feeds the same transport protocol;
  - macOS VM guests: an ES client in the guest reports over the VM agent's vsock channel; the
    `VZWorkspaceEngine` decodes it and emits kernel-shaped observations with coverage
    `processExec + fileWrites + shellCommands` (no `network`; C3 §5.3);
  - Linux VM: the guest shim reports through `nucleic-linux-agent`, decoded the same way.

  C1 defines `VMWorkspaceEngine.setObservationSink` and the shape of an additive `events` op on the
  VM agent wire; the ES client and the Linux shim are C4.

---

## 7. Migration and compatibility

### 7.1 Pins: vminit, kernel, images

- **The pins move to the SDK.** The kernel and `vminitd` have been SDK-owned since F3
  (`hydrangea/os/kernel`, `hydrangea/third_party/containerization`). `HydrangeaWorkspaces` gets
  `HydrangeaOSPins` (strings only): `initfs`, `kernel`, `agentImage`. `ContainerEngine.vminitReference`,
  `ProjectSandbox.kernelImage` and `ProjectSandbox.defaultImage` become app shims returning them.
  The publish-then-pin rule does not change: the root `Makefile`'s `NUCLEIC_VMINIT_REF` (next build)
  may lead `HydrangeaOSPins.initfs` (deployed) while an image is validated.
- **Current state is carried over unchanged.** Deployed: `vminit:0.34.0-nucleic5`, kernel
  `nucleic-kernel:6.18.15-186` (stock, no gate). Built, not published: `-nucleic6` (G2, patch #21).
  Proposed by C3: `-nucleic7` (patch #22). C1 changes none of these by itself.
- **Rename the gate kernel package** (owner decision 2026-10-14, §9 item 4). The hydrangeaOS kernel
  with the gate LSM is a different artifact from the stock `nucleic-kernel`, and its name would trip
  the brand stem in the SDK (§1.9).
  - It publishes as `ghcr.io/blakeslee-research/hydrangeaos-kernel:6.18.15-hydrangeaos26.07`
    (per-arch tags or a multi-arch index).
  - `nucleic-kernel` stays published as an **alias** of the same content until the pins bump. App
    builds pinned to the old name keep pulling, and the app's rollback constant keeps the old
    reference.
  - This is the owner action C2 already lists ("publish `nucleic-kernel` (hydrangeaOS build)"),
    under the new name plus the alias.
- **The initfs tag is a word hit too.** `vminit:0.34.0-nucleicN` contains the stem, so
  `HydrangeaOSPins` (and any SDK default for `WorkspaceArtifacts.initfs`) waits for an initfs
  published under a neutral tag. **Open for the owner:** the suffix scheme (for example
  `-hydrangeaosN`) at the next initfs publish (`-nucleic6`/`-nucleic7` are built, not published).
  Until then the app supplies its pins through `WorkspaceArtifacts`, as W1 already requires.
- **Multi-arch.** The `vminit` image and the kernel package each gain an x86_64 variant for the
  Linux and Windows engines. arm64 content stays byte-identical, so existing Macs re-pull nothing
  beyond what a pin bump would already cause.

### 7.2 Existing caches

- **Kernels.** `ensureKernel` is keyed on the kernel reference with provenance (C2's fix). A pin
  change (rename or bump) is therefore a cache miss and a clean re-pull; nothing is mis-reused. The
  old file is left until the engine's storage GC removes artifacts unreferenced by any pin.
- **Initfs.** Already reference-keyed; same behaviour.
- **Rootfs clones and image store.** Paths do not change on macOS: `WorkspaceArtifacts.storageRoot`
  is today's `locations.containers`, and the VM root is today's. The seed recipe key keeps its exact
  string (`"\(seedRecipe)"` plus the `legacyShell` suffix), now produced by the app's provisioner, so
  no clone is reseeded by the move. A test pins the recipe string across the move.
- **Names.** `WorkspaceNaming` for the app reproduces every existing name (`nucleic-<short><suffix>`,
  `nucleic-control*`, `nucleic-scr-`, `nucleic-mac-`, `nucleic-lin-`) byte for byte, so the launch GC
  (`ownsContainer`) still recognizes and keeps existing containers. A test enumerates them.
- **`hydrangead` stores** start fresh under its own root and `hydrangea` prefix. There is nothing to
  migrate from `nucleicd`, which never ran containers (it uses the Linux stub).

### 7.3 The gate observe/enforce switch

- The switch stays an app setting (`nucleic.container.kernelGateMode`, default `observe`) and moves
  only in where it is read: into `WorkspacePolicy.gate.mode`. Values and default are unchanged, and
  the coordinator still re-reads mode at every push.
- C1 does **not** flip the default. The C2 sequence (publish `-nucleic6` and the gate kernel, bump
  the pins, a week of observe-mode dogfooding, then enforce by default) is independent of C1 and can
  happen before, during or after it.
- `hydrangead` defaults to `observe` too; its config file sets the mode.
- A guest without the gate (stock kernel, `-nucleic5`) stays `unavailable`, fail-open, as today, on
  every engine.

### 7.4 Source compatibility in the app

Each moved type keeps an app typealias (`ContainerEngine`, `ContainerManager`, `SandboxEngine`,
`MacVMEngine`, `MacVMManager`, `MacVMSpec`, `ContainerKillDiagnosis`, `ContainerResourceSample`,
`ContainerDownloadProgress`, `ImageUpdateStatus`, `HydrangeaGate*`) and, where a member was renamed,
a deprecated forwarding accessor. The typealiases are removed in a final cleanup slice once no caller
uses them. The `LinuxSupport.swift` stubs are deleted, not aliased.

---

## 8. Implementation checklist

### 8.1 Validation legs

- **SDK (Linux scratch container).** Portable code only. Same recipe as C3:
  ```sh
  cd hydrangea && export TMPDIR=/tmp
  swift build --scratch-path .build/c1
  swift test  --scratch-path .build/c1 --filter 'HydrangeaWorkspaces|HydrangeaRuntime|HydrangeaGate'
  swift test  --scratch-path .build/c1     # the full SDK suite, before merging
  cd .. && python3 tools/hydrangea-purity/check.py --mode warn --strict-baseline
  python3 tools/hydrangea-convergence/check.py
  ```
- **Darwin (macOS VM, `mac_vm_exec`).** The SDK's Darwin targets, the app build, the container and
  VM suites (`ContainerManager*`, `ContainerEngine*`, `HydrangeaGate*`, `MacVM*`,
  `RegisteredToolListGoldenTests`), and a **real-container e2e**: a Control session runs a turn in
  the shared container, a `linux_container` scratch box runs a command, and `linux_vm_exec` runs in a
  Linux guest. Never a bare `swift test` at the repo root.
- **Gate (Linux scratch, QEMU).** `hydrangea/os/kernel/test/run-qemu.sh` for kernel builds.
- **Owner steps.** Windows (the wslc move on hardware; every Hyper-V step), KVM (a host with
  `/dev/kvm`), and the macOS-VM e2e on a physical Mac when the VM leg cannot boot nested VMs. Also
  publishing the gate kernel as `hydrangeaos-kernel` with `nucleic-kernel` kept as an alias (§7.1),
  and an M2/M3 macOS base build with UAMDM approval when the VM leg cannot nest a macOS guest.
  **UNVERIFIED:** whether this environment's Linux VM (`linux_vm_exec`) exposes nested `/dev/kvm`;
  if it does, the KVM leg becomes agent-runnable.

### 8.2 Slices

Every slice leaves the app building and behaving as before. Scopes are disjoint; where two slices
touch one file, the row names the region, and §8.3 orders them.

| # | Slice | Scope | Validation | Size |
|---|---|---|---|---|
| **W1** ✅ | **The model** (built 2026-10-14; 28 tests in 5 suites in `HydrangeaWorkspacesTests`; the existing runtime and plugin-kit suites pass unchanged through the re-export). The four guest-ABI statics (`controlSocketGuestPath`, `controlBridgePort`, `proxySocketGuestPath`, `proxyBridgePort`) did not move with `ContainerSpec`. They stay in an extension in `HydrangeaRuntime/Workspace/ContainerSpec.swift` because their bytes spell the product (the brand gate). D2 replaces them with `WorkspaceGuestContract`. `HydrangeaWorkspaces` target: the §1.2–§1.8 types and the §1.10 protocols, under the §1.1 name rule. `ContainerSpec`, `ProcessHandle`, `StdinMode` and the four workspace values moved down verbatim. `HydrangeaRuntime` depends on the target and re-exports it. Fakes live in the test target. No app change was needed: A2 P6 had already renamed `agentHome*`, and every name resolves through the re-export | `hydrangea/Sources/HydrangeaWorkspaces/**` (new); `hydrangea/Tests/HydrangeaWorkspacesTests/**` (new); `hydrangea/Package.swift` (the new target, test target and product, plus `runtimeTarget`'s dependency line); `HydrangeaRuntime/Workspace/ContainerSpec.swift` (now the re-export); `HydrangeaRuntime/Process/ProcessHandle.swift` (removed); `HydrangeaRuntime/Process/ProcessSpec.swift` (`StdinMode` only); `HydrangeaRuntime/Host/WorkspaceExec.swift` (the four values only); `HydrangeaRuntime/HydrangeaRuntime.swift` (header comment) | SDK leg (Linux); macOS VM: `swift build --target NucleicCore` green on macOS 27 / Swift 6.4, with no warnings from the new module or the re-export (2026-10-14) | M |
| **W2** ✅ | **The word gate** (built 2026-10-14). The brand stem covers every `hydrangea/{Sources,Tests}/HydrangeaWorkspace*` directory | `tools/hydrangea-purity/check.py` (`_stems_for` and the root list only) | purity tool: zero new hits; `python3 -m pytest tools/hydrangea-purity` | S |
| **W2b** | **The import allowlist** (§1.9) | `tools/hydrangea-purity/{check.py,test_check.py,README.md}` | `python3 -m pytest tools/hydrangea-purity`; SDK leg | S |
| **M1** ✅ | **MDM module into the SDK** (built 2026-10-15, uncommitted; as built in §2.3.1 and §2.3.2). The golden corpus (`hydrangea/fixtures/macos-base/v1/`, 11 files and a README, ~16 KB) was captured from the unmodified sources first, with key material normalized rather than a committed test CA. `NucleicMDM` → `HydrangeaWorkspacesMDM` by `git mv` (17 sources, `NucleicMDMServer` → `MDMServer`), every literal now a `MacOSBaseImageBranding` field, defaults removed; its 5 test files moved to `HydrangeaWorkspacesMDMTests` with a neutral test branding, plus `MacOSBaseGoldenCorpusTests`. `MacOSBaseImageBranding`, `MacOSBaseImageHostPort`, `MacOSBaseBuildOptions`, `MacOSBaseGuestCredentials` (unify with D3's `VMGuestCredentials` later), `WorkspaceGitCredentials`, `MacOSBasePackage` and `MDMIdentityStore` are in `HydrangeaWorkspaces/VM/MacOSBase/`. The app's `NucleicMDM` is a one-file shim: it re-exports the module, holds `MacOSBaseImageBranding.nucleic`, keeps the pre-move entry points (`makeFresh()`, `loadPersistedState(from:)`, `.Artifact`, `generate(port:)`, `NucleicMDMServer`), so no app or `mdm-spike` file changed. `NucleicMacOSBaseImageHost` landed ahead of M2. Base stamp unchanged (macOS recipe 20, Linux 3). The root `NucleicMDMTests` target is gone | `hydrangea/Sources/HydrangeaWorkspacesMDM/**`, `hydrangea/Sources/HydrangeaWorkspaces/VM/MacOSBase/**`, `hydrangea/Tests/HydrangeaWorkspacesMDMTests/**`, `hydrangea/fixtures/macos-base/**` (new); `hydrangea/Package.swift` (target, test target, product, `allTargets`, the swift-certificates and swift-asn1 packages); `hydrangea/Package.resolved` (the swift-certificates 1.19.3 pin); `Sources/NucleicMDM/**` (reduced to the shim); `Tests/NucleicMDMTests/**` (moved); `Sources/NucleicCore/MacVM/NucleicMacOSBaseImageHost.swift`, `Tests/NucleicCoreTests/MacOSBaseImageGoldenTests.swift` (new); root `Package.swift` (the `NucleicMDM` target lines only) | SDK leg (Linux, a subset package because a sibling's HydrangeaNode edits break the full bundle): 36 XCTest cases in 7 suites plus 2 golden cases, all pass; purity zero hits in the new directories (already covered by the W2 rule; `check.py` unchanged); convergence 549/0. macOS VM (macOS 27, Swift 6.4, 2026-10-15): root `swift build --build-tests` green; `--filter 'MDM\|BaseImage\|MacOSBase'` 11 tests in 2 suites pass (the 4 `MacOSBaseImageGoldenTests` and 7 MDM cases in `MacVMTests`); `nucleic-local` and `mdm-spike` build; the SDK target builds from the real `hydrangea/Package.swift` (`Crypto` declared Linux/Windows-only like the rest of the package, CryptoKit on Darwin); the MDM tests in a subset package: 43 XCTest cases in 8 suites (including the Darwin-only TLS server and `SecItemImport` PKCS#12 cases) and the 2 golden cases pass. New root warnings: swift-crypto, swift-certificates and swift-asn1 are "not used by any target" (kept to pin the corpus versions). A base build with UAMDM is an owner step: the VM leg cannot nest a macOS guest | M |
| **W3** ✅ | **Gate core into the SDK.** Projection and coordinator move; the app keeps a `static let` coordinator it constructs until D6 removes it. Mode via policy. Waited for C3 A1. **Built 2026-10-16, uncommitted; as built in §5.3.** `HydrangeaGateCoordinator.shared` is removed. The app's one coordinator is `NucleicWorkspaceHost.gateCoordinator`, built over `.nucleic` and the host's live policy. Product inputs arrive as values (the scratch prefix, the mode, the `HydrangeaGateLog` port) or through `HydrangeaGateDelegate`, which `AppStore` installs as `NucleicGateDelegate`. `ContainerWorkspaceEngine.gateTransport(name:)` is added, defaulting to nil, together with `HydrangeaGateEngineAttachment`. A golden captured before the move pins every plan byte (`GateGoldenTests`, 576 lines). The pins, the kernel ABI and the vendored client are unchanged. **Validated (Linux scratch, live tree; the sibling's broken `LaneTraceTailTests.swift` was left out of the overlay):** hydrangea `swift build --build-tests` green. Workspaces + Runtime pass 202 tests in 33 suites, including the 27 gate tests in 4 suites, five runs in a row. `NUCLEIC_CHANNEL=dev swift build --target NucleicCore` is green with no warning from a W3 file. Both app gate test files type-check against it. Purity is 178 / 8 with zero hits in the gate code; convergence 549/0; corpora 541/541. **Darwin: not run (VMs disabled).** | `hydrangea/Sources/HydrangeaWorkspaces/Gate/**`, `hydrangea/Tests/HydrangeaWorkspacesTests/Gate/**` (new); `…/Engine/WorkspaceEngine.swift` (the requirement); `Sources/NucleicCore/Container/HydrangeaGate{Projection,Coordinator,Delegate}.swift` (the alias and setting, the host instance and log, the delegate); the `.shared` lookups in `AppStore+HydrangeaGate.swift`, `ContainerManager+Product.swift` and `NucleicWorkspaceHost.swift` (`execGate`); `ContainerEngine.swift` (`gateTransport` made public); `NucleicWorkspaceProvisioner.swift` (conformance removed); `Tests/NucleicCoreTests/HydrangeaGate{Projection,Coordinator}Tests.swift` (app-only tests remain) | SDK leg (the pure projection tests ported, plus the golden); Darwin CI: root `swift build --build-tests`, `NUCLEIC_CHANNEL=dev swift build --product nucleic-local`, `swift test --skip-build --filter 'HydrangeaGate\|TraceIngestWiring\|HydrashellEventLog\|WorkspaceHost\|Container\|Sandbox'` | M |
| **W4** ✅ | **Container policy seams in place** (built 2026-10-14, uncommitted; as built in §2.2). In the app, without moving: `ContainerManager` takes `WorkspaceNaming`, `WorkspacePolicy` and a delegate; cloudflared and `updateAgentCLIs` move into an app extension; `os.Logger` → the portable logging pattern | `Sources/NucleicCore/Container/ContainerManager.swift`; `…/ContainerManager+Product.swift` (new); `Sources/NucleicCore/Project.swift` (only `ContainerServiceSettings`: a policy builder); `Tests/NucleicCoreTests/ContainerNamingGoldenTests.swift` (new) | macOS VM: container suites, the naming golden, real-container e2e | M |
| **W5** ✓ | **Move the container manager.** Shed step built 2026-10-15, uncommitted (as built in §2.2): the manager calls only `ContainerWorkspaceEngine`, and names no app type behind the SDK ports `ContainerEmergencyLane`, `ContainerGateAttachment` and `ContainerSpawnTimeoutSource`, the recovery vocabulary moved to `HydrangeaWorkspaces/Container/ContainerRecovery.swift`, and an app adapter for other `SandboxEngine`s. **Move built 2026-10-17, committed in 7dc79d26f (with D2's engine move).** No behaviour change. *`git mv`:* `Container/ContainerManager.swift` → `hydrangea/Sources/HydrangeaWorkspaces/Container/ContainerWorkspaceManager.swift` (type `ContainerWorkspaceManager`; portable, because Windows compiles the real manager over the wslc engine, so a macOS-only home would have broken it); into the new macOS-only target `HydrangeaWorkspacesDarwin` (every source `#if os(macOS)`, empty elsewhere): `ContainerEngine.swift` → `Container/ContainerizationWorkspaceEngine.swift` (type `ContainerizationWorkspaceEngine`), `+Rootfs.swift` → `Container/ContainerizationWorkspaceEngine+Rootfs.swift`, `ContainerizedProcessHandle.swift`, `MemoryBalloon.swift`, `OCIArtifact.swift` → `Container/OCIBlobArtifact.swift`; the gate transport split out of the engine file into `Gate/LinuxContainerGateTransport.swift`. *New in the target:* `ProcessOutputFraming.swift` (module-internal `ActivityClock`/`LineSplitter`, verbatim copies of ProcessHost.swift's) and `AbandoningTimeout.swift` (module-internal `withTimeout`, a copy of AFMRequestQueue.swift's). *De-branding:* `OCIBlobArtifact` reads no env, keychain or setting; the caller passes a `WorkspaceRegistryCredential?`, and the engine's kernel pull asks the new `Configuration.artifactCredentials` (default `nil`, anonymous); the app's `NucleicArtifactCredentials` (Container/ContainerEngine+Product.swift) is the old precedence byte for byte (explicit token, `NUCLEIC_REGISTRY_TOKEN`, the GitHub token; `NUCLEIC_REGISTRY_USER`, `registryUsername`, owner segment, `x-access-token`), and `.nucleic` sets it. The rest was already host-supplied (D1/D2/D5/D6); doc comments that named app files, `AppStore`, `nucleic-sandbox` or "Nucleic Control" are neutral. Moved code: zero brand-stem hits. *Logging:* the manager takes `log: WorkspaceLog = .silent` (new SDK port `Host/WorkspaceLog.swift`, no HydrangeaCore dependency added); every call site kept its `os.Logger` spelling; the app passes `.nucleicContainerHealth` (same `com.nucleic`/`container.health` logger, every line public as before). *Access:* public now: the manager's `engine` (nonisolated), `naming`, `physicalName(of:)`, the attached-run and activity-lease calls, `sharedControlInventory`, `materializedContainers`, `generationEvidence`, `beginMaintenance`/`endMaintenance`; the engine's `configuration` and `parseImageRef`, `ContainerizedProcessHandle.setRawActivityObserver`. The rest stays module-internal and the three tests that read it `@testable import HydrangeaWorkspacesDarwin`. *App keeps:* `ContainerManager+Product.swift` (`typealias ContainerManager = ContainerWorkspaceManager`, `#if !os(Linux)`), `ContainerEngine+Product.swift` (`typealias ContainerEngine`, `ContainerError`, `ContainerizedProcessHandle`; the `OCIArtifact` wrapper the VM artifact cache calls), `NucleicWorkspaceProvisioner`, `NucleicWorkspaceHost`; a file that names the engine's nested types (`ContainerEngine.ControlPlaneProbe`, `.Configuration`) must `import HydrangeaWorkspacesDarwin` (Swift: "cannot use type alias here; module was not imported"), so SandboxEngine.swift, NucleicWorkspaceHost.swift, the provisioner, +Product and four container/naming/host tests gained that import (guarded `canImport(Containerization)`). No call site changed. *Manifests:* `hydrangea/Package.swift` gains the target, its test target and product; the Containerization conditions on `HydrangeaWorkspacesLinux` became `[.macOS, .linux]`, the same as the new target's, because a product condition is package-wide; the root adds the product (macOS) to NucleicCore and NucleicCoreTests and drops the six stale excludes. *Not in this move:* `ContainerControlPlane` → `WorkspaceControlPlane` (D5 already put `bindAfterStart` in the SDK; the app file stays), and `LinuxSupport.swift`'s container stub is kept (Linux `nucleicd` runs no manager; switching it to the portable manager is X1). **Validated:** Linux scratch (live tree): hydrangea `swift build --build-tests` green; 397 tests in 97 suites (filter `Workspace\|Container\|Gate\|Seam`) pass, including the new `Container workspace manager (C1 W5 move)`. Darwin (owner's Mac, `--build-system native`): root `swift build --build-tests` green; `swift test --filter 'Container\|Sandbox\|Reclamation\|NetworkRecovery\|Naming\|Provision\|HydrangeaGate\|Seam\|WorkspaceHost\|WorkspaceExecAdapter\|BackendLaunchGolden\|RegisteredToolListGolden'` 266 tests in 53 suites, one failure, the known `sandboxBuildGuidanceSaysSwiftUnavailableWithoutHostExec`; ContainerNamingGoldenTests, MacVMNamingGoldenTests, BackendLaunchGoldenTests, Workspace host green and unchanged; the SDK package's `HydrangeaWorkspacesDarwinTests` + manager/seam/host/gate suites 109 tests in 44 suites green. Purity 180 / 8 (unchanged), zero hits under the workspace roots, tests included. The real-container e2e stays an owner step. | `hydrangea/Sources/HydrangeaWorkspaces/Container/ContainerWorkspaceManager.swift` (moved), `…/Host/WorkspaceLog.swift` (new), `hydrangea/Sources/HydrangeaWorkspacesDarwin/**` (moved + new), `hydrangea/Tests/HydrangeaWorkspacesDarwinTests/**`, `hydrangea/Tests/HydrangeaWorkspacesTests/ContainerWorkspaceManagerTests.swift` (new); `hydrangea/Package.swift`, root `Package.swift`; `Sources/NucleicCore/Container/{ContainerManager+Product,ContainerEngine+Product,NucleicWorkspaceProvisioner,NucleicWorkspaceHost,SandboxEngine}.swift`, `LinuxSupport.swift` (comments); seven NucleicCoreTests import lines (three `@testable`, four plain) | SDK leg; Linux app build (`nucleicd`); Darwin root build + container suites; macOS VM full | L |
| **D1** ✅ | **Container engine seams in place** (built 2026-10-14, uncommitted; as built in §2.2). `ContainerEngine(configuration:)` with artifacts, registry credentials, provisioner, guest contract, gate injection, exec attribution and `onPhase`. The app's provisioner holds today's scripts | `Sources/NucleicCore/Container/ContainerEngine{,+Rootfs}.swift`; `…/NucleicWorkspaceProvisioner.swift` (new); `Sources/NucleicCore/Claude/ClaudeCodeBackend.swift` (only `ContainerSpawnPhaseHooks` → `onPhase`); `NucleicApp.swift`/`NucleicHeadless.swift` (engine construction lines only; headless unchanged, it keeps the `ContainerEngine(storageRoot:)` app shim) | macOS VM: container suites; e2e; the seed-recipe pin test (in the naming golden) | L |
| **D2** | **Move the container engine.** Reshape step built 2026-10-15, uncommitted (as built in §2.2): `ContainerSpec` carries `relayedSockets`, `extensions` and `role` (the app's builders unchanged through a legacy init in `Container/ContainerSpecBuilders.swift`), the kernel-pull hints are host-supplied, the readout typealiases collapsed D1's overloads, and the stale doc links are fixed; the engine files hold no brand-stem token outside comments; the move below remains. `HydrangeaWorkspacesDarwin` target; engine, process handle, balloon, OCI helper and gate transport move; the SDK path-depends on `third_party/containerization` | `HydrangeaWorkspacesDarwin/Container/**`, `/Gate/**` (new); `hydrangea/Package.swift` (dependency and target); app `Container/*` (removed/aliased) | macOS VM: `swift build` in `hydrangea/` and the app; container suites; e2e. SDK Linux leg still green | M |
| **D3** ✅ | **VM seams in place** (built 2026-10-15, uncommitted; narrowed so it shares no file with M1/M2). `MacVMEngine`/`MacVMManager` take `WorkspacePolicy`, `WorkspaceNaming`, `VMGuestCredentials` and a VM delegate; the engine exposes the narrow `VMBaseMaintenance` surface so M2 can turn the pipeline's `extension MacVMEngine` files into a separate type. **As built:** *SDK (additive, `HydrangeaWorkspaces/VM/`):* `VMGuestCredentials` (user, optional password); `VMWorkspaceHostDelegate: WorkspaceHostDelegate` with `rankEvictableVMs(_:)` (a separate protocol so W5 and D3 never edit one file; D5 folds it into `WorkspaceHostDelegate`); `WorkspacePolicy.Capacity.limit(for:)`; `VMBaseMaintenance` (`bootMaintenance`, `awaitMaintenanceReady`, `runMaintenance`, `shutdownMaintenance`, `stopMaintenance`, defaulted `setMaintenanceActivity`) over an opaque `VMMaintenanceHandle`, with `VMMaintenanceBoot` and `VMMaintenanceActivity`. Surface capture and input for the HID bootstrap are not in the protocol yet: M2 adds them with defaults. *Engine (generic half of `MacVMEngine.swift`):* `MacVMEngine(configuration:)`; the nested `Configuration` carries `storageRoot`, a policy provider (read per decision: admission ceilings and queue timeout now come from `policy().capacity`), a guest-credentials provider (unused by the generic half; there for M2) and `activityReason`. `MacVMEngine: VMBaseMaintenance` forwards to `makeConfiguration`, `awaitAgentReady(onInstance:)`, `openExecChannel(instance:)` + `drainLines`, `shutdownBaseGuest` and `MacVMInstance.stop`; maintenance instances are held by handle id. No pipeline file was edited. *Manager:* `MacVMManager(engine:naming:policy:delegate:)`; every per-session name comes from `naming.vm(for:os:)`, the Done-reap grace and fallback idle timeout from the policy; a delegate's ranking is installed on the engine before the first boot or resume (the app passes none and keeps `setEvictionPolicy`). *Product (`MacVM/MacVMManager+Product.swift`, `#if os(macOS)`):* the `macvmLog` logger, `Configuration.nucleic(storageRoot:)` (reason "Nucleic macOS VM running"), `MacVMEngine.init(storageRoot:)` and `defaultStorageRoot()` (`Nucleic/macvms`), `MacVMManager.init(engine:)` and the `vmName`/`linuxVMName` statics as shims over `WorkspaceNaming.nucleic`; no call site changed. *Settings:* `MacVMSettings.workspacePolicy()` = `applyingVMPolicy(to: ContainerServiceSettings.workspacePolicy())`, mapping both VM classes' idle timeout (900 s), `doneReapGraceSeconds`, `[.macOS: maxConcurrentVMs]`, `maxConcurrentTotalVMs`, `vmQueueTimeoutSeconds` and one size (`vmCPUs`, `vmMemoryGiB`, `baseDiskGiB`) for both VM classes; `guestCredentials()`. *Left for D4/M2:* `VMWorkspaceEngine` conformance (needs `VMSpec`→`MacVMSpec` and `WorkspaceExec` mapping), `WorkspaceArtifacts`/`VMBaseImageProvisioner` wiring (the Linux base URLs and prebuilt paths are read by `+LinuxBase`/`+LinuxProvision`, M1's files this wave), the `xyz.blakeslee.nucleic.macvm.` VZ queue label in `MacVMInstance`, and the pipeline's own `MacVMSettings` reads. **Validated:** SDK Linux leg 38 tests in 7 suites (6 new in `WorkspaceVMPolicyTests`); purity 178 hits / 8 unclassified, zero under the workspace roots. macOS VM (macOS 27, Swift 6.4), HEAD plus only the D3 files (the live tree had sibling work in flight: `mdm-spike` vs the M1 move, `HydrangeaNode` vs B6): root `swift build --build-tests` and `NUCLEIC_CHANNEL=dev … nucleic-local` green; `MacVM|VMManager|Naming|QuietNotifications|Seam` 242 tests in 13 suites pass, including `MacVMNamingGoldenTests` 6/6 and `ContainerNamingGoldenTests` | `Sources/NucleicCore/MacVM/{MacVMEngine,MacVMManager}.swift`, `…/MacVMManager+Product.swift` (new); `Sources/NucleicCore/Project.swift` (only `MacVMSettings`); `Tests/NucleicCoreTests/MacVMNamingGoldenTests.swift` (new); `hydrangea/Sources/HydrangeaWorkspaces/VM/{VMHostPorts,VMBaseMaintenance}.swift` (new); `hydrangea/Tests/HydrangeaWorkspacesTests/WorkspaceVMPolicyTests.swift` (new) | macOS VM: `MacVM*` suites, the VM naming golden; `mac_vm_exec`/`linux_vm_exec` e2e and a Linux guest base rebuild are owner steps on a physical Mac (no nested virtualization on the VM leg) | L |
| **M2** ◐ | **Base pipeline seams in place** (built 2026-10-16, uncommitted; narrowed to the files below, as built in §2.3.1 and §2.3.2; Darwin unverified). Corpus first: 11 app-owned files (provisioner scripts, the package installer, the PPPC grants and quiet-notification profile, consent-grant targets, resource digests), rendered from HEAD's source text and byte-equal to the post-M2 rendering. Branding passed explicitly in `+MDM`, `+MDMDiagnostics` (comments only) and `+Provision` from `MacVMEngine.baseImageBranding`; the `NucleicMDM` shim is the re-export plus `.nucleic` (86 → 42 lines) and `mdm-spike` passes `.nucleic`; `MacVMPackage.installShell(for:header:)`; `NucleicMacOSBaseImageHost` wired through `MacVMEngine.baseImageHost`; account reads through `configuration.guestCredentials()`; `MacOSBaseGuestCredentials` = `VMGuestCredentials`; `installAppsIntoBase` on `VMBaseMaintenance` with one defaulted `runMaintenance(…stdin:stdinTimeout:)`. Not done (out of the narrowed scope): the other pipeline files (`+MDMPolicyPass`, `+ConsentGrant`, `+PolicyGrants`, `+QuietNotifications`, `+InstallPackages`, `+Computer*`, `+GitCredentials`, `+Provision27`, `+Reprovision`) and the `MacOSBaseImageBuilder` type itself; `policyLane`/carry lists/bundled apps still from `MacVMSettings`; `resolveAgentPassword` still reads `MacVMSettings.agentPassword`; the guest account's full name "Nucleic Agent" and the `xyz.blakeslee.nucleic.vmagent` / `NucleicVMAgent` / `nucleic-*` share and file names in the scripts are not branding fields yet (pinned by the corpus). **M3 needs from `VMBaseMaintenance`, in one pass:** shared-directory mounts (with custom guest paths) in `VMMaintenanceBoot`; the declarative first boot (`startWithProvisioning(fullName:username:password:)`) as a boot option; surface attach/detach of the guest's display by handle (plus capture/input and observer visibility) for the HID bootstrap and the OCR loops; `awaitStopped(timeout:)` for a guest that powers itself off; an in-place reboot (shutdown + start + ready on the same handle) and a handle hand-off from `+MDMPolicyPass` to the MDM target for the Mode A drain; and a raw config path for the Linux provision boot (`+LinuxProvision` builds its own kernel-cmdline configuration). Root `Package.swift`'s comment on the `NucleicMDM` target still says it keeps the pre-move entry points "until M2" | `hydrangea/fixtures/macos-base/v1/**` (11 new + README); `Sources/NucleicCore/MacVM/{MacVMEngine+MDM,+MDMDiagnostics,+Provision,+InstallApps,MacVMPackage,NucleicMacOSBaseImageHost}.swift`; `MacVMEngine.swift` (the `runMaintenance` stdin conformance only); `Sources/NucleicMDM/NucleicMDM.swift`; `Sources/mdm-spike/main.swift` (call sites); `hydrangea/Sources/HydrangeaWorkspaces/VM/{VMBaseMaintenance,VMHostPorts}.swift`, `…/VM/MacOSBase/MacOSBaseImageHostPort.swift`; `hydrangea/Tests/HydrangeaWorkspacesMDMTests/MacOSBasePortTests.swift` (new); `Tests/NucleicCoreTests/MacOSBaseImageGoldenTests.swift`; stale references in `docs/MACOS_VM_MDM.md`, `docs/MACOS_VM_PROVISIONING_REPAIR_PLAN.md`, `HYDRANGEA_CUTOVER_RUNBOOK.md` | Linux: `HydrangeaWorkspacesMDMTests` + `HydrangeaWorkspacesTests` 36 XCTest + 52 swift-testing pass (incl. the SDK golden corpus); purity 179 / 9 with zero hits under the workspace roots (the +1 is a sibling's `HydrangeaNode+Lanes.swift:270`); convergence 549/0; root `NUCLEIC_CHANNEL=dev swift build --target NucleicCore` green on Linux (covers `MacVMPackage` and the shim; the `MacVMEngine*` files are excluded there). **Darwin not run (VMs disabled):** CI must pass root `swift build --build-tests`, `NUCLEIC_CHANNEL=dev swift build --product nucleic-local`, `swift build --product mdm-spike`, `swift test --filter 'MDM\|BaseImage\|MacOSBase\|MacVM\|Provision\|QuietNotifications'` (incl. `MacOSBaseImageGoldenTests` byte-equal with no update env var); a full macOS base build and re-enrol stays an owner step | L |
| **M3** ✅ | **Move the base pipeline.** **Done with D4 as one move (2026-10-25; commits b083c061a to 67a4ee704; as built at the end of §2.3.3): the pipeline is `HydrangeaWorkspacesDarwin/MacOSBase/`, the `NucleicMDM` shim is retired, and the base build with UAMDM approval and the clone screenshot remain owner steps.** M2's files → `HydrangeaWorkspacesDarwin/MacOSBase/`; the app keeps `NucleicMacOSBaseHost` and the branding constant. **Routing entry built 2026-10-19 (with X1, uncommitted; D6 item (10)):** `WorkspaceHost.macOSBaseImageBranding`/`macOSBaseImageHost(_:)`/`baseImageProvisioner(_:)` and `MDMServerController.makeFresh(for:)`/`loadPersistedState(from:for:)`, so the moved builder can take everything from the host. The move itself, the base build and UAMDM approval remain (after D4; owner-gated) | `hydrangea/Sources/HydrangeaWorkspacesDarwin/MacOSBase/**` (new); M2's app files (removed) | macOS VM full; golden corpus; a base build; `mac_vm_computer` screenshot of a clone | M |
| **D4** ✅ | **Move the VM engine.** **Done with M3 as one move (2026-10-25; commits b083c061a to 67a4ee704; as built at the end of §2.3.3): the engine is `VZWorkspaceEngine` in `HydrangeaWorkspacesDarwin/VM/`, the portable value types and the surface protocol are in `HydrangeaWorkspaces/VM/Engine/`, and the app keeps aliases. Still open: the manager's VM half (`VMWorkspaceManager`) and the process-handle twins.** Generic VM files → `HydrangeaWorkspacesDarwin/VM/` as `VZWorkspaceEngine`; the VM half of `MacVMManager` → `VMWorkspaceManager`; the surface protocol to the SDK; the app drops its direct Containerization dependency. **Seams built 2026-10-16, uncommitted; the move itself remains (below).** **Host-data groundwork built 2026-10-20 (uncommitted); the move is re-planned as one D4+M3 move with an iterative Darwin loop, briefed in §2.3.3.** The engine and the base pipeline cannot move separately: core engine files call functions the pipeline extensions define (`gitCredentialEnv(name:)`, `awaitAgentReady`, `drainLines`, `mountScript`, `orderedUnion`), the pipeline reads engine internals, and a cross-module `extension MacVMEngine` sees only public members. So every `extension MacVMEngine` file moves at once, and none of it type-checks on Linux. *SDK (additive, `HydrangeaWorkspaces/VM/`):* `VMEngineSettings` (the `MacVMSettings` reads as a port: `hardware: VMHardwareSettings` {cpus, memoryGiB, baseDiskGiB, defaultCPUs, defaultMemoryGiB}, `linuxArtifacts: VMLinuxArtifactSources` {kernel/initrd/rootfs URLs, rootfsImage, modulesManifestURL, osVersion}, `keys: VMEngineSettingKeys` (the setting names hints quote), and defaulted `prebuiltBasePath(for:)`, `restoreImagePath`/`URL`, `retireRestoreImagePicker()`, `linuxBaseBuildDebug`, `baseBuildOptions: MacOSBaseBuildOptions` (carry lists included), `bundledAppPaths`, `recordBaseCarry(apps:packages:)`, `clearBaseCarry()`, `storedAgentPassword`) with the value conformer `FixedVMEngineSettings`; `VMGuestBranding` (no SDK default): `productName`, `logSubsystem`, `fileStem` (`fileName(_:)` = `<stem>-<suffix>`, `macOSMountTag(index:)`, `provisionShareName`/`provisionMountPoint`), `markerPrefix` (`marker(_:)` = `<PREFIX>_<name>`), `agent` {appName, bundleIdentifier, logPath, accountFullName, sudoersFileName; derived app bundle, installed path, executable, launch-agent plist name/path}, `guestPaths` {linuxShareRoot, linuxStateDirectory, gitHome, linuxDesktopUser}, `shareTags` {linuxShare, linuxProvision}. Tests: `HydrangeaWorkspacesTests/WorkspaceVMHostDataTests.swift` (neutral values; derived names pinned as literals). *App:* `MacVM/NucleicVMHostData.swift` (compiled on every platform): `NucleicVMEngineSettings` (every member the `MacVMSettings` read the engine made), `VMEngineSettingKeys.nucleic`, `VMGuestBranding.nucleic` (the literals byte for byte); `MacOSBaseBuildOptions.nucleicCurrent()` now returns `NucleicVMEngineSettings().baseBuildOptions`. `MacVMEngine.Configuration` gained `settings` and `guestBranding` (defaults `Configuration.productSettings`/`.productGuestBranding` in `MacVMManager+Product.swift`, the pattern `queueLabelPrefix` uses; `.nucleic(storageRoot:host:)` passes them). *Engine reads switched (instance methods only, no file moved):* every `MacVMSettings` read in `+Base` (17), `+LinuxBase` (11), `+LinuxProvision` (13) and `+Reprovision` (1) now goes through `configuration.settings`, and `+LinuxProvision`'s `/var/lib/nucleic` state paths and debug-report title through `configuration.guestBranding`. The pipeline files, static sites and the other literals are mapped in §2.3.3 and change with the move. **As built (seams, 2026-10-16):** *SDK (additive, `HydrangeaWorkspaces/VM/`):* `VMStorageLayout` (`instances`, `macOSBase` = `base`, `linuxBase` = `linux-base`, `linuxArtifacts` = `linux-artifacts`, `restoreImages` = `restore`, `credentials`, `instance(named:)`, `builtBase(for:)`) and `WorkspaceArtifacts.vmLayout` over `vmStorageRoot` (computed, so `WorkspaceArtifacts`' stored fields and init are unchanged); the port `VMBaseImageProvisioner` (`readyBase(for: VMBaseImageRef) async throws -> VMBundleRef`, throwing rather than the §2.3 sketch's optional so the engine's actionable reason survives; defaulted `readyBase(for: WorkspaceGuestOS)` and `baseStatus(_:)`) with `VMBundleRef { root, guestOS, isPrebuilt }`. `HydrangeaWorkspaces/Engine` is unchanged. *Conformance:* `MacVMWorkspaceEngine: VMWorkspaceEngine` (`MacVM/MacVMEngine+Workspace.swift`), reached as **`macVMEngine.workspaceEngine`** (nonisolated); D5-exec's `.vm` placement takes it as `any VMWorkspaceEngine`. It is a wrapper, not `extension MacVMEngine: VMWorkspaceEngine`, because `runningVMs`, `changes`, `sampleResourceUsage` and `suspend`/`resume` would be return-type-only overloads of the engine's own members and make their context-free call sites ambiguous (`MacVMManager.swift:382`, `:842`, engine-internal `_ = await resume`); D6/W5-VM collapses the wrapper once the readout typealiases land (`GuestOS` = `WorkspaceGuestOS`, `MacVMResourceSample` = `WorkspaceUsageSample`, `MacVMEntry` → `VMEntry`), the path `ContainerEngine` took in D2. Every requirement forwards; no engine member's signature changed. `VMSpec` → `MacVMSpec` by `MacVMSpec.init(_ spec: VMSpec)` (macOS and Linux guests; `guestUser` → `sshUser`, a display → `computerUse`; `diskGiB`, the display's pixel size and a non-default `baseImage` have no engine counterpart, and the wrapper throws `MacVMWorkspaceEngineError.baseVariantUnsupported` for a variant), with `GuestOS(_:)`/`workspaceGuestOS`. Exec: `WorkspaceExec` → the engine's `execHandle` with the argv shell-quoted as `exec(name:workdir:env:argv:)` does; an attributed exec gets Managed Git like that path, a maintenance exec none (like untapped `run`); an empty workdir is the guest home; `user` and the memory cap do not apply (one guest account); `.closed` stdin closes it; phases `.dialing` then `.started`; `VMLongRunning.logPath` → the engine's long-running path. Readouts: `WorkspaceStarted(hostGateway: nil, generation: 0)` (vsock control plane; the NAT IP is the guest's), `VMEntry` states (booting or resuming → `.booting`, paused or disk-suspended → `.suspended`, else `.running`; no owner), the change stream mapped latest-wins, `WorkspaceUsageSample` field for field; `suspend`/`resume` throw `MacVMWorkspaceEngineError.suspendFailed`/`.resumeFailed` where the engine returns `false`; `reconcileDisk(keep:)` keeps exact names, prefix matches and every running, disk-suspended or booting clone; `stopAllForRelocation` stops every registry row; `reclaimMemoryNow` is a no-op; `probe()` offers `macOSVM`/`linuxVM` (`darwin.virtualization`, arm64, capacity `policy.capacity.limit(for:)`, occupancy from `admission()`, coverage `.unknown`, gate `.notApplicable` for macOS and `.unavailable` for Linux until C4); `surface` stays `nil` (`VMWorkspaceSurface` has no members yet); `localStorageRoot` is the engine's store, never the protocol's `nil`. *Provisioner:* `NucleicVMBaseImageProvisioner` (`MacVM/NucleicVMBaseImageProvisioner.swift`), `macVMEngine.baseImageProvisioner`, resolves through `ensureBaseBundle(for:)` exactly as a boot does (prebuilt first, then the recipe/policy-gated built base); `baseStatus` is ready / building (a build or reprovision holds it, with `baseProgress.fraction`) / stale (installed, fails the gate, with the engine's reason) / missing. Building, reprovisioning and deleting stay on `MacVMManager` until M3. *Artifacts:* the engine's six store paths and `instanceBundle(for:)` read `configuration.layout` (`Configuration.layout` = `VMStorageLayout(root: storageRoot)`), and `Configuration.nucleic(artifacts:host:)` builds from a host's `WorkspaceArtifacts.vmStorageRoot`. The prebuilt-base paths and Linux artifact URLs are still `MacVMSettings` reads in `+Base`/`+LinuxBase`/`+LinuxProvision` (frozen this wave). *Queue label:* `MacVMInstance.init(configuration:label:queueLabelPrefix:)` with the label `queueLabel(prefix:label:)`; the default `MacVMInstance.productQueueLabelPrefix` (`xyz.blakeslee.nucleic.macvm.`) lives in `MacVMManager+Product.swift`, so the generic file names no product and every pipeline call site is unchanged. *Pinned (`MacVMNamingGoldenTests`, additions):* `<root>/instances`, `/base`, `/linux-base`, `/linux-artifacts`, `/restore`, `/credentials`, `/instances/<name>`; `xyz.blakeslee.nucleic.macvm.<label>`; the `VMSpec` mapping both OSes; `VMEntry` states; the keep-set GC; the wrapper's store, kind and probe; refusal before touching a guest. *Left for M3/D6:* thread the queue prefix and the provisioner through `Configuration` when `MacVMInstance` and the pipeline move (the pipeline's `MacVMInstance(...)` calls are frozen); route `ensureBaseBundle`'s `MacVMSettings.basePrebuiltPath`/`linuxBasePrebuiltPath` reads and the Linux artifact URLs through the provisioner and `WorkspaceArtifacts`; give `VMWorkspaceSurface` its members and return the surface; the actual move to `HydrangeaWorkspacesDarwin/VM/` as `VZWorkspaceEngine`, the manager's VM half, the readout typealiases and dropping the wrapper; the root `Package.swift` and `LinuxSupport.swift` lines | `hydrangea/Sources/HydrangeaWorkspaces/VM/{VMStorageLayout,VMBaseImageProvisioner}.swift` (new); `…/Host/WorkspaceArtifacts.swift` (`vmLayout`); `Sources/NucleicCore/MacVM/{MacVMEngine+Workspace,NucleicVMBaseImageProvisioner}.swift` (new); `MacVMEngine.swift` (store paths, `Configuration.layout`, `workspaceRetainedNames`, the `MacVMInstance` label); `MacVMSpec.swift` (the `VMSpec` mapping); `MacVMManager+Product.swift` (`nucleic(artifacts:)`, the queue prefix); `hydrangea/Tests/HydrangeaWorkspacesTests/WorkspaceVMEngineTests.swift` (new); `Tests/NucleicCoreTests/MacVMNamingGoldenTests.swift` (additions). Still to move: `HydrangeaWorkspacesDarwin/VM/**`; `Sources/NucleicCore/MacVM/**` (the moved files removed/aliased); root `Package.swift` (dependency lines only); `LinuxSupport.swift` (VM half) | **As run (Linux scratch, 2026-10-16):** HEAD's `hydrangea/` plus the D4 SDK files (the live tree had sibling targets mid-edit): `swift build --build-tests` green; HydrangeaWorkspacesTests + HydrangeaRuntimeTests 160 tests in 28 suites pass, incl. the new `Workspace VM engine ports (D4)` and D3's suite unchanged; root `NUCLEIC_CHANNEL=dev swift build --target NucleicCore` green on the live tree (compiles the `MacVMSpec` mapping; the `MacVMEngine*`, `NucleicVMBaseImageProvisioner` and `+Product` files are excluded or `#if os(macOS)` there, so they were reviewed by eye only). A later rerun broke on a sibling's `AppStore+HydrangeaGate.swift` (W3), not a D4 file. The Linux root build again dropped the Sparkle pin from root `Package.resolved`; restore it before committing. Purity 178 / 8, zero hits under the workspace roots; convergence 549/0; corpora 541/541. **Darwin: not run (VMs disabled).** CI must pass root `swift build --build-tests`, `NUCLEIC_CHANNEL=dev swift build --product nucleic-local`, `swift build --product macvm-spike`, `swift test --skip-build --filter 'MacVM\|VMManager\|Naming\|QuietNotifications\|Seam\|WorkspaceHost\|BaseImage'` (incl. `MacVMNamingGoldenTests` 6 + 7 new). The move: macOS VM full; e2e including a `mac_vm_computer` screenshot | L |
| **D5** | **The `WorkspaceHost` and the exec adapter.** One builder for the app, headless and hostd; `WorkspaceExecAdapter` with the `.vm` placement and leases; `NucleicPlatformTools` switched to the host. **Host half built 2026-10-16, uncommitted; exec half built 2026-10-16 (second wave), uncommitted (below the host half).** **As built:** *SDK (additive):* the protocol `WorkspaceHost` (`HydrangeaWorkspaces/Host/WorkspaceHost.swift`): `naming`, `currentPolicy()` (read per decision; `policyProvider` is the closure the managers take), `delegate`, `provisioner`, `guestContract`, `spawnTimeouts`, `gateAttachment(for:)`. D3's `VMWorkspaceHostDelegate` is folded into `WorkspaceHostDelegate`, which gains `ranksEvictableVMs` (default `false`) and `rankEvictableVMs(_:)` (default `[]`): a VM manager installs the ranking on its engine only once the delegate says it is in force, so a host that does not rank still fails a boot at the ceiling at once. The four guest-path statics on `ContainerSpec` (`controlSocketGuestPath`, `controlBridgePort`, `proxySocketGuestPath`, `proxyBridgePort`) are **removed** from `HydrangeaRuntime/Workspace/ContainerSpec.swift`; their bytes now live only in `WorkspaceGuestContract.nucleic`, with the two sockets named `WorkspaceGuestContract.nucleicControl` and `.nucleicProxy` (NucleicWorkspaceProvisioner.swift). Readers retargeted: ClaudeCodeBackend (`ANTHROPIC_BASE_URL`, two sites), NucleicToolEndpoint, NucleicPlatformTools (hook env), ContainerControlPlane (doc), WslcContainerEngine (the probe script), CodexMCPArgsTests, the ContainerSandboxTests pins (same bytes), and the ApprovalServerRegistry doc links. *App:* `Container/NucleicWorkspaceHost.swift` holds `NucleicWorkspaceHost` and `NucleicWorkspaceHostDelegate`. The host supplies the single policy provider, `MacVMSettings.workspacePolicy()`, which applies the VM settings over `ContainerServiceSettings.workspacePolicy()`. The container fields are unchanged, so the container manager and engine read what they read before. The host also owns the delegate both managers share (shared-container removal, plus the eviction ranking `AppStore` binds late through `bindEvictionRanking(_:)`), the provisioner, the exec gate (`HydrangeaGateCoordinator.shared` until W3/D6), the gate attachment (Apple-containerization engine only) and `NucleicSpawnTimeoutSource` (moved here from +Product). Builders: `containerEngine(storageRoot:)`, `containerManager(engine:)`, `containerManager(adapting:)`, `macVMEngine(storageRoot:)` and `macVMManager(engine:)`; on Linux the host builds the LinuxSupport stubs, and on Linux/Windows the VM stub. `ContainerEngine.Configuration.nucleic` and `MacVMEngine.Configuration.nucleic` take the host (default: a fresh one), and the `ContainerManager(engine:onSharedContainerRemoved:)` and `MacVMManager(engine:)` shims build through a fresh host. NucleicApp and NucleicHeadless build both managers from one host. `AppStore`'s `setEvictionPolicy` call is now `macVMManager?.workspaceHostDelegate?.bindEvictionRanking`, and `setEvictionPolicy` is deprecated. *Adapter:* the app no longer reaches `SandboxEngineWorkspaceAdapter` for `ContainerEngine`. It remains only for the wslc broker engine (until N1) and the test fakes (`ContainerReclamationTests`, `ContainerNetworkRecoveryTests`, `LinuxContainerExecTests`), reached through `containerManager(adapting:)` or the shim. *Builders:* SessionController (`shared ? .controlContainer : .sessionContainer`), NucleicPlatformTools (`.scratchContainer`), container-spike and the in-scope tests pass `role:`, `relayedSockets:` (`.control(hostPath:)`/`.proxy(hostPath:)`) and `extensions:` (`WorkspaceExtensions.nucleic(...)`). Every role equals what the legacy derivation gave, and nothing reads `role` yet. The legacy init in ContainerSpecBuilders.swift is `@available(*, deprecated)`; its remaining callers are ContainerNamingGoldenTests (it pins the mapping) and RegisteredToolListGoldenTests:461. *Logger:* `containerHealthLog` already compiles through HydrangeaCore's portable `Logger` shim. `HydrangeaWorkspaces` cannot see that shim (Protocol only), so the W5 move needs a local shim or a log-sink port. *Linux breaks fixed:* `MCPHTTPTransport.stream(for:)` streams through a `URLSessionDataDelegate` under `canImport(FoundationNetworking)`. `MacVMEngine+QuietNotifications.swift` is now `#if os(macOS)`: guarding `os` was not enough, because the file extends `MacVMEngine`, which Package.swift excludes on Linux and Windows. *Left after the host half:* the exec adapter, built next. **Validated, host half (Linux scratch, live tree):** hydrangea `swift build --build-tests` green; HydrangeaWorkspacesTests + HydrangeaRuntimeTests: 156 tests in 27 suites pass, including the new `Workspace host (C1 D5)`; `NUCLEIC_CHANNEL=dev swift build --target NucleicCore` green, with no warning from a D5 file. The Linux root build drops the macOS-only Sparkle pin from root Package.resolved, so restore it before committing. Purity 179 / 9: the new hit is sibling code in HydrangeaNode+Lanes.swift or HydrangeaDrillScenario.swift, and there are zero hits under the workspace roots. Convergence 549/0; corpora byte-identical (541/541). **Darwin: not run (VMs disabled).** **Exec half, as built.** *SDK, new target `HydrangeaWorkspaceRuntime`* (§1.1; depends on `HydrangeaRuntime`, `HydrangeaWorkspaces` and `HydrangeaProtocol`; library product and test target): `WorkspaceExecAdapter` implements `HydrangeaWorkspaceExecPort` over `Providers { containers, vms }` (each `any WorkspaceExecProvider`, nil = no such service), an optional `WorkspaceEndpointBinder`, a `WorkspaceProcessLauncher` for host runs (the app's `ProcessHost` until A2 P11) and a host-workdir closure. `prepare` takes a `.run` `WorkspaceLease` through the provider, records it, returns its id as `PreparedWorkspace.leaseID` and reports the relayed socket through the binder's `noteHostShellSocket`. `launch` builds a `WorkspaceExec` whose `attribution` is the lease's owner, so nothing reads `NUCLEIC_SESSION_ID` or the retired `NUCLEIC_RUNTIME_SESSION_ID` key to attribute an exec; the spec's env wins over the instrumentation env, and the spec's `runAsUID`/`runAsGID` is the default user, as before. `attachRun` returns the provider's attachment carrying `leaseID`. `release` detaches, then releases, and is idempotent. `diagnoseAbnormalExit` asks by `WorkspaceID`, so it still answers after release. `ToolEndpointLease.workspaceEndpoint` names the lease to the workspace side by its token. *SDK, `HydrangeaWorkspaces` (additive, new files):* `Host/WorkspaceEndpointBinder.swift` holds `WorkspaceEndpointRef` (the lease token, so `HydrangeaWorkspaces` needs nothing from `HydrangeaRuntime`), `WorkspaceControlChannel` (`.unixSocket(hostPath:)`, `.tcp(host:port:)`), and `WorkspaceEndpointBinder` (`serves` defaults to true; `bind` returns the bound channel; `isListening`; `noteHostShellSocket` defaults to a no-op), plus `WorkspaceEndpointBinding`. `Lease/WorkspaceExecProvider.swift` holds `WorkspaceExecError` (keeping the app's wording) and `WorkspaceAcquisition`. It also holds `WorkspaceExecProvider: WorkspaceLeasing`, which adds an acquire that takes the endpoint, plus `exec(_:in:)`, `detach(_:)` and `diagnoseExit(of:)`. Its default acquire takes the lease, then runs `WorkspaceControlPlane.bindAfterStart`, the portable relay-after-start bind with the old loud failures; a failed bind gives the lease back. A VM with an endpoint throws `noControlChannel`. The file also defines `WorkspaceSpec.workspaceClass`. `VM/VMEngineExecProvider.swift` is an actor over any `VMWorkspaceEngine`, coded against the protocol only (D4 supplies the conformance). It counts holds per guest and issues leases with the engine's name and generation. Exec goes under that name with no `longRunning`. An attached run is settled once `changes()` shows its guest stopped, or gone after it was seen live. The post-mortem comes from `runningVMs`/`sampleResourceUsage`. It applies no idle or admission policy (still the VM manager's). *Existing types, defaulted:* `WorkspaceRunAttachment.leaseID: UUID? = nil`, `PreparedWorkspace.leaseID: UUID? = nil`, and `WorkspacePlacement.vm(VMSpec)`. *App:* `NucleicWorkspaceExec` keeps its initializer and every port signature, and forwards to an adapter. The adapter is built over `NucleicContainerExecProvider` and `NucleicEndpointBinder`; a `WorkspaceExecError` becomes `BackendError.spawnFailed` with the old text. In `NucleicContainerExecProvider`: a lease is `ContainerControlPlane.bringUp` under the manager's busy count, generation 0 (the attached-run registration captures the real one); release is `finished(name:)`; attach/detach is the macOS attached-run registration; exec is the manager's SDK exec, with the spawn-attempt env key turned into `attribution.spawnAttemptID` and the phase observer; the post-mortem is `diagnoseContainerKill`. `NucleicEndpointBinder` maps the lease token through `NucleicToolEndpoint.server(forToken:)` to `ApprovalServerBinder`. `ContainerControlPlane.bringUp(spec:manager:binding:)` binds through the binder, keeping the platform order and the old errors. The `server:` form wraps its server in `ApprovalServerBinder`, so the five backends' call sites are unchanged. **D1 swaps only the binder.** The app wires no VM provider, so `.vm` fails as "no Linux VM service on this host" until the VM manager serves it (D4/D6). *`.vm` arms:* `NucleicToolEndpoint.lease` refuses a VM placement (`spawnFailed`), because a guest cannot reach a host loopback listener. **A VM placement gets a tool endpoint once L2/D6 bring a guest-reachable listener.** The hook env and the Claude credentials hand a guest nothing, the platform tools see no container, and `FakeWorkspaceExec` prepares one with `workdir ?? "/"`. *Behaviour:* the backends do not launch through the port yet (that is A2 P6), so no product path changed. Only the port's own semantics differ, and only tests can see it: an exec is attributed to the prepared session even when the hook env carries no session id, and release is idempotent. The app path still does not call `finished(name:)` after a failed bring-up, matching the backends' own paths; the SDK's default acquire does release. `NucleicRuntimeHost` needed no change. **Validated, exec half** (Linux scratch, HEAD plus this half's files only, because W3's in-flight `Gate/` tests break the live `HydrangeaWorkspacesTests` target): hydrangea `swift build --build-tests` green. HydrangeaWorkspaceRuntimeTests: 9 tests. HydrangeaWorkspacesTests: 61 in 10 suites, 13 new in `Workspace exec providers (C1 D5)`. HydrangeaRuntimeTests: 110 in 18 suites, 2 new. All three together: 180 in 29 suites. `NUCLEIC_CHANNEL=dev swift build --target NucleicCore` green in `swift:6.3-noble` with libsqlite3-dev, and no warning comes from a D5 file. This half needs no `Package.resolved` change: the new product comes from the existing path package. Purity 178 / 8, with zero hits under the workspace roots and the new target. Convergence 549/0; corpora 541/541. **Darwin: not run (VMs disabled).** The app tests are written but not run: `WorkspaceExecAdapterTests.swift` (new) and `composedHostTreatsAVMPlacementAsExecOnly` in `NucleicRuntimeHostContractTests`. | Host half: `hydrangea/Sources/HydrangeaWorkspaces/Host/{WorkspaceHost,WorkspaceHostDelegate}.swift`, `…/VM/VMHostPorts.swift` (fold), `HydrangeaRuntime/Workspace/ContainerSpec.swift` (statics removed); `Sources/NucleicCore/Container/NucleicWorkspaceHost.swift` (new) and the readers above; `NucleicApp.swift`/`NucleicHeadless.swift` (construction only); `Tests/NucleicCoreTests/WorkspaceHostTests.swift`, `hydrangea/Tests/HydrangeaWorkspacesTests/WorkspaceHostTests.swift` (new). Exec half: `hydrangea/Sources/HydrangeaWorkspaceRuntime/**`, `hydrangea/Tests/HydrangeaWorkspaceRuntimeTests/**` (new); `HydrangeaWorkspaces/{Host/WorkspaceEndpointBinder,Lease/WorkspaceExecProvider,VM/VMEngineExecProvider}.swift`, `hydrangea/Tests/HydrangeaWorkspacesTests/WorkspaceExecProviderTests.swift` (new); `…/Exec/WorkspaceExecValues.swift` (`leaseID` only); `HydrangeaRuntime/Host/WorkspaceExec.swift`; `HydrangeaTestSupport/FakeRuntimeHost.swift` (`.vm` arm); `hydrangea/Package.swift` and root `Package.swift` (the new target and product); `Sources/NucleicCore/Runtime/NucleicWorkspaceExec.swift`, `Container/ContainerControlPlane.swift`; the `.vm` arms in `NucleicToolEndpoint`/`NucleicPlatformTools`/`NucleicCredentialPort`; `Tests/NucleicCoreTests/WorkspaceExecAdapterTests.swift` (new), `NucleicRuntimeHostContractTests` (one case), `RuntimeHostPortTests` (two cases) | SDK leg; Linux `NucleicCore`; Darwin CI: root `swift build --build-tests`, `NUCLEIC_CHANNEL=dev swift build --product nucleic-local`, `swift test --skip-build --filter 'Container\|Sandbox\|Reclamation\|NetworkRecovery\|Naming\|Provision\|HydrangeaGateKernelCache\|Seam\|MacVM\|VMManager\|WorkspaceHost\|RegisteredToolListGolden\|LeasedClaudeRun\|CodexMCPArgs\|WorkspaceExecAdapter\|NucleicRuntimeHostContract'` (bar: W4/D1's known `sandboxBuildGuidanceSaysSwiftUnavailableWithoutHostExec` only) | L |
| **D6** ◐ | **Untangle `AppStore`.** Every §2.4 site goes through `WorkspaceHost`; gate providers and lock-event wiring move to the builder; the app's coordinator instance is deleted. **Gate, VM-readout and `.vm` half built 2026-10-16; lifecycle and Control/VM halves built 2026-10-18 (below), committed in 2e582ec21 and 92eab9d5e0 respectively.** No behaviour change intended. **As built:** *(1) One coordinator per host.* The `static let NucleicWorkspaceHost.gateCoordinator` W3 left is deleted. `NucleicWorkspaceHost.gateCoordinator` is now a stored `let`, built in `init` over `.nucleic`, the live policy and `HydrangeaGateLog.nucleic`; copies of a host share it, and two hosts have two. The SDK `WorkspaceHost` gained a defaulted `kernelGateCoordinator: HydrangeaGateCoordinator?` (default `nil`; the app returns its own) plus a default `gateAttachment(for:)` (a `HydrangeaGateEngineAttachment` over that coordinator, `nil` without one); the app keeps its own `gateAttachment`, which attaches only `ContainerEngine`. It is named `kernelGateCoordinator`, not `gateCoordinator`, because a struct cannot hold a non-optional `gateCoordinator` and also witness an optional one, and the default `nil` would then win silently. *Who finds it:* the engine binds execs through `configuration.gate` (`host.execGate`, unchanged), and `ContainerEngine.gateCoordinator` reads that back. The host attaches a started container to **its engine's** coordinator (`engine.gateCoordinator ?? self.gateCoordinator`), so an engine and a manager built by two host values (the `ContainerManager(engine:onSharedContainerRemoved:)` and `ContainerEngine(storageRoot:)` shims) still meet in one coordinator, as they did under `.shared`. `ContainerManager.gateCoordinator` (nonisolated, +Product) is that same lookup. `kernelGateStatus(name:)` asks it, and `AppStore.hydrangeaGateCoordinator` is now `containerManager?.gateCoordinator` (optional, `nil` on Linux). With no gate, `activateHydrangeaGate` installs nothing, the dropped count is 0 and the statuses are empty, which is what the old static returned with nothing attached. NucleicApp, NucleicHeadless and hostd needed no change: the store reaches the host's coordinator through the manager the host built. *Lock events:* the store's `hydrangeaGateLockStateChanged` is removed. `NucleicWorkspaceHost.gateLockEventHandler(_:)` (static, over the coordinator the store found) and the instance `gateLockEventHandler` re-project on `.acquired`/`.released` and ignore `.waiting`, as before. `activateMergeQueue` builds the handler before `setLockEventHandler` and chains it after `recordLockEvent`, both skipped once the store is gone. *(2) Transport and attachment.* `LinuxContainerGateTransport` moved verbatim from `HydrangeaGateContainerTransport.swift` (deleted) to the end of `ContainerEngine.swift`, so it moves with the engine to the Darwin and Linux microVM targets. G1/A5's `gateRecords` is **not** adopted, because that changes what the trace ingests (A5's call). `NucleicKernelGateAttachment` is now `typealias … = HydrangeaGateEngineAttachment`; its descriptor (`.started(_:physicalName:)`) is byte-equal to the old one. *(3) VM readouts are SDK types.* `GuestOS = WorkspaceGuestOS` (MacVMSpec.swift; `init(_:)` and `workspaceGuestOS` remain as identities) and `MacVMResourceSample = WorkspaceUsageSample` (same clamp and `memoryPercent`; `ioBytes` nil). `MacVMEntry = VMEntry` in MacVMManager.swift and the LinuxSupport.swift mirror. The SDK `VMEntry` gained, additively, `ipAddress`, `paused`, `resuming`, `suspendedToDisk` and `booting`, the registry-flag `init(name:ipAddress:os:paused:resuming:suspendedToDisk:booting:owner:)` (state: booting if booting or resuming, else suspended if paused, else running, which is D4's mapping), and `os`. The SDK `init(name:guestOS:state:owner:)` derives the flags from the state. `MacVMWorkspaceEngine` is gone, and `extension MacVMEngine: VMWorkspaceEngine` is direct: `runningVMs`, `changes`, `sampleResourceUsage`, `stop` and `remove` are the engine's own; `kind`, `probe`, `reconcileDisk(keep:)`, `reclaimMemoryNow`, `stopAllForRelocation`, `ensureRunning(VMSpec)`, `exec(_:_:longRunning:)`, the throwing `suspend`/`resume` and `baseStatus(_:)` are added. `localStorageRoot` became `public … URL?` (the witness), and `MacVMManager.storageRoot` reads `engine.storageRoot`. `engine.workspaceEngine` is now the engine itself, and `MacVMWorkspaceEngineError` and `VMEntry.init(_:)` (an identity) remain. *Ambiguous sites:* only `suspend`/`resume` keep a twin (`Bool` vs throwing `Void`), and an untyped `_ = await suspend(name:)` is "ambiguous use" (reproduced with a Swift 6.3 probe). They now say `as Bool` or `let x: Bool` at `MacVMManager.suspendUnlessReactivated` and the engine's three internal sites (the two transparent resumes in `ensureRunning`, the eviction suspend). `runningVMs().map` and macvm-spike need nothing once the readouts are one type, and there is no `MacVMManagerTests.swift`. *(4) `.vm` through the VM manager.* `MacVMWorkspaceExecProvider` (new, `MacVM/MacVMWorkspaceExecProvider.swift`) is an actor over `MacVMManager`. A lease is `manager.ensureRunning(MacVMSpec(vm))`: admission, the eviction ranking, transparent resume and the busy count all apply, and a base variant is refused first. Release is `finished(name:)`, once per lease, which re-arms the idle timer. Exec goes through the new `MacVMManager.exec(_:_:)`, which forwards to the engine's typed exec: an empty workdir is the guest home, and an attributed exec gets Managed Git. Loss comes from `vmChanges()`, the post-mortem from `runningVMs`/`sampleResourceUsage`, and `.pin` is served like `.run`. `NucleicWorkspaceHost.vmExecProvider(manager:)` returns it on macOS and `nil` elsewhere. `NucleicWorkspaceExec.init` gained `macVMManager: MacVMManager? = nil` and the line `vms: macVMManager.flatMap { NucleicWorkspaceHost.vmExecProvider(manager: $0) }` inside `WorkspaceExecAdapter.Providers(…)` (re-apply both if a rewrite of that file drops them). Its only caller, `NucleicRuntimeHost`, does not pass a manager yet, so `.vm` stays unserved there, and `NucleicToolEndpoint` still refuses `.vm`; no product path changed. `VMEngineExecProvider` stays the SDK's provider for an engine-only host (`hydrangead`). *(5) Configuration.* `MacVMEngine.Configuration` gained `queueLabelPrefix` (default `Configuration.productQueueLabelPrefix`, defined in +Product as `xyz.blakeslee.nucleic.macvm.`) and `baseImageProvisioner: (@Sendable (MacVMEngine) -> any VMBaseImageProvisioner)?` (default `nil`, which uses the engine's own resolution); `.nucleic` sets both. The engine's own boots (session `makeInstance` and `bootMaintenance`) pass `configuration.queueLabelPrefix`. The frozen pipeline's `MacVMInstance(...)` calls keep the initializer's default, `MacVMInstance.productQueueLabelPrefix`, which is now an alias of the configuration's (same bytes). `engine.baseImageProvisioner` is `any VMBaseImageProvisioner`, from the configuration. **Lifecycle half built 2026-10-18, committed in 2e582ec21 (after the W5 move).** No behaviour change intended. *(6) Host lifecycle requirements.* The SDK `WorkspaceHost` gained nine defaulted requirements (defaults do nothing, in the new `Host/WorkspaceHostLifecycle.swift`; the protocol file now imports HydrangeaProtocol). Each takes a `WorkspaceFamilies` scope (`.containers`, `.vms`, `.all`), so a site that touched one manager, or both in a fixed order, still does exactly that: `reconcile(keep: WorkspaceOwnerKeep)` (a `nil` family is skipped), `teardown(owner:in:waitForActive:) -> WorkspaceTeardownResidue`, `stopAllForRelocation(_:)`, `reclaim(_:keep:scratchRetention:)`, `prefetch()`, `environmentProfile(inputs: WorkspaceEnvironmentInputs) -> EnvironmentProfile` (the default counts containers from the inventory), `inventory(_:) -> WorkspaceInventory`, `pin(_:ownerGeneration:) -> WorkspacePinLease` and `releasePins(of:)`, plus `release(_ pin:)` and a discardable `pin(_:)`. *(7) The app host drives the managers.* `NucleicWorkspaceHost` stores `containerWorkspaces: ContainerManager?` and `vmWorkspaces: MacVMManager?`: `nil` on a building host, set by the new `init(managing:macVMManager:)`. That init adopts the managers' delegate (`MacVMManager.workspaceHostDelegate`, else the new `ContainerManager.nucleicHostDelegate` over the SDK's new `ContainerWorkspaceManager.hostDelegate`) and the container manager's gate coordinator. With no gate, it holds a coordinator nothing attaches to, so `AppStore.hydrangeaGateCoordinator` still asks the manager. The lifecycle methods forward to exactly the manager calls the store made (the Linux/Windows stubs where those apply). `AppStore` has `@ObservationIgnored lazy var workspaceHost = NucleicWorkspaceHost(managing: containerManager, macVMManager: macVMManager)`, so the init signature, NucleicApp, NucleicHeadless and hostd did not change. *(8) Sites moved:* launch reconcile; all eight teardown sites; relocation; the container half of `reclaimIdleSandboxes` and the manual pass's VM reclaim; the launch prefetch; `localEnvironmentProfile()` (now inputs only); `controlSnapshot`'s session-container and running-VM reads and `runningMacVMs()`; the background-wait pin and its three releases. `AppStore` no longer calls `reconcile`, `teardown`, `stopAllForRelocation`, `reclaimIdleClones`, `prefetchImage`, `materializedContainers`, `admission` or the background-wait marks on a manager. *Control/VM half done 2026-10-18:* the Control buttons/readouts, VM-specific operations, control-plane recovery and storage-root measurement now go through the host (details and current validation below). *Remaining integrations, done 2026-10-19 (with X1, uncommitted):* *(9) `.vm` through the host (A2 P6).* `NucleicRuntimeHost` passes its `macVMManager` to `NucleicWorkspaceExec`, whose `vms` provider is now `NucleicWorkspaceHost(managing: nil, macVMManager:).vmExecProvider()` (the new SDK requirement `WorkspaceHost.vmExecProvider()`, default `nil`), so a `.vm` placement routes through the host to `MacVMWorkspaceExecProvider`. No product path builds a `.vm` placement and `NucleicToolEndpoint` still refuses one, so nothing a user sees changed; the D5 contract test (`composedHostTreatsAVMPlacementAsExecOnly`) builds its host without a manager and is unchanged. *(10) M3 routing.* `WorkspaceHost` gained `macOSBaseImageBranding`, `macOSBaseImageHost(_:)` and `baseImageProvisioner(_:)` (defaults `nil`); `NucleicWorkspaceHost` answers with `MacVMEngine.baseImageBranding` (macOS) and the VM manager's new nonisolated `baseImageHost`/`baseImageProvisioner` (the engine's), for `.vms` only. `HydrangeaWorkspacesMDM` gained the host entry points `MDMServerController.makeFresh(for:config:now:)` and `loadPersistedState(from:for:queue:)`, which take the host's branding and refuse a host without one (`HostRoutingError.noBaseImageBranding`). The frozen pipeline files still pass `MacVMEngine.baseImageBranding` themselves and their `MacVMInstance(...)`/`ensureBaseBundle` calls are unchanged: re-pointing them is M3's move (they leave the app then), and the golden corpus pins their bytes. *(11) The A5 seam.* `HydrangeaGateStreamRecord` (+ resolver and binding records) and the defaulted `HydrangeaGateTransport.records(onRecords:)` / `HydrangeaGateGuestDialer.streamGateRecords(onRecords:)` (`Gate/HydrangeaGateRecords.swift`); the Darwin dialer maps `LinuxContainer.gateRecords(onRecord:)`; `WorkspaceHost.gateTransport(_:name:)` (by logical name; the app answers with the engine's transport for the manager's physical name) and the convenience `gateRecords(_:name:onRecords:)`. The coordinator still subscribes to `events` and the store's feed is unchanged (A5's ingest, after the owner's `-nucleic7` publish), so `AppStore+HydrangeaGate.swift` needed no edit. *(12) `HydrangeadWorkspaceHost` lifecycle.* `adopt(containers:provider:)` (one line in `HydrangeadDaemon`'s rung-2 block) hands it the host-kernel engine and its `HydrangeadContainerExecProvider`; reconcile (owners' session containers, recorded workspaces and scratch prefixes kept), teardown (drain holds up to `teardownDrainTimeout` when asked, remove, first survivor is the residue, unpin), relocation, reclaim (running, unheld, owner neither kept nor pinned; scratch boxes left to the provider's idle timer), prefetch, inventory and pins now drive it. A shell-only daemon (no adopt) keeps every default. A pin holds the host's reclaim only, not the provider's per-container idle timer (that needs a provider change, D1's). | Built: `hydrangea/Sources/HydrangeaWorkspaces/Host/WorkspaceHost.swift` (requirement + defaults), `…/Engine/WorkspaceReadouts.swift` (`VMEntry` fields), `hydrangea/Tests/HydrangeaWorkspacesTests/WorkspaceHostGateTests.swift` (new); `Sources/NucleicCore/Container/{NucleicWorkspaceHost,HydrangeaGateCoordinator,HydrangeaGateDelegate}.swift`, `ContainerEngine.swift` (transport + `gateCoordinator`), `HydrangeaGateContainerTransport.swift` (deleted), `ContainerManager+Product.swift` (attachment alias, `gateCoordinator`, `kernelGateStatus`); `AppStore+HydrangeaGate.swift` (lookup, lock hook removed), `AppStore.swift` (the lock-event call site); `MacVM/{MacVMEngine,MacVMEngine+Workspace,MacVMManager,MacVMManager+Product,MacVMSpec,NucleicVMBaseImageProvisioner}.swift`, `MacVM/MacVMWorkspaceExecProvider.swift` (new); `LinuxSupport.swift` (the `MacVMEntry` mirror); `Runtime/NucleicWorkspaceExec.swift` (init only); `Tests/NucleicCoreTests/HydrangeaGateCoordinatorTests.swift` (the shared-instance test replaced by host ownership, attachment-follows-engine and lock wiring), `MacVMNamingGoldenTests.swift` (3 additions). Lifecycle half (2026-10-18): `hydrangea/Sources/HydrangeaWorkspaces/Host/{WorkspaceHost.swift (requirements), WorkspaceHostLifecycle.swift (new)}`, `…/Lease/WorkspacePinLease.swift` (new), `…/Container/ContainerWorkspaceManager.swift` (`hostDelegate`), `hydrangea/Tests/HydrangeaWorkspacesTests/WorkspaceHostLifecycleTests.swift` (new); `Sources/NucleicCore/Container/{NucleicWorkspaceHost,ContainerManager+Product}.swift`, `LinuxSupport.swift` (stub `nucleicHostDelegate`), `AppStore.swift` (the property and the sites), `AppStore+EnvironmentProfile.swift` (`localEnvironmentProfile()` only), `Tests/NucleicCoreTests/WorkspaceHostTests.swift` (2 tests). Control/VM half also touches `AppStore.swift`, the host/control tests, `NucleicWorkspaceExec.swift` (control-plane recovery only), and `WorkspaceHostControl.swift`; `AppStore+Runtime.swift` remains with its owning slice | **As run (Linux, 2026-10-16, live tree):** hydrangea `swift build --build-tests` green; the built bundle run directly (a sibling's in-flight `hydrangea/Package.swift` made `swift test` fail to load the manifest): HydrangeaWorkspacesTests + HydrangeaWorkspaceRuntimeTests 110 tests in 18 suites, four runs; with HydrangeaRuntimeTests 221 in 36 suites; incl. the new `Workspace host gate and VM readouts (C1 D6)` and `Kernel gate golden (C1 W3)`. Root `NUCLEIC_CHANNEL=dev swift build --target NucleicCore` green in `swift:6.3-noble` (with libsqlite3-dev); `MacVMSpec.swift`, `LinuxSupport.swift`, `NucleicWorkspaceHost.swift`, the gate files and `AppStore*` compile there, while `ContainerEngine.swift`, `ContainerManager+Product.swift` and every `MacVM*` engine/manager file are excluded or `#if os(macOS)`, so they were reviewed by eye. `HydrangeaGateCoordinatorTests.swift` and `WorkspaceHostTests.swift` type-check against the Linux module. Swift 6 probes confirmed the nonisolated `containerManager?.gateCoordinator` read and the `as Bool` disambiguation. `Package.resolved` was not changed by the build. Purity 178 / 8, with zero hits under the workspace roots; convergence 549/0; corpora 541/541. **Darwin: not run (VMs disabled).** CI must pass root `swift build --build-tests`, `NUCLEIC_CHANNEL=dev swift build --product nucleic-local`, `swift build --product macvm-spike`, `swift test --skip-build --filter 'HydrangeaGate\|WorkspaceHost\|MacVM\|VMManager\|Naming\|Seam\|Container\|Sandbox\|WorkspaceExecAdapter\|NucleicRuntimeHostContract\|TraceIngestWiring'` (ContainerNamingGoldenTests, MacVMNamingGoldenTests 13 + 3 new, GateGoldenTests, WorkspaceSeamTests, WorkspaceHostTests unchanged; bar: the known `sandboxBuildGuidanceSaysSwiftUnavailableWithoutHostExec`). Then: macOS VM full; e2e; the Control panel and VM settings checked by hand in the VM. **Lifecycle half + X1 (2026-10-18, live tree):** Linux (`swift:6.3-noble` scratch): hydrangea `swift build --build-tests` green; `swift test --filter 'Workspace\|Container\|Gate\|Seam\|Lease\|MicroVM'` 481 tests in 123 suites + 46 XCTest pass, including the new `Workspace host lifecycle, pins, guest gate transport, control plane`, `Guest gate transport`, `Container control-plane bring-up`, `MicroVM gate dialer`, and the unchanged `Kernel gate golden (C1 W3)`, `Workspace seams`, `Workspace host`; root `NUCLEIC_CHANNEL=dev swift build --target NucleicCore --disable-index-store` green, and `WorkspaceHostTests.swift` type-checks against it. Darwin (owner's Mac, `--build-system native`): SDK package `swift build --build-tests` green; `swift test --filter 'HydrangeaWorkspacesDarwinTests\|Workspace\|Gate\|Seam\|Lease'` 382 tests in 99 suites pass (new `Containerization gate dialer (C1 X1)`). The root `swift build --build-tests` compiles every source target and every NucleicCoreTests file (NucleicWorkspaceHost, ContainerControlPlane, AppStore, WorkspaceHostTests included) **except a sibling's untracked `Tests/NucleicCoreTests/UnknownBackendPersistenceTests.swift:42`** (a GRDB `Row`, which is not `Sendable`, returned from `writer.read`), so the bundle did not link. **The root test run is therefore owed:** `swift test --build-system native --skip-build --no-parallel -j 4 --filter 'Container\|Sandbox\|Reclamation\|NetworkRecovery\|Naming\|Provision\|HydrangeaGate\|Seam\|WorkspaceHost\|WorkspaceExecAdapter\|BackendLaunchGolden\|GateGolden\|Environment'` after a green root build (bar: the known `sandboxBuildGuidanceSaysSwiftUnavailableWithoutHostExec`). The 290-tests-in-62-suites result that run printed came from a stale binary. Purity 180 / 8 (unchanged), zero hits under the workspace roots, tests included; convergence 549/0; protocol-abi 541/541; gate fixtures untouched **Control/VM half built 2026-10-18:** all remaining Control buttons/readouts and VM-specific operations now use defaulted, family-scoped `WorkspaceHost` requirements; `NucleicWorkspaceHost` forwards the exact manager calls. Reclamation weighs the host-provided storage roots. VM presentation values stay typed associated values on the host until the VM manager moves, avoiding a second readout model. The control-plane recovery caller in `NucleicWorkspaceExec` also uses the host. Validation for this half: see the dated note below. | L |
| **E1** ◐ | **Engine observations.** `WorkspaceObservationSink` wired to `HydrangeaNodeTrace.ingest`; C3's app taps for kernel, binding, resolver, environment and loss removed. Needs C3 N2. **Built 2026-10-20 (uncommitted): the sink, the port, the engine hooks and the app install; the gate-derived app taps are NOT removed (below).** **As built:** *SDK (`HydrangeaWorkspaces/Trace/`, new, Foundation-only):* `WorkspaceEngineObservation` (the engines' vocabulary: `execStarted(WorkspaceObservedExec)` {container, generation, execID, session, argv, pid, `agentRuntime` (the exec carries a spawn attempt), `kernelReports`, atMs}, `containerStopped`, `fileWrite`, `networkConnect`, `loss`); `WorkspaceObservationMapper` (pure value, maps it onto `HydrangeaTraceObservation`); `WorkspaceEngineObserver` (the box an engine owns: `setSink`, hooks `execStarted(container:generation:execID:exec:pid:kernelReports:)` and `containerStopped(container:generation:)`, `report(_:)` for writes/connects/loss, `environmentKind`/`namePrefix` for how its workspaces are named); `WorkspaceTraceIngestPort` (`isTraceEnabled`, `ingest(_:)`: the port, so `HydrangeaWorkspaces` has no node dependency); `WorkspaceTraceSink: WorkspaceObservationSink` (a 1024-deep `bufferingOldest` queue and one drain task in front of the port; `observe` never waits). `WorkspaceObservationSink` itself and `WorkspaceEngine.setObservationSink` are unchanged. *Mapping:* an attributed exec/write/connect → a `kernel` observation of one record (type `exec`/`write`/`connect`, `action` `observed`, session = the exec's `WorkspaceExecAttribution.sessionID`, filed under it and placed on its step clock by `atMs` by the node; the engine never names a step), in its own generation namespace `engine:<generation>` with an engine-local per-container sequence, so it can neither collide with nor be mistaken for a redelivery of the guest gate's records; a write's `aux` is the gate's operation numbering, a connect's `path` the gate's `tcp4 a:p` / `tcp6 [a]:p` / `unix p` spelling; **an exec the guest's gate reports itself (`kernelReports`) maps to nothing and is counted (`counters.suppressedKernelReported`), so a gated container's process is not recorded twice**; a maintenance exec (no attribution) is never reported; `containerStopped` → one `environment` observation per session that ran an exec there, coverage `none`, gate text `stopped` (nothing in a stopped instance is observed), and the container's sequence restarts; `loss` → `loss(source: kernel, reason: deliverySink)`. Nothing here claims a coverage facet: the engine's view is positive evidence only. *The sink:* when its queue is full it drops, counts (`readout.shed`) and the next delivery is preceded by one `loss(sessionIDs: [], kernel, deliverySink, count)` (every session, like the app's gate shed); while the trace is off (`port.isTraceEnabled == false`) it queues nothing and reports `status == .disabled` with `readout.ignoredWhileDisabled` rather than staying silent, resuming at once when the trace is switched on; `close()` makes a replaced sink refuse (`rejectedAfterClose`); `quiesce()` for tests and shutdown. *Node:* `HydrangeaNodeTrace: WorkspaceTraceIngestPort` (`HydrangeaNode/Trace/HydrangeaNodeTrace+WorkspaceIngest.swift`; `ingest` was already the nonisolated ordered queue, `isTraceEnabled` = `configuration.enabled`). *Engines (each owns a `WorkspaceEngineObserver`, overrides `setObservationSink`, hooks after the exec runs and in its stop path):* Darwin `ContainerizationWorkspaceEngine` (`startExec` after `process.start()`, `stop(name:)` after the registry entry goes; `kernelReports: configuration.gate != nil`), Linux `HostKernelContainerEngine` (`exec` after `.started`, `teardown`; `kernelReports: configuration.gate != nil`) and `MicroVMContainerEngine` (`exec` after `.started`, `stop`; `kernelReports: configuration.execGate != nil`), and the app's `MacVMEngine` (`workspaceExec` after `.started`, `stop(name:)`; named `mac-vm:<name>` as the shell feed names a guest, `environmentKind: .macVM`; no pid, since the handle's id is not a guest pid; `kernelReports: false`, a guest has no gate yet) with a forwarding `MacVMManager.setObservationSink`. *App:* `AppStore.installHydrangeaTraceEngineSink(_:)` (`AppStore+HydrangeaGate.swift`, called once from the node-creation block of `AppStore+HydrangeaNode.swift`, next to the shell and agent feeds): builds a `WorkspaceTraceSink` over `node.trace`, closes the previous node's sink, and hands it to `containerManager.engine` and (macOS) `macVMManager`; `HydrangeaGateTraceFeed.engineSink`/`engineSinkInstalls` hold it. It is installed whatever the trace flag says (default still off: `AppStore.hydrangeaTraceEnabled`), so a disabled trace reads as `disabled`. **Taps audited, none removed:** (1) `feedHydrangeaTrace(gateEvents:)` and its shed `loss` (kernel, resolver-less) and (2) `feedHydrangeaTrace(environmentChange:)` (called from `HydrangeaGateDelegate`, `Sources/NucleicCore/Container`) are the gate coordinator's stream, which the app consumes (`claimEventConsumer`); the engines do not see it, and moving it needs the coordinator to own an observation sink, which is W3/A3's file, not E1's; (3) `feedHydrangeaTrace(agentExec:)` has **no caller** anywhere in `Sources` or `hydrangea` (so no exec tap exists to double the new one) and is left for C3 A3 (the agent-pid mark, `HydrangeaNodeTraceAgentAttributionTests`); (4) `Sources/NucleicCore/MacVM` and `Container` hold no other trace tap; the shell, agent and broker feeds are other sources. Double ingest is avoided instead by the `kernelReports` rule above. **What C3's A1 acceptance must confirm (Darwin, macOS VM, trace on):** (a) a gated session container records each exec exactly once, from the kernel (`engine:` records absent, `suppressedKernelReported` rising); (b) a container whose gate is `unavailable` (stock kernel) has `kernelReports` true while the kernel reports nothing, so its execs are **missing** rather than doubled: if that shows in the dogfood, `kernelReports` should read the gate's per-container status (`HydrangeaGateCoordinator.status(container:)`) instead of `configuration.gate != nil`; (c) a container stop leaves coverage `none` in the trace until the next gate `environment` change (the coordinator re-pushes on restart; confirm the sessions get their coverage back, since `environment` events replace the node's coverage and reported roots); (d) `engine:`-namespaced `sourceGeneration` and the macOS VM's `container`-kind environment (the node files every `kernel` observation under a `container` ref, so a VM exec is `container` with id `mac-vm:<name>`) read acceptably in the viewer and B7; (e) the container name the engine reports is the physical name, the gate's events carry the logical one, which differ only after a name collision (`ContainerWorkspaceManager.physicalNames`); (f) the sink with the trace off reads `disabled` and the node's `processedBatches` stays 0. **Left:** the agent-pid `environment` from the engine's `agentRuntime` exec (A3's merge semantics), engine-seen writes and network (no engine reports them yet; the vocabulary and mapping are tested), the gate-derived taps above, and E2/E3 | `hydrangea/Sources/HydrangeaWorkspaces/Trace/{WorkspaceEngineObservation,WorkspaceObservationMapper,WorkspaceEngineObserver,WorkspaceTraceIngestPort,WorkspaceTraceSink}.swift` (new); `HydrangeaNode/Trace/HydrangeaNodeTrace+WorkspaceIngest.swift` (new); `HydrangeaWorkspacesDarwin/Container/ContainerizationWorkspaceEngine.swift` and `HydrangeaWorkspacesLinux/{HostKernel/HostKernelContainerEngine,MicroVM/MicroVMContainerEngine}.swift` (observer, `setObservationSink`, two hooks each); `Sources/NucleicCore/MacVM/{MacVMEngine,MacVMEngine+Workspace,MacVMManager}.swift`; `AppStore+HydrangeaGate.swift` (install) and `AppStore+HydrangeaNode.swift` (one call) | SDK leg (fake engine → fake sink → fake ingest, then a real node trace): **As run (Linux scratch, 2026-10-20):** `HydrangeaWorkspacesTests/Trace/WorkspaceTraceObservationTests.swift` (new, 13: session attribution, maintenance, per-container sequence, kernel-reported hold-back, no-sink, stop coverage, restart sequence, VM naming, writes and network, engine loss, shed → loss, disabled/enabled, closed/removed), `HydrangeaWorkspacesLinuxTests/HostKernelObservationTests.swift` (new, 2: a gated engine's exec held back and its stop's environment; an ungated engine's exec reported, a maintenance exec not, the sink removed), `HydrangeaNodeTests/Trace/HydrangeaNodeTraceEngineSinkTests.swift` (new, 5: the node as port, an exec in its session and step, a write and connect classified, a stop's coverage, a disabled trace), `Tests/NucleicCoreTests/TraceIngestWiringTests.swift` (2 added: one sink per node, disabled/active; Darwin only, not run); `swift build --build-tests` green; `Trace\|Observation\|Engine\|ProtocolABIFixture\|Workspace\|Gate` 669 tests, the only failure the known source-inspection test that needs the repo's `Sources/` (`HydrangeaPersistenceStartupGateTests`); trace fixtures and `protocol-abi` byte-identical, convergence 549/0, purity 180 / 8. **Darwin: not run (no VM).** macOS VM: C3's A1 acceptance re-run per the list above; the Darwin filter `swift test --skip-build --filter 'TraceIngestWiring\|WorkspaceTraceObservation\|MacVM\|Seam'` after `swift build --build-tests` | M |
| **N1** | **Windows: move wslc.** `HydrangeaWorkspacesWindows` target with the three files; hostd builds a `WorkspaceHost` | `HydrangeaWorkspacesWindows/**` (new); `Sources/NucleicCore/Container/Windows/**` (removed); `nucleic-hostd/Hostd.swift` | **Owner:** Windows build and the WINDOWS_PORT smoke | M |
| **N2** | **x86_64 kernel and initfs.** `os/kernel/build.sh` `ARCH` parameter and `config-base-x86_64`; the vminitd x86_64 static build | `hydrangea/os/kernel/{build.sh,config-base-x86_64}`; `hydrangea/third_party/containerization/vminitd/Makefile` (x86_64 target only); root `Makefile` (the `vminit-image` arch variable only) | Linux scratch: cross-build both; the QEMU gate suite on x86_64 | M |
| **N3** | **Windows: the Hyper-V utility VM.** Broker `hcs.*`/`vm.*`/`gate.*` RPCs and the C# vminitd client; `HcsWorkspaceEngine` | `windows/NucleicBroker/**` (new files); `HydrangeaWorkspacesWindows/Hcs/**` (new) | **Owner, on hardware:** HCS privilege and SKU, Plan 9 vs virtiofs, a session turn in the VM, gate `observe` events | XL |
| **L1** | **Linux: the cloud-hypervisor VMM.** `CloudHypervisorVirtualMachineManager`/`Instance` (hybrid vsock, `virtiofsd`, API client) | `HydrangeaWorkspacesLinux/CloudHypervisor/**` (new); `hydrangea/Package.swift` (target only) | Linux scratch: API payload and vsock-handshake tests against a fake socket. **Owner or a nested-KVM VM:** boot | L |
| **L2** ✅ | **Linux: the microVM engine** (built 2026-10-16, uncommitted; also covers L1's VMM; as built in §4.2). `MicroVMContainerEngine` over the vendored `LinuxContainer`; TAP and bridge setup. **As built:** `CloudHypervisorVirtualMachineManager`/`CloudHypervisorInstance` (REST client, hybrid vsock, one `virtiofsd` per VM with namespace binds, KVM-unavailable classification), `MicroVMContainerEngine` (kind `linux.cloudHypervisor`), `MicroVMArtifactCache` + `MicroVMRegistryFetcher` (kernel, initfs, rootfs, OCI layout by reference), `MicroVMBridgeNetwork`, `MicroVMRung` and `LinuxHostProbe(view:microVM:hostKernel:linuxVM:)`; K2's additive `HostKernelRegistryRootfs` over the same cache; `LinuxHostEngines.microVMBlocker` (defaulted); vendored patch #23 (public `VsockListener` init + `accept(_:)`). No helpers were extracted from the Darwin engine (`Sources/NucleicCore` was out of scope): `MicroVMProcessHandle`/`MicroVMGateTransport` are the SDK twins it should adopt when it moves. **New Linux build prerequisites:** `libarchive-dev`, `libbz2-dev`, `liblzma-dev`, `zlib1g-dev`, `libssl-dev` (the `hydrangead` `.deb` must depend on them, with `cloud-hypervisor`, `virtiofsd` and util-linux) | `HydrangeaWorkspacesLinux/MicroVM/**` (new); `HydrangeaWorkspacesLinux/Probe/LinuxHostProbe.swift` (the microVM blocker); `HydrangeaWorkspacesLinux/HostKernel/HostKernelRegistryRootfs.swift` (new); `hydrangea/Package.swift` (the vendored package and the target's Linux-conditioned products); `hydrangea/Package.resolved` (additions); `third_party/containerization/…/VsockListener.swift` and `PATCHES.md` (#23) | Linux scratch: the helpers; **KVM leg:** a session turn, gate events in `observe`. **As run (2026-10-16, aarch64, no `/dev/kvm`):** 81 tests in 16 suites green three runs in a row (33 new: the engine's full lifecycle, exec through the vendored client, the privilege rule, gate transport over the vendored gate RPCs, the relay over hybrid vsock, network, readouts, seed, no-KVM, profile; the API payload bytes and client; the vsock handshake and listener; patch #23; cache keying, coalescing, failure, update status, K2's registry source; bridge commands; the ladder), against a fake cloud-hypervisor with a gRPC vminitd stand-in. Real: cloud-hypervisor v54.0 `--version` and its no-KVM exit before the API socket, classified as `hypervisorUnavailable`; virtiofsd 1.13.2 with namespace binds, a hotplug bind and a read-only share; a real bridge (TAP: no `/dev/net/tun`; nftables refused by the box's kernel). Whole-package `swift build --build-tests` green on a HEAD snapshot plus L2 (a sibling's in-flight `HydrangeaNode/Lease` edit broke the live tree). Purity 180/8 with zero hits in L2's files, convergence 549/0, corpora 541/541. **KVM-gated (owner):** a guest boot, vminitd over real hybrid vsock, a session turn with gate events in `observe`, the balloon, TAP and NAT and guest DNS, GHCR pulls through `MicroVMRegistryFetcher`, user-namespace virtio-fs ownership, x86_64, and publishing a cloud-hypervisor-bootable hydrangeaOS kernel and initfs | L |
| **L3** ✅ | **Linux: probe and fallbacks** (built 2026-10-15, uncommitted; as built in §4.3). The §4.3 ladder; the `HostKernelContainerEngine` slot (reports `.unavailable` until K2); shell-only reporting into the profile. **As built:** `LinuxHostProbe` over an injectable `LinuxHostFileView`; slots `LinuxHostEngines` (`microVM` for L2, `hostKernel` for K2, `linuxVM` later) and the gate-probe slot `LinuxHostGateProbing` (default `LinuxHostGateProbe`); `report()` returns the rung with an actionable reason for every rung it skipped, and `profile(hostInUse:)` always offers `.host` (shell-only coverage). Every source is `#if os(Linux)` (an empty module on Darwin and Windows), Foundation and Glibc only; no `HydrangeaWorkspaces/Engine` change. No container runtime by design: the crun `HostKernelContainerEngine` is K2, and `hydrangead` after D5 + L3 runs shell-only on every Linux host until L2 or K2 fill a slot | `HydrangeaWorkspacesLinux/Probe/**` (new); `hydrangea/Tests/HydrangeaWorkspacesLinuxTests/**` (new); `hydrangea/Package.swift` (target, test target, product, `allTargets`) | Linux scratch: probe tests with a fake `/dev/kvm` and a fake kernel identity. **As run (2026-10-15):** 21 tests in 4 suites pass, including the real probe in the scratch container (rung 3: no `/dev/kvm`, securityfs not mounted, cgroup `/../exec-…`) and a real character device standing in for `/dev/kvm`; the `HydrangeaWorkspaces*` filter passes (36 XCTest, 67 swift-testing); whole-package Linux `swift build --build-tests` green on HEAD plus the L3 files; purity 178/8, zero hits under the new roots; convergence 549/0. Darwin build not run (no VM leg): reasoned only, since the module is empty there and has no platform-conditional dependency | S |
| **K1** | **Gate writer rule** (§4.3.1). The `hydrangeaos_gate.writer=` boot parameter and `hg_caller_may_write()`; the ABI README; four QEMU cases | `hydrangea/os/kernel/hydrangeaos_gate/{hydrangeaos_gate.c,README.md}`; `hydrangea/os/kernel/test/gate_test.c` (new cases); `docs/HYDRANGEAOS_KERNEL_GATE.md` (a dated note); `hydrangea/os/kernel/test/run-qemu.sh` (two boots) | Linux scratch: kernel build, `run-qemu.sh` (existing 21 cases plus the new 4). **Built 2026-10-14, uncommitted:** 30/30 checks (23 on the default boot, 7 on the `writer=/hgw` boot) pass under QEMU TCG; no publish and no pin bump (§4.3.1 as built) | M |
| **K2** ✅ | **Rung 2: host-kernel engine** (built 2026-10-16, uncommitted; as built in §4.3.1). `HostKernelContainerEngine` over `crun` and `HostKernelGateTransport` over the host's securityfs; the probe's rung-2 branch. **As built:** the engine, the shared `HostKernelGate` (one per host: it merges every container's plan, registers exec cgroups as subjects, and routes the `events` ring by cgroup id), `HostKernelGateTransport`, `HostKernelGateWire`, `HostKernelCgroups`, `CrunRuntime` over `posix_spawn`, two rootfs sources of K2's own (a directory, and an OCI image layout it unpacks), `HostKernelGateProbe`, `HostKernelRung` and `LinuxHostProbe(view:hostKernel:)`. Probe change: an additive `LinuxHostGateStatus.configurationBlocker` (defaulted `nil`). No `HydrangeaWorkspaces/Engine` change, no ABI change | `HydrangeaWorkspacesLinux/HostKernel/**` (new); `HydrangeaWorkspacesLinux/Probe/**` (the rung-2 branch only) | Linux scratch: transport against a fake securityfs directory. QEMU: the K1 kernel booted as a host with `hydrangead` in the named cgroup runs a session turn with gate events in `observe`. **As run (2026-10-16):** 48 tests in 9 suites pass, three runs in a row. That includes a real `crun` 1.21 create, start, exec, stop, restart and remove in a root scratch container: the exec ran as uid 1000 in its own `exec-…` cgroup, wrote through the identical-path worktree mount, and had its real cgroup inode registered by the coordinator into a fake securityfs. The wire bytes equal the guest client's encoder. Whole-package Linux `swift build --build-tests` is green on HEAD plus K2 (a HEAD snapshot was needed: siblings' in-flight edits broke the live manifest). Purity: zero hits under the new directories. Convergence 549/0, corpora 541/541. **Not run:** the QEMU host boot, because the box has no kernel cache, static Swift SDK or QEMU, and the -j 2 kernel build alone exceeds the hour budget. Darwin: the module is empty there, reasoned only | L |
| **X1** ◐ | **Cleanup.** Remove typealiases and deprecated accessors with no callers. **Two of the W5 move's items done 2026-10-18 (with the D6 lifecycle half), committed in 2e582ec21:** *(a)* `ContainerControlPlane` → the SDK's `WorkspaceControlPlane.bringUp(_:order:…)` with an app typealias (§2.1 row). *(b)* `LinuxContainerGateTransport` and `MicroVMGateTransport` are one `HydrangeaGateGuestTransport` over per-engine dialers (§2.1 gate row). *(c) done 2026-10-19:* P11a had already turned the module-internal `LineSplitter`/`ActivityClock` (`ProcessOutputFraming.swift`) and `withTimeout` (`AbandoningTimeout.swift`) into forwarders to `HydrangeaRuntime`; both files are deleted, and `ContainerizedProcessHandle.swift` / `ContainerizationWorkspaceEngine.swift` use scoped imports (`import class HydrangeaRuntime.LineSplitter`, `…ActivityClock`, `import func HydrangeaRuntime.withTimeout`), so no other HydrangeaRuntime name enters those files. The app's own `withTimeout` in `AFMRequestQueue.swift` is outside C1's files and stays. *(d) done 2026-10-18:* Linux uses the portable `ContainerWorkspaceManager`; the runner's disabled local service is an explicit unavailable engine, and hosts may inject a real SDK engine without importing Containerization into a portable target. *(e) audited 2026-10-18:* retired the unused `MaterializedContainerEntry` alias and zero-caller deprecated `MacVMManager.setEvictionPolicy` plus its stub mirror. Retained the app's compat typealiases (`ContainerManager`, `ContainerEngine`, `ContainerError`, `ContainerizedProcessHandle`, `ContainerControlPlane`, `NucleicKernelGateAttachment`, the remaining readout aliases) and deprecated legacy `ContainerSpec` initializer because each still has callers. *(e′) re-audited 2026-10-19, nothing further retired:* every remaining alias has callers: `ContainerControlPlane` (`NucleicWorkspaceExec.swift:234`), `NucleicKernelGateAttachment` (`WorkspaceHostTests.swift:157`), `ContainerEngine`/`ContainerManager`/`ContainerError`/`ContainerizedProcessHandle` (app-wide; the last at `NucleicWorkspaceExec.swift:208,386`), `HydrangeaGateMode`, `ContainerResourceSample`, `SandboxDNSProbe`, `ContainerDownloadProgress`/`ImageUpdateStatus` (`ControlPanel.swift`), `GuestOS`, `MacVMEntry`, `MacVMResourceSample`, and the LinuxSupport.swift mirrors (a scripted check of every stub member found none without a caller); the deprecated legacy `ContainerSpec` init is still called by `ContainerNamingGoldenTests` (a golden, so it stays). *(f) kept:* the `NucleicMDM` shim still has callers (`import NucleicMDM` in `MacVM/{NucleicMacOSBaseImageHost,MacVMEngine+Provision,MacVMEngine+MDM,MacVMEngine+MDMDiagnostics,MacVMPackage}.swift`, `Sources/mdm-spike/main.swift`, `Tests/NucleicCoreTests/MacOSBaseImageGoldenTests.swift`, and root `Package.swift`); it goes with M3, when the pipeline files leave the app and `.nucleic` moves beside `NucleicMacOSBaseImageHost`. *(g) kept:* `ContainerizedProcessHandle` (macOS-only `HydrangeaWorkspacesDarwin`) and `MicroVMProcessHandle` (Linux-only `HydrangeaWorkspacesLinux`) cannot be one type by a typealias: each target compiles on one platform only (the two are near-copies over the same vendored `LinuxProcess`, but a typealias in one target cannot name a type in the other). Folding them needs a shared Containerization-backed target that builds on both (a Package.swift change), so it waits for the D4 move. **What remains for X1:** (f) and (g) above, with M3 and D4. | the app's compat files only; the SDK twins | macOS VM full; SDK leg | S |

*2026-10-18 (D6 Control/VM half and X1 Linux manager cleanup).* D6 now routes the listed
Control and VM operations through the host, preserving manager call ordering, availability guards,
retained base-build tasks and the Done-reap predicate. `WorkspaceHostControl.swift` supplies empty
readouts and no-op operations for older/configuring-only hosts. The seven associated presentation
values default to `Never`; the app binds its existing types rather than copying or changing them.
Linux no longer mirrors container lifecycle policy or naming: the app's product adapter compiles on
every platform, with the portable manager over an unavailable engine when no Linux engine is wired.
No portable target gained a Containerization dependency. The gate transport documentation now names
the shared SDK transport and both engine dialers. Existing golden expectations and all fixture bytes
are unchanged. The zero-caller retirements above were confirmed across the repo's Swift/native sources.

Darwin (three authorized `host_exec` calls, `--build-system native`): build 1 failed in B6's
`ClaudeCodeBackend.swift:1478` Sendable closure plus an edit during compilation; its D6 forwarding
error was corrected. Build 2 failed at P11a's `ApprovalServerRegistry.swift:2` importing
`HydrangeaToolServer`, with `MCPApprovalServer.swift` edited during the build. Build 3 failed at
B6's `AppStore+ProjectConvergence.swift:154:23` (private `controllers` access), C5's
`Runtime/NucleicPlatformTools.swift:2713:13` (`stderr` redeclaration), and another concurrent
`AppStore+ProjectConvergence.swift` edit. No sibling file was fixed here. The requested container/host/golden and expanded wave-19 auth/backend/Control filters
are both unrun, because no fresh root test bundle linked. Logs:
`.build/c1d6b-darwin-build.log`, `.build/c1d6b-darwin-build-fix.log`,
`.build/c1d6b-darwin-final-build.log`. No VM tool was used. Purity 180 / 8; convergence 549/0;
protocol-ABI 541/541 byte-identical; all corpora and existing golden expectations unchanged.
Linux: live-tree SDK build hit C5's missing `cwd` argument in
`HydrangeaWorkspaceRuntimeTests/WorkspaceLeaseRuntimeTests.swift:110`; shared-path attempts also
hit ENFILE in dependencies even at `-j 1` with root indexing disabled. Container-local SDK validation (fresh `swift:6.3-noble`, HEAD plus the host files and host tests):
`swift build --build-tests` passes; the `Workspace|Container|Gate|Seam|Lease|MicroVM` filter passes
482 Swift Testing tests in 123 suites and 36 XCTest tests. The snapshot needed the ignored
`claude-midturn-resume/h-predefer2/hooks.log` copied verbatim and a repository-root marker plus the
app source for source-inspection tests; no test expectation or fixture byte changed. The final
Swift Testing pass ran the built bundle directly after those snapshot inputs were restored.
Root Linux: `NUCLEIC_CHANNEL=dev swift build --target NucleicCore -j 2` passes on a full
HEAD-plus-slice snapshot (only the owned `AppStore` and recovery hunks overlaid, leaving sibling
edits out). The updated `Tests/NucleicCoreTests/WorkspaceHostTests.swift` also type-checks against
that module. Reusing the SDK scratch initially exposed stale `Containerization*.swiftmodule`
files to `canImport` in the root build; removing those unused modules restored the correct Linux
import view, confirmed with a compiler probe. No dependency or source guard was changed to hide
that cache contamination. Temporary test artifacts and SwiftPM download caches were removed to
fit the local disk. The required shared `hydrangea/.build/c1d6b` scratch path and both disposable
Linux containers are removed after validation. Integrated live-tree Linux and Darwin gates are
left to the wave verifier once sibling edits settle.

*2026-10-19 (D6's remaining integrations and the rest of X1; uncommitted; details in the D6
items (9)–(12), the M3 row and the X1 row).* No behaviour change: `.vm` now routes through the
host but no product path builds one; the M3 and A5 seams have no caller yet; the daemon's
lifecycle acts only once rung 2 adopts its engine.
- **Files.** SDK: `Host/WorkspaceHost.swift` (five routing requirements),
  `Host/WorkspaceHostRouting.swift` (new, defaults and `gateRecords`),
  `Gate/HydrangeaGateRecords.swift` (new), `Gate/HydrangeaGateCoordinator.swift` (the `records`
  requirement), `Gate/HydrangeaGateGuestTransport.swift` (dialer requirement and forwarding);
  `HydrangeaWorkspacesDarwin/Gate/LinuxContainerGateTransport.swift` (record mapping),
  `…/Container/{ContainerizedProcessHandle,ContainerizationWorkspaceEngine}.swift` (scoped imports),
  `…/Container/{ProcessOutputFraming,AbandoningTimeout}.swift` (deleted);
  `HydrangeaWorkspacesMDM/MDMServerController+Host.swift` (new);
  `HydrangeadCore/Workspaces/HydrangeadWorkspaceHost.swift`, `HydrangeadCore/HydrangeadDaemon.swift`
  (the one `adopt` line). App: `Container/NucleicWorkspaceHost.swift` (routing section),
  `MacVM/MacVMManager.swift` (two nonisolated accessors), `Runtime/NucleicRuntimeHost.swift` (the
  manager passed), `Runtime/NucleicWorkspaceExec.swift` (the `vms` provider through the host).
  Tests: `HydrangeaWorkspacesTests/WorkspaceHostRoutingTests.swift`,
  `HydrangeaWorkspacesMDMTests/MDMHostRoutingTests.swift`,
  `HydrangeadCoreTests/HydrangeadWorkspaceHostTests.swift` (new, suite
  `HydrangeadWorkspaceHostLifecycleTests`), `HydrangeaWorkspacesDarwinTests/LinuxContainerGateDialerTests.swift`
  (record mapping), `Tests/NucleicCoreTests/WorkspaceHostTests.swift` (two routing tests).
- **Linux** (fresh `swift:6.3-noble` scratch, tree copied to container-local disk, `-j 2`; HEAD for
  the in-flight sibling files: C5's `HydrangeaNode`/`HydrangeaConvergence`/lease files, which did
  not compile mid-edit): hydrangea `swift build --build-tests` green; `swift test --filter
  'Workspace|Container|Gate|Seam|MDM|Hydrangead'` 474 Swift Testing tests in 116 suites plus 46
  XCTest, with one failure, `HydrangeaPersistenceStartupGateTests:145`, a source-inspection test
  that needs the `.git` root marker the copy omitted (no source involved). New suites green:
  `Workspace host routing and gate records`, `MDM host routing (C1 M3)`,
  `HydrangeadWorkspaceHostLifecycleTests`; unchanged and green: `Workspace seams`, `Workspace host`,
  `Workspace host lifecycle…`, `Workspace host gate and VM readouts`, `Kernel gate golden (C1 W3)`,
  `HydrangeadWorkspaceHostTests`. Root `NUCLEIC_CHANNEL=dev swift build --target NucleicCore`
  green, and `WorkspaceHostTests.swift` type-checks against it.
- **Darwin** (owner's Mac, `--build-system native`, one `host_exec`): `HydrangeaWorkspaces`,
  `HydrangeaWorkspacesDarwin`, `HydrangeaWorkspacesMDM` and `NucleicMDM` compiled with no error;
  the root build stopped in P11b's in-flight move, `hydrangea/Plugins/HydrangeaPluginClaude/ClaudeCodeBackend.swift`
  (184 errors, first at `:576:35`, app types not yet visible to the plugin), before `NucleicCore`.
  The root filter `Container|Sandbox|Reclamation|NetworkRecovery|Naming|Provision|HydrangeaGate|Seam|WorkspaceHost|WorkspaceExecAdapter|BackendLaunchGolden|GateGolden|Environment|Control|MDM|RuntimeHost`
  and the SDK `HydrangeaWorkspacesDarwinTests` run are owed once P11b lands. Log:
  `.build/c1r-darwin-build.log`.
- **Gates.** Purity 180 / 8 (unchanged; zero hits under the workspace roots), convergence 549/0,
  protocol-ABI 541/541 byte-identical; no golden expectation or fixture byte changed.
- **What remains for C1 to be done:** the moves D4 (VM engine and manager into
  `HydrangeaWorkspacesDarwin`/the SDK) and M3 (the base pipeline, then the `NucleicMDM` shim and
  X1's process-handle twins), with M2's remaining pipeline files; E1 (engines feed the trace);
  C3 A5's ingest on the new seam (the pre-publish half is built 2026-10-21: the coordinator subscribes to `records(onRecords:)` and keeps the binding table, see the C3 plan's A5; the trace-side ingest and `capture` wait on the publish); W2b, K1 and the N1–N3 Windows slices (see their rows); the owner steps (KVM boot, Windows hardware, `hydrangeaos-kernel`
  publish, a macOS base build with UAMDM, real-container e2e on a physical Mac); and the owed Darwin
  root test runs for D6 and this wave.

*2026-10-20 (D4 host-data groundwork; uncommitted; details in the D4 row and §2.3.3).* The D4 and
M3 moves were re-scoped by the supervisor. The engine and pipeline must move together (31 files,
about 15.5k macOS-only lines), and two owner-approved builds cannot converge on that, so this wave
built only the SDK ports, the app's values, and the engine reads that can go through them without
moving a file. No file moved and no behaviour changed.

- **SDK.** `HydrangeaWorkspaces/VM/VMEngineSettings.swift` (`VMEngineSettings`,
  `VMHardwareSettings`, `VMLinuxArtifactSources`, `VMEngineSettingKeys`, `FixedVMEngineSettings`),
  `VM/VMGuestBranding.swift`, and `HydrangeaWorkspacesTests/WorkspaceVMHostDataTests.swift`.
- **App.** `MacVM/NucleicVMHostData.swift` (`NucleicVMEngineSettings`, `.nucleic` keys and
  branding). `MacVMEngine.Configuration.settings`/`.guestBranding` default to the app's values in
  `MacVMManager+Product.swift`. The `MacVMSettings` reads in `+Base`, `+LinuxBase`,
  `+LinuxProvision` and `+Reprovision`, plus `+LinuxProvision`'s state paths and report title, now
  go through the configuration. `nucleicCurrent()` delegates to the settings port.
- **Validation.**
  - *Linux (swift:6.3-noble, container-local copy, `-j 2`).* The full SDK build stopped in
    siblings' in-flight files: `HydrangeaPluginClaudeTests/ClaudeTokenProxyTests.swift:7` imports
    `NucleicCore`, and `HydrangeaNode/Convergence/HydrangeaNodeLanes.swift:1523` is mid-edit. A
    subset package (`HydrangeaProtocol`, `HydrangeaWorkspaces`, `HydrangeaWorkspacesMDM` and their
    tests) built green. The filter `Workspace|Container|Gate|Seam|MDM|VM|MacOSBase` passed 171 Swift
    Testing tests in 32 suites, the new `Workspace VM host data (D4)` suite among them, plus 36
    XCTest.
  - *Root `NucleicCore` on Linux.* It compiled `NucleicVMHostData.swift` with no diagnostics; the
    module stopped only in A2's in-flight Claude move (`Claude/ApprovalServerRegistry.swift:72`,
    `Runtime/NucleicCredentialPort.swift:249`, `Runtime/NucleicRuntimeAdapters.swift:118`,
    `NucleicWorkspaceExec.swift`, `SessionController.swift`).
  - *Darwin (owner's Mac, `--build-system native`).* Root `swift build --build-tests` green. The
    filter `MacVM|Naming|MacOSBaseImage|Container|Sandbox|Provision|HydrangeaGate|Seam|WorkspaceHost|GateGolden|Control|MDM`
    ran 556 tests in 73 suites with 5 failures: the known
    `sandboxBuildGuidanceSaysSwiftUnavailableWithoutHostExec`, and four `SessionControllerTests`
    (`conversationalModeResumesPerTurnAndStaysAlive`, two revert tests,
    `interruptQueueActionStopsCurrentTurnAndSendsQueuedMessages`), matched by `Control`, in a file
    siblings are moving, with nothing VM-related. These all passed: `MacVMNamingGoldenTests`,
    `MacOSBaseImageGoldenTests`, `ContainerNamingGoldenTests`, `GateGoldenTests`, `WorkspaceHostTests`,
    `MacVMTests`, `MacVMAdmissionTests` and `MacVMExecTimeoutTests`. Logs:
    `.build/c1d4-darwin-{build,test}.log`.
- **Gates.** Purity 180 / 8 (unchanged; zero hits under the workspace roots), convergence 549/0,
  protocol-ABI 541/541; no golden expectation or fixture byte changed.
- **Not done, by decision:** no `git mv`, so the `NucleicMDM` shim, the app `OCIArtifact` wrapper,
  the `ContainerError` alias and the process-handle twins all stay (each still has callers or waits
  on the move).
- **What remains for C1 to be done:** the D4+M3 move per §2.3.3 (31 files, the literal and
  settings mappings, the public surface, an iterative Darwin loop of about eight single-target
  type-checks), then X1's shim and process-handle twins; E1; C3 A5's ingest; W2b, K1 and N1–N3; the
  owner steps listed above.

### 8.3 Ordering

```
W1 ─┬─ W2 ── W2b
    ├─ W3 (after C3 A1) ───────────────────┐
    ├─ W4 ── W5 ──┐                         │
    ├─ D1 ── D2 ──┼─ D5 ── D6 ── E1 (after C3 N2) ── X1
    ├─ D3 ── D4 ──┘                                   │
    │    └── M2 ── M3 (after D4) ─────────────────────┘
    └─ M1 ── M2
    N2 ── L1 ── L2 (after D2) ── L3 ── K2 (after K1 and W3)
    K1 (kernel only; can start now)
    N1 ── N3 (after D5 and N2)
```

- **The MDM column (M1–M3).** M1 needs only W1, and M2 needs D3 (for `VMBaseMaintenance`) and M1.
  M2 and D4 touch disjoint files, so they can run in parallel; M3 waits for D4 because it moves its
  files into `HydrangeaWorkspacesDarwin`. X1 waits for M3. None of these block `hydrangead`'s start.
- **The writer-rule column (K1–K2).** K1 edits only the kernel tree and its tests, which neither W3
  nor C3 A1 touches, so it can run now in parallel with everything. K2 implements the
  `HydrangeaGateTransport` protocol that W3 brings into the SDK (W3 waits for C3 A1), fills the slot
  L3 defines, and reuses L2's rootfs helpers. Shipping K1 before C3 A1 lands is safe: with the boot
  parameter absent, the kernel behaves exactly as today.

- **`hydrangead` (D1 of the platform plan) may start after D5 plus L3** (owner decision 2026-10-14,
  §9 item 8). At that point every engine a Linux host needs is behind `WorkspaceHost`, and the daemon
  runs shell-only until L2 lands; L1–L2 then turn coverage to `full` on hosts with KVM, and K2 to
  `full` on hydrangeaOS hosts without KVM. D6, E1, K2, M1–M3, N1, N3 and X1 do not block it.
- W4 and D1 touch different files and run in parallel; so do D3 and W5.
- N1 is a pure move, validated only by the owner on Windows, so it is scheduled whenever the owner
  has a Windows session; nothing depends on it except N3.
- L1 does not need N2 on an arm64 Linux host; it does on x86_64.

---

## 9. Risks, decisions, open points

### The two riskiest decisions

1. **Moving `ContainerManager` and the VM policy into the SDK as portable code (W4–W5, D3–D4),
   instead of leaving policy in the app and moving only mechanisms.** The policy actor is 1,749 lines
   of hard-won concurrency fixes (lifecycle barriers, joinable starts, recovery deadlines, clone
   reclamation), and it has only ever run on macOS. Moving it is what lets `hydrangead` and the Linux
   and Windows engines share one tested lifecycle instead of three, and what deletes the
   hand-mirrored `LinuxSupport.swift` stub that has drifted before (KG
   `NucleicCoreLinuxBuildBreak2026-08-31`). The risk is regressing a wedge fix during the
   seams-in-place step. Mitigations: seams are added in place first (W4) and the move is a rename
   (W5); the macOS container suites and the real-container e2e gate both slices; logging keeps its
   `os` behaviour on Darwin through the portable shim, so field diagnostics stay comparable.

2. **Reusing the vendored Containerization host framework on Linux under a cloud-hypervisor
   `VirtualMachineManager` (L1–L2), and putting HCS plus the vminitd gRPC client in the C# broker on
   Windows (N3).** On Linux this bets that `LinuxContainer`'s assumptions (hotplug semantics, relay
   ports, timing) hold over hybrid vsock and `virtiofsd` the way they hold over VZ. If they do not, the
   fallback is a smaller Linux-only engine driving `Vminitd` directly, which loses shared code but not
   the design. On Windows it bets that HCS is usable for a third-party Linux compute system without
   elevation on the SKUs users have, which is **UNVERIFIED**. If it is not, Windows stays on wslc with
   `shellOnly` coverage and the Windows kernel-gate goal slips to an elevated helper. Both legs are
   owner-validated, so a failure would surface late; N3 is therefore last in its column and blocks
   nothing else.

### Other risks

- **The SDK grows Apple-heavy, and its Linux graph grows** (grpc-swift, NIO, async-http-client via
  `HydrangeaWorkspacesLinux`). Mitigation: the pure targets do not depend on it, and CI's SDK leg
  filters.
- **C3's app slices (A1, A3, A5) edit the gate and engine files before W3 and D2 move them.** W3
  waits for A1; A3 and A5 are written against whichever location exists when they start, and the
  mover carries them.
- **Image-baked product paths** (`/run/nucleic`, `/opt/nucleic`) persist in the guest contract. They
  are host-supplied values, not SDK literals, so the purity gate stays green, but a neutral image
  contract is future work.
- **cloud-hypervisor's `virtiofsd` per share** costs a process per mount; a session container has
  three to five mounts. Acceptable; measured in L2.
- **Nested virtualization on rented VMs is uneven.** The ladder handles it; the UI must make the
  coverage level obvious so users do not assume `full`.
- **The MDM pipeline is the least testable code that moves** (owner decision 2026-10-14). It needs
  a live macOS guest and a UAMDM approval, and has a history of 30-minute builds broken by one
  quoting change. Mitigations:
  - the golden corpus pins every chosen byte before anything moves;
  - M2 restructures in place, and M3 is a pure move;
  - M2 and M3 each need a real base build and enrolment before they merge.
- **A second writer for the gate** (K1) widens the kernel's trust boundary on hydrangeaOS hosts. It
  is off unless the boot parameter is present, needs both the named cgroup and `CAP_MAC_ADMIN`, and
  has the four QEMU cases; the microVM guests never set it.

### Decisions (owner, 2026-10-14)

All eight were decided on 2026-10-14. Items 2 and 6 went against the recommendation and widen C1.

1. **Linux hosts use cloud-hypervisor**, not Firecracker (§4.1). *Decided 2026-10-14, as
   recommended.*
2. **The macOS base-image (MDM) pipeline moves into the SDK in C1** (§2.3, §2.3.1, §2.3.2; slices
   M1–M3). *Decided 2026-10-14, against the recommendation to keep it in Nucleic behind
   `VMBaseImageProvisioner`.* The brand strings and the user's inputs become host-supplied, and a
   golden corpus keeps Nucleic's generated inputs byte-identical.
3. **The `nucleic` brand stem extends to the new SDK workspace roots** (§1.9). *Decided 2026-10-14,
   as recommended.* Built in W2 for every `hydrangea/{Sources,Tests}/HydrangeaWorkspace*` directory;
   the import allowlist is W2b.
4. **The gate kernel publishes as `hydrangeaos-kernel`** (arm64 and x86_64), with `nucleic-kernel`
   kept as an alias until the pins bump (§7.1). *Decided 2026-10-14.*
5. **The Windows C# broker owns HCS**: `hcs.*`, `vm.*` and `gate.*` RPCs, with `vminitd` gRPC over
   hvsocket (§3.2), rather than a Swift HCS binding in hostd. *Decided 2026-10-14, as recommended.*
6. **The hydrangeaOS-as-host-OS gate writer rule ships in C1, not C4** (§4.3, §4.3.1; slices K1–K2).
   *Decided 2026-10-14, against the recommendation to defer it to C4.* K1 (kernel) can start now. K2
   (engine and transport) follows W3's gate-core move, which itself waits for C3 A1.
7. **`linuxVM` on Linux hosts is exec-only in C1** (no computer-use surface; §4.2). Computer use
   there is served remotely by the RUNNER §4.1 broker until a later item. *Decided 2026-10-14, as
   recommended.*
8. **`hydrangead` may start after D5 and L3** and runs shell-only on Linux until L2 (§8.3). *Decided
   2026-10-14, as recommended.*

### Open points

- HCS privilege and Windows Home support; Plan 9 vs virtiofs throughput (N3, owner, hardware).
- Whether this environment's Linux VM exposes nested `/dev/kvm` (would make the KVM leg
  agent-runnable).
- Which rented-VM providers the owner targets, and whether they expose `/dev/kvm` (§4.4).
- `passt` vhost-user compatibility with cloud-hypervisor for a rootless network mode (§4.2).
- ~~Whether A2 P6 or C1 W1 performs the `agentHome*` rename.~~ A2 P6 did it; W1 only moved the file.
- The neutral tag scheme for the next `vminit` initfs publish (§7.1); `HydrangeaOSPins` waits for it.
- `crun` packaging in the hydrangeaOS apt repo for K2 (§4.3.1).
