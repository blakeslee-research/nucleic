import Foundation
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

/// A standby lane adopted as a resuscitated session's worktree (B6's `.lane` code source).
public struct HydrangeaLaneRestore: Sendable {
    public var restored: HydrangeaRestore.RestoredSession
    /// The native resume file placed from the lane's verified copy; nil when it is not, and the
    /// caller restores it from shards.
    public var nativeTranscript: URL?
    /// The step the lane was rolled back to; nil when it kept its tip (a turn boundary).
    public var rolledBackToStep: Int?
    /// The backend checkpoint the lane was rolled back to (B7): what a re-run of the interrupted
    /// step resumes from. Nil when the lane kept its tip or its cut carried no checkpoint.
    public var checkpoint: AgentStepCheckpoint?
    /// The lane was staged at the worktree path already (B6 slice 2): nothing was moved, and a
    /// failed activation must not remove the worktree, which is the lane again once put back.
    public var inPlace: Bool

    public init(
        restored: HydrangeaRestore.RestoredSession, nativeTranscript: URL? = nil,
        rolledBackToStep: Int? = nil, checkpoint: AgentStepCheckpoint? = nil,
        inPlace: Bool = false
    ) {
        self.restored = restored
        self.nativeTranscript = nativeTranscript
        self.rolledBackToStep = rolledBackToStep
        self.checkpoint = checkpoint
        self.inPlace = inPlace
    }

    init(_ adopted: HydrangeaLaneAdoption.Adopted) {
        self.init(
            restored: HydrangeaRestore.RestoredSession(
                branch: adopted.branch, branchTipSHA: adopted.base, baseSHA: nil,
                worktreePath: adopted.worktree.path,
                // The index is not streamed (B5 §3.2): everything arrives unstaged.
                indexUnavailable: true),
            nativeTranscript: adopted.nativeTranscript,
            rolledBackToStep: adopted.rolledBack ? adopted.cut?.stepIndex : nil,
            checkpoint: adopted.rolledBack ? adopted.cut?.checkpoint : nil,
            inPlace: adopted.inPlace)
    }
}

/// The node facade's live lanes (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md, waves 2–3):
/// `HydrangeaNodeLanes` wired to the node's key custody, client runtime, transcript source,
/// mirror store and configuration.
public extension HydrangeaNode {
    /// What a warm backend may attach to (B6), read in one step. An elected standby's lane staged
    /// at the session's final path (slice 2, the host's `standbyStaging`) reports
    /// `nativeFilesStaged` once its native file is whole where the backend resumes it, with that
    /// file's path, revision (SHA-256 of its bytes) and backend session, and the staged
    /// workspace's generation. Any other lane (unstaged, mid reset, a lease checkout) reports
    /// `nativeFilesStaged: false`: promotion would move or rewrite it. It is also C5 P8's
    /// prepared-checkout seam: the checkout a lease's guest mounts (path, lane epoch and cursor,
    /// owner and generation), so a caller can revalidate exactly what it staged against.
    func preparedLaneMaterial(for session: SessionID) async -> HydrangeaPreparedLaneMaterial? {
        guard let service = laneService,
              let prepared = await service.preparedCheckout(session) else { return nil }
        let native = prepared.native
        return HydrangeaPreparedLaneMaterial(
            checkoutPath: prepared.tree.path, laneOpSeq: prepared.cursor.opSeq,
            nativeFilesStaged: native != nil && prepared.workspaceGeneration != nil,
            nativePath: native?.placement.url.path, nativeRevision: native?.revision,
            backendSessionID: native?.placement.backendSessionID,
            workspaceGeneration: prepared.workspaceGeneration,
            laneEpoch: prepared.cursor.epoch,
            ownerDeviceID: prepared.ownerDeviceID, ownerGeneration: prepared.ownerGeneration)
    }

    /// Where `session`'s standby lane is staged at its final path (B6 slice 2); nil when it is not.
    /// A resuscitation adopting it there moves nothing (`HydrangeaLaneAdoption.Adopted.inPlace`).
    func stagedStandbyLane(for session: SessionID) async -> URL? {
        await laneService?.stagedTree(session)
    }

    /// Makes a standby lane staged at `worktree` give the path up (removed, or moved aside when it
    /// kept a local version): a restore that is not the lane's needs it. False when none is there.
    @discardableResult
    func yieldStagedStandbyLane(at worktree: URL) async -> Bool {
        await laneService?.yieldStagedLane(at: worktree) ?? false
    }

    /// B9 W3: the session whose lane the node keeps at `path`, a staged standby's tree or a
    /// session mirror's (followed, set down, or an earlier run's); nil for any other path. A host
    /// sweeper that reclaims, cleans or discards worktrees leaves such a path alone: the node
    /// removes it itself, unlocked and never under a process working in it. Until the lanes run
    /// (the service not made yet, or not started, or stopped) the disk answers: the mirror and
    /// staged records under `<durabilityStoreRoot>/convergence`, and a mirror's lock on the tree
    /// (`HydrangeaNodeLanes.recordedTreeOwner`).
    func stagedTreeOwner(_ path: String) async -> SessionID? {
        if let service = laneService, await service.isStarted {
            return await service.stagedTreeOwner(path)
        }
        return HydrangeaNodeLanes.recordedTreeOwner(
            path, root: configuration.durabilityStoreRoot.appendingPathComponent(
                "convergence", isDirectory: true))
    }

    /// Whether this node's lanes run (B9 W3): the host's archived-worktree sweep leaves a moved
    /// chat's worktree path alone until they have once.
    func lanesStarted() async -> Bool {
        await laneService?.isStarted ?? false
    }

    /// `stagedTreeOwner` for a host with no node yet, from the disk alone: the records under
    /// `durabilityStoreRoot` and a mirror's lock on the tree at `path`. No git runs.
    static func recordedLaneTreeOwner(_ path: String, durabilityStoreRoot: URL) -> SessionID? {
        HydrangeaNodeLanes.recordedTreeOwner(
            path, root: durabilityStoreRoot.appendingPathComponent("convergence", isDirectory: true))
    }

    /// The session a mirror's `git worktree lock` on the tree at `path` names, or nil: a mirror
    /// this host keeps says so in `git worktree list`. No git runs.
    static func mirrorLockOwner(_ path: String) -> SessionID? {
        HydrangeaNodeLanes.mirrorSession(lockedAt: URL(fileURLWithPath: path))
    }

    /// A durable step (or, with no checkpoint and no cut, a turn boundary) on a session this host
    /// owns: its lane's pending changes go out, then a step fence to every follower (B5 §3.5).
    func noteStepCheckpoint(
        _ sessionID: SessionID, stepIndex: Int?, transcriptSeq: UInt64? = nil,
        checkpoint: AgentStepCheckpoint? = nil, nativeCut: NativeCut? = nil
    ) async {
        await laneService?.noteStepCheckpoint(
            sessionID, stepIndex: stepIndex, transcriptSeq: transcriptSeq,
            checkpoint: checkpoint, nativeCut: nativeCut)
    }

    /// The B4/B6 promotion hook (B5 §3.6): adopts this host's standby lane of `sessionID` as the
    /// session's worktree at `worktree`, in place of a shard restore. Call it from the
    /// resuscitation's worktree restore, before `rebuildDurabilitySession`; nil means there is no
    /// usable lane (none held, another generation, a partial path, a base not here, a lane mid
    /// reset), and the caller restores from shards as before.
    ///
    /// The lane is frozen first, so nothing applies to it afterwards. It is rolled back to its
    /// accepted checkpoint when that cut carries a backend checkpoint (a Codex step) and
    /// `rollBackToCheckpoint`; otherwise it keeps its tip (the turn boundary). The session's
    /// branch is attached at the lane's base, a diverged tip parked as phase 1 parks one.
    func promoteSessionLane(
        _ sessionID: SessionID, projectRoot: URL, worktree: URL, branch: String? = nil,
        ownerGeneration: UInt64? = nil, rollBackToCheckpoint: Bool = true,
        nativePlacement: URL? = nil
    ) async -> HydrangeaRestoreOutcome? {
        await promoteSessionLaneRestore(
            sessionID, projectRoot: projectRoot, worktree: worktree, branch: branch,
            ownerGeneration: ownerGeneration, rollBackToCheckpoint: rollBackToCheckpoint,
            nativePlacement: nativePlacement
        ).map { .restored($0.restored) }
    }

    /// `promoteSessionLane` with what the resuscitator's `.lane` code source needs besides the
    /// worktree (B6): the native resume file the adoption placed at `nativePlacement`, cut at the
    /// cut and verified (nil when the caller must restore it from shards), and the step it rolled
    /// back to (nil: the tip).
    func promoteSessionLaneRestore(
        _ sessionID: SessionID, projectRoot: URL, worktree: URL, branch: String? = nil,
        ownerGeneration: UInt64? = nil, rollBackToCheckpoint: Bool = true,
        nativePlacement: URL? = nil
    ) async -> HydrangeaLaneRestore? {
        guard let service = ensureLaneService() else { return nil }
        let result = await service.promote(
            sessionID, ownerGeneration: ownerGeneration, repoPath: projectRoot.path,
            destination: worktree, branch: branch, rollBackToCheckpoint: rollBackToCheckpoint,
            nativePlacement: nativePlacement)
        guard case .success(let promotion) = result else { return nil }
        return HydrangeaLaneRestore(promotion.adopted)
    }

    /// Ends a promotion `promoteSessionLane` started: `committed` once the session activated
    /// here, or false to put the lane back exactly as it was and follow it again. A promotion
    /// never finished is committed by the next pass that sees the session owned here, or dropped
    /// (and the lane rebuilt by a reset) once its adopted worktree is gone.
    func finishSessionLanePromotion(_ sessionID: SessionID, committed: Bool) async {
        await laneService?.finishPromotion(sessionID, committed: committed)
    }

    // MARK: Parked edits (B5 L1 operator surface; B5 plan §10)

    /// Every edit this host is withholding from its root lanes because another holder has the
    /// path's implicit lock, newest parking first; none when implicit locks are off. Also every
    /// guest write a lease's write-back lane parked against an owner edit (C5 P8), whatever the
    /// lock setting: one entry per path, with the newest parking's provenance (`lease`).
    func parkedEdits() async -> [HydrangeaParkedEdit] {
        guard let service = laneService else { return [] }
        var result: [HydrangeaParkedEdit] = []
        for (namespace, states) in await service.parkedEditStates() {
            for state in states {
                result.append(HydrangeaParkedEdit(
                    namespace: namespace, path: state.path, since: state.since,
                    lastAsked: state.lastAsked, holder: state.holder,
                    copies: parkedAsideCopies(namespace: namespace, path: state.path)))
            }
        }
        var leased: [String: HydrangeaParkedEdit] = [:]
        for record in await service.leaseParkedEdits() {
            let key = "\(record.namespace.uuidString)|\(record.path)"
            var edit = leased[key] ?? HydrangeaParkedEdit(
                namespace: record.namespace, path: record.path, since: record.since,
                lastAsked: record.since, holder: record.provenance.grantorDeviceID, copies: 0)
            edit.lastAsked = max(edit.lastAsked, record.since)
            edit.holder = record.provenance.grantorDeviceID
            edit.lease = record.provenance
            if record.aside != nil { edit.copies += 1 }
            leased[key] = edit
        }
        result += leased.values
        return result.sorted {
            $0.since != $1.since ? $0.since > $1.since
                : ($0.namespace.uuidString, $0.path) < ($1.namespace.uuidString, $1.path)
        }
    }

    /// Asks the lock authority for a namespace's parked paths now instead of at the next 2 s
    /// tick; the ones granted stream at once. False when the node serves no locks for it.
    @discardableResult
    func retryParkedEdits(namespace: UUID) async -> Bool {
        await laneService?.retryParkedEdits(namespace) ?? false
    }

    /// Drops one parked edit: the local file is put back to the lane's version, the aside copies
    /// are removed and the path stops being parked. This is the only verb that loses user work
    /// (the app confirms it). Nothing changes unless the lane's version could be rebuilt.
    /// A write-back conflict (C5 P8) is the other way round: the owner's version is already in
    /// the worktree and stays; the parked guest versions and their copies go.
    @discardableResult
    func discardParkedEdit(namespace: UUID, path: String) async -> HydrangeaParkedEditDiscard {
        switch await laneService?.discardParkedEdit(namespace, path: path) {
        case .discarded?: return .discarded
        case .laneVersionUnavailable?: return .laneVersionUnavailable
        case .notParked?, nil:
            let leased = await laneService?.discardLeaseParkedEdit(namespace, path: path) ?? false
            return leased ? .discarded : .notParked
        }
    }

    /// Where `ImplicitPathLocks.park` sets a namespace's edits aside.
    internal func parkedAsideRoot(namespace: UUID) -> URL {
        configuration.durabilityStoreRoot
            .appendingPathComponent("convergence", isDirectory: true)
            .appendingPathComponent("parked", isDirectory: true)
            .appendingPathComponent(namespace.uuidString, isDirectory: true)
    }

    /// How many aside copies of `path` are kept (one per time it was parked).
    internal func parkedAsideCopies(namespace: UUID, path: String) -> Int {
        Self.asideCopies(root: parkedAsideRoot(namespace: namespace), path: path).count
    }

    /// The `<stamp>/<path>` copies under `root`.
    internal static func asideCopies(root: URL, path: String) -> [URL] {
        let fm = FileManager.default
        guard let stamps = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil)
        else { return [] }
        return stamps.map { $0.appendingPathComponent(path) }
            .filter { fm.fileExists(atPath: $0.path) }
    }

    /// Removes the aside copies of `paths`, and the stamp directories that held only them.
    internal static func removeAsideCopies(root: URL, paths: Set<String>) {
        let fm = FileManager.default
        // `contentsOfDirectory` may hand back the symlink-resolved form of `root` (`/private/var`
        // for `/var` on macOS), so the climb compares resolved paths, never lengths.
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        for path in paths {
            for copy in asideCopies(root: root, path: path) {
                try? fm.removeItem(at: copy)
                // Empty folders up to (not including) the namespace root.
                var parent = copy.deletingLastPathComponent()
                while parent.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(
                        resolvedRoot + "/"),
                    (try? fm.contentsOfDirectory(atPath: parent.path))?.isEmpty == true
                {
                    try? fm.removeItem(at: parent)
                    parent = parent.deletingLastPathComponent()
                }
            }
        }
    }
}

/// Facts only: presence of a lane does not imply a provider can resume it in place.
public struct HydrangeaPreparedLaneMaterial: Sendable, Equatable {
    public let checkoutPath: String
    public let laneOpSeq: UInt64
    /// The lane is staged at the session's final path and its native file is whole where the
    /// backend resumes it (B6 slice 2): a warm backend attached here survives promotion.
    public let nativeFilesStaged: Bool
    public let nativePath: String?
    /// The staged native file's SHA-256 (hex): a byte change is a different revision.
    public let nativeRevision: String?
    public let backendSessionID: String?
    /// The staged workspace's generation: moves when the tree is placed afresh, reset, or put back
    /// after an aborted promotion. Nil for a lane not staged at the final path.
    public let workspaceGeneration: UInt64?
    /// The lane epoch `laneOpSeq` belongs to (C5 P8): a reset or an owner restart moves it, so
    /// (epoch, opSeq) names the checkout's content exactly. Read together with the rest.
    public let laneEpoch: UInt64?
    /// The owner the checkout follows, and the owner generation it follows at.
    public let ownerDeviceID: String?
    public let ownerGeneration: UInt64?
    public init(checkoutPath: String, laneOpSeq: UInt64, nativeFilesStaged: Bool,
                nativePath: String? = nil, nativeRevision: String? = nil,
                backendSessionID: String? = nil, workspaceGeneration: UInt64? = nil,
                laneEpoch: UInt64? = nil, ownerDeviceID: String? = nil,
                ownerGeneration: UInt64? = nil) {
        self.checkoutPath = checkoutPath
        self.laneOpSeq = laneOpSeq
        self.nativeFilesStaged = nativeFilesStaged
        self.nativePath = nativePath
        self.nativeRevision = nativeRevision
        self.backendSessionID = backendSessionID
        self.workspaceGeneration = workspaceGeneration
        self.laneEpoch = laneEpoch
        self.ownerDeviceID = ownerDeviceID
        self.ownerGeneration = ownerGeneration
    }
}

/// One edit this host is withholding from its root lane until it holds the path's implicit lock.
public struct HydrangeaParkedEdit: Sendable, Equatable {
    /// The project's Hydrangea namespace.
    public var namespace: UUID
    /// The path relative to the project root.
    public var path: String
    /// When the path was first parked; kept across retries.
    public var since: Date
    /// When the lock was last asked for.
    public var lastAsked: Date
    /// The device or session that held the lock when it was last denied; nil when not named.
    public var holder: String?
    /// How many aside copies are kept.
    public var copies: Int
    /// A lease's write-back conflict (C5 P8): the guest's version is the parked one (the owner's
    /// stays in the session's worktree, `path` is relative to it), and this names where it came
    /// from. Nil for an implicit-lock parking. `holder` is then the grantor.
    public var lease: HydrangeaParkedEditLease?

    public init(
        namespace: UUID, path: String, since: Date, lastAsked: Date, holder: String? = nil,
        copies: Int = 1, lease: HydrangeaParkedEditLease? = nil
    ) {
        self.namespace = namespace
        self.path = path
        self.since = since
        self.lastAsked = lastAsked
        self.holder = holder
        self.copies = copies
        self.lease = lease
    }
}

/// What `HydrangeaNode.discardParkedEdit` did.
public enum HydrangeaParkedEditDiscard: Sendable, Equatable {
    /// The checkout has the lane's version again and the aside copies are gone.
    case discarded
    /// The path was no longer parked (its lock was granted, or it was discarded already).
    case notParked
    /// The lane's version could not be rebuilt, so nothing was changed and the edit stays parked.
    case laneVersionUnavailable
}

extension HydrangeaNode {
    /// Whether this node serves and follows lanes: it does whenever the host supplied a
    /// convergence delegate. It is the `canFollowLanes` the node's Welcome advertises.
    var servesLanes: Bool { delegates.convergence != nil }

    func startLanes() async {
        guard let service = ensureLaneService() else { return }
        await service.start()
    }

    @discardableResult
    func ensureLaneService() -> HydrangeaNodeLanes? {
        if let laneService { return laneService }
        guard let delegate = delegates.convergence else { return nil }
        let service = HydrangeaNodeLanes(environment: makeLanesEnvironment(delegate))
        laneService = service
        // An arriving transfer's worktree path may hold a staged standby lane (B6 slice 2).
        standbyAssignments.stagedLaneYield.bind { [weak service] url in
            await service?.yieldStagedLane(at: url) ?? false
        }
        // B9 W4: and a clean lane of the arriving session there is adopted in place instead.
        standbyAssignments.stagedLaneYield.bindAdopt { [weak service] arrival in
            await service?.adoptForTransfer(arrival) ?? false
        }
        return service
    }

    /// Events were appended to `id`'s transcript and fanned out to clients (the server bridge's
    /// broadcast path). Never awaits: a session no standby streams costs one set lookup.
    nonisolated func noteLaneTranscriptActivity(_ id: SessionID) {
        laneTranscriptTap.note(id)
    }

    /// `ClientMsg.laneFollow`, from the server bridge.
    func serveLaneFollow(
        _ request: LaneFollowRequest, from peer: SyncLanePeer,
        sink: @escaping @Sendable (LaneFrame) async -> Bool
    ) async {
        // T3 (tenancy plan §3.5 item 6, §7.1.2 table F): a guest is never served a lane or a
        // mirror, for any subject and whatever kind it declares; `HydrangeaNodeLanes.resolve` gives
        // `.projectRoot` no scope floor, so the refusal sits here, before the service is asked.
        if let pin = await committedPin(peer.deviceID), pin.isGuest {
            logGuestRefused(
                deviceID: peer.deviceID, verb: "laneFollow",
                reason: "lanes are not served to guests")
            if !request.stop {
                _ = await sink(LaneFrame(
                    subject: request.subject, epoch: 0, frameSeq: 0,
                    end: LaneEnd(reason: .notDesignated)))
            }
            return
        }
        guard let service = ensureLaneService() else {
            if !request.stop {
                _ = await sink(LaneFrame(
                    subject: request.subject, epoch: 0, frameSeq: 0,
                    end: LaneEnd(reason: .notDesignated)))
            }
            return
        }
        await service.serve(request, from: peer, sink: sink)
    }

    /// `ClientMsg.laneAck`, from the server bridge.
    func receiveLaneAck(_ ack: LaneAck, from peer: SyncLanePeer) async {
        await laneService?.receiveAck(ack, from: peer)
    }

    /// `ClientMsg.laneRoleSwitch` (B9 W4), from the server bridge.
    func receiveLaneRoleSwitch(_ roleSwitch: LaneRoleSwitch, from peer: SyncLanePeer) async {
        await laneService?.receiveRoleSwitch(roleSwitch, from: peer)
    }

    /// B9 W4: announces an in-place lane role switch to `deviceID`, the lane's owner.
    func sendLaneRoleSwitch(_ roleSwitch: LaneRoleSwitch, to deviceID: String) async -> Bool {
        guard let client = committedClient else { return false }
        return await client.runtime.sendLaneRoleSwitch(roleSwitch, to: deviceID)
    }

    // MARK: - Former-owner backups (B9 W4)

    /// The backups this Mac holds of its former sessions' uncommitted work (one per session, a
    /// `HydrangeaLaneBackupHold` on its mirror backups): exempt from pruning until acknowledged.
    /// What the app's `HydrangeaOwnerBackupSource.ownerBackups` lists. Empty before the lanes start.
    public func formerOwnerBackups() async -> [HydrangeaFormerOwnerBackup] {
        await laneService?.formerOwnerBackups() ?? []
    }

    /// The user has seen `sessionID`'s former-owner backups: the hold goes (`releaseBackups`), so
    /// the ordinary 14-day / 1 GiB pruning applies to them again; no file is touched. False when
    /// none was held.
    @discardableResult
    public func acknowledgeFormerOwnerBackups(sessionID: SessionID) async -> Bool {
        await laneService?.acknowledgeFormerOwnerBackups(sessionID) ?? false
    }

    /// Deletes `sessionID`'s held former-owner backups and their hold. False when none was held,
    /// or a backup could not be removed (the hold then stays on what is left).
    @discardableResult
    public func discardFormerOwnerBackups(sessionID: SessionID) async -> Bool {
        await laneService?.discardFormerOwnerBackups(sessionID) ?? false
    }

    /// This Mac ran `sessionID` before it was superseded, and follows it as a mirror now (the
    /// tombstoned same-session adoption, or the host's own knowledge): its backups are held, so
    /// the uncommitted work the mirror's first reset backs up is never pruned unseen.
    public func noteFormerOwnerReturned(sessionID: SessionID) async {
        await laneService?.holdFormerOwnerBackups(sessionID, formerOwner: nil)
    }

    /// Installs the lane frame handler on the committed client runtime once per client
    /// generation, so a reconnect never stacks a second one. Returns the generation installed.
    func installLaneFrameHandler(ifNot installed: UInt64?) async -> UInt64? {
        guard let client = committedClient else { return nil }
        guard client.generationID != installed else { return installed }
        await client.runtime.setLaneFrameHandler { [weak self] frame, deviceID in
            await self?.laneService?.receive(frame, from: deviceID)
        }
        // Lane outboxes ride the device's inbound connections only: they go once its last one
        // has closed (the sink reporting its connection gone is the first path; this one also
        // frees the frame a sink still holds). An outbound disconnect alone frees nothing.
        if let server = committedServer, server.generationID == client.generationID {
            await server.host.setPeerConnectionsEndedHandler { [weak self] deviceID in
                await self?.laneService?.peerGone(deviceID)
            }
        }
        return client.generationID
    }

    func sendLaneFollow(_ request: LaneFollowRequest, to deviceID: String) async -> Bool {
        guard let client = committedClient else { return false }
        return await client.runtime.sendLaneFollow(request, to: deviceID)
    }

    func sendLaneAck(_ ack: LaneAck, to deviceID: String) async -> Bool {
        guard let client = committedClient else { return false }
        return await client.runtime.sendLaneAck(ack, to: deviceID)
    }

    /// Tells this generation's mirror policy which sessions the lane stream writes.
    func setLaneStreamedSessions(_ sessions: Set<SessionID>) async {
        await currentCommittedClient()?.mirrorPolicy?.excluding(streamed: sessions)
    }

    private func makeLanesEnvironment(
        _ delegate: any HydrangeaConvergenceHostDelegate
    ) -> HydrangeaNodeLanesEnvironment {
        let runtimeBox = durabilityRuntimeBox
        let clock = serverDependencies.clock
        let owner = serverDependencies.ownerDeviceIDProvider
        let bridge = serverDependencies.hostBridge
        let mirrorStore = serverDependencies.clientDependencies.mirrorStore
        let log = diagnosticsLog
        var environment = HydrangeaNodeLanesEnvironment(
            clock: clock,
            delegate: delegate,
            localDeviceID: { owner.value() },
            standbyDeviceID: { [weak self] in await self?.configuration.standbyDeviceID },
            laneKey: { projectUUID, generation in
                // The owner seals under its newest held generation; a follower opens each frame
                // under the generation it names, when it holds that key.
                await runtimeBox.withRuntime { runtime -> HydrangeaLaneKey? in
                    guard let custody = await runtime.hydrangeaService?.custody else { return nil }
                    let wanted = generation ?? ((try? custody.heldKeySlots()) ?? [])
                        .filter { $0.projectUUID == projectUUID }.map(\.generation).max() ?? 1
                    guard let key = custody.key(for: projectUUID, generation: wanted) else {
                        return nil
                    }
                    return HydrangeaLaneKey(projectKey: key, generation: wanted)
                } ?? nil
            },
            root: configuration.durabilityStoreRoot.appendingPathComponent(
                "convergence", isDirectory: true),
            connectedPeerIDs: { [weak self] in await self?.connectedPeerIDs() ?? [] },
            sendFollow: { [weak self] request, deviceID in
                await self?.sendLaneFollow(request, to: deviceID) ?? false
            },
            sendAck: { [weak self] ack, deviceID in
                await self?.sendLaneAck(ack, to: deviceID) ?? false
            },
            installFrameHandler: { [weak self] installed in
                await self?.installLaneFrameHandler(ifNot: installed)
            },
            log: { line in
                log.append(subsystem: .durability, message: line, at: clock.now())
                await delegate.convergenceDidLog(line)
            })
        // Canary 1041: the election ran for a session once it named a standby or found none.
        environment.standbyElectionRan = { [assignments = standbyAssignments] id in
            assignments.all[id] != nil || assignments.standbyMisses(for: id) != nil
        }
        environment.leaseGrantorIDs = { [stamps = leaseGrantorStamps] in stamps.grantorIDs(for: $0) }
        environment.leaseLanes = leaseLanePort()
        environment.transcriptTap = laneTranscriptTap
        environment.transcriptEvents = { id, afterSeq in
            guard let served = await bridge.transcriptEvents(id, afterSeq: afterSeq) else {
                return nil
            }
            return (served.revertEpoch, served.events)
        }
        if let mirrorStore {
            environment.mirror = HydrangeaLaneMirrorPort(
                held: { id in
                    guard await mirrorStore.has(id) else { return nil }
                    return (await mirrorStore.heldSeq(id), await mirrorStore.heldEpoch(id))
                },
                append: { id, events in try? await mirrorStore.append(id, events: events) },
                truncate: { id, through, epoch in
                    try? await mirrorStore.truncate(id, throughSeq: through, revertEpoch: epoch)
                })
        }
        environment.setStreamedSessions = { [weak self] sessions in
            await self?.setLaneStreamedSessions(sessions)
        }
        environment.readinessChanged = { [weak self] in
            await self?.convergenceService?.refreshStandby()
        }
        // A root lane's files move phase 1's applied marker (B5 root lanes).
        environment.rootLaneApplied = { [weak self] writer, repoPath, floor, touched in
            await self?.ensureConvergenceService()?.recordRootLaneApplied(
                writer: writer, repoPath: repoPath, floor: floor, touched: touched)
        }
        environment.latestRootPin = { [weak self] namespace, writer in
            await self?.convergenceService?.latestRootPin(namespace, writer: writer)
        }
        environment.implicitLocks = { [weak self] namespace in
            await self?.makeImplicitLocks(namespace)
        }
        // B5 lane tail: the owner streams its open trace tail to a session's standby, which joins
        // it to the sealed segments it holds; recorded events open a tap window like an append.
        let trace = self.trace
        environment.traceTail = { id in await trace.laneTail(sessionID: id) }
        environment.followedTraceTail = { tail, projectUUID in
            await trace.receiveFollowedTail(tail, projectUUID: projectUUID)
        }
        trace.recordedHook.set { [tap = laneTranscriptTap] id in tap.note(id) }
        // B9 W1 session worktree mirrors, behind the delegate's `followsSessionMirrors`. Owner: a
        // peer is served a mirror only when its card shows a Mac holding the session's project (a
        // descriptor matching this host's) and the project key, the election's checks; a session
        // the host leaves out of `standbySessions` (its project opts out) is mirrored by no one.
        // Follower: a peer is asked for one only when its last Welcome advertised
        // `canServeLaneMirrors`.
        environment.mirrorPeerEligible = { [weak self] sessionID, projectUUID, peer in
            // T3: never a guest pin, whatever its card declares (a mirror is Mac-only, §3.5).
            guard let self, await self.committedPin(peer)?.isGuest != true,
                let inputs = await self.standbyElectionInputs(),
                let card = inputs.peers.first(where: { $0.deviceID == peer })?.presence,
                card.kind == .mac,
                card.decryptableProjectKeyGenerations.contains(where: { $0.projectUUID == projectUUID })
            else { return false }
            let session = await delegate.standbySessions().first { $0.sessionID == sessionID }
            let ownerProject = inputs.ownerPresence?.projects.first {
                $0.projectID.rawValue == session?.projectID
            }
            return card.projects.contains { held in
                held.projectID.rawValue == session?.projectID || (ownerProject.map(held.matches) ?? false)
            }
        }
        environment.peerServesMirrors = { [weak self] peer in
            await self?.committedClient?.runtime.peerServesLaneMirrors(peer)
        }
        // B9 W4: a mirror <-> standby switch is announced to the owner, and is in place only when
        // the owner took it (`canSwitchLaneRoles`).
        environment.sendRoleSwitch = { [weak self] roleSwitch, deviceID in
            await self?.sendLaneRoleSwitch(roleSwitch, to: deviceID) ?? false
        }
        // B9 W2: no new mirror starts while this host shows a strain the standby election counts.
        environment.hostStrains = { [weak self] in
            guard let condition = await self?.hostCondition else { return [] }
            return HydrangeaHostStrain.strains(of: condition)
        }
        return environment
    }

    /// Phase 4's implicit device-user locks for a project's root (B5 L1), over the project's lock
    /// domain. Nil, so that every edit streams as before, unless the host switched them on, this
    /// host has an identity, and the host knows the project. A project whose locks the ledger does
    /// not replicate holds on this host's engine only.
    /// Edits are written to the lock domain of the project's default branch: the root checkout
    /// is the base of every session's worktree, and that branch is the domain of the sessions
    /// that edit the same files.
    func makeImplicitLocks(_ namespace: UUID) async -> ImplicitPathLocks? {
        guard let delegate = delegates.convergence, await delegate.implicitPathLocks(),
            let device = serverDependencies.ownerDeviceIDProvider.value()
        else { return nil }
        guard let project = await delegates.durability.lockContexts().compactMap(\.project)
            .first(where: { $0.uuid == namespace })
        else { return nil }
        let domain = LockDomain(project.defaultBranch)
        let portClock = serverDependencies.clock
        var port = HydrangeaNodeImplicitLockPort(
            deviceID: device, projectUUID: namespace, domain: domain,
            engine: serverDependencies.lockEngine,
            remoteAuthority: { [weak self] in
                await self?.lockAuthority?.remoteAuthority(projectUUID: namespace)
            },
            wireAcquire: { [weak self] holder, path, authority, onQueued in
                guard let client = await self?.committedClient else { return nil }
                return await client.runtime.hydrangeaLockAcquire(
                    projectUUID: namespace, domainRef: domain.ref, sessionID: holder,
                    paths: [path], from: authority, onQueued: onQueued)
            },
            wireRelease: { [weak self] holder, authority in
                guard let client = await self?.committedClient else { return false }
                return await client.runtime.hydrangeaLockRelease(
                    projectUUID: namespace, domainRef: domain.ref, sessionID: holder,
                    paths: nil, requiredHeads: [], from: authority)
            })
        // OPT-1.5 wire part: the batched, non-waiting request against an authority whose CURRENT
        // connection announced `canTryAcquireLocks` (the capability is read on every ask: no live
        // connection reads nil and nothing is sent), and the path-list release that goes with its
        // shared holder. Today's per-path verbs stay for every other authority. No epoch is sent yet.
        port.wireTry = { [weak self] holder, paths, authority in
            guard let client = await self?.committedClient else { return nil }
            return await client.runtime.hydrangeaLockTryAcquire(
                projectUUID: namespace, domainRef: domain.ref, sessionID: holder, paths: paths,
                authorityEpoch: nil, from: authority)
        }
        port.wireCapability = { [weak self] authority in
            guard let client = await self?.committedClient else { return nil }
            return await client.runtime.peerTriesLocks(authority)
        }
        port.wireReleasePaths = { [weak self] holder, paths, authority in
            guard let client = await self?.committedClient else { return false }
            return await client.runtime.hydrangeaLockRelease(
                projectUUID: namespace, domainRef: domain.ref, sessionID: holder, paths: paths,
                requiredHeads: [], from: authority)
        }
        // OPT-1.5 A4: a parked path the replicated lock fold shows held by another holder is not
        // asked of a remote authority again until the port's backstop (30 s) has passed.
        port.now = { portClock.now() }
        port.heldElsewhere = { [weak self] paths in
            guard let self else { return [] }
            let fold = await self.durabilityRuntimeBox.withRuntime { runtime in
                await runtime.lockFold(projectUUID: namespace)
            } ?? nil
            guard let held = fold?.domains[domain.ref]?.held else { return [] }
            return HydrangeaImplicitFoldCheck.heldElsewhere(held: held, paths: paths, device: device)
        }
        // OPT-1.5 R2-F3b and the reconciliation: what the replicated fold shows held by THIS
        // device's own implicit holder. Nil when the fold cannot be read (nothing is concluded).
        port.heldByMe = { [weak self] in
            guard let self else { return nil }
            let fold = await self.durabilityRuntimeBox.withRuntime { runtime in
                await runtime.lockFold(projectUUID: namespace)
            } ?? nil
            guard let fold else { return nil }
            return HydrangeaImplicitFoldCheck.heldBy(
                held: fold.domains[domain.ref]?.held ?? [:], device: device, project: namespace)
        }
        // R2-F3a: the port's own duty (release what is owed, reconcile with the fold) runs on a
        // timer of its own, whether or not the user edits. The locks hold the loop, so it ends with
        // them.
        let settleClock = serverDependencies.clock
        let settleLoop = HydrangeaImplicitSettleLoop(port: port, sleep: { try await settleClock.sleep($0) })
        let clock = serverDependencies.clock
        let parkedRoot = configuration.durabilityStoreRoot
            .appendingPathComponent("convergence", isDirectory: true)
            .appendingPathComponent("parked", isDirectory: true)
            .appendingPathComponent(namespace.uuidString, isDirectory: true)
        let rootPath = project.rootPath
        let log = diagnosticsLog
        return ImplicitPathLocks(
            port: port, now: { clock.now() },
            park: { paths in
                _ = settleLoop  // owned by the locks: it ends when they do
                // The path stays out of the lane until its lock is granted (D14: the parked set
                // is in `parked.json`, so it stays out across a restart too).
                log.append(
                    subsystem: .durability,
                    message: "convergence: parked \(paths.count) edit(s) waiting on another holder's lock",
                    at: clock.now())
            },
            unpark: { paths in
                // Granted (the edit streams) or discarded: the aside copies no longer stand for
                // a waiting edit.
                HydrangeaNode.removeAsideCopies(root: parkedRoot, paths: paths)
            },
            aside: { paths in
                // "Captured and parked": each local version is copied beside the convergence state
                // by the verified pre-image writer. A copy that cannot be verified does not stop
                // the parking (withholding destroys nothing here), but it is logged and kept on
                // the record.
                let tree = URL(fileURLWithPath: rootPath)
                var found: [String: ParkedAside] = [:]
                for path in paths.sorted() {
                    do {
                        let record = try LaneBackup.preserve(
                            path: path, from: tree, into: parkedRoot, opSeq: 0, now: clock.now())
                        found[path] = ParkedAside(location: record.location, localDigest: record.digest)
                    } catch LaneBackupError.unreadable(let code) where code == ENOENT || code == ENOTDIR {
                        // The edit deleted the path: there is no version to keep.
                        found[path] = ParkedAside()
                    } catch {
                        found[path] = ParkedAside(failure: "\(error)")
                        log.append(
                            subsystem: .durability,
                            message: "convergence: parked edit of \(path) has no verified aside copy: \(error)",
                            at: clock.now())
                    }
                }
                return found
            },
            localVersion: { path in
                // A restart compares the checkout with the lane's version the way the capture reads
                // a file: the content digest, a symlink's by its target, and the executable bit.
                let full = URL(fileURLWithPath: rootPath).appendingPathComponent(path).path
                let files = LiveLaneFileSystem()
                do {
                    let status = try files.lstat(full)
                    switch status.kind {
                    case .symlink:
                        let target = try files.readlink(full)
                        return .present(
                            digest: HydrangeaLaneKey.digest(Data(target.utf8)), executable: false,
                            symlink: true)
                    case .regular:
                        if status.dataless { return .unreadable }
                        return .present(
                            digest: try LaneBackup.digest(of: full, fileSystem: files),
                            executable: status.permissions & 0o111 != 0, symlink: false)
                    case .directory, .other:
                        return .unreadable
                    }
                } catch let error as LaneFileError where error.code == ENOENT || error.code == ENOTDIR {
                    return .absent
                } catch let error as LaneBackupError where error.errno == ENOENT || error.errno == ENOTDIR {
                    return .absent
                } catch {
                    return .unreadable
                }
            },
            store: ParkedEditStore(directory: parkedRoot))
    }
}
