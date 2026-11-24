import Foundation
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaTransfer

/// Why a resuscitation did not happen.
public enum HydrangeaResuscitationError: Error, Sendable, Equatable {
    /// Another resuscitation of this session is already running here.
    case alreadyRunning
    /// This Mac already runs the session; there is nothing to resuscitate.
    case alreadyHere
    /// The relay did not confirm the owner gone, before starting or just before activation.
    case ownerNotConfirmedGone(HydrangeaRelayPresenceProbeResult)
    /// This Mac holds no mirror of the session's transcript.
    case noMirroredTranscript
    /// No local project has the session's project ID.
    case projectNotHere
    /// Neither the shards nor the remote branch could rebuild the worktree.
    case noCodeSource
    /// The shards exist on peers this Mac can only reach over a direct link.
    case needsDirectLink
    /// The candidate's ownership was superseded while reconstruction was in progress.
    case ownershipChanged
    /// Automatic reconstruction refuses unsafe paths or a stale/non-owner candidate envelope.
    case invalidCandidate
    /// Another session of this Mac uses the worktree path and cannot be joined (archived,
    /// finished, moving, or on another branch): nothing there was touched.
    case worktreeInUse(SessionID)
}

/// Where a resuscitated session's files came from (B6).
public enum HydrangeaResuscitationCodeSource: String, Sendable, Equatable {
    /// This host's warm standby lane, adopted in place (B5 §3.6).
    case lane
    /// The Hydrangea shards (decision 3).
    case shards
    /// The pushed branch, when no shards were held.
    case remote
}

/// What the `.lane` code source is asked for (B6): everything the adoption needs that the
/// resuscitator knows.
public struct HydrangeaLaneRestoreRequest: Sendable, Equatable {
    public var projectRoot: URL
    public var sessionID: SessionID
    public var worktree: URL
    public var branch: String?
    /// The dead owner's generation: a lane following another one is not used.
    public var ownerGeneration: UInt64
    /// Roll back to the lane's accepted checkpoint. False for Claude until the F4 follow-up spike
    /// shows `--resume` continues from a tool-result cut (B5 §8), so a Claude lane keeps its tip.
    public var rollBackToCheckpoint: Bool
    /// Where the backend resumes from its native file, when the resuscitator can name it.
    public var nativePlacement: URL?

    public init(
        projectRoot: URL, sessionID: SessionID, worktree: URL, branch: String?,
        ownerGeneration: UInt64, rollBackToCheckpoint: Bool, nativePlacement: URL?
    ) {
        self.projectRoot = projectRoot
        self.sessionID = sessionID
        self.worktree = worktree
        self.branch = branch
        self.ownerGeneration = ownerGeneration
        self.rollBackToCheckpoint = rollBackToCheckpoint
        self.nativePlacement = nativePlacement
    }
}

/// What a resuscitation reads and writes outside the node's ports: each a thin seam over an
/// existing primitive, so the sequence can be tested without a mesh.
public struct HydrangeaResuscitationEnvironment: Sendable {
    /// The `.lane` code source (B6): adopt this host's standby lane of the session as its
    /// worktree. Nil, or a nil answer, means no usable lane, and the shards are tried as before.
    public var restoreFromLane: (@Sendable (HydrangeaLaneRestoreRequest) async -> HydrangeaLaneRestore?)?
    /// Ends a lane adoption: committed once the session activated here, else put back.
    public var finishLanePromotion: @Sendable (SessionID, _ committed: Bool) async -> Void = { _, _ in }
    /// B6 slice 2: where this host's standby lane of the session is staged at its final path
    /// (`HydrangeaNode.stagedStandbyLane`). A staged lane at the worktree path is not a crashed
    /// attempt's leftover: it is never cleared before the lane is tried. Nil: nothing is staged.
    public var stagedLane: (@Sendable (SessionID) async -> URL?)?
    /// Makes a lane staged at the worktree path give it up, when the lane is not used and the
    /// shards or the branch are restored there instead (`HydrangeaNode.yieldStagedStandbyLane`).
    public var yieldStagedLane: @Sendable (URL) async -> Void = { _ in }
    /// One lane per worktree: who else uses the session's worktree path on this host, and whether
    /// the session shares its worktree with another of its owner's sessions (an Orchestra
    /// supervisor and its workers share one; the first of them resuscitated here took the path).
    /// A live one on the session's branch is joined, as it ran on its owner, instead of the path
    /// being cleared and restored; any other user of the path stops the resuscitation. Nil: none,
    /// unless the transfer delegate is a `HydrangeaResuscitationJoinDelegate`.
    public var worktreeUse: (@Sendable (
        _ candidate: HydrangeaResuscitationCandidate, _ worktree: URL
    ) async -> HydrangeaResuscitationWorktreeUse)?
    /// `AppStore.confirmOwnerGone`: only `.hostAbsent` lets a resuscitation proceed.
    public var confirmOwnerGone: @Sendable (String) async -> HydrangeaRelayPresenceProbeResult
    /// The local transcript mirror for a session, with its contiguous held prefix.
    public var mirroredTranscript: @Sendable (SessionID) async -> (url: URL, heldSeq: UInt64)?
    /// The Hydrangea project UUID for a project ID.
    public var projectUUID: @Sendable (ProjectID) -> UUID
    /// Back-fill and materialize the worktree from shards (`rebuildDurabilitySession`).
    public var restoreWorktree: @Sendable (
        _ projectRoot: URL, _ projectUUID: UUID, _ sessionID: SessionID, _ worktree: URL
    ) async throws -> HydrangeaRestoreOutcome
    /// The git fallback: fetch the pushed branch and add a worktree on it. Nil when the remote
    /// has no such branch.
    public var restoreFromRemote: @Sendable (
        _ projectRoot: URL, _ branch: String, _ worktree: URL
    ) async throws -> TransferStagedWorktree?
    /// Reassemble the native transcript from shards at the given file; returns the backend
    /// session ID to resume with, or nil (fresh context).
    public var restoreNativeTranscript: @Sendable (
        _ projectUUID: UUID, _ sessionID: SessionID, _ file: URL
    ) async throws -> String?
    public var now: @Sendable () -> Date

    public init(
        confirmOwnerGone: @escaping @Sendable (String) async -> HydrangeaRelayPresenceProbeResult,
        mirroredTranscript: @escaping @Sendable (SessionID) async -> (url: URL, heldSeq: UInt64)?,
        projectUUID: @escaping @Sendable (ProjectID) -> UUID,
        restoreWorktree: @escaping @Sendable (URL, UUID, SessionID, URL) async throws
            -> HydrangeaRestoreOutcome,
        restoreFromRemote: @escaping @Sendable (URL, String, URL) async throws
            -> TransferStagedWorktree?,
        restoreNativeTranscript: @escaping @Sendable (UUID, SessionID, URL) async throws -> String?,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.confirmOwnerGone = confirmOwnerGone
        self.mirroredTranscript = mirroredTranscript
        self.projectUUID = projectUUID
        self.restoreWorktree = restoreWorktree
        self.restoreFromRemote = restoreFromRemote
        self.restoreNativeTranscript = restoreNativeTranscript
        self.now = now
    }
}

/// A resuscitated session's worktree path as the host sees it (one lane per worktree).
public struct HydrangeaResuscitationWorktreeUse: Sendable, Equatable {
    /// Who uses the path on this host now, apart from the session itself.
    public enum Holder: Sendable, Equatable {
        /// Nobody: anything at the path is a crashed attempt's leftover.
        case nobody
        /// A live session (not archived, finished or moving) on the session's branch: the session
        /// joins its worktree. The base is that session's, else where the worktree stands.
        case joinable(TransferStagedWorktree)
        /// A session that cannot be joined: archived, finished, moving, or on another branch.
        /// Nothing at the path is touched, and the resuscitation stops (`worktreeInUse`).
        case occupied(SessionID)
    }

    public var holder: Holder
    /// Another session of the worktree comes first (`HydrangeaSessionLaneGroups`: one no worker
    /// spawned, then the oldest), in the dead owner's ledger or here: the session shares that
    /// one's worktree, so it records no base and never owns the worktree here, whichever of them
    /// is resuscitated first.
    public var sharer: Bool

    public init(holder: Holder = .nobody, sharer: Bool = false) {
        self.holder = holder
        self.sharer = sharer
    }
}

/// The host's `HydrangeaResuscitationEnvironment.worktreeUse`, through its transfer delegate.
public protocol HydrangeaResuscitationJoinDelegate: Sendable {
    /// Who else uses `worktree` here, and whether `candidate` shares it with a session that
    /// comes first.
    func resuscitationWorktreeUse(
        _ candidate: HydrangeaResuscitationCandidate, at worktree: URL
    ) async -> HydrangeaResuscitationWorktreeUse
}

/// One resuscitation per worktree path at a time, across every resuscitator in the process (the
/// manual Resuscitate builds one per call, the failover monitor holds its own). The sessions of
/// one worktree share it; a later one waits its turn, first come first served, and then joins
/// what the first rebuilt, rather than failing and waiting out the monitor's debounce. Only a
/// second run of the same session is refused (`alreadyRunning`).
final class HydrangeaResuscitationPathGate: @unchecked Sendable {
    static let shared = HydrangeaResuscitationPathGate()

    private struct Waiter {
        var ticket: UInt64
        var continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    /// The sessions in, by path: a second run of one resolves to the same path.
    private var sessions: Set<String> = []
    private var held: Set<String> = []
    private var queues: [String: [Waiter]] = [:]
    /// Tickets not handed the path yet, and those cancelled before they queued.
    private var pending: Set<UInt64> = []
    private var cancelled: Set<UInt64> = []
    private var lastTicket: UInt64 = 0

    /// Takes `path` for `session`, waiting behind whoever holds or awaits it. Throws
    /// `alreadyRunning` when `session` is being resuscitated in this process already, and
    /// `CancellationError` when the task is cancelled while it waits.
    func enter(_ session: SessionID, path: String) async throws {
        let entry = Self.entry(session, path)
        let ticket = try lock.withLock { () throws -> UInt64? in
            guard sessions.insert(entry).inserted else {
                throw HydrangeaResuscitationError.alreadyRunning
            }
            if held.insert(path).inserted { return nil }
            lastTicket &+= 1
            pending.insert(lastTicket)
            return lastTicket
        }
        guard let ticket else { return }
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    let now = lock.withLock { () -> Result<Void, any Error>? in
                        if cancelled.remove(ticket) != nil {
                            pending.remove(ticket)
                            return .failure(CancellationError())
                        }
                        if held.insert(path).inserted {
                            pending.remove(ticket)
                            return .success(())
                        }
                        queues[path, default: []].append(Waiter(ticket: ticket, continuation: continuation))
                        return nil
                    }
                    if let now { continuation.resume(with: now) }
                }
            } onCancel: {
                let waiter = lock.withLock { () -> Waiter? in
                    if let index = queues[path]?.firstIndex(where: { $0.ticket == ticket }) {
                        let waiter = queues[path]?.remove(at: index)
                        if queues[path]?.isEmpty == true { queues[path] = nil }
                        pending.remove(ticket)
                        return waiter
                    }
                    if pending.contains(ticket) { cancelled.insert(ticket) }
                    return nil
                }
                waiter?.continuation.resume(throwing: CancellationError())
            }
        } catch {
            _ = lock.withLock { sessions.remove(entry) }
            throw error
        }
    }

    /// Gives `path` up, to the next session waiting for it if there is one. Synchronous, so a
    /// `defer` releases it on every way out.
    func leave(_ session: SessionID, path: String) {
        let next = lock.withLock { () -> Waiter? in
            sessions.remove(Self.entry(session, path))
            guard var queue = queues[path], !queue.isEmpty else {
                held.remove(path)
                return nil
            }
            let next = queue.removeFirst()
            queues[path] = queue.isEmpty ? nil : queue
            pending.remove(next.ticket)
            return next
        }
        // Handed over: the path stays held, now for the next one.
        next?.continuation.resume()
    }

    private static func entry(_ session: SessionID, _ path: String) -> String {
        path + "\u{0}" + session.rawValue
    }
}

/// Rebuilds a dead peer's session on this Mac (AGENT_RESUSCITATION §6.3, item 2). It is the
/// transfer destination half with local producers instead of a live source:
///
/// 1. the relay confirms the owner gone;
/// 2. the project is resolved through the transfer delegate, by project ID;
/// 3. the worktree is this host's standby lane, adopted in place (B6), or else restored from
///    shards, or else from the pushed branch (`codeSource(of:)` records which);
/// 4. the mirrored transcript is placed and its header rewritten for the new worktree;
/// 5. the native transcript is the lane's verified copy, or restored from shards where it exists
///    (else fresh context);
/// 6. the relay is asked again, and only then the session is activated through the transfer
///    persistence port, carrying the dead owner's generation, so the row lands one higher. That
///    write is the claim (§4), and the only commit point: everything before it is files at paths
///    derived from the session, which a retry clears first through the transfer discard;
/// 7. once the session is active, a lane rolled back to a backend checkpoint has its interrupted
///    step re-run or put to the owner, by the trace (B7, `HydrangeaRedoPolicy`).
public actor HydrangeaSessionResuscitator {
    private let localDeviceID: String
    private let persistence: any HydrangeaTransferPersistence
    private let ownership: any HydrangeaSessionOwnershipPersistence
    private let delegate: any HydrangeaTransferPayloadDelegate
    private let environment: HydrangeaResuscitationEnvironment
    private var running: Set<SessionID> = []
    private var codeSources: [SessionID: HydrangeaResuscitationCodeSource] = [:]
    private var redoDecisions: [SessionID: HydrangeaRedoDecision] = [:]

    /// Where the last resuscitation of `id` here took its files from, whether or not it committed.
    public func codeSource(of id: SessionID) -> HydrangeaResuscitationCodeSource? { codeSources[id] }

    /// What the last committed resuscitation of `id` here decided about its interrupted step
    /// (B7); nil when it had nothing to re-run from or the host takes no decision.
    public func redoDecision(of id: SessionID) -> HydrangeaRedoDecision? { redoDecisions[id] }

    public init(
        localDeviceID: String,
        persistence: any HydrangeaTransferPersistence,
        ownership: any HydrangeaSessionOwnershipPersistence,
        delegate: any HydrangeaTransferPayloadDelegate,
        environment: HydrangeaResuscitationEnvironment
    ) {
        self.localDeviceID = localDeviceID
        self.persistence = persistence
        self.ownership = ownership
        self.delegate = delegate
        self.environment = environment
    }

    /// Resuscitates `candidate` here and returns the activation that committed it.
    public func resuscitate(
        _ candidate: HydrangeaResuscitationCandidate
    ) async throws -> TransferDestinationActivation {
        let id = candidate.sessionID
        guard !running.contains(id) else { throw HydrangeaResuscitationError.alreadyRunning }
        running.insert(id)
        defer { running.remove(id) }
        return try await run(candidate)
    }

    /// What convinced the monitor the owner is gone. The manual gate and the general tier need the
    /// relay to confirm the host's absence at the start and again before activation. The
    /// low-latency tier acts on a qualified direct path falling silent, which the relay cannot
    /// confirm in time (it keeps a dead socket for its ping timeout), so it skips that check; the
    /// monitor's final validation re-checks the heartbeat instead, and the owner fence settles
    /// any false positive (decision 7).
    public enum OwnerEvidence: Sendable, Equatable {
        case relayAbsence
        case heartbeatSilence
    }

    /// Automatic mode requires an atomic fence+activation port. The monitor's final validation
    /// runs after reconstruction and before that transaction, never bypassing the manual gate.
    /// Reconstruction ports acquire their own project-then-session leases. Do not wrap the whole
    /// restore in a session lease: that inverts the order and nests non-reentrant writer claims.
    /// The node's claim authority is held only across final validation and CAS activation.
    public func resuscitateAutomatically(
        _ candidate: HydrangeaResuscitationCandidate,
        activation: any HydrangeaResuscitationActivationPersistence,
        claimAuthority: HydrangeaTransferClaimAuthority? = nil,
        ownerEvidence: OwnerEvidence = .relayAbsence,
        validate: @escaping @Sendable () async throws -> Void
    ) async throws -> TransferDestinationActivation {
        let id = candidate.sessionID
        let slug = candidate.summary.branch.hasPrefix("nucleic/")
            ? String(candidate.summary.branch.dropFirst("nucleic/".count)) : id.rawValue
        guard SessionTransferImporter.isSafePathComponent(id.rawValue),
              SessionTransferImporter.isSafePathComponent(slug),
              candidate.summary.ownership == candidate.ownership,
              candidate.summary.movedTo == nil, !candidate.summary.archived else {
            throw HydrangeaResuscitationError.invalidCandidate
        }
        guard !running.contains(id) else { throw HydrangeaResuscitationError.alreadyRunning }
        running.insert(id)
        defer { running.remove(id) }
        try await validate()
        return try await run(candidate, automaticActivation: activation,
                             claimAuthority: claimAuthority, ownerEvidence: ownerEvidence,
                             validate: validate)
    }

    private func run(
        _ candidate: HydrangeaResuscitationCandidate,
        automaticActivation: (any HydrangeaResuscitationActivationPersistence)? = nil,
        claimAuthority: HydrangeaTransferClaimAuthority? = nil,
        ownerEvidence: OwnerEvidence = .relayAbsence,
        validate: (@Sendable () async throws -> Void)? = nil
    ) async throws -> TransferDestinationActivation {
        let summary = candidate.summary
        let id = candidate.sessionID
        let owner = candidate.ownerDeviceID

        // The ownership port resolves a "Moved to" or superseded row to the other device, so a
        // stamp naming this one is a live session this Mac already runs.
        if try await ownership.sessionOwnership(id: id)?.ownerDeviceID == localDeviceID {
            throw HydrangeaResuscitationError.alreadyHere
        }
        if ownerEvidence == .relayAbsence { try await requireOwnerGone(owner) }
        guard let mirror = await environment.mirroredTranscript(id) else {
            throw HydrangeaResuscitationError.noMirroredTranscript
        }
        if automaticActivation != nil, mirror.heldSeq < summary.lastSeq {
            throw HydrangeaResuscitationError.noMirroredTranscript
        }
        let projectID = ProjectID(rawValue: summary.projectID)
        let resuscitationID = "resuscitate-\(id.rawValue)"
        let descriptor = ProjectDescriptor(
            projectID: projectID, name: summary.projectName, rootCommitSHA: nil,
            normalizedRemote: nil, defaultBranch: "main")
        guard case .resolved(let project) = await delegate.resolveTransferDestinationProject(
            TransferDestinationProjectRequest(
                transferID: resuscitationID, sourceDeviceID: owner, descriptor: descriptor))
        else { throw HydrangeaResuscitationError.projectNotHere }
        let projectUUID = environment.projectUUID(project.projectID)

        let slug = summary.branch.hasPrefix("nucleic/")
            ? String(summary.branch.dropFirst("nucleic/".count)) : id.rawValue
        let worktreeURL = project.worktreeBase.appendingPathComponent(slug, isDirectory: true)
        // One resuscitation per worktree path at a time, in the whole process: the sessions of
        // one worktree (an Orchestra supervisor and its workers) share it, and a second one
        // rebuilding the path while the first runs would clear it under the first. The later one
        // waits its turn, then joins what the first rebuilt.
        let pathKey = worktreeURL.standardizedFileURL.path
        try await HydrangeaResuscitationPathGate.shared.enter(id, path: pathKey)
        defer { HydrangeaResuscitationPathGate.shared.leave(id, path: pathKey) }
        let transcriptDir = project.transcriptsRoot
            .appendingPathComponent(id.rawValue, isDirectory: true)
        let transcriptURL = transcriptDir.appendingPathComponent("transcript.jsonl")
        let mirroredHeader = try TransferTranscriptHeader.read(from: mirror.url)
        if automaticActivation != nil,
           let epoch = summary.revertEpoch, epoch != (mirroredHeader.revertEpoch ?? 0) {
            throw HydrangeaResuscitationError.noMirroredTranscript
        }

        func staged(
            _ worktree: TransferStagedWorktree, _ native: NativeRestore = NativeRestore()
        ) -> TransferStagedSessionManifest {
            TransferStagedSessionManifest(
                transferID: resuscitationID, sourceDeviceID: owner,
                record: record(candidate, mirror, worktree, backendSessionID: native.backendSessionID),
                project: project, worktree: worktree, transcriptURL: transcriptURL,
                payloads: native.payloads, effectiveBackendSessionID: native.backendSessionID,
                nativeTranscriptPath: native.path, revertEpoch: mirroredHeader.revertEpoch ?? 0,
                stagedAt: environment.now())
        }
        func discard(_ manifest: TransferStagedSessionManifest) async throws {
            try await delegate.discardTransferredSession(TransferDestinationDiscard(
                manifest: manifest, reason: .staleStaging, discardedAt: environment.now()))
        }
        func discardUncommitted(_ manifest: TransferStagedSessionManifest, leaseHeld: Bool = false) async {
            guard automaticActivation != nil else { try? await discard(manifest); return }
            var cleanupLease: HydrangeaExclusiveSessionLease?
            do {
                if !leaseHeld {
                    cleanupLease = try await claimAuthority?.acquireExclusiveSessionLease(
                        sessionID: id, reason: "resuscitation-discard")
                }
                // Session-derived paths may now belong to a transfer that landed locally.
                // A failed read is fail-closed too: the storage failure could be post-commit.
                if try await ownership.sessionOwnership(id: id)?.ownerDeviceID != localDeviceID {
                    try? await discard(manifest)
                }
            } catch { /* Keep files if a transfer holds the lane or ownership is unknown. */ }
            if let cleanupLease { await claimAuthority?.releaseExclusiveSessionLease(cleanupLease) }
        }

        // A crashed earlier attempt left files and no row; clear them the way a transfer does.
        // B6 slice 2: a standby lane staged at the worktree path is not such a leftover. Nor is
        // the live worktree of another session this host owns there (one lane per worktree: the
        // first of its sessions resuscitated here took it); the session joins it. Any other
        // session of this host using the path stops the resuscitation, and nothing is cleared.
        let provisional = TransferStagedWorktree(
            path: worktreeURL, branch: summary.branch, baseSHA: "")
        let stagedHere = await environment.stagedLane?(id).map {
            $0.standardizedFileURL.resolvingSymlinksInPath().path
                == worktreeURL.standardizedFileURL.resolvingSymlinksInPath().path
        } ?? false
        let use = await worktreeUse(candidate, worktreeURL)
        var joined: TransferStagedWorktree?
        if !stagedHere, FileManager.default.fileExists(atPath: worktreeURL.path) {
            switch use.holder {
            case .joinable(let live): joined = live
            case .occupied(let other): throw HydrangeaResuscitationError.worktreeInUse(other)
            case .nobody: break
            }
        }
        if stagedHere || joined != nil {
            try? FileManager.default.removeItem(at: transcriptDir)
        } else if FileManager.default.fileExists(atPath: worktreeURL.path)
            || FileManager.default.fileExists(atPath: transcriptDir.path)
        {
            // A staged lane, or a record of one, naming the path is from before: the lane service
            // gives the path up and forgets it, so nothing adopts into or removes what is
            // rebuilt here.
            if FileManager.default.fileExists(atPath: worktreeURL.path) {
                await environment.yieldStagedLane(worktreeURL)
            }
            try await discard(staged(provisional))
        }

        // B6: this host's standby lane first, with the native file placed from its verified copy.
        var lane: HydrangeaLaneRestore?
        var nativePlacement: URL?
        if let restoreFromLane = environment.restoreFromLane, joined == nil {
            nativePlacement = await nativeDestination(
                candidate, mirror: mirror, mirroredHeader: mirroredHeader, project: project,
                worktree: provisional, resuscitationID: resuscitationID)?.url
            lane = await restoreFromLane(HydrangeaLaneRestoreRequest(
                projectRoot: project.root, sessionID: id, worktree: worktreeURL,
                branch: summary.branch.isEmpty ? nil : summary.branch,
                ownerGeneration: candidate.ownership.generation,
                rollBackToCheckpoint: summary.backend != .claudeCode,
                nativePlacement: nativePlacement))
        }
        var lanePending = lane != nil
        /// Commits the lane adoption, or puts the lane back; once, and only when one is pending.
        func settleLane(committed: Bool) async {
            guard lanePending else { return }
            lanePending = false
            await environment.finishLanePromotion(id, committed)
        }
        /// A cleanup that leaves an in-place lane alone (B6 slice 2): once put back, the worktree
        /// is the staged lane again, so only what this attempt placed beside it goes: the
        /// transcript, and a native file it restored from shards (the lane's own copy went back
        /// with the lane). Fail-closed on ownership like the rest.
        func discardAttempt(_ manifest: TransferStagedSessionManifest, leaseHeld: Bool = false) async {
            // A joined worktree is another session's: like an in-place lane, it stays.
            guard lane?.inPlace == true || joined != nil else {
                await discardUncommitted(manifest, leaseHeld: leaseHeld)
                return
            }
            if automaticActivation != nil {
                do {
                    if try await ownership.sessionOwnership(id: id)?.ownerDeviceID == localDeviceID {
                        return
                    }
                } catch { return }
            }
            try? FileManager.default.removeItem(at: transcriptDir)
            for case let placed? in manifest.payloads.map(\.destinationURL)
            where placed.standardizedFileURL != lane?.nativeTranscript?.standardizedFileURL {
                try? FileManager.default.removeItem(at: placed)
            }
        }
        let chosen: TransferStagedWorktree
        if let lane {
            codeSources[id] = .lane
            chosen = TransferStagedWorktree(
                path: URL(fileURLWithPath: lane.restored.worktreePath, isDirectory: true),
                branch: lane.restored.branch,
                baseSHA: lane.restored.baseSHA ?? lane.restored.branchTipSHA)
        } else if let joined {
            // The worktree another session here runs in: nothing of it is restored.
            codeSources[id] = nil
            chosen = joined
        } else {
            if stagedHere { await environment.yieldStagedLane(worktreeURL) }
            chosen = try await restoreWorktree(
                project: project, projectUUID: projectUUID, sessionID: id,
                branch: summary.branch, at: worktreeURL)
        }
        // One lane per worktree: a session sharing its worktree with one that comes first (an
        // Orchestra worker) records no base, joined, promoted from its lane owner's lane or
        // rebuilt first alike, so it never owns the worktree here, as it did not on its owner:
        // deleting or archiving it leaves the worktree and branch to the one that does.
        let worktree = use.sharer
            ? TransferStagedWorktree(path: chosen.path, branch: chosen.branch, baseSHA: "")
            : chosen
        var native = NativeRestore()
        do {
            if automaticActivation != nil,
               let current = try await ownership.sessionOwnership(id: id),
               current != candidate.ownership {
                throw HydrangeaResuscitationError.ownershipChanged
            }
            try FileManager.default.createDirectory(
                at: transcriptDir, withIntermediateDirectories: true)
            // No removal by path here: the copy publishes by rename over the name, which replaces a leftover file.
            // Streamed into a stage renamed over the name, never copied through an entry planted
            // there; the rewrite below reads it back without following a link (a planted link or
            // FIFO fails the attempt, which is then discarded).
            try TransferTranscriptFile.copy(from: mirror.url, to: transcriptURL)

            if let placed = lane?.nativeTranscript, let placement = nativePlacement,
                placed.standardizedFileURL == placement.standardizedFileURL,
                let backendSessionID = mirroredHeader.backendSessionID
            {
                // The lane's copy, cut at its checkpoint and verified against its digest.
                native = NativeRestore(
                    backendSessionID: backendSessionID, path: placed.path,
                    payloads: [TransferStagedPayload(
                        descriptor: Self.claudeNativeDescriptor, destinationURL: placed,
                        disposition: .receive, verified: true)])
            } else {
                native = try await restoreNative(
                    candidate, mirror: mirror, mirroredHeader: mirroredHeader, project: project,
                    projectUUID: projectUUID, worktree: worktree, resuscitationID: resuscitationID)
            }
            try mirroredHeader.replacingDestination(
                worktree: worktree.path.path, nativeTranscriptPath: native.path,
                backendSessionID: native.backendSessionID
            ).rewriteFile(at: transcriptURL)

            // The restore can take minutes: the owner may have come back meanwhile.
            if automaticActivation == nil { try await requireOwnerGone(owner) }
        } catch {
            // Nothing is committed yet: leave no half-built session behind. An adopted lane goes
            // back to being a lane first, so the discard finds nothing of it.
            await settleLane(committed: false)
            await discardAttempt(staged(worktree, native))
            throw error
        }

        let activation = TransferDestinationActivation(
            manifest: staged(worktree, native),
            // Whatever turn the owner was in died with it; the session waits for the user.
            status: .awaitingInput, activatedAt: environment.now())
        if let automaticActivation {
            var lease: HydrangeaExclusiveSessionLease?
            do {
                lease = try await claimAuthority?.acquireExclusiveSessionLease(
                    sessionID: id, reason: "resuscitation-activation")
                try Task.checkCancellation()
                if ownerEvidence == .relayAbsence { try await requireOwnerGone(owner) }
                try await validate?()
                guard candidate.ownership.generation < UInt64.max else {
                    throw HydrangeaResuscitationError.ownershipChanged
                }
                let claim = SessionOwnership.claim(by: localDeviceID, over: candidate.ownership)
                guard try await automaticActivation.activateResuscitation(
                    activation, expectedOwner: candidate.ownership, claimingOwner: claim)
                else { throw HydrangeaResuscitationError.ownershipChanged }
            } catch {
                // A failed read leaves the lane alone (fail-closed, as the discard is): the lane
                // service commits it once it sees the session owned here, or drops it.
                do {
                    let current = try await ownership.sessionOwnership(id: id)
                    await settleLane(committed: current?.ownerDeviceID == localDeviceID)
                } catch {}
                await discardAttempt(staged(worktree, native), leaseHeld: lease != nil)
                if let lease { await claimAuthority?.releaseExclusiveSessionLease(lease) }
                throw error
            }
            if let lease { await claimAuthority?.releaseExclusiveSessionLease(lease) }
        } else {
            do {
                try await persistence.activateDestination(activation)
            } catch {
                await settleLane(committed: false)
                throw error
            }
        }
        await settleLane(committed: true)
        await delegate.activateTransferredSession(activation)
        await decideRedo(
            id, owner: owner, checkpoint: lane?.checkpoint, native: native.path,
            worktree: worktree.path)
        return activation
    }

    /// Who else uses `worktree` here, and whether the session shares it: the environment's
    /// answer, else the transfer delegate's, else nobody.
    private func worktreeUse(
        _ candidate: HydrangeaResuscitationCandidate, _ worktree: URL
    ) async -> HydrangeaResuscitationWorktreeUse {
        if let use = environment.worktreeUse { return await use(candidate, worktree) }
        guard let host = delegate as? any HydrangeaResuscitationJoinDelegate else {
            return HydrangeaResuscitationWorktreeUse()
        }
        return await host.resuscitationWorktreeUse(candidate, at: worktree)
    }

    /// B7: after the claim, re-run the interrupted step or ask the owner. Only a lane rolled back
    /// to a backend checkpoint has a step to re-run from; the decision is made after activation
    /// so the trace reads never delay the claim.
    private func decideRedo(
        _ id: SessionID, owner: String, checkpoint: AgentStepCheckpoint?, native: String?,
        worktree: URL
    ) async {
        redoDecisions[id] = nil
        guard let checkpoint, let host = delegate as? any HydrangeaResuscitationRedoDelegate
        else { return }
        let evaluator = await host.resuscitationRedoEvaluator() ?? HydrangeaRedoEvaluator(trace: nil)
        guard evaluator.policy.enabled else { return }
        let decision = await evaluator.decide(sessionID: id, checkpoint: checkpoint)
        redoDecisions[id] = decision
        await host.resuscitatedSessionRedo(HydrangeaResuscitationRedo(
            sessionID: id, ownerDeviceID: owner, decision: decision, checkpoint: checkpoint,
            nativeTranscriptPath: native, worktreePath: worktree.path))
    }

    private func requireOwnerGone(_ owner: String) async throws {
        let probe = await environment.confirmOwnerGone(owner)
        guard probe == .hostAbsent else {
            throw HydrangeaResuscitationError.ownerNotConfirmedGone(probe)
        }
    }

    private func restoreWorktree(
        project: TransferDestinationProject, projectUUID: UUID, sessionID: SessionID,
        branch: String, at worktreeURL: URL
    ) async throws -> TransferStagedWorktree {
        switch try await environment.restoreWorktree(
            project.root, projectUUID, sessionID, worktreeURL)
        {
        case .restored(let restored):
            codeSources[sessionID] = .shards
            return TransferStagedWorktree(
                path: URL(fileURLWithPath: restored.worktreePath, isDirectory: true),
                branch: restored.branch,
                baseSHA: restored.baseSHA ?? restored.branchTipSHA)
        case .needsDirectLink:
            throw HydrangeaResuscitationError.needsDirectLink
        case .nothingToRestore:
            // Decision 3: shards first; the pushed branch only when there are none.
            guard let fromRemote = try await environment.restoreFromRemote(
                project.root, branch, worktreeURL)
            else { throw HydrangeaResuscitationError.noCodeSource }
            codeSources[sessionID] = .remote
            return fromRemote
        }
    }

    private struct NativeRestore {
        var backendSessionID: String?
        var path: String?
        var payloads: [TransferStagedPayload] = []
    }

    private static let claudeNativeDescriptor = TransferBackendPayloadDescriptor(
        itemID: TransferBackendPayloadSource.claudeNativeTranscriptItemID,
        backendID: .claudeCode, payloadVersion: 1, metadata: Data(),
        restoresBackendSession: true, byteCount: 0, sha256: "", chunkCount: 0)

    /// Where the backend resumes from its native file once the session lives at `worktree`, as the
    /// transfer destination decides it; nil for a backend whose file is not carried (Codex
    /// rollouts are not located yet) or a session with no backend session.
    private func nativeDestination(
        _ candidate: HydrangeaResuscitationCandidate,
        mirror: (url: URL, heldSeq: UInt64),
        mirroredHeader: TransferTranscriptHeader,
        project: TransferDestinationProject,
        worktree: TransferStagedWorktree, resuscitationID: String
    ) async -> (url: URL, backendSessionID: String)? {
        guard candidate.summary.backend == .claudeCode,
              let backendSessionID = mirroredHeader.backendSessionID
        else { return nil }
        let descriptor = Self.claudeNativeDescriptor
        let decisions = await delegate.resolveTransferPayloadDestinations(
            TransferPayloadDestinationBatchRequest(
                transferID: resuscitationID, sourceDeviceID: candidate.ownerDeviceID,
                record: record(candidate, mirror, worktree, backendSessionID: backendSessionID),
                project: project, worktree: worktree.path, items: [descriptor]))
        guard let destination = decisions.decisions.first(where: {
                  $0.itemID == descriptor.itemID && $0.disposition == .receive
              })?.destinationURL
        else { return nil }
        return (destination, backendSessionID)
    }

    private func restoreNative(
        _ candidate: HydrangeaResuscitationCandidate,
        mirror: (url: URL, heldSeq: UInt64),
        mirroredHeader: TransferTranscriptHeader,
        project: TransferDestinationProject, projectUUID: UUID,
        worktree: TransferStagedWorktree, resuscitationID: String
    ) async throws -> NativeRestore {
        guard let (destination, backendSessionID) = await nativeDestination(
            candidate, mirror: mirror, mirroredHeader: mirroredHeader, project: project,
            worktree: worktree, resuscitationID: resuscitationID)
        else { return NativeRestore() }
        let descriptor = Self.claudeNativeDescriptor
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let restoredID = try await environment.restoreNativeTranscript(
            projectUUID, candidate.sessionID, destination)
        else { return NativeRestore() }
        // `claude --resume <id>` opens `<id>.jsonl`, so the file is named for the id the chain
        // actually restored, in case it differs from the one the mirrored header names.
        var placed = destination
        if restoredID != backendSessionID {
            guard SessionTransferImporter.isSafePathComponent(restoredID) else {
                try? FileManager.default.removeItem(at: destination)
                return NativeRestore()
            }
            placed = destination.deletingLastPathComponent()
                .appendingPathComponent("\(restoredID).jsonl")
            // One atomic rename over `placed` (incident S1, D11), never remove-then-move: a
            // different file already there is kept as `.<name>.pre-restore-<UTC>`.
            do {
                try DurableFileReplace.moveOver(
                    from: destination, to: placed, backup: DurableFileReplace.Backup())
            } catch is DurableFileReplace.PublishedWithError {
                // `placed` holds the restored bytes; only the directory entry's durability is
                // unproven, which a resume does not depend on.
            }
        }
        return NativeRestore(
            backendSessionID: restoredID, path: placed.path,
            payloads: [TransferStagedPayload(
                descriptor: descriptor, destinationURL: placed, disposition: .receive,
                verified: true)])
    }

    private func record(
        _ candidate: HydrangeaResuscitationCandidate, _ mirror: (url: URL, heldSeq: UInt64),
        _ worktree: TransferStagedWorktree, backendSessionID: String?
    ) -> SessionTransferRecord {
        let summary = candidate.summary
        return SessionTransferRecord(
            sessionID: candidate.sessionID, backend: summary.backend,
            backendSessionID: backendSessionID, title: summary.title,
            branch: worktree.branch, baseSHA: worktree.baseSHA,
            model: summary.model, effort: summary.effort, lastSeq: mirror.heldSeq,
            createdAt: summary.createdAt ?? candidate.observedAt,
            // The claim: activation lands one generation above the dead owner's (§4.3).
            ownerGeneration: candidate.ownership.generation)
    }
}
