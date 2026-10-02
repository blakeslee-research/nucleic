import Foundation
import HydrangeaProtocol

/// The synchronous projection consumed by AppStore's main-actor guards. Implementations must not
/// return until every guard can observe the supplied revision.
package protocol HydrangeaTransferClaimProjection: Sendable {
    func publishTransferClaims(_ snapshot: HydrangeaTransferClaimSnapshot) async
}

public struct HydrangeaTransferClaimSnapshot: Codable, Sendable, Equatable {
    public let sessionIDs: [SessionID]
    public let revision: UInt64

    private enum CodingKeys: String, CodingKey { case sessionIDs, revision }

    public init(sessionIDs: [SessionID], revision: UInt64) {
        self.sessionIDs = Array(Set(sessionIDs)).sorted { $0.rawValue < $1.rawValue }
        self.revision = revision
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            sessionIDs: try container.decode([SessionID].self, forKey: .sessionIDs),
            revision: try container.decode(UInt64.self, forKey: .revision))
    }
}

package struct HydrangeaDurabilityCaptureLease: Sendable, Equatable {
    package let id: UUID
    package let sessionIDs: [SessionID]

    fileprivate init(id: UUID, sessionIDs: [SessionID]) {
        self.id = id
        self.sessionIDs = sessionIDs
    }
}

package struct HydrangeaTransferClaimLease: Sendable, Equatable {
    package let id: UUID
    package let sessionID: SessionID
    package let transferID: String

    fileprivate init(id: UUID, sessionID: SessionID, transferID: String) {
        self.id = id
        self.sessionID = sessionID
        self.transferID = transferID
    }
}

/// An exclusive, non-transfer session lease. It shares the writer lane so durability captures
/// and session moves cannot enter while the holder mutates the session worktree.
package struct HydrangeaExclusiveSessionLease: Sendable, Equatable {
    fileprivate let transferLease: HydrangeaTransferClaimLease
}

/// FIFO writer-preferred arbitration between durability captures (readers) and session moves
/// (writers). A queued writer immediately closes admission to later readers for its session.
package actor HydrangeaTransferClaimAuthority {
    private struct ActiveWriter {
        let transferID: String
        var leaseID: UUID?
    }

    private typealias PendingContinuation = CheckedContinuation<(
        HydrangeaTransferClaimLease, HydrangeaTransferClaimSnapshot
    ), Error>

    private struct PendingWriter {
        let requestID: UUID
        let sessionID: SessionID
        let transferID: String
        let continuation: PendingContinuation
    }

    private var revision: UInt64 = 0
    private var readersBySession: [SessionID: Int] = [:]
    private var captureLeases: [UUID: Set<SessionID>] = [:]
    private var activeWriters: [SessionID: ActiveWriter] = [:]
    private var transferLeases: [UUID: SessionID] = [:]
    private var pendingWriters: [SessionID: [PendingWriter]] = [:]

    package init() {}

    /// Installs crash-durable claims without disturbing a live lease. Repeated launch/start calls
    /// are idempotent; recovery adopts a matching durable writer through `acquireTransfer`.
    package func bootstrap(from locks: [SessionTransferLock]) -> HydrangeaTransferClaimSnapshot {
        var changed = false
        for lock in locks where lock.state.isActive {
            guard activeWriters[lock.sessionID] == nil else { continue }
            activeWriters[lock.sessionID] = ActiveWriter(
                transferID: lock.transferID, leaseID: nil)
            changed = true
        }
        if changed { revision &+= 1 }
        return snapshot()
    }

    /// Grants only IDs for which no writer is active or queued. The returned token must be held
    /// through the final durability read and explicitly released on every exit path.
    package func acquireDurabilityCapture(
        sessionIDs: [SessionID]
    ) -> HydrangeaDurabilityCaptureLease {
        let requested = Array(Set(sessionIDs)).sorted { $0.rawValue < $1.rawValue }
        let granted = requested.filter {
            activeWriters[$0] == nil && (pendingWriters[$0]?.isEmpty ?? true)
        }
        let lease = HydrangeaDurabilityCaptureLease(id: UUID(), sessionIDs: granted)
        captureLeases[lease.id] = Set(granted)
        for sessionID in granted { readersBySession[sessionID, default: 0] += 1 }
        return lease
    }

    package func releaseDurabilityCapture(_ lease: HydrangeaDurabilityCaptureLease) {
        guard let held = captureLeases.removeValue(forKey: lease.id) else { return }
        for sessionID in held {
            let remaining = max(0, (readersBySession[sessionID] ?? 0) - 1)
            if remaining == 0 {
                readersBySession[sessionID] = nil
                grantNextWriterIfPossible(sessionID: sessionID)
            } else {
                readersBySession[sessionID] = remaining
            }
        }
    }

    package func acquireExclusiveSessionLease(
        sessionID: SessionID,
        reason: String
    ) async throws -> HydrangeaExclusiveSessionLease {
        guard !reason.isEmpty else { throw SessionTransferError.alreadyTransferring(sessionID) }
        let (lease, _) = try await acquireTransfer(
            sessionID: sessionID,
            transferID: "\(Self.exclusiveTransferIDPrefix)\(reason):\(UUID().uuidString)")
        return HydrangeaExclusiveSessionLease(transferLease: lease)
    }

    package func releaseExclusiveSessionLease(_ lease: HydrangeaExclusiveSessionLease) {
        _ = releaseTransfer(lease.transferLease)
    }

    package func acquireTransfer(
        sessionID: SessionID,
        transferID: String
    ) async throws -> (HydrangeaTransferClaimLease, HydrangeaTransferClaimSnapshot) {
        guard !transferID.isEmpty else {
            throw SessionTransferError.alreadyTransferring(sessionID)
        }
        if var durable = activeWriters[sessionID],
           durable.transferID == transferID, durable.leaseID == nil {
            let lease = HydrangeaTransferClaimLease(
                id: UUID(), sessionID: sessionID, transferID: transferID)
            durable.leaseID = lease.id
            activeWriters[sessionID] = durable
            transferLeases[lease.id] = sessionID
            return (lease, snapshot())
        }
        guard activeWriters[sessionID] == nil,
              pendingWriters[sessionID]?.isEmpty ?? true
        else { throw SessionTransferError.alreadyTransferring(sessionID) }

        if (readersBySession[sessionID] ?? 0) == 0 {
            return grantWriter(sessionID: sessionID, transferID: transferID)
        }

        let requestID = UUID()
        let result: (HydrangeaTransferClaimLease, HydrangeaTransferClaimSnapshot) =
            try await withTaskCancellationHandler {
                try await enqueueAndAwaitWriter(
                    requestID: requestID, sessionID: sessionID, transferID: transferID)
            } onCancel: {
                Task { await self.cancelPendingWriter(requestID) }
            }
        if Task.isCancelled {
            // The reader-release and cancellation tasks may actor-order either way. If release
            // granted first, return its unprojected writer here before surfacing cancellation.
            _ = releaseTransfer(result.0)
            throw CancellationError()
        }
        return result
    }

    package func releaseTransfer(
        _ lease: HydrangeaTransferClaimLease
    ) -> HydrangeaTransferClaimSnapshot {
        guard transferLeases.removeValue(forKey: lease.id) == lease.sessionID,
              let writer = activeWriters[lease.sessionID],
              writer.transferID == lease.transferID,
              writer.leaseID == lease.id
        else { return snapshot() }
        activeWriters[lease.sessionID] = nil
        revision &+= 1
        grantNextWriterIfPossible(sessionID: lease.sessionID)
        return snapshot()
    }

    /// The sessions being *moved*. An exclusive session lease (integration, rebuild) shares the
    /// writer lane but is not a move, so it is left out: the projection's guards treat a claimed
    /// session as gone from this Mac, and a chat that is merely being merged is not.
    package func snapshot() -> HydrangeaTransferClaimSnapshot {
        HydrangeaTransferClaimSnapshot(
            sessionIDs: activeWriters.filter {
                !$0.value.transferID.hasPrefix(Self.exclusiveTransferIDPrefix)
            }.map(\.key),
            revision: revision)
    }

    private static let exclusiveTransferIDPrefix = "exclusive:"

    /// Deterministic race-test/diagnostic seam: true only after writer preference has closed
    /// admission to later durability readers for this session.
    package func hasPendingTransfer(sessionID: SessionID) -> Bool {
        !(pendingWriters[sessionID]?.isEmpty ?? true)
    }

    /// Queues this request and suspends until `grantNextWriterIfPossible` or
    /// `cancelPendingWriter` resumes it. Kept out of `acquireTransfer`'s cancellation-handler
    /// closure: nesting the continuation there crashes the 2026-07-14 6.4 snapshot's IRGen
    /// ("Cannot dereference a null Type!") at -O with -enable-default-cmo.
    private func enqueueAndAwaitWriter(
        requestID: UUID,
        sessionID: SessionID,
        transferID: String
    ) async throws -> (HydrangeaTransferClaimLease, HydrangeaTransferClaimSnapshot) {
        try await withCheckedThrowingContinuation {
            (continuation: PendingContinuation) in
            guard !Task.isCancelled else {
                continuation.resume(throwing: CancellationError())
                return
            }
            pendingWriters[sessionID, default: []].append(PendingWriter(
                requestID: requestID,
                sessionID: sessionID,
                transferID: transferID,
                continuation: continuation))
        }
    }

    private func grantWriter(
        sessionID: SessionID,
        transferID: String
    ) -> (HydrangeaTransferClaimLease, HydrangeaTransferClaimSnapshot) {
        let lease = HydrangeaTransferClaimLease(
            id: UUID(), sessionID: sessionID, transferID: transferID)
        activeWriters[sessionID] = ActiveWriter(
            transferID: transferID, leaseID: lease.id)
        transferLeases[lease.id] = sessionID
        revision &+= 1
        return (lease, snapshot())
    }

    private func grantNextWriterIfPossible(sessionID: SessionID) {
        guard activeWriters[sessionID] == nil,
              (readersBySession[sessionID] ?? 0) == 0,
              var queue = pendingWriters[sessionID], !queue.isEmpty
        else { return }
        let next = queue.removeFirst()
        pendingWriters[sessionID] = queue.isEmpty ? nil : queue
        let result = grantWriter(sessionID: next.sessionID, transferID: next.transferID)
        next.continuation.resume(returning: result)
    }

    private func cancelPendingWriter(_ requestID: UUID) {
        for (sessionID, queue) in pendingWriters {
            guard let index = queue.firstIndex(where: { $0.requestID == requestID }) else {
                continue
            }
            var updated = queue
            let pending = updated.remove(at: index)
            pendingWriters[sessionID] = updated.isEmpty ? nil : updated
            pending.continuation.resume(throwing: CancellationError())
            return
        }
    }
}
