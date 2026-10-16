// The VM engine behind the SDK's `VMWorkspaceEngine` (C1 D4,
// hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §1.10, §2.3).
//
// A wrapper rather than `extension MacVMEngine: VMWorkspaceEngine`: several requirements differ from
// the engine's own members only in their return type (`runningVMs`, `changes`, `sampleResourceUsage`,
// and `suspend`/`resume`, which return a `Bool` here and throw there), so a direct conformance would
// make every context-free call site of those members ambiguous. ContainerEngine took the direct path
// once D2's readout typealiases collapsed the twins; the VM readouts get theirs in D6, and the
// wrapper collapses into a direct conformance then. Every member forwards; no engine member changed.
//
// Compiled only where MacVMEngine.swift is (Package.swift excludes it on Linux and Windows).
#if os(macOS)
import Foundation

/// `MacVMEngine` as the SDK's VM engine. Reach it as ``MacVMEngine/workspaceEngine``.
public struct MacVMWorkspaceEngine: VMWorkspaceEngine {
    public let engine: MacVMEngine

    public init(engine: MacVMEngine) {
        self.engine = engine
    }

    public var kind: WorkspaceEngineKind { .darwinVirtualization }

    /// The engine's whole store (clones, both bases, the restore and Linux caches).
    public var localStorageRoot: URL? { engine.localStorageRoot }

    public func probe() async -> WorkspaceHostProfile { await engine.workspaceProfile() }

    public func reconcileDisk(keep: WorkspaceKeepSet) async {
        await engine.reconcileWorkspaceDisk(keep: keep)
    }

    /// No pass to force: a guest's memory is its configured ceiling, released only by a stop or a
    /// suspend, which the manager's idle policy owns.
    public func reclaimMemoryNow() async {}

    /// Stop every guest the engine knows, the disk-suspended ones included, keeping each clone on
    /// disk (the manager's own `stopAllForRelocation` also clears its timers first).
    public func stopAllForRelocation() async {
        let entries: [MacVMEntry] = await engine.runningVMs()
        for name in entries.map(\.name).sorted() {
            await engine.stop(name: name)
        }
    }

    public func ensureRunning(_ spec: VMSpec) async throws -> WorkspaceStarted {
        guard spec.baseImage.variant.isEmpty else {
            throw MacVMWorkspaceEngineError.baseVariantUnsupported(spec.baseImage)
        }
        let started: (name: String, ipAddress: String) =
            try await engine.ensureRunning(MacVMSpec(spec))
        // The control plane is vsock, so the guest reaches the host at no address of its own; the
        // NAT IP the engine reports is the guest's, for display only. A VZ instance has no
        // generation the SDK's diagnostics could tie an exec to yet.
        return WorkspaceStarted(name: started.name, hostGateway: nil, generation: 0)
    }

    public func exec(_ name: String, _ exec: WorkspaceExec, longRunning: VMLongRunning?)
        async throws -> any ProcessHandle
    {
        try await engine.workspaceExec(name: name, exec, longRunning: longRunning)
    }

    public func suspend(name: String) async throws {
        guard await engine.suspend(name: name) else {
            throw MacVMWorkspaceEngineError.suspendFailed(name)
        }
    }

    public func resume(name: String) async throws {
        guard await engine.resume(name: name) else {
            throw MacVMWorkspaceEngineError.resumeFailed(name)
        }
    }

    public func stop(name: String) async { await engine.stop(name: name) }

    @discardableResult public func remove(name: String) async -> Bool {
        await engine.remove(name: name)
    }

    public func runningVMs() async -> [VMEntry] {
        let entries: [MacVMEntry] = await engine.runningVMs()
        return entries.map { VMEntry($0) }
    }

    /// The engine's registry stream, each snapshot mapped. Latest-wins like the source; ending the
    /// consumer's iteration ends the forwarding task, which unsubscribes from the engine.
    public func changes() async -> AsyncStream<[VMEntry]> {
        let source: AsyncStream<[MacVMEntry]> = await engine.changes()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                for await entries in source { continuation.yield(entries.map { VMEntry($0) }) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? {
        let sample: MacVMResourceSample? = await engine.sampleResourceUsage(name: name)
        return sample.map {
            WorkspaceUsageSample(
                cpuPercent: $0.cpuPercent, memoryUsedBytes: $0.memoryUsedBytes,
                memoryTotalBytes: $0.memoryTotalBytes)
        }
    }

    public func baseStatus(_ guestOS: WorkspaceGuestOS) async -> VMBaseStatus {
        await engine.baseImageProvisioner.baseStatus(guestOS)
    }

    // `surface` keeps the protocol's `nil`: `VMWorkspaceSurface` has no members yet, and computer
    // use still goes through `MacVMManager` and the app's `MacVMSurfaceHost`.
}

/// Why a `VMWorkspaceEngine` call on ``MacVMWorkspaceEngine`` failed where the engine's own member
/// reports only `false`.
public enum MacVMWorkspaceEngineError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The guest is not running, or the framework refused to pause it.
    case suspendFailed(String)
    /// The guest is not suspended, or restoring it failed.
    case resumeFailed(String)
    /// The engine clones only its provisioner's default base for each OS.
    case baseVariantUnsupported(VMBaseImageRef)

    public var description: String {
        switch self {
        case let .suspendFailed(name):
            return "VM \"\(name)\" could not be suspended: it isn't running, or the guest refused to pause."
        case let .resumeFailed(name):
            return "VM \"\(name)\" could not be resumed: it isn't suspended, or restoring it failed."
        case let .baseVariantUnsupported(base):
            return "No \(base.guestOS.rawValue) base variant \"\(base.variant)\": this engine clones "
                + "only its default base."
        }
    }
}

extension VMEntry {
    /// The SDK's entry for an engine registry row: booting until the agent answers (a thaw in
    /// flight reads as booting too), suspended for a RAM-paused or disk-suspended guest, else
    /// running. The engine does not track the owning session, so `owner` is `nil`.
    init(_ entry: MacVMEntry) {
        let state: State
        if entry.booting || entry.resuming {
            state = .booting
        } else if entry.paused {
            state = .suspended
        } else {
            state = .running
        }
        self.init(name: entry.name, guestOS: entry.os.workspaceGuestOS, state: state)
    }
}

extension MacVMEngine {
    /// This engine as the SDK's `VMWorkspaceEngine` (C1 D4): what a host's `.vm` placement and the
    /// exec adapter drive.
    public nonisolated var workspaceEngine: MacVMWorkspaceEngine { MacVMWorkspaceEngine(engine: self) }

    /// The macOS and Linux guest classes: capacity is the policy's per-OS ceiling and occupancy the
    /// admission gate's, the same counts ``ensureRunning(_:)`` admits against. Trace coverage is not
    /// established for guests yet (C3 says what a VM's shell can show), so it is `.unknown`, which
    /// is never read as empty. A macOS guest has no kernel control; a Linux guest boots a stock
    /// kernel until C4 brings the hydrangeaOS gate.
    func workspaceProfile() -> WorkspaceHostProfile {
        let classes = WorkspaceGuestOS.allCases.map(\.workspaceClass)
        if let reason = Self.unsupportedReason {
            return WorkspaceHostProfile(
                offers: [], unavailable: Dictionary(uniqueKeysWithValues: classes.map { ($0, reason) }))
        }
        let capacity = configuration.policy().capacity
        let occupied = admission().occupied
        return WorkspaceHostProfile(
            offers: WorkspaceGuestOS.allCases.map { os in
                WorkspaceHostProfile.ClassOffer(
                    workspaceClass: os.workspaceClass, engine: .darwinVirtualization,
                    nativeArchitectures: ["arm64"], capacity: capacity.limit(for: os),
                    inUse: occupied[GuestOS(os), default: 0], coverage: .unknown,
                    kernelGate: os == .macOS
                        ? .notApplicable
                        : .unavailable("Linux guests boot a stock kernel until C4"))
            })
    }

    /// Disk GC over a keep set: the exact names, every clone a prefix keeps, and (whatever the set
    /// says) every running, disk-suspended or booting guest's clone.
    func reconcileWorkspaceDisk(keep: WorkspaceKeepSet) async {
        let present = (try? FileManager.default.contentsOfDirectory(atPath: instancesDir.path)) ?? []
        let keepNames = keep.names
            .union(present.filter(keep.keeps))
            .union(workspaceRetainedNames())
        await reconcileDisk(keepNames: keepNames)
    }

    /// Run a typed exec (C1 D4). The argv is shell-quoted into the remote body exactly as
    /// ``exec(name:workdir:env:argv:)`` does. An attributed exec is agent-run, so it gets Managed
    /// Git like that path (the exec's own env wins); a maintenance exec gets none, like the
    /// untapped `run`. An empty workdir is the guest account's home. The guest has one account, so
    /// `user` and the per-exec memory cap do not apply. `longRunning` detaches the process with its
    /// output in the given guest log.
    func workspaceExec(name: String, _ exec: WorkspaceExec, longRunning: VMLongRunning?)
        async throws -> any ProcessHandle
    {
        exec.report(.dialing)
        let body = exec.argv.map(Self.shQuote).joined(separator: " ")
        var env = exec.env
        if exec.isAttributed {
            env.merge(await gitCredentialEnv(name: name)) { existing, _ in existing }
        }
        let handle = try await execHandle(
            name: name, workdir: exec.workdir.isEmpty ? nil : exec.workdir, env: env,
            remoteBody: body, longRunning: longRunning != nil, logPath: longRunning?.logPath)
        if case .closed = exec.stdin { handle.closeStdin() }
        exec.report(.started)
        return handle
    }
}
#endif
