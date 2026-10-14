import Foundation
import HydrangeaProtocol
import HydrangeaMesh

public extension HydrangeaNode {
    /// Preserve the legacy two-second, change-driven publication debounce while moving its timer
    /// into the node. Presence remains a signal, never a heartbeat.
    func schedulePresencePublication() {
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
    func publishPresenceNow() async {
        guard let dispatch = delegates.dispatch,
              let hostID = serverDependencies.ownerDeviceIDProvider.value()
        else { return }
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
        lastPublishedRunnerPresence = card
        await serverDependencies.clientDependencies.castMigrationPort.publishRunnerPresence(card)
        _ = foldRunnerPresence(
            hostID: hostID,
            originHostID: hostID,
            presence: card)
    }
}

extension HydrangeaNode {
    func seedRunnerPresence(_ snapshot: [String: RunnerPresence]) {
        let removed = Set(runnerPresenceByHost.keys).subtracting(snapshot.keys)
        for hostID in removed {
            runnerPresenceByHost[hostID] = nil
            runnerPresenceOriginByHost[hostID] = nil
            eventsContinuation.yield(.runnerPresenceRemoved(hostID: hostID))
        }
        for (hostID, presence) in snapshot.sorted(by: { $0.key < $1.key }) {
            _ = foldRunnerPresence(
                hostID: hostID,
                originHostID: hostID,
                presence: presence)
        }
    }

    /// Fold at the actual node ingress before forwarding the unchanged event to the app. Returns
    /// whether scheduler-visible state changed, so duplicate live/catch-up delivery is inert.
    func ingestRunnerPresence(_ event: PeerClient.PeerCastEvent) -> Bool {
        switch event {
        case .live(let casts):
            return foldRunnerPresenceCasts(casts)
        case .catchUp(let batch):
            guard batch.channel == MeshCastChannel.runnerPresence else { return false }
            var changed = false
            if batch.reset {
                let stale = runnerPresenceOriginByHost.compactMap { hostID, origin in
                    origin == batch.originHostID ? hostID : nil
                }
                for hostID in stale {
                    runnerPresenceByHost[hostID] = nil
                    runnerPresenceOriginByHost[hostID] = nil
                    eventsContinuation.yield(.runnerPresenceRemoved(hostID: hostID))
                    changed = true
                }
                runnerPresenceCursorByOrigin[batch.originHostID] = 0
            }
            changed = foldRunnerPresenceCasts(batch.casts) || changed
            runnerPresenceCursorByOrigin[batch.originHostID] = max(
                runnerPresenceCursorByOrigin[batch.originHostID] ?? 0,
                batch.tipSeq)
            return changed
        }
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
        return runnerPresenceByHost.compactMap { hostID, presence in
            guard let peer = peers[hostID] else { return nil }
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

    public func requestDispatchDrain() {
        guard dispatchDrainTask == nil else { return }
        dispatchDrainTask = Task { [weak self] in
            guard let self else { return }
            _ = await self.drainParkedDispatches()
            await self.dispatchDrainFinished()
        }
    }

    func dispatchDrainFinished() {
        dispatchDrainTask = nil
    }

    func cancelDispatchScheduling() {
        presencePublishTask?.cancel()
        presencePublishTask = nil
        dispatchDrainTask?.cancel()
        dispatchDrainTask = nil
        rebalanceSweepTask?.cancel()
        rebalanceSweepTask = nil
    }

    private func foldRunnerPresenceCasts(_ casts: [WireCast]) -> Bool {
        var changed = false
        for cast in casts where cast.channel == MeshCastChannel.runnerPresence {
            let cursor = runnerPresenceCursorByOrigin[cast.originHostID] ?? 0
            guard cast.castSeq > cursor, let hostID = cast.key else { continue }
            runnerPresenceCursorByOrigin[cast.originHostID] = cast.castSeq
            if cast.deleted {
                guard runnerPresenceByHost.removeValue(forKey: hostID) != nil else { continue }
                runnerPresenceOriginByHost[hostID] = nil
                eventsContinuation.yield(.runnerPresenceRemoved(hostID: hostID))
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
