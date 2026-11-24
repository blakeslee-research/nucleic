import Foundation
import HydrangeaProtocol

public enum SessionTransferError: Error, Sendable, Equatable {
    case unavailable(String)
    case rejected(TransferRejectReason, message: String)
    case disconnected(String)
    case unexpectedReply
    case alreadyTransferring(SessionID)
    case committedButUnconfirmed
}

/// The source-side hook that attaches a step checkpoint to an outbound offer (platform plan B2).
/// The engine calls it once per move, after the source lease is acquired and before the offer is
/// built, so a host that paused the agent at a step boundary (`pauseAtNextStep`) can hand the
/// destination the point to continue from. Nil, or a nil answer, sends a quiescent offer.
public typealias TransferSourceStepCheckpointProvider =
    @Sendable (TransferSourceLease) async -> AgentStepCheckpoint?

/// The step-handoff form of the same hook (B2): it pauses the agent with the session already held
/// by the lease and answers the checkpoint plus any backend files that position needs (a Codex
/// rollout cut to `byteLength`). Nil sends a quiescent offer: the turn ended before reaching a
/// boundary. Throwing ends the move before the offer and restores the session, so a session whose
/// turn is still running is never offered.
public typealias TransferSourceStepHandoffProvider =
    @Sendable (TransferSourceLease) async throws -> TransferStepHandoff?

/// Source-side hook for the session's trace (C3 N6): asked once the lease is held and any step
/// handoff has paused the agent, it seals the open trace segment and returns the chain's head, which
/// rides on the offer. It never throws and answers nil when it cannot (no trace, or past its own
/// bound), so a move never waits on the trace: the destination then starts a new chain.
public typealias TransferSourceTraceHandoffProvider =
    @Sendable (TransferSourceLease) async -> HydrangeaHead?

/// The source-side transfer engine. App-owned state crosses this actor only as an acquired DTO
/// lease; persistence and git operations use DTO-only ports.
public actor SessionTransferCoordinator {
    public struct Config: Sendable {
        public var window: Int
        /// The longest the source waits for any single reply — the accept, a chunk ack, the
        /// commit confirmation. The session is detached from the source for the whole transfer,
        /// so a destination that stops answering must end the move rather than hide the session
        /// indefinitely. Before the tombstone a timeout restores the session; after it, the move
        /// is committed-but-unconfirmed and recovery finishes it.
        public var replyTimeout: Duration
        /// The wait for the reply to the final chunk and for `ready`, which the destination sends
        /// only after staging the whole session (a git fetch and worktree add), so it is longer.
        public var stagingTimeout: Duration
        public init(
            window: Int = 4,
            replyTimeout: Duration = .seconds(120),
            stagingTimeout: Duration = .seconds(600)
        ) {
            self.window = max(1, window)
            self.replyTimeout = replyTimeout
            self.stagingTimeout = stagingTimeout
        }
    }

    /// What one wait on the reply stream produced.
    private enum ReplyWait: Sendable {
        case reply(TransferReply)
        case closed
        case timedOut
    }

    private let request: TransferRequest
    private let transferID: String
    private let payloadDelegate: (any HydrangeaTransferPayloadDelegate)?
    private let channel: any TransferChannel
    private let persistence: any HydrangeaTransferPersistence
    private let repository: any HydrangeaTransferRepository
    private let config: Config
    /// Runs once, the moment the source tombstones its copy — its last change to the project. What
    /// is left (the commit, its confirmation, discarding the source worktree) only waits on the
    /// other Mac, so the engine stops holding the project's transfer lane here.
    private let onTombstoned: (@Sendable () async -> Void)?
    private let stepHandoff: TransferSourceStepHandoffProvider?
    private let traceHandoff: TransferSourceTraceHandoffProvider?
    private var package: SessionHydrangeaCopy?
    private var lease: TransferSourceLease?
    private var tombstonedAt: Date?
    private var sourceWasFinalized = false
    private var offerSent = false

    private var pending: [TransferReply] = []
    private var waiter: CheckedContinuation<ReplyWait, Never>?
    private var waiterGeneration: UInt64 = 0
    private var streamClosed = false
    private var pumpStarted = false

    public init(
        request: TransferRequest, transferID: String = UUID().uuidString,
        payloadDelegate: (any HydrangeaTransferPayloadDelegate)?,
        channel: any TransferChannel, persistence: any HydrangeaTransferPersistence,
        repository: any HydrangeaTransferRepository, config: Config = Config(),
        onTombstoned: (@Sendable () async -> Void)? = nil,
        stepCheckpoint: TransferSourceStepCheckpointProvider? = nil,
        stepHandoff: TransferSourceStepHandoffProvider? = nil,
        traceHandoff: TransferSourceTraceHandoffProvider? = nil
    ) {
        self.request = request; self.transferID = transferID; self.payloadDelegate = payloadDelegate
        self.channel = channel; self.persistence = persistence; self.repository = repository
        self.config = config; self.onTombstoned = onTombstoned
        self.stepHandoff = Self.handoffProvider(stepHandoff, stepCheckpoint)
        self.traceHandoff = traceHandoff
    }

    /// One hook from either form: the step-handoff provider wins, and a checkpoint-only provider
    /// is a handoff with no extra payloads.
    static func handoffProvider(
        _ stepHandoff: TransferSourceStepHandoffProvider?,
        _ stepCheckpoint: TransferSourceStepCheckpointProvider?
    ) -> TransferSourceStepHandoffProvider? {
        if let stepHandoff { return stepHandoff }
        guard let stepCheckpoint else { return nil }
        return { lease in (await stepCheckpoint(lease)).map { TransferStepHandoff(checkpoint: $0) } }
    }

    @discardableResult
    public func run(now: Date = Date()) async throws -> TransferResult {
        startPump()
        guard let payloadDelegate else {
            throw SessionTransferError.unavailable("Session transfer is unavailable on this device.")
        }
        let lock = SessionTransferLock(
            transferID: transferID, sessionID: request.sessionID, direction: .outbound,
            peerDeviceID: request.destinationDeviceID, state: .offering,
            createdAt: now, updatedAt: now)
        do {
            try await persistence.beginTransfer(lock)
        } catch is SessionTransferConflict {
            throw SessionTransferError.alreadyTransferring(request.sessionID)
        }

        let acquisition = await payloadDelegate.acquireTransferSourceLease(TransferSourceLeaseRequest(
            transferID: transferID, sessionID: request.sessionID,
            destinationDeviceID: request.destinationDeviceID, requestedAt: now,
            // Without a hook nothing would pause the turn, so the host must not lift its
            // quiescence check (B2): a running turn is never offered.
            stepHandoff: request.stepHandoff && stepHandoff != nil))
        guard acquisition.eligibility == .eligible, let acquired = acquisition.lease,
              acquired.transferID == transferID, acquired.record.sessionID == request.sessionID
        else {
            if let invalidLease = acquisition.lease {
                await payloadDelegate.releaseTransferSourceLease(TransferSourceLeaseRelease(
                    leaseID: invalidLease.leaseID, transferID: transferID,
                    sessionID: request.sessionID,
                    outcome: .restore(TransferSourceRestore(
                        failureCode: "invalidLease",
                        message: "The transfer source returned a mismatched lease."))))
            }
            try? await persistence.clearTransfer(transferID: transferID)
            if acquisition.eligibility == .unavailable {
                throw SessionTransferError.unavailable(
                    acquisition.message ?? "Session transfer is unavailable on this device.")
            }
            let reason = acquisition.rejectionReason ?? .internalError
            throw SessionTransferError.rejected(reason, message: acquisition.message ?? reason.message)
        }
        lease = acquired

        do {
            // The request's evacuation context rides on the offer as is; the step checkpoint is
            // asked for only now, with the session already held by the lease. A step handoff
            // pauses the agent here (B2), so the copy below reads the transcripts and the branch
            // the pause left behind, and a hook that throws restores the session unmoved.
            let handoff = try await stepHandoff?(acquired)
            // The trace is sealed after the pause, so its head covers everything the move carries.
            let traceHead = await traceHandoff?(acquired)
            package = try SessionHydrangeaCopy.prepare(
                lease: acquired, repository: repository, evacuation: request.evacuation,
                stepCheckpoint: handoff?.checkpoint,
                extraPayloads: handoff?.extraPayloads ?? [], traceHead: traceHead)
            let completion = try await drive(now: now)
            await payloadDelegate.releaseTransferSourceLease(TransferSourceLeaseRelease(
                leaseID: acquired.leaseID, transferID: transferID, sessionID: request.sessionID,
                outcome: .finalize(TransferSourceFinalize(
                    destinationDeviceID: request.destinationDeviceID,
                    tombstonedAt: completion.tombstonedAt, confirmedAt: now))))
            sourceWasFinalized = true
            try await repository.discardWorktree(sourceDiscardRequest(acquired))
            try await persistence.clearTransfer(transferID: transferID)
            package?.cleanup()
            return .committed(completion)
        } catch {
            if let committedAt = tombstonedAt {
                if !sourceWasFinalized {
                    await payloadDelegate.releaseTransferSourceLease(TransferSourceLeaseRelease(
                        leaseID: acquired.leaseID, transferID: transferID, sessionID: request.sessionID,
                        outcome: .committedButUnconfirmed(TransferSourceCommittedButUnconfirmed(
                            destinationDeviceID: request.destinationDeviceID,
                            tombstonedAt: committedAt, lastFailure: String(describing: error)))))
                }
                throw SessionTransferError.committedButUnconfirmed
            }
            // The destination may be staging this transfer, or still admitting the offer; either
            // way it holds locks for it. Tell it the move is off so it discards and releases them
            // instead of waiting for a relaunch to find the stale row. Harmless after a reject.
            if offerSent { await channel.send(.transferCancel(transferID)) }
            await payloadDelegate.releaseTransferSourceLease(TransferSourceLeaseRelease(
                leaseID: acquired.leaseID, transferID: transferID, sessionID: request.sessionID,
                outcome: .restore(TransferSourceRestore(
                    failureCode: Self.failureCode(error), message: Self.failureMessage(error)))))
            try? await persistence.clearTransfer(transferID: transferID)
            package?.cleanup()
            throw error
        }
    }

    private func drive(now: Date) async throws -> TransferCompletion {
        guard let package else { throw SessionTransferError.unexpectedReply }
        offerSent = true
        await channel.send(.transferOffer(package.offer))
        let accept = try await expectAccept()

        _ = try await package.buildBundle(haveSHAs: accept.haveSHAs)
        try await persistence.updateTransferState(transferID: transferID, to: .streaming, at: now)
        let skipped = Set(accept.skippedBackendPayloadItemIDs)
        var backendResume: [String: Int] = [:]
        for cursor in accept.backendPayloadResume {
            guard backendResume[cursor.itemID] == nil else {
                throw SessionTransferError.unexpectedReply
            }
            backendResume[cursor.itemID] = cursor.nextChunkIndex
        }
        let streamed = package.streamOrder.filter { identity in
            switch identity {
            case .legacy(let kind): !accept.alreadyHaveItems.contains(kind)
            case .backendPayload(let itemID): !skipped.contains(itemID)
            }
        }
        for identity in streamed {
            let resume: Int
            switch identity {
            case .legacy(let kind): resume = accept.resumeFrom[kind] ?? 0
            case .backendPayload(let itemID): resume = backendResume[itemID] ?? 0
            }
            try await streamItem(
                identity, resumeFrom: resume, isFinalItem: identity == streamed.last)
        }

        try await persistence.updateTransferState(transferID: transferID, to: .awaitingReady, at: now)
        try await expectReady()

        try await persistence.tombstoneSource(TransferSourceTombstoneRequest(
            transferID: transferID, sessionID: request.sessionID,
            destinationDeviceID: request.destinationDeviceID, tombstonedAt: now))
        tombstonedAt = now
        await onTombstoned?()

        await channel.send(.transferCommit(transferID))
        try await expectCommitted()
        return TransferCompletion(
            transferID: transferID, sessionID: request.sessionID,
            destinationDeviceID: request.destinationDeviceID, tombstonedAt: now)
    }

    public func cancel() async {
        await channel.send(.transferCancel(transferID))
        if let lease, let payloadDelegate {
            await payloadDelegate.releaseTransferSourceLease(TransferSourceLeaseRelease(
                leaseID: lease.leaseID, transferID: transferID, sessionID: request.sessionID,
                outcome: .restore(TransferSourceRestore(
                    failureCode: "cancelled", message: "The transfer was cancelled."))))
        }
        try? await persistence.clearTransfer(transferID: transferID)
        package?.cleanup()
    }

    public static func recoverTombstoned(
        lock: SessionTransferLock, sourceWorktree: TransferDiscardWorktreeRequest?,
        channel: any TransferChannel, persistence: any HydrangeaTransferPersistence,
        repository: any HydrangeaTransferRepository, now: Date = Date(),
        beforeCleanup: (@Sendable () async -> Void)? = nil,
        timeout: Duration = .seconds(20)
    ) async -> Bool {
        await channel.send(.transferCommit(lock.transferID))
        let confirmed = await withTaskGroup(of: Bool.self) { group -> Bool in
            group.addTask {
                for await reply in channel.replies() {
                    switch reply {
                    case .committed(let id) where id == lock.transferID: return true
                    case .reject, .disconnected: return false
                    default: continue
                    }
                }
                return false
            }
            group.addTask { try? await Task.sleep(for: timeout); return false }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
        guard confirmed else { return false }
        await beforeCleanup?()
        if let sourceWorktree {
            do {
                try await repository.discardWorktree(sourceWorktree)
            } catch {
                // Keep the tombstoned row/writer so idempotent recovery can retry cleanup.
                return false
            }
        }
        do {
            try await persistence.clearTransfer(transferID: lock.transferID)
        } catch {
            // The row must remain active/tombstoned until cleanup is durable; otherwise relaunch
            // bootstrap would omit it and allow durability to race the unfinished source cleanup.
            return false
        }
        return true
    }

    private func sourceDiscardRequest(_ lease: TransferSourceLease) -> TransferDiscardWorktreeRequest {
        TransferDiscardWorktreeRequest(
            transferID: transferID, sessionID: request.sessionID,
            projectRoot: lease.worktree.projectRoot,
            worktree: TransferStagedWorktree(
                path: lease.worktree.worktree, branch: lease.worktree.branch,
                baseSHA: lease.worktree.baseSHA))
    }

    private func streamItem(
        _ identity: TransferItemIdentity, resumeFrom: Int, isFinalItem: Bool
    ) async throws {
        guard let package, let item = package.item(identity),
              resumeFrom >= 0, resumeFrom <= item.chunkCount
        else { throw SessionTransferError.unexpectedReply }
        let handle = try TransferTranscriptFile.openForReading(item.url)
        defer { try? handle.close() }
        if resumeFrom > 0 { try handle.seek(toOffset: UInt64(resumeFrom * TransferChunk.maxDataBytes)) }

        // The destination acks the transfer's very last chunk only after staging the session.
        func timeout(forAckOf chunkIndex: Int) -> Duration {
            isFinalItem && chunkIndex == item.chunkCount - 1
                ? config.stagingTimeout : config.replyTimeout
        }
        var unacked: [Int] = []
        var index = resumeFrom
        while index < item.chunkCount {
            let data = (try handle.read(upToCount: TransferChunk.maxDataBytes)) ?? Data()
            await channel.send(.transferChunk(TransferChunk(
                transferID: transferID, kind: identity.kind, chunkIndex: index,
                chunkCount: item.chunkCount, sha256: item.sha256, data: data,
                itemID: identity.itemID)))
            unacked.append(index)
            index += 1
            while unacked.count >= config.window {
                let acked = unacked.removeFirst()
                try await expectAck(
                    identity: identity, chunkIndex: acked, within: timeout(forAckOf: acked))
            }
        }
        while let first = unacked.first {
            unacked.removeFirst()
            try await expectAck(
                identity: identity, chunkIndex: first, within: timeout(forAckOf: first))
        }
    }

    private func startPump() {
        guard !pumpStarted else { return }
        pumpStarted = true
        let stream = channel.replies()
        Task { [weak self] in
            for await reply in stream { await self?.enqueue(reply) }
            await self?.closeStream()
        }
    }
    private func enqueue(_ reply: TransferReply) {
        if let waiter { self.waiter = nil; waiter.resume(returning: .reply(reply)) }
        else { pending.append(reply) }
    }
    private func closeStream() {
        streamClosed = true
        if let waiter { self.waiter = nil; waiter.resume(returning: .closed) }
    }
    /// Resumes the waiter armed as `generation` with a timeout, unless a reply or the stream's
    /// end already resumed it (a later wait carries a later generation).
    private func expireWaiter(_ generation: UInt64) {
        guard generation == waiterGeneration, let waiter else { return }
        self.waiter = nil
        waiter.resume(returning: .timedOut)
    }
    private func nextReply(within timeout: Duration) async -> ReplyWait {
        if !pending.isEmpty { return .reply(pending.removeFirst()) }
        if streamClosed { return .closed }
        waiterGeneration &+= 1
        let generation = waiterGeneration
        let timer = Task { [weak self] in
            guard (try? await Task.sleep(for: timeout)) != nil else { return }
            await self?.expireWaiter(generation)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { waiter = $0 }
    }

    private static let unresponsiveMessage = "the other Mac stopped responding"

    private func expectAccept() async throws -> TransferAccept {
        switch await nextReply(within: config.replyTimeout) {
        case .reply(.accept(let value)) where value.transferID == transferID: return value
        case .reply(.reject(let rejection)): throw normalized(rejection)
        case .reply(.disconnected(let why)): throw SessionTransferError.disconnected(why)
        case .closed: throw SessionTransferError.disconnected("closed")
        case .timedOut: throw SessionTransferError.disconnected(Self.unresponsiveMessage)
        default: throw SessionTransferError.unexpectedReply
        }
    }
    private func expectAck(
        identity: TransferItemIdentity, chunkIndex: Int, within timeout: Duration
    ) async throws {
        while true {
            switch await nextReply(within: timeout) {
            case .reply(.chunkAck(let ack))
                where ack.transferID == transferID && ack.kind == identity.kind
                    && ack.itemID == identity.itemID && ack.chunkIndex == chunkIndex:
                return
            case .reply(.chunkAck):
                continue
            case .reply(.reject(let rejection)): throw normalized(rejection)
            case .reply(.disconnected(let why)): throw SessionTransferError.disconnected(why)
            case .closed: throw SessionTransferError.disconnected("closed")
            case .timedOut: throw SessionTransferError.disconnected(Self.unresponsiveMessage)
            default: throw SessionTransferError.unexpectedReply
            }
        }
    }
    private func expectReady() async throws {
        switch await nextReply(within: config.stagingTimeout) {
        case .reply(.ready(let id)) where id == transferID: return
        case .reply(.reject(let rejection)): throw normalized(rejection)
        case .reply(.disconnected(let why)): throw SessionTransferError.disconnected(why)
        case .closed: throw SessionTransferError.disconnected("closed")
        case .timedOut: throw SessionTransferError.disconnected(Self.unresponsiveMessage)
        default: throw SessionTransferError.unexpectedReply
        }
    }
    private func expectCommitted() async throws {
        switch await nextReply(within: config.replyTimeout) {
        case .reply(.committed(let id)) where id == transferID: return
        case .reply(.reject(let rejection)): throw normalized(rejection)
        case .reply(.disconnected(let why)): throw SessionTransferError.disconnected(why)
        case .closed: throw SessionTransferError.disconnected("closed")
        case .timedOut: throw SessionTransferError.disconnected(Self.unresponsiveMessage)
        default: throw SessionTransferError.unexpectedReply
        }
    }

    private func normalized(_ rejection: TransferReject) -> SessionTransferError {
        let message = rejection.reason == .unsupportedFormat
            ? TransferRejectReason.unsupportedFormatSourceMessage : rejection.message
        return .rejected(rejection.reason, message: message)
    }
    private static func failureCode(_ error: Error) -> String {
        switch error {
        case SessionTransferError.rejected(let reason, _): reason.rawValue
        case SessionTransferError.disconnected: "disconnected"
        case SessionTransferError.unavailable: "unavailable"
        default: "internalError"
        }
    }
    private static func failureMessage(_ error: Error) -> String {
        switch error {
        case SessionTransferError.rejected(_, let message): message
        case SessionTransferError.disconnected(let message), SessionTransferError.unavailable(let message): message
        default: String(describing: error)
        }
    }
}
