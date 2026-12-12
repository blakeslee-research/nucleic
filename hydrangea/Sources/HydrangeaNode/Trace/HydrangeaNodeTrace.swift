import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTrace

/// The node's trace (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.7, §3.8): one ordered, bounded
/// ingest queue of observations, the correlator that places them on each session's step clock, the
/// producer that journals and seals them onto the session's `trace` chain, and the legacy import.
///
/// **Ingest.** ``ingest(_:)`` is a nonisolated `yield`, modelled on the gate's event sink: it never
/// waits on the node, so a main-actor caller can feed it from any event path. The queue holds
/// ``Configuration/ingestCapacity`` batches; a batch past that is dropped and counted, and the next
/// batch processed records `gap(reason: ingestOverflow)` in every open session.
///
/// **Sessions.** The node traces only sessions it owns: a session is opened on its first
/// observation, under the owner generation ``Dependencies/resolveSession`` reports, and observations
/// for a session it cannot resolve are counted and dropped. Contexts are re-read every
/// ``Configuration/contextRefreshInterval``: a raised generation re-opens the session (the
/// producer's takeover path, with its `ownerChange` gap), and a session no longer owned is closed.
/// The producer's fence reads the same contexts.
///
/// **Correlation.** Agent signals advance the session's step clock (A4 step marks when the runtime
/// emits them, tool-call boundaries otherwise); shell and kernel events are placed against it,
/// shell processes by lineage. File writes are classified against the session's layout (the
/// worktree, plus whatever roots the latest `environment` observation reported). Kernel records are
/// deduplicated by their source identity, a jump in a record's cumulative `dropped` counter becomes
/// a `kernelRing` gap in every member session of the container, and a record from a shared subject
/// marks a `sharedSubject` gap in the other members whose step it would have charged.
///
/// **Queries.** `query`, `steps`, `stepSlice`, `stepSummary`, `coverage`, `overview` and
/// `liveEvents` (HydrangeaNodeTraceQuery.swift) read the sealed chain, cached, plus the open tail:
/// this host's own, or for a session it follows as a standby the owner's, streamed on the lane
/// (``laneTail(sessionID:)`` on the owner, ``receiveFollowedTail(_:projectUUID:)`` here).
///
/// **Resolver answers and bindings (G1).** A `resolver` observation lands in a per-container,
/// per-VM-generation ``HydrangeaTraceResolverJoin``; a later kernel connect to an answered address
/// names its host (`exactAnswer`, `ambiguous` or `stale`) by stream order, and an answer no connect
/// used within 30 s is recorded by the timer as a `nameResolution` in the sessions that had an open
/// step in the container when it arrived. A `binding` observation stamps the exec onto the subject
/// of the cgroup's later events. Neither is recorded as an event of its own.
public actor HydrangeaNodeTrace {
    public struct Configuration: Sendable {
        /// Off: ingest is a no-op and nothing is produced or imported. Replication of other hosts'
        /// trace chains does not depend on it.
        public var enabled: Bool
        public var durabilityStoreRoot: URL
        public var limits: HydrangeaTraceProducer.Limits
        public var ingestCapacity: Int
        public var tickInterval: Duration
        public var contextRefreshInterval: TimeInterval
        public var importRetryInterval: TimeInterval

        public init(
            enabled: Bool, durabilityStoreRoot: URL,
            limits: HydrangeaTraceProducer.Limits = .init(), ingestCapacity: Int = 1_024,
            tickInterval: Duration = .seconds(1), contextRefreshInterval: TimeInterval = 10,
            importRetryInterval: TimeInterval = 600
        ) {
            self.enabled = enabled
            self.durabilityStoreRoot = durabilityStoreRoot
            self.limits = limits
            self.ingestCapacity = max(1, ingestCapacity)
            self.tickInterval = tickInterval
            self.contextRefreshInterval = contextRefreshInterval
            self.importRetryInterval = importRetryInterval
        }
    }

    /// What the node knows about a session it may trace.
    public struct SessionContext: Sendable, Equatable {
        public var sessionID: SessionID
        public var projectUUID: UUID
        /// The session fence's generation on this host.
        public var generation: UInt64
        public var worktree: String?
        public var gitDir: String?

        public init(
            sessionID: SessionID, projectUUID: UUID, generation: UInt64, worktree: String? = nil,
            gitDir: String? = nil
        ) {
            self.sessionID = sessionID
            self.projectUUID = projectUUID
            self.generation = generation
            self.worktree = worktree
            self.gitDir = gitDir
        }
    }

    public struct Dependencies: Sendable {
        /// The session's context if this host owns it, else nil.
        public var resolveSession: @Sendable (SessionID) async -> SessionContext?
        /// The project-key provider, once the durability runtime holds custody.
        public var resolveKeys: @Sendable () async -> HydrangeaShardStore.KeyProvider?
        public var ownerDeviceID: @Sendable () -> String?
        public var legacySource: (any HydrangeaTraceLegacyShellSource)?
        /// A head this host produced: announce it to peers.
        public var onHeadAdvanced: @Sendable (HydrangeaHead) async -> Void
        public var nowMs: @Sendable () -> UInt64
        public var sleep: @Sendable (Duration) async throws -> Void

        public init(
            resolveSession: @escaping @Sendable (SessionID) async -> SessionContext?,
            resolveKeys: @escaping @Sendable () async -> HydrangeaShardStore.KeyProvider? = { nil },
            ownerDeviceID: @escaping @Sendable () -> String?,
            legacySource: (any HydrangeaTraceLegacyShellSource)? = nil,
            onHeadAdvanced: @escaping @Sendable (HydrangeaHead) async -> Void = { _ in },
            nowMs: @escaping @Sendable () -> UInt64 = {
                UInt64((Date().timeIntervalSince1970 * 1_000).rounded(.down))
            },
            sleep: @escaping @Sendable (Duration) async throws -> Void = {
                try await Task.sleep(for: $0)
            }
        ) {
            self.resolveSession = resolveSession
            self.resolveKeys = resolveKeys
            self.ownerDeviceID = ownerDeviceID
            self.legacySource = legacySource
            self.onHeadAdvanced = onHeadAdvanced
            self.nowMs = nowMs
            self.sleep = sleep
        }
    }

    public struct Diagnostics: Sendable, Equatable {
        public var processedBatches = 0
        public var droppedBatches: UInt64 = 0
        /// Observations for a session this host does not own (or cannot open yet).
        public var unattributedObservations = 0
        public var duplicateKernelRecords = 0
        /// Observations accepted but not recorded (a kernel `mount`, or a gate added later).
        public var ignoredObservations = 0
        /// Resolver answers taken into the join, and bindings into the cgroup table (G1).
        public var resolverAnswers = 0
        public var bindingsRecorded = 0
        /// `nameResolution` events produced for answers no connect used.
        public var nameResolutions = 0
        public var lastError: String?
        public var lastImport: HydrangeaTraceImportSummary?
    }

    public nonisolated let configuration: Configuration
    public nonisolated let store: HydrangeaTraceStore
    public nonisolated let keyring: HydrangeaTraceKeyring
    nonisolated let dependencies: Dependencies
    private nonisolated let stream: AsyncStream<[HydrangeaTraceObservation]>
    private nonisolated let continuation: AsyncStream<[HydrangeaTraceObservation]>.Continuation
    private nonisolated let gate = IngestGate()
    /// Told, without awaiting, of each session that recorded events: the lane service's tap, so
    /// a standby's trace tail goes out within its 50 ms window (B5 lane tail).
    nonisolated let recordedHook = HydrangeaTraceRecordedHook()
    /// The query surface's read path (``query(_:)`` and friends): the sealed chain, cached.
    nonisolated let reader: HydrangeaTraceChainReader
    /// Live subscribers (``liveEvents(sessionID:)``), by session.
    var subscribers: [SessionID: [UUID: AsyncStream<[HydrangeaTraceEvent]>.Continuation]] = [:]
    /// Heads a committed move carried, until the session opens on top of them (N6).
    var adoptedHeads: [SessionID: HydrangeaHead] = [:]
    /// Open tails of sessions this host follows as a standby (B5 lane tail).
    var followedTails = HydrangeaTraceFollowedTails()

    private(set) var producer: HydrangeaTraceProducer?
    private var correlator = HydrangeaTraceCorrelator()
    private var contexts: [SessionID: SessionContext] = [:]
    /// Sessions whose open was refused as superseded, by the generation it was refused at.
    private var refused: [SessionID: UInt64] = [:]
    private var decoders: [SessionID: HydrangeaTraceShellDecoder] = [:]
    /// Per session and environment: roots and host services from its latest `environment`
    /// observation. Keyed by both because a session can attach a container and a host shell, and
    /// the host shell's observation must not replace the container's writable mounts.
    private var reportedLayouts: [ReportedLayoutKey: HydrangeaTraceEnvironment] = [:]
    private struct ReportedLayoutKey: Hashable {
        let sessionID: SessionID
        let environment: String
    }
    /// Per environment id: its latest coverage.
    private var coverage: [String: HydrangeaTraceCoverage] = [:]
    /// Per session, the targets stated for this turn's tool calls (newest last, bounded): what the
    /// step start with the same call id is stamped with.
    private var toolTargets: [SessionID: [(callID: String, target: HydrangeaTraceEnvironmentRef)]] = [:]
    private static let maxToolTargets = 64
    /// Per environment id: the backend CLI's init-namespace tgid of each session running in it. A
    /// shared container serves several sessions, each with its own CLI, so a bare per-container
    /// pid would let the last session's CLI replace the others'. A session's entry is replaced by
    /// its next run's report and dropped when the run finishes (the pid may be reused after).
    private var agentPids: [String: [SessionID: UInt32]] = [:]
    /// Kernel record identities recently recorded, per container, bounded.
    private var recentKernel: [String: KernelRecent] = [:]
    /// Per container and VM generation: the highest cumulative `dropped` seen.
    private var kernelDropped: [String: UInt64] = [:]
    /// Per container: the sessions its records have mapped to.
    private var containerSessions: [String: Set<SessionID>] = [:]
    /// G1. Per container and VM generation (``tableKey(_:_:)``): the resolver join, and the exec each
    /// bound cgroup belongs to. Only the container's latest generation is kept.
    private var resolverJoins: [String: HydrangeaTraceResolverJoin] = [:]
    private var bindingTables: [String: BindingTable] = [:]
    private var tableGenerations: [String: String] = [:]
    /// Per container: the sessions that reported attaching it, for placing resolver answers before
    /// any kernel record has mapped a session to it.
    private var environmentMembers: [String: Set<SessionID>] = [:]
    static let maxBindings = 4_096

    /// The cgroups a VM generation has registered, and the exec each belongs to ("" = the whole
    /// container). Bounded: past ``maxBindings`` the oldest registration goes.
    struct BindingTable {
        var execs: [UInt64: (execID: String, order: UInt64)] = [:]
        var counter: UInt64 = 0

        mutating func bind(cgroupID: UInt64, execID: String) {
            if execs[cgroupID] == nil, execs.count >= HydrangeaNodeTrace.maxBindings,
                let oldest = execs.min(by: { $0.value.order < $1.value.order })?.key
            {
                execs[oldest] = nil
            }
            counter += 1
            execs[cgroupID] = (execID, counter)
        }
    }
    private var lastContextRefreshMs: UInt64 = 0
    private var lastImportMs: UInt64?
    private var importNeedsRetry = true
    private var importRunning = false
    private var recoveredJournals = false
    public private(set) var diagnostics = Diagnostics()

    public init(
        configuration: Configuration, store: HydrangeaTraceStore, keyring: HydrangeaTraceKeyring,
        dependencies: Dependencies
    ) {
        self.configuration = configuration
        self.store = store
        self.keyring = keyring
        self.dependencies = dependencies
        reader = HydrangeaTraceChainReader(store: store, keyProvider: keyring.keyProvider)
        (stream, continuation) = AsyncStream.makeStream(
            of: [HydrangeaTraceObservation].self,
            bufferingPolicy: .bufferingOldest(configuration.ingestCapacity))
    }

    // MARK: Ingest

    /// Queues `batch`, in order, without waiting. A no-op while the trace is disabled.
    public nonisolated func ingest(_ batch: [HydrangeaTraceObservation]) {
        guard configuration.enabled, !batch.isEmpty else { return }
        startIfNeeded()
        if case .dropped = continuation.yield(batch) { gate.noteDropped() }
    }

    /// Starts the drain and the timer (journal syncs, idle seals, context refresh, the import).
    /// Idempotent; a no-op while disabled.
    public nonisolated func startIfNeeded() {
        guard configuration.enabled, gate.claimStart() else { return }
        let stream = self.stream
        Task { [weak self] in
            for await batch in stream {
                guard let self else { return }
                await self.process(batch)
            }
        }
        Task { [weak self] in
            while let interval = self?.configuration.tickInterval {
                do { try await self?.dependencies.sleep(interval) } catch { return }
                guard let self else { return }
                await self.tick()
            }
        }
    }

    // MARK: Reads

    /// The session's unsealed events, for a live tail.
    public func tail(sessionID: SessionID) async -> HydrangeaTraceTail? {
        await producer?.tail(sessionID: sessionID)
    }

    /// The tail a session's lane streams to its standby (B5 lane tail): nil unless this host is
    /// producing the session now. A superseded producer's tail stays local (§3.5).
    public func laneTail(sessionID: SessionID) async -> HydrangeaTraceTail? {
        guard let producer, await !producer.isSuperseded(sessionID: sessionID) else { return nil }
        return await producer.tail(sessionID: sessionID)
    }

    /// A tail frame from the owner of a session this host follows as its standby: joined to the
    /// sealed chain by the N5 reads (``HydrangeaTraceFollowedTails``). New events reach this
    /// host's `liveEvents` subscribers too.
    public func receiveFollowedTail(_ tail: HydrangeaTraceTail, projectUUID: UUID) {
        let fresh = followedTails.ingest(tail, projectUUID: projectUUID)
        publish(fresh, sessionID: tail.sessionID)
    }

    /// Every event the session's chain holds here plus its unsealed tail, oldest first.
    public func storedEvents(sessionID: SessionID) async throws -> [HydrangeaTraceEvent] {
        guard let projectUUID = await projectHolding(sessionID) else { return [] }
        guard let producer = await currentProducer() else { return [] }
        let sealed = try await producer.sealedEvents(
            sessionID: sessionID, project: HydrangeaManifest.ProjectRef(uuid: projectUUID))
        return sealed + (await producer.pending(sessionID: sessionID))
    }

    /// Whether the session's legacy rows are imported and verified: a reader may then read the
    /// trace alone; otherwise it falls back to the host's legacy table (§3.8 dual-read).
    public func legacyImportComplete(sessionID: SessionID) async -> Bool {
        let markers = HydrangeaTraceImportMarkerStore(
            durabilityStoreRoot: configuration.durabilityStoreRoot)
        return (try? await markers.read())?.sessions[sessionID.rawValue]?.complete ?? false
    }

    /// Seals the session's pending events now (shutdown, a transfer's source lease).
    @discardableResult
    public func quiesce(sessionID: SessionID) async throws -> HydrangeaHead? {
        guard let producer, contexts[sessionID] != nil else { return nil }
        return try await producer.quiesce(sessionID: sessionID)
    }

    // MARK: Processing

    func process(_ batch: [HydrangeaTraceObservation]) async {
        diagnostics.processedBatches += 1
        var ordered: [(SessionID, HydrangeaTraceEvent)] = []
        let dropped = gate.takeDropped()
        if dropped > 0 {
            diagnostics.droppedBatches += dropped
            let now = dependencies.nowMs()
            for sessionID in contexts.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
                ordered.append((sessionID, gap(
                    sessionID: sessionID, source: .ingest, reason: .ingestOverflow,
                    count: dropped, atMs: now)))
            }
        }
        for observation in batch {
            ordered += await events(for: observation)
        }
        await recordOrdered(ordered)
    }

    /// Records `ordered` per session, in each session's order.
    private func recordOrdered(_ ordered: [(SessionID, HydrangeaTraceEvent)]) async {
        var bySession: [SessionID: [HydrangeaTraceEvent]] = [:]
        var order: [SessionID] = []
        for (sessionID, event) in ordered {
            if bySession[sessionID] == nil { order.append(sessionID) }
            bySession[sessionID, default: []].append(event)
        }
        for sessionID in order {
            guard let events = bySession[sessionID], let producer = await open(sessionID) else {
                diagnostics.unattributedObservations += 1
                continue
            }
            do {
                let recorded = try await producer.record(events, sessionID: sessionID)
                publish(recorded, sessionID: sessionID)
                if !recorded.isEmpty { recordedHook.note(sessionID) }
            } catch {
                diagnostics.lastError = String(describing: error)
            }
        }
    }

    /// The events one observation records, each with the session it is filed under.
    private func events(
        for observation: HydrangeaTraceObservation
    ) async -> [(SessionID, HydrangeaTraceEvent)] {
        let host = dependencies.ownerDeviceID() ?? ""
        // Open first, so the session's context (its worktree, for scopes) is known when its events
        // are classified. A session this host cannot open is dropped when recording.
        for sessionID in Self.filedSessions(observation) where contexts[sessionID] == nil {
            _ = await open(sessionID)
        }
        switch observation {
        case .agent(let sessionID, let signal, let atMs, let reported):
            if signal == .runFinished { forgetAgentPid(sessionID) }
            let placed = correlator.apply(signal, sessionID: sessionID, atMs: atMs)
            // Where the tool call ran, stated on every tool call this build records: the
            // producer's reference (the explicit "own" value and the unresolved value are
            // references), or the UNRESOLVED value when the producer reported nothing (`nil`):
            // a producer that does not say where a call ran never makes it read as harmless.
            // The step's start carries the target of the SAME call id:
            // the adapters announce a call (`toolCallStarted`) before the hook or item that starts
            // its step, so the call event is placed in the previous step and only the call id ties
            // it to the step it belongs to. Everything else keeps the producer's own host as a
            // placeholder, which the summary reads as "recorded before targets were stated".
            var target: HydrangeaTraceEnvironmentRef?
            switch signal {
            case .toolCallStarted(let callID, _):
                let stated = reported ?? .unresolvedToolTarget
                target = stated
                var list = toolTargets[sessionID] ?? []
                list.removeAll { $0.callID == callID }
                list.append((callID, stated))
                if list.count > Self.maxToolTargets { list.removeFirst(list.count - Self.maxToolTargets) }
                toolTargets[sessionID] = list
            case .stepStarted(let marker):
                // A start this build could not tie (no call id, or a call that is not in the
                // table: never announced, announced in an earlier turn, or pushed out) is stamped
                // "untied": the summary then never reads it by the older rule, which an older
                // build's unstamped start is read by.
                // The start CONSUMES its call's entry (review 6 F3): a call id is not trusted to be
                // unique, so a later start of the same id that nothing announced again reads
                // untied instead of taking this call's target.
                if let callID = marker.toolCallID,
                    let index = toolTargets[sessionID]?.lastIndex(where: { $0.callID == callID })
                {
                    target = toolTargets[sessionID]?.remove(at: index).target
                }
                if target == nil { target = .untiedToolTarget }
            case .runStarted, .turnStarted, .turnCompleted, .runFinished:
                toolTargets[sessionID] = nil
            case .toolResult, .stepCompleted, .paused:
                break
            }
            return [(sessionID, HydrangeaTraceEvent(
                seq: 0, generation: 0, atMs: atMs, sessionID: sessionID,
                attribution: HydrangeaTraceAttribution(
                    turn: placed.turn, step: placed.step, host: host,
                    environment: target ?? HydrangeaTraceEnvironmentRef(.host, id: host),
                    source: .known(.agent),
                    coverage: target.flatMap { coverage[$0.id] } ?? .unknown),
                body: .agentStep(placed.body)))]

        case .shell(let sessionID, let environment, let wireEvents, let atMs):
            var decoder = decoders[sessionID] ?? HydrangeaTraceShellDecoder()
            var out: [(SessionID, HydrangeaTraceEvent)] = []
            for (index, wire) in wireEvents.enumerated() {
                guard let decoded = decoder.decode(wire) else { continue }
                let placed = correlator.place(
                    sessionID: sessionID, atMs: atMs, shellID: decoded.shellID)
                let env = decoded.environment ?? environment
                for body in decoded.bodies {
                    out.append((sessionID, HydrangeaTraceEvent(
                        seq: 0, generation: 0, atMs: atMs, sessionID: sessionID,
                        attribution: HydrangeaTraceAttribution(
                            turn: placed.turn, step: placed.step, host: host, environment: env,
                            source: .known(.shell), sourceSeq: UInt64(index),
                            coverage: coverage[env.id] ?? .unknown),
                        body: classified(body, sessionID: sessionID, environment: env))))
                }
            }
            decoders[sessionID] = decoder
            return out

        case .kernel(let container, let generation, let records, let atMs):
            return kernelEvents(
                container: container, generation: generation, records: records, atMs: atMs,
                host: host)

        case .environment(let sessionID, let environment, let atMs):
            coverage[environment.environment.id] = environment.coverage
            if let pid = environment.agentPid {
                agentPids[environment.environment.id, default: [:]][sessionID] = pid
            }
            reportedLayouts[ReportedLayoutKey(
                sessionID: sessionID, environment: environment.environment.id)] = environment
            if environment.environment.kind.known == .container {
                environmentMembers[environment.environment.id, default: []].insert(sessionID)
            }
            let placed = correlator.place(sessionID: sessionID, atMs: atMs)
            return [(sessionID, HydrangeaTraceEvent(
                seq: 0, generation: 0, atMs: atMs, sessionID: sessionID,
                attribution: HydrangeaTraceAttribution(
                    turn: placed.turn, step: placed.step, host: host,
                    environment: environment.environment, source: .known(.ingest),
                    coverage: environment.coverage),
                body: .environment(environment)))]

        case .brokerCredentialRead(let sessionID, let label, let consumer, let atMs):
            let placed = correlator.place(sessionID: sessionID, atMs: atMs)
            return [(sessionID, HydrangeaTraceEvent(
                seq: 0, generation: 0, atMs: atMs, sessionID: sessionID,
                attribution: HydrangeaTraceAttribution(
                    turn: placed.turn, step: placed.step, host: host,
                    environment: HydrangeaTraceEnvironmentRef(.host, id: host),
                    process: HydrangeaTraceProcess(comm: consumer, role: .known(.unknown)),
                    source: .known(.broker), coverage: .unknown),
                body: .credentialRead(HydrangeaTraceCredentialRead(
                    label: label, via: .known(.broker)))))]

        case .loss(let sessionIDs, let source, let reason, let count, let atMs):
            let targets = sessionIDs.isEmpty
                ? contexts.keys.sorted(by: { $0.rawValue < $1.rawValue }) : sessionIDs
            return targets.map { sessionID in
                (sessionID, gap(
                    sessionID: sessionID, source: source, reason: reason, count: count,
                    atMs: atMs))
            }

        case .binding(let container, let generation, let execID, let cgroupID, _):
            noteGeneration(container: container, generation: generation)
            bindingTables[Self.tableKey(container, generation), default: BindingTable()]
                .bind(cgroupID: cgroupID, execID: execID)
            diagnostics.bindingsRecorded += 1
            return []

        case .resolver(let container, let generation, let sourceSeq, let answer, let atMs):
            noteGeneration(container: container, generation: generation)
            // §5.2: the sessions with an open step in the container when the answer arrived get it
            // as a nameResolution if no connect uses it.
            let members = (containerSessions[container] ?? []).union(environmentMembers[container] ?? [])
            resolverJoins[Self.tableKey(container, generation), default: HydrangeaTraceResolverJoin()]
                .record(
                    answer, sourceSeq: sourceSeq, atMs: atMs,
                    placements: correlator.openStepPlacements(members: Array(members), atMs: atMs))
            diagnostics.resolverAnswers += 1
            return []
        }
    }

    static func tableKey(_ container: String, _ generation: String) -> String {
        container + "\u{1F}" + generation
    }

    /// A newer VM generation of `container` retires the previous one's resolver and binding tables.
    private func noteGeneration(container: String, generation: String) {
        if let previous = tableGenerations[container], previous != generation {
            resolverJoins[Self.tableKey(container, previous)] = nil
            bindingTables[Self.tableKey(container, previous)] = nil
        }
        tableGenerations[container] = generation
    }

    /// The sessions an observation files events under.
    private static func filedSessions(_ observation: HydrangeaTraceObservation) -> [SessionID] {
        switch observation {
        case .agent(let sessionID, _, _, _), .shell(let sessionID, _, _, _),
            .environment(let sessionID, _, _), .brokerCredentialRead(let sessionID, _, _, _):
            [sessionID]
        case .kernel(_, _, let records, _):
            Array(Set(records.compactMap(\.sessions.first))).sorted { $0.rawValue < $1.rawValue }
        case .loss(let sessionIDs, _, _, _, _):
            sessionIDs
        case .binding, .resolver:
            []
        }
    }

    private func kernelEvents(
        container: String, generation: String, records: [HydrangeaTraceKernelRecord],
        atMs: UInt64, host: String
    ) -> [(SessionID, HydrangeaTraceEvent)] {
        var out: [(SessionID, HydrangeaTraceEvent)] = []
        let environment = HydrangeaTraceEnvironmentRef(.container, id: container)
        let droppedKey = container + "\u{1F}" + generation
        var recent = recentKernel[container] ?? KernelRecent()
        var sharedMarked: Set<SessionID> = []
        for record in records {
            containerSessions[container, default: []].formUnion(record.sessions)
            // The ring's loss: lost records cannot be attributed, so every member is marked.
            let lastDropped = kernelDropped[droppedKey] ?? 0
            if record.dropped > lastDropped {
                kernelDropped[droppedKey] = record.dropped
                for member in (containerSessions[container] ?? []).sorted(by: { $0.rawValue < $1.rawValue }) {
                    out.append((member, gap(
                        sessionID: member, source: .kernel, reason: .kernelRing,
                        count: record.dropped - lastDropped, atMs: atMs)))
                }
            }
            let identity = KernelIdentity(
                generation: generation, seq: record.seq, pid: record.pid,
                type: record.type.rawValue, path: record.path)
            guard recent.insert(identity) else {
                diagnostics.duplicateKernelRecords += 1
                continue
            }
            guard let filedUnder = record.sessions.first else {
                diagnostics.unattributedObservations += 1
                continue
            }
            let layout = layout(for: filedUnder, environment: environment)
            let body: HydrangeaTraceBody
            switch record.type.known {
            case .exec?:
                body = .processExec(HydrangeaTraceProcessExec(
                    path: record.path, comm: record.comm, pid: record.pid))
            case .write?:
                body = .fileWrite(HydrangeaTraceFileWrite(
                    path: record.path, op: Self.writeOp(record.aux),
                    scope: .known(HydrangeaTraceScopes.fileScope(path: record.path, layout: layout))))
            case .read?:
                body = .credentialRead(HydrangeaTraceCredentialRead(
                    path: record.path, via: .known(.kernel)))
            case .connect?:
                let parsed = HydrangeaTraceScopes.parseConnect(record.path)
                let port = record.aux != 0 ? Int(record.aux) : parsed.port
                // G1: name the address from the resolver answers that preceded this record on the
                // stream. Only IP families can have been resolved.
                var named: HydrangeaTraceResolverJoin.Join?
                if let address = parsed.address, [.tcp4, .tcp6, .udp4, .udp6].contains(parsed.family) {
                    named = resolverJoins[droppedKey]?.join(
                        address: address, sourceSeq: record.seq, atMs: atMs)
                }
                body = .networkConnect(HydrangeaTraceNetworkConnect(
                    family: .known(parsed.family), address: parsed.address, port: port,
                    hostname: named?.hostname,
                    hostnameBasis: .known(
                        named?.basis ?? HydrangeaTraceNetworkConnect.HostnameBasis.none),
                    candidates: named?.candidates,
                    scope: .known(HydrangeaTraceScopes.networkScope(
                        family: parsed.family, address: parsed.address, port: port,
                        layout: layout))))
            case .mount?, nil:
                diagnostics.ignoredObservations += 1
                continue
            }
            let placed = correlator.place(sessionID: filedUnder, atMs: atMs)
            let role: HydrangeaTraceProcess.Role =
                agentPids[container]?.values.contains(record.pid) == true ? .agentRuntime : .unknown
            out.append((filedUnder, HydrangeaTraceEvent(
                seq: 0, generation: 0, atMs: atMs, sessionID: filedUnder,
                attribution: HydrangeaTraceAttribution(
                    turn: placed.turn, step: placed.step, host: host, environment: environment,
                    subject: HydrangeaTraceSubject(
                        id: record.subjectID, cgroup: record.cgroupID,
                        precision: .known(HydrangeaTraceCorrelator.precision(
                            memberCount: record.sessions.count)),
                        execID: record.cgroupID
                            .flatMap { bindingTables[droppedKey]?.execs[$0]?.execID }
                            .flatMap { $0.isEmpty ? nil : $0 }),
                    process: HydrangeaTraceProcess(
                        pid: record.pid, comm: record.comm, role: .known(role)),
                    source: .known(.kernel), sourceSeq: record.seq,
                    sourceGeneration: generation.isEmpty ? nil : generation,
                    coverage: coverage[container] ?? .unknown,
                    verdict: HydrangeaTraceOpen(rawValue: record.action)),
                body: body)))
            // §2.4: the other members whose step this event would have charged cannot read their
            // kernel coverage for the window as clean.
            if record.sessions.count > 1 {
                for member in correlator.sharedSubjectMembers(
                    filedUnder: filedUnder, members: record.sessions, atMs: atMs)
                where sharedMarked.insert(member).inserted {
                    out.append((member, gap(
                        sessionID: member, source: .kernel, reason: .sharedSubject, count: nil,
                        atMs: atMs)))
                }
            }
        }
        recentKernel[container] = recent
        return out
    }

    /// `aux` of a kernel write record (the gate's operation numbering).
    static func writeOp(_ aux: UInt32) -> HydrangeaTraceOpen<HydrangeaTraceFileWrite.Op> {
        switch aux {
        case 1: .known(.openForWrite)
        case 2: .known(.truncate)
        case 3: .known(.create)
        case 4: .known(.unlink)
        case 5: .known(.rmdir)
        case 6: .known(.symlink)
        case 7: .known(.link)
        case 8: .known(.rename)
        default: .unknown("op\(aux)")
        }
    }

    private func classified(
        _ body: HydrangeaTraceBody, sessionID: SessionID,
        environment: HydrangeaTraceEnvironmentRef
    ) -> HydrangeaTraceBody {
        guard case .fileWrite(let write) = body, write.scope == .unknown else { return body }
        let scope = HydrangeaTraceScopes.fileScope(
            path: write.path, layout: layout(for: sessionID, environment: environment))
        return .fileWrite(HydrangeaTraceFileWrite(
            path: write.path, op: write.op, scope: .known(scope), count: write.count,
            aggregated: write.aggregated))
    }

    /// The layout scopes are classified against: the session's worktree and git dir, overlaid by
    /// the roots its latest `environment` observation reported.
    private func layout(
        for sessionID: SessionID, environment: HydrangeaTraceEnvironmentRef
    ) -> HydrangeaTraceLayout? {
        let context = contexts[sessionID]
        let reported = reportedLayouts[ReportedLayoutKey(
            sessionID: sessionID, environment: environment.id)]
        guard context != nil || reported != nil else { return nil }
        var layout = HydrangeaTraceLayout(
            environmentKind: environment.kind.known ?? .container,
            worktree: context?.worktree, gitDir: context?.gitDir)
        for root in reported?.roots ?? [] {
            switch root.scope.known {
            case .worktree?: layout.worktree = root.path
            case .gitDir?: layout.gitDir = root.path
            case .sharedMount?: layout.sharedMounts.append(root.path)
            default: break
            }
        }
        layout.hostServices = reported?.hostServices ?? []
        return layout
    }

    /// The session's CLI is gone: its pid no longer marks anything as the agent runtime.
    private func forgetAgentPid(_ sessionID: SessionID) {
        for environment in Array(agentPids.keys) {
            agentPids[environment]?[sessionID] = nil
            if agentPids[environment]?.isEmpty == true { agentPids[environment] = nil }
        }
    }

    private func gap(
        sessionID: SessionID, source: HydrangeaTraceAttribution.Source,
        reason: HydrangeaTraceGap.Reason, count: UInt64?, atMs: UInt64
    ) -> HydrangeaTraceEvent {
        let host = dependencies.ownerDeviceID() ?? ""
        let placed = correlator.clocks[sessionID]?.window(atMs: atMs)
        return HydrangeaTraceEvent(
            seq: 0, generation: 0, atMs: atMs, sessionID: sessionID,
            attribution: HydrangeaTraceAttribution(
                turn: placed?.turn,
                step: placed?.step
                    ?? HydrangeaTraceStepRef(index: nil, phase: .known(.unknown), basis: .known(.none)),
                host: host, environment: HydrangeaTraceEnvironmentRef(.host, id: host),
                source: .known(.ingest), coverage: .unknown),
            body: .gap(HydrangeaTraceGap(
                source: .known(source), reason: .known(reason), count: count)))
    }

    // MARK: Sessions

    func currentProducer() async -> HydrangeaTraceProducer? {
        if let producer { return producer }
        if !keyring.isInstalled, let keys = await dependencies.resolveKeys() {
            keyring.install(keys)
        }
        guard let device = dependencies.ownerDeviceID() else { return nil }
        if let producer { return producer }
        let made = HydrangeaTraceProducer(
            store: store, durabilityStoreRoot: configuration.durabilityStoreRoot,
            ownerDeviceID: device, limits: configuration.limits,
            keyProvider: keyring.keyProvider,
            currentGeneration: { [weak self] sessionID in
                await self?.fenceGeneration(sessionID)
            },
            nowMs: dependencies.nowMs,
            onHeadAdvanced: dependencies.onHeadAdvanced)
        producer = made
        return made
    }

    /// The generation a seal is fenced against: this host's claim, or a successor's trace head that
    /// replicated here, whichever is higher. A producer below it stops sealing and keeps its tail
    /// local (§3.5).
    private func fenceGeneration(_ sessionID: SessionID) async -> UInt64? {
        guard let context = contexts[sessionID] else { return nil }
        let held = await store.head(projectUUID: context.projectUUID, sessionID: sessionID)
        return max(context.generation, held?.ownerGeneration ?? 0)
    }

    /// The producer, with `sessionID` open under its current generation; nil when this host does not
    /// own the session or cannot produce yet.
    func open(_ sessionID: SessionID) async -> HydrangeaTraceProducer? {
        guard let producer = await currentProducer() else { return nil }
        if contexts[sessionID] != nil { return producer }
        guard let context = await dependencies.resolveSession(sessionID) else { return nil }
        if let refusedAt = refused[sessionID], refusedAt >= context.generation { return nil }
        if contexts[sessionID] != nil { return producer }
        do {
            try await producer.open(
                sessionID: sessionID,
                project: HydrangeaManifest.ProjectRef(uuid: context.projectUUID),
                generation: context.generation, adopting: adoptedHeads[sessionID])
            adoptedHeads[sessionID] = nil
            contexts[sessionID] = context
            refused[sessionID] = nil
            return producer
        } catch HydrangeaTraceProducer.ProducerError.superseded {
            refused[sessionID] = context.generation
            return nil
        } catch {
            diagnostics.lastError = String(describing: error)
            return nil
        }
    }

    func projectHolding(_ sessionID: SessionID) async -> UUID? {
        if let context = contexts[sessionID] { return context.projectUUID }
        if let context = await dependencies.resolveSession(sessionID) { return context.projectUUID }
        // A followed session's tail names its project before any segment has replicated here.
        if let followed = followedTails.projectUUID(of: sessionID) { return followed }
        for project in await store.shards.knownProjects()
        where await store.head(projectUUID: project, sessionID: sessionID) != nil {
            return project
        }
        return nil
    }

    // MARK: Time

    func tick() async {
        guard let producer = await currentProducer() else { return }
        if !recoveredJournals {
            recoveredJournals = true
            // A crash's journals are sealed on the next start, not on the session's next event.
            for sessionID in journaledSessions() where contexts[sessionID] == nil {
                _ = await open(sessionID)
            }
        }
        let now = dependencies.nowMs()
        if now >= lastContextRefreshMs + UInt64(configuration.contextRefreshInterval * 1_000) {
            lastContextRefreshMs = now
            await refreshContexts(producer)
        }
        await recordOrdered(unusedNameResolutions(nowMs: now))
        await producer.tick()
        scheduleImportIfDue(now: now)
    }

    /// §5.2: resolver answers no connect used within 30 s, as `nameResolution` events in the
    /// sessions that had an open step in the container when the answer arrived. A lookup nobody's
    /// step covered is not stored. This is what records a lookup that is itself the side effect.
    func unusedNameResolutions(nowMs: UInt64) -> [(SessionID, HydrangeaTraceEvent)] {
        let host = dependencies.ownerDeviceID() ?? ""
        var out: [(SessionID, HydrangeaTraceEvent)] = []
        for key in resolverJoins.keys.sorted() {
            let parts = key.split(separator: "\u{1F}", maxSplits: 1, omittingEmptySubsequences: false)
            let container = String(parts[0])
            let generation = parts.count > 1 ? String(parts[1]) : ""
            guard let unused = resolverJoins[key]?.drainUnusedAnswers(nowMs: nowMs) else { continue }
            for answer in unused {
                for placement in answer.placements {
                    diagnostics.nameResolutions += 1
                    out.append((placement.sessionID, HydrangeaTraceEvent(
                        seq: 0, generation: 0, atMs: answer.atMs, sessionID: placement.sessionID,
                        attribution: HydrangeaTraceAttribution(
                            turn: placement.turn, step: placement.step, host: host,
                            environment: HydrangeaTraceEnvironmentRef(.container, id: container),
                            source: .known(.resolver),
                            sourceGeneration: generation.isEmpty ? nil : generation,
                            coverage: coverage[container] ?? .unknown),
                        body: .nameResolution(answer.body))))
                }
            }
        }
        return out
    }

    private func refreshContexts(_ producer: HydrangeaTraceProducer) async {
        for (sessionID, held) in contexts.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            let fresh = await dependencies.resolveSession(sessionID)
            guard fresh != held else { continue }
            if let fresh, fresh.generation == held.generation {
                contexts[sessionID] = fresh
                continue
            }
            // Gone (no longer owned here) or re-claimed under a new generation: seal what this
            // generation holds and stop; a re-claim re-opens on the next observation.
            do { try await producer.close(sessionID: sessionID) } catch {
                diagnostics.lastError = String(describing: error)
            }
            contexts[sessionID] = nil
            if fresh != nil { _ = await open(sessionID) }
        }
    }

    private nonisolated func journaledSessions() -> [SessionID] {
        let root = configuration.durabilityStoreRoot
            .appendingPathComponent("hydrangea/trace", isDirectory: true)
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return entries.compactMap { url in
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            else { return nil }
            let journals = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
            guard journals.contains(where: { $0.hasPrefix("open-g") && $0.hasSuffix(".jsonl") })
            else { return nil }
            return SessionID(rawValue: url.lastPathComponent)
        }.sorted { $0.rawValue < $1.rawValue }
    }

    // MARK: Legacy import

    private func scheduleImportIfDue(now: UInt64) {
        guard dependencies.legacySource != nil, keyring.isInstalled, !importRunning,
            importNeedsRetry
        else { return }
        if let last = lastImportMs,
            now < last + UInt64(configuration.importRetryInterval * 1_000)
        {
            return
        }
        importRunning = true
        lastImportMs = now
        Task { [weak self] in
            guard let self else { return }
            let summary = await self.runLegacyImport()
            await self.finishImport(summary)
        }
    }

    private func finishImport(_ summary: HydrangeaTraceImportSummary?) {
        importRunning = false
        diagnostics.lastImport = summary
        importNeedsRetry = summary.map { !$0.pendingSessions.isEmpty || !$0.mismatchedSessions.isEmpty }
            ?? true
    }

    /// Runs the import once now. Nil when there is no legacy source or this host cannot produce.
    @discardableResult
    public func runLegacyImport() async -> HydrangeaTraceImportSummary? {
        guard let source = dependencies.legacySource, await currentProducer() != nil,
            let host = dependencies.ownerDeviceID()
        else { return nil }
        let importer = HydrangeaTraceLegacyImport(
            source: source,
            markers: HydrangeaTraceImportMarkerStore(
                durabilityStoreRoot: configuration.durabilityStoreRoot),
            host: host)
        let sink = HydrangeaTraceLegacyImport.Sink(
            prepare: { [weak self] sessionID in await self?.open(sessionID) != nil },
            seal: { [weak self] events, sessionID in
                _ = try await self?.sealImported(events, sessionID: sessionID)
            },
            legacyEvents: { [weak self] sessionID in
                try await self?.storedEvents(sessionID: sessionID).filter {
                    $0.attribution.source == .legacy
                } ?? []
            })
        do {
            let outcome = try await importer.run(sink)
            return HydrangeaTraceImportSummary(outcome)
        } catch {
            diagnostics.lastError = String(describing: error)
            return nil
        }
    }

    private func sealImported(_ events: [HydrangeaTraceEvent], sessionID: SessionID) async throws {
        guard let producer = await open(sessionID) else {
            throw HydrangeaTraceProducer.ProducerError.sessionNotOpen(sessionID)
        }
        // A live seal may be in flight; it is short, so wait it out.
        for attempt in 0..<200 {
            do {
                try await producer.sealImported(events, sessionID: sessionID)
                return
            } catch HydrangeaTraceProducer.ProducerError.busy where attempt < 199 {
                try await dependencies.sleep(.milliseconds(25))
            }
        }
    }
}

/// One run of the legacy import, for diagnostics.
public struct HydrangeaTraceImportSummary: Sendable, Equatable {
    public var imported: Int
    public var skipped: Int
    public var dualWrites: Int
    public var completedSessions: [String]
    public var pendingSessions: [String]
    public var mismatchedSessions: [String]
    public var fingerprintMismatch: Bool

    init(_ outcome: HydrangeaTraceLegacyImport.Outcome) {
        imported = outcome.imported
        skipped = outcome.skipped
        dualWrites = outcome.dualWrites
        completedSessions = outcome.completedSessions
        pendingSessions = outcome.pendingSessions
        mismatchedSessions = outcome.mismatchedSessions
        fingerprintMismatch = outcome.fingerprintMismatch
    }
}

/// A nonisolated callback the trace calls for each session that recorded events; nil until set.
final class HydrangeaTraceRecordedHook: @unchecked Sendable {
    private let lock = NSLock()
    private var hook: (@Sendable (SessionID) -> Void)?

    func set(_ hook: (@Sendable (SessionID) -> Void)?) { lock.withLock { self.hook = hook } }

    func note(_ sessionID: SessionID) {
        let hook = lock.withLock { self.hook }
        hook?(sessionID)
    }
}

/// The ingest queue's lock-held counters: whether the drain started, and batches dropped since the
/// drain last looked.
private final class IngestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false
    private var dropped: UInt64 = 0

    func claimStart() -> Bool {
        lock.withLock {
            guard !started else { return false }
            started = true
            return true
        }
    }

    func noteDropped() { lock.withLock { dropped += 1 } }

    func takeDropped() -> UInt64 {
        lock.withLock {
            defer { dropped = 0 }
            return dropped
        }
    }
}

/// A kernel record's identity, for dedup across a stream re-subscribe. The VM generation, pid,
/// type and path ride along with the guest `seq` so a new VM generation whose sequence restarted
/// is not mistaken for a redelivery when the host does not know the generation.
private struct KernelIdentity: Hashable {
    let generation: String
    let seq: UInt64
    let pid: UInt32
    let type: String
    let path: String
}

/// The last ``capacity`` kernel identities recorded for one container.
private struct KernelRecent {
    static let capacity = 4_096
    private var set: Set<KernelIdentity> = []
    private var order: [KernelIdentity] = []

    /// False when `identity` was already recorded.
    mutating func insert(_ identity: KernelIdentity) -> Bool {
        guard set.insert(identity).inserted else { return false }
        order.append(identity)
        if order.count > Self.capacity {
            set.remove(order.removeFirst())
        }
        return true
    }
}
