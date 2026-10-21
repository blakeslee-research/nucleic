import Foundation
import HydrangeaProtocol

/// Push result of one `SetGatePolicy` (the vendored `GatePolicyResult`).
public struct HydrangeaGateApplyResult: Sendable, Hashable {
    /// False when the VM's kernel has no hydrangeaos_gate (stock kernel).
    public let supported: Bool
    public let registeredSubjects: Int
    /// The mode now in effect in the guest (`off|observe|enforce|unsupported`).
    public let mode: String

    public init(supported: Bool, registeredSubjects: Int, mode: String) {
        self.supported = supported
        self.registeredSubjects = registeredSubjects
        self.mode = mode
    }
}

/// The two gate RPCs of one container VM generation. Darwin and Linux microVMs: the adapter over
/// the vendored `LinuxContainer.setGatePolicy` / `gateEvents`; tests: a fake. An engine hands one
/// out per running container through ``ContainerWorkspaceEngine/gateTransport(name:)``.
public protocol HydrangeaGateTransport: Sendable {
    /// Identity of the VM generation this transport talks to. A new identity for the same
    /// container name means the VM was replaced: its policy and stream start over.
    var generationID: String { get }
    func apply(_ plan: HydrangeaGatePlan) async throws -> HydrangeaGateApplyResult
    /// Stream event batches until the guest ends the stream or the task is cancelled.
    func events(onBatch: @Sendable @escaping ([HydrangeaGateRawEvent]) async -> Void) async throws
    /// Stream the whole record stream (event batches, resolver answers, cgroup bindings) in the
    /// guest's order, until it ends or the task is cancelled (C3 A5; defaulted in
    /// HydrangeaGateRecords.swift to the event batches alone).
    func records(onRecords: @Sendable @escaping ([HydrangeaGateStreamRecord]) async -> Void)
        async throws
}

/// Per-container gate availability, the container's `gate:` diagnostic.
public enum HydrangeaGateStatus: Sendable, Hashable, CustomStringConvertible {
    /// Attached, first policy push not answered yet.
    case pending
    /// Policy applied; the guest reports `mode` with `subjects` registered cgroups.
    case active(mode: String, subjects: Int)
    /// The guest can't gate: a stock kernel (`supported == false`) or a vminit without the gate
    /// RPCs. Logged once; the container runs ungated.
    case unavailable(String)
    /// The kill switch is set (the policy's gate mode is `off`).
    case disabled
    /// The last push failed for a reason other than "unsupported" (retried on the next change).
    case failing(String)

    public var description: String {
        switch self {
        case .pending: return "gate: pending"
        case .active(let mode, let subjects): return "gate: \(mode) (\(subjects) subjects)"
        case .unavailable(let why): return "gate: unavailable (\(why))"
        case .disabled: return "gate: off"
        case .failing(let why): return "gate: error (\(why))"
        }
    }

    public var isUnavailable: Bool {
        if case .unavailable = self { return true }
        return false
    }
}

/// What one container's gate can observe after a push, for the trace's `environment` event (C3
/// A3). Equatable, so an unchanged environment is not reported twice.
public struct HydrangeaGateEnvironmentChange: Sendable, Hashable {
    /// The container's stable logical name (what gate events carry as `containerID`).
    public let logicalName: String
    public let status: HydrangeaGateStatus
    /// The mode the guest runs, when the gate is active.
    public let mode: String?
    public let isScratch: Bool
    /// The roots the kernel reports ordinary writes under.
    public let roots: [String]
    /// Roots the kernel's cap left out: writes under them are not reported.
    public let droppedRoots: [String]
    /// How many credential report rules the kernel holds.
    public let credentialRules: Int
    /// The sessions living in the container, with the worktree and git dir each sees.
    public let members: [HydrangeaGateSessionInfo]

    public init(
        logicalName: String, status: HydrangeaGateStatus, mode: String?, isScratch: Bool,
        roots: [String], droppedRoots: [String], credentialRules: Int,
        members: [HydrangeaGateSessionInfo]
    ) {
        self.logicalName = logicalName
        self.status = status
        self.mode = mode
        self.isScratch = isScratch
        self.roots = roots
        self.droppedRoots = droppedRoots
        self.credentialRules = credentialRules
        self.members = members
    }
}

/// Owns the kernel gate for every container VM a host runs (C1 plan §5.3): projects the lock table
/// into each VM's policy, pushes it on container start, before every session exec (so the exec's
/// cgroup is bound before its process runs), and — debounced — on every lock change; and relays
/// each VM's event stream to the host through a bounded sink.
///
/// A host builds one and owns it (there is no process-wide instance): its engines bind execs
/// through it as their ``WorkspaceExecGate``, its container manager attaches started containers
/// through ``HydrangeaGateEngineAttachment``, and the host installs its ``HydrangeaGateDelegate`` once
/// it can answer for its sessions and locks.
///
/// Fail-open throughout: a VM that can't gate (stock kernel, or a vminit without the gate RPCs) is
/// marked `unavailable` once and left alone; a push that times out never holds an exec back for
/// more than ``execPushBudget``.
public actor HydrangeaGateCoordinator {
    /// The longest an exec waits for its binding to reach the guest before starting anyway.
    static let execPushBudget: TimeInterval = 1.5
    /// Lock-change bursts (a multi-file grant, a release cascade) coalesce into one re-push.
    public static let defaultLockDebounce: Duration = .milliseconds(50)
    /// Exec bindings remembered per container. An exited exec's binding is inert in the guest (its
    /// cgroup is gone), so the oldest are simply evicted rather than tracked to process exit.
    static let maxExecBindings = 256

    public nonisolated let sink: HydrangeaGateEventSink
    private nonisolated let log: HydrangeaGateLog
    /// The head of a scratch box's logical name (``WorkspaceNaming/scratchNamePrefix``).
    private let scratchNamePrefix: String
    private let modeProvider: @Sendable () -> WorkspaceGateMode
    private let lockDebounce: Duration
    private var delegate: (any HydrangeaGateDelegate)?

    private struct Attached {
        var descriptor: HydrangeaGateContainerDescriptor
        let transport: any HydrangeaGateTransport
        var execBindings: [(execID: String, session: SessionID)] = []
        var status: HydrangeaGateStatus = .pending
        var lastPushed: HydrangeaGatePlan?
        var pushTail: Task<Void, Never>?
        var eventsTask: Task<Void, Never>?
        /// Highest kernel ring-drop counter seen on this generation's stream.
        var guestDropped: UInt64 = 0
        /// A5: what the generation's resolver and cgroup-binding records said (empty until the
        /// guest sends any).
        var bindings = HydrangeaGateBindingTable()
    }

    /// Keyed by the guest container id (the engine's name).
    private var containers: [String: Attached] = [:]
    private var sessionInfo: [SessionID: HydrangeaGateSessionInfo] = [:]
    /// A3: each session's credential paths (resolved with its info) and the last environment
    /// reported per container, so an unchanged one is not reported again.
    private var sessionCredentialPaths: [SessionID: [String]] = [:]
    private var reportedEnvironments: [String: HydrangeaGateEnvironmentChange] = [:]
    /// subject id → the session it was bound for (events carry only the subject).
    private var subjects: [UInt64: SessionID] = [:]
    private var lockDebounceTask: Task<Void, Never>?
    /// Containers whose `unavailable` verdict was already logged this run (log once).
    private var loggedUnavailable: Set<String> = []

    /// - Parameters:
    ///   - scratchNamePrefix: the head of the host's scratch-box names, so a container started as a
    ///     session container under a scratch name is gated as its owner's scratch box.
    ///   - mode: read at every push, so a policy change reaches running containers on their next
    ///     lock change or session exec.
    public init(
        scratchNamePrefix: String,
        sink: HydrangeaGateEventSink = HydrangeaGateEventSink(),
        lockDebounce: Duration = HydrangeaGateCoordinator.defaultLockDebounce,
        log: HydrangeaGateLog = .silent,
        mode: @escaping @Sendable () -> WorkspaceGateMode
    ) {
        self.scratchNamePrefix = scratchNamePrefix
        self.sink = sink
        self.lockDebounce = lockDebounce
        self.log = log
        self.modeProvider = mode
    }

    /// A coordinator over a host's naming and live policy: the scratch prefix from `naming`, the
    /// mode from `policy().gate.mode` at every push, the debounce from the policy at construction.
    public init(
        naming: WorkspaceNaming, policy: @escaping @Sendable () -> WorkspacePolicy,
        sink: HydrangeaGateEventSink = HydrangeaGateEventSink(), log: HydrangeaGateLog = .silent
    ) {
        self.init(
            scratchNamePrefix: naming.scratchNamePrefix, sink: sink,
            lockDebounce: policy().gate.lockDebounce, log: log, mode: { policy().gate.mode })
    }

    private var eventConsumerClaimed = false

    /// The sink's stream has exactly one consumer; true for the first caller only.
    public func claimEventConsumer() -> Bool {
        defer { eventConsumerClaimed = true }
        return !eventConsumerClaimed
    }

    /// Install the host's state. Containers that started before it get their first real push.
    public func install(_ delegate: any HydrangeaGateDelegate) {
        self.delegate = delegate
        for name in containers.keys { _ = enqueuePush(name) }
    }

    // MARK: Lifecycle hooks

    /// A container VM is running (idempotent: a container manager calls this on every start, which
    /// may be every turn). A new transport generation for a known name replaces the old one.
    public func containerRunning(
        _ descriptor: HydrangeaGateContainerDescriptor, transport: any HydrangeaGateTransport
    ) async {
        let name = descriptor.containerID
        if let existing = containers[name] {
            if existing.transport.generationID == transport.generationID {
                containers[name]?.descriptor = descriptor
                return
            }
            detach(name)
        }
        var descriptor = descriptor
        if case .session = descriptor.kind, let delegate,
            let short = HydrangeaGateContainerDescriptor.scratchOwnerShort(
                logicalName: descriptor.logicalName, scratchPrefix: scratchNamePrefix),
            let owner = await delegate.scratchOwner(short: short)
        {
            descriptor = HydrangeaGateContainerDescriptor(
                containerID: descriptor.containerID, logicalName: descriptor.logicalName,
                kind: .scratch(owner: owner), writableMounts: descriptor.writableMounts)
        }
        // Re-check after the suspension: a concurrent call may have attached this generation.
        if let current = containers[name], current.transport.generationID == transport.generationID {
            return
        }
        if containers[name] != nil { detach(name) }
        containers[name] = Attached(descriptor: descriptor, transport: transport)
        if case .scratch(let owner) = descriptor.kind { await learn(owner) }
        // On the turn's start path: bounded like an exec push; the push itself runs to completion.
        let push = enqueuePush(name)
        _ = await Self.withTimeout(Self.execPushBudget) { await push.value }
    }

    /// The container's VM stopped: cancel its stream and forget its bindings.
    public func containerStopped(_ name: String) {
        detach(name)
    }

    /// A session exec is about to start in `name`: bind its cgroup to the session's subject and
    /// wait (bounded) for the guest to have it, so nothing the exec runs goes unattributed. An
    /// unattributed tail is the worst case of a timeout — never a blocked exec.
    public func willStartExec(container name: String, execID: String, session: SessionID) async {
        guard var c = containers[name], !c.status.isUnavailable else { return }
        guard case .session = c.descriptor.kind else { return }
        c.execBindings.append((execID, session))
        if c.execBindings.count > Self.maxExecBindings {
            c.execBindings.removeFirst(c.execBindings.count - Self.maxExecBindings)
        }
        containers[name] = c
        await learn(session)
        guard modeProvider() != .off else { return }
        let push = enqueuePush(name, refresh: false)
        _ = await Self.withTimeout(Self.execPushBudget) { await push.value }
    }

    /// The lock table changed (any grant, queue, or release). Re-push every container once the
    /// burst settles.
    public func lockStateChanged() {
        lockDebounceTask?.cancel()
        let delay = lockDebounce
        lockDebounceTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self.repushAll()
        }
    }

    /// Re-push every container now (the debounce target; also used after a mode change).
    public func repushAll() async {
        let pushes = containers.keys.map { enqueuePush($0) }
        for p in pushes { await p.value }
    }

    // MARK: Diagnostics

    /// The `gate:` diagnostic for a guest container id (nil when not attached).
    public func status(container name: String) -> HydrangeaGateStatus? { containers[name]?.status }

    /// The `gate:` diagnostic keyed by logical container name.
    public func statusByLogicalName() -> [String: HydrangeaGateStatus] {
        Dictionary(
            containers.values.map { ($0.descriptor.logicalName, $0.status) },
            uniquingKeysWith: { a, _ in a })
    }

    /// The last plan pushed to `name` (tests, diagnostics).
    public func lastPushedPlan(container name: String) -> HydrangeaGatePlan? {
        containers[name]?.lastPushed
    }

    /// Total kernel ring drops reported by `name`'s current generation.
    public func guestDroppedEvents(container name: String) -> UInt64 {
        containers[name]?.guestDropped ?? 0
    }

    // MARK: Internals

    private func detach(_ name: String) {
        guard let c = containers.removeValue(forKey: name) else { return }
        c.eventsTask?.cancel()
        c.pushTail?.cancel()
    }

    /// Resolve what the gate needs about `session` (cached; `refresh` re-reads it).
    private func learn(_ session: SessionID, refresh: Bool = false) async {
        guard refresh || sessionInfo[session] == nil, let delegate else { return }
        guard let info = await delegate.session(session) else { return }
        sessionInfo[session] = info
        sessionCredentialPaths[session] = await delegate.credentialPaths(for: session)
        subjects[HydrangeaGateSubject.id(for: info.lockIdentity)] = info.lockIdentity
    }

    /// Chain a push for `name` behind any in-flight one, so pushes to one VM never interleave. Each
    /// link projects the state current when it runs, so a burst converges on the latest table.
    /// `refresh` re-resolves every member session first (start, lock change, delegate install);
    /// an exec push only learns its own new session.
    @discardableResult
    private func enqueuePush(_ name: String, refresh: Bool = true) -> Task<Void, Never> {
        guard containers[name] != nil else { return Task {} }
        let prev = containers[name]?.pushTail
        let task = Task {
            await prev?.value
            await self.push(name, refresh: refresh)
        }
        containers[name]?.pushTail = task
        return task
    }

    private func push(_ name: String, refresh: Bool) async {
        guard let c = containers[name], !c.status.isUnavailable else { return }
        let generation = c.transport.generationID
        let mode = modeProvider()
        // Before the host installs its delegate nothing is known; an `off` push still lands so the
        // kill switch works regardless.
        guard delegate != nil || mode == .off else { return }
        var holds: [HydrangeaGateLockHold] = []
        if mode != .off, let delegate {
            holds = await delegate.lockState()
            // Re-resolve members on a full push: a session's lock identity moves with the
            // multi-agent run it works for (a worker writes under its supervisor only while the
            // run is active).
            if refresh {
                var members = Set(c.execBindings.map(\.session))
                if case .scratch(let owner) = c.descriptor.kind { members.insert(owner) }
                for sid in members { await learn(sid, refresh: true) }
            }
        }
        guard let current = containers[name], current.transport.generationID == generation else {
            return
        }
        var sharedRoots: [String] = []
        if mode != .off, let delegate, case .session = current.descriptor.kind {
            sharedRoots = await delegate.sharedRoots(of: current.descriptor)
        }
        var memberIDs = current.execBindings.map(\.session)
        if case .scratch(let owner) = current.descriptor.kind { memberIDs.append(owner) }
        let credentialPaths = mode == .off ? [] : memberIDs.flatMap { sessionCredentialPaths[$0] ?? [] }
        let plan = HydrangeaGateProjection.plan(
            container: current.descriptor, execBindings: current.execBindings,
            members: sessionInfo, holds: holds, mode: mode, sharedRoots: sharedRoots,
            credentialPaths: credentialPaths)
        if plan == current.lastPushed { return }

        let status: HydrangeaGateStatus
        var pushed: HydrangeaGatePlan?
        do {
            let result = try await current.transport.apply(plan)
            if result.supported {
                status = mode == .off ? .disabled : .active(mode: result.mode, subjects: result.registeredSubjects)
                pushed = plan
            } else {
                status = .unavailable("kernel has no hydrangeaos_gate")
            }
        } catch {
            let text = String(describing: error)
            status = text.lowercased().contains("unimplemented")
                ? .unavailable("vminit lacks the gate RPCs")
                : .failing(text)
        }
        guard containers[name]?.transport.generationID == generation else { return }
        containers[name]?.status = status
        if let pushed { containers[name]?.lastPushed = pushed }
        if let delegate {
            var activeMode: String?
            if case .active(let m, _) = status { activeMode = m }
            var isScratch = false
            if case .scratch = current.descriptor.kind { isScratch = true }
            let change = HydrangeaGateEnvironmentChange(
                logicalName: current.descriptor.logicalName, status: status, mode: activeMode,
                isScratch: isScratch, roots: pushed?.roots ?? [],
                droppedRoots: pushed?.droppedRoots ?? [],
                credentialRules: pushed?.rules.filter { $0.read && !$0.write }.count ?? 0,
                members: memberIDs.reduce(into: []) { members, sid in
                    if let info = sessionInfo[sid], !members.contains(info) { members.append(info) }
                })
            // The subject count in `.active` moves with every exec; only what changes coverage,
            // roots or members is worth an `environment` event.
            if Self.environmentDiffers(change, reportedEnvironments[name]) {
                reportedEnvironments[name] = change
                await delegate.environmentChanged(change)
            }
        }
        let logical = current.descriptor.logicalName
        switch status {
        case .unavailable(let why):
            if loggedUnavailable.insert(logical).inserted {
                log.notice("GATETRACE \(logical): gate: unavailable — \(why); running ungated")
            }
        case .failing(let why):
            log.error("GATETRACE \(logical): policy push failed: \(why)")
        case .active(let m, let n):
            log.info(
                "GATETRACE \(logical): pushed mode=\(m) rules=\(plan.rules.count) roots=\(plan.roots.count) bindings=\(plan.bindings.count) subjects=\(n)"
            )
            startEventsIfNeeded(name)
        case .pending, .disabled:
            break
        }
    }

    private func startEventsIfNeeded(_ name: String) {
        guard let c = containers[name], c.eventsTask == nil else { return }
        let transport = c.transport
        let generation = transport.generationID
        let logical = c.descriptor.logicalName
        let sink = self.sink
        let log = self.log
        // Strong captures throughout: the coordinator lives as long as its host, and the stream task
        // ends with its VM (or on `detach`'s cancel).
        containers[name]?.eventsTask = Task {
            do {
                try await transport.records { records in
                    for record in records {
                        if case .events(let raw) = record {
                            await self.deliver(
                                raw, container: name, logical: logical, generation: generation,
                                sink: sink)
                        } else {
                            await self.ingest(record, container: name, generation: generation)
                        }
                    }
                }
                log.info("GATETRACE \(logical): event stream ended")
            } catch {
                if !Task.isCancelled {
                    log.error("GATETRACE \(logical): event stream failed: \(String(describing: error))")
                }
            }
            self.eventsEnded(name, generation: generation)
        }
    }

    private func eventsEnded(_ name: String, generation: String) {
        guard containers[name]?.transport.generationID == generation else { return }
        containers[name]?.eventsTask = nil
    }

    /// A resolver answer or cgroup binding from `name`'s stream, into its table (A5). A record of
    /// a replaced generation is dropped.
    private func ingest(_ record: HydrangeaGateStreamRecord, container name: String, generation: String) {
        guard containers[name]?.transport.generationID == generation else { return }
        containers[name]?.bindings.ingest(record, at: Date())
    }

    /// The binding table of `name`'s current generation (tests, diagnostics).
    public func bindingTable(container name: String) -> HydrangeaGateBindingTable? {
        containers[name]?.bindings
    }

    private func deliver(
        _ raw: [HydrangeaGateRawEvent], container name: String, logical: String,
        generation: String, sink: HydrangeaGateEventSink
    ) {
        let now = Date()
        if let maxDropped = raw.map(\.dropped).max(),
            containers[name]?.transport.generationID == generation,
            maxDropped > containers[name]?.guestDropped ?? 0
        {
            containers[name]?.guestDropped = maxDropped
        }
        let attached = containers[name]?.transport.generationID == generation
        sink.yield(raw.map {
            let event = HydrangeaGateEvent(
                raw: $0, containerID: logical, session: subjects[$0.subjectID], at: now,
                generationID: generation)
            // A5: name a connect from the answers that preceded it on this stream.
            guard attached, let named = containers[name]?.bindings.observe(event, at: now) else {
                return event
            }
            return event.resolved(named)
        })
    }

    /// Whether `change` differs from what was last reported in a way the trace records.
    static func environmentDiffers(
        _ change: HydrangeaGateEnvironmentChange, _ last: HydrangeaGateEnvironmentChange?
    ) -> Bool {
        guard let last else { return true }
        func kind(_ status: HydrangeaGateStatus) -> String {
            if case .active = status { return "active" }
            return status.description
        }
        return kind(change.status) != kind(last.status) || change.mode != last.mode
            || change.roots != last.roots || change.droppedRoots != last.droppedRoots
            || change.credentialRules != last.credentialRules
            || Set(change.members.map(\.sessionID)) != Set(last.members.map(\.sessionID))
    }

    /// `operation`'s value, or nil once `seconds` pass (the operation keeps running).
    static func withTimeout<T: Sendable>(
        _ seconds: TimeInterval, _ operation: @escaping @Sendable () async -> T
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}

/// The coordinator is the exec gate a container engine binds session execs through and reports
/// stops to.
extension HydrangeaGateCoordinator: WorkspaceExecGate {}

extension HydrangeaGateContainerDescriptor {
    /// A started container as the gate sees it: a session container under `physicalName`, watched
    /// on the spec's writable mounts. The coordinator reclassifies a scratch box by its name.
    public static func started(_ spec: ContainerSpec, physicalName: String) -> Self {
        .init(
            containerID: physicalName, logicalName: spec.name, kind: .session,
            writableMounts: spec.mounts.filter { !$0.readOnly }.map(\.container))
    }
}

/// The kernel gate's attach on start over an engine's own gate transport (C1 plan §5.3): every
/// successful start hands the container's current VM generation to `coordinator`, which pushes its
/// policy and subscribes to its events. An engine without a gate (``ContainerWorkspaceEngine/gateTransport(name:)``
/// returns nil) attaches nothing, so its containers run ungated.
public struct HydrangeaGateEngineAttachment: ContainerGateAttachment {
    public let coordinator: HydrangeaGateCoordinator
    public let engine: any ContainerWorkspaceEngine

    public init(coordinator: HydrangeaGateCoordinator, engine: any ContainerWorkspaceEngine) {
        self.coordinator = coordinator
        self.engine = engine
    }

    public func containerStarted(_ spec: ContainerSpec, physicalName: String) async {
        guard let transport = await engine.gateTransport(name: physicalName) else { return }
        await coordinator.containerRunning(
            .started(spec, physicalName: physicalName), transport: transport)
    }
}
