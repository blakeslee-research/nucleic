// The `.vm` placement served through the VM manager (C1 D6, hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md
// §5.1): the exec adapter's VM provider in the app, in place of the SDK's `VMEngineExecProvider`
// over the bare engine, which applies none of the manager's policy. The portable `VMWorkspaceManager`
// (D4's move) replaces this with a native conformance.
//
// Compiled only where MacVMManager.swift is (Package.swift excludes it on Linux and Windows).
#if os(macOS)
import Foundation
import HydrangeaProtocol

/// The app's VM manager as the exec adapter's VM provider (C1 D6). A lease is the manager's
/// ``MacVMManager/ensureRunning(_:)``, so the concurrent-guest admission (and the store's eviction
/// ranking once bound), the transparent resume of a suspended guest and the busy count all apply;
/// its release is ``MacVMManager/finished(name:)``, once per lease, which re-arms the idle timer (the
/// idle stop, and the Done suspend and reap the store drives, see their turn as over). Execs go
/// through the manager's typed exec, so an attributed one gets Managed Git and an empty workdir is
/// the guest account's home. A run attached to a lease hears when its guest stops, or disappears
/// after it was seen live.
///
/// A `.pin` lease is served like a run lease: the app's background-wait pins are
/// ``MacVMManager/holdForBackgroundWait(_:)``, keyed by session, which no port call reaches.
/// Leases carry generation 0: a VZ instance has no generation yet (the engine's `WorkspaceStarted`).
public actor MacVMWorkspaceExecProvider: WorkspaceExecProvider {
    private struct Attached {
        let name: String
        let onLost: @Sendable () async -> Void
        /// Whether a change snapshot has shown the guest live since the attach, so a snapshot that
        /// predates the boot cannot settle a run.
        var seenLive: Bool
    }

    private let manager: MacVMManager
    private let clock: @Sendable () -> Date
    /// The guest each held lease holds, by lease id.
    private var holds: [UUID: String] = [:]
    private var attached: [String: Attached] = [:]
    private var watcher: Task<Void, Never>?

    public init(manager: MacVMManager, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.manager = manager
        self.clock = clock
    }

    deinit { watcher?.cancel() }

    /// Leases this provider currently holds on the guest `name`.
    public func holdCount(_ name: String) -> Int { holds.values.filter { $0 == name }.count }

    // MARK: WorkspaceLeasing

    public func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        kind: WorkspaceLease.Kind
    ) async throws -> WorkspaceLease {
        guard case .vm(let vm) = spec else {
            throw WorkspaceExecError.unsupportedSpec(spec.workspaceClass)
        }
        // The engine clones only its provisioner's default base (as its `VMWorkspaceEngine` boot).
        guard vm.baseImage.variant.isEmpty else {
            throw MacVMWorkspaceEngineError.baseVariantUnsupported(vm.baseImage)
        }
        let started = try await manager.ensureRunning(MacVMSpec(vm))
        let lease = WorkspaceLease(
            workspace: WorkspaceID(name: vm.name, workspaceClass: vm.workspaceClass),
            physicalName: started.name, generation: 0, owner: owner,
            ownerGeneration: ownerGeneration, kind: kind, acquiredAt: clock())
        holds[lease.id] = vm.name
        return lease
    }

    /// Ends the lease's turn on the manager exactly once (idempotent), which arms the idle timer
    /// when it was the last.
    public func release(_ lease: WorkspaceLease) async {
        guard let name = holds.removeValue(forKey: lease.id) else { return }
        await manager.finished(name: name)
    }

    public func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
        -> WorkspaceRunAttachment?
    {
        guard holds[lease.id] != nil else { return nil }
        let attachment = WorkspaceRunAttachment(id: UUID().uuidString, leaseID: lease.id)
        attached[attachment.id] = Attached(name: lease.physicalName, onLost: onLost, seenLive: false)
        watchIfNeeded()
        return attachment
    }

    // MARK: WorkspaceExecProvider

    public func detach(_ attachment: WorkspaceRunAttachment) async {
        attached[attachment.id] = nil
    }

    public func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws
        -> any ProcessHandle
    {
        guard holds[lease.id] != nil else { throw WorkspaceExecError.unknownLease }
        return try await manager.exec(lease.physicalName, exec)
    }

    public func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis? {
        guard workspace.workspaceClass.isVM else { return nil }
        let entry = await manager.runningVMs().first { $0.name == workspace.name }
        let sample = await manager.sampleResourceUsage(name: workspace.name)
        return WorkspaceExitDiagnosis(
            running: entry?.state == .running, oomKills: nil,
            sample: sample.map(\.resourceSample))
    }

    // MARK: Loss

    private func watchIfNeeded() {
        guard watcher == nil else { return }
        let manager = self.manager
        watcher = Task { [weak self] in
            for await snapshot in await manager.vmChanges() {
                guard let self else { return }
                await self.observe(snapshot)
            }
        }
    }

    /// One registry snapshot: a guest that stopped, or vanished after it was seen live, settles
    /// every run attached to it, once. (The engine's registry drops a stopped guest, so vanishing is
    /// how a stop shows.)
    func observe(_ snapshot: [MacVMEntry]) async {
        let byName = Dictionary(
            snapshot.map { ($0.name, $0.state) }, uniquingKeysWith: { _, new in new })
        var lost: [@Sendable () async -> Void] = []
        for (id, run) in attached {
            switch byName[run.name] {
            case .stopped?:
                lost.append(run.onLost)
                attached[id] = nil
            case nil:
                if run.seenLive {
                    lost.append(run.onLost)
                    attached[id] = nil
                }
            case .booting?, .running?, .suspended?:
                attached[id]?.seenLive = true
            }
        }
        for onLost in lost { await onLost() }
    }
}
#endif
