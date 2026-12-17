import Foundation
import HydrangeaCore
import HydrangeaProtocol

/// This host's mesh roster, for the §17.3 succession check: the device IDs that could ever answer
/// a lock verb. `nil` means "not knowable right now" (no committed server generation) and is
/// deliberately distinct from an empty set — unknown keeps today's fail-closed wait, empty is a
/// positive statement that no peer exists.
typealias HydrangeaLockAuthorityMembership = @Sendable () async -> Set<String>?

/// Node-internal lock authority (HYDRANGEA_SHARDING §17.3/§17.5). Owns the remote-session
/// bindings, answers the wire trio, installs the engine collaborators the node is responsible for,
/// and appends the ledger.
///
/// It holds NO policy: arbitration, denial wording, scope enforcement, release triggers and UI all
/// stay app-side (HYDRANGEA_SDK_DESIGN §5.7). The engine itself is *borrowed*, never constructed
/// here — one `HydrangeaLockManager` per process is what makes LOCKING §11's `reservedBySession`
/// re-entrancy work, so the app constructs it and injects it through
/// `HydrangeaNodeServerDependencies.lockEngine`.
actor HydrangeaLockAuthority {
    /// The §17.5 authorization record — triple duty: reap exemption (the parked waiter of a
    /// session with no local controller isn't culled as "gone"), ledger attribution (device +
    /// project), and the record a later release is checked against.
    struct RemoteLockSession: Sendable, Equatable {
        let deviceID: String
        let projectUUID: UUID
    }

    let engine: HydrangeaLockManager
    let durability: any HydrangeaDurabilityDataSource
    let runtimeBox: HydrangeaDurabilityRuntimeBox
    let ownerDeviceIDProvider: HydrangeaOwnerDeviceIDProvider
    let knownMembers: HydrangeaLockAuthorityMembership

    /// Module-internal rather than `private` only because the wire trio lives in
    /// `HydrangeaLockAuthorityWire.swift`; nothing outside this actor mutates it.
    var remoteLockSessions: [SessionID: RemoteLockSession] = [:]
    /// When each remote holder's device was first seen unreachable, for dead-holder expiry.
    /// Cleared the moment the device is reachable again.
    var unreachableSince: [String: Date] = [:]
    /// Sessions whose locks expired because their device stayed unreachable. A release that
    /// arrives from that same device once it is back is acknowledged (it has nothing left to
    /// release) instead of refused, so the returning host stops retrying it forever.
    var expiredRemoteSessions: [SessionID: RemoteLockSession] = [:]
    /// Asks in flight per holder: every batched request (`tryAcquire`) and every `acquire` (a parked
    /// one included) from the moment its origin record is written until its answer is decided.
    ///
    /// THE PROPERTY (review F1): the origin record of a holder exists for as long as the holder
    /// holds, waits for, or is being granted ANY path, and is taken away only when none of those is
    /// true (`dropOriginIfIdle`, the one place that does it, apart from the expiry of an unreachable
    /// device). An ask records the origin BEFORE its engine turn (the engine's serial ledger chain
    /// reads it when the record is appended, which can run before the request resumes), counts
    /// itself here, and a `release` or a dropped-record revoke that finds the holder holding nothing
    /// still leaves the record while an ask is in flight: the ask is about to grant.
    var triesInFlight: [SessionID: Int] = [:]
    /// The serial of the latest ask begun for each holder in flight: a `dropOriginIfIdle` that read
    /// the engine before a later ask began knows its answer is stale and leaves the record alone.
    var lastAskSerial: [SessionID: UInt64] = [:]
    var askSerial: UInt64 = 0
    /// Dropped `acquired` records (this host was superseded while they were written): a serial, and
    /// the latest one that hit each holder with an ask in flight, so a request can tell "my record
    /// was dropped" (a superseded host: revoked, refused) from "the client released a path itself".
    var dropSerial: UInt64 = 0
    var lastDropSerial: [SessionID: UInt64] = [:]

    init(
        engine: HydrangeaLockManager,
        durability: any HydrangeaDurabilityDataSource,
        runtimeBox: HydrangeaDurabilityRuntimeBox,
        ownerDeviceIDProvider: HydrangeaOwnerDeviceIDProvider,
        knownMembers: @escaping HydrangeaLockAuthorityMembership = { nil }
    ) {
        self.engine = engine
        self.durability = durability
        self.runtimeBox = runtimeBox
        self.ownerDeviceIDProvider = ownerDeviceIDProvider
        self.knownMembers = knownMembers
    }

    // MARK: - Collaborator installation

    /// Installs the three collaborators the node owns under node durability ownership. Idempotent;
    /// re-run on every producer generation start. Last-writer-wins is deliberate: the app installs
    /// its fail-closed bootstraps once at launch (before the node exists) and the node overwrites
    /// them when its producer goes live.
    ///
    /// The other two setters stay app-owned in both routes: `setLockEventHandler` (chat notes are
    /// UI) and `setReapCheck` (session liveness is app-owned).
    func installCollaborators() async {
        // §4.5 preparation runs against the granted session's own worktree, through the delegate —
        // exactly today's one hop (`engine -> app`), with a DTO in between.
        //
        // The closure captures `durability` for the real work, and `self` ONLY for the one pure map
        // read `sessionIsRemote` (OPT-1.5 A2). The engine invokes `updateOnGrant` from inside
        // `acquire`/`poll` while this actor is already suspended awaiting that same engine call, so a
        // callback that awaited the ENGINE through this actor would close an
        // `engine -> authority -> engine` edge (LOCKING §11's exact two-workers-one-supervisor
        // scenario). `sessionIsRemote` never touches the engine, and the authority is suspended, not
        // running, at that await: the same hop already happens through the app's `reapCheck`.
        await engine.setUpdateOnGrant { [durability, weak self] session, files in
            // A2: a holder that is no chat has no worktree to bring up to its parent, and the
            // preparation of one is wasted work (it comes back `.failed` -> `.updateConflict`, which
            // both callers read as granted). Exactly two kinds skip it: the device user's implicit
            // holder (`user@<device>:<path>` or `user@<device>#<project>`, never a chat id: `HydrangeaImplicitLockHolder.matches`) and a session this authority serves
            // for another host (`remoteLockSessions`; its update-on-grant runs on its own host).
            //
            // F8: a remote session's entry can outlive its remoteness (the session was transferred
            // here and arbitrates locally now), so for a remote CHAT the skip is taken only once the
            // contexts say no controller runs it here. That costs the one `lockContexts()` this
            // grant needed anyway (the wire acquire's own is a separate, earlier read).
            if HydrangeaImplicitLockHolder.matches(session.rawValue) { return .clean }
            let contexts = await durability.lockContexts()
            if let self, await self.sessionIsRemote(session),
                !(await self.isLocalLiveSession(session.rawValue, in: contexts))
            {
                return .clean
            }
            // The domain the host resolved for this session (LOCKING §2 precedence, already
            // applied host-side). Absent only for a session in no lock context or in a project
            // that isn't Nucleic Control — neither has a domain to name.
            let domainRef =
                contexts
                .flatMap(\.sessions)
                .first { $0.sessionID == session.rawValue }?
                .domainRef ?? ""
            let batch = HydrangeaLockPreparationBatch(items: [
                HydrangeaLockPreparationBatch.Item(
                    sessionID: session.rawValue, domainRef: domainRef, paths: files)
            ])
            let result = await durability.prepareWorktreesForLockGrant(batch)
            return result.lockUpdateResult(for: session.rawValue)
        }
        await engine.setLedgerAppend { [weak self] record in
            await self?.appendLedgerRecord(record)
        }
        await engine.setFenceCheck { [weak self] heads in
            // Fail CLOSED when the authority is gone: an unsatisfied fence parks the path in
            // `releasing`, so the lock stays effectively held. Never `return true` here — a
            // fail-open default would treat every fence as satisfied and drop the lock.
            guard let self else { return false }
            return await self.fenceSatisfied(heads)
        }
        // OPT-1.5 A5: a host another roster member's head has superseded does not take the chain
        // back, and says so when it drops an event (see `HydrangeaService.appendLockEvent`).
        let service = await runtimeBox.withRuntime { await $0.hydrangeaService } ?? nil
        await service?.setLockAuthorityEntitlement(
            entitled: { [weak self] projectUUID in
                guard let self else { return false }
                return await !self.anotherAuthorityMayExist(projectUUID: projectUUID)
            },
            onDrop: { [weak self] record in await self?.revokeAfterDroppedAppend(record) })
    }

    /// Whether another host may be this project's lock authority right now: the head of the project's
    /// lock chain names a roster member other than this host (`remoteAuthority`), OR it exists but its
    /// manifest cannot be read yet (review F11, fail CLOSED) and another roster member exists to have
    /// written it. What ends the unreadable state: the manifest becomes readable (the §8.2 coordinator
    /// back-fills it, or the key arrives), or no other member remains on the roster (the only other
    /// host left: nobody else can be the authority). A manifest that stays unreadable while another
    /// member is on the roster refuses wire grants and drops this host's lock events until the user
    /// removes that member or the chain is readable; it never grants on a guess.
    func anotherAuthorityMayExist(projectUUID: UUID) async -> Bool {
        let localDeviceID = ownerDeviceIDProvider.value()
        let stamped = await runtimeBox.withRuntime { runtime in
            await runtime.remoteLockAuthority(projectUUID: projectUUID, localDeviceID: localDeviceID)
        } ?? nil
        guard let stamped else { return false }
        guard let members = await knownMembers() else { return true }
        if stamped == HydrangeaLockChainHead.unreadable {
            return !members.subtracting([localDeviceID ?? ""]).isEmpty
        }
        return members.contains(stamped)
    }

    /// A lock event was not appended because this host is no longer the authority. A grant or a wait
    /// of a wire-arbitrated holder (a session served for another host, or an implicit device-user
    /// holder, wherever it asked) is undone in the engine, and ONLY what the dropped record covers
    /// (review F2): an `acquired` frees exactly the paths of that record, a `queued` ends the parked
    /// wait and touches no hold. So no grant of such a holder stands without its ledger record, and
    /// a remote chat's earlier valid locks are neither destroyed nor handed to a queued waiter. A
    /// local CHAT's lock is the app's own arbitration and is left as it is (revoking it under the
    /// chat would let it edit unlocked); it re-routes to the new authority through
    /// `lockRemoteAuthority`. A dropped `released` needs nothing here: the path is already free in
    /// this engine, and the holder's own release to the new authority is recovered from the ledger
    /// fold by `release`.
    func revokeAfterDroppedAppend(_ record: HydrangeaLockLedgerRecord) async {
        guard let session = record.session,
            sessionIsRemote(session) || HydrangeaImplicitLockHolder.matches(session.rawValue)
        else { return }
        switch record.kind {
        case .acquired:
            // Noted before the first suspension, so a request of this holder that is waiting for
            // the ledger chain finds the mark when it resumes (see `tryAcquire`).
            dropSerial &+= 1
            if triesInFlight[session] != nil { lastDropSerial[session] = dropSerial }
            await engine.release(session, paths: record.paths, requiredHeads: [])
        case .queued:
            await engine.cancelWait(session, domain: record.domain)
        default:
            return
        }
        await dropOriginIfIdle(session)
    }

    // MARK: - The origin record's lifetime (review F1)

    /// Starts an ask (a batched request or an acquire) of `sid` from `deviceID`: records the origin,
    /// counts the ask and stamps it. Synchronous on purpose: the caller reads the ownership state,
    /// decides and calls this with no suspension between, and the engine call that follows is the
    /// next thing it does.
    func beginAsk(_ sid: SessionID, origin: RemoteLockSession) {
        remoteLockSessions[sid] = origin
        expiredRemoteSessions[sid] = nil
        triesInFlight[sid, default: 0] += 1
        askSerial &+= 1
        lastAskSerial[sid] = askSerial
    }

    func endAsk(_ sid: SessionID) {
        guard let count = triesInFlight[sid] else { return }
        triesInFlight[sid] = count > 1 ? count - 1 : nil
    }

    /// Whether another device's claim on `sid` stands: it holds a path, or an ask of it is in flight.
    func isClaimedByOther(_ sid: SessionID, than deviceID: String, holds: Bool) -> Bool {
        guard let origin = remoteLockSessions[sid], origin.deviceID != deviceID else { return false }
        return holds || triesInFlight[sid] != nil
    }

    /// Takes the origin record of `sid` away when nothing keeps it: the engine shows the holder
    /// holding nothing, and no ask for it is in flight, and none began after the engine was read.
    /// Returns whether it was taken away. Every place that used to clear the record on an empty
    /// held set goes through here (a `release`, a cancelled `acquire`, a denied try, the revoke of
    /// a dropped record).
    @discardableResult
    func dropOriginIfIdle(_ sid: SessionID) async -> Bool {
        let readAt = askSerial
        let held = await engine.heldPaths(sid)
        guard held.isEmpty, triesInFlight[sid] == nil, (lastAskSerial[sid] ?? 0) <= readAt
        else { return false }
        remoteLockSessions[sid] = nil
        lastAskSerial[sid] = nil
        lastDropSerial[sid] = nil
        return true
    }

    // MARK: - Reads for the app (§17.3)

    /// The lock authority for a project's domains when it is ANOTHER mesh host: the device stamped
    /// on the project's replicated lock-ledger head. nil ⇒ this host arbitrates locally (it
    /// authored the ledger, or none exists yet — bootstrap makes the first host to lock the
    /// authority, §17.3).
    ///
    /// `withRuntime` (ungated), **not** `withProducingRuntime`: a host must be able to discover it
    /// is not the authority even while its own producer is stopped.
    ///
    /// ### Succession (§17.3 "authority loss")
    ///
    /// The stamp alone is not enough. A ledger owner that is **not on this host's mesh roster**
    /// cannot ever answer the §17.5 verbs — `PeerClient.hydrangeaLockAcquire` dials
    /// `liveClients[deviceID]`, and a device that was never paired is never in it — so reporting
    /// it as the authority parks every acquire on a device that will not come back. That is not
    /// the "unreachable ≠ dead" case the fail-closed rule protects; it is the authority-loss case,
    /// and the spec's answer there is succession, not waiting.
    ///
    /// This arises without any mesh at all: a host whose own identity rotates (a reset, or two
    /// builds of the app resolving `com.nucleic.host.identity` through different secret backends)
    /// leaves its projects' ledgers stamped with a device ID nothing on the machine answers to.
    /// The claim itself is appended lazily by `HydrangeaService.appendLockEvent`, at the first
    /// local grant — see its succession note for why the two halves live apart.
    ///
    /// Membership is only consulted for a *foreign* stamp, and only decides `nil` when the roster
    /// is actually knowable: `nil` from `knownMembers` (no committed server generation yet) keeps
    /// the pre-existing wait, so a startup race can never hand authority to the wrong host.
    func remoteAuthority(projectUUID: UUID) async -> String? {
        let localDeviceID = ownerDeviceIDProvider.value()
        let stamped = await runtimeBox.withRuntime { runtime in
            await runtime.remoteLockAuthority(
                projectUUID: projectUUID, localDeviceID: localDeviceID)
        } ?? nil
        guard let stamped else { return nil }
        guard let members = await knownMembers() else { return stamped }
        return members.contains(stamped) ? stamped : nil
    }

    /// Whether `sessionID` is a wire-arbitrated session this host is the authority for — the third
    /// duty of the origin record, exposed because the app's two liveness sweeps need it and the
    /// binding now lives here (§17.5).
    ///
    /// A remote session has no local controller BY DESIGN, so both of those sweeps would otherwise
    /// read "no controller" as "dead" and free a remote editor's files mid-edit. Deliberately a
    /// PURE map read with no `await` on the engine: the engine calls it back through the app's
    /// `reapCheck` while it is itself running an acquire this authority is awaiting, and a call
    /// that re-entered the engine from here would close that cycle.
    func sessionIsRemote(_ sessionID: SessionID) -> Bool {
        remoteLockSessions[sessionID] != nil
    }

    // MARK: - Dead-holder expiry

    /// A remote session whose locks were released because its device stayed unreachable.
    struct ExpiredHolder: Sendable, Equatable {
        let sessionID: SessionID
        let deviceID: String
        let paths: [String]
        let unreachableSince: Date
    }

    /// Advance the unreachable clock for every remote holder's device against `reachable`, and
    /// release the locks of each session whose device has been unreachable for `after` or more.
    ///
    /// A remote session runs, and lands, on its own host; only that host can release its locks.
    /// When that host stops before its work lands — the chat was stopped there, or the Mac fell
    /// off the mesh — nothing would ever release them, and every chat here waiting on those
    /// files would wait forever. Releasing is unfenced: the work never landed, so there is no
    /// content to fence on. The cost, accepted deliberately, is that if the holder later comes
    /// back with unmerged edits to the same files, its merge may conflict — reported, never lost.
    ///
    /// Removing the session from `remoteLockSessions` also ends its reap exemption, so a waiter
    /// it left parked in the queue is culled by the app's sweeps rather than granted to nobody.
    func expireUnreachableHolders(
        reachable: Set<String>, now: Date, after: TimeInterval
    ) async -> [ExpiredHolder] {
        let holdingDevices = Set(remoteLockSessions.values.map(\.deviceID))
        for device in unreachableSince.keys where !holdingDevices.contains(device) {
            unreachableSince[device] = nil
        }
        var expiredDevices: [String: Date] = [:]
        for device in holdingDevices {
            if reachable.contains(device) {
                unreachableSince[device] = nil
                continue
            }
            let since = unreachableSince[device] ?? now
            unreachableSince[device] = since
            if now.timeIntervalSince(since) >= after { expiredDevices[device] = since }
        }
        guard !expiredDevices.isEmpty else { return [] }
        var expired: [ExpiredHolder] = []
        let sessions = remoteLockSessions
            .filter { expiredDevices[$0.value.deviceID] != nil }
            .sorted { $0.key.rawValue < $1.key.rawValue }
        for (sessionID, origin) in sessions {
            let paths = await engine.heldPaths(sessionID)
            await engine.releaseAll(sessionID, requiredHeads: [])
            expired.append(ExpiredHolder(
                sessionID: sessionID, deviceID: origin.deviceID, paths: paths,
                unreachableSince: expiredDevices[origin.deviceID] ?? now))
        }
        // The ledger attributes each release to its device through `remoteLockSessions`, so the
        // bindings go only once the appends have landed — the same order `release` keeps.
        await engine.ledgerQuiesce()
        for (sessionID, origin) in sessions {
            // Not while an ask of the holder is in flight: it may still grant, and a grant needs its
            // origin (review F1). The next pass releases what it granted.
            if await dropOriginIfIdle(sessionID) { expiredRemoteSessions[sessionID] = origin }
        }
        for device in expiredDevices.keys { unreachableSince[device] = nil }
        return expired
    }

    /// Release one remote session's locks now — the user's "Take over now" for a holder whose
    /// device is unreachable. Same effect as its expiry, just without waiting it out. Nil when the
    /// session isn't a remote holder here.
    func takeOverRemoteHolder(_ sessionID: SessionID, now: Date) async -> ExpiredHolder? {
        guard let origin = remoteLockSessions[sessionID] else { return nil }
        let paths = await engine.heldPaths(sessionID)
        await engine.releaseAll(sessionID, requiredHeads: [])
        await engine.ledgerQuiesce()
        if await dropOriginIfIdle(sessionID) { expiredRemoteSessions[sessionID] = origin }
        return ExpiredHolder(
            sessionID: sessionID, deviceID: origin.deviceID, paths: paths,
            unreachableSince: unreachableSince[origin.deviceID] ?? now)
    }

    /// Remote holders whose device is currently unreachable, with when that started — what a
    /// waiting chat's banner names.
    func unreachableHolders() -> [SessionID: (deviceID: String, since: Date)] {
        var out: [SessionID: (deviceID: String, since: Date)] = [:]
        for (sessionID, origin) in remoteLockSessions {
            if let since = unreachableSince[origin.deviceID] {
                out[sessionID] = (origin.deviceID, since)
            }
        }
        return out
    }

    // MARK: - Collaborator bodies (exercised directly by tests)

    /// `setLedgerAppend` collaborator: publish one lock-table mutation to the owning project's
    /// lock ledger (§17.2). No-op until the node's producer runs, and for domains that don't
    /// resolve to an enrolled control project.
    ///
    /// Single-writer discipline (LOCKING invariant 34) rests on three facts, in order: the
    /// engine's `ledgerTail` is a serial task chain, exactly one `setLedgerAppend` closure is
    /// installed at a time, and `withProducingRuntime` is the store's admission/drain barrier.
    func appendLedgerRecord(_ record: HydrangeaLockLedgerRecord) async {
        guard await runtimeBox.producerIsRunning() else { return }
        let contexts = await durability.lockContexts()
        guard let project = ledgerProject(for: record, in: contexts) else { return }
        // A wire-arbitrated session's events carry the device actually running it (§17.2
        // `deviceID`); local sessions default to this host inside `appendLockEvent`.
        let origin = record.session.flatMap { remoteLockSessions[$0]?.deviceID }
        _ = await runtimeBox.withProducingRuntime { runtime in
            await runtime.appendLockEvent(
                record, project: project, sessionDeviceID: origin)
        }
    }

    /// `setFenceCheck` collaborator (§17.4 stage 2): does this device hold the landed content —
    /// chains persisted, packs applied, refs fast-forwarded?
    ///
    /// `?? false` is load-bearing: no runtime ⇒ fence unsatisfied ⇒ the path stays `releasing` ⇒
    /// the lock stays effectively held. Never `?? true`.
    func fenceSatisfied(_ heads: [HydrangeaHead]) async -> Bool {
        let contexts = await durability.lockContexts()
        var roots: [UUID: String] = [:]
        for context in contexts {
            // The unattached context (`project == nil`) contributes no root, exactly as a live
            // controller with no project row contributes nothing to the app's map. Built from
            // `lockContexts()`' unfiltered projects, NOT from `projectInputs()`, which drops
            // archived projects and would silently shrink the map.
            guard let project = context.project else { continue }
            roots[project.uuid] = project.rootPath
        }
        return await runtimeBox.withRuntime { runtime in
            await runtime.lockFenceSatisfied(heads, projectRoots: roots)
        } ?? false
    }

    // MARK: - Snapshot helpers

    /// True iff `sessionID` names a session with a LIVE CONTROLLER on this host — the §17.5
    /// anti-laundering predicate, byte-equivalent to the app's `controllers[sid] != nil`. Absence
    /// from every context ⇒ false.
    ///
    /// Scans **every** context, including the one with `project == nil`. That is the whole point of
    /// the unattached context: an ephemeral chat has a live controller and no project row, and
    /// skipping it would authorize a remote steal. Never filter by project here, and never
    /// intersect with the fence root map — the two consumers deliberately read different subsets of
    /// the same batch.
    func isLocalLiveSession(_ sessionID: String, in contexts: [HydrangeaLockContext]) -> Bool {
        for context in contexts {
            for session in context.sessions
            where session.sessionID == sessionID && session.liveness == .liveController {
                return true
            }
        }
        return false
    }

    /// LOCKING §11 holder of record, folded host-side. Returns `sessionID` when it is its own
    /// holder — including for a session the batch doesn't know at all.
    func holderOfRecord(_ sessionID: String, in contexts: [HydrangeaLockContext]) -> String {
        for context in contexts {
            for session in context.sessions where session.sessionID == sessionID {
                return session.lockOwnerSessionID ?? sessionID
            }
        }
        return sessionID
    }

    /// The control project owning a lock domain, resolved against the snapshot in three steps.
    ///
    /// Steps 1 and 3 require `liveness == .liveController`: matching any known session would
    /// attribute a ledger record to a project whose controller is not live on this host.
    func ledgerProject(
        for record: HydrangeaLockLedgerRecord, in contexts: [HydrangeaLockContext]
    ) -> HydrangeaService.ProjectInput? {
        if let sid = record.session {
            // 1. A live controller on this host. A hit in a project that isn't Nucleic Control
            //    resolves to nil rather than falling through, matching the app's guard.
            for context in contexts {
                guard let project = context.project,
                    context.sessions.contains(where: {
                        $0.sessionID == sid.rawValue && $0.liveness == .liveController
                    })
                else { continue }
                guard project.isNucleicControlled else { return nil }
                return Self.projectInput(project)
            }
            // 2. A wire-arbitrated session's recorded origin (§17.5), control projects only.
            if let remote = remoteLockSessions[sid] {
                return Self.projectInput(forUUID: remote.projectUUID, in: contexts)
            }
        }
        // 3. Else any live session sharing the domain. `domainRef` is nil outside Nucleic Control,
        //    so a non-control session can never match a domain ref.
        for context in contexts {
            guard let project = context.project,
                context.sessions.contains(where: {
                    $0.domainRef == record.domain.ref && $0.liveness == .liveController
                })
            else { continue }
            return Self.projectInput(project)
        }
        return nil
    }

    private static func projectInput(
        _ project: HydrangeaLockProjectContext
    ) -> HydrangeaService.ProjectInput {
        // Lock contexts carry no display name; diagnostics never sources names from lock inputs.
        HydrangeaService.ProjectInput(
            uuid: project.uuid,
            displayName: "",
            rootPath: project.rootPath,
            defaultBranch: project.defaultBranch)
    }

    private static func projectInput(
        forUUID uuid: UUID, in contexts: [HydrangeaLockContext]
    ) -> HydrangeaService.ProjectInput? {
        for context in contexts {
            guard let project = context.project, project.isNucleicControlled,
                project.uuid == uuid
            else { continue }
            return projectInput(project)
        }
        return nil
    }
}

extension HydrangeaLockPreparationBatchResult {
    /// Maps the facade's per-item outcome onto the engine's update result. `failed` — including the
    /// synthetic `failed(missingOutcomeReason)` that a result omitting the session yields — maps to
    /// a conflict, never `.clean`: a grant whose preparation did not demonstrably succeed keeps its
    /// lock HELD and pauses the session (LOCKING §4.5).
    func lockUpdateResult(for sessionID: String) -> LockUpdateResult {
        switch outcome(for: sessionID) {
        case .clean:
            return .clean
        case .changed(let files, let diff):
            return .changed(files: files, diff: diff)
        case .conflicted(let files):
            return .conflicted(files)
        case .failed:
            return .conflicted([])
        }
    }
}
