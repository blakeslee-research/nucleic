import Foundation
import HydrangeaProtocol

/// Local leases over one VM engine: the `.vm` placement's provider for a host that drives a
/// ``VMWorkspaceEngine`` directly (C1 D5). Holds are counted per guest, a run attached to a lease
/// hears when its guest stops or disappears, and exec goes to the engine under the name the engine
/// runs the guest as.
///
/// Mechanism only: admission, idle suspend and the Done reap are the VM manager's (they move with
/// `VMWorkspaceManager`, D4/D6). Releasing the last hold here stops nothing; a host that wants those
/// policies serves `.vm` through its manager instead.
public actor VMEngineExecProvider: WorkspaceExecProvider {
    private struct Attached {
        let physicalName: String
        let onLost: @Sendable () async -> Void
        /// Whether a change snapshot has shown the guest live since the attach. A guest is only
        /// declared lost once it was seen, or explicitly stopped, so a snapshot that predates the
        /// boot cannot settle a run.
        var seenLive: Bool
    }

    private let engine: any VMWorkspaceEngine
    private let clock: @Sendable () -> Date
    /// Lease ids holding each guest, by logical name.
    private var holds: [String: Set<UUID>] = [:]
    /// The engine's name and generation for each guest, by logical name.
    private var instances: [String: WorkspaceStarted] = [:]
    private var attached: [String: Attached] = [:]
    private var watcher: Task<Void, Never>?

    public init(
        engine: any VMWorkspaceEngine, clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.engine = engine
        self.clock = clock
    }

    deinit { watcher?.cancel() }

    /// Leases currently held on the guest `name`.
    public func holdCount(_ name: String) -> Int { holds[name]?.count ?? 0 }

    // MARK: WorkspaceLeasing

    public func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        kind: WorkspaceLease.Kind
    ) async throws -> WorkspaceLease {
        guard case .vm(let vm) = spec else {
            throw WorkspaceExecError.unsupportedSpec(spec.workspaceClass)
        }
        let started = try await engine.ensureRunning(vm)
        instances[vm.name] = started
        let lease = WorkspaceLease(
            workspace: WorkspaceID(name: vm.name, workspaceClass: vm.workspaceClass),
            physicalName: started.name, generation: started.generation, owner: owner,
            ownerGeneration: ownerGeneration, kind: kind, acquiredAt: clock())
        holds[vm.name, default: []].insert(lease.id)
        return lease
    }

    public func release(_ lease: WorkspaceLease) async {
        let name = lease.workspace.name
        holds[name]?.remove(lease.id)
        if holds[name]?.isEmpty == true { holds[name] = nil }
    }

    public func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
        -> WorkspaceRunAttachment?
    {
        let name = lease.workspace.name
        guard isHeld(lease), let instance = instances[name],
            lease.isCurrent(atGeneration: instance.generation)
        else { return nil }
        let attachment = WorkspaceRunAttachment(id: UUID().uuidString, leaseID: lease.id)
        attached[attachment.id] = Attached(
            physicalName: instance.name, onLost: onLost, seenLive: false)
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
        guard isHeld(lease) else { throw WorkspaceExecError.unknownLease }
        return try await engine.exec(lease.physicalName, exec, longRunning: nil)
    }

    public func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis? {
        guard workspace.workspaceClass.isVM else { return nil }
        let physical = instances[workspace.name]?.name ?? workspace.name
        let entry = await engine.runningVMs().first { $0.name == physical }
        let sample = await engine.sampleResourceUsage(name: physical)
        return WorkspaceExitDiagnosis(
            running: entry?.state == .running, oomKills: nil,
            sample: sample.map {
                WorkspaceResourceSample(
                    memoryUsedBytes: $0.memoryUsedBytes, memoryTotalBytes: $0.memoryTotalBytes)
            })
    }

    // MARK: Loss

    private func isHeld(_ lease: WorkspaceLease) -> Bool {
        holds[lease.workspace.name]?.contains(lease.id) == true
    }

    private func watchIfNeeded() {
        guard watcher == nil else { return }
        let engine = self.engine
        watcher = Task { [weak self] in
            for await snapshot in await engine.changes() {
                guard let self else { return }
                await self.observe(snapshot)
            }
        }
    }

    /// One registry snapshot: a guest that stopped, or vanished after it was seen live, settles
    /// every run attached to it, once.
    func observe(_ snapshot: [VMEntry]) async {
        let byName = Dictionary(snapshot.map { ($0.name, $0.state) }, uniquingKeysWith: { _, new in new })
        var lost: [@Sendable () async -> Void] = []
        for (id, run) in attached {
            switch byName[run.physicalName] {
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
