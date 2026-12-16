// The VM engine as the SDK's `VMWorkspaceEngine` (C1 D4, D6;
// hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §1.10, §2.3).
//
// A direct conformance since D6, as ContainerEngine's has been since D2: the engine's guest OS,
// registry row and resource sample are the SDK's `WorkspaceGuestOS`, `VMEntry` and
// `WorkspaceUsageSample`, so the engine's own `runningVMs`, `changes` and `sampleResourceUsage` are the witnesses and D4's
// `MacVMWorkspaceEngine` wrapper is gone. Only `suspend`/`resume` keep a twin (the engine's report
// a `Bool`, the requirements throw), so a context-free call of either says `as Bool`. No engine
// member's behaviour changed.
//
// macOS only, like every HydrangeaWorkspacesDarwin source.
#if os(macOS)
import Foundation
import HydrangeaWorkspaces

extension VZWorkspaceEngine: VMWorkspaceEngine {
    public nonisolated var kind: WorkspaceEngineKind { .darwinVirtualization }

    // `localStorageRoot` (VZWorkspaceEngine.swift) is the engine's whole store: clones, both bases, the
    // restore and Linux caches. Never the protocol's `nil`.

    public func probe() async -> WorkspaceHostProfile { workspaceProfile() }

    /// The trace's engine-side sink (C3 E1).
    public func setObservationSink(_ sink: (any WorkspaceObservationSink)?) async {
        observer.setSink(sink)
        linuxObserver.setSink(sink)
    }

    public func reconcileDisk(keep: WorkspaceKeepSet) async {
        await reconcileWorkspaceDisk(keep: keep)
    }

    /// No pass to force: a guest's memory is its configured ceiling, released only by a stop or a
    /// suspend, which the manager's idle policy owns.
    public func reclaimMemoryNow() async {}

    /// Stop every guest the engine knows, the disk-suspended ones included, keeping each clone on
    /// disk (the manager's own `stopAllForRelocation` also clears its timers first).
    public func stopAllForRelocation() async {
        let entries = await runningVMs()
        for name in entries.map(\.name).sorted() {
            await stop(name: name)
        }
    }

    public func ensureRunning(_ spec: VMSpec) async throws -> WorkspaceStarted {
        guard spec.baseImage.variant.isEmpty else {
            throw MacVMWorkspaceEngineError.baseVariantUnsupported(spec.baseImage)
        }
        let started: (name: String, ipAddress: String) = try await ensureRunning(MacVMSpec(spec))
        // The control plane is vsock, so the guest reaches the host at no address of its own; the
        // NAT IP the engine reports is the guest's, for display only. A VZ instance has no
        // generation the SDK's diagnostics could tie an exec to yet.
        return WorkspaceStarted(name: started.name, hostGateway: nil, generation: 0)
    }

    public func exec(_ name: String, _ exec: WorkspaceExec, longRunning: VMLongRunning?)
        async throws -> any ProcessHandle
    {
        try await workspaceExec(name: name, exec, longRunning: longRunning)
    }

    public func suspend(name: String) async throws {
        let suspended: Bool = await suspend(name: name)
        guard suspended else { throw MacVMWorkspaceEngineError.suspendFailed(name) }
    }

    public func resume(name: String) async throws {
        let resumed: Bool = await resume(name: name)
        guard resumed else { throw MacVMWorkspaceEngineError.resumeFailed(name) }
    }

    public func baseStatus(_ guestOS: WorkspaceGuestOS) async -> VMBaseStatus {
        await baseImageProvisioner.baseStatus(guestOS)
    }

    // `stop(name:)`, `remove(name:)`, `runningVMs()`, `changes()` and `sampleResourceUsage(name:)`
    // are the engine's own (VZWorkspaceEngine.swift). `surface` keeps the protocol's `nil`:
    // `VMWorkspaceSurface` has no members yet, and computer use still goes through `MacVMManager`
    // and the app's `MacVMSurfaceHost`.
}

/// Why a `VMWorkspaceEngine` call on ``VZWorkspaceEngine`` failed where the engine's own member reports
/// only `false`.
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
    /// D4's mapping from the engine's registry row, kept for its call sites. Since D6 the row is a
    /// `VMEntry` (the app's `MacVMEntry`) whose registry-flag initializer derives the state, so this
    /// is the identity.
    init(_ entry: VMEntry) {
        self = entry
    }
}

extension VZWorkspaceEngine {
    /// This engine as the SDK's `VMWorkspaceEngine` (C1 D4): what a host's `.vm` placement and the
    /// exec adapter drive. The engine itself since D6, which dropped the wrapper.
    public nonisolated var workspaceEngine: VZWorkspaceEngine { self }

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
                    inUse: occupied[WorkspaceGuestOS(os), default: 0], coverage: .unknown,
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
        // The trace (C3 E1). A guest has no kernel gate yet, so the engine's report of the exec is
        // the only one; the handle's id is not a guest pid, so none is given.
        traceObserver(for: live[name]?.os).execStarted(
            container: name, generation: nil, execID: UUID().uuidString, exec: exec, pid: nil,
            kernelReports: false)
        return handle
    }
}
#endif
