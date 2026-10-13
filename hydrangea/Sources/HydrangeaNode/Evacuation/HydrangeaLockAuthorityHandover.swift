import Foundation
import HydrangeaCore
import HydrangeaProtocol

// R15, lock authority (docs/AGENT_EVACUATION.md R15; HYDRANGEA_SHARDING §17.3, §17.5). A host that
// arbitrates a project's lock domains and then leaves would otherwise strand every remote session:
// "Waiting for the lock authority (…) — it is currently unreachable", until it returns. So it
// hands the authority over on the way out.
//
// No new wire verb. The handover rides what exists:
//
// **The departing authority** (`beginLockAuthorityHandover`, `completeLockAuthorityHandover`):
// 1. *Stop granting.* From the first evacuee of a project on, wire acquires for it answer
//    `.cancelled` (`lockAcquire` and `lockWouldBlock` read `evacuation.handover.closing`), so no
//    new grant lands in a table that is about to leave.
// 2. *Let in-flight grants release.* The moved sessions' own releases run through the existing
//    flows; the handover waits a bounded time for them.
// 3. *Publish the final ledger head.* `ledgerQuiesce` returns once every append has landed, and
//    each append already pushed its head (`onLockLedgerAdvanced`), so the head peers pull is the
//    last one.
//
// **The successor** (`reconsiderDepartedLockAuthorities`, `departingLockAuthoritiesWeSucceed`):
// 4. The successor is deterministic from presence: the lowest host ID among the other hosts that
//    can run agents, are connected, and are neither departing nor strained. Every host computes the
//    same answer from the same cards, so exactly one host claims. (The refuge that received the
//    domain's sessions is a better choice in principle; naming it to the others is what the
//    cooperative handover verb will add. See SHARDING §17.5.)
// 5. Once the departing host's own card says `departing` and it is no longer connected, the
//    successor drops it from the roster it uses for the §17.3 succession check
//    (`lockAuthorityKnownMembers`). `HydrangeaLockAuthority.remoteAuthority` then answers nil for
//    the projects it stamped, the successor arbitrates locally, and `HydrangeaService`'s existing
//    claim appends `authorityChanged(gen+1)` under the §10 head-advance rule.
// 6. The successor does not wait for its own first grant: it appends one inert `released` event
//    per project, which makes the claim at once, so a session on a third host stops waiting as
//    soon as the new head replicates to it.
//
// Only the successor drops the departing host, so two hosts can never both arbitrate; every other
// host keeps routing to the old stamp until the new head reaches it.

/// The handover's state on the departing host and the successor.
struct HydrangeaLockHandoverState: Sendable {
    /// Project each evacuee belonged to, read before the first move (a moved session leaves the
    /// lock contexts).
    var sessionProjects: [SessionID: UUID] = [:]
    var movedSessions: [UUID: Set<SessionID>] = [:]
    /// Projects whose authority is closing here: wire acquires answer `.cancelled`.
    var closing: Set<UUID> = []
    /// Project → the successor this host expects to take it.
    var handedOver: [UUID: String] = [:]
    /// `"<departed host>|<project>"` pairs this host has already claimed.
    var claimed: Set<String> = []
    var watcher: Task<Void, Never>?
}

/// Who succeeds a departing lock authority. Pure, so a test pins that exactly one host would.
enum HydrangeaLockSuccession {
    /// The host that takes over from `departing`, as `selfHostID` sees the mesh: the lowest host
    /// ID among the other hosts that run agents and are connected (or are `selfHostID`), not
    /// departing, not on low battery and not strained. Nil when there is no such host.
    static func successor(
        of departing: String, selfHostID: String?, presence: [String: RunnerPresence],
        connected: Set<String>
    ) -> String? {
        presence.filter { hostID, card in
            hostID != departing
                && card.canRunAgents
                && card.departing == nil
                && !card.isOnLowBattery
                && !card.isStrained
                && (hostID == selfHostID || connected.contains(hostID))
        }.keys.min()
    }
}

extension HydrangeaNode {
    typealias LockAuthorityClaimOperation = @Sendable (
        HydrangeaNode, HydrangeaLockProjectContext, String
    ) async -> Void

    /// The seam over the successor's claim, mirroring `evacuationTransferOperation`. Production
    /// appends one inert `released` event (no paths) to the project's lock ledger, which makes
    /// `HydrangeaService` claim the chain first, at `incumbent + 1`; a test counts the calls.
    @TaskLocal static var lockAuthorityClaimOperation: LockAuthorityClaimOperation = {
        node, project, domain in
        let input = HydrangeaService.ProjectInput(
            uuid: project.uuid, displayName: "", rootPath: project.rootPath,
            defaultBranch: project.defaultBranch)
        let record = HydrangeaLockLedgerRecord(
            kind: .released, domain: LockDomain(domain), session: nil, paths: [])
        _ = await node.durabilityRuntimeBox.withProducingRuntime { runtime in
            await runtime.appendLockEvent(record, project: input, sessionDeviceID: nil)
        }
    }

    /// Test seams: the connected peers, and the stamp of a project's lock chain.
    @TaskLocal static var lockHandoverConnectedOverride: Set<String>?
    @TaskLocal static var lockChainStampOverride: (@Sendable (UUID) -> String?)?

    /// How long the departing authority waits for the moved sessions' own lock releases.
    static var lockHandoverDrainSeconds: TimeInterval { 5 }
    /// How often a host looks for a departed authority it should succeed.
    static var lockHandoverWatchInterval: Duration { .seconds(5) }

    // MARK: The departing authority

    /// Before the first move: which project each evacuee belongs to.
    func noteLockProjects(of plan: HydrangeaEvacuationPlan) async {
        evacuation.handover.sessionProjects = [:]
        evacuation.handover.movedSessions = [:]
        guard lockAuthority != nil else { return }
        let movable = Set(plan.movable.map(\.sessionID))
        for context in await delegates.durability.lockContexts() {
            // A project with no lock ledger has no authority to hand over (`holdsLockAuthority`
            // finds no fold), so it needs no filter here.
            guard let project = context.project else { continue }
            for session in context.sessions {
                let id = SessionID(rawValue: session.sessionID)
                if movable.contains(id) { evacuation.handover.sessionProjects[id] = project.uuid }
            }
        }
    }

    /// A session landed on `refuge`. If this host holds lock authority over its project, that
    /// project's authority starts closing (R15 step 1).
    func beginLockAuthorityHandover(forSession sessionID: SessionID, to refuge: String) async {
        guard let uuid = evacuation.handover.sessionProjects[sessionID] else { return }
        evacuation.handover.movedSessions[uuid, default: []].insert(sessionID)
        guard !evacuation.handover.closing.contains(uuid), await holdsLockAuthority(for: uuid)
        else { return }
        closeLockAuthority(for: uuid)
    }

    /// After the last move: drain, publish the final head, and record the successor.
    func completeLockAuthorityHandover(run: HydrangeaEvacuationRun) async {
        let closing = evacuation.handover.closing
        guard !closing.isEmpty, lockAuthority != nil else { return }
        let selfHostID = serverDependencies.ownerDeviceIDProvider.value()
        let connected = connectedPeerIDs()
        guard let successor = HydrangeaLockSuccession.successor(
            of: selfHostID ?? "", selfHostID: nil, presence: runnerPresenceByHost,
            connected: connected)
        else {
            // Nobody to take it: keep arbitrating rather than refuse every acquire for nothing.
            evacuation.handover.closing = []
            return
        }
        // A scoped run hands over a project only when nothing of it stays behind.
        var handOver = closing
        if case .sessions = run.request.scope {
            for context in await delegates.durability.lockContexts() {
                guard let project = context.project, closing.contains(project.uuid) else { continue }
                let moved = evacuation.handover.movedSessions[project.uuid] ?? []
                let staying = context.sessions.contains {
                    $0.liveness == .liveController && !moved.contains(SessionID(rawValue: $0.sessionID))
                }
                if staying { handOver.remove(project.uuid) }
            }
        }
        evacuation.handover.closing = handOver

        await drainMovedSessionLocks(of: handOver)
        // Every append has landed and pushed its head: the last head is the one peers pull.
        await serverDependencies.lockEngine.ledgerQuiesce()
        for uuid in handOver { evacuation.handover.handedOver[uuid] = successor }
    }

    /// Waits, on the node's clock, for the moved sessions to drop their locks here.
    private func drainMovedSessionLocks(of projects: Set<UUID>) async {
        let sessions = projects.flatMap { evacuation.handover.movedSessions[$0] ?? [] }
        let clock = serverDependencies.clock
        let deadline = clock.now().addingTimeInterval(Self.lockHandoverDrainSeconds)
        while clock.now() < deadline {
            var held = false
            for session in sessions
            where !(await serverDependencies.lockEngine.heldPaths(session).isEmpty) {
                held = true
                break
            }
            if !held { return }
            do { try await clock.sleep(.milliseconds(250)) } catch { return }
        }
    }

    /// The departure ended without the host going (the trigger re-armed, or an explicit run
    /// finished): arbitrate again.
    func reopenLockAuthority() {
        evacuation.handover.closing = []
        evacuation.handover.handedOver = [:]
        evacuation.handover.sessionProjects = [:]
        evacuation.handover.movedSessions = [:]
    }

    /// Whether this host is the authority for `uuid`'s lock domains: a lock ledger exists and no
    /// other roster member stamped it (`remoteAuthority` is nil).
    private func holdsLockAuthority(for uuid: UUID) async -> Bool {
        guard let lockAuthority, await lockAuthority.remoteAuthority(projectUUID: uuid) == nil
        else { return false }
        let fold = await durabilityRuntimeBox.withRuntime { runtime in
            await runtime.lockFold(projectUUID: uuid)
        } ?? nil
        return fold != nil
    }

    /// The §17.5 gate: a closing project's wire acquires are refused, fail closed.
    func lockAuthorityIsClosing(for projectUUID: UUID) -> Bool {
        evacuation.handover.closing.contains(projectUUID)
    }

    // MARK: The successor

    /// Hosts whose lock authority this host takes over, for `lockAuthorityKnownMembers`: the
    /// departing hosts whose own card says so, that are no longer connected, and that this host
    /// succeeds. Never a host this host does not succeed, so no two hosts both arbitrate.
    func departingLockAuthoritiesWeSucceed() -> Set<String> {
        guard let selfHostID = serverDependencies.ownerDeviceIDProvider.value() else { return [] }
        let connected = connectedPeerIDs()
        var out: Set<String> = []
        for (hostID, card) in runnerPresenceByHost
        where hostID != selfHostID && card.departing != nil
            && runnerPresenceOriginByHost[hostID] == hostID && !connected.contains(hostID)
        {
            let successor = HydrangeaLockSuccession.successor(
                of: hostID, selfHostID: selfHostID, presence: runnerPresenceByHost,
                connected: connected)
            if successor == selfHostID { out.insert(hostID) }
        }
        return out
    }

    /// Claims, once, each project's lock chain that a departed host stamped and this host
    /// succeeds (R15 step 6). Safe to call as often as wanted.
    func reconsiderDepartedLockAuthorities() async {
        guard lockAuthority != nil, let selfHostID = serverDependencies.ownerDeviceIDProvider.value()
        else { return }
        let departed = departingLockAuthoritiesWeSucceed()
        guard !departed.isEmpty else { return }
        let claim = Self.lockAuthorityClaimOperation
        for context in await delegates.durability.lockContexts() {
            // A project with no lock domains has no chain, so no stamp (nil) and no claim.
            guard let project = context.project,
                let stamped = await lockChainStamp(for: project.uuid, selfHostID: selfHostID),
                departed.contains(stamped)
            else { continue }
            let key = "\(stamped)|\(project.uuid.uuidString)"
            guard evacuation.handover.claimed.insert(key).inserted else { continue }
            let domain =
                context.sessions.compactMap { $0.domainRef }.filter { !$0.isEmpty }.sorted().first
                ?? project.defaultBranch
            await claim(self, project, domain)
        }
    }

    /// The peers this host is connected to right now. A test may override it.
    func connectedPeerIDs() -> Set<String> {
        Self.lockHandoverConnectedOverride
            ?? Set(peerSnapshot?.peers.filter(\.connected).map(\.deviceID) ?? [])
    }

    /// The device that stamped `uuid`'s lock chain, when it is not this host. A test may override
    /// it.
    func lockChainStamp(for uuid: UUID, selfHostID: String) async -> String? {
        if let override = Self.lockChainStampOverride { return override(uuid) }
        return await durabilityRuntimeBox.withRuntime { runtime in
            await runtime.remoteLockAuthority(projectUUID: uuid, localDeviceID: selfHostID)
        } ?? nil
    }

    /// Closes `uuid`'s authority here: wire acquires for it are refused until the departure ends.
    func closeLockAuthority(for uuid: UUID) {
        evacuation.handover.closing.insert(uuid)
    }

    func startLockHandoverWatcher() {
        guard evacuation.handover.watcher == nil else { return }
        evacuation.handover.watcher = Task { [weak self] in
            while !Task.isCancelled {
                guard let clock = self?.serverDependencies.clock else { return }
                do { try await clock.sleep(Self.lockHandoverWatchInterval) } catch { return }
                guard !Task.isCancelled else { return }
                await self?.reconsiderDepartedLockAuthorities()
            }
        }
    }

    func stopLockHandoverWatcher() {
        evacuation.handover.watcher?.cancel()
        evacuation.handover.watcher = nil
    }
}
