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
        // The closure captures `durability`, NEVER `self`. The engine invokes `updateOnGrant` from
        // inside `acquire`/`poll` while this actor is already suspended awaiting that same engine
        // call, so routing the callback back through the authority would close an
        // `engine -> authority -> engine` edge (LOCKING §11's exact two-workers-one-supervisor
        // scenario).
        await engine.setUpdateOnGrant { [durability] session, files in
            let contexts = await durability.lockContexts()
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
