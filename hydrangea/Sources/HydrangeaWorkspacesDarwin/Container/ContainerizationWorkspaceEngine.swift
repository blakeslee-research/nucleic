// The Apple-containerization container engine (C1 W5 move, hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md
// §2.1), moved from the embedding app by rename. Every product value it used to read (pins, storage,
// registry and artifact credentials, the guest contract, the seed, the policy, the gate, the App Nap
// reason, the kernel-pull hints) arrives in ``ContainerizationWorkspaceEngine/Configuration``.
#if os(macOS)
import Foundation
import Containerization
import ContainerizationOCI
import ContainerizationExtras
import HydrangeaWorkspaces
import NIOPosix
import func HydrangeaRuntime.withTimeout

/// Errors surfaced from the in-process container engine.
public enum ContainerError: Error, Sendable, CustomStringConvertible {
    /// Containerization isn't usable on this machine (not Apple silicon, missing the bundled
    /// kernel / vminitd initfs, or — surfaced later, at VM start — no virtualization entitlement).
    case unavailable(String)
    /// An operation referenced a container that the engine isn't currently running.
    case notRunning(String)
    /// Pulling the base image for the sandbox rootfs failed. Carries the underlying message.
    case imagePullFailed(String)
    /// Building the provisioned sandbox rootfs (unpack + in-VM provisioning) failed.
    case rootfsBuildFailed(String)
    /// The container VM failed to create/start. Carries the underlying message.
    case startFailed(String)
    /// The container's VM stopped without the host asking (the hypervisor process crashed, or the
    /// guest powered off or panicked). The engine has retired it; the next start creates a fresh
    /// one. Carries the name and the hypervisor's reason.
    case vmStopped(String, String)
    /// Couldn't determine the host-gateway address for the container's network interface.
    case gatewayUnavailable

    public var description: String {
        switch self {
        case let .unavailable(why):
            return "Container runtime unavailable: \(why)"
        case let .notRunning(name):
            return "Container \"\(name)\" isn't running."
        case let .imagePullFailed(msg):
            return "Failed to pull the sandbox base image: \(msg)"
        case let .rootfsBuildFailed(msg):
            return "Failed to build the sandbox root filesystem: \(msg)"
        case let .startFailed(msg):
            return "Failed to start the container VM: \(msg)"
        case let .vmStopped(name, reason):
            return "The VM behind container \"\(name)\" stopped unexpectedly (\(reason)). It is "
                + "recreated on the next turn; send the message again."
        case .gatewayUnavailable:
            return "Couldn't determine the host gateway address for the container."
        }
    }
}

// The engine reports the SDK's readouts (C1 D2): `WorkspaceUsageSample` for CPU/memory (the app
// aliases it as `ContainerResourceSample`), `WorkspaceDownloadProgress`, `WorkspaceImageUpdateStatus`,
// `WorkspaceControlPlaneProbe` and `WorkspaceExitDiagnosis`. The app's kill-diagnosis shape and its
// `SandboxEngine` conformance are the embedding app's.

/// Lock-backed references for the health/stop escape lane. Reads and hard-stop requests do not
/// queue on `ContainerizationWorkspaceEngine` actor work, which may itself be suspended in a failed lifecycle call.
private final class ContainerEmergencyRegistry: @unchecked Sendable {
    struct Entry: Sendable {
        let handle: EmergencyVMHandle
        let vm: VZVirtualMachineInstance
        let container: LinuxContainer
        /// Disarmed by the emergency stop, which delivers its own outcomes.
        let stopWatch: ContainerVMStopWatch
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    func install(_ entry: Entry, name: String) {
        lock.lock(); entries[name] = entry; lock.unlock()
    }

    func entry(name: String, generation: ContainerEmergencyGeneration? = nil) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[name] else { return nil }
        if let generation {
            guard entry.handle.id == generation.handleID,
                  entry.handle.generation == generation.generation
            else { return nil }
        }
        return entry
    }

    func remove(name: String, generation: ContainerEmergencyGeneration) {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[name], entry.handle.id == generation.handleID,
              entry.handle.generation == generation.generation
        else { return }
        entries[name] = nil
    }
}

/// Cancellation state for an exec which may not have returned its process object yet. Registering
/// after cancellation immediately contains the late process, closing the cancellation race.
private final class ContainerExecCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var process: LinuxProcess?

    func register(_ process: LinuxProcess) {
        lock.lock()
        self.process = process
        let shouldContain = cancelled
        lock.unlock()
        if shouldContain { contain(process) }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let process = process
        lock.unlock()
        if let process { contain(process) }
    }

    private func contain(_ process: LinuxProcess) {
        Task {
            try? await process.killProcessGroup(Signal(rawValue: SIGKILL))
            try? await process.kill(Signal(rawValue: SIGKILL))
            try? await process.delete()
        }
    }
}

/// In-process container runtime built directly on Apple's `containerization` framework — the same
/// framework Apple's `container` CLI is built on. Replaces the old `container`-CLI wrapper: instead
/// of shelling out to a daemon, this actor owns the runtime itself — one shared
/// `VZVirtualMachineManager` (bundled Linux kernel + vminitd initfs), an `ImageStore` (for pulling
/// the sandbox base image), a `VmnetNetwork` (NAT networking + the host gateway the guest calls
/// back on), and a registry of live `LinuxContainer`s keyed by name.
///
/// **Daemonless ⇒ ephemeral.** There is no external daemon, so every VM's lifetime is bounded by
/// the app process: the registry starts empty each launch and containers are created on demand.
/// `reconcile`/orphan-reaping therefore becomes on-disk GC (there are no surviving VMs to kill).
/// The per-container writable rootfs (a clone of the cached provisioned image) persists on disk, so
/// an idle-stopped or app-restarted container recreates fast and skips re-seeding.
///
/// Lifecycle *policy* (busy ref-counting, idle timers, shared-container naming) lives one layer up
/// in ``ContainerWorkspaceManager``; this engine is the mechanism it drives.
///
/// > Note: `containerization` also exposes a type named `ContainerManager`; this is **not** it —
/// > ``ContainerWorkspaceManager`` is the policy actor, and this engine drives `LinuxContainer`
/// > directly (mirroring how `apple/container`'s `RuntimeService` consumes the framework).
public actor ContainerizationWorkspaceEngine {
    /// Independent of this actor's executor so confirmed-dead recovery can still request VZ stop.
    nonisolated private let emergencyVMs = ContainerEmergencyRegistry()

    /// Where the engine reports attributed execs and stops for the trace (C3 E1). Installed through
    /// ``setObservationSink(_:)``; a no-op without a sink.
    nonisolated private let observer = WorkspaceEngineObserver()

    public func setObservationSink(_ sink: (any WorkspaceObservationSink)?) async {
        observer.setSink(sink)
    }

    /// One live container the engine is currently running.
    struct LiveContainer {
        let container: LinuxContainer
        let gateway: String
        /// Retained before this entry is published, so confirmed-dead recovery never needs to
        /// rediscover the VM through `LinuxContainer.state`.
        let emergencyHandle: EmergencyVMHandle
        /// Direct VM reference used only to open a brand-new, deadline-bound health channel.
        let recoveryVM: VZVirtualMachineInstance
        /// Reports this generation stopping on its own; disarmed before any host-requested stop.
        let stopWatch: ContainerVMStopWatch
        /// True when the rootfs clone was freshly created (so seeding must run); false when an
        /// existing clone was reused (idle-restart / relaunch — instrumentation already installed).
        let freshlyCloned: Bool
        /// The VM's memory balloon, when memory management is enabled at create time (else `nil`).
        /// Driven by the engine's autoballoon loop to return idle guest memory to the host.
        let balloon: MemoryBalloon?
        /// The VM's configured memory ceiling in bytes (`spec.memoryGiB`). Kept here so the autoballoon
        /// loop can fully deflate the balloon (target → ceiling) when a `statistics()` read fails,
        /// rather than leaving the guest pinned at a stale, inflated target it can never recover from.
        let memoryCeilingBytes: UInt64

        var generation: ContainerEmergencyGeneration {
            ContainerEmergencyGeneration(
                generation: emergencyHandle.generation, handleID: emergencyHandle.id)
        }
    }

    /// On-disk root for engine artifacts (rootfs cache, per-container clones, image content store).
    let storageRoot: URL

    /// ``SandboxEngine/localStorageRoot`` — everything above lives under one directory, so a
    /// reclamation pass can weigh it before and after. `nonisolated` because it reads an immutable
    /// `let`: the actor hop would buy nothing and the protocol requirement is synchronous.
    public nonisolated var localStorageRoot: URL? { storageRoot }
    /// Live containers keyed by name. Empty at launch (nothing survives the app process).
    var live: [String: LiveContainer] = [:]
    /// Last spec seen per name, so `restart` (which only has a name) can recreate from disk.
    var lastSpec: [String: ContainerSpec] = [:]
    /// Cold starts currently in flight, keyed by container name. A start is a long, suspension-rich
    /// operation (image pull, unpack, rootfs clone, VM boot) and `live[name]` is only published at
    /// the very end — so without this, two turns racing to start the SAME container (the norm for a
    /// shared control container: every session's turn calls `ensureRunning`) each run the whole
    /// create path. The loser then failed on the rootfs clone with "an item with the same name
    /// already exists" (NSFileWriteFileExistsError), and even when it didn't, the two starts fought
    /// over one interface allocation and one `live` slot — leaking a VM the engine could no longer
    /// stop. Second and later callers join the first start's task instead.
    private var starting: [String: Task<(name: String, hostGateway: String), Error>] = [:]
    /// True while any cold start is in flight — the disk GC uses it to leave in-progress clone
    /// staging files alone.
    var isStarting: Bool { !starting.isEmpty }
    /// Names whose start is in flight: staged on disk but not yet published in ``live``. The disk GC
    /// unions these into its keep set, since deleting a clone in that window destroys a container
    /// that is about to become live. `starting` itself stays private (it hands out join-able tasks).
    var startingNames: Set<String> { Set(starting.keys) }
    /// Image pull+unpacks currently in flight, keyed by image ref — the same coalescing one level
    /// down, for the case ``starting`` can't cover: two *differently named* containers coming up
    /// cold on the same image would otherwise each download and unpack it into the one shared cache.
    var pulling: [String: Task<URL, Error>] = [:]

    /// Held while at least one VM is live, to keep the host app from being App-Napped, automatically
    /// terminated, or suddenly killed while a container is running. The packaged app opts into
    /// `NSSupportsSuddenTermination`/`NSSupportsAutomaticTermination` (see `scripts/package-app.sh`),
    /// so a backgrounded, window-hidden app is a candidate for the OS to quietly quit — and because
    /// the runtime is daemonless (every VM's lifetime is bounded by this process), that takes every
    /// container down with it. This assertion suspends those two opt-ins plus App Nap for as long as a
    /// VM is up, so a container survives the app sitting in the background. `nil` when nothing is live.
    private var backgroundActivity: (any NSObjectProtocol)?

    /// Lazily-built shared VM manager (kernel + vminitd initfs) — one per app run.
    private var vmm: VirtualMachineManager?

    /// The autoballoon driver — one repeating task that retargets every live container's memory
    /// balloon from its working set. Started lazily when the first balloon-enabled container comes
    /// up; cancelled when none remain. `nil` when not running.
    private var balloonLoop: Task<Void, Never>?
    /// Subscribers to ``unexpectedStops()`` (the container manager), keyed for removal.
    private var unexpectedStopSubscribers: [UUID: AsyncStream<ContainerVMStopEvent>.Continuation] = [:]
    /// How long a dead generation's process handles hold their exit while the subscribers tell the
    /// attached runs (``ContainerVMStopEvent/acknowledge``).
    static let unexpectedStopSettleTimeout: Duration = .seconds(5)
    /// How long a direct VM-state read may take before it counts as "live" (see
    /// ``ContainerVMStopWatch/probeStopped(deadline:)``).
    static let vmStateProbeDeadline: Duration = .milliseconds(500)
    /// The host file-table pressure loop (ContainerizationWorkspaceEngine+FileTablePressure.swift);
    /// `nil` when no container is live.
    var fileTablePressureLoop: Task<Void, Never>?
    /// Relief spacing and polling cadence of the pressure loop (it remembers when relief last ran).
    var fileTableReliefGovernor = FileTableReliefGovernor()
    /// Lazily-built image store for pulling the sandbox base image.
    private var imageStore: ImageStore?
    /// Lazily-built NAT network; `var` because `createInterface` mutates it.
    private var network: VmnetNetwork?

    /// The artifact acquisition currently in flight (kernel / init / image pull + unpack), surfaced
    /// to the Control panel's progress bar and the chat's delay hint. `nil` whenever everything is
    /// cached and nothing is downloading — the steady state. Mutated only on the actor; read via
    /// ``currentDownloadProgress()``.
    private var downloadProgress: WorkspaceDownloadProgress?
    /// Nesting depth of in-flight acquisitions, so the *last* one to finish clears the indicator even
    /// when two containers provision concurrently against the shared on-disk cache.
    private var downloadDepth = 0
    /// Running byte accumulators for the active phase (reset at each ``beginDownload``); the registry
    /// progress handler reports increments, which we fold into these to drive a determinate bar.
    private var downloadReceived: Int64 = 0
    private var downloadTotal: Int64 = 0

    /// Everything the host supplies to the engine (C1 D1, hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md
    /// §2.2). The engine reads no product state: the pins and storage root, the channel-scoped names
    /// disk GC keeps to, the guest ABI, the seed, registry credentials, the policy (read at each
    /// decision, so the host can change it live), the kernel gate's exec hooks, and two strings the
    /// engine shows the system. An embedding app supplies its own value.
    public struct Configuration: Sendable {
        public var artifacts: WorkspaceArtifacts
        /// Disk GC reaps only the names this naming `owns`, since several hosts' builds may share
        /// one store.
        public var naming: WorkspaceNaming
        public var guestContract: WorkspaceGuestContract
        public var provisioner: any WorkspaceProvisioner
        /// `nil` pulls everything anonymously.
        public var registryCredentials: (any WorkspaceRegistryCredentials)?
        /// The credential for a single-blob artifact pull (the sandbox kernel, ``OCIBlobArtifact``),
        /// asked by reference. Separate from ``registryCredentials`` because a host may scope the two
        /// differently. `nil` pulls the kernel anonymously.
        public var artifactCredentials: (any WorkspaceRegistryCredentials)?
        public var policy: @Sendable () -> WorkspacePolicy
        /// `nil` for a host without a kernel gate.
        public var gate: (any WorkspaceExecGate)?
        /// The reason given for the process-activity assertion held while a VM is live.
        public var activityReason: String
        /// The `Host` header the in-guest control-plane probe sends.
        public var probeHostName: String
        /// What a failed kernel pull tells the user to do, in the host's words.
        public var kernelPullHints: KernelPullHints
        /// Where the engine reports VM stops it did not ask for and host file-table pressure.
        public var log: WorkspaceLog

        public init(
            artifacts: WorkspaceArtifacts, naming: WorkspaceNaming,
            guestContract: WorkspaceGuestContract, provisioner: any WorkspaceProvisioner,
            registryCredentials: (any WorkspaceRegistryCredentials)? = nil,
            artifactCredentials: (any WorkspaceRegistryCredentials)? = nil,
            policy: @escaping @Sendable () -> WorkspacePolicy,
            gate: (any WorkspaceExecGate)? = nil,
            activityReason: String, probeHostName: String,
            kernelPullHints: KernelPullHints = .generic,
            log: WorkspaceLog = .silent
        ) {
            self.log = log
            self.artifacts = artifacts
            self.naming = naming
            self.guestContract = guestContract
            self.provisioner = provisioner
            self.registryCredentials = registryCredentials
            self.artifactCredentials = artifactCredentials
            self.policy = policy
            self.gate = gate
            self.activityReason = activityReason
            self.probeHostName = probeHostName
            self.kernelPullHints = kernelPullHints
        }
    }

    /// The messages a failed kernel pull raises (C1 D2): where the host keeps the registry token and
    /// how a user points the engine at a local kernel are the host's to say, so the engine carries no
    /// settings path or environment name. Each closure receives the kernel reference.
    public struct KernelPullHints: Sendable {
        /// The registry rejected the credential the pull carried.
        public var credentialRejected: @Sendable (_ reference: String) -> String
        /// The package looks private and the pull carried no credential.
        public var privateWithoutCredential: @Sendable (_ reference: String) -> String

        public init(
            credentialRejected: @escaping @Sendable (_ reference: String) -> String,
            privateWithoutCredential: @escaping @Sendable (_ reference: String) -> String
        ) {
            self.credentialRejected = credentialRejected
            self.privateWithoutCredential = privateWithoutCredential
        }

        /// Host-neutral wording, for a host that supplies none.
        public static let generic = KernelPullHints(
            credentialRejected: { reference in
                "could not authenticate to \(reference) for the sandbox kernel — check the registry "
                    + "credential, or configure a local kernel override."
            },
            privateWithoutCredential: { reference in
                "the sandbox kernel package \(reference) appears private and no registry credential "
                    + "is configured. Make the package public, configure a credential, or configure "
                    + "a local kernel override."
            })
    }

    /// The host's configuration. Immutable for the engine's life; the policy inside it is a
    /// provider, so policy changes still reach the engine.
    public nonisolated let configuration: Configuration

    public init(configuration: Configuration) {
        self.configuration = configuration
        self.storageRoot = configuration.artifacts.storageRoot
    }

    // MARK: - Capability

    /// Whether the in-process container runtime can run on this machine. `true` iff
    /// ``unsupportedReason`` is `nil`.
    public static var isSupported: Bool { unsupportedReason == nil }

    /// A specific, actionable reason the runtime is unavailable, or `nil` when supported. The only
    /// thing this static check gates on is the CPU architecture (Apple silicon). Everything else is
    /// acquired automatically on first use — the kernel, the vminitd initfs, and the sandbox image
    /// all download + cache in the background — so a missing network surfaces as a pull error then,
    /// not as an "unsupported machine". It also can't detect the virtualization *entitlement*
    /// (undetectable here; a missing one surfaces as a `startFailed` when the first VM boots). The
    /// deployment floor (macOS 26) is enforced by the build itself.
    public static var unsupportedReason: String? {
        #if arch(arm64)
        return nil
        #else
        return "It requires Apple silicon."
        #endif
    }

    // MARK: - Download progress

    /// The artifact acquisition currently in flight, for the Control panel's progress bar and the
    /// chat's "why is this slow" hint. `nil` once every artifact is cached. A trivial property read
    /// (no I/O), so callers can poll it on the snapshot's critical path without risk of a stall.
    public func currentDownloadProgress() -> WorkspaceDownloadProgress? { downloadProgress }

    /// Mark the start of acquiring `phase`'s artifact and reset its byte accumulators. Paired with
    /// ``endDownload()`` (use `defer`) so the indicator clears even on a thrown pull. Internal (not
    /// private) so the rootfs builder in the extension file can drive the image-pull phase.
    func beginDownload(_ phase: WorkspaceDownloadProgress.Phase) {
        downloadDepth += 1
        downloadReceived = 0
        downloadTotal = 0
        downloadProgress = WorkspaceDownloadProgress(phase: phase)
    }

    /// Move the active acquisition to a later stage *under the same* begin/end (e.g. image-pull →
    /// unpack), resetting the byte accumulators so the new stage starts from zero.
    func setDownloadPhase(_ phase: WorkspaceDownloadProgress.Phase) {
        downloadReceived = 0
        downloadTotal = 0
        downloadProgress = WorkspaceDownloadProgress(phase: phase)
    }

    /// Fold incremental registry progress events into the current phase's running byte totals and
    /// republish. Called from the `ProgressHandler` the pull APIs invoke as layers stream in.
    func advanceDownload(_ events: [ProgressEvent], phase: WorkspaceDownloadProgress.Phase) {
        for event in events {
            switch event {
            case .addSize(let v): downloadReceived += v
            case .addTotalSize(let v): downloadTotal += v
            case .addItems, .addTotalItems: break  // item counts aren't surfaced; bytes drive the bar
            }
        }
        downloadProgress = WorkspaceDownloadProgress(
            phase: phase, receivedBytes: downloadReceived, totalBytes: downloadTotal)
    }

    /// Mark one acquisition done; clears the indicator once the last concurrent one finishes.
    func endDownload() {
        downloadDepth = max(0, downloadDepth - 1)
        if downloadDepth == 0 { downloadProgress = nil }
    }

    // MARK: - Shared runtime (lazy)

    /// Build (once) the shared VM manager from the kernel + vminitd initfs — both acquired
    /// automatically on first use (the kernel is downloaded/reused, the initfs pulled). Mirrors the
    /// wiring `apple/container`'s `RuntimeService` uses: a couple of hardening args appended to the
    /// kernel command line, then `VZVirtualMachineManager(kernel:initialFilesystem:)`. Internal (not
    /// private) so the extension file can reuse the same manager.
    func sharedVMM() async throws -> VirtualMachineManager {
        if let vmm { return vmm }
        guard Self.isSupported else {
            throw ContainerError.unavailable("requires Apple silicon")
        }
        let kernelURL = try await ensureKernel()
        let initfs = try await ensureInitfs()
        var kernel = Kernel(path: kernelURL, platform: .linuxArm)
        // Match the CLI's guest hardening (see apple/container RuntimeService).
        kernel.commandLine.kernelArgs.append("oops=panic")
        kernel.commandLine.kernelArgs.append("lsm=lockdown,capability,landlock,yama,apparmor")
        let vmm = VZVirtualMachineManager(
            kernel: kernel, initialFilesystem: initfs, group: Self.vmEventLoopGroup)
        self.vmm = vmm
        return vmm
    }

    /// One process-wide event-loop group shared by every container VM's vsock channels. Without an
    /// explicit group each `VZVirtualMachineInstance` builds its own `System.coreCount`-thread group
    /// and reclaims it only on a perfectly clean `stop()` — so every container boot (and every
    /// unclean teardown) grew the process by a dozen idle `NIO-ELT` threads: the 2026-07-28 hang
    /// reports show 4 such groups (48 threads) after one evening. Vsock agent RPC plus exec stdio
    /// streams are light, multiplexed work; a few shared loops carry any number of VMs.
    private static let vmEventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 4)

    /// Where the cached kernel came from, recorded beside it (`vmlinux-arm64.provenance`). The cache
    /// is keyed on this — not on the file merely existing — so bumping the host's kernel pin
    /// (e.g. to the hydrangeaOS gate kernel) refetches instead of booting whatever kernel happened to
    /// be cached first, and a bundled / Apple-CLI stand-in is never mistaken for the pinned image.
    struct KernelProvenance: Codable, Equatable, Sendable {
        enum Source: String, Codable, Sendable {
            /// Pulled from `reference` (the pinned GHCR package).
            case registry
            /// Offline stand-ins, used only when the pull failed: retried on the next launch.
            case bundled, appleCLI
        }
        var source: Source
        /// The kernel image reference this file was pulled from, or stood in for.
        var reference: String
        /// The pulled layer's content digest (registry pulls only).
        var digest: String?
    }

    /// A cached kernel is reusable only when it was pulled from exactly the image being asked for.
    static func kernelCacheIsCurrent(_ provenance: KernelProvenance?, wanted: String) -> Bool {
        guard let provenance else { return false }  // pre-provenance cache: unknown origin
        return provenance.source == .registry && provenance.reference == wanted
    }

    static func kernelProvenanceURL(for cacheURL: URL) -> URL {
        cacheURL.deletingLastPathComponent()
            .appendingPathComponent(cacheURL.lastPathComponent + ".provenance")
    }

    static func readKernelProvenance(for cacheURL: URL) -> KernelProvenance? {
        guard let data = try? Data(contentsOf: kernelProvenanceURL(for: cacheURL)) else { return nil }
        return try? JSONDecoder().decode(KernelProvenance.self, from: data)
    }

    static func writeKernelProvenance(_ provenance: KernelProvenance, for cacheURL: URL) {
        guard let data = try? JSONEncoder().encode(provenance) else { return }
        try? data.write(to: kernelProvenanceURL(for: cacheURL), options: .atomic)
    }

    /// Resolve the Linux kernel, acquiring it automatically the first time so users run no setup
    /// step. Resolution order (first hit wins, cached after):
    ///   1. ``WorkspaceArtifacts/kernelOverride``, when the file exists (a host's developer
    ///      override).
    ///   2. The engine's on-disk cache — only when its recorded provenance says it was pulled from
    ///      `image` (``kernelCacheIsCurrent``).
    ///   3. Pull the kernel from `image` (default ``WorkspaceArtifacts/kernel``, a GHCR package) —
    ///      anonymously when the package is public, else authenticated with the host's registry
    ///      credentials (as the sandbox image).
    ///   4. Offline fallback when the pull fails: the previously cached kernel (whatever its
    ///      origin), else one bundled in the app's Resources, else Apple `container` CLI's installed
    ///      kernel (both only with ``WorkspaceArtifacts/reuseLocalKernel``; a host turns it off to
    ///      test the download). The provenance keeps naming the stand-in, so the next launch
    ///      retries the pull.
    func ensureKernel(image: String? = nil) async throws -> URL {
        let image = image ?? configuration.artifacts.kernel
        if let p = configuration.artifacts.kernelOverride,
            FileManager.default.fileExists(atPath: p.path)
        {
            return p
        }
        let dir = storageRoot.appendingPathComponent("kernel", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cacheURL = dir.appendingPathComponent("vmlinux-arm64")
        let haveCache = FileManager.default.fileExists(atPath: cacheURL.path)
        if haveCache, Self.kernelCacheIsCurrent(Self.readKernelProvenance(for: cacheURL), wanted: image) {
            return cacheURL
        }

        // Download it (background, cached per pinned image). The raw blob GET gives no incremental
        // size, so this phase shows as an indeterminate "Downloading runtime kernel" bar — fine,
        // since the kernel is small next to the sandbox image that follows. Pulled beside the cache
        // and moved over it only on success, so a failed pull never destroys the offline fallback.
        let pullError: Error
        do {
            beginDownload(.kernel)
            defer { endDownload() }
            let staging = dir.appendingPathComponent("vmlinux-arm64.download")
            let digest = try await downloadKernel(image, to: staging)
            if haveCache { _ = try FileManager.default.replaceItemAt(cacheURL, withItemAt: staging) }
            else { try FileManager.default.moveItem(at: staging, to: cacheURL) }
            Self.writeKernelProvenance(
                .init(source: .registry, reference: image, digest: digest), for: cacheURL)
            return cacheURL
        } catch {
            pullError = error
        }

        if haveCache { return cacheURL }
        // `reuseLocalKernel` off skips the local stand-ins — for testing the download, or when a
        // local/CLI kernel is present but incompatible.
        if configuration.artifacts.reuseLocalKernel {
            // Bundled (optional) — copy into the cache so the path is stable.
            if let bundled = Bundle.main.url(forResource: "vmlinux-arm64", withExtension: nil),
                (try? FileManager.default.copyItem(at: bundled, to: cacheURL)) != nil
            {
                Self.writeKernelProvenance(.init(source: .bundled, reference: image), for: cacheURL)
                return cacheURL
            }
            // Reuse Apple `container` CLI's kernel if it's already on disk.
            let cliKernel = FileManager.default.homeDirectoryForCurrentUser
                .appending(path: "Library/Application Support/com.apple.container/kernels/default.kernel-arm64")
                .resolvingSymlinksInPath()
            if FileManager.default.fileExists(atPath: cliKernel.path),
                (try? FileManager.default.copyItem(at: cliKernel, to: cacheURL)) != nil
            {
                Self.writeKernelProvenance(.init(source: .appleCLI, reference: image), for: cacheURL)
                return cacheURL
            }
        }
        throw pullError
    }

    /// Download the kernel from the `image` GHCR package to `dest`, returning the layer digest. The
    /// kernel ships as an OCI artifact (one raw `vmlinux-arm64` blob), so this speaks the registry's
    /// distribution API directly: exchange credentials for a pull token, fetch the manifest, then
    /// fetch the single layer blob. A token is **optional** — when the package is public the pull is
    /// anonymous (the point of shipping the kernel as a package: it can be public while the repo stays
    /// private). When the package is private it authenticates with the host's
    /// ``Configuration/artifactCredentials``.
    private func downloadKernel(_ image: String, to dest: URL) async throws -> String {
        do {
            return try await OCIBlobArtifact.fetchSingleBlob(
                imageRef: image, to: dest,
                credential: configuration.artifactCredentials?.credential(for: image))
        } catch let e as OCIBlobArtifact.FetchError {
            // Re-wrap with the host's kernel-specific recovery hint (where its token lives, how to
            // point at a local kernel): ``Configuration/kernelPullHints``.
            switch e {
            case let .authFailed(ref, hadToken):
                let hints = configuration.kernelPullHints
                throw ContainerError.unavailable(
                    hadToken ? hints.credentialRejected(ref) : hints.privateWithoutCredential(ref))
            default:
                throw ContainerError.imagePullFailed("sandbox kernel: \(e)")
            }
        }
    }

    /// Split a registry reference `host/path…/name[:tag]` into its host, repository (`path…/name`),
    /// and tag (defaulting to `latest`). The host is everything before the first `/`; once it's
    /// stripped, any remaining `:` is the tag separator (a `host:port` colon precedes the first `/`).
    public static func parseImageRef(_ ref: String) throws -> (host: String, repo: String, tag: String) {
        guard let firstSlash = ref.firstIndex(of: "/") else {
            throw ContainerError.imagePullFailed("malformed image reference: \(ref)")
        }
        let host = String(ref[..<firstSlash])
        let remainder = String(ref[ref.index(after: firstSlash)...])
        if let colon = remainder.lastIndex(of: ":") {
            let tag = String(remainder[remainder.index(after: colon)...])
            return (host, String(remainder[..<colon]), tag.isEmpty ? "latest" : tag)
        }
        return (host, remainder, "latest")
    }

    /// The vminitd initial filesystem, pulled (once per ``WorkspaceArtifacts/initfs``) and materialized to a
    /// cached ext4. Mirrors the framework `ContainerManager`'s own caching: materialize via
    /// `InitImage.initBlock` when the cache is absent, otherwise reconstruct the read-only block
    /// mount over the cached file. No bundling, no cross-compile — just a registry pull.
    ///
    /// The cache is keyed on the image reference via a sidecar file: a bare `vminit.ext4` used to be
    /// trusted forever, so repointing the initfs pin at a new guest revision silently kept booting
    /// whatever initfs was materialized first — a guest-patch rollout that never actually deployed.
    /// A reference mismatch (or missing sidecar, the pre-sidecar installs) re-pulls; if that pull
    /// fails (offline, unpublished tag) an existing cache is still used — a stale guest beats no
    /// containers at all — and the sidecar stays unwritten so the next launch retries.
    private func ensureInitfs() async throws -> Containerization.Mount {
        let dir = storageRoot.appendingPathComponent("initfs", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cacheURL = dir.appendingPathComponent("vminit.ext4")
        let refURL = dir.appendingPathComponent("vminit.ext4.reference")
        let cachedMount = Containerization.Mount.block(
            format: "ext4", source: cacheURL.path, destination: "/", options: ["ro"])
        let haveCache = FileManager.default.fileExists(atPath: cacheURL.path)
        if haveCache {
            let cachedRef = (try? String(contentsOf: refURL, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if cachedRef == configuration.artifacts.initfs {
                return cachedMount
            }
        }
        beginDownload(.initfs)
        defer { endDownload() }
        let store = try sharedImageStore()
        let initImage: InitImage
        do {
            initImage = try await store.getInitImage(
                reference: configuration.artifacts.initfs,
                auth: registryAuth(for: configuration.artifacts.initfs),
                progress: { [self] events in await advanceDownload(events, phase: .initfs) })
        } catch {
            if haveCache { return cachedMount }
            throw ContainerError.imagePullFailed("vminit (\(configuration.artifacts.initfs)): \(error)")
        }
        try? FileManager.default.removeItem(at: cacheURL)
        let mount = try await initImage.initBlock(at: cacheURL, for: .linuxArm)
        try? configuration.artifacts.initfs.write(to: refURL, atomically: true, encoding: .utf8)
        return mount
    }

    /// Build (once) the image store, content-addressed under the engine's storage root.
    func sharedImageStore() throws -> ImageStore {
        if let imageStore { return imageStore }
        let dir = storageRoot.appendingPathComponent("imagestore", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try ImageStore(path: dir)
        self.imageStore = store
        return store
    }

    /// HTTP Basic credentials for pulling `reference`, or `nil` for an anonymous pull. Which
    /// registry gets which credentials is the host's call (``WorkspaceRegistryCredentials``); the
    /// app scopes its credentials to the registry hosting its sandbox image, so public bases stay
    /// anonymous.
    func registryAuth(for reference: String) -> (any ContainerizationOCI.Authentication)? {
        guard let credential = configuration.registryCredentials?.credential(for: reference)
        else { return nil }
        return BasicAuthentication(username: credential.username, password: credential.token)
    }

    /// Allocate a NAT-mode network interface for a container, returning the interface and the host
    /// gateway address the guest reaches the Mac on (the subnet `.1`). The shared `VmnetNetwork` is
    /// built on first use. Internal (not private) so the rootfs-builder in the extension can use it.
    func makeInterface(for name: String) throws -> (any Interface, String) {
        var net = try network ?? VmnetNetwork(mode: .VMNET_SHARED_MODE)
        guard let iface = try net.createInterface(name) else {
            throw ContainerError.gatewayUnavailable
        }
        self.network = net  // write back the mutation (createInterface is `mutating`)
        guard let gateway = iface.ipv4Gateway?.description else {
            throw ContainerError.gatewayUnavailable
        }
        return (iface, gateway)
    }

    // MARK: - Lifecycle

    /// Ensure the named container is running and return its name plus the host-gateway IP (the
    /// container's view of the Mac, for routing the approval MCP server). Idempotent: a container
    /// already live in the registry is returned as-is; otherwise it is created from a clone of the
    /// cached provisioned rootfs, started, and (when freshly cloned) seeded.
    ///
    /// Concurrency: the cold-start path is coalesced per name (see ``starting``) — callers racing to
    /// start the same container all await the one start rather than each running the create path.
    public func ensureRunning(_ spec: ContainerSpec) async throws
        -> (name: String, hostGateway: String)
    {
        lastSpec[spec.name] = spec
        if let existing = live[spec.name] {
            // A VM that stopped on its own stays in `live` until its stop is handled. Handing it out
            // made every later turn fail dialing a dead agent, so check it and replace it instead.
            guard await existing.stopWatch.probeStopped(deadline: Self.vmStateProbeDeadline) else {
                return (spec.name, existing.gateway)
            }
            await vmStoppedUnexpectedly(
                name: spec.name, generation: existing.generation,
                reason: existing.stopWatch.stopReason ?? "the VM stopped")
            if let replacement = live[spec.name] {
                return (spec.name, replacement.gateway)
            }
        }
        // Join an already-running start for this name instead of racing it. A failed start is not
        // cached: the joiner sees the same error, and the next `ensureRunning` starts fresh.
        if let inFlight = starting[spec.name] {
            return try await inFlight.value
        }
        // The task clears its own slot as it finishes (rather than the caller doing it on return),
        // so a caller that's cancelled mid-join can't drop the entry while the start is still
        // running — which would let the next caller kick off a second, racing start.
        let task = Task<(name: String, hostGateway: String), Error> {
            defer { starting[spec.name] = nil }
            return try await performStart(spec)
        }
        starting[spec.name] = task
        return try await task.value
    }

    /// The actual cold-start path — only ever entered once per name at a time, via ``ensureRunning``.
    private func performStart(_ spec: ContainerSpec) async throws
        -> (name: String, hostGateway: String)
    {
        let vmm = try await sharedVMM()
        // The host's seed, computed once per start: its recipe keys the clone's reuse check and is
        // recorded after the script runs, so both see the same recipe.
        let seed = configuration.provisioner.seed(for: spec)
        let (rootfs, freshlyCloned, needsSeed) = try await instanceRootfs(
            for: spec, seedRecipe: seed.recipe)
        let (iface, gateway) = try makeInterface(for: spec.name)
        let contract = configuration.guestContract
        // The host sockets this spec relays, each paired with where the guest contract puts it, in
        // the contract's order (control first). A socket the contract does not name is not relayed.
        let relays = contract.relayedSockets.compactMap { guest in
            spec.relayedSocket(named: guest.name).map { (host: $0, guest: guest) }
        }
        let relaysControl =
            spec.relayedSocket(named: WorkspaceGuestContract.controlSocketName) != nil

        let memoryBytes = UInt64(spec.memoryGiB) * 1024 * 1024 * 1024
        // Attach a memory balloon unless the policy is disabled, so the autoballoon loop can return
        // idle guest memory to the host (see MemoryBalloon / `WorkspacePolicy.memory`).
        let balloon: MemoryBalloon? =
            configuration.policy().memory.enabled ? MemoryBalloon() : nil
        let container: LinuxContainer
        do {
            container = try LinuxContainer(spec.name, rootfs: rootfs, vmm: vmm) { config in
                // Keep the VM alive for `exec`: a long-lived init process (the agent and all
                // tooling run as subsequent `exec`s, exactly like `container exec` did). In hydrangeaOS
                // images that init is **hydrangeaos-init** (docs/HYDRANGEAOS.md §5): real zombie reaping,
                // signal forwarding, and — when a control socket is relayed in (HYDRANGEAOS_BRIDGE=1) —
                // supervised restart-with-backoff of the in-container control bridge (loopback
                // TCP → the relayed socket). The root init can reach the root-owned relayed
                // socket while the non-root agent only ever touches loopback TCP. Non-hydrangeaOS
                // images (legacy v7, custom) fall back to the old arrangement in the same probe:
                // a restart-looped bridge under a sleep keepalive. The bridge is SUPERVISED
                // either way — it is the single in-guest hop every session's MCP/control traffic
                // crosses, so a bridge that dies (guest OOM kill, a crash) without a restart
                // would sever the whole container's control plane until the container is
                // recreated.
                let hydrangeaosInit = "/usr/sbin/hydrangeaos-init"
                if relaysControl {
                    // Each relayed socket the bridge must be told about (the opt-in token proxy:
                    // its bridge port + guest socket) reaches the SAME bridge program via env (the
                    // guest contract's per-socket `bridgeEnv`) — it opens a forwarder per socket
                    // (loopback port → the relayed socket) alongside the control one, which needs
                    // none. The env is set inline before both the `hydrangeaos-init` exec (whose
                    // supervised `node` inherits it) and the non-hydrangeaOS fallback `node`, so no
                    // init change is needed. Absent when only the control socket is relayed → the
                    // bridge opens only the control forwarder, exactly as before.
                    let bridgeEnv = relays.map(\.guest.bridgeEnvPrefix).joined()
                    config.process.arguments = [
                        "/bin/sh", "-c",
                        "if [ -x \(hydrangeaosInit) ]; then \(bridgeEnv)HYDRANGEAOS_BRIDGE=1 exec \(hydrangeaosInit); fi; "
                            + "(while true; do \(bridgeEnv)node \(contract.controlBridgeGuestPath); sleep 1; done) & "
                            + "exec /bin/sleep infinity",
                    ]
                } else {
                    config.process.arguments = [
                        "/bin/sh", "-c",
                        "if [ -x \(hydrangeaosInit) ]; then exec \(hydrangeaosInit); fi; "
                            + "exec /bin/sleep infinity",
                    ]
                }
                config.cpus = spec.cpus
                config.memoryInBytes = memoryBytes
                config.interfaces = [iface]
                // NAT DNS lives at the gateway; the agent's tooling needs name resolution.
                config.dns = DNS(nameservers: [gateway])
                // Bind mounts: host dir → guest path at identical paths (virtiofs preserves the
                // host owner, so the agent — run as the host uid via `exec --user` — owns them).
                for mount in spec.mounts {
                    config.mounts.append(
                        .share(
                            source: mount.host, destination: mount.container,
                            options: mount.readOnly ? ["ro"] : []))
                }
                // Relay the per-container control socket in over vsock when set: the host approval
                // server + interceptor endpoint appears in the guest at the contract's control
                // guest path, so the agent reaches the host with no IP listener (no macOS network
                // prompts). The host side is dialed lazily per guest connection, so the server need
                // only be listening before the agent execs. `permissions` is left default here; the
                // guest socket's access for the non-root agent uid is set when the bridge lands.
                // Every other socket the spec relays (the opt-in Claude token proxy, which the
                // in-guest bridge forwards its port to) rides beside it; a container without a
                // proxy stays on the static token, unrelayed.
                if relaysControl, contract.control != nil {
                    config.sockets = relays.map { relay in
                        UnixSocketConfiguration(
                            source: URL(fileURLWithPath: relay.host.hostPath),
                            destination: URL(fileURLWithPath: relay.guest.guestPath),
                            direction: .into)
                    }
                }
                if let balloon { config.vmExtensions = [balloon] }  // [vendored patch] attach balloon
            }
        } catch {
            // The interface was allocated above but the VM never came up, so it'll never be released
            // via `stop` (nothing landed in `live`). Release it here so a retry can re-allocate the
            // same name instead of failing with "allocation with id … already exists".
            try? network?.releaseInterface(spec.name)
            throw ContainerError.startFailed(String(describing: error))
        }
        do {
            try await container.create()
            try await container.start()
        } catch {
            // A failed create/start can leave a created-but-unstarted VM holding resources; tear it
            // down explicitly (best-effort) before releasing the interface, same as above.
            try? await container.stop()
            try? network?.releaseInterface(spec.name)
            throw ContainerError.startFailed(String(describing: error))
        }

        // Capture both independent recovery capabilities before publishing the live container.
        // This is the last allowed `LinuxContainer.state` lookup for the emergency lane.
        let recoveryVM = try await container.withVirtualMachineInstance { vm in
            guard let vm = vm as? VZVirtualMachineInstance else {
                throw ContainerError.startFailed("VM does not expose the VZ emergency lane")
            }
            return vm
        }
        let emergencyHandle = recoveryVM.emergencyStopHandle(generation: container.generation)
        let generation = ContainerEmergencyGeneration(
            generation: emergencyHandle.generation, handleID: emergencyHandle.id)
        let name = spec.name
        let stopWatch = ContainerVMStopWatch(vm: recoveryVM) { [weak self] reason in
            Task {
                await self?.vmStoppedUnexpectedly(name: name, generation: generation, reason: reason)
            }
        }
        emergencyVMs.install(
            .init(handle: emergencyHandle, vm: recoveryVM, container: container, stopWatch: stopWatch),
            name: spec.name)
        live[spec.name] = LiveContainer(
            container: container, gateway: gateway, emergencyHandle: emergencyHandle,
            recoveryVM: recoveryVM, stopWatch: stopWatch, freshlyCloned: freshlyCloned,
            balloon: balloon, memoryCeilingBytes: memoryBytes)
        syncBackgroundActivity()
        if balloon != nil { startBalloonLoopIfNeeded() }
        startFileTablePressureLoopIfNeeded()
        // Installed after `live` is published, so a stop reported at once finds its entry.
        await stopWatch.install()

        // Seed a fresh clone, and also re-seed a reused clone whose seed an update has superseded
        // (`needsSeed` — see `instanceRootfs`). The host's seed is idempotent (the app's reinstalls
        // its shims + git safe.directory), so re-running it in place safely refreshes the
        // instrumentation without discarding the container's accumulated working files.
        if needsSeed {
            await self.seed(seed, in: container)
            recordSeedRecipe(seed.recipe, for: spec.name)
        }
        if freshlyCloned {
            // The vsock control plane is mandatory for agent containers, and its in-guest half —
            // `node` + the control bridge — rides in the image (sandbox image ≥ v4). A custom
            // image missing either would otherwise surface only as the agent CLI's opaque
            // "Available MCP tools: none" once the agent can't reach the host; probe once per
            // fresh clone and fail the start loudly and actionably instead.
            if relaysControl {
                try await verifyControlBridge(spec, in: container)
            }
        }
        return (spec.name, gateway)
    }

    /// Run `exec.argv` inside the named container as a fresh `exec`, returning a ``ProcessHandle``
    /// whose stdio is the guest process's stdio (over vsock). The agent process flows through this —
    /// the backend treats it identically to a host spawn. A unique exec id is generated per call.
    /// Phases are reported through ``WorkspaceExec/report(_:generation:)`` with this VM's generation;
    /// an attributed exec is bound to its session's gate subject first. `exec.user` nil runs as root.
    /// The engine always pipes stdin (`exec.stdin` is not consulted).
    ///
    /// A failure against a VM that has stopped on its own retires that generation and throws
    /// ``ContainerError/vmStopped(_:_:)``, rather than the transport error the dead VM produced
    /// ("failed to dial agent"), so the next start recreates it.
    public func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
        guard let live = live[name] else { throw ContainerError.notRunning(name) }
        do {
            return try await startExec(name, exec, on: live)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard await live.stopWatch.probeStopped(deadline: Self.vmStateProbeDeadline) else {
                throw error
            }
            let reason = live.stopWatch.stopReason ?? "the VM stopped"
            await vmStoppedUnexpectedly(name: name, generation: live.generation, reason: reason)
            throw ContainerError.vmStopped(name, reason)
        }
    }

    private func startExec(
        _ name: String, _ exec: WorkspaceExec, on live: LiveContainer
    ) async throws -> any ProcessHandle {
        let childEnvironment = exec.env
        let argv = exec.argv
        let workdir = exec.workdir
        let uid = exec.user?.uid ?? 0
        let gid = exec.user?.gid ?? 0
        let memoryLimitBytes = exec.memoryLimitBytes
        let generation = live.container.generation
        exec.report(.reserving, generation: generation)

        let (outStream, outCont) = AsyncThrowingStream<Data, Error>.makeStream()
        let (errStream, errCont) = AsyncThrowingStream<Data, Error>.makeStream()
        let stdin = StreamReader()
        let outWriter = StreamWriter(outCont, framing: .bytes)
        let errWriter = StreamWriter(errCont, framing: .bytes)
        let execID = "exec-\(UUID().uuidString.prefix(8))"
        let cancellation = ContainerExecCancellation()

        return try await withTaskCancellationHandler {
            // Kernel gate (docs/HYDRANGEAOS_KERNEL_GATE.md G3): bind this exec's cgroup to its
            // session's subject before the guest creates it, so nothing the session runs goes
            // unattributed. Bounded and fail-open; a no-op on a VM that can't gate. Only session
            // execs carry an attribution; maintenance execs stay unbound, which the gate never
            // checks.
            if let attribution = exec.attribution {
                await configuration.gate?.willStartExec(
                    container: name, execID: execID, session: attribution.sessionID)
            }
            exec.report(.dialing, generation: generation)
            let process = try await live.container.exec(execID) { p in
                p.arguments = argv  // argv[0] is the executable
                p.environmentVariables = childEnvironment.map { "\($0)=\($1)" }
                p.workingDirectory = workdir
                p.user = ContainerizationOCI.User(uid: UInt32(uid), gid: UInt32(gid))
                // A non-root exec is the agent in its own container, and it must not hold or regain
                // root there (docs/CONTAINER_ISOLATION.md §Agent privilege). The framework's default
                // grants every capability — effective AND ambient, so they survive the uid drop and
                // every exec below it — which made uid 501 root in all but name (CAP_SETUID,
                // CAP_DAC_OVERRIDE over the root-owned hydrashell policy, CAP_KILL, CAP_SYS_ADMIN).
                // Drop them all, and set no_new_privs so the kernel ignores setuid bits for the
                // whole tree: sudo/su stay inert even if a sudoers grant reappears. Root execs
                // (seeding, scratch containers) keep the framework default.
                if uid != 0 {
                    p.capabilities = Containerization.LinuxCapabilities()
                    p.noNewPrivileges = true
                }
                p.terminal = false  // pipe mode: keep stdout and stderr separable
                p.stdin = stdin
                p.stdout = outWriter
                p.stderr = errWriter
                // Hard per-exec memory ceiling → the guest applies it as this exec's own cgroup memory.max
                // (vendored containerization patch #9 + follow-up). nil = inherit the container's ceiling.
                p.memoryLimitInBytes = memoryLimitBytes
            }
            cancellation.register(process)
            try Task.checkCancellation()
            // LinuxProcess.start currently combines createProcess, three stdio connections, and
            // startProcess. Report that limitation explicitly as the coarse `starting` phase.
            exec.report(.starting, generation: generation)
            try await process.start()
            try Task.checkCancellation()
            // The trace (C3 E1): an attributed exec is reported once it runs. The guest's gate
            // reports the exec itself when one is configured, so the engine's copy is held back.
            observer.execStarted(
                container: name, generation: generation, execID: execID, exec: exec,
                pid: Int32(process.pid), kernelReports: configuration.gate != nil)
            return ContainerizedProcessHandle(
                process: process, stdin: stdin, stdoutWriter: outWriter, stderrWriter: errWriter,
                stdoutBytes: outStream, stderrBytes: errStream, stopWatch: live.stopWatch,
                settleTimeout: Self.unexpectedStopSettleTimeout)
        } onCancel: {
            stdin.finish()
            try? outWriter.close()
            try? errWriter.close()
            cancellation.cancel()
        }
    }

    /// Run `argv` to completion in the named **running** container (as `uid`/`gid`), draining and
    /// returning its combined stdout+stderr (line-joined, tail-capped) plus the exit code. Returns
    /// `nil` only when the container isn't live. Unlike ``exec`` — which streams a long-lived agent
    /// process — this is for short one-shot maintenance commands (the in-place CLI updater). Both
    /// streams are drained concurrently with the wait so neither back-pressures the guest.
    public func runCapturing(
        name: String, argv: [String], env: [String: String] = [:], uid: Int = 0, gid: Int = 0
    ) async -> (exitCode: Int32, output: String)? {
        guard live[name] != nil else { return nil }
        let handle: any ProcessHandle
        do {
            // A maintenance exec: no attribution (never gate-bound) and no phase observers. The
            // stdin mode `maintenance` sets is not consulted (see ``exec(_:_:)``).
            handle = try await exec(
                name,
                .maintenance(
                    argv: argv, env: env, workdir: "/", user: WorkspaceUser(uid: uid, gid: gid)))
        } catch {
            return (exitCode: -1, output: "\(error)")
        }
        func drain(_ stream: AsyncThrowingStream<Data, Error>) async -> [String] {
            var acc: [String] = []
            do {
                for try await line in stream where acc.count < 500 {
                    if let s = String(data: line, encoding: .utf8) { acc.append(s) }
                }
            } catch { /* stream error → return what we collected */ }
            return acc
        }
        async let out = drain(handle.stdoutLines)
        async let err = drain(handle.stderrLines)
        let code = await handle.wait()
        let lines = await (out + err)
        // Cap the reported tail so a chatty install can't bloat the result surfaced in the UI.
        let tail = lines.suffix(60).joined(separator: "\n")
        return (exitCode: code, output: tail)
    }

    /// Stop the container's VM (freeing its memory) but keep its on-disk rootfs clone, so the next
    /// `ensureRunning` recreates it fast and skips re-seeding. Drops the registry entry; best-effort.
    public func stop(name: String) async {
        guard let entry = live[name] else { return }
        let emergencyGeneration = ContainerEmergencyGeneration(
            generation: entry.emergencyHandle.generation, handleID: entry.emergencyHandle.id)
        entry.stopWatch.disarm()
        try? await entry.container.stop()
        // A late graceful stop from the retired generation must not erase a replacement which was
        // published while this await was suspended.
        guard let current = live[name], current.emergencyHandle.id == emergencyGeneration.handleID,
              current.emergencyHandle.generation == emergencyGeneration.generation
        else { return }
        live[name] = nil
        emergencyVMs.remove(name: name, generation: emergencyGeneration)
        // Release the container's vmnet address allocation so the same name can get a fresh
        // interface on the next `ensureRunning`. The allocator keys reservations by container id;
        // without this release it still holds `name`, and the recreate's `createInterface(name)`
        // throws "allocation with id \(name) already exists" — turning every idle-stop / restart
        // into a container that can't be brought back up (e.g. sending a chat after an idle stop).
        try? network?.releaseInterface(name)
        syncBackgroundActivity()
        await configuration.gate?.containerStopped(name)
        observer.containerStopped(container: name, generation: entry.container.generation)
    }

    /// The kernel gate transport for `name`'s current VM generation (vendored patch #21), or nil
    /// when it isn't running. Read off the lock-backed emergency registry, so it never queues on
    /// this actor. The container manager attaches it to the gate coordinator on every start. Public:
    /// it is this engine's `ContainerWorkspaceEngine.gateTransport(name:)` (C1 W3).
    public nonisolated func gateTransport(name: String) -> (any HydrangeaGateTransport)? {
        guard let entry = emergencyVMs.entry(name: name) else { return nil }
        return LinuxContainerGateTransport(
            container: entry.container,
            generationID: "\(entry.handle.id.uuidString)-\(entry.handle.generation)")
    }

    /// The kernel-gate coordinator this engine binds session execs through, when its configured
    /// exec gate is one (C1 D6). A host attaches the engine's started containers to the same one,
    /// so an exec's binding and its container's policy always meet in one coordinator.
    public nonisolated var gateCoordinator: HydrangeaGateCoordinator? {
        configuration.gate as? HydrangeaGateCoordinator
    }

    /// Begin/end the process-activity assertion so it tracks `live`: hold it while any VM is running,
    /// release it once the last one stops. Idempotent — safe to call after every `live` mutation.
    /// Deliberately *allows* idle system sleep: a sleeping Mac suspends and later resumes the VM,
    /// which is fine, and blocking sleep would needlessly drain the battery. It only blocks App Nap
    /// and the app being terminated out from under a live container.
    private func syncBackgroundActivity() {
        if !live.isEmpty, backgroundActivity == nil {
            backgroundActivity = ProcessInfo.processInfo.beginActivity(
                options: [
                    .userInitiatedAllowingIdleSystemSleep, .suddenTerminationDisabled,
                    .automaticTerminationDisabled,
                ],
                reason: configuration.activityReason)
        } else if live.isEmpty, let activity = backgroundActivity {
            ProcessInfo.processInfo.endActivity(activity)
            backgroundActivity = nil
        }
    }

    /// Reclaim VM memory by stopping then recreating the container in place. The rootfs clone and
    /// its instrumentation persist on disk, so the recreate reuses them (no re-seed). No-op if the
    /// engine never saw this container (no spec cached). Returns `false` when the recreate failed
    /// (the container is now down until the next `ensureRunning` retries), so callers don't read a
    /// swallowed failure as a successful restart.
    @discardableResult
    public func restart(name: String) async -> Bool {
        guard let spec = lastSpec[name] else {
            await stop(name: name)
            return false
        }
        await stop(name: name)
        let restarted: (name: String, hostGateway: String)? = try? await ensureRunning(spec)
        return restarted != nil
    }

    // MARK: - Independent emergency recovery lane

    /// Current retained emergency identity for `name`; no guest RPC or container state lookup.
    public nonisolated func emergencyGeneration(name: String) -> ContainerEmergencyGeneration? {
        guard let handle = emergencyVMs.entry(name: name)?.handle else { return nil }
        return ContainerEmergencyGeneration(generation: handle.generation, handleID: handle.id)
    }

    /// Issue one liveness RPC on a newly dialed agent/vsock channel. The retained direct VM
    /// reference means this never enters `LinuxContainer.state` or adopts an existing gRPC channel.
    public nonisolated func freshChannelPing(
        name: String, generation: ContainerEmergencyGeneration, deadline: Duration
    ) async -> FreshChannelPingResult {
        guard let entry = emergencyVMs.entry(name: name, generation: generation) else {
            return .staleGeneration
        }

        var bounds = DeadlinePolicy.Bounds()
        bounds.dial = deadline
        bounds.filesystem = deadline
        bounds.agentClose = deadline
        let policy = DeadlinePolicy(bounds: bounds)
        do {
            let agent = try await entry.vm.dialFreshAgent(deadlinePolicy: policy)
            do {
                _ = try await agent.getenv(key: "PATH")
                try await agent.close()
            } catch {
                try? await agent.close()
                throw error
            }
            guard emergencyVMs.entry(name: name, generation: generation) != nil else {
                return .staleGeneration
            }
            return .responsive
        } catch {
            return .failed(String(describing: error))
        }
    }

    /// Request the retained hard-stop lane without entering this actor. This bypasses
    /// `LinuxContainer.stop`, its state gate, guest RPCs, statistics, and normal lifecycle actors.
    public nonisolated func requestEmergencyStop(
        name: String, generation: ContainerEmergencyGeneration
    ) -> Bool {
        guard let entry = emergencyVMs.entry(name: name, generation: generation) else { return false }
        // The quorum delivers its own outcomes for this stop; it must not also read as unexpected.
        entry.stopWatch.disarm()
        // Kill admission before the lock-free VZ request is enqueued. Every exec which reserved
        // this generation but has not committed will now fail with `staleGeneration`.
        entry.container.markGenerationDead()
        return entry.handle.requestStop()
    }

    /// Await the retained handle's bounded Virtualization stop-completion signal without entering
    /// the engine actor, container state gate, or VM instance lifecycle lock.
    public nonisolated func waitForEmergencyStop(
        name: String, generation: ContainerEmergencyGeneration,
        deadline: ContinuousClock.Instant
    ) async -> Bool {
        guard let entry = emergencyVMs.entry(name: name, generation: generation) else { return false }
        return await entry.handle.waitUntilStopped(deadline: deadline)
    }

    /// Actor-isolated registry/network cleanup after the nonisolated stop request is already on VZ's
    /// queue. It intentionally does not call `LinuxContainer.stop` or wait on its state gate.
    public func retireEmergencyGeneration(
        name: String, generation: ContainerEmergencyGeneration, force: Bool
    ) -> Bool {
        guard let entry = live[name], entry.emergencyHandle.id == generation.handleID,
              entry.emergencyHandle.generation == generation.generation
        else { return false }
        guard force || entry.emergencyHandle.hasStopped else { return false }
        live[name] = nil
        emergencyVMs.remove(name: name, generation: generation)
        try? network?.releaseInterface(name)
        syncBackgroundActivity()
        return true
    }

    // MARK: - Unexpected VM stops

    /// A new subscription to every generation that stops on its own (see ``ContainerVMStopWatch``).
    public func unexpectedStops() -> AsyncStream<ContainerVMStopEvent> {
        let (stream, continuation) = AsyncStream<ContainerVMStopEvent>.makeStream()
        let id = UUID()
        unexpectedStopSubscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeUnexpectedStopSubscriber(id) }
        }
        return stream
    }

    private func removeUnexpectedStopSubscriber(_ id: UUID) {
        unexpectedStopSubscribers[id] = nil
    }

    /// Retire a generation whose VM stopped without the host asking, then tell the subscribers.
    /// Idempotent per generation: the delegate callback, a failed exec and `ensureRunning` may all
    /// get here for the same stop, and only the call that still finds the generation live acts.
    ///
    /// Retiring follows ``retireEmergencyGeneration(name:generation:force:)``: no
    /// `LinuxContainer.stop` on the way (it would queue guest RPCs against a VM that is gone), just
    /// the registry, the vmnet allocation and the gate. The rootfs clone and `lastSpec` remain, so
    /// the next `ensureRunning` recreates the container from disk without re-seeding.
    func vmStoppedUnexpectedly(
        name: String, generation: ContainerEmergencyGeneration, reason: String
    ) async {
        guard let entry = live[name], entry.generation == generation else { return }
        configuration.log.fault(
            "vm_stopped_unexpectedly container=\(name, privacy: .public) generation=\(generation.generation, privacy: .public) reason=\(reason, privacy: .public) subscribers=\(unexpectedStopSubscribers.count, privacy: .public)")
        entry.container.markGenerationDead()
        live[name] = nil
        emergencyVMs.remove(name: name, generation: generation)
        try? network?.releaseInterface(name)
        syncBackgroundActivity()

        let stopWatch = entry.stopWatch
        if unexpectedStopSubscribers.isEmpty {
            stopWatch.latch.settle()
        } else {
            let event = ContainerVMStopEvent(
                containerName: name, generation: generation, reason: reason, occurredAt: Date(),
                acknowledge: { stopWatch.latch.settle() })
            for continuation in unexpectedStopSubscribers.values { continuation.yield(event) }
        }
        await configuration.gate?.containerStopped(name)
    }

    /// Rebuild the one vmnet NAT shared by every container in this app process. A normal container
    /// restart intentionally reuses `network`; that is why a wedged vmnet DNS proxy used to survive
    /// every agent retry and only quitting the app fixed it. The container manager invokes this behind
    /// a global idle barrier, so stopping all live (but idle) VMs cannot interrupt a turn. Rootfs
    /// clones and `lastSpec` remain, making the next start a fast recreate on a new vmnet reference.
    public func resetNetwork() async {
        for name in Array(live.keys) {
            await stop(name: name)
        }
        network = nil
    }

    /// Stop the container and delete its on-disk rootfs clone. Returns `true` once it's gone
    /// (including when it never existed). Best-effort.
    @discardableResult
    public func remove(name: String) async -> Bool {
        await stop(name: name)
        lastSpec[name] = nil
        removeInstanceClone(named: name)
        return !FileManager.default.fileExists(atPath: instanceRootfsURL(for: name).path)
    }

    /// True if the named container is currently running in this process.
    public func isRunning(_ name: String) async -> Bool {
        live[name] != nil
    }

    /// True if the container is running, or has a persisted rootfs clone on disk (stopped but
    /// recreatable without a rebuild).
    public func containerExists(_ name: String) async -> Bool {
        live[name] != nil || FileManager.default.fileExists(atPath: instanceRootfsURL(for: name).path)
    }

    /// Names of all containers currently running in this process.
    public func list() async -> [String] {
        Array(live.keys)
    }

    // MARK: - Resource usage

    /// Each statistics round trip is independently bounded; two reads plus the interval stay inside
    /// the container manager's 4.5-second per-container budget.
    private static let resourceStatisticsDeadlineSeconds: TimeInterval = 2
    private static let resourceSampleIntervalNanoseconds: UInt64 = 200_000_000

    /// Sample the container's live CPU and memory for the Control panel's resource monitor. CPU is a
    /// real delta: two `statistics()` reads around a ~200 ms sleep, normalized across the container's
    /// cores to 0…100. Best-effort: `nil` when the container isn't running or the probe fails.
    public func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? {
        guard let entry = live[name] else { return nil }
        let container = entry.container
        let generation = container.generation
        guard let s1 = await withTimeout(Self.resourceStatisticsDeadlineSeconds, {
            try? await container.statistics()
        }) else { return nil }
        let t1 = DispatchTime.now().uptimeNanoseconds
        do {
            try await Task.sleep(nanoseconds: Self.resourceSampleIntervalNanoseconds)
        } catch {
            return nil
        }
        guard let s2 = await withTimeout(Self.resourceStatisticsDeadlineSeconds, {
            try? await container.statistics()
        }) else { return nil }
        let t2 = DispatchTime.now().uptimeNanoseconds
        guard let current = live[name], current.container === container,
              container.generation == generation else { return nil }

        // `cpu.usageUsec` is cumulative CPU time across all cores. Busy fraction over the window,
        // normalized by the core count, gives an aggregate 0…100 utilization. Divide by the ACTUAL
        // elapsed wall-clock (the sleep plus scheduling/await latency), not the requested 200 ms —
        // under load the real interval is longer, and assuming 200 ms over-reads (a true 60% can
        // show as 100%). Guard against a zero/negative interval.
        let windowUsec = max(1.0, Double(t2 &- t1) / 1000.0)
        let cores = Double(max(1, container.cpus))
        let deltaUsec = max(0, Double(s2.cpu?.usageUsec ?? 0) - Double(s1.cpu?.usageUsec ?? 0))
        let cpuPercent = deltaUsec / (windowUsec * cores) * 100
        return WorkspaceUsageSample(
            cpuPercent: cpuPercent,
            memoryUsedBytes: s2.memory?.usageBytes ?? 0,
            memoryTotalBytes: s2.memory?.limitBytes ?? 0,
            ioBytes: s2.blockIO?.devices.reduce(0) { partial, device in
                partial &+ device.readBytes &+ device.writeBytes
            })
    }

    // MARK: - Automatic memory reclamation (balloon)

    /// Start the autoballoon driver if it isn't already running. Idempotent.
    private func startBalloonLoopIfNeeded() {
        guard balloonLoop == nil else { return }
        balloonLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let nextDelaySeconds = await self.adjustBalloons()
                if nextDelaySeconds == 0 { return }  // nothing left to drive — stop
                try? await Task.sleep(nanoseconds: nextDelaySeconds * 1_000_000_000)
            }
        }
    }

    /// One autoballoon pass: under the current memory-management policy, retarget every live
    /// container's balloon from its live working set. Returns the seconds to wait before the next
    /// pass, or `0` to stop the loop (no live containers — it restarts on the next `ensureRunning`).
    /// The target always leaves headroom over the working set (never inflates below resident memory,
    /// which would force guest reclaim/OOM) and never drops below the policy floor.
    private func adjustBalloons() async -> UInt64 {
        if live.isEmpty {
            balloonLoop = nil
            return 0
        }
        let policy = configuration.policy().memory
        // Policy is read each pass, so it can change live. A disabled policy idle-polls so a later
        // change resumes without needing a container restart.
        guard policy.enabled else { return 30 }
        for entry in live.values {
            guard let balloon = entry.balloon else { continue }
            // A failed/empty stats read must NEVER leave the balloon at a stale inflated target —
            // that pins the guest below its footprint with no way out (the non-recovering freeze).
            // Fully deflate (target → the configured ceiling) so the guest gets all its memory back,
            // then try again next pass.
            guard let stats = try? await entry.container.statistics(),
                let used = stats.memory?.usageBytes, used > 0,
                let ceiling = stats.memory?.limitBytes, ceiling > 0
            else {
                balloon.setTarget(entry.memoryCeilingBytes, hysteresis: 0)
                continue
            }
            // `used` is cgroup `memory.current`, which bills page cache to the container. Agents read
            // the host repo over virtiofs, so that cache grows to whatever is free — left in the
            // figure it masquerades as live footprint and the target sticks at the ceiling forever.
            // Discount the cold half so the target tracks memory the guest can't give back.
            let reclaimable = stats.memory?.inactiveFile ?? 0
            let target = policy.target(
                usageBytes: used, reclaimableBytes: reclaimable, ceilingBytes: ceiling)
            balloon.setTarget(target, hysteresis: policy.hysteresisBytes)
        }
        return UInt64(max(1, policy.cadenceSeconds.rounded(.up)))
    }

    /// Force an immediate balloon pass (the "Reclaim memory now" action), so reclamation doesn't
    /// wait for the next scheduled tick. No-op when ballooning is off.
    public func reclaimMemoryNow() async {
        _ = await adjustBalloons()
    }

    /// End-to-end health of a container's control plane — the loopback-TCP → control-bridge →
    /// relayed-unix-socket → host-endpoint path every agent's MCP traffic crosses: responsive,
    /// bridge unreachable (the in-guest bridge is down), unresponsive (connected, but nothing past
    /// the bridge answers — the black-hole wedge), or the probe could not run.
    public typealias ControlPlaneProbe = WorkspaceControlPlaneProbe

    /// Probe the named container's control plane from INSIDE the guest, exactly the way an agent
    /// reaches it: TCP to the loopback bridge port, one plain HTTP request, then wait briefly for
    /// ANY response bytes (an unauthenticated request still gets an HTTP error line — bytes back
    /// prove the whole path). Runs via `exec`, whose per-exec vsock stdio is independent of the
    /// control plane, so the probe works precisely when the control plane doesn't. Used by the
    /// spawn-stall watchdog to say WHICH hop is dead instead of guessing.
    public func probeControlPlane(name: String) async -> ControlPlaneProbe {
        guard let controlPort = configuration.guestContract.control?.bridgePort else {
            return .probeFailed("the guest contract has no control socket")
        }
        let script = """
            const net = require('net');
            let done = false;
            const finish = (code, msg) => { if (done) return; done = true; console.log(msg); process.exit(code); };
            const s = net.connect(\(controlPort), '127.0.0.1');
            s.on('connect', () => { s.write('GET /mcp HTTP/1.1\\r\\nHost: \(configuration.probeHostName)\\r\\nConnection: close\\r\\n\\r\\n'); });
            s.on('data', () => finish(0, 'RESPONSIVE'));
            s.on('error', (e) => finish(2, 'REFUSED:' + (e && e.code)));
            setTimeout(() => finish(3, 'SILENT'), 3000);
            """
        guard let result = await runCapturing(name: name, argv: ["node", "-e", script]) else {
            return .probeFailed("container isn't running")
        }
        switch result.exitCode {
        case 0: return .responsive
        case 2: return .bridgeUnreachable(result.output)
        case 3: return .unresponsive
        default: return .probeFailed("exit \(result.exitCode): \(result.output)")
        }
    }

    /// Post-mortem probe the moment an agent exits 137/SIGKILL, to tell apart the causes that all
    /// look like "status 137". One typed `statistics()` read: the cgroup `oom_kill` counter is the
    /// persistent, authoritative count of kernel OOM kills (it survives the kill). Three distinct
    /// findings: not registered (`running: false` — the host's own lifecycle stopped/restarted it),
    /// registered but silent even after a retried probe (`probeUnanswered` — the VM crashed or is
    /// wedged), or an answered probe with the OOM evidence. The retry matters: the balloon loop
    /// shows single `statistics()` reads DO fail transiently, and a one-off failure must not be
    /// reported as "the container went down".
    public func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
        guard let entry = live[name] else {
            return WorkspaceExitDiagnosis(running: false, oomKills: nil, sample: nil)
        }
        var probed = try? await entry.container.statistics()
        if probed == nil {
            try? await Task.sleep(nanoseconds: 300_000_000)
            probed = try? await entry.container.statistics()
        }
        guard let stats = probed else {
            return WorkspaceExitDiagnosis(
                running: true, probeUnanswered: true, oomKills: nil, sample: nil)
        }
        var sample: WorkspaceResourceSample?
        if let mem = stats.memory {
            sample = WorkspaceResourceSample(
                memoryUsedBytes: mem.usageBytes, memoryTotalBytes: mem.limitBytes)
        }
        return WorkspaceExitDiagnosis(
            running: true,
            oomKills: stats.memoryEvents.map { Int($0.oomKill) },
            sample: sample)
    }
}

// The app's `SandboxEngine` conformance (its env-convention `exec` form and its kill-diagnosis
// shape) is the embedding app's.

/// The engine behind the SDK's container engine protocol (C1 D1, D2). The readouts above are the
/// SDK's types, so they satisfy both this protocol and the app's `SandboxEngine` directly; the
/// members here are the requirements whose shape differs from the engine's own calls (a started
/// value rather than a tuple, a typed user, a keep set) and the ones both protocols default.
extension ContainerizationWorkspaceEngine: ContainerWorkspaceEngine {
    public nonisolated var kind: WorkspaceEngineKind { .darwinContainerization }

    /// Session, control and scratch containers on Apple silicon, unbounded by policy. The kernel
    /// gate is per container (it needs the gate kernel and a gate-capable initfs), so the engine
    /// reports it as unavailable here and each running container reports its own status.
    public func probe() async -> WorkspaceHostProfile {
        let classes: [WorkspaceClass] = [.sessionContainer, .controlContainer, .scratchContainer]
        if let reason = Self.unsupportedReason {
            return WorkspaceHostProfile(
                offers: [], unavailable: Dictionary(uniqueKeysWithValues: classes.map { ($0, reason) }))
        }
        return WorkspaceHostProfile(
            offers: classes.map {
                WorkspaceHostProfile.ClassOffer(
                    workspaceClass: $0, engine: kind, nativeArchitectures: ["arm64"], capacity: nil,
                    inUse: live.count, coverage: .containerWithShell,
                    kernelGate: .unavailable("reported per container once it runs"))
            })
    }

    public func reconcileDisk(keep: WorkspaceKeepSet) async {
        await reconcileDisk(keepNames: keep.names, keepPrefixes: keep.prefixes)
    }

    /// Stop every live container, keeping each clone on disk.
    public func stopAllForRelocation() async {
        for name in Array(live.keys).sorted() {
            await stop(name: name)
        }
    }

    /// No pre-container gateway: vmnet allocates one per container. (Implemented here because
    /// both container engine protocols default it.)
    public func sessionHostGateway() async throws -> String? { nil }

    /// Resolve `hostname` from inside the guest with libc's resolver through Node's `dns.lookup`
    /// (every current agent image carries Node), with a hard deadline so a dead DNS proxy cannot
    /// wedge recovery. The same script as both protocols' default, implemented here because both
    /// default it.
    public func probeDNS(name: String, hostname: String) async -> WorkspaceDNSProbe {
        let script = """
            const dns = require('dns');
            let done = false;
            const finish = (code, msg) => {
              if (done) return;
              done = true;
              console.log(msg);
              process.exit(code);
            };
            dns.lookup(process.argv[1], (error, address) => {
              if (error) finish(2, `${error.code || 'DNS'}:${error.message}`);
              else finish(0, address || 'RESOLVED');
            });
            setTimeout(() => finish(3, 'DNS_TIMEOUT'), 4000);
            """
        guard let result = await runCapturing(
            name: name, argv: ["node", "-e", script, hostname], env: [:], uid: 0, gid: 0)
        else {
            return .probeFailed("container isn't running")
        }
        switch result.exitCode {
        case 0: return .responsive
        case 2, 3: return .lookupFailed(result.output)
        default: return .probeFailed("exit \(result.exitCode): \(result.output)")
        }
    }

    public func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
        let started: (name: String, hostGateway: String) = try await ensureRunning(spec)
        return WorkspaceStarted(
            name: started.name, hostGateway: started.hostGateway,
            generation: emergencyGeneration(name: started.name)?.generation ?? 0)
    }

    public func runCapturing(
        name: String, argv: [String], env: [String: String], user: WorkspaceUser
    ) async -> (exitCode: Int32, output: String)? {
        await runCapturing(name: name, argv: argv, env: env, uid: user.uid, gid: user.gid)
    }
}

/// The engine's independent recovery lane (the lock-backed registry and the retained VZ stop
/// handle above) is the SDK's `ContainerEmergencyLane`, which the manager's emergency-replacement
/// quorum drives.
extension ContainerizationWorkspaceEngine: ContainerEmergencyLane {}

// The kernel gate transport ``gateTransport(name:)`` hands out is Gate/LinuxContainerGateTransport.swift.
#endif
