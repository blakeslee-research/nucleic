import Foundation
import HydrangeaProjectionStore
import NucleicProjection
import NucleicLiveViews
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaNode

enum NucleicAppRequestCorrelationError: Error, LocalizedError, Sendable, Equatable {
    case timedOut(hostID: String)
    case disconnected(hostID: String)
    case endedBeforeTerminal(hostID: String)
    case terminalBeforeAccepted(hostID: String)

    var errorDescription: String? {
        switch self {
        case .timedOut(let hostID):
            "The command timed out waiting for \(hostID) to finish."
        case .disconnected(let hostID):
            "\(hostID) disconnected before the command finished."
        case .endedBeforeTerminal(let hostID):
            "\(hostID) ended the command reply before reporting a result."
        case .terminalBeforeAccepted(let hostID):
            "\(hostID) reported a command result before accepting the request."
        }
    }
}

/// Correlates the product app-message protocol without imposing RPC semantics on Hydrangea.
/// Registration is an actor operation that completes before the request is sent, so even a fake
/// or loopback peer that answers synchronously cannot beat its waiter into existence.
actor NucleicAppRequestCorrelator {
    struct Key: Hashable, Sendable {
        let hostID: String
        let requestID: String
    }

    typealias Events = AsyncThrowingStream<NucleicAppEventKind, Error>
    private struct Pending {
        let token: UUID
        let continuation: Events.Continuation
        let timeoutTask: Task<Void, Never>
    }
    private var pending: [Key: Pending] = [:]

    func register(hostID: String, requestID: String, timeout: Duration) -> Events {
        let key = Key(hostID: hostID, requestID: requestID)
        if let replaced = pending.removeValue(forKey: key) {
            replaced.timeoutTask.cancel()
            replaced.continuation.finish(throwing: CancellationError())
        }
        let (stream, continuation) = Events.makeStream(bufferingPolicy: .unbounded)
        let token = UUID()
        continuation.onTermination = { [weak self] _ in
            Task { await self?.remove(key, token: token) }
        }
        let timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            await self?.expire(key, token: token)
        }
        pending[key] = Pending(
            token: token, continuation: continuation, timeoutTask: timeoutTask)
        return stream
    }

    func receive(_ event: NucleicAppEvent, from hostID: String) {
        guard let requestID = event.requestID else { return }
        let key = Key(hostID: hostID, requestID: requestID)
        guard let request = pending[key] else { return }
        request.continuation.yield(event.event)
        switch event.event {
        case .completed, .failed:
            pending.removeValue(forKey: key)
            request.timeoutTask.cancel()
            request.continuation.finish()
        case .accepted, .projectionInvalidated, .materializationProgress:
            break
        }
    }

    func cancel(hostID: String, requestID: String, error: Error) {
        let key = Key(hostID: hostID, requestID: requestID)
        guard let request = pending.removeValue(forKey: key) else { return }
        request.timeoutTask.cancel()
        request.continuation.finish(throwing: error)
    }

    func disconnect(hostID: String) {
        let keys = pending.keys.filter { $0.hostID == hostID }
        for key in keys {
            guard let request = pending.removeValue(forKey: key) else { continue }
            request.timeoutTask.cancel()
            request.continuation.finish(
                throwing: NucleicAppRequestCorrelationError.disconnected(hostID: hostID))
        }
    }

    func count(hostID: String? = nil) -> Int {
        guard let hostID else { return pending.count }
        return pending.keys.filter { $0.hostID == hostID }.count
    }

    private func remove(_ key: Key, token: UUID) {
        guard pending[key]?.token == token,
              let request = pending.removeValue(forKey: key)
        else { return }
        request.timeoutTask.cancel()
    }

    private func expire(_ key: Key, token: UUID) {
        guard pending[key]?.token == token,
              let request = pending.removeValue(forKey: key)
        else { return }
        request.continuation.finish(
            throwing: NucleicAppRequestCorrelationError.timedOut(hostID: key.hostID))
    }
}

// MARK: - Unified projection: the viewer half (SDK design §10)
//
// Every host this app renders — this Mac included — is *connected* to one schema-blind row store
// under its real host id, and one product fold turns that store into the rows, projects, worker
// trees and approval buckets the surfaces read. Local is a loopback transport choice, not a
// nullable ownership state (§10.12): the local rows travel exactly the DTO pipeline a peer's do,
// so there is one fold to be right about instead of two that drift.
//
// The store, the fold and the overlays are declared in `AppStore.swift` (Swift has no stored
// properties in extensions); everything that *drives* them lives here.

extension AppStore {

    // MARK: Identity

    /// This Mac's host id in the projection store — the same id it publishes to peers, so a
    /// session's origin key is stable whichever side folded it.
    ///
    /// The live identity can't be read for the first seconds after launch (the node gates the
    /// secret store until its startup import finishes), so the id remembered from the last launch
    /// stands in for it. Only a first launch, or one after a Hydrangea reset, falls through to the
    /// display name — and then rebinds once the real id lands.
    public var projectionLocalHostID: String {
        let cast = castOriginID
        if !cast.isEmpty { return cast }
        if let remembered = sidebarIdentityCache.localHostID { return remembered }
        return syncHostName.isEmpty ? "local" : syncHostName
    }

    var projectionLocalHostLabel: String {
        syncHostName.isEmpty ? "This Mac" : syncHostName
    }

    // MARK: Lifecycle

    /// Start the projection pipeline: the two observer loops and this Mac's loopback connection.
    /// Idempotent, and safe to call from a render path — `AppStore.init` belongs to the owner
    /// half of this file pair, so the viewer starts itself lazily on first use instead.
    public func startUnifiedProjection() {
        projectionEnsureStarted()
    }

    func projectionEnsureStarted() {
        guard projectionObserverTask == nil else { return }

        // `changes()` registers its subscriber synchronously, so taking the streams here (before
        // any await) means no change published between start-up and the first loop iteration can
        // slip past us.
        let rows = projectionStore.changes()
        let content = projectionContentStore.changes()

        // Every store mutation lands here, a peer's streaming included, so it is paced: the
        // sites that know a change is a person's business (approvals, completion, actions)
        // schedule an immediate fold of their own.
        projectionObserverTask = Task { @MainActor [weak self] in
            for await _ in rows {
                self?.projectionScheduleFold(.storeChange)
            }
        }
        projectionContentObserverTask = Task { @MainActor [weak self] in
            for await event in content {
                await self?.projectionApplyContentEvent(event)
            }
        }
        Task { @MainActor [weak self] in
            await self?.projectionConnectLocal()
        }
    }

    /// Connect this Mac to its own store under its real id, then seed it from the same
    /// `sessionSummaries()`/`dashboardSnapshot()` DTOs a peer's first list pull would receive.
    func projectionConnectLocal() async {
        await projectionRebindLocalIfNeeded()
    }

    /// Rebind the loopback the moment this Mac's id moves, rather than on the next local broadcast.
    ///
    /// At launch the projection starts before the node, while the identity secret store is still
    /// closed, so the loopback is seeded under the display-name fallback. The real id lands moments
    /// later (`syncHostName`, then the lease or `.identityResolved`). A lazy rebind left the rows
    /// stranded under the old id until some chat happened to change — and the next peer roster
    /// fold, which reads the new id as "self", forgot that old host outright, emptying the sidebar
    /// indefinitely on an idle Mac. Called from every site that can change `projectionLocalHostID`.
    func projectionRebindLocalIfIdentityMoved() {
        // Not started yet: the initial connect reads whatever the id is by then.
        guard projectionObserverTask != nil else { return }
        // A rebind in flight may have captured the id this change just replaced, so queue a
        // re-check behind it; `projectionRebindLocalIfNeeded` waits for it and then compares.
        guard projectionLocalRebindTask != nil
            || projectionConnectedLocalHostID != projectionLocalHostID
        else { return }
        Task { @MainActor [weak self] in
            await self?.projectionRebindLocalIfNeeded()
        }
    }

    /// The loopback's current (id, generation) pair, rebinding first if this Mac's id has changed
    /// since the last apply. Every local write goes through here rather than reading
    /// `projectionLocalHostID` directly: the id is a moving target until the sync server and the
    /// Hydrangea identity have both resolved, and a write addressed to the previous id is dropped
    /// silently by the store — which is exactly how a loopback goes quietly dead.
    func projectionLocalBinding() async -> (
        hostID: String, connection: HydrangeaProjectionConnectionID
    )? {
        await projectionRebindLocalIfNeeded()
        let hostID = projectionLocalHostID
        guard let connection = await projectionStore.currentConnection(for: hostID) else {
            return nil
        }
        return (hostID, connection)
    }

    /// Connect (or reconnect) the loopback under this Mac's id of the moment. Serialised through
    /// one task: a rebind clears and re-seeds the host's payload, so two of them racing would
    /// leave the store holding whichever seed finished second.
    private func projectionRebindLocalIfNeeded() async {
        if let inFlight = projectionLocalRebindTask { await inFlight.value }
        let hostID = projectionLocalHostID
        guard projectionConnectedLocalHostID != hostID else { return }
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.projectionPerformRebind(to: hostID, token: token)
        }
        projectionLocalRebindToken = token
        projectionLocalRebindTask = task
        await task.value
        guard projectionLocalRebindToken == token else { return }
        projectionLocalRebindTask = nil
        projectionLocalRebindToken = nil
    }

    private func projectionPerformRebind(to hostID: String, token: UUID) async {
        let previous = projectionConnectedLocalHostID
        guard previous != hostID else { return }

        // Keep publishing the old, complete generation while the new id is assembled. Store
        // mutations still produce change notifications, but `projectionPublish` defers them until
        // rows, dashboard, approvals and open content are all ready to swap in one main-actor turn.
        projectionRebindPublicationToken = token

        let capturedSequence = projectionLocalApplicationSequence
        let list = await sessionSummaries()
        let dashboard = await dashboardSnapshot()
        let openSnapshot: (SessionID, SessionSnapshot)?
        if openHostID == nil, let openSessionID,
            let snapshot = await snapshot(
                openSessionID, sinceSeq: nil, includeDescendantApprovals: true)
        {
            openSnapshot = (openSessionID, snapshot)
        } else {
            openSnapshot = nil
        }
        guard projectionLocalRebindToken == token else {
            if projectionRebindPublicationToken == token {
                projectionRebindPublicationToken = nil
                projectionResumeDeferredFold()
            }
            return
        }

        let caps = capabilities
        let info = hostInfo
        let connection = await projectionStore.connect(
            hostID: hostID,
            hostLabel: projectionLocalHostLabel,
            capabilities: caps,
            connectivity: .connected(transport: .lan))
        await projectionStore.setPeerFacets(info.appFacets, for: hostID, connection: connection)
        await projectionStore.replaceSessions(list, for: hostID, connection: connection)
        await projectionStore.setDashboard(dashboard, for: hostID, connection: connection)

        let previousOpenKey = projectionOpenContentKey
        if let (sessionID, snapshot) = openSnapshot {
            let key = HydrangeaSessionContentKey(hostID: hostID, sessionID: sessionID)
            await projectionContentStore.applySnapshot(
                snapshot, for: key, connection: connection)
            await projectionStore.replaceApprovals(
                snapshot.treePendingApprovals ?? snapshot.pendingApprovals,
                for: sessionID, hostID: hostID, connection: connection)
            if let content = await projectionContentStore.content(for: key) {
                projectionOpenContentKey = key
                projectionContentSequence = 0
                openContent = projectionEngine.foldContent(
                    content,
                    for: NucleicProjectionSessionKey(hostID: hostID, sessionID: sessionID))
            }
        }

        // Commit the generation only after every input is present. Drop the old host in the same
        // held publication window so no fold can expose both copies or an empty interval.
        projectionConnections[hostID] = connection
        projectionConnectedLocalHostID = hostID
        if projectionLocalApplicationSequence == capturedSequence {
            projectionLocalWireSummaries = Dictionary(
                list.map { ($0.sessionID, $0) }, uniquingKeysWith: { _, new in new })
        }
        if let previous {
            projectionConnections[previous] = nil
            await projectionStore.forget(hostID: previous)
        }
        projectionLocalReady = true

        if projectionRebindPublicationToken == token {
            // The staged fold goes through the same actor as every other fold (its memo has one
            // owner), and the hold stays up across the hop, so the old generation is still what
            // is published until the assignment below swaps the new one in, in one turn. Nothing
            // else submits while the hold is up; a request already on its way to the actor can
            // still displace this one, so a superseded staged request simply re-stages.
            var staged: (inputs: ProjectionFoldInputs, result: NucleicProjectionFoldActor.Result)?
            while staged == nil {
                let stagedSnapshot = await projectionStore.snapshot()
                guard projectionRebindPublicationToken == token else { return }
                let stagedInputs = ProjectionFoldInputs(
                    snapshot: stagedSnapshot,
                    localHostID: hostID,
                    overlays: projectionOverlaySnapshot(),
                    workerTokenTallies: projectionWorkerTokenTallies())
                let outcome = await projectionSubmitFold(
                    snapshot: stagedSnapshot, inputs: stagedInputs)
                if let result = outcome.result {
                    staged = (stagedInputs, result)
                }
            }
            guard let staged else { return }
            // Settled whether or not it publishes: a superseded caller waiting on an older
            // generation must not wait on a rebind that lost its token.
            defer { projectionSettlePublications(through: staged.result.generation) }
            guard projectionRebindPublicationToken == token else { return }
            projection = staged.result.projection
            // The staged fold is now the newest publication, so a scheduled fold that finds the
            // same inputs is redundant and skips — the same rule `projectionPublish` applies —
            // and any older result still on its way back is stale.
            projectionLastFoldInputs = staged.inputs
            projectionFoldCount += 1
            projectionAcceptedFoldGeneration = max(
                projectionAcceptedFoldGeneration, staged.result.generation)
            // Same turn as the swap above, so the sidebar never shows the new id's projection
            // beside the old id's snapshot.
            refreshSidebarPresentation()
            refreshOpenSessionPresentation()
            projectionRebindPublicationToken = nil
            projectionResumeDeferredFold()
        }

        if let previousOpenKey, previousOpenKey != projectionOpenContentKey {
            await projectionContentStore.close(previousOpenKey)
            projectionEngine.removeContent(
                for: NucleicProjectionSessionKey(
                    hostID: previousOpenKey.hostID,
                    sessionID: previousOpenKey.sessionID))
        }
    }

    /// The current generation for a host, read from the store itself rather than a local cache —
    /// a mutation carrying a stale generation is silently dropped, and the store is the only
    /// authority on which generation is live.
    func projectionConnection(for hostID: String) async -> HydrangeaProjectionConnectionID? {
        await projectionStore.currentConnection(for: hostID)
    }

    // Deliberately no `projectionLocalConnection` shorthand: reading the local generation without
    // rebinding first is how the loopback goes silently dead when this Mac's id resolves late.
    // `projectionLocalBinding()` is the only local entry point.

    // MARK: Folding and publication

    /// Coalesce a burst into one fold. The store publishes `.replaced(snapshot)` per mutation, and
    /// a streaming turn mutates it many times per second; one scheduled fold per main-actor turn
    /// re-reads the newest snapshot, so a burst costs one fold and never folds a stale state.
    /// A publish that arrived while a rebind held publication set `projectionFoldDeferred` and
    /// returned. Once the hold lifts, that fold is owed: schedule it, and let the input
    /// fingerprint decide whether the rebind's own staged fold already covered it.
    private func projectionResumeDeferredFold() {
        guard projectionFoldDeferred else { return }
        projectionFoldDeferred = false
        projectionScheduleFold()
    }

    /// Ask for a fold. Streaming triggers (`.storeChange`, `.summaryStream`) are paced to
    /// `projectionFoldMinimumInterval` (10 a second) from the last fold handed to the actor: the
    /// first in a quiet period goes at once, the rest of a burst merge into one trailing fold of
    /// the newest inputs. The wait is never re-armed by a new request, so a continuous stream still
    /// folds every interval rather than starving. Any other trigger flushes immediately, cutting
    /// a scheduled fold's wait short. Either way the fold runs on `projectionFoldActor`, not here.
    func projectionScheduleFold(_ trigger: NucleicProjectionFoldTrigger = .action) {
        if projectionRebindPublicationToken != nil {
            projectionFoldDeferred = true
            return
        }
        projectionFoldTelemetry.noteRequest(trigger)
        if trigger.flushesImmediately {
            projectionFoldFlushRequested = true
            projectionWakeFoldCadence()
        }
        if projectionFoldScheduled {
            projectionFoldTelemetry.noteCoalesced()
            projectionFoldScheduledTrigger = projectionFoldScheduledTrigger?.merged(with: trigger)
                ?? trigger
            return
        }
        projectionFoldScheduled = true
        projectionFoldScheduledTrigger = trigger
        projectionFoldScheduledAt = ContinuousClock.now
        projectionPendingFoldTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            await self.projectionAwaitFoldCadence()
            // Wait out a full retire backlog while still marked scheduled, so requests arriving
            // meanwhile merge into this one fold instead of each starting a task that waits.
            await ProjectionRetirer.awaitCapacity()
            self.projectionFoldScheduled = false
            self.projectionFoldFlushRequested = false
            let trigger = self.projectionFoldScheduledTrigger ?? .storeChange
            let requestedAt = self.projectionFoldScheduledAt
            self.projectionFoldScheduledTrigger = nil
            self.projectionFoldScheduledAt = nil
            await self.projectionPublish(trigger, requestedAt: requestedAt)
        }
    }

    /// Which trigger a local broadcast's row change is. Only a `.sessionUpdated` that moved
    /// streaming fields alone is paced: one that changes the chat's status or disposition (a turn
    /// completing or failing) or its approval/question counts flushes, measured against the row
    /// on screen, so the sidebar badge and awaiting-approval state never wait out the cadence.
    func projectionFoldTrigger(for event: HostBroadcast) -> NucleicProjectionFoldTrigger {
        switch event {
        case .sessionUpdated(let summary):
            let key = NucleicProjectionSessionKey(
                hostID: projectionConnectedLocalHostID ?? projectionLocalHostID,
                sessionID: summary.sessionID)
            guard let row = projection.sessionRow(key) else { return .action }
            if row.status != summary.status || row.disposition != summary.disposition {
                return .completion
            }
            if row.pendingApprovalCount != summary.pendingApprovalCount
                || row.pendingQuestionCount != summary.pendingQuestionCount
            {
                return .approval
            }
            return .summaryStream
        case .dashboard:
            return .completion
        case .approvalRequested, .approvalResolved:
            return .approval
        default:
            return .action
        }
    }

    /// Sleep out the streaming cadence, unless an immediate trigger arrives meanwhile. A wake
    /// from an earlier sleep only re-runs the check, so stray wakes are harmless.
    private func projectionAwaitFoldCadence() async {
        while !projectionFoldFlushRequested, let last = projectionLastFoldSubmittedAt {
            let remaining = last.advanced(by: projectionFoldMinimumInterval) - ContinuousClock.now
            guard remaining > .zero else { return }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                projectionFoldCadenceWake = continuation
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: remaining)
                    self?.projectionWakeFoldCadence()
                }
            }
        }
    }

    private func projectionWakeFoldCadence() {
        guard let wake = projectionFoldCadenceWake else { return }
        projectionFoldCadenceWake = nil
        wake.resume()
    }

    /// Re-fold the whole store and publish it. `HydrangeaProjectionChange` has one case —
    /// `.replaced` — so the incremental and the whole-snapshot paths are the same fold anyway.
    ///
    /// The main actor only captures the inputs (one store hop, plus the memoised overlays and the
    /// rekeyed tallies) and publishes; the fold runs on `projectionFoldActor`. Returns once a
    /// projection at least as new as this call's inputs is published — this request's own, or,
    /// when a newer request displaced it at the actor, that one's. During a rebind's hold it
    /// returns at once and the staged publication covers it, as before.
    func projectionPublish(
        _ trigger: NucleicProjectionFoldTrigger = .explicit,
        requestedAt: ContinuousClock.Instant? = nil
    ) async {
        guard projectionRebindPublicationToken == nil else {
            projectionFoldDeferred = true
            return
        }
        // Back-pressure from the retire queue: fold no faster than the trees replaced by earlier
        // folds are freed (see `ProjectionRetirer`). Waiting before the snapshot means the fold
        // that follows reads the newest state, and scheduled requests merge meanwhile.
        await ProjectionRetirer.awaitCapacity()
        guard projectionRebindPublicationToken == nil else {
            projectionFoldDeferred = true
            return
        }
        let snapshotStart = ContinuousClock.now
        let snapshot = await projectionStore.snapshot()
        let snapshotDuration = ContinuousClock.now - snapshotStart
        // A rebind may have taken the hold during the hop; its staged fold covers this one.
        guard projectionRebindPublicationToken == nil else {
            projectionFoldDeferred = true
            return
        }
        let inputs = ProjectionFoldInputs(
            snapshot: snapshot,
            localHostID: projectionLocalHostID,
            overlays: projectionOverlaySnapshot(),
            workerTokenTallies: projectionWorkerTokenTallies())
        // The store refuses to bump a host whose rows did not change, so equal inputs mean an
        // equal fold: skip the fold and the publish, instead of folding and then comparing two
        // whole-mesh values — the comparison the `projection` accessors deliberately dropped.
        // Only with nothing in flight, though: a fold of other inputs could still land on top of
        // what is published, and this request is what puts these inputs back.
        guard inputs != projectionLastFoldInputs || projectionFoldsInFlight > 0 else {
            projectionFoldTelemetry.noteSkipped()
            projectionSettlePublications(through: projectionFoldGeneration)
            return
        }
        let pendingAge = requestedAt.map { ContinuousClock.now - $0 }
        let outcome = await projectionSubmitFold(snapshot: snapshot, inputs: inputs)
        guard let result = outcome.result else {
            projectionFoldTelemetry.noteSuperseded()
            return
        }
        let publishStart = ContinuousClock.now
        // Cleared first so only a derive this accept ran is reported: an unchanged or stale result
        // derives nothing, and must not inherit the previous fold's figure.
        sidebarLastDeriveDuration = nil
        let disposition = projectionAcceptFold(result, inputs: inputs)
        if disposition == .published { projectionTrackPeerCompletions() }
        let publishDuration = ContinuousClock.now - publishStart
        let deriveDuration = sidebarLastDeriveDuration
        projectionFoldTelemetry.record(
            NucleicProjectionFoldTelemetry.Publication(
                trigger: trigger, generation: result.generation, disposition: disposition,
                folded: result.folded, queue: result.queueDuration, snapshot: snapshotDuration,
                fold: result.foldDuration, publish: publishDuration,
                foldedOnMainThread: result.foldedOnMainThread, pendingAge: pendingAge,
                coalesced: result.coalesced, derive: deriveDuration),
            now: ContinuousClock.now)
    }

    /// Hand captured inputs to the fold actor under a fresh generation. A superseded request
    /// waits here until a newer generation settles, so every caller returns after publication.
    /// The actor only ever supersedes a request with a newer one, even when the two arrive out
    /// of issue order; were an older one let through instead, this wait would outlive every fold
    /// (a rebind's staged fold, holding publication, would never lift its hold).
    private func projectionSubmitFold(
        snapshot: HydrangeaProjectionSnapshot, inputs: ProjectionFoldInputs
    ) async -> NucleicProjectionFoldActor.Outcome {
        projectionFoldGeneration &+= 1
        let generation = projectionFoldGeneration
        projectionLastFoldSubmittedAt = ContinuousClock.now
        projectionFoldsInFlight += 1
        let outcome = await projectionFoldActor.fold(
            NucleicProjectionFoldActor.Inputs(
                snapshot: snapshot,
                localHostID: inputs.localHostID,
                overlays: inputs.overlays,
                workerTokenTallies: inputs.workerTokenTallies),
            generation: generation)
        projectionFoldsInFlight -= 1
        if case .superseded = outcome {
            await projectionAwaitPublication(of: generation)
        }
        return outcome
    }

    /// Publish a result if it is still current: newer than the last one published, and folded
    /// for this Mac's id of the moment outside any rebind hold. Settles its generation either
    /// way. A result equal to what is published is accepted without an assignment, so nothing
    /// observing `projection` is invalidated for it.
    private func projectionAcceptFold(
        _ result: NucleicProjectionFoldActor.Result, inputs: ProjectionFoldInputs
    ) -> NucleicProjectionFoldTelemetry.Disposition {
        defer { projectionSettlePublications(through: result.generation) }
        if projectionRebindPublicationToken != nil {
            // The staged publication will carry the newer state.
            projectionFoldDeferred = true
            return .stale
        }
        guard result.generation > projectionAcceptedFoldGeneration else { return .stale }
        guard inputs.localHostID == projectionLocalHostID else {
            // The id moved under the fold. A rebind follows and folds again; if none does, this
            // re-fold under the new id is what replaces the dropped one.
            projectionScheduleFold(.rebind)
            return .stale
        }
        projectionAcceptedFoldGeneration = result.generation
        guard inputs != projectionLastFoldInputs else { return .unchanged }
        projectionLastFoldInputs = inputs
        projectionFoldCount += 1
        // The assignment below drops the store's reference to the old tree; when that is the last
        // one, the whole tree is freed right there, on the main thread (63 of 355 main-thread
        // samples in a 1042 hang report). Park the old value in a box first and let a utility
        // queue clear the box: the box, not this frame, is what holds the last reference, so the
        // free happens there whichever side drops its box reference last. The box is built
        // straight from the getter's value (no named local that could outlive the assignment).
        let retiring = ProjectionRetireBox.holding(projection)
        projection = result.projection
        if let retiring { ProjectionRetirer.retire(retiring) }
        // The sidebar's snapshot moves in the same turn as `projection`, and is assigned only if
        // it differs: a fold that changed nothing a sidebar row draws invalidates no sidebar view.
        refreshSidebarPresentation()
        // And the open chat's, under the same rule: a fold that changed nothing that chat draws
        // (a streamed event moves `lastSeq` and `updatedAt`) invalidates no detail view.
        refreshOpenSessionPresentation()
        return .published
    }

    /// Resolve every superseded caller whose generation a settled result now covers.
    private func projectionSettlePublications(through generation: UInt64) {
        guard generation > projectionSettledFoldGeneration else { return }
        projectionSettledFoldGeneration = generation
        var waiting: [(generation: UInt64, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in projectionPublicationWaiters {
            if waiter.generation <= generation {
                waiter.continuation.resume()
            } else {
                waiting.append(waiter)
            }
        }
        projectionPublicationWaiters = waiting
    }

    /// Every generation is either answered by the actor or superseded by a newer one, and the
    /// newest is always answered, so this always resumes.
    private func projectionAwaitPublication(of generation: UInt64) async {
        guard projectionSettledFoldGeneration < generation else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            projectionPublicationWaiters.append((generation, continuation))
        }
    }

    /// The unread dot / unseen wash for peer-owned chats. The owner's own "unseen" flag says the
    /// owner hasn't looked; this Mac's user has their own answer, so it is tracked here: a peer
    /// chat that goes from working to completed while it isn't the open one becomes unseen, and
    /// opening it (or it starting another turn) clears that — the same lifecycle the owner's
    /// `reconcileUnseenCompletion` gives its own chats.
    private func projectionTrackPeerCompletions() {
        let localHostID = projectionLocalHostID
        var observed: [NucleicProjectionSessionKey: Bool] = [:]
        var changed = false
        for row in projection.sessionRows where row.hostID != localHostID {
            let key = row.id
            let completed = row.isCompleted
            observed[key] = completed
            let current = projectionOverlays[key]
            let isOpen = openSessionID == row.sessionID && openHostID == row.hostID
            let becameCompleted = projectionPeerCompletionObserved[key] == false && completed
            let unseen: Bool
            if !completed || isOpen {
                unseen = false
            } else if becameCompleted {
                unseen = true
            } else {
                unseen = current?.unseenCompletion ?? false
            }
            guard unseen != (current?.unseenCompletion ?? false) else { continue }
            projectionOverlays.set(
                NucleicViewerSessionOverlay(
                    unseenCompletion: unseen,
                    completionAcknowledgedAt: current?.completionAcknowledgedAt,
                    keywords: current?.keywords ?? [],
                    answeredApprovalIDs: current?.answeredApprovalIDs ?? []),
                for: key)
            changed = true
        }
        projectionPeerCompletionObserved = observed
        if changed { projectionScheduleFold() }
    }

    /// The user opened a peer chat: whatever it finished while unwatched is now seen.
    func projectionAcknowledgePeerCompletion(sessionID: SessionID, hostID: String) {
        let key = NucleicProjectionSessionKey(hostID: hostID, sessionID: sessionID)
        guard let current = projectionOverlays[key], current.unseenCompletion else { return }
        projectionOverlays.set(
            NucleicViewerSessionOverlay(
                unseenCompletion: false,
                completionAcknowledgedAt: current.completionAcknowledgedAt,
                keywords: current.keywords,
                answeredApprovalIDs: current.answeredApprovalIDs),
            for: key)
        projectionScheduleFold()
    }

    /// Viewer-only state the wire never carries. Sourced from this Mac's own records (which the
    /// owner half writes through `upsertSummary`, not from the projection — so this is a feed,
    /// not a cycle) plus the answered-approval mirror the composer maintains.
    ///
    /// Memoised on its three inputs. Every fold calls this, and it walks every local summary and
    /// re-splits every keyword string to do it — work that only changes when the summaries, the
    /// overlay store or this Mac's id change, none of which a streaming turn touches. The key is
    /// three scalars, so a hit costs a comparison rather than O(sessions) of allocation.
    func projectionOverlaySnapshot() -> NucleicViewerOverlays {
        let hostID = projectionLocalHostID
        let key = ProjectionOverlayCacheKey(
            summariesGeneration: summariesGeneration,
            overlayGeneration: projectionOverlays.generation,
            localHostID: hostID)
        if projectionOverlayCacheKey == key, let cached = projectionOverlayCache { return cached }

        var sessions = projectionOverlays.snapshot.sessions
        for summary in summaries {
            let key = NucleicProjectionSessionKey(hostID: hostID, sessionID: summary.id)
            sessions[key] = NucleicViewerSessionOverlay(
                unseenCompletion: summary.unseenCompletion,
                completionAcknowledgedAt: summary.completionAcknowledgedAt,
                keywords: Self.projectionKeywords(summary.keywords),
                answeredApprovalIDs: sessions[key]?.answeredApprovalIDs ?? [])
        }
        let overlays = NucleicViewerOverlays(sessions: sessions)
        projectionOverlayCacheKey = key
        projectionOverlayCache = overlays
        return overlays
    }

    /// Record the composer's answered-approval set against the open chat's origin key, so the
    /// fold can drop answered-but-in-flight cards for a peer-owned chat the same way it does here.
    func projectionMirrorAnsweredApprovals(_ ids: Set<ApprovalID>) {
        guard let sessionID = openSessionID else { return }
        let key = NucleicProjectionSessionKey(
            hostID: openHostID ?? projectionLocalHostID, sessionID: sessionID)
        var overlay = projectionOverlays.snapshot.sessions[key] ?? NucleicViewerSessionOverlay()
        overlay = NucleicViewerSessionOverlay(
            unseenCompletion: overlay.unseenCompletion,
            completionAcknowledgedAt: overlay.completionAcknowledgedAt,
            keywords: overlay.keywords,
            answeredApprovalIDs: ids)
        projectionOverlays.set(overlay, for: key)
        projectionScheduleFold()
    }

    /// The per-worker token tallies the fold can't derive: the wire carries no usage, so the
    /// supervisor rollup is fed from this Mac's transcript folds (§10, "where the projection
    /// cannot supply an input, keep the existing local source").
    func projectionWorkerTokenTallies() -> [NucleicProjectionSessionKey: Int] {
        let hostID = projectionLocalHostID
        var tallies: [NucleicProjectionSessionKey: Int] = [:]
        for (sessionID, tally) in workerTokenTallies {
            tallies[NucleicProjectionSessionKey(hostID: hostID, sessionID: sessionID)] = tally.tokens
        }
        return tallies
    }

    static func projectionKeywords(_ joined: String?) -> [String] {
        guard let joined, !joined.isEmpty else { return [] }
        return joined.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    // MARK: Loopback — this Mac's own broadcasts, applied to its own host state

    /// Hooked from `broadcast(_:)`, which is the single funnel every peer-facing publication goes
    /// through — so a new broadcast can never forget to update the local store. Assignment to the
    /// tail is synchronous on the main actor; each task waits for its predecessor, making arrival
    /// order identical to application order even though the store hops through actors.
    @discardableResult
    func projectionApplyLocalBroadcast(_ event: HostBroadcast) -> UInt64 {
        projectionEnsureStarted()
        projectionLocalApplicationSequence &+= 1
        let sequence = projectionLocalApplicationSequence

        // This cache is an arrival-order mirror, not an asynchronously applied one. A list is
        // authoritative wholesale state (including deletion), while an update replaces one row.
        switch event {
        case .sessionList(let list):
            projectionLocalWireSummaries = Dictionary(
                list.map { ($0.sessionID, $0) }, uniquingKeysWith: { _, new in new })
        case .sessionUpdated(let summary):
            projectionLocalWireSummaries[summary.sessionID] = summary
        default:
            break
        }

        let predecessor = projectionLocalApplicationTask
        let task = Task { @MainActor [weak self] in
            await predecessor?.value
            guard let self else { return }
            await self.projectionApplyLocalBroadcastInOrder(event, sequence: sequence)
        }
        projectionLocalApplicationTask = task
        return sequence
    }

    /// Wait through the task that owns `sequence`. Capturing the current tail before the await
    /// deliberately does not wait for unrelated broadcasts enqueued later.
    ///
    /// Then publish. Application no longer implies publication — a loopback apply schedules a
    /// paced fold instead of folding inline — and the awaitable form of this
    /// (`broadcastSessionListChangedAndWait`) promises callers that the fold has published the
    /// revision, not merely that the store holds it. So it flushes rather than awaiting the
    /// scheduled task, which may be sleeping out the streaming cadence: `projectionPublish`
    /// captures a snapshot taken after the application and returns only once a projection at
    /// least that new is published (or found already published). The publish is outside the
    /// early return above for the same reason: an already-applied sequence can still have its
    /// publish pending.
    func projectionAwaitLocalApplication(_ sequence: UInt64) async {
        if projectionLocalAppliedSequence < sequence {
            let task = projectionLocalApplicationTask
            await task?.value
        }
        await projectionPublish(.waiter)
    }

    private func projectionApplyLocalBroadcastInOrder(
        _ event: HostBroadcast, sequence: UInt64
    ) async {
        var changesRows = false
        switch event {
        case .sessionList(let list):
            await projectionApplyLocalSessions(list)
            changesRows = true

        case .sessionUpdated(let summary):
            await projectionApplyLocalSession(summary)
            changesRows = true

        case .dashboard(let dashboard):
            await projectionApplyLocalDashboard(dashboard)
            changesRows = true

        case .events(let sessionID, let events):
            await projectionApplyLocalContent(sessionID) { store, key, connection in
                await store.appendEvents(events, for: key, connection: connection)
            }

        case .toolSummaries(let sessionID, let lines):
            let map = Dictionary(lines.map { ($0.toolCallID, $0.line) }, uniquingKeysWith: { _, l in l })
            await projectionApplyLocalContent(sessionID) { store, key, connection in
                await store.applyToolSummaries(map, for: key, connection: connection)
            }

        case .transcriptReverted(let sessionID, let throughSeq, let revertEpoch):
            await projectionApplyLocalContent(sessionID) { store, key, connection in
                let held = await store.content(for: key)?.revertEpoch ?? 0
                await store.applyRevert(
                    toEpoch: revertEpoch ?? held, cursor: throughSeq,
                    for: key, connection: connection)
            }

        case .approvalRequested(let approval):
            await projectionRefreshLocalApprovals(for: approval.sessionID)
            changesRows = true

        case .approvalResolved(let resolved):
            // `ApprovalResolved` carries no session id, and the store's resolve is host-wide by
            // design — an approval id is unique within a host, so this is exact, not a widening.
            guard let binding = await projectionLocalBinding() else { break }
            await projectionStore.resolveApproval(
                resolved.id, for: binding.hostID, connection: binding.connection)
            changesRows = true

        case .macPairRequested, .macPairResolved, .casts, .settings, .intelligenceCatalog,
             .hydrangeaHeadAdvanced, .hydrangeaLockLedgerAdvanced, .hydrangeaStorageChanged:
            // Nothing the product fold reads: pairing and cast traffic are their own surfaces, and
            // the two Hydrangea heads are storage-layer replication signals (a manifest, a lock
            // ledger tip) that reach the projection, when they matter at all, as the *folded*
            // session/lock state a later `.sessionList` or `refreshMeshLockFold()` carries.
            break
        }

        projectionLocalAppliedSequence = max(projectionLocalAppliedSequence, sequence)
        // Scheduled, not inline. These events arrive one per row change — a streaming turn emits
        // `.sessionUpdated` several times a second, and a mesh-wide `.sessionList` once per peer —
        // and folding inline meant one whole-mesh fold per event with no chance to coalesce. A
        // streaming `.sessionUpdated` is paced (at most 10 folds a second, newest inputs); one
        // that completes a turn or moves an approval count, and every other row change, flushes
        // at once. `projectionAwaitLocalApplication` publishes before returning, so the awaitable
        // broadcast still does not return before its rows are published.
        if changesRows { projectionScheduleFold(projectionFoldTrigger(for: event)) }
    }

    private func projectionApplyLocalSessions(_ list: [WireSessionSummary]) async {
        guard let binding = await projectionLocalBinding() else { return }
        await projectionStore.replaceSessions(
            list, for: binding.hostID, connection: binding.connection)
        projectionLocalReady = true
    }

    private func projectionApplyLocalSession(_ summary: WireSessionSummary) async {
        guard let binding = await projectionLocalBinding() else { return }
        await projectionStore.upsertSession(
            summary, for: binding.hostID, connection: binding.connection)
    }

    private func projectionApplyLocalDashboard(_ dashboard: DashboardSnapshot) async {
        guard let binding = await projectionLocalBinding() else { return }
        await projectionStore.setDashboard(
            dashboard, for: binding.hostID, connection: binding.connection)
    }

    /// Feed one mutation to the local transcript key — but only while that chat is the one open.
    /// The content store drops batches for keys nobody opened, so this is a cheap no-op otherwise.
    private func projectionApplyLocalContent(
        _ sessionID: SessionID,
        _ body: @escaping @Sendable (HydrangeaSessionContentStore, HydrangeaSessionContentKey,
            HydrangeaProjectionConnectionID) async -> Void
    ) async {
        let key = HydrangeaSessionContentKey(hostID: projectionLocalHostID, sessionID: sessionID)
        guard projectionOpenContentKey == key else { return }
        guard let binding = await projectionLocalBinding(), binding.hostID == key.hostID else {
            return
        }
        await body(projectionContentStore, key, binding.connection)
    }

    /// One `sessionSummaries()`/`dashboardSnapshot()` pull, converging the local host state
    /// against the same DTOs a peer's list pull would serve.
    func projectionRefreshLocalList() async {
        guard let binding = await projectionLocalBinding() else { return }
        await projectionSeedLocal(hostID: binding.hostID, connection: binding.connection)
    }

    /// The pull itself, against an already-resolved binding — a rebind seeds through this directly,
    /// so it never re-enters the rebind it is in the middle of.
    private func projectionSeedLocal(
        hostID: String, connection: HydrangeaProjectionConnectionID
    ) async {
        // A full pull may suspend in the database. If a newer upsert has already folded by the
        // time it returns, this snapshot is stale and must not replace it. A newer broadcast that
        // is merely queued is safe: the replacement enters the store first and the FIFO upsert
        // follows it. Startup/rebind callers retry on their next explicit refresh if this loses
        // the fence; there is intentionally no periodic timer.
        let capturedSequence = projectionLocalApplicationSequence
        let list = await sessionSummaries()
        if projectionLocalAppliedSequence <= capturedSequence {
            if projectionLocalApplicationSequence == capturedSequence {
                projectionLocalWireSummaries = Dictionary(
                    list.map { ($0.sessionID, $0) }, uniquingKeysWith: { _, new in new })
            }
            await projectionStore.replaceSessions(list, for: hostID, connection: connection)
        }
        let dashboard = await dashboardSnapshot()
        if projectionLocalAppliedSequence <= capturedSequence {
            await projectionStore.setDashboard(dashboard, for: hostID, connection: connection)
        }
        projectionLocalReady = true
        await projectionPublish()
    }

    /// Refresh one local chat's approval bucket from the *presented* set — the very
    /// `treePendingApprovals` DTO the snapshot serves a peer, so the composer here and a phone
    /// rendering the same chat agree card for card (§10.5).
    func projectionRefreshLocalApprovals(for sessionID: SessionID) async {
        guard let binding = await projectionLocalBinding() else { return }
        let presented: [ApprovalRequest]
        // `sinceSeq: .max` asks for no transcript tail — this pull is only after the approval set.
        if let snapshot = await snapshot(
            sessionID, sinceSeq: UInt64.max, includeDescendantApprovals: true) {
            presented = snapshot.treePendingApprovals ?? snapshot.pendingApprovals
        } else {
            presented = await pendingApprovals(for: sessionID)
        }
        await projectionStore.replaceApprovals(
            presented, for: sessionID, hostID: binding.hostID, connection: binding.connection)
    }

    // MARK: Loopback — the open local transcript

    /// Open (or re-open) the content key for a chat this Mac owns, seeded from the same
    /// `SessionSnapshot` DTO a subscribing peer receives. `applySnapshot` is what *opens* a key,
    /// so until this lands the append/tool-summary/revert arms above are deliberately inert.
    func projectionOpenLocalContent(_ sessionID: SessionID) async {
        guard let binding = await projectionLocalBinding() else { return }
        let key = HydrangeaSessionContentKey(hostID: binding.hostID, sessionID: sessionID)
        projectionSetOpenContentKey(key)
        guard let snapshot = await snapshot(
            sessionID, sinceSeq: nil, includeDescendantApprovals: true) else { return }
        // The selection can move while that snapshot is being built; re-opening a key the user
        // already navigated away from would leave the store folding the wrong transcript.
        guard projectionOpenContentKey == key else { return }
        await projectionContentStore.applySnapshot(
            snapshot, for: key, connection: binding.connection)
        await projectionStore.replaceApprovals(
            snapshot.treePendingApprovals ?? snapshot.pendingApprovals,
            for: sessionID, hostID: binding.hostID, connection: binding.connection)
    }

    /// Aim the content store at the chat that is open right now, whatever its origin. Called from
    /// the one selection path (`openSessionID.didSet`) and again from `openRemoteSession` once the
    /// owner is known, so both entries converge on the same key.
    func projectionRetargetOpenContent() {
        guard let sessionID = openSessionID else {
            projectionSetOpenContentKey(nil)
            return
        }
        if let hostID = openHostID {
            projectionOpenRemoteContent(sessionID, on: hostID)
            return
        }
        projectionSetOpenContentKey(
            HydrangeaSessionContentKey(hostID: projectionLocalHostID, sessionID: sessionID))
        Task { @MainActor [weak self] in await self?.projectionOpenLocalContent(sessionID) }
    }

    /// Point the content store at one transcript, closing whatever was open. Switching chats must
    /// close the old key or its owner keeps paying to fold a transcript nobody is looking at.
    func projectionSetOpenContentKey(_ key: HydrangeaSessionContentKey?) {
        let previous = projectionOpenContentKey
        guard previous != key else { return }
        projectionOpenContentKey = key
        openContent = nil
        projectionContentSequence = 0
        if let previous {
            let store = projectionContentStore
            let engine = projectionEngine
            Task {
                await store.close(previous)
                engine.removeContent(
                    for: NucleicProjectionSessionKey(
                        hostID: previous.hostID, sessionID: previous.sessionID))
            }
        }
    }

    // MARK: Content-store observation

    func projectionApplyContentEvent(_ event: HydrangeaSessionContentEvent) async {
        let expected = projectionContentSequence &+ 1
        let gapped = projectionContentSequence != 0 && event.sequence != expected
        projectionContentSequence = event.sequence

        switch event.change {
        case .cleared(let key):
            guard key == projectionOpenContentKey else { return }
            openContent = nil

        case .updated(let key, let content):
            guard key == projectionOpenContentKey else { return }
            let foldKey = NucleicProjectionSessionKey(
                hostID: key.hostID, sessionID: key.sessionID)
            // The store's buffer is bounded: a sequence that jumped means events were dropped, so
            // the incremental fold's cache is behind and only a re-read can be trusted.
            let value = gapped ? await projectionContentStore.content(for: key) : content
            guard let value else { return }
            openContent = projectionEngine.foldContent(value, for: foldKey)
        }
    }

    // MARK: Peers

    /// Apply one mesh presence roster to the store: connectivity, capabilities, the opaque product
    /// facets readiness is decided on, the session list and the dashboard. `meshPeers` stays
    /// populated for its remaining readers, but no surface derives a session *row* from it now.
    func projectionFoldPeers(
        _ peers: [PeerClient.PeerPresence], transportGeneration: UInt64? = nil
    ) async {
        projectionEnsureStarted()
        let selfHostID = projectionLocalHostID
        // This Mac's rows live under the id the loopback is *connected* under, which trails
        // `projectionLocalHostID` until the rebind commits. Both are self: forgetting the connected
        // one because the roster doesn't list it would wipe every local row until the next rebind.
        let selfHostIDs = Set([selfHostID, projectionConnectedLocalHostID].compactMap { $0 })
        var seen = selfHostIDs
        projectionRebindLocalIfIdentityMoved()

        for peer in peers {
            let hostID = peer.deviceID
            guard !hostID.isEmpty, !selfHostIDs.contains(hostID) else { continue }
            seen.insert(hostID)

            let label = peer.label.isEmpty ? hostID : peer.label
            let capabilities = Self.projectionCapabilities(of: peer)
            let existing = await projectionStore.host(hostID)
            let current = await projectionStore.currentConnection(for: hostID)
            let generationChanged: Bool
            if let transportGeneration,
                let previousGeneration = projectionPeerTransportGenerations[hostID]
            {
                generationChanged = previousGeneration != transportGeneration
            } else {
                generationChanged = false
            }

            // A disconnected generation owns no payload and no outstanding product requests.
            // Retiring its row/content tokens here is what makes reconnect mint a fresh store
            // generation instead of reviving the old socket's authority.
            guard peer.connected else {
                if let current {
                    // A Mac that just dropped keeps its last-known rows for the sidebar's
                    // reconnect grace, marked stale (`.connecting` — never update-required, whose
                    // capabilities it keeps), so a transport blip is a spinner and not a wipe. The
                    // socket's authority still dies now; a redial mints a fresh generation over
                    // the held rows. Once the grace lapses it drops as before. A host that left the
                    // roster is not here at all: the loop below forgets it immediately.
                    let graceLeft = SidebarMeshStatus.graceRemaining(
                        missingSince: meshPeerMissingSince[hostID], now: Date())
                    if case .ready? = existing?.availability, let graceLeft {
                        if case .connected? = existing?.connectivity {
                            await projectionContentStore.disconnect(
                                hostID: hostID, connection: current)
                            await projectionStore.setConnectivity(
                                .connecting, for: hostID, connection: current)
                            projectionScheduleStalePeerExpiry(after: graceLeft)
                        }
                    } else {
                        await projectionStore.disconnect(hostID: hostID, connection: current)
                        await projectionContentStore.disconnect(
                            hostID: hostID, connection: current)
                    }
                }
                projectionConnections[hostID] = nil
                if let transportGeneration {
                    projectionPeerTransportGenerations[hostID] = transportGeneration
                }
                await projectionAppRequestCorrelator.disconnect(hostID: hostID)
                continue
            }

            let connectivity = HydrangeaProjectionConnectivity.connected(
                transport: peer.transport ?? .lan)
            let wasConnected: Bool
            if case .connected? = existing?.connectivity { wasConnected = true } else {
                wasConnected = false
            }
            // Rows held through the grace (see the disconnect branch above) are the previous
            // generation's last-known state; the new generation takes them over until the fresh
            // snapshot below replaces them, so a quick redial never blanks the sidebar.
            let heldThroughGrace: Bool
            if case .connecting? = existing?.connectivity { heldThroughGrace = true } else {
                heldThroughGrace = false
            }

            // `connect()` clears payload and mints the stale-write fence. Reuse is valid only
            // within one continuously-connected transport generation with unchanged identity
            // metadata; disconnected→connected and node-generation changes always reconnect.
            let connection: HydrangeaProjectionConnectionID
            if let current, wasConnected, !generationChanged,
                existing?.capabilities == capabilities, existing?.hostLabel == label
            {
                await projectionStore.setConnectivity(
                    connectivity, for: hostID, connection: current)
                connection = current
            } else {
                if let current {
                    await projectionContentStore.disconnect(hostID: hostID, connection: current)
                }
                connection = await projectionStore.connect(
                    hostID: hostID, hostLabel: label,
                    capabilities: capabilities, connectivity: connectivity,
                    retainingPayload: heldThroughGrace)
            }
            projectionConnections[hostID] = connection
            if let transportGeneration {
                projectionPeerTransportGenerations[hostID] = transportGeneration
            }

            await projectionStore.setPeerFacets(peer.appFacets, for: hostID, connection: connection)
            await projectionStore.replaceSessions(
                peer.sessions, for: hostID, connection: connection)
            await projectionStore.setDashboard(
                peer.dashboard, for: hostID, connection: connection)
        }

        // A host that left the roster entirely leaves with its rows — forgetting it is what makes
        // "a peer's rows disappear with the peer" a property of the store rather than of a filter
        // every reader has to remember.
        for host in await projectionStore.snapshot().hosts where !seen.contains(host.id) {
            if let connection = await projectionStore.currentConnection(for: host.id) {
                await projectionContentStore.disconnect(
                    hostID: host.id, connection: connection)
            }
            await projectionStore.forget(hostID: host.id)
            projectionConnections[host.id] = nil
            projectionPeerTransportGenerations[host.id] = nil
            await projectionAppRequestCorrelator.disconnect(hostID: host.id)
        }
    }

    /// Arm the one-shot that ends a dropped peer's reconnect grace even if no other roster change
    /// folds in the meantime. Idempotent by construction: it re-checks every condition when it
    /// fires, so a peer that came back — or dropped again with a fresh window — is left alone.
    func projectionScheduleStalePeerExpiry(after grace: TimeInterval) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0, grace) + 0.05))
            await self?.projectionExpireStalePeers()
        }
    }

    /// Drop the rows of every peer whose reconnect grace has lapsed without it coming back — what
    /// `projectionFoldPeers` would do for a disconnected peer past its window, runnable without a
    /// roster change to trigger it.
    func projectionExpireStalePeers() async {
        let now = Date()
        let connected = Set(meshPeers.lazy.filter(\.connected).map(\.deviceID))
        var cameBack = false
        for host in await projectionStore.snapshot().hosts {
            guard case .connecting = host.connectivity else { continue }
            guard !connected.contains(host.id) else { continue }
            guard
                SidebarMeshStatus.graceRemaining(
                    missingSince: meshPeerMissingSince[host.id], now: now) == nil,
                let connection = await projectionStore.currentConnection(for: host.id)
            else { continue }
            await projectionStore.disconnect(hostID: host.id, connection: connection)
            await projectionContentStore.disconnect(hostID: host.id, connection: connection)
            if meshPeers.contains(where: { $0.deviceID == host.id && $0.connected }) {
                cameBack = true
            }
        }
        // A redial that folded in between the snapshot and the disconnect would have its fresh
        // generation retired along with the stale one; re-fold the roster to restore it.
        if cameBack { await projectionFoldPeers(meshPeers) }
    }

    /// Rebuild a peer's `WireCapabilities` from the presence card. Everything the memberwise init
    /// doesn't take defaults to `false`, so this carries exactly what the peer advertised.
    static func projectionCapabilities(of peer: PeerClient.PeerPresence) -> WireCapabilities {
        WireCapabilities(
            // A presence card carries only the mesh capability bits; the rest of the wire card is
            // a *client's* affordances, which nothing on the viewer path reads.
            canModifyToolInput: false, allowAlwaysScopes: [],
            canReceiveSessionTransfer: peer.canReceiveSessionTransfer,
            canAcknowledgeDispatch: peer.canAcknowledgeDispatch,
            canResolveProcessStall: peer.canResolveProcessStall,
            canTransferOnRequest: peer.canTransferOnRequest,
            canRouteIntelligence: peer.canRouteIntelligence,
            canStartChatDirect: peer.canStartChatDirect,
            canSkipToolCall: peer.canSkipToolCall,
            canRevertSession: peer.canRevertSession,
            canStopBackgroundWatches: peer.canStopBackgroundWatches,
            canReleaseLocks: peer.canReleaseLocks,
            canServeTreeApprovals: peer.canServeTreeApprovals,
            canRouteAppMessages: peer.canRouteAppMessages,
            canServeUnifiedProjection: peer.canServeUnifiedProjection)
    }

    // MARK: The open remote subscription's content and approvals

    func projectionOpenRemoteContent(_ sessionID: SessionID, on hostID: String) {
        projectionSetOpenContentKey(
            HydrangeaSessionContentKey(hostID: hostID, sessionID: sessionID))
    }

    /// Seed the content store from this Mac's on-disk transcript mirror, so a remote open that
    /// resumes at `sinceSeq` (the owner then replays only the gap) still folds the *whole* history
    /// rather than the tail. `applySnapshot` merges rather than replaces, so the owner's real
    /// snapshot lands on top of this without losing either side.
    func projectionSeedRemoteContent(
        _ events: [AgentEvent], summary: WireSessionSummary, on hostID: String
    ) async {
        guard !events.isEmpty, let connection = await projectionConnection(for: hostID) else {
            return
        }
        let key = HydrangeaSessionContentKey(hostID: hostID, sessionID: summary.sessionID)
        let seed = SessionSnapshot(
            summary: summary, recentEvents: events, pendingApprovals: [],
            cursor: events.last?.seq ?? 0)
        await projectionContentStore.applySnapshot(seed, for: key, connection: connection)
    }

    func projectionApplyRemoteSnapshot(
        _ snapshot: SessionSnapshot, _ sessionID: SessionID, on hostID: String
    ) async {
        guard let connection = await projectionConnection(for: hostID) else { return }
        let key = HydrangeaSessionContentKey(hostID: hostID, sessionID: sessionID)
        await projectionContentStore.applySnapshot(snapshot, for: key, connection: connection)
        await projectionStore.replaceApprovals(
            snapshot.treePendingApprovals ?? snapshot.pendingApprovals,
            for: sessionID, hostID: hostID, connection: connection)
    }

    func projectionApplyRemoteEvents(
        _ events: [AgentEvent], _ sessionID: SessionID, on hostID: String
    ) async {
        guard let connection = await projectionConnection(for: hostID) else { return }
        await projectionContentStore.appendEvents(
            events,
            for: HydrangeaSessionContentKey(hostID: hostID, sessionID: sessionID),
            connection: connection)
    }

    func projectionApplyRemoteToolSummaries(
        _ lines: [ToolSummaryLine], _ sessionID: SessionID, on hostID: String
    ) async {
        guard let connection = await projectionConnection(for: hostID) else { return }
        let map = Dictionary(lines.map { ($0.toolCallID, $0.line) }, uniquingKeysWith: { _, l in l })
        await projectionContentStore.applyToolSummaries(
            map,
            for: HydrangeaSessionContentKey(hostID: hostID, sessionID: sessionID),
            connection: connection)
    }

    /// The remote revert arm carries a cursor but no epoch (`RemoteSessionUpdate.reverted`), so the
    /// epoch is taken from the owner's advertised summary and falls back to the epoch already held.
    func projectionApplyRemoteRevert(
        throughSeq: UInt64, _ sessionID: SessionID, on hostID: String
    ) async {
        guard let connection = await projectionConnection(for: hostID) else { return }
        let key = HydrangeaSessionContentKey(hostID: hostID, sessionID: sessionID)
        let advertised = meshPeers.first { $0.deviceID == hostID }?
            .sessions.first { $0.sessionID == sessionID }?.revertEpoch
        let held = await projectionContentStore.content(for: key)?.revertEpoch ?? 0
        await projectionContentStore.applyRevert(
            toEpoch: advertised ?? held, cursor: throughSeq, for: key, connection: connection)
    }

    func projectionApplyRemoteApproval(
        _ approval: ApprovalRequest, _ sessionID: SessionID, on hostID: String
    ) async {
        guard let connection = await projectionConnection(for: hostID) else { return }
        await projectionStore.upsertApproval(
            approval, for: sessionID, hostID: hostID, connection: connection)
    }

    func projectionApplyRemoteApprovalResolved(
        _ resolved: ApprovalResolved, on hostID: String
    ) async {
        guard let connection = await projectionConnection(for: hostID) else { return }
        await projectionStore.resolveApproval(resolved.id, for: hostID, connection: connection)
    }

    func projectionCloseRemoteSubscription(_ sessionID: SessionID, on hostID: String) async {
        guard let connection = await projectionConnection(for: hostID) else { return }
        await projectionStore.clearApprovals(
            for: sessionID, hostID: hostID, connection: connection)
    }

    // MARK: Projection-backed reads

    /// The published projection's local key is the read key. This matters from the instant the
    /// identity source changes — before the rebind task has even entered and raised its publication
    /// hold — until the staged generation swaps in. Before the first fold, use the live identity.
    private var projectionReadLocalHostID: String {
        if projectionLocalReady, !projection.localHostID.isEmpty {
            return projection.localHostID
        }
        return projectionLocalHostID
    }

    /// The open chat's origin-qualified key in the projection: a peer's chat under its owner, one
    /// of this Mac's under the published projection's local id.
    var openProjectionKey: NucleicProjectionSessionKey? {
        guard let sessionID = openSessionID else { return nil }
        return NucleicProjectionSessionKey(
            hostID: openHostID ?? projectionReadLocalHostID, sessionID: sessionID)
    }

    /// The open chat's folded projection — its row, project, worker tree and presented approvals,
    /// origin-qualified so a peer-owned chat resolves exactly like a local one.
    ///
    /// For code that is not a view. It reads the whole `projection`, which every fold replaces, so
    /// a view that reads it is invalidated once per fold: views read `openSessionPresentation`
    /// (and the Workers panel `openSessionWorkers`) instead, see `AppStore+OpenSessionPresentation`.
    public var openProjection: NucleicOpenSessionProjection? {
        guard let key = openProjectionKey else { return nil }
        return projection.openSessions[key]
    }

    /// Whether the projection can answer for this Mac yet. Until the loopback has folded a session
    /// list once, the projection-backed accessors fall back to the local records they always read,
    /// so the first frame after launch isn't an empty sidebar.
    var projectionAnswers: Bool { projectionLocalReady }

    /// Every row the mesh currently projects — this Mac's and every ready peer's. A peer that
    /// fails the §10.7 readiness gate contributes none (see `projection.updateRequiredEntries`).
    public var projectionRows: [NucleicSessionRow] { projection.sessionRows }

    /// The rows of one project, whatever host owns it, in the shared sidebar order.
    public func projectionRows(for project: ProjectSummary) -> [NucleicSessionRow] {
        let key = ProjectionBridgeProjectKey(projectID: project.id, hostID: project.hostID)
        projectionBridgeRefreshEpoch()
        if let cached = projectionBridgeProjectRows[key] { return cached }
        let hostID = project.hostID
        let rows = projection.sessionRows
            .filter { row in
                guard row.projectID == project.id else { return false }
                guard let hostID else { return true }   // a local project folds mesh rows in
                return row.hostID == hostID
            }
            .sorted(by: NucleicProjectProjection.sidebarOrder)
        projectionBridgeProjectRows[key] = rows
        return rows
    }

    /// The worker rows of one lineage, oldest first — the Workers panel's list.
    public func projectionWorkerRows(for sessionID: SessionID, on hostID: String? = nil) -> [NucleicSessionRow] {
        let host = hostID ?? projectionReadLocalHostID
        let key = NucleicProjectionSessionKey(hostID: host, sessionID: sessionID)
        guard let tree = projection.workerTrees[key] else { return [] }
        return tree.workers.map(\.row)
    }

    /// Whether a host is admitted by the two-part readiness gate (§10.7). Unknown is not ready:
    /// movement and dispatch fail closed until both capabilities have been positively observed.
    public func projectionHostIsReady(_ hostID: String) -> Bool {
        guard let host = projection.hosts.first(where: { $0.id == hostID }) else { return false }
        return host.isReady
    }

    /// The hosts the viewer is hard-blocking behind an "Update Nucleic on <Mac>" row.
    public var projectionUpdateRequired: [NucleicUpdateRequiredEntry] {
        projection.updateRequiredEntries
    }

    // MARK: Bridged reads (the SwiftUI step still speaks `SessionSummary`)
    //
    // Every read below is called from a view body — once per project section, per sidebar pass —
    // and each one scans the whole mesh, sorts the survivors and allocates a `SessionSummary` per
    // row. With a dozen projects and a few hundred mesh rows that is the sidebar's dominant cost,
    // and every call in a pass returns the same answer: the results are a pure function of the
    // published projection plus, for the two that read this Mac's own records, `summaries`. So they
    // are memoised per publication — see `ProjectionBridgeEpoch`.

    /// Drop the memos when their epoch passes. Called at the top of each memoised read rather than
    /// from the publisher, so the invalidation cannot be forgotten by a new publication path: a
    /// counter this doesn't recognise is a miss, and a miss re-derives.
    private func projectionBridgeRefreshEpoch() {
        let epoch = ProjectionBridgeEpoch(
            foldCount: projectionFoldCount,
            summariesGeneration: summariesGeneration,
            meshNamingGeneration: meshNamingGeneration,
            localHostID: projectionLocalHostID)
        guard projectionBridgeEpoch != epoch else { return }
        projectionBridgeEpoch = epoch
        projectionBridgeProjectRows.removeAll(keepingCapacity: true)
        projectionBridgeProjectSummaries.removeAll(keepingCapacity: true)
        projectionBridgeLocalProjectSummaries.removeAll(keepingCapacity: true)
        projectionBridgeSessionPools.removeAll(keepingCapacity: true)
        projectionBridgeRecentRows = nil
        projectionBridgeRecentSummaries = nil
        projectionBridgeRemoteSummaries = nil
    }

    func projectionSummaries(for project: ProjectSummary) -> [SessionSummary]? {
        guard projectionAnswers else { return nil }
        let key = ProjectionBridgeProjectKey(projectID: project.id, hostID: project.hostID)
        projectionBridgeRefreshEpoch()
        if let cached = projectionBridgeProjectSummaries[key] { return cached }
        let local = projectionLocalHostID
        let bridged = projectionRows(for: project).map {
            SessionSummary(row: $0, localHostID: local)
        }
        projectionBridgeProjectSummaries[key] = bridged
        return bridged
    }

    func projectionSummaries(
        forProjectID projectID: ProjectID, includingArchived: Bool = false
    ) -> [SessionSummary]? {
        guard projectionAnswers else { return nil }
        let key = ProjectionBridgeLocalProjectKey(
            projectID: projectID, includingArchived: includingArchived)
        projectionBridgeRefreshEpoch()
        if let cached = projectionBridgeLocalProjectSummaries[key] { return cached }
        let local = projectionLocalHostID
        let bridged = projection.sessionRows
            .filter { row in
                row.hostID == local && row.projectID == projectID
                    && (includingArchived || !row.archived)
            }
            .sorted(by: NucleicProjectProjection.sidebarOrder)
            .map { SessionSummary(row: $0, localHostID: local) }
        projectionBridgeLocalProjectSummaries[key] = bridged
        return bridged
    }

    /// The whole pool a project's sidebar section draws from, folded once across origins: this
    /// Mac's rows, every peer row that maps onto the same local project, and the cloud-runner rows
    /// the caller passes in (their mirror bookkeeping is local-only, so it can't come from the
    /// fold). A remote project's section is just that host's rows. Deduped by session id with the
    /// later origin winning, matching the dictionary fold this replaces.
    ///
    /// Memoised like its siblings, and the reason the epoch carries `meshNamingGeneration`: the
    /// local-project branch resolves every peer row against every local project, so the sidebar paid
    /// O(projects × mesh rows) per pass to answer the same question for each section. `cloud` is a
    /// closure, not an array, so a memo hit also skips deriving it — it is the caller's own walk of
    /// the cloud mirror and the connected runners' lists, and it reads only state the naming
    /// generation covers, which is why it does not have to appear in the key.
    func projectionSessionPool(
        of project: ProjectSummary, cloud: () -> [SessionSummary]
    ) -> [SessionSummary]? {
        guard projectionAnswers else { return nil }
        let key = ProjectionBridgeProjectKey(projectID: project.id, hostID: project.hostID)
        projectionBridgeRefreshEpoch()
        if let cached = projectionBridgeSessionPools[key] { return cached }
        let pool = projectionSessionPoolUncached(of: project, cloud: cloud())
        projectionBridgeSessionPools[key] = pool
        return pool
    }

    private func projectionSessionPoolUncached(
        of project: ProjectSummary, cloud: [SessionSummary]
    ) -> [SessionSummary] {
        let local = projectionLocalHostID

        if let hostID = project.hostID {
            return projection.sessionRows
                .filter { $0.hostID == hostID && $0.projectID == project.id }
                .map { SessionSummary(row: $0, localHostID: local) }
        }

        var folded: [SessionID: SessionSummary] = [:]
        for cached in cloud { folded[cached.id] = cached }
        for row in projection.sessionRows where row.hostID != local {
            guard localProjectID(
                forPeerProject: row.projectID, on: row.hostID, named: row.projectName
            ) == project.id else { continue }
            var summary = SessionSummary(row: row, localHostID: local)
            summary.foldedHostLabel = meshHostLabel(row.hostID)
            folded[summary.id] = summary
        }
        let own = projection.sessionRows
            .filter { $0.hostID == local && $0.projectID == project.id }
            .map { SessionSummary(row: $0, localHostID: local) }
        return own + Array(folded.values)
    }

    /// Every non-archived row across the mesh, newest first — the Recents feed. Deduped by
    /// session id with a local row winning, matching the old `remoteSummaries()` contract.
    func projectionRecentRows() -> [NucleicSessionRow] {
        projectionBridgeRefreshEpoch()
        if let cached = projectionBridgeRecentRows { return cached }
        let rows = projectionRecentRowsUncached()
        projectionBridgeRecentRows = rows
        return rows
    }

    private func projectionRecentRowsUncached() -> [NucleicSessionRow] {
        var seen: Set<SessionID> = []
        var result: [NucleicSessionRow] = []
        let localHostID = projectionLocalHostID
        let local = projection.sessionRows.filter { $0.hostID == localHostID }
        let remote = projection.sessionRows.filter { $0.hostID != localHostID }
        for row in local + remote where !row.archived && !row.isWorker {
            guard seen.insert(row.sessionID).inserted else { continue }
            result.append(row)
        }
        return result.sorted { $0.updatedAt > $1.updatedAt }
    }

    /// The Recents pool — `projectionRecentRows` bridged, or `nil` before the first fold so the
    /// caller keeps its `summaries + remoteSummaries()` derivation.
    func projectionRecentSummaries() -> [SessionSummary]? {
        guard projectionAnswers else { return nil }
        projectionBridgeRefreshEpoch()
        if let cached = projectionBridgeRecentSummaries { return cached }
        let local = projectionLocalHostID
        let bridged = projectionRecentRows().map { SessionSummary(row: $0, localHostID: local) }
        projectionBridgeRecentSummaries = bridged
        return bridged
    }

    func projectionRemoteSummaries() -> [SessionSummary]? {
        guard projectionAnswers else { return nil }
        projectionBridgeRefreshEpoch()
        if let cached = projectionBridgeRemoteSummaries { return cached }
        let local = projectionLocalHostID
        var seen = Set(summaries.lazy.filter { !$0.archived }.map(\.id))
        var result: [SessionSummary] = []
        for row in projection.sessionRows where row.hostID != local && !row.archived {
            guard seen.insert(row.sessionID).inserted else { continue }
            result.append(SessionSummary(row: row, localHostID: local))
        }
        projectionBridgeRemoteSummaries = result
        return result
    }

    func projectionWorkerSummaries(for sessionID: SessionID) -> [SessionSummary]? {
        guard projectionAnswers else { return nil }
        let local = projectionLocalHostID
        let key = NucleicProjectionSessionKey(hostID: local, sessionID: sessionID)
        guard let tree = projection.workerTrees[key] else { return [] }
        // A projected worker tree deliberately preserves its root-wide shape even when requested
        // through a descendant (the shared tree is constructed once). `AppStore.workerSummaries`,
        // however, has always scoped an intermediate worker to its direct children. Preserve that
        // public contract at the bridge instead of accidentally returning the descendant itself
        // and its siblings from the root-wide tree.
        let workers = key == tree.anchorSession
            ? tree.workers
            : tree.workers.filter { $0.parentSessionID == sessionID }
        return workers.map { SessionSummary(row: $0.row, localHostID: local) }
    }

    func projectionWorkerAnchor(for sessionID: SessionID) -> SessionID? {
        guard projectionAnswers else { return nil }
        let key = NucleicProjectionSessionKey(
            hostID: openHostID ?? projectionLocalHostID, sessionID: sessionID)
        guard let row = projection.sessionRow(key) else { return nil }
        return row.workerRootSessionID ?? row.workerParentSessionID ?? sessionID
    }

    func projectionWorkerTokenRollup(for sessionID: SessionID) -> WorkerTokenRollup?? {
        guard projectionAnswers else { return nil }
        let key = NucleicProjectionSessionKey(
            hostID: projectionLocalHostID, sessionID: sessionID)
        guard let tree = projection.workerTrees[key], tree.hasWorkers else {
            return .some(nil)
        }
        let rollup = tree.tokenRollup
        return .some(WorkerTokenRollup(
            workers: rollup?.workers ?? tree.workers.count, tokens: rollup?.tokens ?? 0))
    }

    /// A project resolved anywhere in the mesh, from the projection's project fold rather than by
    /// walking `meshPeers` dashboards by hand.
    func projectionProjectSummary(_ id: ProjectID) -> ProjectSummary? {
        guard projectionAnswers else { return nil }
        // Prefer this Mac's own copy: every device holds the same projects, and a project we hold
        // is never a *remote* summary just because a peer also folded it (`sidebarProjects`).
        let candidates = projection.projects.filter { $0.projectID == id }
        let projected = candidates.first { !$0.isRemote } ?? candidates.first
        guard let projected else { return nil }
        return ProjectSummary(
            id: projected.projectID, name: projected.name,
            isNucleicControlled: projected.isNucleicControlled ?? false,
            nvrsionActive: projected.nvrsionActive ?? false, sandboxed: projected.sandboxed,
            defaultBranch: projected.defaultBranch, branches: projected.branches,
            hostID: projected.isRemote ? projected.hostID : nil,
            hostLabel: projected.isRemote ? projected.hostLabel : nil)
    }

    /// The open chat's project id, resolved through the projection so a *peer-owned* open chat
    /// names its project too — the old `openSession?.projectID` read only ever saw local rows.
    var projectionOpenProjectID: ProjectID? {
        openProjection?.row.projectID ?? openSession?.projectID
    }

    // MARK: Readiness gating (§10.7)

    /// Peers admitted as a transfer destination: the existing capability test, plus the projection
    /// readiness gate — a Mac too old to serve the unified projection is a Mac whose rows we're
    /// already hiding, and offering to move a chat onto it would be offering a black hole.
    func projectionTransferReady(_ peer: PeerClient.PeerPresence) -> Bool {
        projectionHostIsReady(peer.deviceID)
    }

    // MARK: Mesh-wide lock fold

    /// The ids of the projects `refreshMeshLockFold` folds: exactly the Nucleic-controlled ones of
    /// `sidebarProjects`, without building and sorting a `ProjectSummary` for every project to get
    /// them (that was 2.5% of a 1042 hang report's main-thread samples, most of it
    /// `ProjectCloner.controlBase`'s home lookup per summary).
    ///
    /// Why this is the same set. `sidebarProjects` is `projects` (every local project) plus, per
    /// connected peer: (a) each dashboard project with no local counterpart
    /// (`localProjectID(forPeerProject:…) == nil`), carrying the wire's `isNucleicControlled`;
    /// (b) a header synthesized from a session row for a project the dashboard didn't list, built
    /// with `ProjectSummary`'s default `isNucleicControlled = false`. Then it sorts, which only
    /// reorders. So the controlled ones are: local projects with `isNucleicControlled` (the
    /// summary copies `project.isNucleicControlled`), plus (a) filtered on the wire flag. (b) never
    /// passes the filter and is skipped outright; the session-header guards only decide which (b)
    /// rows exist. The fold consumes nothing but `project.id` and accumulates into sets and a
    /// dictionary of sets by insertion, so neither the order nor a repeated id (two peers both
    /// listing a project we don't hold) changes the result; ids are de-duplicated here, first
    /// occurrence first.
    func meshLockFoldProjectIDs() -> [ProjectID] {
        var ids: [ProjectID] = []
        var seen: Set<ProjectID> = []
        for project in projects where project.isNucleicControlled {
            if seen.insert(project.id).inserted { ids.append(project.id) }
        }
        for peer in meshPeers where peer.connected {
            for wire in peer.dashboard?.projects ?? [] where wire.isNucleicControlled {
                guard
                    localProjectID(forPeerProject: wire.id, on: peer.deviceID, named: wire.name)
                        == nil
                else { continue }
                if seen.insert(wire.id).inserted { ids.append(wire.id) }
            }
        }
        return ids
    }

    /// Fold every Nucleic-controlled project's shared lock ledger — the same fold
    /// `lockQueueSnapshot` reads — into the two published sets, so a chat blocked behind a lock
    /// held on *another* Mac shows its waiting indicator here too.
    func refreshMeshLockFold() async {
        var waiting: Set<SessionID> = []
        // The wait-for graph, mesh-wide: waiter → each session holding a path it wants.
        var waitsFor: [SessionID: Set<SessionID>] = [:]

        for projectID in meshLockFoldProjectIDs() {
            guard let fold = await hydrangeaLockFold(projectID: projectID) else { continue }
            for (_, domain) in fold.domains {
                for waiter in domain.waiters {
                    let waiterID = SessionID(rawValue: waiter.sessionID)
                    waiting.insert(waiterID)
                    for (path, holder) in domain.held
                    where holder.sessionID != waiter.sessionID
                        && waiter.paths.contains(where: {
                            ConflictDetector.pathsOverlap($0, path)
                        }) {
                        waitsFor[waiterID, default: []]
                            .insert(SessionID(rawValue: holder.sessionID))
                    }
                }
            }
        }

        projectionMeshLockWaiters = waiting
        projectionMeshDeadlocks = Self.projectionCycleMembers(in: waitsFor)
    }

    /// Every session on a cycle in the wait-for graph. The shared ledger publishes queue order,
    /// not verdicts, so the cycle detection the local `LockManager` does for its own queue is
    /// repeated here over the mesh-wide edges (LOCKING §8) — a chat waiting on a peer that is
    /// waiting back on it is a genuine deadlock no single Mac can see alone.
    static func projectionCycleMembers(
        in graph: [SessionID: Set<SessionID>]
    ) -> Set<SessionID> {
        var members: Set<SessionID> = []
        var state: [SessionID: Int] = [:]   // 1 = on the current path, 2 = finished
        var stack: [SessionID] = []

        func visit(_ node: SessionID) {
            state[node] = 1
            stack.append(node)
            for next in graph[node] ?? [] {
                switch state[next] {
                case 1:
                    // Everything from `next` up to the top of the stack is on the cycle.
                    if let start = stack.firstIndex(of: next) {
                        members.formUnion(stack[start...])
                    }
                case 2:
                    break
                default:
                    visit(next)
                }
            }
            stack.removeLast()
            state[node] = 2
        }

        for node in graph.keys where state[node] == nil { visit(node) }
        return members
    }
}

// MARK: - Row → summary bridge
//
// The SwiftUI surfaces still speak `NucleicCore.SessionSummary`; switching them to
// `NucleicSessionRow` is the *next* step, and doing it in the same change would mean rewriting
// every list view before this fold had run once. So the accessors keep their return type and
// source it from the projection through this bridge, and `projectionRows`/`openProjection` expose
// the row type directly for the surfaces as they move over.

extension SessionSummary {
    /// Fold a projected row back into the summary shape.
    ///
    /// The row's `hostID` is always populated (origin is carried by the key, never by mutating
    /// display payload), but `SessionSummary.hostID` means "lives on a *peer*" — every id-addressed
    /// local verb keys on it being nil. So a local row's origin markers are nilled here, exactly
    /// reproducing what `init(_ session:)` used to produce.
    public init(row: NucleicSessionRow, localHostID: String) {
        let isLocal = row.hostID == localHostID
        self.id = row.sessionID
        self.projectID = row.projectID
        self.title = row.title
        self.keywords = row.keywords.isEmpty ? nil : row.keywords.joined(separator: ",")
        self.status = row.status
        self.disposition = row.disposition
        self.diffStat = row.diffStat
        self.pendingApprovalCount = row.pendingApprovalCount
        self.pendingQuestionCount = row.pendingQuestionCount
        self.workerApprovalCount = row.workerApprovalCount
        self.workerQuestionCount = row.workerQuestionCount
        self.workerAttentionCount = row.workerAttentionCount
        self.auto = row.auto
        self.effort = row.effort
        self.favorite = row.favorite
        self.archived = row.archived
        self.unseenCompletion = row.unseenCompletion
        self.completionAcknowledgedAt = row.completionAcknowledgedAt
        self.lastEventWasAutoship = row.lastEventWasAutoship ?? false
        self.autoShipFailed = row.autoShipFailed ?? false
        self.autoShipConflict = row.autoShipConflict ?? false
        self.createdAt = row.createdAt
        self.updatedAt = row.updatedAt
        self.lastUserMessageAt = row.lastUserMessageAt
        self.movedTo = row.movedTo
        self.arrivedFromDeviceID = row.arrivedFrom?.deviceID
        self.hostID = isLocal ? nil : row.hostID
        self.spawnedBySessionID = row.workerParentSessionID
        self.rootSpawnedBySessionID = row.workerRootSessionID
        self.orchestraSequence = row.orchestraSequence.map {
            OrchestraSequencePlacement(
                id: $0.id, name: $0.name, purpose: $0.purpose, step: $0.step, count: $0.count,
                dependsOnWorkerID: $0.dependsOnWorkerID)
        }
        self.orchestraBatch = row.orchestraBatch.map {
            OrchestraBatchPlacement(id: $0.id, name: $0.name, purpose: $0.purpose)
        }
        self.foldedHostLabel = isLocal ? nil : row.foldedHostLabel
    }
}

// MARK: - Destination-addressed owner router (SDK design §10.11)

/// Where one routed command ended up. Returned rather than swallowed so a caller — and a test —
/// can tell "ran here", "handed to its owner", "that owner is too old for this verb" and "that Mac
/// isn't reachable" apart, instead of inferring all four from a `Bool`.
public enum NucleicOwnerRouteOutcome: Sendable, Equatable {
    /// Ran in-process against this Mac's authority.
    case local
    /// Handed to the owning Mac over the mesh.
    case sent(hostID: String)
    /// A product command was accepted and reached its terminal event. The terminal payload is
    /// carried rather than discarded so callers can present completion artifacts or failures.
    case app(hostID: String, terminal: NucleicAppEventKind)
    /// The owner doesn't advertise the capability this verb needs.
    case unsupported(hostID: String)
    /// Nothing was sent: this Mac isn't connected to the owner right now, or the message could
    /// not be sent as it is (it was refused). `AppStore.lastError` says which.
    case unreachable(hostID: String)

    public var delivered: Bool {
        switch self {
        case .local, .sent, .app: true
        case .unsupported, .unreachable: false
        }
    }
}

/// The one place a viewer verb decides *where* it runs.
///
/// Every surface acts on a row that already knows its origin, so a verb no longer has to ask
/// "is this local?" in a dozen call sites with a dozen slightly different answers: it hands the
/// command to the router, which either calls this Mac's authority in-process or sends the typed
/// `ClientMsg` (or `appRequest`) to the owning Mac, capability-gated, and converges the mirrored
/// row with a `listSessions` pull on success.
@MainActor
public struct NucleicOwnerRouter {
    private unowned let store: AppStore

    public init(store: AppStore) {
        self.store = store
    }

    // MARK: Destination

    /// Whether `hostID` names this Mac. A nil host is local by construction — a summary with no
    /// `hostID` is one of ours.
    public func isLocal(_ hostID: String?) -> Bool {
        guard let hostID, !hostID.isEmpty else { return true }
        return hostID == store.projectionLocalHostID
    }

    public func isLocal(_ destination: NucleicCommandDestination) -> Bool {
        isLocal(destination.hostID)
    }

    /// Whether the chat's owner can serve a verb — the one question a view asks before offering a
    /// contextual button, so a local chat and a peer's are gated identically. This Mac serves
    /// every verb it routes; a peer serves what its welcome advertised, so an older owner simply
    /// doesn't get the button instead of getting one that fails.
    public func ownerSupports(
        _ hostID: String?, _ capability: (PeerClient.PeerPresence) -> Bool
    ) -> Bool {
        guard let hostID, !isLocal(hostID) else { return true }
        return store.meshPeers.first { $0.deviceID == hostID }.map(capability) ?? false
    }

    /// `ownerSupports` for a Nucleic product command: whether the chat's owner accepts `feature`
    /// of the `com.nucleic.command` table, per the ``NucleicCommandsFacet`` it publishes. These
    /// features live entirely on the Nucleic side, so they never need a welcome capability bit.
    public func ownerAccepts(
        _ hostID: String?, _ feature: KeyPath<NucleicCommandsFacet, Int?>
    ) -> Bool {
        guard let hostID, !isLocal(hostID) else { return true }
        guard let peer = store.meshPeers.first(where: { $0.deviceID == hostID }),
              peer.canRouteAppMessages
        else { return false }
        return NucleicCommandsFacet(facets: peer.appFacets)?.accepts(feature) == true
    }

    // MARK: Transport

    /// Send one typed verb to a peer, gated on the capability it needs. `capability` reads the
    /// owner's advertised card; a nil keypath means "v1 verb, every peer has it".
    @discardableResult
    public func send(
        _ message: ClientMsg,
        to hostID: String,
        requiring capability: (@Sendable (PeerClient.PeerPresence) -> Bool)? = nil,
        about title: String? = nil,
        converge: Bool = true
    ) async -> NucleicOwnerRouteOutcome {
        if let capability {
            let peer = store.meshPeers.first { $0.deviceID == hostID }
            guard let peer, capability(peer) else {
                store.lastError = Self.unsupportedMessage(title, store.meshHostLabel(hostID))
                return .unsupported(hostID: hostID)
            }
        }
        let result = await store.projectionSendPeerCommand(message, to: hostID)
        guard result == .sent else {
            store.lastError = Self.sendFailureMessage(
                result, isApprovalAnswer: Self.isApprovalAnswer(message),
                host: store.peerSendFailureHostLabel(hostID))
            return .unreachable(hostID: hostID)
        }
        if converge {
            _ = await store.projectionSendPeerCommand(.listSessions, to: hostID)
        }
        return .sent(hostID: hostID)
    }

    /// The user-facing reason a message to a peer Mac was not sent (nil for `.sent`).
    static func sendFailureMessage(
        _ result: SyncClient.SendResult, isApprovalAnswer: Bool, host: String
    ) -> String? {
        PeerSendFailureMessage.message(
            for: result, subject: isApprovalAnswer ? .approvalAnswer : .command,
            host: host, device: .mac)
    }

    static func isApprovalAnswer(_ message: ClientMsg) -> Bool {
        if case .approvalRespond = message { return true }
        return false
    }

    static func unsupportedMessage(_ title: String?, _ host: String) -> String {
        let what = title.map { "“\($0)”" } ?? "That chat"
        return "\(what) lives on \(host), which is running an older Nucleic that doesn’t support this yet."
    }

    // MARK: Typed generic verbs
    //
    // Each takes the row's origin, so a call site passes `summary.hostID` (or `openHostID`) and
    // stops caring where the work happens.

    @discardableResult
    public func interrupt(
        _ id: SessionID, on hostID: String?, reason: String? = nil, about title: String? = nil
    ) async -> NucleicOwnerRouteOutcome {
        guard let hostID, !isLocal(hostID) else {
            try? await store.interrupt(id, reason: reason)
            return .local
        }
        return await send(.interrupt(id, reason: reason), to: hostID, about: title, converge: false)
    }

    @discardableResult
    public func skipToolCall(
        _ id: SessionID, toolCallID: String, on hostID: String?, about title: String? = nil
    ) async -> NucleicOwnerRouteOutcome {
        guard let hostID, !isLocal(hostID) else {
            try? await store.skipToolCall(id, toolCallID: toolCallID)
            return .local
        }
        return await send(
            .skipToolCall(id, toolCallID: toolCallID), to: hostID,
            requiring: { $0.canSkipToolCall }, about: title, converge: false)
    }

    @discardableResult
    public func revert(
        _ id: SessionID, toSeq seq: UInt64, on hostID: String?, about title: String? = nil
    ) async -> NucleicOwnerRouteOutcome {
        guard let hostID, !isLocal(hostID) else {
            try? await store.revert(id, toSeq: seq)
            return .local
        }
        return await send(
            .revert(id, toSeq: seq), to: hostID,
            requiring: { $0.canRevertSession }, about: title, converge: false)
    }

    @discardableResult
    public func stopBackgroundWatches(
        _ id: SessionID, on hostID: String?, about title: String? = nil
    ) async -> NucleicOwnerRouteOutcome {
        guard let hostID, !isLocal(hostID) else {
            try? await store.stopBackgroundWatches(id)
            return .local
        }
        return await send(
            .stopBackgroundWatches(id), to: hostID,
            requiring: { $0.canStopBackgroundWatches }, about: title, converge: false)
    }

    @discardableResult
    public func releaseLocks(
        _ id: SessionID, on hostID: String?, about title: String? = nil
    ) async -> NucleicOwnerRouteOutcome {
        guard let hostID, !isLocal(hostID) else {
            try? await store.releaseLocks(id)
            return .local
        }
        return await send(
            .releaseLocks(id), to: hostID,
            requiring: { $0.canReleaseLocks }, about: title, converge: false)
    }

    /// Hand-mark an awaiting-input chat Done — the same declaration either way, so an
    /// autoship-armed chat ships on its owner whichever Mac's sidebar the user clicked. A peer is
    /// reached through the Nucleic command table (`NucleicAppCommand.markSessionDone`), not a
    /// Hydrangea verb, so the feature needs nothing from the SDK.
    @discardableResult
    public func markSessionDone(
        _ id: SessionID, on hostID: String?, about title: String? = nil
    ) async -> NucleicOwnerRouteOutcome {
        guard let hostID, !isLocal(hostID) else {
            await store.markSessionDone(id)
            return .local
        }
        guard ownerAccepts(hostID, \.markSessionDone) else {
            store.lastError = Self.unsupportedMessage(title, store.meshHostLabel(hostID))
            return .unsupported(hostID: hostID)
        }
        return await route(
            .markSessionDone(session: NucleicProjectionSessionKey(hostID: hostID, sessionID: id)))
    }

    /// Turn a chat's fast mode on or off, on whichever Mac owns it. Like ``markSessionDone``, a peer is
    /// reached through the Nucleic command table, so nothing in the SDK has to know about it.
    @discardableResult
    public func setFastMode(
        _ id: SessionID, _ enabled: Bool, on hostID: String?, about title: String? = nil
    ) async -> NucleicOwnerRouteOutcome {
        guard let hostID, !isLocal(hostID) else {
            await store.setSessionFastMode(id, enabled)
            return .local
        }
        guard ownerAccepts(hostID, \.fastMode) else {
            store.lastError = Self.unsupportedMessage(title, store.meshHostLabel(hostID))
            return .unsupported(hostID: hostID)
        }
        return await route(.setFastMode(
            session: NucleicProjectionSessionKey(hostID: hostID, sessionID: id), enabled: enabled))
    }

    @discardableResult
    public func respondToApproval(
        _ id: ApprovalID, _ decision: Decision, on hostID: String?, by who: String
    ) async -> NucleicOwnerRouteOutcome {
        guard let hostID, !isLocal(hostID) else {
            try? await store.respondToApproval(id, decision, by: who)
            return .local
        }
        return await send(
            .approvalRespond(id, decision), to: hostID, converge: false)
    }

    @discardableResult
    public func resolveProcessStall(
        _ id: SessionID, stallID: String, kill: Bool, on hostID: String?, about title: String? = nil
    ) async -> NucleicOwnerRouteOutcome {
        guard let hostID, !isLocal(hostID) else {
            try? await store.resolveProcessStall(id, stallID: stallID, kill: kill)
            return .local
        }
        return await send(
            .resolveProcessStall(id, stallID: stallID, kill: kill), to: hostID,
            requiring: { $0.canResolveProcessStall }, about: title, converge: false)
    }

    @discardableResult
    public func rename(
        _ id: SessionID, to title: String, on hostID: String?
    ) async -> NucleicOwnerRouteOutcome {
        guard let hostID, !isLocal(hostID) else {
            try? await store.renameSession(id, to: title)
            return .local
        }
        return await send(.renameSession(id, title), to: hostID, about: title)
    }

    @discardableResult
    public func setFavorite(
        _ id: SessionID, _ favorite: Bool, on hostID: String?, about title: String? = nil
    ) async -> NucleicOwnerRouteOutcome {
        guard let hostID, !isLocal(hostID) else {
            try? await store.setFavorite(id, favorite)
            return .local
        }
        return await send(.setFavorite(id, favorite), to: hostID, about: title)
    }

    @discardableResult
    public func setArchived(
        _ id: SessionID, _ archived: Bool, on hostID: String?, about title: String? = nil
    ) async -> NucleicOwnerRouteOutcome {
        guard let hostID, !isLocal(hostID) else {
            try? await store.setArchived(id, archived)
            return .local
        }
        return await send(.setArchived(id, archived), to: hostID, about: title)
    }

    @discardableResult
    public func delete(
        _ id: SessionID, on hostID: String?, about title: String? = nil
    ) async -> NucleicOwnerRouteOutcome {
        guard let hostID, !isLocal(hostID) else {
            try? await store.deleteSessionRemote(id)
            return .local
        }
        return await send(.deleteSession(id), to: hostID, about: title)
    }

    @discardableResult
    public func setModel(
        _ id: SessionID, _ model: String?, on hostID: String?, about title: String? = nil
    ) async -> NucleicOwnerRouteOutcome {
        guard let hostID, !isLocal(hostID) else {
            try? await store.setSessionModel(id, model)
            return .local
        }
        return await send(.setSessionModel(id, model), to: hostID, about: title)
    }

    @discardableResult
    public func setEffort(
        _ id: SessionID, _ effort: String?, on hostID: String?, about title: String? = nil
    ) async -> NucleicOwnerRouteOutcome {
        guard let hostID, !isLocal(hostID) else {
            try? await store.setSessionEffort(id, effort)
            return .local
        }
        return await send(.setSessionEffort(id, effort), to: hostID, about: title)
    }

    @discardableResult
    public func setAuto(
        _ id: SessionID, _ auto: Bool, on hostID: String?, about title: String? = nil
    ) async -> NucleicOwnerRouteOutcome {
        guard let hostID, !isLocal(hostID) else {
            try? await store.setSessionAuto(id, auto)
            return .local
        }
        return await send(.setSessionAuto(id, auto), to: hostID, about: title)
    }

    @discardableResult
    public func setAutoShip(
        _ id: SessionID, _ autoShip: Bool, on hostID: String?, about title: String? = nil
    ) async -> NucleicOwnerRouteOutcome {
        guard let hostID, !isLocal(hostID) else {
            try? await store.setSessionAutoShip(id, autoShip)
            return .local
        }
        return await send(.setSessionAutoShip(id, autoShip), to: hostID, about: title)
    }

    @discardableResult
    public func setShipBranch(
        _ id: SessionID, _ branch: String?, on hostID: String?, about title: String? = nil
    ) async -> NucleicOwnerRouteOutcome {
        guard let hostID, !isLocal(hostID) else {
            try? await store.setSessionShipBranch(id, branch)
            return .local
        }
        return await send(.setSessionShipBranch(id, branch), to: hostID, about: title)
    }

    // MARK: Product commands (§10.11)

    /// Route one product-level command to whichever Mac owns its destination. Local runs through
    /// the very dispatcher the sync server hands a peer's request to, so the in-process path and
    /// the wire path can't diverge; remote rides `ClientMsg.appRequest` in the `com.nucleic.command`
    /// namespace, and the owner's reply lands in `hydrangeaAppMessageInbox` correlated by
    /// `requestID`.
    @discardableResult
    public func route(
        _ command: NucleicAppCommand, requestID: String = UUID().uuidString
    ) async -> NucleicOwnerRouteOutcome {
        let hostID = command.destination.hostID
        let request = NucleicAppRequest(requestID: requestID, command: command)
        let correlation = await store.projectionAppRequestCorrelator.register(
            hostID: hostID, requestID: requestID,
            timeout: store.projectionAppRequestTimeout)

        if isLocal(hostID) {
            // Subscribe before dispatch: the in-process owner emits `accepted` synchronously from
            // `handleAppRequest`, so installing this pump afterward would lose the first event.
            let replies = store.appEventHub.stream(for: hostID)
            let pump = Task {
                for await body in replies {
                    await store.projectionReceiveAppEvent(
                        HydrangeaAppMessage(
                            namespace: NucleicFacetNamespace.command, body: body),
                        from: hostID)
                }
            }
            defer { pump.cancel() }
            do {
                let body = try request.jsonValue()
                // This Mac's own command, not a peer's: the local entry, which runs it as this
                // Mac at `control` without the sender backstop (this Mac never pins itself).
                try store.handleLocalAppRequest(
                    SyncAppMessage(namespace: NucleicFacetNamespace.command, body: body))
                return try await completedAppOutcome(
                    correlation, hostID: hostID)
            } catch {
                await store.projectionAppRequestCorrelator.cancel(
                    hostID: hostID, requestID: requestID,
                    error: NucleicAppRequestCorrelationError.endedBeforeTerminal(hostID: hostID))
                store.lastError = error.localizedDescription
                return .unreachable(hostID: hostID)
            }
        }
        let peer = store.meshPeers.first { $0.deviceID == hostID }
        guard let peer, peer.canRouteAppMessages else {
            await store.projectionAppRequestCorrelator.cancel(
                hostID: hostID, requestID: requestID,
                error: NucleicAppRequestCorrelationError.endedBeforeTerminal(hostID: hostID))
            store.lastError = Self.unsupportedMessage(nil, store.meshHostLabel(hostID))
            return .unsupported(hostID: hostID)
        }
        let sendResult = await store.projectionSendAppRequest(request, to: hostID)
        guard sendResult == .sent else {
            await store.projectionAppRequestCorrelator.cancel(
                hostID: hostID, requestID: requestID,
                error: NucleicAppRequestCorrelationError.disconnected(hostID: hostID))
            store.lastError = Self.sendFailureMessage(
                sendResult, isApprovalAnswer: false, host: store.peerSendFailureHostLabel(hostID))
            return .unreachable(hostID: hostID)
        }
        do {
            return try await completedAppOutcome(
                correlation, hostID: hostID)
        } catch {
            await store.projectionAppRequestCorrelator.cancel(
                hostID: hostID, requestID: requestID,
                error: NucleicAppRequestCorrelationError.endedBeforeTerminal(hostID: hostID))
            store.lastError = error.localizedDescription
            return .unreachable(hostID: hostID)
        }
    }

    private func completedAppOutcome(
        _ correlation: NucleicAppRequestCorrelator.Events,
        hostID: String
    ) async throws -> NucleicOwnerRouteOutcome {
        var accepted = false
        for try await event in correlation {
            switch event {
            case .accepted:
                accepted = true
            case .completed, .failed:
                guard accepted else {
                    throw NucleicAppRequestCorrelationError.terminalBeforeAccepted(
                        hostID: hostID)
                }
                if case .failed(let message) = event { store.lastError = message }
                return .app(hostID: hostID, terminal: event)
            case .projectionInvalidated, .materializationProgress:
                continue
            }
        }
        throw NucleicAppRequestCorrelationError.endedBeforeTerminal(hostID: hostID)
    }

    /// The `com.nucleic.command` replies retained from one Mac, decoded and correlated. The inbox
    /// keeps the last bodies per (device, namespace), so a caller that just routed a command can
    /// find its own `requestID` here without holding a continuation open across a reconnect.
    public func events(from hostID: String, correlating requestID: String) -> [NucleicAppEvent] {
        store.hydrangeaAppMessageInbox
            .bodies(from: hostID, namespace: NucleicFacetNamespace.command)
            .compactMap { try? NucleicAppEvent(jsonValue: $0) }
            .filter { $0.requestID == requestID }
    }
}

extension AppStore {
    /// The one router every viewer verb goes through.
    public var ownerRouter: NucleicOwnerRouter { NucleicOwnerRouter(store: self) }

    /// Hand an opaque Layer-1 app event to the Nucleic router after retaining it for diagnostics.
    /// Correlated replies settle their pre-registered waiter; an uncorrelated invalidation asks
    /// only this host for fresh list/dashboard state instead of refreshing the whole mesh.
    func projectionReceiveAppEvent(
        _ message: HydrangeaAppMessage, from hostID: String
    ) async {
        // Not retained: it is a stream, and the inbox's bounded window is for the replies a caller
        // correlates by request ID — up to a hundred of these would push them out.
        if message.namespace == NucleicFacetNamespace.command,
           let event = try? NucleicAppEvent(jsonValue: message.body),
           case .materializationProgress(let projectID, let fraction) = event.event
        {
            recordHydrangeaMaterializationProgress(projectID: projectID, fraction: fraction)
            return
        }
        hydrangeaAppMessageInbox.append(
            message.body, from: hostID, namespace: message.namespace)
        guard message.namespace == NucleicFacetNamespace.command,
              let event = try? NucleicAppEvent(jsonValue: message.body)
        else { return }
        if case .projectionInvalidated = event.event {
            projectionScheduleInvalidationRefresh(for: hostID)
        }
        await projectionAppRequestCorrelator.receive(event, from: hostID)
    }

    private func projectionScheduleInvalidationRefresh(for hostID: String) {
        guard projectionInvalidationRefreshTasks[hostID] == nil else { return }
        let token = UUID()
        projectionInvalidationRefreshTokens[hostID] = token
        projectionInvalidationRefreshTasks[hostID] = Task { @MainActor [weak self] in
            guard let self else { return }
            await Task.yield()
            if hostID == self.projectionLocalHostID {
                await self.projectionRefreshLocalList()
            } else {
                _ = await self.projectionSendPeerCommand(.listSessions, to: hostID)
                _ = await self.projectionSendPeerCommand(.listDashboard, to: hostID)
            }
            guard self.projectionInvalidationRefreshTokens[hostID] == token else { return }
            self.projectionInvalidationRefreshTasks[hostID] = nil
            self.projectionInvalidationRefreshTokens[hostID] = nil
        }
    }

    /// Peer transport, behind a test seam. Production sends over the node's client lease.
    func projectionSendPeerCommand(
        _ message: ClientMsg, to hostID: String
    ) async -> SyncClient.SendResult {
        if let sender = projectionPeerCommandSender {
            return await sender(message, hostID)
        }
        guard let lease = hydrangeaNodeClientLease else { return .noSession }
        return await lease.sendCommand(message, to: hostID)
    }

    func projectionSendAppRequest(
        _ request: NucleicAppRequest, to hostID: String
    ) async -> SyncClient.SendResult {
        if let sender = projectionAppRequestSender {
            return await sender(request, hostID)
        }
        // A request that cannot be turned into a body cannot be sent as it is. The words for
        // `.refused` name no cause, because this is one of several ways a send can be refused.
        guard let body = try? request.jsonValue() else { return .refused }
        return await projectionSendPeerCommand(
            .appRequest(namespace: NucleicFacetNamespace.command, body: body), to: hostID)
    }

    /// The name of `hostID` in a "couldn't be sent" message. `meshHostLabel` falls back to the
    /// first characters of the host id when nothing names the host, which reads as noise in a
    /// sentence ("connected to 3fa9c1e2"); that fallback becomes "the other Mac".
    func peerSendFailureHostLabel(_ hostID: String) -> String {
        let label = meshHostLabel(hostID)
        return label.isEmpty || label == String(hostID.prefix(8)) ? "the other Mac" : label
    }
}

/// Everything a fold reads, in a shape that is cheap to compare: the store's global revision and
/// each host's own (a forgotten host changes the set), this Mac's id, the viewer overlays and the
/// worker token tallies. The store already declines to advance a host whose rows are unchanged,
/// so equal inputs guarantee an equal fold — and comparing this is O(hosts + overlays), where
/// comparing two folded projections was O(every row, several times over).
struct ProjectionFoldInputs: Equatable {
    let revision: UInt64
    let hostRevisions: [HydrangeaProjectionHostID: UInt64]
    let localHostID: String
    let overlays: NucleicViewerOverlays
    let workerTokenTallies: [NucleicProjectionSessionKey: Int]

    init(
        snapshot: HydrangeaProjectionSnapshot,
        localHostID: String,
        overlays: NucleicViewerOverlays,
        workerTokenTallies: [NucleicProjectionSessionKey: Int]
    ) {
        revision = snapshot.revision
        hostRevisions = Dictionary(
            snapshot.hosts.map { ($0.id, $0.revision) }, uniquingKeysWith: { _, new in new })
        self.localHostID = localHostID
        self.overlays = overlays
        self.workerTokenTallies = workerTokenTallies
    }
}

/// When a memoised bridged read was derived. `projectionFoldCount` advances on every publication
/// (the only two assignments to `projection` each bump it), `summariesGeneration` on every mutation
/// of this Mac's own records, `meshNamingGeneration` on every mutation of the state that decides
/// which local project a peer's chat belongs under, and the host id changes when the identity source
/// resolves — so an unchanged epoch means an unchanged answer for every read keyed on it.
///
/// One epoch covers every memo rather than one key per read. A read that ignores part of it pays an
/// occasional needless re-derivation; a read that is missing part of its key serves a stale sidebar,
/// so the shared epoch takes the union.
struct ProjectionBridgeEpoch: Equatable {
    let foldCount: Int
    let summariesGeneration: UInt64
    let meshNamingGeneration: UInt64
    let localHostID: String
}

/// One project section, origin included: the same `ProjectID` can exist on this Mac and on a peer,
/// and the two sections are different pools (`nil` is a local project, which folds mesh rows in).
struct ProjectionBridgeProjectKey: Hashable {
    let projectID: ProjectID
    let hostID: String?
}

struct ProjectionBridgeLocalProjectKey: Hashable {
    let projectID: ProjectID
    let includingArchived: Bool
}

/// The three inputs `projectionOverlaySnapshot()` reads, as three scalars. Comparing the overlays
/// it produces would be O(sessions) — the cost the memo exists to avoid — so the key compares the
/// generations that *cause* a change instead of the value that results from one.
struct ProjectionOverlayCacheKey: Equatable {
    let summariesGeneration: UInt64
    let overlayGeneration: UInt64
    let localHostID: String
}

/// A published projection the store has just replaced, waiting to be freed off the main actor.
///
/// `NucleicProjection` is a large value tree (every session row, project, worker tree and open
/// session across the mesh), so the release of the last reference to it is expensive. Handing the
/// bare value to a background closure is not enough: the main actor's own copy may outlive the
/// closure, and then the last release — the free — lands on the main thread after all. The box
/// makes the free deterministic: it is the only holder besides the store's storage (which the
/// assignment drops first), and its content is cleared on the retire queue, so the tree's buffers
/// are released there whichever side drops its reference to the box last. The tree is never read
/// on the queue.
///
/// `@unchecked Sendable`: the content is only touched under `lock`.
final class ProjectionRetireBox: @unchecked Sendable {
    private let lock = NSLock()
    private var projection: NucleicProjection?
    /// The retired projection's revision, kept outside the tree so a test seam can name it
    /// without reading the tree.
    let revision: UInt64

    private init(_ projection: NucleicProjection) {
        self.projection = projection
        self.revision = projection.revision
    }

    /// A box holding `projection`, or nil when it is the empty placeholder the store starts with
    /// (nothing to free, so the first accepted fold hands nothing off).
    static func holding(_ projection: NucleicProjection) -> ProjectionRetireBox? {
        guard
            !(projection.hosts.isEmpty && projection.projects.isEmpty
                && projection.sessionRows.isEmpty)
        else { return nil }
        return ProjectionRetireBox(projection)
    }

    /// Drop the content. The projection's last reference is released here, on the caller.
    func clear() {
        lock.withLock { projection = nil }
    }

    /// Whether the content has been released (test visibility).
    var isCleared: Bool { lock.withLock { projection == nil } }
}

/// Where the old projection's memory is released: one serial queue, one hand-off per accepted
/// fold, so a burst of folds never fans out into a pile of concurrent tasks — the queue frees them
/// one after another on a single thread.
///
/// The backlog is bounded. Each hand-off parks a whole-mesh tree, so a queue that frees slower
/// than folds publish grows without limit: on 2026-12-08 Canary 1053 went from 2.2 GB to 232 GB in
/// two hours with this queue's thread busy in every sample, and was killed by jetsam (low swap).
/// Freeing slows down as memory runs out — the objects must be paged back in to be released — so
/// once behind it never caught up. `projectionPublish` therefore waits in `awaitCapacity()` before
/// it folds while `backlogLimit` hand-offs are still waiting. Requests that arrive meanwhile merge
/// into the scheduled fold, so nothing is lost: the next fold reads the newest snapshot.
enum ProjectionRetirer {
    /// Test seam, scoped to the task that accepts the fold (a task-local, so concurrent stores in
    /// other tests never see each other's retirements). Called on the retire queue after the box
    /// is cleared, with the retired projection's revision and whether that queue's thread is the
    /// main thread. Nil in production.
    typealias Observer = @Sendable (_ revision: UInt64, _ clearedOnMainThread: Bool) -> Void
    @TaskLocal static var observer: Observer?

    /// How many hand-offs may wait to be cleared before the next fold waits: one being freed and
    /// one queued behind it, so at most two retired trees are alive besides the published one.
    static let backlogLimit = 2

    /// `.userInitiated`, not `.utility`: publication now waits on this queue, so a starved
    /// utility thread on a saturated machine would stall the sidebar. It still yields to the main
    /// thread (user-interactive).
    private static let queue = DispatchQueue(
        label: "com.nucleic.projection-retire", qos: .userInitiated)

    private static let state = Backlog()

    /// Hand `box` to the retire queue. The caller must not read the projection afterwards (it
    /// cannot: the box exposes no accessor).
    static func retire(_ box: ProjectionRetireBox) {
        let observer = Self.observer
        let revision = box.revision
        state.enqueued()
        queue.async {
            box.clear()
            observer?(revision, Thread.isMainThread)
            state.cleared()
        }
    }

    /// Returns once fewer than `backlogLimit` hand-offs are waiting to be cleared; at once when
    /// that is already so. The queue never waits on the caller, so this always returns.
    static func awaitCapacity() async {
        await state.awaitBelow(backlogLimit)
    }

    /// Hand-offs not yet cleared (diagnostics and test visibility).
    static var pendingCount: Int { state.pending }

    /// Occupies the queue until `release()` is called, so a test can hold the backlog full
    /// deterministically. Never call it in production.
    static func blockQueueForTesting() -> @Sendable () -> Void {
        let gate = DispatchSemaphore(value: 0)
        queue.async { gate.wait() }
        return { gate.signal() }
    }

    /// The pending count and the callers waiting for it to drop, under one lock.
    private final class Backlog: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var waiters: [(limit: Int, continuation: CheckedContinuation<Void, Never>)] = []

        var pending: Int { lock.withLock { count } }

        func enqueued() { lock.withLock { count += 1 } }

        func cleared() {
            let ready: [CheckedContinuation<Void, Never>] = lock.withLock {
                count -= 1
                let (go, stay) = (
                    waiters.filter { count < $0.limit }, waiters.filter { count >= $0.limit }
                )
                waiters = stay
                return go.map(\.continuation)
            }
            for continuation in ready { continuation.resume() }
        }

        func awaitBelow(_ limit: Int) async {
            if lock.withLock({ count < limit }) { return }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow: Bool = lock.withLock {
                    if count < limit { return true }
                    waiters.append((limit, continuation))
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
    }

    /// Returns once every hand-off queued so far has been cleared (test visibility: a
    /// deterministic wait in place of a sleep). Blocks the caller, so never call it in production.
    static func drain() {
        queue.sync {}
    }
}
