import Foundation
import HydrangeaCore
import HydrangeaProtocol

// os.Logger on Darwin; the stderr shim in Support/PortableLogging.swift elsewhere.
#if canImport(os)
import os
#endif

/// Lock-lifecycle tracing for the node-owned authority. Same subsystem and category as the engine's
/// own logger, so `LOCKTRACE` greps and `log stream --predicate 'subsystem == "com.nucleic"'` see
/// one interleaved stream; a distinct symbol because the engine's is module-internal to core.
private let lockAuthorityLog = Logger(subsystem: "com.nucleic", category: "locks")

// Hydrangea lock arbitration (HYDRANGEA_SHARDING §17.5): this host is the lock authority for
// the projects it controls (§17.3); a remote session's acquire/release routes here and
// runs through the same `HydrangeaLockManager` as local sessions — single-actor semantics
// preserved, the suspension just spans the wire.
//
// This is the app's wire trio transposed onto the node, with exactly three substitutions:
// `controllers[sid] != nil` becomes `isLocalLiveSession(_:in:)` against a snapshot,
// `remoteLockSessions` becomes the authority's own map, and `lockManager` becomes `engine` — the
// same object, borrowed. Every comment below is the normative statement of a §17.5 refusal.
extension HydrangeaLockAuthority {
    func wouldBlock(_ request: HydrangeaLockRequest, from deviceID: String) async -> Bool {
        await engine.wouldBlock(
            SessionID(rawValue: request.sessionID), domain: LockDomain(request.domainRef),
            files: request.paths ?? [])
    }

    func acquire(_ request: HydrangeaLockRequest, from deviceID: String) async
        -> HydrangeaLockDecisionMsg.Outcome
    {
        guard let paths = request.paths, !paths.isEmpty else { return .cancelled }
        let sid = SessionID(rawValue: request.sessionID)
        // Fetched exactly once, before the first refusal, and reused. Fetching it lazily inside the
        // guard, or twice, would open a window where the two refusals disagree about locality — and
        // caching it across decisions would be the §13.5 stale-locality bug.
        let contexts = await durability.lockContexts()
        // AUTHORIZATION (§17.5). `sessionID` is attacker-chosen data on the wire, not a
        // capability, so a peer must not be able to name a session it doesn't own. Two refusals:
        //
        // 1. A session running HERE arbitrates locally through `arbitrate` and never routes over
        //    the wire. Accepting a remote acquire under its id would let a peer record itself as
        //    that session's origin and then release its locks mid-edit (see `release`).
        // 2. A session already claimed by a DIFFERENT device while that device still holds locks
        //    for it. A stale claim holding nothing stays re-claimable, so a transferred session
        //    arbitrating from its new host isn't wedged out.
        guard !isLocalLiveSession(request.sessionID, in: contexts) else {
            lockAuthorityLog.error("LOCKTRACE wire-acquire REFUSED(local-session) session=\(sid.rawValue, privacy: .public) from=\(deviceID, privacy: .public)")
            return .cancelled
        }
        if let origin = remoteLockSessions[sid], origin.deviceID != deviceID,
            !(await engine.heldPaths(sid).isEmpty)
        {
            lockAuthorityLog.error("LOCKTRACE wire-acquire REFUSED(owned-by-other) session=\(sid.rawValue, privacy: .public) from=\(deviceID, privacy: .public) owner=\(origin.deviceID, privacy: .public)")
            return .cancelled
        }
        // Record the session's origin: it has no local controller, so this map is the reap
        // exemption (its parked waiter isn't culled as "gone" — its own host re-acquires after a
        // crash, the LOCKING §6.2 restart argument mesh-wide), the ledger attribution source
        // (device + project) for its events, AND the authorization record a later release checks.
        remoteLockSessions[sid] = RemoteLockSession(
            deviceID: deviceID, projectUUID: request.projectUUID)
        // A holder that comes back after its locks expired arbitrates afresh, like any chat.
        expiredRemoteSessions[sid] = nil
        switch await engine.acquire(sid, domain: LockDomain(request.domainRef), files: paths) {
        case .granted, .grantedNeedsReground, .updateConflict:
            // Update-on-grant/re-ground run on the session's own host against its worktree;
            // the authority's answer is simply "you hold the locks".
            return .granted
        case .cancelled:
            if await engine.heldPaths(sid).isEmpty { remoteLockSessions[sid] = nil }
            return .cancelled
        }
    }

    @discardableResult
    func release(_ request: HydrangeaLockRequest, from deviceID: String) async -> Bool {
        let sid = SessionID(rawValue: request.sessionID)
        // AUTHORIZATION (§17.5). Releasing is the destructive half of arbitration — it hands the
        // session's files to whoever is queued behind them — so it is honored ONLY from the device
        // that owns the session. `deviceID` is the authenticated peer identity; the origin record
        // is written when that device acquires (which is itself now ownership-checked). Without
        // this, any control-scope peer could free ANY session's locks by naming its id, including
        // a session running locally on this host, mid-edit.
        //
        // Refusing is safe: it leaves the lock held (fail closed, §17.3). The owning host's own
        // landing-driven release retries, and the manual force-release remains the escape hatch.
        // The in-memory binding is the fast path. After an authority process restart the lock
        // engine and replicated fold are restored but this map is not; recover the authenticated
        // origin from the ledger rather than making every legitimate release permanently fail.
        // Its locks already expired while its device was unreachable (`expireUnreachableHolders`):
        // there is nothing left to release, and refusing would leave the returning host retrying
        // this release forever. Acknowledged only from the device that held them.
        if remoteLockSessions[sid] == nil, let expired = expiredRemoteSessions[sid],
           expired.deviceID == deviceID, expired.projectUUID == request.projectUUID,
           await engine.heldPaths(sid).isEmpty
        {
            expiredRemoteSessions[sid] = nil
            lockAuthorityLog.notice("LOCKTRACE wire-release ACK(expired) session=\(sid.rawValue, privacy: .public) from=\(deviceID, privacy: .public)")
            return true
        }
        let origin: RemoteLockSession?
        if let live = remoteLockSessions[sid] {
            origin = live
        } else {
            let contexts = await durability.lockContexts()
            guard !isLocalLiveSession(request.sessionID, in: contexts) else {
                lockAuthorityLog.error("LOCKTRACE wire-release REFUSED(local-session) session=\(sid.rawValue, privacy: .public) from=\(deviceID, privacy: .public)")
                return false
            }
            let fold = await runtimeBox.withRuntime { runtime in
                await runtime.lockFold(projectUUID: request.projectUUID)
            } ?? nil
            let domain = fold?.domains[request.domainRef]
            // Preserve nil attribution as a refusal. `compactMap` would silently discard an
            // unattributed path and could authorize from a different attributed sibling path.
            let attributedDevices = (domain?.held.values.filter {
                $0.sessionID == request.sessionID
            }.map(\.deviceID) ?? []) + (domain?.releasing.values.filter {
                $0.sessionID == request.sessionID
            }.map(\.deviceID) ?? [])
            if !attributedDevices.isEmpty && attributedDevices.allSatisfy({ $0 == deviceID }) {
                let recovered = RemoteLockSession(
                    deviceID: deviceID, projectUUID: request.projectUUID)
                remoteLockSessions[sid] = recovered
                origin = recovered
            } else {
                origin = nil
            }
        }
        guard let origin else {
            lockAuthorityLog.error("LOCKTRACE wire-release REFUSED(not-a-remote-session) session=\(sid.rawValue, privacy: .public) from=\(deviceID, privacy: .public)")
            return false
        }
        guard origin.deviceID == deviceID else {
            lockAuthorityLog.error("LOCKTRACE wire-release REFUSED(wrong-device) session=\(sid.rawValue, privacy: .public) from=\(deviceID, privacy: .public) owner=\(origin.deviceID, privacy: .public)")
            return false
        }
        guard origin.projectUUID == request.projectUUID else {
            lockAuthorityLog.error("LOCKTRACE wire-release REFUSED(wrong-project) session=\(sid.rawValue, privacy: .public) from=\(deviceID, privacy: .public)")
            return false
        }
        // The landing host produced (and replicated) the fence heads before sending; the
        // authority publishes `released(paths, requiredHeads)` with them (§17.4 stage 1).
        // These are a *liveness* hint, not a proof of landing: they only gate when each device
        // observes the release. Trusting them from the wire is fine precisely because the release
        // itself is now authorized above — the worst a malformed set can do is release as
        // promptly as an unfenced one, i.e. today's single-host behavior.
        let heads = request.requiredHeads ?? []
        if let paths = request.paths {
            await engine.release(sid, paths: paths, requiredHeads: heads)
        } else {
            await engine.releaseAll(sid, requiredHeads: heads)
        }
        // The acknowledgement is an applied/durable boundary. It cannot race ahead of the
        // ledger append, because the origin host uses it to decide whether the claim is gone.
        await engine.ledgerQuiesce()
        if await engine.heldPaths(sid).isEmpty { remoteLockSessions[sid] = nil }
        return true
    }
}

// MARK: - Node routing

/// The node's half of the lock wiring: the bridge adapter's `hydrangeaLock*` trio and the app's
/// authority read land here, and here alone, before reaching the authority.
///
/// Every entry point fails CLOSED while `lockAuthority` is nil — the window between a node-owned
/// generation committing its server and its producer going live. Blocked, cancelled, ignored and
/// "no remote authority" are all the answers that leave locks held and arbitration local, so a
/// peer that races the producer start loses nothing it was entitled to.
extension HydrangeaNode {
    /// Called on every producer generation start, immediately after `startProducing()`.
    ///
    /// The authority is memoized, but `installCollaborators()` runs EVERY time: the app installed
    /// its own fail-closed bootstraps at launch, and a generation that restarts after a stop must
    /// re-assert the node's closures. Both steps are idempotent.
    ///
    /// Then the fence pump, and the order matters. `recheckFences()` re-evaluates every path
    /// parked in `releasing` against the now-live `fenceCheck`; running it BEFORE the install would
    /// re-evaluate them against the bootstrap that answers "unsatisfied" for everything, leaving
    /// them parked. Nothing else re-drives them — `reconcileLocks()` never calls `recheckFences()`,
    /// and `isIdle()` reports true for a table holding only fenced paths — so without this pump a
    /// path fenced while the producer was down stays held until the next unrelated release.
    func activateLockAuthority() async {
        await installLockAuthority()
        await pumpLockFences()
    }

    /// The part of `activateLockAuthority` the server must not start without: the memoized
    /// authority and the node's collaborators on the engine (fence check, ledger append, grant
    /// preparation). Until it has run every wire lock verb fails closed, and the engine still
    /// carries the app's fail-closed fence bootstrap.
    func installLockAuthority() async {
        let authority =
            lockAuthority
            ?? HydrangeaLockAuthority(
                engine: serverDependencies.lockEngine,
                durability: delegates.durability,
                runtimeBox: durabilityRuntimeBox,
                ownerDeviceIDProvider: serverDependencies.ownerDeviceIDProvider,
                knownMembers: { [weak self] in await self?.lockAuthorityKnownMembers() ?? nil })
        lockAuthority = authority
        await authority.installCollaborators()
    }

    /// The fence pump (see above): re-evaluates every parked release against the now-live fence
    /// check. Always after `installLockAuthority()`. It is a liveness re-drive, not a gate — a
    /// parked path stays parked, the lock stays effectively held, until it has run — and it walks
    /// a project's heads and the app's lock contexts, which is why the 1034 start no longer
    /// waits for it (`startDurabilityProducerIfNeeded` runs it as an epoch-guarded follow-up).
    func pumpLockFences() async {
        await serverDependencies.lockEngine.recheckFences()
    }

    func lockWouldBlock(_ request: HydrangeaLockRequest, from deviceID: String) async -> Bool {
        guard let lockAuthority else { return true }
        // R15: a project whose authority is being handed over grants nothing new.
        guard !lockAuthorityIsClosing(for: request.projectUUID) else { return true }
        return await lockAuthority.wouldBlock(request, from: deviceID)
    }

    func lockAcquire(
        _ request: HydrangeaLockRequest, from deviceID: String
    ) async -> HydrangeaLockDecisionMsg.Outcome {
        guard let lockAuthority else { return .cancelled }
        // R15: stop granting once this host's authority for the project is closing (fail closed;
        // the requester re-resolves the authority when the new head reaches it).
        guard !lockAuthorityIsClosing(for: request.projectUUID) else { return .cancelled }
        return await lockAuthority.acquire(request, from: deviceID)
    }

    func lockRelease(_ request: HydrangeaLockRequest, from deviceID: String) async -> Bool {
        guard let lockAuthority else { return false }
        return await lockAuthority.release(request, from: deviceID)
    }

    /// §17.3 authority discovery for the app's arbitration path. nil ⇒ arbitrate locally, which is
    /// also the pre-producer answer: a host with no replicated ledger yet IS the authority by
    /// bootstrap.
    public func lockRemoteAuthority(projectUUID: UUID) async -> String? {
        guard let lockAuthority else { return nil }
        return await lockAuthority.remoteAuthority(projectUUID: projectUUID)
    }

    /// The mesh devices a §17.5 lock verb could ever reach — the paired roster, which is the
    /// superset `PeerClient` dials from (roster gossip auto-pins an unknown Mac member into this
    /// same store before it can ever be dialed, so nothing reachable is missing from it).
    ///
    /// `nil` — no committed server generation — means "not knowable", NOT "no peers". The
    /// distinction is the whole safety margin of the succession check in
    /// `HydrangeaLockAuthority.remoteAuthority`: during the startup window before the server
    /// commits, an empty answer would read as "no peer can own this" and hand a genuinely remote
    /// project's authority to this host.
    ///
    /// Revoked devices are correctly absent: `store.all()` excludes tombstones, and a revoked peer
    /// can no longer be dialed, so a ledger it stamped is exactly the authority-loss case.
    func lockAuthorityKnownMembers() async -> Set<String>? {
        guard let committed = currentCommittedServer() else { return nil }
        let roster = Set((await committed.store.all()).map(\.deviceID))
        // R15: on the one host that succeeds a departed authority, that authority is no longer a
        // member for this check, so `remoteAuthority` answers nil for the projects it stamped and
        // the §17.3 succession (`authorityChanged(gen+1)`) runs here. Every other host keeps
        // routing to the old stamp until the new head reaches it.
        return roster.subtracting(departingLockAuthoritiesWeSucceed())
    }

    /// The §17.5 reap exemption, read by the app's two liveness sweeps (its lock reconcile and the
    /// engine's `reapCheck`). Both are app-owned on BOTH routes, but the origin record they consult
    /// moved here, so on this route they have to ask.
    ///
    /// `false` while the authority is nil is the fail-closed answer *for this question*: no
    /// authority means no session was ever wire-arbitrated here, so nothing is exempt, and the
    /// sweeps behave exactly as they do on a host that has never served a remote acquire.
    public func lockSessionIsRemote(_ sessionID: SessionID) async -> Bool {
        guard let lockAuthority else { return false }
        return await lockAuthority.sessionIsRemote(sessionID)
    }

    /// The devices this host can reach right now: those connected to its server plus those its
    /// client is connected to. Nil — no committed server — is "not knowable", which never starts a
    /// dead-holder clock.
    func reachableMeshDeviceIDs() async -> Set<String>? {
        guard let committed = currentCommittedServer() else { return nil }
        let inbound = await committed.host.connectedDeviceIDs()
        let outbound = Set(peerSnapshot?.peers.filter(\.connected).map(\.deviceID) ?? [])
        return inbound.union(outbound)
    }

    /// One dead-holder pass (see `HydrangeaLockAuthority.expireUnreachableHolders`): release the
    /// locks of every remote session whose device has been unreachable for `after`.
    public func expireUnreachableRemoteLockHolders(
        now: Date, after: TimeInterval
    ) async -> [HydrangeaExpiredRemoteLockHolder] {
        guard let lockAuthority, let reachable = await reachableMeshDeviceIDs() else { return [] }
        return await lockAuthority.expireUnreachableHolders(
            reachable: reachable, now: now, after: after
        ).map(HydrangeaExpiredRemoteLockHolder.init)
    }

    /// Release a remote holder's locks now ("Take over now"). Nil when it isn't one here.
    public func takeOverRemoteLockHolder(
        _ sessionID: SessionID, now: Date
    ) async -> HydrangeaExpiredRemoteLockHolder? {
        guard let lockAuthority else { return nil }
        return await lockAuthority.takeOverRemoteHolder(sessionID, now: now)
            .map(HydrangeaExpiredRemoteLockHolder.init)
    }

    /// Remote holders whose device is unreachable right now, keyed by session.
    public func unreachableRemoteLockHolders() async -> [SessionID: HydrangeaUnreachableLockHolder] {
        guard let lockAuthority else { return [:] }
        return await lockAuthority.unreachableHolders().mapValues {
            HydrangeaUnreachableLockHolder(deviceID: $0.deviceID, unreachableSince: $0.since)
        }
    }
}

/// A remote chat's locks that were released because its device stayed unreachable (or the user
/// took them over).
public struct HydrangeaExpiredRemoteLockHolder: Sendable, Equatable {
    public let sessionID: SessionID
    public let deviceID: String
    public let paths: [String]
    public let unreachableSince: Date

    init(_ holder: HydrangeaLockAuthority.ExpiredHolder) {
        sessionID = holder.sessionID
        deviceID = holder.deviceID
        paths = holder.paths
        unreachableSince = holder.unreachableSince
    }
}

/// A remote lock holder whose device can't be reached, and since when.
public struct HydrangeaUnreachableLockHolder: Sendable, Equatable {
    public let deviceID: String
    public let unreachableSince: Date
}
