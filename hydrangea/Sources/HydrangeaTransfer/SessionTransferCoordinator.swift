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

/// The source-side transfer engine. App-owned state crosses this actor only as an acquired DTO
/// lease; persistence and git operations use DTO-only ports.
public actor SessionTransferCoordinator {
    public struct Config: Sendable {
        public var window: Int
        public init(window: Int = 4) { self.window = max(1, window) }
    }

    private let request: TransferRequest
    private let transferID: String
    private let payloadDelegate: (any HydrangeaTransferPayloadDelegate)?
    private let channel: any TransferChannel
    private let persistence: any HydrangeaTransferPersistence
    private let repository: any HydrangeaTransferRepository
    private let config: Config
    private var package: SessionHydrangeaCopy?
    private var lease: TransferSourceLease?
    private var tombstonedAt: Date?
    private var sourceWasFinalized = false

    private var pending: [TransferReply] = []
    private var waiter: CheckedContinuation<TransferReply?, Never>?
    private var streamClosed = false
    private var pumpStarted = false

    public init(
        request: TransferRequest, transferID: String = UUID().uuidString,
        payloadDelegate: (any HydrangeaTransferPayloadDelegate)?,
        channel: any TransferChannel, persistence: any HydrangeaTransferPersistence,
        repository: any HydrangeaTransferRepository, config: Config = Config()
    ) {
        self.request = request; self.transferID = transferID; self.payloadDelegate = payloadDelegate
        self.channel = channel; self.persistence = persistence; self.repository = repository
        self.config = config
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
            destinationDeviceID: request.destinationDeviceID, requestedAt: now))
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
            package = try SessionHydrangeaCopy.prepare(lease: acquired, repository: repository)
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
        for identity in package.streamOrder {
            switch identity {
            case .legacy(let kind) where accept.alreadyHaveItems.contains(kind): continue
            case .backendPayload(let itemID) where skipped.contains(itemID): continue
            default: break
            }
            let resume: Int
            switch identity {
            case .legacy(let kind): resume = accept.resumeFrom[kind] ?? 0
            case .backendPayload(let itemID): resume = backendResume[itemID] ?? 0
            }
            try await streamItem(identity, resumeFrom: resume)
        }

        try await persistence.updateTransferState(transferID: transferID, to: .awaitingReady, at: now)
        try await expectReady()

        try await persistence.tombstoneSource(TransferSourceTombstoneRequest(
            transferID: transferID, sessionID: request.sessionID,
            destinationDeviceID: request.destinationDeviceID, tombstonedAt: now))
        tombstonedAt = now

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

    private func streamItem(_ identity: TransferItemIdentity, resumeFrom: Int) async throws {
        guard let package, let item = package.item(identity),
              resumeFrom >= 0, resumeFrom <= item.chunkCount
        else { throw SessionTransferError.unexpectedReply }
        let handle = try FileHandle(forReadingFrom: item.url)
        defer { try? handle.close() }
        if resumeFrom > 0 { try handle.seek(toOffset: UInt64(resumeFrom * TransferChunk.maxDataBytes)) }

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
                try await expectAck(identity: identity, chunkIndex: unacked.removeFirst())
            }
        }
        while let first = unacked.first {
            unacked.removeFirst()
            try await expectAck(identity: identity, chunkIndex: first)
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
        if let waiter { self.waiter = nil; waiter.resume(returning: reply) }
        else { pending.append(reply) }
    }
    private func closeStream() {
        streamClosed = true
        if let waiter { self.waiter = nil; waiter.resume(returning: nil) }
    }
    private func nextReply() async -> TransferReply? {
        if !pending.isEmpty { return pending.removeFirst() }
        if streamClosed { return nil }
        return await withCheckedContinuation { waiter = $0 }
    }

    private func expectAccept() async throws -> TransferAccept {
        switch await nextReply() {
        case .accept(let value) where value.transferID == transferID: return value
        case .reject(let rejection): throw normalized(rejection)
        case .disconnected(let why): throw SessionTransferError.disconnected(why)
        case .none: throw SessionTransferError.disconnected("closed")
        default: throw SessionTransferError.unexpectedReply
        }
    }
    private func expectAck(identity: TransferItemIdentity, chunkIndex: Int) async throws {
        while true {
            switch await nextReply() {
            case .chunkAck(let ack)
                where ack.transferID == transferID && ack.kind == identity.kind
                    && ack.itemID == identity.itemID && ack.chunkIndex == chunkIndex:
                return
            case .chunkAck:
                continue
            case .reject(let rejection): throw normalized(rejection)
            case .disconnected(let why): throw SessionTransferError.disconnected(why)
            case .none: throw SessionTransferError.disconnected("closed")
            default: throw SessionTransferError.unexpectedReply
            }
        }
    }
    private func expectReady() async throws {
        switch await nextReply() {
        case .ready(let id) where id == transferID: return
        case .reject(let rejection): throw normalized(rejection)
        case .disconnected(let why): throw SessionTransferError.disconnected(why)
        case .none: throw SessionTransferError.disconnected("closed")
        default: throw SessionTransferError.unexpectedReply
        }
    }
    private func expectCommitted() async throws {
        switch await nextReply() {
        case .committed(let id) where id == transferID: return
        case .reject(let rejection): throw normalized(rejection)
        case .disconnected(let why): throw SessionTransferError.disconnected(why)
        case .none: throw SessionTransferError.disconnected("closed")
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
