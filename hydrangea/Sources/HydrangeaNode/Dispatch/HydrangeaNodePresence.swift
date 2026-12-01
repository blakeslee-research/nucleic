import Foundation
import HydrangeaProtocol
import HydrangeaMesh

public extension HydrangeaNode {
    /// Preserve the legacy two-second, change-driven publication debounce while moving its timer
    /// into the node. Presence remains a signal, never a heartbeat.
    ///
    /// A stopped node schedules nothing (`presencePublicationStopped`); `start()` schedules the
    /// request then. A task scheduled before `stop()` and firing after it writes nothing either
    /// (`publishPresenceNow`).
    func schedulePresencePublication() {
        guard !presencePublicationStopped else {
            presencePublicationDroppedWhileStopped = true
            return
        }
        presencePublishTask?.cancel()
        presencePublishTask = Task { [weak self] in
            guard let self else { return }
            do { try await self.serverDependencies.clock.sleep(.seconds(2)) }
            catch { return }
            guard !Task.isCancelled else { return }
            await self.publishPresenceNow()
        }
    }

    /// Compose through the host delegate, publish through the temporary cast migration port, and
    /// fold the exact same card locally so scoring cannot diverge from what peers receive.
    ///
    /// `waitingForSeed: false` never parks on a pending durable seed: the launch publish
    /// (`startSyncServer`) must not spend the bound on the start path, so it goes out at once with
    /// what the node has and is flagged `presencePublishedBeforeSeed`, which makes the seed's
    /// landing (`applyPresenceSeed`) repeat it once.
    ///
    /// A node stopped after running writes nothing (`presencePublicationStopped`), checked here
    /// and again right before the write, after the composing awaits; the request is remembered
    /// and `start()` schedules it. `lastPublishedRunnerPresence` stays on the last card actually
    /// written, so that later publication is not suppressed by a card that never went out.
    func publishPresenceNow(waitingForSeed: Bool = true) async {
        guard !presencePublicationStopped else {
            presencePublicationDroppedWhileStopped = true
            return
        }
        guard let dispatch = delegates.dispatch,
              let hostID = serverDependencies.ownerDeviceIDProvider.value()
        else { return }
        // The first outbound card should carry the durable seed, but a slow store must not hold
        // it back: wait for a still-pending seed, bounded, then publish what the node has. A
        // publish that outran the seed is repeated once when the seed lands
        // (`applyPresenceSeed`), and `samePresenceContent` makes that a no-op if nothing the
        // card reads changed. Once one such publish went out, later ones do not wait again.
        if presenceSeedTask != nil, !presencePublishedBeforeSeed {
            if !waitingForSeed {
                presencePublishedBeforeSeed = true
            } else if !(await awaitPresenceSeed(upTo: Self.presenceSeedPublishBound)) {
                presencePublishedBeforeSeed = true
            }
        }
        // Single flight from compose to publish: an overlapping call waits for this one to finish
        // and then composes afresh. Otherwise two calls can set `lastPublishedRunnerPresence` in
        // one order and land their durable casts in the other, leaving the record on a card whose
        // sequence is not the newest, and suppressing every later card equal to that record. The
        // seed wait above stays outside, so a launch publish is never queued behind a bound.
        await beginPresencePublication()
        defer { endPresencePublication() }
        let composed = await dispatch.presenceCard()
        // The node overlays the evacuation fields itself (AGENT_EVACUATION R8), so a host cannot
        // forget them. Without a condition source the card is exactly what the delegate composed.
        let overlaid = await presenceConditionFields().map { composed.overlaying($0) } ?? composed
        // The departure notice (R8, R15) rides every card while the host is leaving, even one
        // with no condition source behind it.
        let departing = applyingDepartureNotice(to: overlaid)
        // Standby coverage (B5 §5.1) goes on last, so no overlay before it can drop it. A host
        // that stands by for nothing publishes the card exactly as composed.
        let coverage = await convergenceService?.standbyCoverage ?? []
        let card = coverage.isEmpty ? departing : departing.withStandbyCoverage(coverage)
        guard !Self.samePresenceContent(lastPublishedRunnerPresence, card) else { return }
        // `stop()` may have run during the awaits above.
        guard !presencePublicationStopped else {
            presencePublicationDroppedWhileStopped = true
            return
        }
        lastPublishedRunnerPresence = card
        // The node's own freshly composed card is newer than the durable one: a seed landing
        // after this must not put the stale self card back.
        presenceLiveTouchedHosts.insert(hostID)
        await serverDependencies.clientDependencies.castMigrationPort.publishRunnerPresence(card)
        _ = foldRunnerPresence(
            hostID: hostID,
            originHostID: hostID,
            presence: card)
    }
}

extension HydrangeaNode {
    /// How long the first outbound presence publish waits for a still-pending durable seed before
    /// publishing what the node has. The seed is a single indexed read that takes milliseconds on
    /// an idle store; 2 s is the same debounce `schedulePresencePublication` already applies to
    /// presence, long enough to cover a loaded launch's store without delaying the card by more
    /// than the existing debounce, and short enough that a hung store costs one repeat publish,
    /// not a silent card.
    static let presenceSeedPublishBound: Duration = .seconds(2)

    /// How long `start()`'s laps line waits for the detached seed read before printing without
    /// its `Read`/`Wait` keys and marked `presenceSeed=pending`. Well past the 2 s publish bound
    /// (the 1035 launch's slow read was 16 s), yet bounded, so a hung store still yields a line.
    static let presenceSeedLapsFallback: Duration = .seconds(5)

    /// Merges the durable runner-presence snapshot into the node's scoring state. NEWER WINS:
    /// the snapshot was read from the store before (or while) this client generation started
    /// folding, so it is older than anything the node folded live in the generation — a cast
    /// card, a tombstone, a catch-up reset's removal, or the node's own published card
    /// (`presenceLiveTouchedHosts`). Such a host is skipped, whatever the snapshot says (a seeded
    /// card never overwrites a live one, and a live tombstone is never resurrected). A host for
    /// which the node already holds a card, or has seen a cast (`presenceHighestCastByHost`), is
    /// skipped too: that came in during this process (an earlier generation's cast, reset or
    /// seed), and the durable copy, written after the node's fold, is never newer; a tombstone
    /// seen in an earlier generation stays seen. Every other host is applied. The seed only adds:
    /// removal is the live path's job (tombstone, reset), so a seed that lands late never takes
    /// away a card another source supplied. Idempotent: applying the same snapshot again changes
    /// nothing.
    ///
    /// The durable read lands after `runtime.start()` (the start no longer waits for it), so this
    /// can run at any point after live casts began folding; the rule above is what makes that safe.
    func seedRunnerPresence(_ snapshot: [String: RunnerPresence]) {
        for (hostID, presence) in snapshot.sorted(by: { $0.key < $1.key })
        where !presenceLiveTouchedHosts.contains(hostID) && runnerPresenceByHost[hostID] == nil
            && presenceHighestCastByHost[hostID] == nil {
            _ = foldRunnerPresence(
                hostID: hostID,
                originHostID: hostID,
                presence: presence)
        }
    }

    /// Parks until the durable seed lands or `bound` elapses; true when the seed has landed.
    func awaitPresenceSeed(upTo bound: Duration) async -> Bool {
        guard presenceSeedTask != nil else { return true }
        let id = UUID()
        let clock = serverDependencies.clock
        let timeout = Task { [weak self] in
            try? await clock.sleep(bound)
            await self?.resumePresenceSeedWaiter(id)
        }
        // Registered before the timer's hop onto the node can run, so the timer cannot fire first.
        await withCheckedContinuation { presenceSeedWaiters[id] = $0 }
        timeout.cancel()
        return presenceSeedTask == nil
    }

    func resumePresenceSeedWaiter(_ id: UUID) {
        presenceSeedWaiters.removeValue(forKey: id)?.resume()
    }

    /// Takes the single publication slot, queueing behind the holder (FIFO) when it is taken.
    func beginPresencePublication() async {
        guard presencePublicationHeld else {
            presencePublicationHeld = true
            return
        }
        await withCheckedContinuation { presencePublicationWaiters.append($0) }
    }

    /// Hands the slot to the next queued publication, or frees it. Either way the holder is done,
    /// so every `stop()` waiting for it (`awaitPresencePublicationInFlight`) goes on.
    func endPresencePublication() {
        let watchers = presencePublicationReleaseWatchers.values
        presencePublicationReleaseWatchers.removeAll()
        for watcher in watchers { watcher.resume() }
        guard !presencePublicationWaiters.isEmpty else {
            presencePublicationHeld = false
            return
        }
        presencePublicationWaiters.removeFirst().resume()
    }

    /// How long `stop()` waits for a publication in flight (`awaitPresencePublicationInFlight`).
    static let presenceStopPublicationWaitBound: Duration = .seconds(2)

    /// `stop()`'s barrier, called once `presencePublicationStopped` is set (by this `stop()` or by
    /// a concurrent one): returns once the publication holding the slot has finished, so its port
    /// write has landed before `stop()` returns. Only the holder can be past the pre-write check;
    /// every publication queued behind it composes after the flag and writes nothing, so it is
    /// not waited for. Returns at once when the slot is free. Bounded: after `bound` it logs one
    /// line and returns, and the holder's write, not cancelled, can then land after `stop()`.
    ///
    /// It never takes the slot (a waiter queued in the slot's FIFO could not be withdrawn when it
    /// gives up): a keyed watcher is resumed exactly once, by `endPresencePublication` or by its
    /// timeout, whichever removes it first on this actor; a normal release cancels the timeout.
    func awaitPresencePublicationInFlight(upTo bound: Duration) async {
        guard presencePublicationHeld else { return }
        let id = UUID()
        let clock = serverDependencies.clock
        let timeout = Task { [weak self] in
            do { try await clock.sleep(bound) } catch { return }
            await self?.presencePublicationWaitTimedOut(id, after: bound)
        }
        // Registered before the timer's hop onto the node can run, so the timer cannot fire first.
        await withCheckedContinuation { presencePublicationReleaseWatchers[id] = $0 }
        timeout.cancel()
    }

    func presencePublicationWaitTimedOut(_ id: UUID, after bound: Duration) {
        guard let watcher = presencePublicationReleaseWatchers.removeValue(forKey: id) else { return }
        serverRecoveryPolicy.log(
            .notice,
            "presence: stop() went on after \(bound) with a presence publication still in flight")
        watcher.resume()
    }

    /// Prints the `nodeStart laps:` line once the detached seed read has recorded its `Read` and
    /// `Wait`, or after `presenceSeedLapsFallback` marked `presenceSeed=pending`.
    func logNodeStartLaps(_ laps: HydrangeaNodeStartLaps) {
        laps.freeze()
        let log = serverRecoveryPolicy.log
        let held = laps.emitWhenSeedLands { log(.notice, $0) }
        guard held else { return }
        let clock = serverDependencies.clock
        Task {
            try? await clock.sleep(Self.presenceSeedLapsFallback)
            laps.emitFallback()
        }
    }

    /// Fold at the actual node ingress before forwarding the unchanged event to the app. Returns
    /// whether scheduler-visible state changed, so duplicate live/catch-up delivery is inert.
    ///
    /// `deliveringDeviceID` is the link the event came in on (`clientIngestCast`'s `deviceID`:
    /// the paired record's id, which is the peer's host id and so its cast origin id on every
    /// transport). A reset removes a host it lacks only when it is the origin's own complete
    /// answer (`resetAbsenceRemoves`); nil (a caller that does not know the link) never removes.
    func ingestRunnerPresence(
        _ event: PeerClient.PeerCastEvent, from deliveringDeviceID: String? = nil
    ) -> Bool {
        switch event {
        case .live(let casts):
            return foldRunnerPresenceCasts(casts)
        case .catchUp(let batch):
            guard batch.channel == MeshCastChannel.runnerPresence else { return false }
            if batch.reset {
                return applyRunnerPresenceReset(
                    batch,
                    absenceRemoves: Self.resetAbsenceRemoves(batch, from: deliveringDeviceID))
            }
            let changed = foldRunnerPresenceCasts(batch.casts)
            runnerPresenceCursorByOrigin[batch.originHostID] = max(
                runnerPresenceCursorByOrigin[batch.originHostID] ?? 0,
                batch.tipSeq)
            return changed
        }
    }

    /// Records one runner-presence cast (card or tombstone) as SEEN, whatever route brought it:
    /// live, before the cursor check (a cast the cursor skips, because another link's reset or a
    /// later cast of the same origin got there first, still counts), or a row of any catch-up
    /// batch, reset or incremental. One record per host: the highest sequence wins (an equal one
    /// replaces it, the same cast again); a lower one is ignored, since mirrors forward an
    /// origin's casts late and out of order. A cast from a different origin replaces the record.
    /// A card that does not decode is not recorded.
    private func recordPresenceCast(_ cast: WireCast) {
        guard cast.channel == MeshCastChannel.runnerPresence, let hostID = cast.key else { return }
        if let seen = presenceHighestCastByHost[hostID],
           seen.originHostID == cast.originHostID,
           seen.castSeq > cast.castSeq {
            return
        }
        guard cast.deleted || RunnerPresence.decode(cast) != nil else { return }
        presenceHighestCastByHost[hostID] = cast
    }

    /// A catch-up RESET for one origin: the holder's compacted snapshot replaces what the node
    /// held from that origin, except where the node has already seen something newer.
    ///
    /// The holder turns live casts on before it reads its snapshot, so a newer live card can
    /// overtake it, and another link's reset (a mirror's) can carry a newer card first. Per host
    /// of the origin (held from it, in the batch, or with a record of it), with S = the record
    /// (`presenceHighestCastByHost`, any route) and R = the batch's row for the host:
    ///  1. S wins when S ≥ R, or when there is no row and S > tipSeq. S is what the node ends up
    ///     holding: its card is folded (a no-op when already held) or, for a tombstone, the host
    ///     is removed (a reset never resurrects a host whose removal was seen higher).
    ///  2. Otherwise the row applies (a card, or a tombstone: removed).
    ///  3. A host with no row and no winning record: only when `absenceRemoves` (the origin's own
    ///     complete answer, whose snapshot lists every key it holds, since compaction keeps the
    ///     newest row per key and never sweeps a tombstone) is it removed, and its record becomes
    ///     a tombstone at tipSeq (memory only), so only a cast above the tip brings it back. A
    ///     mirror's reset can lack a key it merely never received, and the first chunk of a
    ///     chunked answer lacks the keys of the later ones: there the host and its record stay.
    /// Then every row is recorded. The cursor becomes max(cursor, tipSeq, highest record of the
    /// origin): it never falls, except when the origin is forgotten (`forgetRunnerPresenceOrigin`).
    /// Known limit: an origin whose cast store was re-created restarts its sequence low, and its
    /// fresh casts stay below the record and the cursor until it passes them or is forgotten.
    private func applyRunnerPresenceReset(_ batch: CastCatchUp, absenceRemoves: Bool) -> Bool {
        let origin = batch.originHostID
        var seenBuilt: [String: WireCast] = [:]
        for (hostID, seen) in presenceHighestCastByHost where seen.originHostID == origin {
            seenBuilt[hostID] = seen
        }
        var rowBuilt: [String: WireCast] = [:]
        for cast in batch.casts
        where cast.channel == MeshCastChannel.runnerPresence && cast.originHostID == origin {
            guard let hostID = cast.key else { continue }
            if let row = rowBuilt[hostID], row.castSeq >= cast.castSeq { continue }
            rowBuilt[hostID] = cast
        }
        let seenByHost = seenBuilt
        let rowByHost = rowBuilt
        func seenWins(_ hostID: String) -> Bool {
            guard let seen = seenByHost[hostID] else { return false }
            if let row = rowByHost[hostID] { return seen.castSeq >= row.castSeq }
            return seen.castSeq > batch.tipSeq
        }
        var changed = false
        // Held from this origin, or recorded for it, with no row and no winning record: removed
        // only in the origin's own complete answer, and then remembered as removed at the tip.
        let held = runnerPresenceOriginByHost.compactMap { $0.value == origin ? $0.key : nil }
        let absent = Set(held).union(seenByHost.keys)
            .filter { rowByHost[$0] == nil && !seenWins($0) }
        if absenceRemoves {
            for hostID in absent.sorted() {
                changed = removeRunnerPresence(hostID) || changed
                presenceHighestCastByHost[hostID] = WireCast(
                    originHostID: origin,
                    channel: MeshCastChannel.runnerPresence,
                    castSeq: batch.tipSeq,
                    mode: .state,
                    key: hostID,
                    typeID: RunnerPresence.typeID,
                    payload: Data(),
                    deleted: true,
                    // Never sent: the record only ranks later casts by sequence.
                    sentAt: seenByHost[hostID]?.sentAt ?? .distantPast)
            }
        }
        // Per host, the winning record or else the row. A card overwrites in place, so an
        // unchanged card does not flap out and back.
        let hosts = Set(rowByHost.keys).union(seenByHost.keys.filter(seenWins))
        for hostID in hosts.sorted() {
            guard let cast = seenWins(hostID) ? seenByHost[hostID] : rowByHost[hostID] else { continue }
            if !cast.deleted, let presence = RunnerPresence.decode(cast) {
                presenceLiveTouchedHosts.insert(hostID)
                changed = foldRunnerPresence(
                    hostID: hostID, originHostID: origin, presence: presence) || changed
            } else {
                changed = removeRunnerPresence(hostID) || changed
            }
        }
        for row in rowByHost.values { recordPresenceCast(row) }
        let highestSeen = presenceHighestCastByHost.values
            .filter { $0.originHostID == origin }
            .map(\.castSeq)
            .max() ?? 0
        runnerPresenceCursorByOrigin[origin] = max(
            runnerPresenceCursorByOrigin[origin] ?? 0, batch.tipSeq, highestSeen)
        return changed
    }

    /// Whether a key a reset lacks counts as removed: only in the origin's own (the delivering
    /// link IS the origin) and complete (the reset is the whole answer: `reset` rides only the
    /// first chunk, `complete` only the last) snapshot. The app's store applies the same test
    /// (`AppStore.mergePeerStateReset`).
    static func resetAbsenceRemoves(_ batch: CastCatchUp, from deliveringDeviceID: String?) -> Bool {
        batch.reset && batch.complete && deliveringDeviceID == batch.originHostID
    }

    /// Forgets `origin`'s runner presence in one step: every card held from it (removed as a
    /// reset removes a host it lacks, so the same change events go out), its cursor, and every
    /// record of its casts. For where the app forgets the origin's casts (its cursor for it goes
    /// to zero, so the next reset may carry lower sequences, from a re-created store, which an
    /// old record or cursor would refuse): `revokeNodePairedDevice`, `resetIdentityAndPairings`.
    /// Never this machine's own id: its card is not a peer's cast, and `lastPublishedRunnerPresence`
    /// would suppress putting it back. A removed card asks for a drain and a rebalance sweep, as a
    /// changed fold does at ingress (`clientIngestCast`), but only while a client is committed: a
    /// stopped node starts no work.
    func forgetRunnerPresenceOrigin(_ origin: String) {
        guard origin != serverDependencies.ownerDeviceIDProvider.value() else { return }
        var changed = false
        let held = runnerPresenceOriginByHost.compactMap { $0.value == origin ? $0.key : nil }
        for hostID in held.sorted() {
            changed = removeRunnerPresence(hostID) || changed
        }
        runnerPresenceCursorByOrigin[origin] = nil
        presenceHighestCastByHost = presenceHighestCastByHost.filter {
            $0.value.originHostID != origin
        }
        guard changed, currentCommittedClient() != nil else { return }
        requestDispatchDrain()
        scheduleRebalanceSweep()
    }

    /// Every origin the node keeps runner-presence state for: a cursor, a held card or a record.
    func runnerPresenceOrigins() -> Set<String> {
        Set(runnerPresenceCursorByOrigin.keys)
            .union(runnerPresenceOriginByHost.values)
            .union(presenceHighestCastByHost.values.map(\.originHostID))
    }

    /// Drops `hostID`'s card, if held, and marks the host so the durable seed cannot restore it.
    private func removeRunnerPresence(_ hostID: String) -> Bool {
        presenceLiveTouchedHosts.insert(hostID)
        guard runnerPresenceByHost.removeValue(forKey: hostID) != nil else { return false }
        runnerPresenceOriginByHost[hostID] = nil
        eventsContinuation.yield(.runnerPresenceRemoved(hostID: hostID))
        viewChanges.bump()
        return true
    }

    /// Join the node's own folded presence cards with the three facts only the host observes
    /// (§3.1). Every one of them defaults to its *pre-slice-3* value when unobserved, so a host
    /// with no dispatch delegate — or one that reports `.unobserved` — ranks exactly as it did
    /// before: readiness unconstrained, nobody welcome-capable, nobody a proven pin holder.
    func dispatchCandidates(
        facts: HydrangeaPlacementFacts = .unobserved
    ) -> [MeshDispatchScorer.Candidate] {
        guard let peerSnapshot else { return [] }
        let peers = Dictionary(
            peerSnapshot.peers.map { ($0.deviceID, $0) },
            uniquingKeysWith: { first, _ in first })
        // T3 backstop (tenancy plan §7.1.2 table F): a card whose host or origin is pinned here as
        // a guest is never a dispatch target, whatever kind it declares. Runner guests (holding
        // `mesh.runner`) are ranked from T7. Synchronous, so it reads the published snapshot.
        let guestPins = Dictionary(
            pairedDeviceSnapshot.filter(\.isGuest).map { ($0.deviceID, $0) },
            uniquingKeysWith: { first, _ in first })
        let excluded = runnerPresenceByHost.keys.filter { hostID in
            guestPins[hostID] != nil
                || runnerPresenceOriginByHost[hostID].map { guestPins[$0] != nil } == true
        }
        for hostID in excluded.sorted() {
            let guestID = guestPins[hostID] != nil
                ? hostID : (runnerPresenceOriginByHost[hostID] ?? hostID)
            let holdsRunner = guestPins[guestID]?.grant?.holds(.meshRunner) ?? false
            logGuestExclusionOnce(
                site: "dispatch", deviceID: guestID,
                "dispatch: guest \(guestID.prefix(8)) excluded "
                    + (holdsRunner ? "(runner guests wait for T7)" : "(no mesh.runner)"))
        }
        let excludedSet = Set(excluded)
        return runnerPresenceByHost.compactMap { hostID, presence in
            guard !excludedSet.contains(hostID), let peer = peers[hostID] else { return nil }
            return MeshDispatchScorer.Candidate(
                hostID: hostID,
                presence: presence,
                live: peer.connected,
                canAcknowledgeDispatch: peer.canAcknowledgeDispatch,
                canReceiveSessionTransfer: peer.canReceiveSessionTransfer,
                welcomeCanMaterializeProjects:
                    facts.materializeCapableHostIDs.contains(hostID),
                // A nonnil ready set is authoritative and a peer absent from it is ineligible in
                // every tier; `nil` means this host does not observe readiness at all.
                projectionHostIsReady: facts.readyHostIDs?.contains(hostID) ?? true,
                // Absent ⇒ `.unknown`: never optimistic holder eligibility.
                heldPinnedState: facts.heldPinnedStateByHost[hostID] ?? .unknown,
                originCanSupplyProjectKey: facts.keySupplyHostIDs.contains(hostID),
                shardResidency: facts.shardResidencyByHost[hostID] ?? .unknown)
        }.sorted { $0.hostID < $1.hostID }
    }

    /// One drain at a time. A request that arrives while one runs is remembered, and the drain
    /// runs once more when the current one finishes (`dispatchDrainFinished`): the request may
    /// carry a card the running pass ranked before it arrived.
    public func requestDispatchDrain() {
        guard dispatchDrainTask == nil else {
            dispatchDrainRequestedAgain = true
            return
        }
        startDispatchDrain(onlyIfParked: false)
    }

    /// The re-run entry (`dispatchDrainFinished`, `releaseDispatchOperation`): like
    /// `requestDispatchDrain`, but the pass it starts drains only when something is parked.
    func requestDispatchDrainAgain() {
        guard dispatchDrainTask == nil else {
            dispatchDrainRequestedAgain = true
            return
        }
        startDispatchDrain(onlyIfParked: true)
    }

    private func startDispatchDrain(onlyIfParked: Bool) {
        dispatchDrainRequestedAgain = false
        dispatchDrainTask = Task { [weak self] in
            guard let self else { return }
            // A re-run with nothing parked does nothing: no operation, no ranking, no callback.
            var parked = 1
            if onlyIfParked { parked = await self.parkedDispatchCount() }
            if parked > 0 { _ = await self.drainParkedDispatches() }
            await self.dispatchDrainFinished()
        }
    }

    func dispatchDrainFinished() {
        // Runs on the drain's own task: a cancelled one was already detached by
        // `cancelDispatchScheduling`, and a newer drain may own the slot now.
        guard !Task.isCancelled else { return }
        dispatchDrainTask = nil
        guard dispatchDrainRequestedAgain else { return }
        requestDispatchDrainAgain()
    }

    func cancelDispatchScheduling() {
        presencePublishTask?.cancel()
        presencePublishTask = nil
        dispatchDrainTask?.cancel()
        dispatchDrainTask = nil
        dispatchDrainRequestedAgain = false
        dispatchDrainAwaitsOperation = false
        rebalanceSweepTask?.cancel()
        rebalanceSweepTask = nil
    }

    /// Live casts and incremental catch-up rows. Each one is recorded as seen
    /// (`recordPresenceCast`) before the cursor check, so one the cursor skips still counts
    /// against a later reset.
    private func foldRunnerPresenceCasts(_ casts: [WireCast]) -> Bool {
        var changed = false
        for cast in casts where cast.channel == MeshCastChannel.runnerPresence {
            recordPresenceCast(cast)
            let cursor = runnerPresenceCursorByOrigin[cast.originHostID] ?? 0
            guard cast.castSeq > cursor, let hostID = cast.key else { continue }
            runnerPresenceCursorByOrigin[cast.originHostID] = cast.castSeq
            // Live and newer than the durable snapshot, card or tombstone alike: the seed skips
            // this host (see `seedRunnerPresence`).
            presenceLiveTouchedHosts.insert(hostID)
            if cast.deleted {
                guard runnerPresenceByHost.removeValue(forKey: hostID) != nil else { continue }
                runnerPresenceOriginByHost[hostID] = nil
                eventsContinuation.yield(.runnerPresenceRemoved(hostID: hostID))
                viewChanges.bump()
                changed = true
                continue
            }
            guard let presence = RunnerPresence.decode(cast) else { continue }
            changed = foldRunnerPresence(
                hostID: hostID,
                originHostID: cast.originHostID,
                presence: presence) || changed
        }
        return changed
    }

    private func foldRunnerPresence(
        hostID: String,
        originHostID: String,
        presence: RunnerPresence
    ) -> Bool {
        guard runnerPresenceByHost[hostID] != presence
                || runnerPresenceOriginByHost[hostID] != originHostID
        else { return false }
        runnerPresenceByHost[hostID] = presence
        runnerPresenceOriginByHost[hostID] = originHostID
        eventsContinuation.yield(.runnerPresenceChanged(
            hostID: hostID,
            presence: presence))
        viewChanges.bump()
        return true
    }

    private static func samePresenceContent(
        _ lhs: RunnerPresence?,
        _ rhs: RunnerPresence
    ) -> Bool {
        guard let lhs else { return false }
        return lhs.hostName == rhs.hostName
            && lhs.kind == rhs.kind
            && lhs.canRunAgents == rhs.canRunAgents
            && lhs.acceptsMeshDispatch == rhs.acceptsMeshDispatch
            && lhs.activeSessionCount == rhs.activeSessionCount
            && lhs.maxConcurrent == rhs.maxConcurrent
            && lhs.backends == rhs.backends
            && lhs.projects == rhs.projects
            && lhs.canCreateProjects == rhs.canCreateProjects
            // Both slice-3 fields are scoring inputs on every peer, so a change in either has to
            // republish; omitting them here would strand the mesh on a stale materializer set.
            && lhs.canMaterializeProjects == rhs.canMaterializeProjects
            && lhs.decryptableProjectKeyGenerations == rhs.decryptableProjectKeyGenerations
            // A scoring input too: a slot filling or freeing has to reach the mesh.
            && lhs.environmentProfile == rhs.environmentProfile
            // The evacuation fields (AGENT_EVACUATION R8, E-a) gate dispatch and refuge choice on
            // every peer, so a battery bucket or strain change on its own has to republish.
            && lhs.powerSource == rhs.powerSource
            && lhs.batteryBucket == rhs.batteryBucket
            && lhs.alwaysOn == rhs.alwaysOn
            && lhs.hostStrain == rhs.hostStrain
            && lhs.failureDomain == rhs.failureDomain
            && lhs.drill == rhs.drill
            && lhs.departing == rhs.departing
            // The election reads it on every peer: a standby taking or dropping a session has to
            // republish.
            && lhs.standbyCoverage == rhs.standbyCoverage
    }
}
