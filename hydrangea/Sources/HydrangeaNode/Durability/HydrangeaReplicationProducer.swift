import Foundation
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
import HydrangeaTransfer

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
        let transport = HydrangeaSyncCoordinator.PeerTransport(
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
            })
        _ = await durability.withRuntime { runtime in
            runtime.activateReplication(transport: transport)
        }
        let stillCurrent = await isCurrent(generationID)
        if !active || !stillCurrent {
            active = false
            _ = await durability.withRuntime { $0.deactivateReplication() }
        }
    }

    func reconcile(_ peers: [MeshPeer]) async {
        guard await beginOperation() else { return }
        defer { finishOperation() }
        let candidates = Self.reconcileCandidates(peers)
        guard await operationIsCurrent() else { return }
        _ = await durability.withRuntime { runtime in
            await runtime.reconcile(peers: candidates)
        }
        guard await operationIsCurrent() else { return }
    }

    func observe(
        _ head: HydrangeaHead, from deviceID: String, peers: [MeshPeer]
    ) async {
        guard await beginOperation() else { return }
        defer { finishOperation() }
        let candidates = peers
            .filter { $0.connected && $0.deviceID != deviceID }
            .map(\.deviceID)
        guard await operationIsCurrent() else { return }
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

extension HydrangeaNode {
    func startDurabilityProducerIfNeeded() async {
        guard durabilityProducerTask == nil else { return }
        do {
            try await durabilityRuntimeBox.installIfNeeded(
                factory: serverDependencies.durabilityRuntimeFactory,
                root: configuration.durabilityStoreRoot,
                escrow: serverDependencies.durabilityEscrow,
                ownerDeviceID: serverDependencies.ownerDeviceIDProvider)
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

        nextDurabilityProducerGenerationID &+= 1
        let epoch = nextDurabilityProducerGenerationID
        activeDurabilityProducerGenerationID = epoch
        await durabilityRuntimeBox.startProducing()
        resolveGarbageCollectionDeadline()
        await activateLockAuthority()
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
        await publishDurabilityDiagnostics(
            state: .running,
            producerGenerationID: epoch,
            replicationGenerationID: currentReplicationGeneration?.generationID,
            lastTickAt: durabilityDiagnosticLastTickAt,
            lastError: nil)
    }

    func stopDurabilityProducer() async {
        await durabilityRuntimeBox.beginStoppingProduction()
        activeDurabilityProducerGenerationID = nil
        durabilityAnnouncementIngress.invalidate()

        let producer = durabilityProducerTask
        durabilityProducerTask = nil
        producer?.cancel()
        await producer?.value
        await durabilityRuntimeBox.drainProducingOperations()

        let pump = durabilityAnnouncementPumpTask
        durabilityAnnouncementPumpTask = nil
        pump?.cancel()
        await pump?.value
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
        let candidates = await delegates.durability.capturableSessions()
        let capture = await transferClaimAuthority.acquireDurabilityCapture(
            sessionIDs: candidates.map { SessionID(rawValue: $0.sessionID) })
        let granted = Set(capture.sessionIDs.map(\.rawValue))
        let sessions = candidates.filter { granted.contains($0.sessionID) }
        let projects = await delegates.durability.projectInputs()
        guard activeDurabilityProducerGenerationID == epoch,
              serverDependencies.ownerDeviceIDProvider.isResolved()
        else {
            await transferClaimAuthority.releaseDurabilityCapture(capture)
            return
        }
        let now = serverDependencies.clock.now()
        let ran = await durabilityRuntimeBox.withProducingRuntime { runtime in
            await runtime.tick(sessions: sessions, projects: projects, now: now)
            return true
        } ?? false
        await transferClaimAuthority.releaseDurabilityCapture(capture)
        guard ran, activeDurabilityProducerGenerationID == epoch else { return }
        durabilityDiagnosticLastTickAt = now
        await publishDurabilityDiagnostics(
            state: .running,
            producerGenerationID: epoch,
            replicationGenerationID: currentReplicationGeneration?.generationID,
            lastTickAt: now,
            lastError: nil)
        await runGarbageCollectionIfDue(epoch: epoch)
    }

    private func runGarbageCollectionIfDue(epoch: UInt64) async {
        resolveGarbageCollectionDeadline()
        guard activeDurabilityProducerGenerationID == epoch,
              let firstEligibleAt = garbageCollectionState.firstEligibleAt
        else { return }
        let now = serverDependencies.clock.now()
        guard now >= firstEligibleAt else { return }

        let inventory = await delegates.durability.retentionInventory()
        guard activeDurabilityProducerGenerationID == epoch,
              serverDependencies.ownerDeviceIDProvider.isResolved()
        else { return }
        let dueRows = inventory.sorted {
            $0.projectUUID.uuidString < $1.projectUUID.uuidString
        }.filter { row in
                guard let lastAttempt = garbageCollectionState.lastAttemptByProject[row.projectUUID]
                else { return true }
                return now.timeIntervalSince(lastAttempt) >= Self.garbageCollectionInterval
            }
        let due: HydrangeaRetentionProjectInventory?
        if let cursor = garbageCollectionState.lastConsideredProjectUUID {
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
        // Advance even for `skippedBusy`: the project remains due and will be retried after the
        // cursor gives every other due project one turn, rather than starving higher UUIDs.
        garbageCollectionState.lastConsideredProjectUUID = due.projectUUID
        garbageCollectionState.reportsByProject[due.projectUUID] = report
        if report.outcome != .skippedBusy {
            garbageCollectionState.lastAttemptByProject[due.projectUUID] = now
        }
        if report.outcome == .completed || report.outcome == .reportOnly {
            garbageCollectionState.diagnosticLastCompletedAt = report.completedAt
        }
        await publishGarbageCollectionDiagnostics(
            fullModePolicy: authorization.status(
                projectUUID: due.projectUUID, fullMode: report.fullMode))
        let eligibleCount = report.manifestFilesEligible + report.shardFilesEligible
            + report.quarantineFilesEligible
        let removedCount = report.manifestFilesRemoved + report.shardFilesRemoved
            + report.quarantineFilesRemoved
        diagnosticsLog.append(
            subsystem: .garbageCollection,
            message: "garbage collection \(report.outcome.rawValue); "
                + "project=\(report.projectUUID.uuidString); "
                + "eligible=\(eligibleCount); removed=\(removedCount); "
                + "failures=\(report.deletionFailures)",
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
        lastError: HydrangeaNodeFailure?
    ) async {
        let snapshot = HydrangeaDurabilityDiagnostics(
            state: state,
            producerGenerationID: producerGenerationID,
            replicationGenerationID: replicationGenerationID,
            lastTickAt: lastTickAt,
            lastError: lastError)
        durabilityDiagnosticSnapshot = snapshot
        await diagnostics.replaceDurabilitySnapshot(snapshot)
        eventsContinuation.yield(.durabilityDiagnosticsChanged(snapshot))
    }

    func durabilityHeads(projectUUID: UUID?) async -> [HydrangeaHead] {
        await durabilityRuntimeBox.withRuntime { runtime in
            await runtime.headsSnapshot(projectUUID: projectUUID)
        } ?? []
    }

    func durabilityManifestBlob(id: String, projectUUID: UUID) async -> Data? {
        await durabilityRuntimeBox.withRuntime { runtime in
            await runtime.manifestBlob(id: id, projectUUID: projectUUID)
        } ?? nil
    }

    func durabilityShardBlob(id: String, projectUUID: UUID) async -> Data? {
        await durabilityRuntimeBox.withRuntime { runtime in
            await runtime.shardBlob(id: id, projectUUID: projectUUID)
        } ?? nil
    }
}

public extension HydrangeaNode {
    /// D8 turn-boundary capture. The node re-queries the complete delegate batch and selects ID.
    func captureDurabilitySession(_ sessionID: String) async {
        let sessions = await delegates.durability.capturableSessions()
        let transferSessionID = SessionID(rawValue: sessionID)
        let capture = await transferClaimAuthority.acquireDurabilityCapture(
            sessionIDs: [transferSessionID])
        guard capture.sessionIDs.contains(transferSessionID) else {
            await transferClaimAuthority.releaseDurabilityCapture(capture)
            return
        }
        let projects = await delegates.durability.projectInputs()
        guard let session = sessions.first(where: { $0.sessionID == sessionID }),
              let project = projects.first(where: { $0.uuid == session.project.uuid })
        else {
            await transferClaimAuthority.releaseDurabilityCapture(capture)
            return
        }
        let canonical = HydrangeaService.SessionInput(
            sessionID: session.sessionID,
            worktreePath: session.worktreePath,
            branch: session.branch,
            baseSHA: session.baseSHA,
            project: project,
            nativeTranscriptURL: session.nativeTranscriptURL,
            backendSessionID: session.backendSessionID)
        _ = await durabilityRuntimeBox.withProducingRuntime { runtime in
            await runtime.tickSession(canonical)
        }
        await transferClaimAuthority.releaseDurabilityCapture(capture)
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
        let capture = await transferClaimAuthority.acquireDurabilityCapture(
            sessionIDs: [transferSessionID])
        guard capture.sessionIDs.contains(transferSessionID) else {
            await transferClaimAuthority.releaseDurabilityCapture(capture)
            return
        }
        // The producing gate, not the plain one: ref deletion isn't an owner-stamping write, but
        // it is a git transaction that must not outlive `stopSyncServer`.
        _ = await durabilityRuntimeBox.withProducingRuntime { runtime in
            await runtime.retireSession(sessionID, repoPath: repoPath)
        }
        await transferClaimAuthority.releaseDurabilityCapture(capture)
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
