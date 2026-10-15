import Foundation
import HydrangeaProtocol
import HydrangeaCore

// os.Logger on Darwin; the stderr shim (PortableLogging.swift) elsewhere.
#if canImport(os)
import os
#endif

/// Gate tracing: policy pushes, availability verdicts and stream lifecycle. Prefixed `GATETRACE`
/// for grep, like the lock manager's `LOCKTRACE`.
let gateLog = Logger(subsystem: "com.nucleic", category: "gate")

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

/// The two gate RPCs of one container VM generation. Darwin: `LinuxContainerGateTransport` over
/// the vendored `LinuxContainer.setGatePolicy` / `gateEvents`; tests: a fake.
public protocol HydrangeaGateTransport: Sendable {
    /// Identity of the VM generation this transport talks to. A new identity for the same
    /// container name means the VM was replaced: its policy and stream start over.
    var generationID: String { get }
    func apply(_ plan: HydrangeaGatePlan) async throws -> HydrangeaGateApplyResult
    /// Stream event batches until the guest ends the stream or the task is cancelled.
    func events(onBatch: @Sendable @escaping ([HydrangeaGateRawEvent]) async -> Void) async throws
}

/// Per-container gate availability, the container's `gate:` diagnostic.
public enum HydrangeaGateStatus: Sendable, Hashable, CustomStringConvertible {
    /// Attached, first policy push not answered yet.
    case pending
    /// Policy applied; the guest reports `mode` with `subjects` registered cgroups.
    case active(mode: String, subjects: Int)
    /// The guest can't gate: a stock kernel (`supported == false`) or a vminit without the gate
    /// RPCs (`-nucleic5`). Logged once; the container runs ungated.
    case unavailable(String)
    /// The kill switch is set (`kernelGateMode = off`).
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

/// Where the coordinator gets the host's state. Installed by `AppStore.activateHydrangeaGate()`;
/// until then every push is skipped (nothing is known to project).
public struct HydrangeaGateProviders: Sendable {
    /// The whole lock table (held + fenced) across every domain.
    public let lockState: @Sendable () async -> [HydrangeaGateLockHold]
    /// What the gate needs about a session, or nil when it is unknown here.
    public let session: @Sendable (SessionID) async -> HydrangeaGateSessionInfo?
    /// The session whose lowercased short id names a scratch box.
    public let scratchOwner: @Sendable (String) async -> SessionID?
    /// Paths whose reads are credential reads for a session (C3 A3), reported by the kernel as
    /// report-only rules. Empty by default: nothing is reported.
    public let credentialPaths: @Sendable (SessionID) async -> [String]
    /// The writable shared mounts of a session container to report ordinary writes under (C3
    /// A3). Empty by default, so a plan's roots stay the members' worktrees and git dirs.
    public let sharedRoots: @Sendable (HydrangeaGateContainerDescriptor) async -> [String]
    /// A container's gate status or projected roots changed (C3 A3): the trace's `environment`
    /// observation. Not called for an unchanged plan.
    public let environmentChanged: @Sendable (HydrangeaGateEnvironmentChange) async -> Void

    public init(
        lockState: @escaping @Sendable () async -> [HydrangeaGateLockHold],
        session: @escaping @Sendable (SessionID) async -> HydrangeaGateSessionInfo?,
        scratchOwner: @escaping @Sendable (String) async -> SessionID?,
        credentialPaths: @escaping @Sendable (SessionID) async -> [String] = { _ in [] },
        sharedRoots: @escaping @Sendable (HydrangeaGateContainerDescriptor) async -> [String] = { _ in [] },
        environmentChanged: @escaping @Sendable (HydrangeaGateEnvironmentChange) async -> Void = { _ in }
    ) {
        self.lockState = lockState
        self.session = session
        self.scratchOwner = scratchOwner
        self.credentialPaths = credentialPaths
        self.sharedRoots = sharedRoots
        self.environmentChanged = environmentChanged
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

/// Owns the kernel gate for every container VM this app runs (docs/HYDRANGEAOS_KERNEL_GATE.md
/// G3): projects the lock table into each VM's policy, pushes it on container start, before every
/// session exec (so the exec's cgroup is bound before its process runs), and — debounced — on
/// every lock change; and relays each VM's event stream to the app through a bounded sink.
///
/// Fail-open throughout: a VM that can't gate (stock kernel / `-nucleic5` vminit) is marked
/// `unavailable` once and left alone; a push that times out never holds an exec back for more
/// than ``execPushBudget``.
public actor HydrangeaGateCoordinator {
    /// The app's one coordinator (`ContainerEngine` / `ContainerManager` / `AppStore` all reach it
    /// here, the `ContainerSpawnPhaseHooks.shared` pattern). Tests build their own.
    public static let shared = HydrangeaGateCoordinator()

    /// The longest an exec waits for its binding to reach the guest before starting anyway.
    static let execPushBudget: TimeInterval = 1.5
    /// Lock-change bursts (a multi-file grant, a release cascade) coalesce into one re-push.
    public static let defaultLockDebounce: Duration = .milliseconds(50)
    /// Exec bindings remembered per container. An exited exec's binding is inert in the guest (its
    /// cgroup is gone), so the oldest are simply evicted rather than tracked to process exit.
    static let maxExecBindings = 256

    public nonisolated let sink: HydrangeaGateEventSink
    private let modeProvider: @Sendable () -> HydrangeaGateMode
    private let lockDebounce: Duration
    private var providers: HydrangeaGateProviders?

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

    public init(
        sink: HydrangeaGateEventSink = HydrangeaGateEventSink(),
        lockDebounce: Duration = HydrangeaGateCoordinator.defaultLockDebounce,
        mode: @escaping @Sendable () -> HydrangeaGateMode = { ContainerServiceSettings.kernelGateMode }
    ) {
        self.sink = sink
        self.lockDebounce = lockDebounce
        self.modeProvider = mode
    }

    private var eventConsumerClaimed = false

    /// The sink's stream has exactly one consumer; true for the first caller only.
    public func claimEventConsumer() -> Bool {
        defer { eventConsumerClaimed = true }
        return !eventConsumerClaimed
    }

    public func install(_ providers: HydrangeaGateProviders) {
        self.providers = providers
        // Containers that started before the app wired its providers get their first real push.
        for name in containers.keys { _ = enqueuePush(name) }
    }

    // MARK: Lifecycle hooks

    /// A container VM is running (idempotent: `ContainerManager.ensureRunning` calls this every
    /// turn). A new transport generation for a known name replaces the old one.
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
        if case .session = descriptor.kind, let providers,
            let short = HydrangeaGateContainerDescriptor.scratchOwnerShort(
                logicalName: descriptor.logicalName,
                scratchPrefix: ContainerManager.agentContainerNamePrefix),
            let owner = await providers.scratchOwner(short)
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
        guard refresh || sessionInfo[session] == nil, let providers else { return }
        guard let info = await providers.session(session) else { return }
        sessionInfo[session] = info
        sessionCredentialPaths[session] = await providers.credentialPaths(session)
        subjects[HydrangeaGateSubject.id(for: info.lockIdentity)] = info.lockIdentity
    }

    /// Chain a push for `name` behind any in-flight one, so pushes to one VM never interleave. Each
    /// link projects the state current when it runs, so a burst converges on the latest table.
    /// `refresh` re-resolves every member session first (start, lock change, provider install);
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
        // Before the app installs its providers nothing is known; an `off` push still lands so the
        // kill switch works regardless.
        guard providers != nil || mode == .off else { return }
        var holds: [HydrangeaGateLockHold] = []
        if mode != .off, let providers {
            holds = await providers.lockState()
            // Re-resolve members on a full push: a session's lock identity moves with Orchestra
            // (a worker writes under its supervisor only while the run is active).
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
        if mode != .off, let providers, case .session = current.descriptor.kind {
            sharedRoots = await providers.sharedRoots(current.descriptor)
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
        if let providers {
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
                await providers.environmentChanged(change)
            }
        }
        switch status {
        case .unavailable(let why):
            if loggedUnavailable.insert(current.descriptor.logicalName).inserted {
                gateLog.notice(
                    "GATETRACE \(current.descriptor.logicalName, privacy: .public): gate: unavailable — \(why, privacy: .public); running ungated"
                )
            }
        case .failing(let why):
            gateLog.error(
                "GATETRACE \(current.descriptor.logicalName, privacy: .public): policy push failed: \(why, privacy: .public)"
            )
        case .active(let m, let n):
            gateLog.info(
                "GATETRACE \(current.descriptor.logicalName, privacy: .public): pushed mode=\(m, privacy: .public) rules=\(plan.rules.count) roots=\(plan.roots.count) bindings=\(plan.bindings.count) subjects=\(n)"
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
        // Strong captures throughout: the coordinator is app-lifetime, and the stream task ends with
        // its VM (or on `detach`'s cancel).
        containers[name]?.eventsTask = Task {
            do {
                try await transport.events { raw in
                    await self.deliver(raw, container: name, logical: logical, generation: generation, sink: sink)
                }
                gateLog.info("GATETRACE \(logical, privacy: .public): event stream ended")
            } catch {
                if !Task.isCancelled {
                    gateLog.error(
                        "GATETRACE \(logical, privacy: .public): event stream failed: \(String(describing: error), privacy: .public)"
                    )
                }
            }
            self.eventsEnded(name, generation: generation)
        }
    }

    private func eventsEnded(_ name: String, generation: String) {
        guard containers[name]?.transport.generationID == generation else { return }
        containers[name]?.eventsTask = nil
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
        sink.yield(raw.map {
            HydrangeaGateEvent(
                raw: $0, containerID: logical, session: subjects[$0.subjectID], at: now,
                generationID: generation)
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
