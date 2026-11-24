import Foundation
import HydrangeaCore
import HydrangeaProtocol

/// The node facade's live project convergence (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md,
/// wave 1): the follow loop, watcher-triggered capture and standby coverage of
/// `HydrangeaNodeConvergence`, wired to the node's own fence, capture claim, durability port and
/// presence.
public extension HydrangeaNode {
    /// Run with the mesh ref lease held, before an integration into `branch` of `project`: follow
    /// every other writer first, then wait until this copy of the branch is not strictly behind
    /// any of them. Throws `HydrangeaConvergenceBehind` when it still is after `timeout` seconds
    /// of node time. Without a convergence delegate there is nothing to follow, and it returns.
    func convergeBeforeIntegration(
        _ project: HydrangeaConvergenceProject, branch: String, timeout: TimeInterval
    ) async throws {
        guard let service = ensureConvergenceService() else { return }
        try await service.convergeBeforeIntegration(project, branch: branch, timeout: timeout)
    }

    /// Follow every other writer's lanes for one checkout now, outside the 2 s loop.
    @discardableResult
    func convergeProjectNow(_ project: HydrangeaConvergenceProject) async
        -> [HydrangeaMaterializationPin]
    {
        guard let service = ensureConvergenceService() else { return [] }
        return await service.converge(project)
    }

    /// A session reached a turn end, Done or archive: capture its worktree now rather than after
    /// the watcher's quiet period. A followed lane gets a step fence with no checkpoint: the cut
    /// is the turn boundary (B5 §3.5).
    func noteSessionSettled(_ sessionID: SessionID) async {
        await ensureConvergenceService()?.noteSessionSettled(sessionID.rawValue)
        await laneService?.noteStepCheckpoint(
            sessionID, stepIndex: nil, transcriptSeq: nil, checkpoint: nil, nativeCut: nil)
    }

    /// An integration landed in `projectUUID` on this host: capture its root now.
    func noteIntegrationLanded(projectUUID: UUID, branch: String) async {
        await ensureConvergenceService()?.noteIntegrationLanded(projectUUID: projectUUID)
    }

    /// What this host publishes as `RunnerPresence.standbyCoverage`.
    var standbyCoverage: [HydrangeaStandbyCoverage] {
        get async { await convergenceService?.standbyCoverage ?? [] }
    }

    /// Replaces the "Standby Mac" setting (B5 §5.4). Since B6 it pins the owner's election: the
    /// Mac it names is every session's standby whenever it qualifies. The host it names starts or
    /// stops publishing coverage at the next pass; the presence card follows through the normal
    /// debounce.
    func setStandbyDevice(_ deviceID: String?) async {
        let normalized = deviceID.flatMap { $0.isEmpty ? nil : $0 }
        guard configuration.standbyDeviceID != normalized else { return }
        configuration.standbyDeviceID = normalized
        standbyAssignments.setPin(normalized)
        await convergenceService?.refreshStandby()
    }

    /// The standby this host, as the owner, names for `sessionID` (B6): the one its election
    /// chose (nil when no peer qualifies), or the "Standby Mac" for a session the election has not
    /// run for (a project left out, or before the first pass). Never awaits, so the host can stamp
    /// it on a summary it builds synchronously.
    nonisolated func electedStandby(for sessionID: SessionID) -> String? {
        standbyAssignments.standby(for: sessionID)
    }

    /// Replaces the election's policy (B6). Off: the owner names only the "Standby Mac".
    func setStandbyElectionPolicy(_ policy: HydrangeaStandbyElectionPolicy) async {
        guard configuration.standbyElection != policy else { return }
        configuration.standbyElection = policy
        await convergenceService?.refreshStandby()
    }

    /// B4's election members for `candidate` (B5 §5.3): `local` as the host judged it, plus every
    /// peer whose presence covers this session at the owner's generation, with this host's
    /// "Standby Mac" as the designated standby.
    func standbyEvidence(
        for candidate: HydrangeaResuscitationCandidate, local: HydrangeaResuscitationMember
    ) async -> HydrangeaStandbyEvidence.Result {
        let now = serverDependencies.clock.now()
        let connected = connectedPeerIDs()
        var peers: [HydrangeaStandbyEvidence.Peer] = []
        for (hostID, presence) in runnerPresenceByHost.sorted(by: { $0.key < $1.key }) {
            var fresh = connected.contains(hostID)
            if !fresh, let seen = await convergenceService?.lastSeen(hostID) {
                fresh = now.timeIntervalSince(seen) <= HydrangeaStandbyEvidence.freshnessWindow
            }
            peers.append(.init(deviceID: hostID, presence: presence, fresh: fresh))
        }
        return HydrangeaStandbyEvidence.members(
            candidate: candidate, local: local,
            localCoverage: await standbyCoverage,
            peers: peers, designatedStandby: configuration.standbyDeviceID)
    }
}

extension HydrangeaNode {
    /// Builds the service on first use (start, or an integration before start) and starts its
    /// loops when the node is running.
    func startConvergence() async {
        guard let service = ensureConvergenceService() else { return }
        await service.start()
    }

    @discardableResult
    func ensureConvergenceService() -> HydrangeaNodeConvergence? {
        if let convergenceService { return convergenceService }
        guard let delegate = delegates.convergence else { return nil }
        let service = HydrangeaNodeConvergence(environment: makeConvergenceEnvironment(delegate))
        convergenceService = service
        return service
    }

    private func makeConvergenceEnvironment(
        _ delegate: any HydrangeaConvergenceHostDelegate
    ) -> HydrangeaNodeConvergenceEnvironment {
        let port = durabilityPort
        let fence = projectMutationFence
        let claims = transferClaimAuthority
        let runtimeBox = durabilityRuntimeBox
        let durability = delegates.durability
        let engine = transferEngine
        let clock = serverDependencies.clock
        let owner = serverDependencies.ownerDeviceIDProvider
        let log = diagnosticsLog
        var environment = HydrangeaNodeConvergenceEnvironment(
            clock: clock,
            delegate: delegate,
            fence: fence,
            followablePins: { await port.followablePins(projectUUID: $0) },
            applyFollowedPinObjects: { pin, path in
                await port.applyFollowedPinObjects(pin, repositoryPath: path)
            },
            captureTargets: {
                // Only what the cadence pass would capture, and only while it runs.
                guard await runtimeBox.withProducingRuntime({ _ in true }) == true else {
                    return []
                }
                var targets: [HydrangeaCaptureTarget] = []
                for project in await durability.projectInputs() {
                    targets.append(.init(
                        stream: .project(project.uuid), path: project.rootPath,
                        project: project, session: nil))
                }
                for session in await durability.capturableSessions() {
                    targets.append(.init(
                        stream: .session(session.sessionID), path: session.worktreePath,
                        project: session.project, session: session))
                }
                return targets
            },
            capture: { target in
                // The producer's own rule: an active transfer this host cannot attribute closes
                // every capture, watcher-triggered ones included.
                guard !(await engine.unresolvedActiveTransferProjects().closesCapture) else {
                    return false
                }
                let now = clock.now()
                if let session = target.session {
                    let lease = await claims.acquireDurabilityCapture(
                        sessionIDs: [SessionID(rawValue: session.sessionID)])
                    var ran: Bool?
                    if !lease.sessionIDs.isEmpty {
                        ran = await port.captureNow(
                            project: target.project, session: session, now: now)
                    }
                    await claims.releaseDurabilityCapture(lease)
                    return ran == true
                }
                let lease = await fence.tryAcquireReaders(projectUUIDs: [target.project.uuid])
                guard lease.projectUUIDs.contains(target.project.uuid) else {
                    await fence.releaseReader(lease)
                    return false
                }
                let ran = await port.captureNow(project: target.project, session: nil, now: now)
                await fence.releaseReader(lease)
                return ran == true
            },
            localDeviceID: { owner.value() },
            standbyDeviceID: { [weak self] in await self?.configuration.standbyDeviceID },
            connectedPeerIDs: { [weak self] in await self?.connectedPeerIDs() ?? [] },
            coverageChanged: { [weak self] in await self?.schedulePresencePublication() },
            log: { line in
                log.append(subsystem: .durability, message: line, at: clock.now())
                await delegate.convergenceDidLog(line)
            })
        environment.laneCoverage = { [weak self] in
            await self?.laneService?.coverageState ?? HydrangeaLaneCoverageState()
        }
        environment.rootLaneLive = { [weak self] namespace, writer in
            await self?.laneService?.rootLaneLive(namespace, writer: writer) ?? false
        }
        environment.rootLaneFlush = { [weak self] namespace, writer in
            await self?.laneService?.flushRootMarker(namespace, writer: writer)
        }
        standbyAssignments.setPin(configuration.standbyDeviceID)
        environment.assignments = standbyAssignments
        environment.electionInputs = { [weak self] in await self?.standbyElectionInputs() }
        environment.servedResetProgress = { [weak self] in
            await self?.laneService?.servedResetProgress() ?? [:]
        }
        environment.servedResetAcks = { [weak self] in
            await self?.laneService?.servedResetAcks() ?? [:]
        }
        environment.servedResetFacts = { [weak self] id, peer in
            await self?.laneService?.servedResetFacts(id, peer: peer)
        }
        environment.servedMirrorHolders = { [weak self] in
            await self?.laneService?.servedMirrorHolders() ?? [:]
        }
        return environment
    }

    /// One pass of the owner's election (B6): this host's card, the pin, and every other host's
    /// card with its path. A peer is on a direct path while it has a live connection that is not
    /// the relay; its round trip is the low-latency tier's median heartbeat, where it measures one.
    func standbyElectionInputs() async -> HydrangeaStandbyElectionInputs? {
        guard let local = serverDependencies.ownerDeviceIDProvider.value() else { return nil }
        let mesh = Dictionary(
            (peerSnapshot?.peers ?? []).map { ($0.deviceID, $0) }, uniquingKeysWith: { a, _ in a })
        // T3 backstop (tenancy plan §3.5 item 6): a guest pin is never a standby or a mirror,
        // whatever its card declares. Presence comes only from peers this node dials, which holds
        // no guest, but a later change to the dial rule must not open the election.
        let guests = await guestPinIDs()
        var peers: [HydrangeaStandbyElection.Peer] = []
        for (hostID, presence) in runnerPresenceByHost.sorted(by: { $0.key < $1.key })
        where hostID != local {
            if guests.contains(hostID) {
                logGuestExclusionOnce(
                    site: "standby", deviceID: hostID,
                    "standby: guest \(hostID.prefix(8)) excluded")
                continue
            }
            let peer = mesh[hostID]
            let direct = peer.map {
                $0.connected && $0.transport != nil && $0.transport != .relay
            } ?? false
            let rtt = await resuscitationMonitor?.pathQualification(for: hostID)?
                .medianRTTMilliseconds
            peers.append(.init(
                deviceID: hostID, presence: presence, directPath: direct, rttMilliseconds: rtt))
        }
        return HydrangeaStandbyElectionInputs(
            policy: configuration.standbyElection, localDeviceID: local,
            ownerPresence: runnerPresenceByHost[local], pin: configuration.standbyDeviceID,
            peers: peers)
    }
}
