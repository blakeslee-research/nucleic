import Foundation
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
import HydrangeaTransfer

// os.Logger on Darwin; the stderr shim in Support/PortableLogging.swift elsewhere.
#if canImport(os)
import os
#endif

/// Same subsystem and category as the shard store's `gc pass` / `gc window:` lines.
private let durabilityStorageMeasuredLog = Logger(subsystem: "com.nucleic", category: "gc")

private actor HydrangeaStorageEvictionSchedule {
    static let shared = HydrangeaStorageEvictionSchedule()
    private var lastAttemptByNode: [ObjectIdentifier: Date] = [:]

    func claim(node: ObjectIdentifier, now: Date, interval: TimeInterval) -> Bool {
        if let last = lastAttemptByNode[node], now.timeIntervalSince(last) < interval {
            return false
        }
        lastAttemptByNode[node] = now
        return true
    }
}

/// One client-generation replication owner. Retirement closes admission before deactivation and
/// drains every already-admitted reconcile, observe, and transport fetch operation.
actor HydrangeaReplicationGeneration {
    let generationID: UInt64

    private let runtime: any HydrangeaPeerClientRuntime
    private let durability: HydrangeaDurabilityRuntimeBox
    private let isCurrent: @Sendable (UInt64) async -> Bool
    private let peers: @Sendable (UInt64) async -> [MeshPeer]
    private var active = false
    private var inFlight = 0
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        generationID: UInt64,
        runtime: any HydrangeaPeerClientRuntime,
        durability: HydrangeaDurabilityRuntimeBox,
        isCurrent: @escaping @Sendable (UInt64) async -> Bool,
        peers: @escaping @Sendable (UInt64) async -> [MeshPeer]
    ) {
        self.generationID = generationID
        self.runtime = runtime
        self.durability = durability
        self.isCurrent = isCurrent
        self.peers = peers
    }

    func activate() async {
        guard !active, await isCurrent(generationID) else { return }
        active = true
        let rawTransport = HydrangeaSyncCoordinator.PeerTransport(
            fetchHeads: { [weak self] peer, projectUUID in
                await self?.fetchHeads(projectUUID: projectUUID, from: peer)
            },
            fetchManifests: { [weak self] peer, projectUUID, ids in
                await self?.fetchManifests(ids: ids, projectUUID: projectUUID, from: peer) ?? [:]
            },
            fetchShards: { [weak self] peer, projectUUID, ids in
                await self?.fetchShards(ids: ids, projectUUID: projectUUID, from: peer) ?? [:]
            },
            transportClass: { [weak self] peer in
                await self?.transportClass(for: peer) ?? .direct
            },
            fetchRetainedRoots: { [weak self] peer, head, known in
                await self?.fetchRetainedRoots(for: head, known: known, from: peer)
            })
        // C3 §3.2: `trace` heads never reach the main coordinator (and so never the main root's
        // `heads.json`); the trace coordinator syncs them into the `hydrangea-trace/` root.
        let trace = durability.traceReplication.current
        let transport = trace?.mainTransport(rawTransport) ?? rawTransport
        _ = await durability.withRuntime { runtime in
            runtime.activateReplication(transport: transport)
        }
        if let trace {
            if !trace.keyring.isInstalled,
                let custody = await durability.withRuntime({ await $0.hydrangeaService?.custody })
                    ?? nil
            {
                trace.keyring.install { custody.key(for: $0) }
            }
            await trace.activate(
                transport: rawTransport, policy: Self.tracePolicy(durability: durability))
        }
        let stillCurrent = await isCurrent(generationID)
        if !active || !stillCurrent {
            active = false
            _ = await durability.withRuntime { $0.deactivateReplication() }
            await trace?.deactivate()
        }
    }

    /// The trace store's placement and accounting: the main storage policy's hold decision (the
    /// project's R=2 replica set), and one disk cap counted over both roots. Also installs the
    /// project keys the trace store reads once the runtime holds custody.
    private static func tracePolicy(
        durability: HydrangeaDurabilityRuntimeBox
    ) -> HydrangeaNodeTraceReplication.Policy {
        HydrangeaNodeTraceReplication.Policy(
            holdDecision: { projectUUID, ownerDeviceID in
                guard let policy = await durability.withRuntime({ await $0.storagePolicy() })
                else { return .unknown }
                return await policy.holdDecision(
                    projectUUID: projectUUID, ownerDeviceID: ownerDeviceID)
            },
            capBytes: { await durability.currentPolicy()?.capBytes },
            mainUsageBytes: {
                await durability.withRuntime { runtime -> UInt64 in
                    // No service means no main store: nothing to count. A store that cannot say
                    // (usage not yet measured while its paced walk runs, or a failed strict read)
                    // is unknown, and unknown never reads as zero: `UInt64.max` saturates the
                    // sum in the trace admission, which then defers rather than reserving against
                    // an undercount. (`mainUsageBytes` is public, so this stays a sentinel.)
                    guard let service = await runtime.hydrangeaService else { return 0 }
                    // A main root that does not exist yet (nothing written) holds nothing.
                    let mainRoot = service.store.storeRootURL
                    if HydrangeaNodeTraceReplication.storeRootIsAbsent(mainRoot) { return 0 }
                    guard let total = try? await service.store.strictTotalUsage() else {
                        return UInt64.max
                    }
                    return total.bytesTotal
                } ?? 0
            })
    }

    func reconcile(_ peers: [MeshPeer]) async {
        guard await beginOperation() else { return }
        defer { finishOperation() }
        let candidates = Self.reconcileCandidates(peers)
        let connections = Dictionary(
            peers.map { ($0.deviceID, $0.connected) }, uniquingKeysWith: { _, newest in newest })
        guard await operationIsCurrent() else { return }
        await durability.updatePeerConnections(connections)
        guard await operationIsCurrent() else { return }
        _ = await durability.withRuntime { runtime in
            await runtime.reconcile(peers: candidates)
        }
        guard await operationIsCurrent() else { return }
        // After the main pass, so the trace half of its heads replies is reused.
        if let trace = durability.traceReplication.current {
            await trace.updatePeerConnections(connections)
            await trace.reconcile(peers: candidates)
        }
    }

    func observe(
        _ head: HydrangeaHead, from deviceID: String, peers: [MeshPeer]
    ) async {
        guard await beginOperation() else { return }
        defer { finishOperation() }
        let candidates = peers
            .filter { $0.connected && $0.deviceID != deviceID }
            .map(\.deviceID)
        let connections = Dictionary(
            peers.map { ($0.deviceID, $0.connected) }, uniquingKeysWith: { _, newest in newest })
        guard await operationIsCurrent() else { return }
        await durability.updatePeerConnections(connections)
        guard await operationIsCurrent() else { return }
        if HydrangeaTraceRouting.isTrace(head) {
            // C3 §3.2: a pushed trace head syncs into the trace root, never the main one.
            await durability.traceReplication.current?.observe(
                head, from: deviceID, candidates: candidates)
            return
        }
        _ = await durability.withRuntime { runtime in
            await runtime.observePeerHead(
                head,
                from: deviceID,
                candidates: candidates)
        }
        guard await operationIsCurrent() else { return }
    }

    func retire() async {
        guard active || inFlight > 0 else { return }
        active = false
        _ = await durability.withRuntime { $0.deactivateReplication() }
        await durability.traceReplication.current?.deactivate()
        guard inFlight > 0 else { return }
        await withCheckedContinuation { drainWaiters.append($0) }
    }

    private func fetchHeads(
        projectUUID: UUID?, from deviceID: String
    ) async -> [HydrangeaHead]? {
        guard await beginOperation() else { return nil }
        defer { finishOperation() }
        guard await operationIsCurrent() else { return nil }
        let value = await runtime.fetchHydrangeaHeads(
            projectUUID: projectUUID,
            from: deviceID)
        guard await operationIsCurrent() else { return nil }
        return value
    }

    /// A bounded head's full retained roots through the peer's roots view, admitted and drained
    /// like every other transport fetch, so the coordinator completes a large lane's head on its
    /// first restore instead of waiting on the client's background page-in.
    private func fetchRetainedRoots(
        for head: HydrangeaHead, known: [HydrangeaRetainedRestoreRoot], from deviceID: String
    ) async -> [HydrangeaRetainedRestoreRoot]? {
        guard await beginOperation() else { return nil }
        defer { finishOperation() }
        guard await operationIsCurrent() else { return nil }
        let value = await runtime.fetchHydrangeaRetainedRoots(
            for: head, known: known, from: deviceID)
        guard await operationIsCurrent() else { return nil }
        return value
    }

    private func fetchManifests(
        ids: [String], projectUUID: UUID, from deviceID: String
    ) async -> [String: Data] {
        guard await beginOperation() else { return [:] }
        defer { finishOperation() }
        guard await operationIsCurrent() else { return [:] }
        let value = await runtime.fetchHydrangeaManifests(
            ids: ids,
            projectUUID: projectUUID,
            from: deviceID)
        guard await operationIsCurrent() else { return [:] }
        return value
    }

    private func fetchShards(
        ids: [String], projectUUID: UUID, from deviceID: String
    ) async -> [String: Data] {
        guard await beginOperation() else { return [:] }
        defer { finishOperation() }
        guard await operationIsCurrent() else { return [:] }
        let value = await runtime.fetchHydrangeaShards(
            ids: ids,
            projectUUID: projectUUID,
            from: deviceID)
        guard await operationIsCurrent() else { return [:] }
        return value
    }

    private func transportClass(
        for deviceID: String
    ) async -> HydrangeaSyncCoordinator.TransportClass {
        guard await beginOperation() else { return .direct }
        defer { finishOperation() }
        guard await operationIsCurrent() else { return .direct }
        let currentPeers = await peers(generationID)
        guard await operationIsCurrent() else { return .direct }
        return currentPeers.first { $0.deviceID == deviceID }?.transport == .relay
            ? .relay
            : .direct
    }

    private func beginOperation() async -> Bool {
        guard active, await isCurrent(generationID), active else { return false }
        inFlight += 1
        return true
    }

    private func operationIsCurrent() async -> Bool {
        guard active else { return false }
        return await isCurrent(generationID)
    }

    private func finishOperation() {
        inFlight -= 1
        guard inFlight == 0 else { return }
        let waiters = drainWaiters
        drainWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private static func reconcileCandidates(_ peers: [MeshPeer]) -> [String] {
        peers
            .filter { $0.connected && $0.transport != nil && $0.transport != .relay }
            .map(\.deviceID)
    }
}

enum HydrangeaDurabilityAnnouncementKind: Hashable, Sendable {
    case head
    case lockLedger
}

struct HydrangeaDurabilityAnnouncement: Sendable {
    let epoch: UInt64
    let kind: HydrangeaDurabilityAnnouncementKind
    let head: HydrangeaHead
}

struct HydrangeaDurabilityAnnouncementKey: Hashable, Sendable {
    let epoch: UInt64
    let kind: HydrangeaDurabilityAnnouncementKind
    let streamKey: HydrangeaStreamKey
    let ownerGeneration: UInt64
    let snapshotSeq: UInt64
    let manifestID: String

    init(_ announcement: HydrangeaDurabilityAnnouncement) {
        epoch = announcement.epoch
        kind = announcement.kind
        streamKey = announcement.head.key
        ownerGeneration = announcement.head.ownerGeneration
        snapshotSeq = announcement.head.snapshotSeq
        manifestID = announcement.head.manifestID
    }
}

/// Service callbacks are synchronous. This lock-backed ingress tags them with the currently
/// admitted producer epoch before returning and hands the node one tracked stream per start.
final class HydrangeaDurabilityAnnouncementIngress: @unchecked Sendable {
    private let lock = NSLock()
    private var epoch: UInt64?
    private var continuation: AsyncStream<HydrangeaDurabilityAnnouncement>.Continuation?

    func begin(epoch: UInt64) -> AsyncStream<HydrangeaDurabilityAnnouncement> {
        let channel = AsyncStream<HydrangeaDurabilityAnnouncement>.makeStream()
        lock.lock()
        self.epoch = epoch
        continuation = channel.continuation
        lock.unlock()
        return channel.stream
    }

    func invalidate() {
        lock.lock()
        epoch = nil
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.finish()
    }

    func yield(_ kind: HydrangeaDurabilityAnnouncementKind, head: HydrangeaHead) {
        lock.lock()
        let epoch = self.epoch
        let continuation = self.continuation
        lock.unlock()
        guard let epoch, let continuation else { return }
        continuation.yield(HydrangeaDurabilityAnnouncement(
            epoch: epoch,
            kind: kind,
            head: head))
    }
}

/// Where `publishDurabilityDiagnostics` takes its storage figures from.
enum HydrangeaDurabilityStorageSource {
    /// Walk the store now (the default: every publish but the start's `.running`).
    case measure
    /// The previous snapshot's figures, no walk, flagged `storageSnapshotStale`.
    case carryOver
    /// Figures a caller already measured.
    case measured(HydrangeaStorageDiagnostics?)
}

extension HydrangeaNode {
    func startDurabilityProducerIfNeeded() async {
        guard durabilityProducerTask == nil else { return }
        do {
            try await durabilityRuntimeBox.installIfNeeded(
                factory: serverDependencies.durabilityRuntimeFactory,
                root: configuration.durabilityStoreRoot,
                escrow: serverDependencies.durabilityEscrow,
                ownerDeviceID: serverDependencies.ownerDeviceIDProvider)
            nodeStartLaps?.lap("durability.install")
        } catch {
            await publishDurabilityDiagnostics(
                state: .off,
                producerGenerationID: nil,
                replicationGenerationID: nil,
                lastTickAt: durabilityDiagnosticLastTickAt,
                lastError: HydrangeaNodeFailure(
                    code: .durabilityUnavailable,
                    message: "Couldn't construct Hydrangea durability: \(error.localizedDescription)"))
            return
        }

        _ = await durabilityRuntimeBox.withRuntime { [durabilityAnnouncementIngress] runtime in
            runtime.onHeadAdvanced = { head in
                durabilityAnnouncementIngress.yield(.head, head: head)
            }
            runtime.onLockLedgerAdvanced = { head in
                durabilityAnnouncementIngress.yield(.lockLedger, head: head)
            }
        }
        nodeStartLaps?.lap("durability.runtimeHooks")

        nextDurabilityProducerGenerationID &+= 1
        let epoch = nextDurabilityProducerGenerationID
        activeDurabilityProducerGenerationID = epoch
        await durabilityRuntimeBox.startProducing()
        resolveGarbageCollectionDeadline()
        // The authority and its collaborators gate the server (until they are installed every wire
        // lock verb fails closed); the fence pump below does not, so it runs after this start.
        await installLockAuthority()
        nodeStartLaps?.lap("durability.lockAuthority")
        let announcements = durabilityAnnouncementIngress.begin(epoch: epoch)
        durabilityAnnouncementPumpTask = Task { [weak self] in
            for await announcement in announcements {
                guard !Task.isCancelled else { return }
                await self?.receiveDurabilityAnnouncement(announcement)
            }
        }
        durabilityProducerTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                do { try await self.serverDependencies.clock.sleep(.seconds(10)) }
                catch { return }
                guard !Task.isCancelled else { return }
                await self.runDurabilityProducerPass(epoch: epoch)
            }
        }
        // `.running` goes out at once on the previous snapshot's storage figures (flagged stale):
        // the per-project store walk behind them was 6 s of the 1034 start, and nothing that
        // serves reads them. A measured publish replaces them in the follow-up below.
        await publishDurabilityDiagnostics(
            state: .running,
            producerGenerationID: epoch,
            replicationGenerationID: currentReplicationGeneration?.generationID,
            lastTickAt: durabilityDiagnosticLastTickAt,
            lastError: nil,
            storage: .carryOver)
        nodeStartLaps?.lap("durability.diagnostics")
        startDurabilityStartFollowUps(epoch: epoch)
    }

    /// The two pieces of the producer start that used to hold `start()` and are only liveness or
    /// diagnostics: the lock-fence pump (always after `installLockAuthority`, which has returned
    /// by now) and the measured storage publish. Each is guarded by the producer epoch it started
    /// under, so a stop (which clears the epoch and cancels both) or a restart that lands
    /// meanwhile is never overwritten by a late result.
    private func startDurabilityStartFollowUps(epoch: UInt64) {
        lockFencePumpTask?.cancel()
        lockFencePumpTask = Task { [weak self] in
            guard let self else { return }
            await self.runLockFencePump(epoch: epoch)
        }
        durabilityDiagnosticsFollowUpTask?.cancel()
        durabilityDiagnosticsFollowUpTask = Task { [weak self] in
            guard let self else { return }
            await self.publishMeasuredDurabilityDiagnostics(epoch: epoch)
        }
    }

    func runLockFencePump(epoch: UInt64) async {
        guard !Task.isCancelled, activeDurabilityProducerGenerationID == epoch else { return }
        await pumpLockFences()
    }

    func publishMeasuredDurabilityDiagnostics(epoch: UInt64) async {
        guard !Task.isCancelled, activeDurabilityProducerGenerationID == epoch else { return }
        let measureStart = ContinuousClock.now
        let storage = await measureDurabilityStorageDiagnostics()
        let measured = (ContinuousClock.now - measureStart).components
        let measuredMs = Int(measured.seconds) * 1000
            + Int(measured.attoseconds / 1_000_000_000_000_000)
        // The walk suspended: re-check the epoch, and read the tick and generation only now (no
        // suspension between these reads and the publish's snapshot), so a producer pass that
        // published meanwhile is not rolled back to the values from before the walk.
        guard !Task.isCancelled, activeDurabilityProducerGenerationID == epoch else { return }
        let clearsStale = durabilityDiagnosticSnapshot.storageSnapshotStale
        await publishDurabilityDiagnostics(
            state: .running,
            producerGenerationID: epoch,
            replicationGenerationID: currentReplicationGeneration?.generationID,
            lastTickAt: durabilityDiagnosticLastTickAt,
            lastError: nil,
            storage: .measured(storage))
        // The 1035 soak could not see this publish land; one line says that the carried-over
        // figures were replaced and what the walk cost.
        if clearsStale {
            let line = "durability storage measured in \(measuredMs) ms (stale cleared)"
            diagnosticsLog.append(
                subsystem: .durability,
                message: line,
                at: serverDependencies.clock.now())
            // The ring is in memory only: the same line goes to the unified log, next to the
            // `gc pass` and `gc window:` lines, so the soak can grep it.
            durabilityStorageMeasuredLog.notice("\(line, privacy: .public)")
        }
    }

    func stopDurabilityProducer() async {
        // Everything this shutdown stops is taken in its first turn, before anything awaits: the
        // epoch, the ingress, the producer, the announcement pump and the detached GC run. A start
        // that lands during the awaits below (a restart overlapping a parked shutdown) gets a
        // producer and pump of its own, and this shutdown never touches them.
        activeDurabilityProducerGenerationID = nil
        durabilityAnnouncementIngress.invalidate()
        // The start's follow-ups (fence pump, measured diagnostics) belong to the epoch cleared
        // above: cancelled here, in the same turn, and their handles dropped. They may be mid-await
        // in the engine or the store; they re-check the epoch before anything they publish.
        lockFencePumpTask?.cancel()
        lockFencePumpTask = nil
        durabilityDiagnosticsFollowUpTask?.cancel()
        durabilityDiagnosticsFollowUpTask = nil
        let producer = durabilityProducerTask
        durabilityProducerTask = nil
        let pump = durabilityAnnouncementPumpTask
        durabilityAnnouncementPumpTask = nil
        // Read but left in place: the run clears its own handle as it ends, which is what stops a
        // start overlapping this shutdown from launching a second run beside it. A turn the newer
        // producer asks for meanwhile is recorded with its epoch, and the run hands it over to a
        // run of that producer's own as it ends.
        let garbageCollection = garbageCollectionState.task
        await durabilityRuntimeBox.beginStoppingProduction()

        producer?.cancel()
        await producer?.value
        // Waited for as the producer pass used to wait for it inline. The run never waits on this
        // shutdown — it awaits the store, the runtime and the trace root, and re-checks the epoch
        // cleared above between its steps — so this ends with the step in flight, which the
        // cancel cuts short: a store pass stops at its next warm-phase yield, keeping what it
        // read. Not left to the drain below: the trace root's pass is no producing operation.
        garbageCollection?.cancel()
        await garbageCollection?.value
        await durabilityRuntimeBox.drainProducingOperations()

        pump?.cancel()
        await pump?.value
        // A producer started meanwhile owns the announcements and the diagnostics now.
        guard activeDurabilityProducerGenerationID == nil else { return }
        pendingDurabilityAnnouncements.removeAll()
        handledDurabilityAnnouncements.removeAll()
        await publishDurabilityDiagnostics(
            state: .off,
            producerGenerationID: nil,
            replicationGenerationID: currentReplicationGeneration?.generationID,
            lastTickAt: durabilityDiagnosticLastTickAt,
            lastError: nil)
    }

    private func runDurabilityProducerPass(epoch: UInt64) async {
        guard activeDurabilityProducerGenerationID == epoch,
              serverDependencies.ownerDeviceIDProvider.isResolved()
        else { return }
        // Memory attribution: a footprint peak during the pass names it (`HydrangeaActiveTasks`).
        let passTask = HydrangeaActiveTasks.shared.begin("durability-pass")
        defer { HydrangeaActiveTasks.shared.end(passTask) }
        // An active transfer whose project this device cannot name closes the whole pass. The
        // fence can only protect a project it can name, so an unattributable move means every
        // project is potentially the one being mutated — unknown is not permission to capture.
        // A silent halt here is indistinguishable from an idle cadence, so the refusal names the
        // rows that caused it — or says the journal itself could not be read.
        let unresolvedTransfers = await transferEngine.unresolvedActiveTransferProjects()
        guard !unresolvedTransfers.closesCapture else {
            diagnosticsLog.append(
                subsystem: .durability,
                message: unresolvedTransfers.persistenceReadFailed
                    ? "periodic capture closed: transfer journal unreadable"
                    : "periodic capture closed: active transfers with no known project; "
                        + "transfers=\(unresolvedTransfers.transferIDs.joined(separator: ","))",
                at: serverDependencies.clock.now())
            return
        }
        // The pass's whole live project inventory, in one canonical order that every step below
        // walks. Not narrowed by the fence: it is what session identity is canonicalized against
        // and what the dispatch barrier measures a caller's project against, so narrowing it would
        // quietly un-admit a project for reasons that have nothing to do with the project.
        let projects = await delegates.durability.projectInputs()
            .sorted { $0.uuid.uuidString < $1.uuid.uuidString }
        // The session half takes the inner lock only. The project fence has nothing to say about a
        // session: a transfer holds its project's writer for the whole move, and gating session
        // capture on that would stop every *sibling* chat in the project from being snapshotted
        // for the duration — while the moving session itself is already excluded, one lock in,
        // by the per-session claim the transfer holds.
        let candidates = await delegates.durability.capturableSessions()
        let capture = await transferClaimAuthority.acquireDurabilityCapture(
            sessionIDs: candidates.map { SessionID(rawValue: $0.sessionID) })
        let granted = Set(capture.sessionIDs.map(\.rawValue))
        let sessions = candidates.filter { granted.contains($0.sessionID) }
        guard activeDurabilityProducerGenerationID == epoch,
              serverDependencies.ownerDeviceIDProvider.isResolved()
        else {
            await transferClaimAuthority.releaseDurabilityCapture(capture)
            return
        }
        let now = serverDependencies.clock.now()
        // One predicate, one owner: the cadence pass and the turn-boundary path both ask the
        // runtime the §7.3.1 question rather than re-deriving it here. A second copy of the rule
        // is what let a pressure-evicted project start a fresh generation-1 chain on the next
        // user turn while the cadence pass was correctly refusing it.
        var admission: [UUID: HydrangeaCaptureAdmission] = [:]
        for project in projects {
            guard let resolved = await durabilityRuntimeBox.withProducingRuntime({ runtime in
                await runtime.captureAdmission(projectUUID: project.uuid)
            }) else {
                // Production admission closed under us; the tick below would be a no-op too.
                await transferClaimAuthority.releaseDurabilityCapture(capture)
                return
            }
            admission[project.uuid] = resolved
        }
        var admittedSessions: [HydrangeaService.SessionInput] = []
        for session in sessions {
            let outcome = admission[session.project.uuid] ?? .admitted
            guard outcome == .admitted else {
                diagnosticsLog.append(
                    subsystem: .garbageCollection,
                    message: "snapshot capture \(outcome.rawValue); "
                        + "project=\(session.project.uuid.uuidString)",
                    at: now)
                continue
            }
            admittedSessions.append(session)
        }
        let ran = await durabilityRuntimeBox.withProducingRuntime { runtime in
            await runtime.tickSessions(admittedSessions, projects: projects, now: now)
            return true
        } ?? false
        await transferClaimAuthority.releaseDurabilityCapture(capture)
        // Project content, one project at a time, each under its own nonblocking reader lease held
        // for exactly that project's turn. One lease for the whole pass was what made a single
        // integration wait out every other project's capture — and made a writer queued on one
        // project wait for the pass rather than for its own project's turn. A project whose writer
        // is active or queued is skipped here, and the rest of the pass proceeds.
        for project in projects where admission[project.uuid] == .admitted {
            guard activeDurabilityProducerGenerationID == epoch else { break }
            let lease = await projectMutationFence.tryAcquireReaders(projectUUIDs: [project.uuid])
            guard lease.projectUUIDs.contains(project.uuid) else { continue }
            _ = await durabilityRuntimeBox.withProducingRuntime { runtime in
                await runtime.tickProject(project, now: now)
                return true
            }
            await projectMutationFence.releaseReader(lease)
        }
        guard ran, activeDurabilityProducerGenerationID == epoch else { return }
        durabilityDiagnosticLastTickAt = now
        await publishDurabilityDiagnostics(
            state: .running,
            producerGenerationID: epoch,
            replicationGenerationID: currentReplicationGeneration?.generationID,
            lastTickAt: now,
            lastError: nil)
        scheduleGarbageCollection(epoch: epoch)
    }

    /// Hands this pass's GC turn to the detached run instead of awaiting it here. A pass over a
    /// large project is tens of seconds of store work, and awaited at the end of the producer pass
    /// it held the next capture back to ~30 s on 1027. The run is node-wide and single: a pass that
    /// ends while it is still going asks it for one more turn rather than starting a second, so the
    /// producer never has two GC passes in flight. It is not the only way into the collector: a
    /// manual "Clean Up" (`collectGarbageNow`) runs outside it and can overlap one of its turns.
    /// The store turns a second pass over the same project away as `skippedBusy`, but two
    /// projects' passes, and their graphs, can then be in flight together.
    private func scheduleGarbageCollection(epoch: UInt64) {
        guard activeDurabilityProducerGenerationID == epoch else { return }
        guard garbageCollectionState.task == nil else {
            // With the asking epoch: a run still finishing for a stopped producer must not take
            // this as its own turn, nor drop it.
            garbageCollectionState.rerunEpoch = epoch
            return
        }
        garbageCollectionState.task = Task { [weak self] in
            await self?.runGarbageCollectionTurns(epoch: epoch)
        }
    }

    /// The detached run: one GC turn, then one more for each producer pass that ended meanwhile,
    /// while its producer generation is current. The last rerun check and the cleared handle share
    /// one turn of this actor, so a pass either finds the run still taking requests or finds none
    /// and starts one. A request from a newer producer — one started while a stop waited on this
    /// run — is handed to a run of that producer's own as this one ends, rather than dropped with
    /// the turn it asked for left to that producer's next pass.
    private func runGarbageCollectionTurns(epoch: UInt64) async {
        // Memory attribution, as inside the producer pass it ran in before: a footprint peak
        // during the eviction pass, the inventory or the trace root's pass names the run.
        let runTask = HydrangeaActiveTasks.shared.begin("durability-gc")
        defer { HydrangeaActiveTasks.shared.end(runTask) }
        repeat {
            garbageCollectionState.rerunEpoch = nil
            await runGarbageCollectionIfDue(epoch: epoch)
        } while garbageCollectionState.rerunEpoch == epoch && !Task.isCancelled
            && activeDurabilityProducerGenerationID == epoch
        let handOff = garbageCollectionState.rerunEpoch
        garbageCollectionState.rerunEpoch = nil
        garbageCollectionState.task = nil
        if let handOff, handOff != epoch { scheduleGarbageCollection(epoch: handOff) }
    }

    /// Carries a sync-coordinator GC window's request to this producer: the store asks, from inside
    /// its window, for the pass over a project that chain syncs have kept turning away. Recorded
    /// and handed to a GC turn; `runGarbageCollectionIfDue` takes a requested project ahead of the
    /// busy backoff and the cursor, so the pass runs through the same path — full-mode
    /// authorization, diagnostics, the trace root — as every other.
    private func requestGarbageCollectionWindow(_ projectUUID: UUID) {
        guard let epoch = activeDurabilityProducerGenerationID else { return }
        garbageCollectionState.windowRequests.insert(projectUUID)
        scheduleGarbageCollection(epoch: epoch)
    }

    /// Installed at the head of every GC turn rather than once at start: it is one actor hop,
    /// it survives a runtime replacement, and the first window can only be asked for after a pass
    /// from a turn has been turned away.
    ///
    /// With it, the store's tail wait (1040): a pass that warmed under a lease waits up to
    /// `HydrangeaShardStore.defaultGCTailLeaseWait` at the door of its exclusive tail for the
    /// project's leases to close, instead of being turned away at the first look. This run never
    /// holds a project lease around a pass, so the wait cannot be on itself. A pass whose wait
    /// runs out ends `skippedBusy abortedAt=tail` and is retried on the busy backoff below
    /// (1, 2, 4, 8, then 15 min), starting at the tail; the store logs the hourly
    /// `gc: project=… could not get … s without activity in … attempts` notice.
    private func installGarbageCollectionWindowHandler() async {
        let handler: @Sendable (UUID) -> Void = { [weak self] projectUUID in
            Task { await self?.requestGarbageCollectionWindow(projectUUID) }
        }
        _ = await durabilityRuntimeBox.withRuntime { runtime in
            guard let service = await runtime.hydrangeaService else { return }
            await service.setGarbageCollectionWindowHandler(handler)
            await service.store.setGCTailLeaseWait(HydrangeaShardStore.defaultGCTailLeaseWait)
        }
    }

    private func runGarbageCollectionIfDue(epoch: UInt64) async {
        resolveGarbageCollectionDeadline()
        await installGarbageCollectionWindowHandler()
        guard activeDurabilityProducerGenerationID == epoch,
              let firstEligibleAt = garbageCollectionState.firstEligibleAt
        else { return }
        let now = serverDependencies.clock.now()
        guard now >= firstEligibleAt else { return }

        if await HydrangeaStorageEvictionSchedule.shared.claim(
            node: ObjectIdentifier(self), now: now, interval: Self.garbageCollectionInterval)
        {
            let storageInventory = await delegates.durability.storageInventory()
            let connectedPeers = Set(
                (peerSnapshot?.peers ?? []).filter(\.connected).map(\.deviceID))
            guard activeDurabilityProducerGenerationID == epoch,
                  serverDependencies.ownerDeviceIDProvider.isResolved()
            else { return }
            let report = await durabilityRuntimeBox.withProducingRuntime { runtime in
                await runtime.reconcileHoldingLedgers(now: now)
                let report = await runtime.runStorageEvictionPass(
                    inventory: storageInventory,
                    connectedPeers: connectedPeers,
                    now: now,
                    inspectAll: false)
                if report?.evicted != nil { await runtime.reevaluateBudget() }
                return report
            } ?? nil
            // Eviction drops the project from both roots (C3 §3.2).
            if let evicted = report?.evicted {
                await durabilityRuntimeBox.traceReplication.current?.evict(
                    projects: [evicted.projectUUID])
            }
        }

        let inventory = await delegates.durability.retentionInventory()
        guard activeDurabilityProducerGenerationID == epoch,
              serverDependencies.ownerDeviceIDProvider.isResolved()
        else { return }
        let dueRows = inventory.sorted {
            $0.projectUUID.uuidString < $1.projectUUID.uuidString
        }.filter { row in
                guard let lastAttempt = garbageCollectionState.lastAttemptByProject[row.projectUUID]
                else { return true }
                return now.timeIntervalSince(lastAttempt)
                    >= garbageCollectionState.retryDelay(for: row.projectUUID)
            }
        // A window a chain sync is parked in waits on this pass, so its project goes first, past
        // the busy backoff and the cursor. A request for a project the inventory no longer lists
        // is dropped rather than kept for ever.
        garbageCollectionState.windowRequests.formIntersection(inventory.map(\.projectUUID))
        let due: HydrangeaRetentionProjectInventory?
        if let requested = inventory.sorted(by: {
            $0.projectUUID.uuidString < $1.projectUUID.uuidString
        }).first(where: { garbageCollectionState.windowRequests.contains($0.projectUUID) }) {
            garbageCollectionState.windowRequests.remove(requested.projectUUID)
            due = requested
        } else if let cursor = garbageCollectionState.lastConsideredProjectUUID {
            due = dueRows.first { $0.projectUUID.uuidString > cursor.uuidString } ?? dueRows.first
        } else {
            due = dueRows.first
        }
        guard let due else { return }

        garbageCollectionState.diagnosticLastAttemptAt = now
        let run = await durabilityRuntimeBox.withProducingRuntime { [mode = serverDependencies.garbageCollectionMode] runtime in
            // Construct the authorization only after the runtime has admitted this producing
            // operation, immediately before the actor-isolated pass. No intervening await can
            // carry a fleet snapshot across a lifecycle or runtime change.
            let authorization = await self.garbageCollectionFullModeAuthorization(
                for: due, now: now)
            let report = await runtime.collectGarbage(
                projectUUID: due.projectUUID, mode: mode, now: now,
                fullModePolicy: authorization.policy)
            return GarbageCollectionRun(report: report, authorization: authorization)
        }
        guard let run else { return }
        let report = run.report
        let authorization = run.authorization
        // The trace root collects over its own heads (C3 §3.2), on the same cadence: after every
        // main pass that had the project's key, busy or not — the trace root's store is not the
        // one the main pass found busy, and following only passes that ran starved a project whose
        // main store is never idle, its trace orphans growing — and only over a project the trace
        // root holds anything of. On 1027 a no-op trace pass (`completed manifests=0`) followed
        // every main one. Not begun for a run a stopping producer has cancelled.
        //
        // "Holds anything" is the trace root's directory for the project, never a usage figure:
        // the trace store defers its measures from construction (1043), and `usage(project:)`
        // answers an empty usage for a project not yet measured, which means "unknown", not
        // "holds nothing" — gating on it skipped the trace pass of every unmeasured project. The
        // cost is one listing of the trace root per pass, and a cheap pass over a directory the
        // trace GC has emptied but not removed.
        if report.outcome != .skippedKeyMissing, !Task.isCancelled,
           let trace = durabilityRuntimeBox.traceReplication.current,
           await trace.store.shards.knownProjects().contains(due.projectUUID)
        {
            _ = await trace.collectGarbage(
                projectUUID: due.projectUUID, mode: serverDependencies.garbageCollectionMode,
                now: now)
        }
        // The cursor advances whatever the outcome, so a project skipped busy again and again
        // cannot starve the higher UUIDs. A busy skip is an attempt too: it backs the project off
        // for 1, 2, 4 and 8 minutes, then 15 (`garbageCollectionRetryDelay(busySkips:)`), and any
        // other outcome returns it to the hourly interval.
        garbageCollectionState.lastConsideredProjectUUID = due.projectUUID
        // A pass that found the project unchanged since the last completed one carries no figures
        // of its own: the diagnostics keep the report of the pass that actually looked.
        if report.outcome != .skippedUnchanged || garbageCollectionState.reportsByProject[due.projectUUID] == nil {
            garbageCollectionState.reportsByProject[due.projectUUID] = report
        }
        garbageCollectionState.lastAttemptByProject[due.projectUUID] = now
        if report.outcome == .skippedBusy {
            garbageCollectionState.busySkipsByProject[due.projectUUID, default: 0] += 1
        } else {
            garbageCollectionState.busySkipsByProject[due.projectUUID] = nil
        }
        if report.outcome == .completed || report.outcome == .reportOnly {
            garbageCollectionState.diagnosticLastCompletedAt = report.completedAt
        }
        // The project's adaptive interval (1037): widened while its passes keep finding nothing
        // (or its key is missing), returned to the hour by a pass that frees something or a
        // project that grew. One line per change of interval, not one per pass.
        let freedBytes = report.mode == .reportOnly
            ? report.manifestBytesEligible + report.shardBytesEligible
                + report.quarantineBytesEligible
            : report.manifestBytesRemoved + report.shardBytesRemoved + report.quarantineBytesRemoved
        if let change = garbageCollectionState.observeSchedule(
            project: due.projectUUID,
            .init(
                outcome: report.outcome, bytesFreed: freedBytes,
                manifestCount: report.manifestCount,
                peakFootprintDeltaBytes: report.peakFootprintDeltaBytes))
        {
            let line = change.line(project: due.projectUUID)
            Logger(subsystem: "com.nucleic", category: "gc").notice("\(line, privacy: .public)")
            diagnosticsLog.append(subsystem: .garbageCollection, message: line, at: now)
        }
        await publishGarbageCollectionDiagnostics(
            fullModePolicy: authorization.status(
                projectUUID: due.projectUUID, fullMode: report.fullMode))
        let eligibleCount = report.manifestFilesEligible + report.shardFilesEligible
            + report.quarantineFilesEligible
        let removedCount = report.manifestFilesRemoved + report.shardFilesRemoved
            + report.quarantineFilesRemoved
        let retry = garbageCollectionState.busySkipsByProject[due.projectUUID].map {
            "; retryInSeconds=\(Int(Self.garbageCollectionRetryDelay(busySkips: $0)))"
        } ?? ""
        diagnosticsLog.append(
            subsystem: .garbageCollection,
            message: "garbage collection \(report.outcome.rawValue); "
                + "project=\(report.projectUUID.uuidString); "
                + "eligible=\(eligibleCount); removed=\(removedCount); "
                + "failures=\(report.deletionFailures)" + retry,
            at: report.completedAt)
    }

    /// One pass's `.full` authorization: the policy the store will be given, plus the gate reading
    /// that produced it, kept together so the diagnostics can explain a nil policy rather than
    /// just report one.
    struct GarbageCollectionAuthorization: Sendable {
        /// Nil means this host declined to authorize. That is not an error path — the store turns
        /// it into a zero-deletion refusal, which is the whole point of the capability.
        var policy: HydrangeaGCFullModePolicy?
        /// The retained-restore-roots gate as of the same fleet read.
        var gate: HydrangeaFleetGateSummary.Gate

        func status(
            projectUUID: UUID, fullMode: HydrangeaGCFullModeDetail?
        ) -> HydrangeaGarbageCollectionDiagnostics.FullModePolicyStatus {
            .init(
                projectUUID: projectUUID,
                constructible: policy != nil,
                fleetSnapshotAt: policy?.fleetSnapshotAt,
                rosterDigest: policy?.rosterDigest,
                applicableDeviceCount: gate.applicable,
                unattestedDeviceIDs: gate.unattested,
                regressedDeviceIDs: gate.regressed,
                fullMode: fullMode)
        }
    }

    private struct GarbageCollectionRun: Sendable {
        var report: HydrangeaGCProjectReport
        var authorization: GarbageCollectionAuthorization
    }

    /// Build the Stage-2b `.full` capability for one due project, or decline.
    ///
    /// Fail-closed by construction. Every field of `HydrangeaGCFullModePolicy` has to be
    /// answerable, so the only way out of here with a policy is a retained-restore-roots gate that
    /// is genuinely passing — zero unattested, zero regressed, over a non-empty denominator. There
    /// is deliberately no partial or optimistic form: a host that cannot vouch for the fleet hands
    /// the store nil and gets the unauthorized outcome it had before Stage 2b.
    func garbageCollectionFullModeAuthorization(
        for row: HydrangeaRetentionProjectInventory, now: Date
    ) async -> GarbageCollectionAuthorization {
        // One snapshot, read once. The gate and the roster it is a verdict about must be the same
        // fleet view; two hops could tear between them and produce a digest naming a roster the
        // gate never actually cleared.
        let server = await diagnostics.serverSnapshot()
        guard let localDeviceID = serverDependencies.ownerDeviceIDProvider.value() else {
            return .init(
                policy: nil,
                gate: HydrangeaFleetGateSummary(
                    pairedDevices: server.pairedDevices).retainedRestoreRoots)
        }
        return Self.garbageCollectionFullModeAuthorization(
            pairedDevices: server.pairedDevices, localDeviceID: localDeviceID,
            row: row, now: now)
    }

    /// The pure half, so the policy rules can be exercised over a device list without a node.
    static func garbageCollectionFullModeAuthorization(
        pairedDevices: [HydrangeaPairedDevice],
        localDeviceID: String,
        row: HydrangeaRetentionProjectInventory,
        now: Date
    ) -> GarbageCollectionAuthorization {
        let gate = HydrangeaFleetGateSummary(pairedDevices: pairedDevices).retainedRestoreRoots
        // `passes` already rules out the vacuous case (`applicable == 0` is `.notApplicable`, not
        // a pass), so an empty fleet declines here rather than authorizing deletion on the
        // strength of having nobody to ask.
        guard gate.passes else { return .init(policy: nil, gate: gate) }
        let roster = Self.retainedRestoreRootsRoster(pairedDevices)
        // The roster and the gate's denominator are two derivations of one rule. They cannot
        // disagree today; if a later change makes them, the authorization is no longer trustworthy
        // and declining is the only safe reading — we must not guess which one was right.
        guard !roster.isEmpty, roster.count == gate.applicable else {
            return .init(policy: nil, gate: gate)
        }
        return .init(
            policy: HydrangeaGCFullModePolicy(
                fleetSnapshotAt: now,
                rosterDigest: HydrangeaGCFullModePolicy.rosterDigest(for: roster),
                applicableDeviceIDs: roster,
                localDeviceID: localDeviceID,
                projectLifecycle: .init(row.lifecycle),
                // The inventory batch is complete by contract, archived rows included, so an
                // absent session is genuinely unknown rather than merely unlisted — which is what
                // lets the store treat `unknown` as "retire nothing" instead of a lookup failure.
                sessionLifecycles: row.sessions.map {
                    .init(sessionID: $0.sessionID, lifecycle: .init($0.lifecycle))
                },
                snapshotManifestsPerChain: HydrangeaRetention().snapshotManifestsPerChain),
            gate: gate)
    }

    /// The retained-restore-roots denominator as device IDs — sorted, deduplicated.
    ///
    /// Membership is *defined* by `HydrangeaFleetGateSummary`, not restated here: a one-device
    /// summary reports `retainedRestoreRoots.applicable == 1` exactly when that device is in the
    /// denominator. Asking the gate device by device costs a handful of struct builds and makes it
    /// impossible for the roster a policy names and the gate that authorizes it to drift apart.
    /// That matters because the denominator is a deliberate *denylist* — only iPhones are out, so
    /// a device of a kind this build has never heard of stays in — and a local copy of the rule is
    /// exactly how it would quietly become an allowlist the next time a kind was added.
    static func retainedRestoreRootsRoster(_ devices: [HydrangeaPairedDevice]) -> [String] {
        func inDenominator(_ device: HydrangeaPairedDevice) -> Bool {
            HydrangeaFleetGateSummary(pairedDevices: [device]).retainedRestoreRoots.applicable == 1
        }
        return Set(devices.filter(inDenominator).map(\.deviceID)).sorted()
    }

    private func publishGarbageCollectionDiagnostics(
        fullModePolicy: HydrangeaGarbageCollectionDiagnostics.FullModePolicyStatus? = nil
    ) async {
        await diagnostics.replaceGarbageCollectionSnapshot(.init(
            mode: serverDependencies.garbageCollectionMode,
            intervalSeconds: Self.garbageCollectionInterval,
            lastAttemptAt: garbageCollectionState.diagnosticLastAttemptAt,
            lastCompletedAt: garbageCollectionState.diagnosticLastCompletedAt,
            projects: Array(garbageCollectionState.reportsByProject.values),
            lastFullModePolicy: fullModePolicy))
    }

    private func resolveGarbageCollectionDeadline() {
        if garbageCollectionState.startedAt == nil {
            garbageCollectionState.startedAt = serverDependencies.clock.now()
        }
        guard garbageCollectionState.firstEligibleAt == nil,
              let startedAt = garbageCollectionState.startedAt,
              let deviceID = serverDependencies.ownerDeviceIDProvider.value()
        else { return }
        garbageCollectionState.firstEligibleAt = startedAt.addingTimeInterval(
            Self.garbageCollectionInitialDelay + Self.garbageCollectionJitter(deviceID: deviceID))
    }

    static func garbageCollectionJitter(deviceID: String) -> TimeInterval {
        // Stable FNV-1a rather than Swift's per-process-randomized Hasher.
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in deviceID.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return TimeInterval(hash % garbageCollectionJitterWindow)
    }

    /// The longest a project skipped busy waits before it is tried again.
    static let garbageCollectionBusyBackoffCap: TimeInterval = 15 * 60

    /// How long after its last attempt a project is due again. A pass that was not turned away
    /// busy waits out the hourly interval. After `busySkips` consecutive busy skips the wait is 1,
    /// 2, 4 and 8 minutes, then 15: a project busy for a moment is collected soon after it, and one
    /// that is never idle costs a warm phase every 15 minutes instead of one per 10 s producer
    /// pass — on 1027, 514 s of passes in 1,199 s for a single project.
    static func garbageCollectionRetryDelay(busySkips: Int) -> TimeInterval {
        guard busySkips > 0 else { return garbageCollectionInterval }
        return min(garbageCollectionBusyBackoffCap, 60 * TimeInterval(1 << min(busySkips - 1, 4)))
    }

    func receiveDurabilityAnnouncement(_ announcement: HydrangeaDurabilityAnnouncement) async {
        guard activeDurabilityProducerGenerationID == announcement.epoch else { return }
        let key = HydrangeaDurabilityAnnouncementKey(announcement)
        guard handledDurabilityAnnouncements.insert(key).inserted else { return }
        switch announcement.kind {
        case .head:
            eventsContinuation.yield(.headAdvanced(announcement.head))
        case .lockLedger:
            eventsContinuation.yield(.lockLedgerAdvanced(announcement.head))
        }
        guard let server = currentCommittedServer() else {
            pendingDurabilityAnnouncements[key] = announcement
            return
        }
        server.bridge.yieldNodeBroadcast(announcement.hostBroadcast)
    }

    func flushPendingDurabilityAnnouncements(to adapter: HydrangeaServerBridgeAdapter) {
        let pending = pendingDurabilityAnnouncements.values.sorted {
            let lhs = HydrangeaDurabilityAnnouncementKey($0)
            let rhs = HydrangeaDurabilityAnnouncementKey($1)
            return (lhs.epoch, lhs.ownerGeneration, lhs.snapshotSeq, lhs.manifestID)
                < (rhs.epoch, rhs.ownerGeneration, rhs.snapshotSeq, rhs.manifestID)
        }
        pendingDurabilityAnnouncements.removeAll()
        for announcement in pending { adapter.yieldNodeBroadcast(announcement.hostBroadcast) }
    }

    func publishDurabilityDiagnostics(
        state: HydrangeaDurabilityState,
        producerGenerationID: UInt64?,
        replicationGenerationID: UInt64?,
        lastTickAt: Date?,
        lastError: HydrangeaNodeFailure?,
        storage storageSource: HydrangeaDurabilityStorageSource = .measure
    ) async {
        let storage: HydrangeaStorageDiagnostics?
        var storageSnapshotStale = false
        switch storageSource {
        case .measure:
            storage = await measureDurabilityStorageDiagnostics()
        case .carryOver:
            // No store walk: the previous snapshot's figures, flagged stale until a measured
            // publish replaces them.
            storage = durabilityDiagnosticSnapshot.storage
            storageSnapshotStale = true
        case .measured(let measured):
            storage = measured
        }
        let snapshot = HydrangeaDurabilityDiagnostics(
            state: state,
            producerGenerationID: producerGenerationID,
            replicationGenerationID: replicationGenerationID,
            lastTickAt: lastTickAt,
            lastError: lastError,
            storage: storage,
            storageSnapshotStale: storageSnapshotStale)
        durabilityDiagnosticSnapshot = snapshot
        await diagnostics.replaceDurabilitySnapshot(snapshot)
        eventsContinuation.yield(.durabilityDiagnosticsChanged(snapshot))
    }

    /// The per-project store walk behind the diagnostics' storage figures (heads, holding ledgers,
    /// usage, durability of every project, plus the trace root's usage). Nothing a start needs.
    func measureDurabilityStorageDiagnostics() async -> HydrangeaStorageDiagnostics? {
        let connectedPeers = peerSnapshot?.peers.filter(\.connected).map(\.deviceID) ?? []
        let store = await durabilityRuntimeBox.withRuntime { runtime in
            await runtime.storeSnapshot(peers: connectedPeers)
        }
        let recovery = await durabilityRuntimeBox.evictionRecoveryCounts()
        return store.map {
            HydrangeaStorageDiagnostics(
                role: $0.role,
                bytesUsed: $0.bytesUsed,
                bytesCountedAgainstCap: $0.bytesCountedAgainstCap,
                capBytes: $0.capBytes,
                overCap: $0.overCap,
                declinedProjectCount: $0.declinedForCap.count,
                evictionCandidateCount: $0.evictionPreview.count,
                unreadableLedgerCount: $0.unreadableLedgerCount,
                diskPressure: $0.diskPressure,
                evictionHistoryUnreadable: $0.evictionHistoryUnreadable,
                recoveredEvictions: recovery.recovered,
                unresolvedEvictions: recovery.unresolved)
        }
    }

    /// The main root's heads, then the trace root's (C3 §3.2). The connection drops the trace heads
    /// for a peer that did not advertise `canServeHydrangeaTrace`.
    func durabilityHeads(projectUUID: UUID?) async -> [HydrangeaHead] {
        let main = await durabilityRuntimeBox.withRuntime { runtime in
            await runtime.headsSnapshot(projectUUID: projectUUID)
        } ?? []
        guard let trace = durabilityRuntimeBox.traceReplication.current else { return main }
        return main + (await trace.heads(projectUUID: projectUUID))
    }

    /// The main store first, then the trace store: ids are content hashes, so they cannot collide.
    func durabilityManifestBlob(id: String, projectUUID: UUID) async -> Data? {
        if let blob = await durabilityRuntimeBox.withRuntime({ runtime in
            await runtime.manifestBlob(id: id, projectUUID: projectUUID)
        }) ?? nil {
            return blob
        }
        return await durabilityRuntimeBox.traceReplication.current?.manifestBlob(
            id: id, projectUUID: projectUUID)
    }

    func durabilityShardBlob(id: String, projectUUID: UUID) async -> Data? {
        if let blob = await durabilityRuntimeBox.withRuntime({ runtime in
            await runtime.shardBlob(id: id, projectUUID: projectUUID)
        }) ?? nil {
            return blob
        }
        return await durabilityRuntimeBox.traceReplication.current?.shardBlob(
            id: id, projectUUID: projectUUID)
    }
}

public extension HydrangeaNode {
    /// D8 turn-boundary capture. The node re-queries the complete delegate batch and selects ID.
    func captureDurabilitySession(_ sessionID: String) async {
        let sessions = await delegates.durability.capturableSessions()
        let projects = await delegates.durability.projectInputs()
        let transferSessionID = SessionID(rawValue: sessionID)
        // The project is resolved and its reader taken before the session claim — the global
        // order. This reader is nonblocking like the cadence pass: turn-boundary capture skips a
        // project under a writer rather than parking the turn behind it.
        guard let session = sessions.first(where: { $0.sessionID == sessionID }),
              let project = projects.first(where: { $0.uuid == session.project.uuid })
        else { return }
        let projectLease = await projectMutationFence.tryAcquireReaders(
            projectUUIDs: [project.uuid])
        guard projectLease.projectUUIDs.contains(project.uuid) else {
            await projectMutationFence.releaseReader(projectLease)
            return
        }
        let capture = await transferClaimAuthority.acquireDurabilityCapture(
            sessionIDs: [transferSessionID])
        guard capture.sessionIDs.contains(transferSessionID) else {
            await transferClaimAuthority.releaseDurabilityCapture(capture)
            await projectMutationFence.releaseReader(projectLease)
            return
        }
        let canonical = session.with(project: project)
        // Same admission gate as the cadence pass (§7.3.1). Without it a project this device
        // evicted under cap pressure would start a fresh generation-1 chain on the next turn.
        let projectUUID = canonical.project.uuid
        let admission = await durabilityRuntimeBox.withProducingRuntime { runtime in
            await runtime.captureAdmission(projectUUID: projectUUID)
        }
        guard admission == .admitted else {
            if let admission {
                diagnosticsLog.append(
                    subsystem: .garbageCollection,
                    message: "snapshot capture \(admission.rawValue); "
                        + "project=\(projectUUID.uuidString)",
                    at: serverDependencies.clock.now())
            }
            await transferClaimAuthority.releaseDurabilityCapture(capture)
            await projectMutationFence.releaseReader(projectLease)
            return
        }
        _ = await durabilityRuntimeBox.withProducingRuntime { runtime in
            await runtime.tickSession(canonical)
        }
        await transferClaimAuthority.releaseDurabilityCapture(capture)
        await projectMutationFence.releaseReader(projectLease)
    }

    /// Rebuild one absent session worktree from Copies. The exclusive claim excludes both the
    /// cadence producer and a concurrent transfer for this session while Git is reconstructed.
    func rebuildDurabilitySession(
        sessionID: String, projectUUID: UUID, repoPath: String, worktreePath: String,
        manifestID: String? = nil,
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaRestoreOutcome {
        let transferSessionID = SessionID(rawValue: sessionID)
        // The caller already named the project, so no resolution step is needed here — but the
        // reader still comes before the exclusive session lease, and it is nonblocking for the
        // same reason capture's is: a rebuild that queued behind an integration would hold the
        // session lease request open across the whole merge.
        let projectLease = await projectMutationFence.tryAcquireReaders(
            projectUUIDs: [projectUUID])
        guard projectLease.projectUUIDs.contains(projectUUID) else {
            await projectMutationFence.releaseReader(projectLease)
            throw HydrangeaNodeOperationError.serverUnavailable
        }
        let rebuildLease: HydrangeaExclusiveSessionLease
        do {
            rebuildLease = try await transferClaimAuthority.acquireExclusiveSessionLease(
                sessionID: transferSessionID, reason: "rebuild")
        } catch {
            await projectMutationFence.releaseReader(projectLease)
            throw error
        }
        let candidates = (peerSnapshot?.peers ?? [])
            .filter { $0.connected && $0.transport != nil }
            .map(\.deviceID)
        let admitted = await durabilityRuntimeBox.withProducingRuntime { runtime in
            do {
                return Result<HydrangeaRestoreOutcome, any Error>.success(try await runtime.restoreWorktree(
                    projectRepoPath: repoPath, projectUUID: projectUUID, sessionID: sessionID,
                    at: worktreePath, manifestID: manifestID, candidates: candidates,
                    progress: progress))
            } catch {
                return Result<HydrangeaRestoreOutcome, any Error>.failure(error)
            }
        }
        await transferClaimAuthority.releaseExclusiveSessionLease(rebuildLease)
        await projectMutationFence.releaseReader(projectLease)
        guard let admitted else { throw HydrangeaNodeOperationError.serverUnavailable }
        return try admitted.get()
    }

    /// Reassemble a resuscitated session's native transcript from its local chain into `fileURL`
    /// (AGENT_RESUSCITATION §6.3 step 5), under the same exclusive session lease a rebuild holds.
    /// Run after ``rebuildDurabilitySession(sessionID:projectUUID:repoPath:worktreePath:manifestID:progress:)``,
    /// whose back-fill fetched the chain. Nil means no chain: resume with fresh context.
    func restoreDurabilityNativeTranscript(
        sessionID: String, projectUUID: UUID, to fileURL: URL
    ) async throws -> String? {
        let lease = try await transferClaimAuthority.acquireExclusiveSessionLease(
            sessionID: SessionID(rawValue: sessionID), reason: "resuscitate")
        let restored = await durabilityRuntimeBox.withProducingRuntime { runtime in
            do {
                return Result<String?, any Error>.success(try await runtime.restoreNativeTranscript(
                    projectUUID: projectUUID, sessionID: sessionID, to: fileURL))
            } catch {
                return Result<String?, any Error>.failure(error)
            }
        }
        await transferClaimAuthority.releaseExclusiveSessionLease(lease)
        guard let restored else { throw HydrangeaNodeOperationError.serverUnavailable }
        return try restored.get()
    }

    /// Session archive/delete (§7.3 rule 6): drop the session's hidden anchor refs so the repo's
    /// own `git gc` can reclaim its snapshot objects. Local-only by construction — anchor refs
    /// are written solely by the producer pass, so only the owning device ever has any and there
    /// is nothing to fan out over the mesh. A phone or peer Mac archiving lands on
    /// `AppStore.setArchived`, which routes to that device's own retire.
    ///
    /// Unlike `captureDurabilitySession` this cannot re-query `capturableSessions()` for the
    /// path — a retired session is exactly the one that batch excludes — so `repoPath` comes
    /// from the caller.
    ///
    /// Skips (rather than waits) when a session move holds the transfer writer, and is dropped
    /// when production has stopped accepting; both are collected by the archived-worktree
    /// sweep's catch-up, which is what makes skipping safe rather than a permanent leak.
    func retireDurabilitySession(_ sessionID: String, repoPath: String) async {
        let transferSessionID = SessionID(rawValue: sessionID)
        // Retire cannot use `capturableSessions()` — a retired session is exactly what that batch
        // excludes — so the project comes from the retention inventory, which carries archived
        // rows. A session no inventory row names keeps its pre-fence behaviour and proceeds with
        // no project lease: retire only deletes this device's own hidden anchor refs, the §7.3
        // fail-closed rule is scoped to periodic *capture*, and refusing here would strand the
        // refs permanently rather than deferring them.
        let retirementProjectUUID = await delegates.durability.retentionInventory()
            .first { row in row.sessions.contains { $0.sessionID == sessionID } }?
            .projectUUID
        var projectLease: HydrangeaProjectReaderLease?
        if let retirementProjectUUID {
            let lease = await projectMutationFence.tryAcquireReaders(
                projectUUIDs: [retirementProjectUUID])
            guard lease.projectUUIDs.contains(retirementProjectUUID) else {
                await projectMutationFence.releaseReader(lease)
                return
            }
            projectLease = lease
        }
        let capture = await transferClaimAuthority.acquireDurabilityCapture(
            sessionIDs: [transferSessionID])
        guard capture.sessionIDs.contains(transferSessionID) else {
            await transferClaimAuthority.releaseDurabilityCapture(capture)
            if let projectLease { await projectMutationFence.releaseReader(projectLease) }
            return
        }
        // The producing gate, not the plain one: ref deletion isn't an owner-stamping write, but
        // it is a git transaction that must not outlive `stopSyncServer`.
        _ = await durabilityRuntimeBox.withProducingRuntime { runtime in
            await runtime.retireSession(sessionID, repoPath: repoPath)
        }
        await transferClaimAuthority.releaseDurabilityCapture(capture)
        if let projectLease { await projectMutationFence.releaseReader(projectLease) }
    }

    /// Compact an idle session's history chain into one pack thin against the project lane,
    /// returning the superseded bytes (nil when nothing was compacted).
    ///
    /// Takes the same nonblocking project reader and session capture claim as a turn-boundary
    /// capture, because it writes that session's history head: a session a transfer or rebuild
    /// holds is skipped, never waited for, and simply retried by the next sweep. `repoPath` is
    /// caller-supplied — the sessions worth compacting are archived, so the capturable batch
    /// cannot name them — and the project root serves as well as the worktree, since both share
    /// one object store. `project` is caller-supplied for the same reason: the durability project
    /// inputs leave out archived projects, whose chats are exactly the ones worth compacting.
    func compactDurabilitySession(
        _ sessionID: String, project: HydrangeaService.ProjectInput, repoPath: String
    ) async -> UInt64? {
        await withSessionStreamsClaim(sessionID, projectUUID: project.uuid) { runtime in
            await runtime.compactSessionHistory(sessionID, project: project, repoPath: repoPath)
        } ?? nil
    }

    /// ``compactDurabilitySession(_:project:repoPath:)`` that reports what happened, for the
    /// storage sweep's pacing and its one summary line per pass: compacted, declined (estimated or
    /// after a real pass), or skipped (a claim held, a refusal that is not the chain's, or staging
    /// held off by `allowStaging: false`). A session a claim turns away is skipped, never waited for.
    func judgeDurabilityCompaction(
        _ sessionID: String, project: HydrangeaService.ProjectInput, repoPath: String,
        allowStaging: Bool
    ) async -> HydrangeaCompactionJudgement {
        // The claim steps are inlined (rather than `withSessionStreamsClaim`) so each refusal names
        // its own reason instead of collapsing into `other` (canary 1037).
        let transferSessionID = SessionID(rawValue: sessionID)
        let projectLease = await projectMutationFence.tryAcquireReaders(
            projectUUIDs: [project.uuid])
        guard projectLease.projectUUIDs.contains(project.uuid) else {
            await projectMutationFence.releaseReader(projectLease)
            return HydrangeaCompactionJudgement(verdict: .skipped, reason: .fenceHeld)
        }
        let capture = await transferClaimAuthority.acquireDurabilityCapture(
            sessionIDs: [transferSessionID])
        guard capture.sessionIDs.contains(transferSessionID) else {
            await transferClaimAuthority.releaseDurabilityCapture(capture)
            await projectMutationFence.releaseReader(projectLease)
            return HydrangeaCompactionJudgement(verdict: .skipped, reason: .claimHeld)
        }
        let judged = await durabilityRuntimeBox.withProducingRuntime { runtime in
            await runtime.judgeSessionHistoryCompaction(
                sessionID, project: project, repoPath: repoPath, allowStaging: allowStaging)
        }
        await transferClaimAuthority.releaseDurabilityCapture(capture)
        await projectMutationFence.releaseReader(projectLease)
        // nil: production is not accepting, the owner is unresolved, or no runtime is installed.
        return judged
            ?? HydrangeaCompactionJudgement(verdict: .skipped, reason: .notAdmitted)
    }

    /// Delete a session's Hydrangea data — its streams this device heads, advanced to tombstones
    /// that peers adopt — returning the number of streams retired (nil when refused or skipped).
    ///
    /// For a chat deleted here, never one that moved to another Mac: the caller decides that. Takes
    /// the same nonblocking claims as ``compactDurabilitySession(_:project:repoPath:)``, for the
    /// same reason; a skipped deletion stays listed by ``ownedSessionIDs(projectUUID:)`` and the
    /// storage sweep retries it.
    func deleteDurabilitySession(
        _ sessionID: String, project: HydrangeaService.ProjectInput
    ) async -> Int? {
        await withSessionStreamsClaim(sessionID, projectUUID: project.uuid) { runtime in
            await runtime.deleteSessionStreams(sessionID, project: project)
        } ?? nil
    }

    /// Run `body` against the producing runtime holding the project reader lease and the session's
    /// capture claim a turn-boundary capture takes, since `body` writes the session's heads: a
    /// session a transfer or rebuild holds is skipped (nil), never waited for.
    private func withSessionStreamsClaim<T: Sendable>(
        _ sessionID: String, projectUUID: UUID,
        _ body: @escaping @Sendable @MainActor (any HydrangeaDurabilityRuntime) async -> T
    ) async -> T? {
        let transferSessionID = SessionID(rawValue: sessionID)
        let projectLease = await projectMutationFence.tryAcquireReaders(
            projectUUIDs: [projectUUID])
        guard projectLease.projectUUIDs.contains(projectUUID) else {
            await projectMutationFence.releaseReader(projectLease)
            return nil
        }
        let capture = await transferClaimAuthority.acquireDurabilityCapture(
            sessionIDs: [transferSessionID])
        guard capture.sessionIDs.contains(transferSessionID) else {
            await transferClaimAuthority.releaseDurabilityCapture(capture)
            await projectMutationFence.releaseReader(projectLease)
            return nil
        }
        let result = await durabilityRuntimeBox.withProducingRuntime { runtime in
            await body(runtime)
        }
        await transferClaimAuthority.releaseDurabilityCapture(capture)
        await projectMutationFence.releaseReader(projectLease)
        return result
    }

    /// Sessions whose streams in `projectUUID` this device heads and has not deleted — the full
    /// compaction and deletion candidate set, including chats deleted here before deletion retired
    /// their streams, whose heads the chat list no longer names.
    func ownedSessionIDs(projectUUID: UUID) async -> [String] {
        await durabilityRuntimeBox.withRuntime { runtime in
            await runtime.ownedSessionIDs(projectUUID: projectUUID)
        } ?? []
    }
}

private extension HydrangeaDurabilityAnnouncement {
    var hostBroadcast: HostBroadcast {
        switch kind {
        case .head: .hydrangeaHeadAdvanced(head)
        case .lockLedger: .hydrangeaLockLedgerAdvanced(head)
        }
    }
}

private extension HydrangeaGCFullModePolicy.Lifecycle {
    /// The store mirrors the durability inventory's lifecycle vocabulary case for case but cannot
    /// import it — the store file is shared with a package whose core module has no node
    /// dependency — so the crossing happens here, by raw value, as that type's doc comment
    /// prescribes.
    ///
    /// A raw value this build cannot map degrades to `.unknown`, which retires nothing, rather
    /// than to `.active`. The fallback should be unreachable while both enums carry the same three
    /// cases; it is written down anyway because the failure it prevents — a future lifecycle
    /// silently reading as active — is a deletion, and deletions do not get a second chance.
    init(_ lifecycle: HydrangeaRetentionProjectInventory.Lifecycle) {
        self = HydrangeaGCFullModePolicy.Lifecycle(rawValue: lifecycle.rawValue) ?? .unknown
    }
}
