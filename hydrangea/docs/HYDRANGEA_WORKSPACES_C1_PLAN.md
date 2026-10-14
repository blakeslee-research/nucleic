# Hydrangea C1: workspace engines into the SDK

Status: PROPOSED, 2026-10-14. Item C1 of
[HYDRANGEA_PLATFORM_PLAN.md](HYDRANGEA_PLATFORM_PLAN.md#track-c-workspaces-and-tracing-second-priority-c2-can-start-now).
Nothing here is built yet. D1 (`hydrangead`) waits for this item (owner decision 2026-10-09), so
the order of §8 is chosen to unblock D1 as early as possible without breaking the app between slices.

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
inputs, which it passes in.

### 1.4 Spec

```swift
public enum WorkspaceSpec: Sendable, Equatable {
    case host
    case container(ContainerSpec)   // session, control or scratch, by ContainerSpec.role
    case vm(VMSpec)                 // macOS or Linux guest
}
```

**`ContainerSpec` moves** from `HydrangeaRuntime/Workspace/ContainerSpec.swift` into
`HydrangeaWorkspaces` with these changes, all source-compatible for the app through deprecated
accessors in an app extension:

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
typealias until the last caller is renamed. `GuestOS` moves with it.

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
    public var mode: HydrangeaGateMode     // off | observe | enforce (moves from the app)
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

- **Words.** Extend `tools/hydrangea-purity/check.py` so the brand stem `nucleic`, today applied to
  `hydrangea/Plugins` only (`PLUGIN_BRAND_STEMS`), also applies to
  `hydrangea/Sources/HydrangeaWorkspaces*` and `HydrangeaWorkspaceRuntime`. These are new roots with
  a zero baseline, so every hit is a new hit and fails. The design stems (`orchestra`, `nvrsion`, …)
  apply everywhere as today. One consequence is designed in: the gate projection's
  `orchestraLockOwner` provider becomes `lockIdentity(of:)` (it is only a comment mention today, which
  the lint ignores, but the provider name must stay neutral).
- **Imports.** A second rule in the same script: files under `HydrangeaWorkspaces/` and
  `HydrangeaWorkspaceRuntime/` may import only `Foundation`, `HydrangeaProtocol`, `HydrangeaCore`,
  `HydrangeaRuntime` (runtime adapter only) and `HydrangeaWorkspaces`. `import os` is replaced by the
  `#if canImport(os)` + `PortableLogging.swift` shim pattern already used by `HydrangeaLockFence`.
- **Platform targets** (`…Darwin`, `…Linux`, `…Windows`) are word-gated too, but import-free.
- **Not a word hit:** `ghcr.io/blakeslee-research/…` pins and `hydrangeaos` names. **Is a word hit:**
  `nucleic-kernel`, which is why §7.1 renames the gate kernel package.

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
| `Container/ContainerManager.swift` | `HydrangeaWorkspaces/Container/ContainerWorkspaceManager.swift` | product parts split out first (§2.2) |
| `Container/ContainerControlPlane.swift` | `HydrangeaWorkspaces/Container/WorkspaceControlPlane.swift` | over the binder port (§5.2) |
| `Container/ContainerEngine.swift`, `+Rootfs.swift` | `HydrangeaWorkspacesDarwin/Container/` | configuration-injected (§2.2); the git/gh shim sources stay in the app's provisioner |
| `Container/ContainerizedProcessHandle.swift`, `MemoryBalloon.swift`, `OCIArtifact.swift` | `HydrangeaWorkspacesDarwin/Container/` | verbatim |
| `Container/HydrangeaGateProjection.swift`, `HydrangeaGateCoordinator.swift` | `HydrangeaWorkspaces/Gate/` | portable; `.shared` removed (§5.3) |
| `Container/HydrangeaGateContainerTransport.swift` | `HydrangeaWorkspacesDarwin/Gate/` | verbatim (it is generic over `LinuxContainer`, so Linux reuses it, §4.2) |
| `Container/CommandInterceptor.swift` | **stays** | product instrumentation; reached through the provisioner port |
| `MacVM/MacVMEngine.swift`, `+Base`, `+Readiness`, `+HostPaths`, `+ShellDrain`, `+Linux{Base,Config,Provision,ArtifactCache}`, `MacVMExecChannel`, `MacVMAgentClient`, `MacVMSpec`, `MacVMBackgroundLog` | `HydrangeaWorkspacesDarwin/VM/` as `VZWorkspaceEngine` | the generic VM mechanism |
| `MacVM/MacVMManager.swift` | split: VM policy → `HydrangeaWorkspaces/VM/VMWorkspaceManager.swift`; base-image controls stay | §2.3 |
| `MacVM/MacVMSurface.swift` | protocol + key map → `HydrangeaWorkspaces/VM/`; `Notification.Name` and the AppKit side stay | |
| `MacVM/MacVMEngine+{MDM,MDMDiagnostics,MDMPolicyPass,ConsentGrant,PolicyGrants,QuietNotifications,InstallApps,InstallPackages,Computer,ComputerAgent,GitCredentials,Provision,Provision27,Reprovision}`, `MacVMPackage` | **stay in the app**, as `NucleicMacOSBaseProvisioner` | product pipeline (§2.3) |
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
| `HydrangeaGateCoordinator.shared` (`ContainerEngine.swift:915,1018`; `ContainerManager.swift:583,594`) | gate push and status | coordinator injected by `WorkspaceHost` (§5.3) |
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
| `containerHealthLog` (`os.Logger`) | logging | the portable logging pattern |

### 2.3 VM entanglements, by symbol

| Symbol | Port after C1 |
|---|---|
| `MacVMSettings.vmCPUs`, `vmMemoryGiB`, `baseDiskGiB`, `defaultVM*` | `WorkspacePolicy.resources` |
| `maxConcurrentVMs`, `maxConcurrentTotalVMs`, `vmQueueTimeoutSeconds`, `doneReapGraceSeconds`, `defaultIdleTimeoutSeconds` | `WorkspacePolicy.capacity` / `.lifecycle` |
| `sshUser`, `defaultSSHUser`, `agentPassword` | `VMGuestCredentials` (a host-supplied value; the password stays where the app keeps it and is passed in) |
| `basePrebuiltPath`, `linuxBasePrebuiltPath`, `linuxKernelURL`, `linuxInitrdURL`, `linuxRootfsURL/Image`, `linuxModulesManifestURL`, `restoreImageURL/Path`, `defaultLinuxOSVersion` | `VMBaseImageRef` / `WorkspaceArtifacts` |
| `selectedPackageIDs`, `bundledAppPaths`, `pendingBaseCarry*`, `policyLane`, `holdBaseOnMDMFailure*` | app-only, inside `NucleicMacOSBaseProvisioner` |
| `linuxBaseBuildDebug*` | a `VMBaseImageRef` build option |
| `MacVMManager.setEvictionPolicy` (`AppStore.swift:4661`) | `WorkspaceHostDelegate.rankEvictableVMs(_:)` |
| `MacVMManager.setSurfaceHost` (`AppStore.swift:7031`) | `WorkspaceHost.setSurface(_:)`, app implementation unchanged |
| `setBaseProvisionObserver`, `presentOperatorAssist` (`AppStore.swift:7205,7287`) | `WorkspaceHostDelegate.presentVM(_:visible:reason:)` |
| `MacVMManager.vmName`, `linuxVMName` (read `ContainerManager.channelSuffix`) | `WorkspaceNaming.vm(for:os:)` |
| `MacVMEngine.defaultStorageRoot` → `Nucleic/macvms` | `WorkspaceArtifacts.vmStorageRoot` |
| `buildBaseImage`, `deleteBaseImage`, `revalidateBaseMDMPolicy`, `forceCancelBaseWork`, `installAppsIntoBase`, `installPackagesIntoBase`, `reprovisionStaleBaseImagesIfNeeded`, `baseMaintenanceVM` | `VMBaseImageProvisioner` port, implemented by the app |

**Decision: the macOS base-image build stays in Nucleic for C1.** The engine needs only a ready
bundle (`VMBaseImageProvisioner.readyBase(for: .macOS) -> VMBundleRef?`). The pipeline behind it
(MDM through `NucleicMDM`, Vision-driven consent grants, notification quieting, app installs) is
large, product-shaped and macOS-only, and nothing in D1 needs it: `hydrangead` on Linux never boots a
macOS guest, and M5 (a laptop leasing the desktop's macOS VM) has the Nucleic app on the serving Mac.
A `hydrangead` on a Mac can boot VMs from an already-built base. Moving the builder is a later,
separate item. The **Linux** guest base build (`+LinuxBase`, `+LinuxProvision`,
`+LinuxArtifactCache`) moves with the engine, because it is driven by hydrangeaOS artifacts and is
what a `hydrangead` Mac needs to serve `linuxVM`.

### 2.4 `AppStore` entanglements, by symbol

| `AppStore` site | Today | After C1 |
|---|---|---|
| `NucleicApp.swift:104,135`, `NucleicHeadless.swift:92-106` | build `ContainerEngine`/`ContainerManager`/`MacVMManager` (twice) | one `WorkspaceHost.make(configuration:delegate:)` call, shared by both |
| `activateHydrangeaGate()` (`AppStore+HydrangeaGate.swift:17`) | installs `HydrangeaGateProviders` on `.shared` | `WorkspaceHost.gate.install(providers)` |
| `hydrangeaGateEventsDidArrive`, `surfaceHydrangeaGateEventsInFeed` (`+HydrangeaGate.swift:49,74`) | event sink → shell viewer | unchanged consumers of `WorkspaceHost.gate.sink` |
| `orchestraLockOwner(of:)` (`AppStore.swift:14318`) | lock identity for the projection | the app's implementation of `lockIdentity(of:)` |
| `reconcile(activeSessions:)` (`AppStore.swift:4912-4913`) | disk GC with keep sets | `WorkspaceHost.reconcile(keep:)`; keep sets from the delegate |
| `teardown(_:waitForActive:)` (`:7418, :7839, :16273, :16573, :26565`) | per-session teardown on archive/delete | `WorkspaceHost.teardown(owner:)` |
| `stopAllForRelocation` (`:18075-18083`) | storage relocation | `WorkspaceHost.stopAllForRelocation()` |
| `runStorageReclamation` (`:18087`), `reclaimIdleClones` (`:17444, :18185`) | disk reclamation | `WorkspaceHost.reclaim(keep:scratchRetention:)` |
| `prefetchSandboxImageIfNeeded` (`:6836`) | launch prefetch | `WorkspaceHost.prefetch()` |
| `localEnvironmentProfile` (`+EnvironmentProfile.swift:13`) | presence profile | `WorkspaceHost.environmentProfile(inputs:)` |
| `refreshMacVMUsageInBackground` (`:12634`), `materializedContainers` (`:12497`), `controlContainers`, `controlContainerUsages`, `controlDownloadProgress`, `vmChanges` (`:7051`), `baseStatus`/`baseProgress`/`baseBuildGuest`/`baseImageOSVersion`/`linuxBaseStatus` | Control panel and settings readouts | `WorkspaceHost.inventory()`, `.changes()`, `.downloadProgress()`; base readouts through the app's provisioner |
| `holdForBackgroundWait`/`releaseBackgroundWait` (both managers) | monitor pins | `.pin` leases (§1.6) |
| `requestControlPlaneRecovery`, `restartShared`, `recreateShared`, `teardownShared`, `reclaimMemoryNow`, `pruneUnusedImages`, `checkImageUpdate`, `updateAgentCLIs` | Settings → Control buttons | `WorkspaceHost` methods (the last stays app-side) |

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

**The broker boundary.** HCS is a C/COM API; `vminitd` speaks gRPC over vsock, which on Hyper-V is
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

**Recommendation: cloud-hypervisor.**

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
  framebuffer socket) is **not** in C1: C1 ships `linuxVM` exec-only on Linux hosts and reports the
  computer-use tool as unsupported there, which the RUNNER §4.1 broker then serves from another member.

### 4.3 No KVM: the fallback ladder

`WorkspaceHost` probes at start and on demand (`probe()`), and the result goes into the profile:

1. **`/dev/kvm` usable** → `MicroVMContainerEngine`; coverage `full`.
2. **No KVM, but the host kernel is hydrangeaOS with the gate built in** → the host-OS fallback. The
   gate LSM is in the host kernel, so containers can run as namespaces and cgroups on the host. This
   needs one change C1 cannot make alone: `hydrangeaos_gate` accepts policy writes only from the
   init-namespace PID 1 (KG observation 3522), which on a host OS is systemd, not `hydrangead`.
   **C1 defines the engine slot (`HostKernelContainerEngine`, `kernelGate: .hostKernel`) and the
   probe, and leaves the engine unimplemented.** C4 decides the writer rule (for example a
   boot-sealed writer identity handed over by PID 1). Until then this rung is skipped.
3. **Neither** → **shell-only.** Sessions run in place (`WorkspaceSpec.host`, the cloud runner's
   tier 0 today) with hydrashell as the shell; coverage `shellOnly`, shown as a lower level in the UI
   and recorded on every trace event (C3 §6). The scratch-container tool is unavailable and falls
   through to the RUNNER §4.1 lease broker.

The UI and `EnvironmentProfile` show which rung a host is on, with the actionable reason ("no
`/dev/kvm`: enable nested virtualization on this instance, or install hydrangeaOS").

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
  hydrashell policy, agent lockdown, cloudflared), `updateAgentCLIs`, and
  `NucleicMacOSBaseProvisioner` (the macOS base build with MDM).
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
- **Rename the gate kernel package.** The hydrangeaOS kernel with the gate LSM is a different
  artifact from the stock `nucleic-kernel`, and its name would trip the brand stem in the SDK
  (§1.9). Recommendation: publish it as
  `ghcr.io/blakeslee-research/hydrangeaos-kernel:6.18.15-hydrangeaos26.07` (per-arch tags or a
  multi-arch index), and keep the old reference only as an app-side rollback constant. This is the
  same owner action C2 already lists ("publish `nucleic-kernel` (hydrangeaOS build)"), under a
  different name. Owner decision (§9).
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
  `/dev/kvm`), and the macOS-VM e2e on a physical Mac when the VM leg cannot boot nested VMs.
  **UNVERIFIED:** whether this environment's Linux VM (`linux_vm_exec`) exposes nested `/dev/kvm`;
  if it does, the KVM leg becomes agent-runnable.

### 8.2 Slices

Every slice leaves the app building and behaving as before. Scopes are disjoint; where two slices
touch one file, the row names the region, and §8.3 orders them.

| # | Slice | Scope | Validation | Size |
|---|---|---|---|---|
| **W1** | **The model.** `HydrangeaWorkspaces` target: the §1.2–§1.8 types, the §1.10 protocols, `ProcessHandle` moved down with re-export, `ContainerSpec` moved (with the `agentHome*` rename if A2 P6 has not done it), fakes in `HydrangeaTestSupport`. App: deprecated `claudeHome*` accessors only | `hydrangea/Sources/HydrangeaWorkspaces/**` (new); `hydrangea/Package.swift` (target and product entries only); `HydrangeaRuntime/Workspace/ContainerSpec.swift` (removed) and `HydrangeaRuntime/Process/ProcessHandle.swift` (moved); `HydrangeaRuntime/HydrangeaRuntime.swift` (re-export line); `hydrangea/Sources/HydrangeaTestSupport/Workspaces/**` (new); `Sources/NucleicCore/Runtime/ContainerSpec+Compat.swift` (new) | SDK leg; macOS VM app build | M |
| **W2** | **The gates.** Brand-stem roots and the import allowlist in the purity tool | `tools/hydrangea-purity/{check.py,test_check.py,README.md}` | `python3 -m pytest tools/hydrangea-purity`; SDK leg | S |
| **W3** | **Gate core into the SDK.** Projection and coordinator move; the app keeps a `static let` coordinator it constructs until D6 removes it. Mode via policy. Waits for C3 A1 (which edits these files) | `HydrangeaWorkspaces/Gate/**` (new); `Sources/NucleicCore/Container/HydrangeaGate{Projection,Coordinator}.swift` (become typealiases plus the app's instance) | SDK leg (the pure projection tests ported); macOS VM: the 19 `HydrangeaGate*` tests | M |
| **W4** | **Container policy seams in place.** In the app, without moving: `ContainerManager` takes `WorkspaceNaming`, `WorkspacePolicy` and a delegate; cloudflared and `updateAgentCLIs` move into an app extension; `os.Logger` → the portable logging pattern | `Sources/NucleicCore/Container/ContainerManager.swift`; `…/ContainerManager+Product.swift` (new); `Sources/NucleicCore/Project.swift` (only `ContainerServiceSettings`: a policy builder) | macOS VM: container suites, real-container e2e | M |
| **W5** | **Move the container manager.** `ContainerManager` → `ContainerWorkspaceManager` (move and rename); `ContainerControlPlane` → `WorkspaceControlPlane` over the binder; the app conforms `NucleicToolEndpoint` to `WorkspaceEndpointBinder`; `LinuxSupport.swift`'s container stub deleted | `HydrangeaWorkspaces/Container/**`; `Sources/NucleicCore/Container/{ContainerManager,ContainerControlPlane}.swift` (removed/aliased); `Sources/NucleicCore/LinuxSupport.swift` (container half only); `Sources/NucleicCore/Runtime/NucleicToolEndpoint*.swift` (binder conformance only) | SDK leg: fake-engine manager suites ported; macOS VM full; Linux app build (`nucleicd`) | L |
| **D1** | **Container engine seams in place.** `ContainerEngine(configuration:)` with artifacts, registry credentials, provisioner, guest contract, gate injection, exec attribution and `onPhase`. The app's provisioner holds today's scripts | `Sources/NucleicCore/Container/ContainerEngine{,+Rootfs}.swift`; `…/NucleicWorkspaceProvisioner.swift` (new); `Sources/NucleicCore/Claude/ClaudeCodeBackend.swift` (only `ContainerSpawnPhaseHooks` → `onPhase`); `NucleicApp.swift`/`NucleicHeadless.swift` (engine construction lines only) | macOS VM: container suites; e2e; the seed-recipe pin test | L |
| **D2** | **Move the container engine.** `HydrangeaWorkspacesDarwin` target; engine, process handle, balloon, OCI helper and gate transport move; the SDK path-depends on `third_party/containerization` | `HydrangeaWorkspacesDarwin/Container/**`, `/Gate/**` (new); `hydrangea/Package.swift` (dependency and target); app `Container/*` (removed/aliased) | macOS VM: `swift build` in `hydrangea/` and the app; container suites; e2e. SDK Linux leg still green | M |
| **D3** | **VM seams in place.** `MacVMEngine`/`MacVMManager` take `WorkspacePolicy`, `WorkspaceArtifacts`, `VMGuestCredentials` and a `VMBaseImageProvisioner`; MDM, consent, policy grants, installs and the macOS base build go behind `NucleicMacOSBaseProvisioner` | `Sources/NucleicCore/MacVM/**` (no file leaves the app yet); `Sources/NucleicCore/Project.swift` (only `MacVMSettings`: value builders) | macOS VM: `MacVM*` suites; `mac_vm_exec` and `linux_vm_exec` e2e; a Linux guest base rebuild | L |
| **D4** | **Move the VM engine.** Generic VM files → `HydrangeaWorkspacesDarwin/VM/` as `VZWorkspaceEngine`; the VM half of `MacVMManager` → `VMWorkspaceManager`; the surface protocol to the SDK; the app drops its direct Containerization dependency | `HydrangeaWorkspacesDarwin/VM/**`, `HydrangeaWorkspaces/VM/**` (new); `Sources/NucleicCore/MacVM/**` (the moved files removed/aliased); root `Package.swift` (dependency lines only); `LinuxSupport.swift` (VM half) | macOS VM full; e2e including a `mac_vm_computer` screenshot | L |
| **D5** | **The `WorkspaceHost` and the exec adapter.** One builder for the app, headless and hostd; `WorkspaceExecAdapter` with the `.vm` placement and leases; `NucleicPlatformTools` switched to the host | `HydrangeaWorkspaces/Host/**`, `HydrangeaWorkspaceRuntime/**` (new); `Sources/NucleicCore/Runtime/{NucleicWorkspaceExec,NucleicPlatformTools,NucleicRuntimeHost}.swift`; `NucleicApp.swift`/`NucleicHeadless.swift`/`nucleic-hostd/Hostd.swift` (construction only) | SDK leg: `RuntimePortContract` over fakes; macOS VM full; golden tool lists unchanged | L |
| **D6** | **Untangle `AppStore`.** Every §2.4 site goes through `WorkspaceHost`; gate providers and lock-event wiring move to the builder; the app's coordinator instance is deleted | `Sources/NucleicCore/AppStore.swift` (only the §2.4 sites); `AppStore+HydrangeaGate.swift`; `AppStore+EnvironmentProfile.swift`; `AppStore+Runtime.swift` (host construction) | macOS VM full; e2e; the Control panel and VM settings checked by hand in the VM | L |
| **E1** | **Engine observations.** `WorkspaceObservationSink` wired to `HydrangeaNodeTrace.ingest`; C3's app taps for kernel, binding, resolver, environment and loss removed. Needs C3 N2 | `HydrangeaWorkspaces/Trace/**` (new); the Darwin engine's exec and stop regions; `AppStore+HydrangeaTrace.swift` (the kernel-half taps only) | SDK leg (fake engine → fake ingest); macOS VM: C3's A1 acceptance re-run | M |
| **N1** | **Windows: move wslc.** `HydrangeaWorkspacesWindows` target with the three files; hostd builds a `WorkspaceHost` | `HydrangeaWorkspacesWindows/**` (new); `Sources/NucleicCore/Container/Windows/**` (removed); `nucleic-hostd/Hostd.swift` | **Owner:** Windows build and the WINDOWS_PORT smoke | M |
| **N2** | **x86_64 kernel and initfs.** `os/kernel/build.sh` `ARCH` parameter and `config-base-x86_64`; the vminitd x86_64 static build | `hydrangea/os/kernel/{build.sh,config-base-x86_64}`; `hydrangea/third_party/containerization/vminitd/Makefile` (x86_64 target only); root `Makefile` (the `vminit-image` arch variable only) | Linux scratch: cross-build both; the QEMU gate suite on x86_64 | M |
| **N3** | **Windows: the Hyper-V utility VM.** Broker `hcs.*`/`vm.*`/`gate.*` RPCs and the C# vminitd client; `HcsWorkspaceEngine` | `windows/NucleicBroker/**` (new files); `HydrangeaWorkspacesWindows/Hcs/**` (new) | **Owner, on hardware:** HCS privilege and SKU, Plan 9 vs virtiofs, a session turn in the VM, gate `observe` events | XL |
| **L1** | **Linux: the cloud-hypervisor VMM.** `CloudHypervisorVirtualMachineManager`/`Instance` (hybrid vsock, `virtiofsd`, API client) | `HydrangeaWorkspacesLinux/CloudHypervisor/**` (new); `hydrangea/Package.swift` (target only) | Linux scratch: API payload and vsock-handshake tests against a fake socket. **Owner or a nested-KVM VM:** boot | L |
| **L2** | **Linux: the microVM engine.** `MicroVMContainerEngine` sharing the rootfs, seed and exec helpers extracted from the Darwin engine; TAP and bridge setup | `HydrangeaWorkspacesLinux/Container/**` (new); `HydrangeaWorkspaces/Container/RootfsSupport/**` (helpers extracted from D2's files, which change only by calling them) | Linux scratch: the helpers; **KVM leg:** a session turn, gate events in `observe` | L |
| **L3** | **Linux: probe and fallbacks.** The §4.3 ladder; the `HostKernelContainerEngine` slot (unimplemented, reports `.unavailable`); shell-only reporting into the profile | `HydrangeaWorkspacesLinux/Probe/**` (new) | Linux scratch: probe tests with a fake `/dev/kvm` and a fake kernel identity | S |
| **X1** | **Cleanup.** Remove typealiases and deprecated accessors with no callers | the app's compat files only | macOS VM full; SDK leg | S |

### 8.3 Ordering

```
W1 ─┬─ W2
    ├─ W3 (after C3 A1) ───────────────────┐
    ├─ W4 ── W5 ──┐                         │
    ├─ D1 ── D2 ──┼─ D5 ── D6 ── E1 (after C3 N2) ── X1
    └─ D3 ── D4 ──┘
    N2 ── L1 ── L2 (after D2) ── L3
    N1 ── N3 (after D5 and N2)
```

- **`hydrangead` (D1 of the platform plan) can start after D5 plus L3.** At that point every engine
  a Linux host needs is behind `WorkspaceHost`, and the daemon runs on the shell-only rung until L2
  lands; L1–L2 then turn coverage to `full` on hosts with KVM. D6, E1, N1, N3 and X1 do not block it.
  This meets the owner's "D1 waits for C1" in substance; if the owner wants D1 to wait for L2 as
  well, the only change is the start date.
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

### Decisions for the owner

1. **Pick cloud-hypervisor** over Firecracker for Linux hosts (§4.1). Recommended.
2. **Keep the macOS base-image build (the MDM pipeline) in Nucleic for C1** behind
   `VMBaseImageProvisioner`; move only the generic VM engine and the Linux guest base (§2.3).
   Recommended.
3. **Extend the `nucleic` brand stem to `hydrangea/Sources/HydrangeaWorkspaces*`** and add the
   import allowlist (§1.9). Recommended.
4. **Publish the gate kernel as `hydrangeaos-kernel`** (arm64 and x86_64), retiring the
   `nucleic-kernel` name for new builds (§7.1).
5. **The Windows broker owns HCS and speaks `vminitd` gRPC over hvsocket** (§3.2), rather than a
   Swift HCS binding in hostd. Recommended.
6. **The host-OS fallback's gate writer rule** (§4.3, rung 2) is deferred to C4; C1 ships the slot
   and the probe only.
7. **`linuxVM` on Linux hosts is exec-only in C1** (no computer-use surface); computer use there is
   served remotely by the RUNNER §4.1 broker until a later item.
8. **`hydrangead` may start after D5 and L3** (shell-only on Linux until L2), rather than after the
   whole of C1 (§8.3).

### Open points

- HCS privilege and Windows Home support; Plan 9 vs virtiofs throughput (N3, owner, hardware).
- Whether this environment's Linux VM exposes nested `/dev/kvm` (would make the KVM leg
  agent-runnable).
- Which rented-VM providers the owner targets, and whether they expose `/dev/kvm` (§4.4).
- `passt` vhost-user compatibility with cloud-hypervisor for a rootless network mode (§4.2).
- Whether A2 P6 or C1 W1 performs the `agentHome*` rename; whichever lands first does it, and the
  other only moves the file.
