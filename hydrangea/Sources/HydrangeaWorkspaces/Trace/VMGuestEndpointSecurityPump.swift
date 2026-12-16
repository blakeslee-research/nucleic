import Foundation
import HydrangeaProtocol

/// Where a macOS guest's Endpoint Security status and events come from: the guest agent's `ping`
/// and `es-events` ops (``VMGuestEndpointSecurityWire``). `vm` is the VM's own name.
public protocol VMGuestEndpointSecuritySource: Sendable {
    /// The agent's status, from its `ping`; nil when the agent is unreachable.
    func status(vm: String) async -> VMGuestEndpointSecurityStatus?
    /// One `es-events` poll. Throws when the poll could not be made or answered.
    func drain(vm: String, afterSeq: UInt64, maxBytes: Int) async throws -> VMGuestEndpointSecurityDrain
}

/// The macOS VM engine's sink, decorated with the guest's Endpoint Security feed
/// (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §6).
///
/// - **Forwarding.** Every observation goes to `downstream` unchanged, so with the trace off the
///   downstream sink still counts them as ignored.
/// - **Members.** On the side, the pump learns a VM's member sessions from the engine's `kernel`
///   observations under `mac-vm:<name>` and an `engine:*` generation, and ends the VM's state on the
///   engine's stop `environment` (gate `stopped`).
/// - **Capability.** At a VM's first member it asks the source for the status, evaluates the
///   capability and emits the VM's `environment` (shell only, `es:absent`, at once when there is no
///   source). Only when the facets are on does it poll `es-events`, every `pollInterval`, or at once
///   while the guest has more to send.
/// - **Failure.** A failed poll is a change to `failed`: the facets go off with a `kernelRing` gap
///   and polling stops until the VM is started again. A status that turns the facets off stops
///   polling the same way.
/// - **Leases.** For a VM `leaseTap` hosts, the ES records go to the tap as gate events and the
///   environment as the guest's, instead of to `downstream`: the lease's owner files them.
///
/// `observe` never blocks or throws; the source is only ever called from the pump's own tasks.
/// ``close()`` stops every poll.
public final class VMGuestEndpointSecurityPump: WorkspaceObservationSink, @unchecked Sendable {
    /// The roots of `session`'s environment in the VM named by the second argument: its worktree,
    /// which the guest mounts at its host path.
    public typealias Roots = @Sendable (SessionID, String) -> [HydrangeaTraceEnvironment.Root]
    public typealias Sleep = @Sendable (Duration) async throws -> Void

    public static let defaultPollInterval: Duration = .seconds(1)
    public static let defaultMaxBytes = 256 * 1024
    /// The engine's stop `environment` gate text (``WorkspaceObservationMapper``).
    static let stoppedGate = "stopped"

    private struct VMState {
        var mapper: VMGuestEndpointSecurityMapper
        let epoch: UInt64
        var task: Task<Void, Never>?
        var polling = false
    }

    private let downstream: any WorkspaceObservationSink
    private let source: (any VMGuestEndpointSecuritySource)?
    private let capability: VMGuestEndpointSecurityCapability
    private let roots: Roots
    private let pollInterval: Duration
    private let maxBytes: Int
    private let hasShell: Bool
    private let nowMs: @Sendable () -> UInt64
    private let sleep: Sleep
    private let leaseTap: LeaseGuestTraceTap?
    private let lock = NSLock()
    private var vms: [String: VMState] = [:]
    /// The sessions a Linux guest has declared for, by the guest's own name.
    private var linuxMembers: [String: Set<SessionID>] = [:]
    private var nextEpoch: UInt64 = 0
    private var closed = false

    public init(
        downstream: any WorkspaceObservationSink, source: (any VMGuestEndpointSecuritySource)?,
        capability: VMGuestEndpointSecurityCapability, roots: @escaping Roots,
        pollInterval: Duration = VMGuestEndpointSecurityPump.defaultPollInterval,
        maxBytes: Int = VMGuestEndpointSecurityPump.defaultMaxBytes, hasShell: Bool = true,
        nowMs: @escaping @Sendable () -> UInt64 = WorkspaceEngineObserver.wallClockMs,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        leaseTap: LeaseGuestTraceTap? = nil
    ) {
        self.downstream = downstream
        self.source = source
        self.capability = capability
        self.roots = roots
        self.pollInterval = pollInterval
        self.maxBytes = max(1, maxBytes)
        self.hasShell = hasShell
        self.nowMs = nowMs
        self.sleep = sleep
        self.leaseTap = leaseTap
    }

    deinit {
        for state in vms.values { state.task?.cancel() }
    }

    // MARK: Readout

    /// The VMs with a member, by their own names.
    public var vmNames: [String] { lock.withLock { vms.keys.sorted() } }

    /// Whether `vm`'s `es-events` poll is running.
    public func isPolling(vm: String) -> Bool { lock.withLock { vms[vm]?.polling ?? false } }

    /// `vm`'s mapper, for a readout.
    public func mapper(vm: String) -> VMGuestEndpointSecurityMapper? {
        lock.withLock { vms[vm]?.mapper }
    }

    // MARK: Sink

    public func observe(_ observation: HydrangeaTraceObservation) {
        // The side effects go first, so a VM's first `environment` reaches the node ahead of the
        // exec that announced it, and a stopped VM's poll can no longer emit after the stop.
        switch observation {
        case .kernel(let container, let generation, let records, let atMs):
            if let vm = Self.vmName(container),
                generation.hasPrefix(Self.engineGenerationPrefix)
            {
                var seen: Set<SessionID> = []
                for session in records.flatMap(\.sessions) where seen.insert(session).inserted {
                    learn(vm: vm, session: session, atMs: atMs)
                }
            } else if let vm = Self.linuxVMName(container),
                generation.hasPrefix(Self.engineGenerationPrefix)
            {
                var seen: Set<SessionID> = []
                for session in records.flatMap(\.sessions) where seen.insert(session).inserted {
                    learnLinux(vm: vm, session: session, atMs: atMs)
                }
            }
        case .environment(_, let environment, _):
            if environment.gate == Self.stoppedGate, let vm = Self.vmName(environment.environment.id) {
                end(vm: vm)
            } else if environment.gate == Self.stoppedGate,
                let vm = Self.linuxVMName(environment.environment.id)
            {
                lock.withLock { _ = linuxMembers.removeValue(forKey: vm) }
            }
        default:
            break
        }
        downstream.observe(observation)
    }

    /// Stop every poll and forget every VM. Observations still go to `downstream`.
    public func close() {
        let tasks: [Task<Void, Never>] = lock.withLock {
            closed = true
            linuxMembers.removeAll()
            defer { vms.removeAll() }
            return vms.values.compactMap(\.task)
        }
        for task in tasks { task.cancel() }
    }

    // MARK: Members

    private static let engineGenerationPrefix = "engine:"

    static func vmName(_ environmentID: String) -> String? {
        let prefix = VMGuestEndpointSecurityMapper.environmentPrefix
        guard environmentID.hasPrefix(prefix), environmentID.count > prefix.count else { return nil }
        return String(environmentID.dropFirst(prefix.count))
    }

    /// The prefix the engine's observations (and the shell feed and the tool target) name a Linux
    /// guest with.
    static let linuxEnvironmentPrefix = "linux-vm:"

    static func linuxVMName(_ environmentID: String) -> String? {
        let prefix = linuxEnvironmentPrefix
        guard environmentID.hasPrefix(prefix), environmentID.count > prefix.count else { return nil }
        return String(environmentID.dropFirst(prefix.count))
    }

    /// A Linux guest has no Endpoint Security feed: its first session's exec declares it, under the
    /// id its own shell events and the tool target use, with the shell as the only facet (its
    /// hydrashell spool is drained after each `linux_vm_exec`). Once per (VM, session) until the VM
    /// stops. The mapper stays the macOS guest's.
    private func learnLinux(vm: String, session: SessionID, atMs: UInt64) {
        let known = lock.withLock { closed || linuxMembers[vm]?.contains(session) == true }
        guard !known else { return }
        let memberRoots = roots(session, vm)
        lock.withLock {
            guard !closed, linuxMembers[vm, default: []].insert(session).inserted else { return }
            let environment = HydrangeaTraceEnvironment(
                environment: HydrangeaTraceEnvironmentRef(
                    .linuxVM, id: Self.linuxEnvironmentPrefix + vm),
                coverage: hasShell ? .shellOnly : HydrangeaTraceCoverage.none,
                gate: VMGuestEndpointSecurityCapability.gate(.absent), roots: memberRoots)
            emit([.environment(sessionID: session, environment: environment, atMs: atMs)], vm: vm)
        }
    }

    private func learn(vm: String, session: SessionID, atMs: UInt64) {
        let known = lock.withLock { closed || vms[vm]?.mapper.members.contains(session) == true }
        guard !known else { return }
        // The host's closure runs outside the lock.
        let memberRoots = roots(session, vm)
        lock.withLock {
            guard !closed else { return }
            let first = vms[vm] == nil
            if first {
                nextEpoch += 1
                vms[vm] = VMState(
                    mapper: VMGuestEndpointSecurityMapper(
                        vm: vm, capability: capability, hasShell: hasShell),
                    epoch: nextEpoch)
            }
            guard var state = vms[vm] else { return }
            var out = state.mapper.addMember(session, roots: memberRoots, atMs: atMs)
            if first {
                if source == nil {
                    out += state.mapper.apply(status: nil, atMs: atMs)
                } else {
                    let epoch = state.epoch
                    state.polling = true
                    state.task = Task { [weak self] in await self?.run(vm: vm, epoch: epoch) }
                }
            }
            vms[vm] = state
            emit(out, vm: vm)
        }
    }

    private func end(vm: String) {
        let task: Task<Void, Never>? = lock.withLock { vms.removeValue(forKey: vm)?.task }
        task?.cancel()
    }

    // MARK: Polling

    private func run(vm: String, epoch: UInt64) async {
        defer {
            lock.withLock {
                if vms[vm]?.epoch == epoch { vms[vm]?.polling = false }
            }
        }
        guard let source else { return }
        let status = await source.status(vm: vm)
        guard let first = update(vm: vm, epoch: epoch, { $0.apply(status: status, atMs: $1) }),
            first.facetsOn
        else { return }
        while !Task.isCancelled {
            guard let afterSeq = lock.withLock({ () -> UInt64? in
                guard let state = vms[vm], state.epoch == epoch else { return nil }
                return state.mapper.afterSeq
            }) else { return }
            let drain: VMGuestEndpointSecurityDrain
            do {
                drain = try await source.drain(vm: vm, afterSeq: afterSeq, maxBytes: maxBytes)
            } catch {
                _ = update(vm: vm, epoch: epoch) { mapper, atMs in mapper.failDrain(atMs: atMs) }
                return
            }
            guard let after = update(vm: vm, epoch: epoch, { $0.ingest(drain, atMs: $1) }),
                after.facetsOn
            else { return }
            if after.drainAgain { continue }
            do { try await sleep(pollInterval) } catch { return }
        }
    }

    /// Applies `change` to `vm`'s mapper while the VM is still the one `epoch` started, and emits
    /// what it returns. Nil once the VM has stopped or the pump has closed.
    private func update(
        vm: String, epoch: UInt64,
        _ change: (inout VMGuestEndpointSecurityMapper, UInt64) -> [HydrangeaTraceObservation]
    ) -> (facetsOn: Bool, drainAgain: Bool)? {
        let atMs = nowMs()
        return lock.withLock {
            guard !closed, var state = vms[vm], state.epoch == epoch else { return nil }
            let out = change(&state.mapper, atMs)
            vms[vm] = state
            emit(out, vm: vm)
            return (state.mapper.facetsOn, state.mapper.drainAgain)
        }
    }

    // MARK: Delivery

    /// Hands the pump's own observations on: to the lease tap for a hosted VM, else downstream.
    /// Called under the lock; both ends are non-blocking.
    private func emit(_ out: [HydrangeaTraceObservation], vm: String) {
        guard !out.isEmpty else { return }
        guard let leaseTap, let hosted = hostedName(vm: vm, tap: leaseTap) else {
            for item in out { downstream.observe(item) }
            return
        }
        var announced = false
        for item in out {
            switch item {
            case .kernel(_, let generation, let records, let atMs):
                _ = leaseTap.ingest(gateEvents: Self.gateEvents(
                    records, container: hosted, generation: generation, atMs: atMs))
            case .environment(_, let environment, _):
                // One guest, one environment: the lease's owner is the session it is filed under.
                guard !announced else { continue }
                announced = true
                let workspace = leaseTap.hostedWorkspace(container: hosted)
                let roots = environment.roots.isEmpty
                    ? workspace?.guestWorktree.map { [.init(path: $0, scope: .known(.worktree))] } ?? []
                    : environment.roots
                leaseTap.ingest(
                    environment: HydrangeaTraceEnvironment(
                        environment: environment.environment, coverage: environment.coverage,
                        gate: environment.gate, roots: roots),
                    forContainer: hosted)
            default:
                // A lease feed carries events, not losses: the shell-only environment that follows a
                // loss is what tells the owner the facets went off.
                break
            }
        }
    }

    /// The name the tap hosts `vm` under: the VM's own name, or its trace id.
    private func hostedName(vm: String, tap: LeaseGuestTraceTap) -> String? {
        if tap.isHosting(container: vm) { return vm }
        for id in [VMGuestEndpointSecurityMapper.environmentPrefix + vm, Self.linuxEnvironmentPrefix + vm]
        where tap.isHosting(container: id) {
            return id
        }
        return nil
    }

    /// The kernel records as the gate events a lease tap reads.
    static func gateEvents(
        _ records: [HydrangeaTraceKernelRecord], container: String, generation: String, atMs: UInt64
    ) -> [HydrangeaGateEvent] {
        let timestamp = Date(timeIntervalSince1970: Double(atMs) / 1_000)
        return records.compactMap { record -> HydrangeaGateEvent? in
            let kind: HydrangeaGateEvent.Kind
            switch record.type.known {
            case .exec?: kind = .exec
            case .write?: kind = .write
            default: return nil
            }
            return HydrangeaGateEvent(
                containerID: container, sessionID: record.sessions.first, kind: kind,
                target: record.path, verdict: .observed, timestamp: timestamp, seq: record.seq,
                pid: record.pid, command: record.comm,
                writeOperation: kind == .write ? HydrangeaGateEvent.WriteOperation(rawValue: record.aux) : nil,
                subjectID: record.subjectID, cgroupID: record.cgroupID, generationID: generation,
                guestDropped: record.dropped)
        }
    }
}
