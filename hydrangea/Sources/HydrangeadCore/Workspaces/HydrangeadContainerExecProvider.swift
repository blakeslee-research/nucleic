import Foundation
import HydrangeaProtocol
import HydrangeaToolServer
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Local leases over one container engine: the `.container` placement's provider for a host that
/// drives a ``ContainerWorkspaceEngine`` directly (D1 slice 3; the container twin of the SDK's
/// `VMEngineExecProvider`). On rung 2 the engine is K2's `HostKernelContainerEngine`.
///
/// - **Leases.** Holds are counted per container; a lease carries the engine's physical name and
///   generation, so a restart invalidates it.
/// - **Control plane, bind before start.** A rung-2 container bind-mounts the host's relayed
///   sockets as files, so each must exist before the container is created. When the engine says
///   ``WorkspaceControlChannelOrder/bindBeforeStart`` the endpoint is bound to the control
///   socket's host path first (which creates the listening socket), and every other relayed socket
///   file that does not exist yet is created empty; an engine that relays after start gets the
///   SDK's default order.
/// - **Stale mounts.** A bind mount names an inode, and a listener that stopped and came back
///   is a new one (the tool server keeps a container's control socket listening between turns, so
///   a turn normally finds the same file; a session that ended, or a file replaced under the
///   listener, does not). A container that is running without holds, whose relayed socket is no
///   longer the inode it mounted, is stopped and recreated rather than left pointing at a dead
///   socket.
/// - **Idle stop.** The last release starts the spec's idle timer; the container stops when it
///   runs out with no new hold, and the control socket the tool server kept for it stops with it.
///   (The managers' fuller policies are above the engine; the daemon needs at least this much so a
///   finished session's container does not live forever.)
/// - **Loss.** An attached run hears when its container stops or is replaced (polled; the engine
///   has no change stream).
public actor HydrangeadContainerExecProvider: WorkspaceExecProvider {
    private struct Attached {
        let name: String
        let generation: UInt64
        let onLost: @Sendable () async -> Void
        var task: Task<Void, Never>?
    }

    /// Consecutive polls that must find the container not running before an attached run is told it
    /// was lost (about three poll intervals): one failed probe must not end a running turn.
    static let lossReadsRequired = 3

    private let engine: any ContainerWorkspaceEngine
    private let gateAttachment: (any ContainerGateAttachment)?
    private let clock: @Sendable () -> Date
    private let pollInterval: Duration
    private var holds: [String: Set<UUID>] = [:]
    private var instances: [String: WorkspaceStarted] = [:]
    /// Relayed socket host path → file identity, as mounted into each running container.
    private var mounted: [String: [String: String]] = [:]
    private var idleTimers: [String: Task<Void, Never>] = [:]
    private var attached: [String: Attached] = [:]
    /// The tool server and relayed control socket path each container's endpoint was last bound
    /// through: the server keeps that listener between turns, and the idle stop gives it back.
    private var keptControlSockets: [String: (server: ToolEndpointServer, path: String)] = [:]

    /// - Parameter gateAttachment: told of every successful start (idempotent), so the kernel gate
    ///   pushes the container's policy; `nil` runs the container ungated.
    public init(
        engine: any ContainerWorkspaceEngine, gateAttachment: (any ContainerGateAttachment)? = nil,
        pollInterval: Duration = .seconds(1), clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.engine = engine
        self.gateAttachment = gateAttachment
        self.pollInterval = pollInterval
        self.clock = clock
    }

    public func holdCount(_ name: String) -> Int { holds[name]?.count ?? 0 }

    // MARK: WorkspaceLeasing

    public func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        kind: WorkspaceLease.Kind
    ) async throws -> WorkspaceLease {
        guard case .container(let container) = spec else {
            throw WorkspaceExecError.unsupportedSpec(spec.workspaceClass)
        }
        return try await lease(container, owner: owner, ownerGeneration: ownerGeneration, kind: kind)
    }

    public func release(_ lease: WorkspaceLease) async {
        let name = lease.workspace.name
        holds[name]?.remove(lease.id)
        guard holds[name]?.isEmpty ?? false else { return }
        holds[name] = nil
        startIdleTimer(name, after: idleTimeouts[name])
        // A container the engine no longer runs (it was lost while held) has no use for the socket.
        // One not-running read is not proof (see `confirmedNotRunning`): a probe that failed at
        // turn end must not give the kept listener up while the container is still there.
        if keptControlSockets[name] != nil, await confirmedNotRunning(lease.physicalName) {
            await releaseKeptControlSocket(name)
        }
    }

    public func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
        -> WorkspaceRunAttachment?
    {
        let name = lease.workspace.name
        guard holds[name]?.contains(lease.id) == true, let instance = instances[name],
            lease.isCurrent(atGeneration: instance.generation)
        else { return nil }
        let attachment = WorkspaceRunAttachment(id: UUID().uuidString, leaseID: lease.id)
        let id = attachment.id
        let physical = instance.name
        let generation = instance.generation
        let engine = self.engine
        let interval = pollInterval
        let task = Task { [weak self] in
            // The engine's `isRunning` answers `false` both for a container that is stopped or gone
            // and for a probe that merely failed (the Linux engine's `crun state` returns nothing
            // when its temp file, its spawn or its output fails), and the two cannot be told apart
            // here. A loss ends the agent's turn, so it needs `lossReadsRequired` not-running reads
            // in a row; a running read starts the count again. A replaced container is a fact the
            // provider itself recorded, not a probe, and is reported at once.
            var misses = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                if Task.isCancelled { return }
                let running = await engine.isRunning(physical)
                let replaced = await self?.generation(of: name) != generation
                misses = running ? 0 : misses + 1
                if replaced || misses >= Self.lossReadsRequired {
                    await self?.lost(id)
                    return
                }
            }
        }
        attached[id] = Attached(name: name, generation: generation, onLost: onLost, task: task)
        return attachment
    }

    // MARK: WorkspaceExecProvider

    public func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        endpoint: WorkspaceEndpointBinding?
    ) async throws -> WorkspaceAcquisition {
        guard case .container(let container) = spec else {
            throw WorkspaceExecError.unsupportedSpec(spec.workspaceClass)
        }
        guard engine.controlChannelOrder == .bindBeforeStart else {
            // The default order: bring it up, then relay.
            let lease = try await lease(
                container, owner: owner, ownerGeneration: ownerGeneration, kind: .run)
            do {
                let socket = try await WorkspaceControlPlane.bindAfterStart(spec, endpoint: endpoint)
                return WorkspaceAcquisition(lease: lease, hostShellSocketPath: socket)
            } catch {
                await release(lease)
                throw error
            }
        }
        var socket: String?
        if let endpoint, await endpoint.isServed() {
            guard let path = container.relayedSocket(named: WorkspaceGuestContract.controlSocketName)?
                .hostPath
            else { throw WorkspaceExecError.noControlSocket(workspace: container.name) }
            let channel = try await endpoint.bind(to: .unixSocket(hostPath: path))
            guard await endpoint.isListening(on: channel) else {
                throw WorkspaceExecError.notListening(path: path)
            }
            socket = path
            // Only a binder this provider can later tell to let go is asked to keep the listener:
            // any other binder's socket closes with its last lease, as it always did.
            if let binder = endpoint.binder as? ToolServerEndpointBinder,
                await binder.server.retainSocket(path, forToken: endpoint.endpoint.token)
            {
                keptControlSockets[container.name] = (binder.server, path)
            }
        }
        do {
            let lease = try await lease(
                container, owner: owner, ownerGeneration: ownerGeneration, kind: .run)
            return WorkspaceAcquisition(lease: lease, hostShellSocketPath: socket)
        } catch {
            // The container did not come up: nothing mounts the socket the bind just kept. The
            // failed start does not say whether an earlier instance still runs, and one not-running
            // read is not proof either (see `confirmedNotRunning`): the kept socket is given up
            // only when the reads agree, and otherwise left to the idle timer and the next turn.
            if keptControlSockets[container.name] != nil,
                await confirmedNotRunning(container.name)
            {
                await releaseKeptControlSocket(container.name)
            }
            throw error
        }
    }

    public func detach(_ attachment: WorkspaceRunAttachment) async {
        attached.removeValue(forKey: attachment.id)?.task?.cancel()
    }

    public func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws
        -> any ProcessHandle
    {
        guard holds[lease.workspace.name]?.contains(lease.id) == true else {
            throw WorkspaceExecError.unknownLease
        }
        return try await engine.exec(lease.physicalName, exec)
    }

    public func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis? {
        guard workspace.workspaceClass.isContainer else { return nil }
        let physical = instances[workspace.name]?.name ?? workspace.name
        return await engine.diagnoseKill(name: physical)
    }

    // MARK: Bring-up

    private var idleTimeouts: [String: TimeInterval] = [:]

    private func lease(
        _ container: ContainerSpec, owner: SessionID, ownerGeneration: UInt64?,
        kind: WorkspaceLease.Kind
    ) async throws -> WorkspaceLease {
        let name = container.name
        idleTimers.removeValue(forKey: name)?.cancel()
        try Self.ensureRelayedSocketFiles(container)
        let current = Self.inodes(of: container)
        if let before = mounted[name], before != current, holds[name]?.isEmpty ?? true,
            await engine.isRunning(name)
        {
            await engine.stop(name: name)
        }
        let started = try await engine.ensureRunning(container)
        await gateAttachment?.containerStarted(container, physicalName: started.name)
        instances[name] = started
        mounted[name] = Self.inodes(of: container)
        idleTimeouts[name] = container.idleTimeout
        let lease = WorkspaceLease(
            workspace: WorkspaceID(name: name, workspaceClass: container.role),
            physicalName: started.name, generation: started.generation, owner: owner,
            ownerGeneration: ownerGeneration, kind: kind, acquiredAt: clock())
        holds[name, default: []].insert(lease.id)
        return lease
    }

    /// Every relayed socket's host path must exist before the container is created (K2 bind-mounts
    /// it as a file). A socket nothing serves yet is an empty placeholder; a listener that binds
    /// there later replaces it.
    static func ensureRelayedSocketFiles(_ container: ContainerSpec) throws {
        for relayed in container.relayedSockets
        where access(relayed.hostPath, F_OK) != 0 {
            try FileManager.default.createDirectory(
                atPath: (relayed.hostPath as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true)
            let fd = open(relayed.hostPath, O_CREAT | O_WRONLY | O_CLOEXEC, 0o600)
            guard fd >= 0 else {
                throw WorkspaceExecError.notListening(path: relayed.hostPath)
            }
            close(fd)
        }
    }

    /// Each relayed socket's identity: its inode and change time, because a deleted file's inode
    /// number may be handed to the file that replaces it.
    static func inodes(of container: ContainerSpec) -> [String: String] {
        var result: [String: String] = [:]
        for relayed in container.relayedSockets {
            var info = stat()
            if stat(relayed.hostPath, &info) == 0 {
                #if canImport(Glibc)
                let changed = "\(info.st_ctim.tv_sec).\(info.st_ctim.tv_nsec)"
                #else
                let changed = "\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
                #endif
                result[relayed.hostPath] = "\(info.st_dev):\(info.st_ino):\(changed)"
            }
        }
        return result
    }

    // MARK: Idle and loss

    private func generation(of name: String) -> UInt64? { instances[name]?.generation }

    private func startIdleTimer(_ name: String, after seconds: TimeInterval?) {
        guard let seconds, seconds > 0 else { return }
        idleTimers[name]?.cancel()
        idleTimers[name] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if Task.isCancelled { return }
            await self?.idleExpired(name)
        }
    }

    private func idleExpired(_ name: String) async {
        idleTimers[name] = nil
        guard holds[name]?.isEmpty ?? true else { return }
        await engine.stop(name: name)
        await releaseKeptControlSocket(name)
    }

    /// Whether the engine says `physicalName` is not running on `lossReadsRequired` reads in a row,
    /// a poll interval apart; a running read ends it at once. The engine's `isRunning` answers
    /// `false` for a probe that merely failed too (the loss poll in `attach` has the details), and
    /// giving up the kept listener costs the next turn its container, so one such read decides
    /// nothing. Nothing is held across the waits: the caller re-checks the holds before it acts.
    private func confirmedNotRunning(_ physicalName: String) async -> Bool {
        for read in 0..<Self.lossReadsRequired {
            if read > 0 { try? await Task.sleep(for: pollInterval) }
            if await engine.isRunning(physicalName) { return false }
        }
        return true
    }

    /// Give back the control socket the tool server kept listening for `name`'s container, which is
    /// down (or never came up), so it has nothing left to serve. Nothing happens while a lease holds
    /// the container, and the server itself keeps a socket a live tool lease still holds until that
    /// lease releases; both only ever cost a later turn the kept socket, never serve a wrong one.
    private func releaseKeptControlSocket(_ name: String) async {
        guard holds[name]?.isEmpty ?? true, let kept = keptControlSockets.removeValue(forKey: name)
        else { return }
        await kept.server.releaseRetainedSocket(kept.path)
    }

    private func lost(_ attachmentID: String) async {
        guard let run = attached.removeValue(forKey: attachmentID) else { return }
        await run.onLost()
    }
}
