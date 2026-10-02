import Foundation

// os.Logger on Darwin; the stderr shim elsewhere (see `lockLog`).
#if canImport(os)
import os
#endif

package struct HydrangeaProjectReaderLease: Sendable, Equatable {
    package let id: UUID
    /// Canonically sorted; a nonblocking batch contains only the projects actually granted.
    package let projectUUIDs: [UUID]

    fileprivate init(id: UUID, projectUUIDs: [UUID]) {
        self.id = id
        self.projectUUIDs = projectUUIDs
    }
}

/// Which kind of project mutation a writer is. Every lane excludes project readers (periodic
/// capture, the dispatch barrier), and writers in the same lane exclude each other, but the lanes
/// are independent of one another.
///
/// The split exists because a session transfer spends almost all of its life waiting on the other
/// Mac — the offer, every chunk ack, the destination's staging — while the project's checkout is
/// untouched. When one exclusive writer covered both, a move that never got an answer parked every
/// autoship merge in the project behind it for as long as the move lived. An integration and a
/// transfer never mutate the same thing: a merge moves the project's branches and main checkout,
/// a move takes one session's worktree, and the session they could share is arbitrated by the
/// session claim (`HydrangeaTransferClaimAuthority`), which the integrate path takes too.
package enum HydrangeaProjectWriterLane: String, Sendable, Hashable, CaseIterable {
    /// Integration and every other mutation of the project's own checkout and branches.
    case integration
    /// Session transfer: outbound moves, inbound imports and transfer recovery.
    case sessionTransfer
}

package struct HydrangeaProjectWriterLease: Sendable, Equatable {
    package let id: UUID
    package let projectUUID: UUID
    package let reason: String
    package let lane: HydrangeaProjectWriterLane

    fileprivate init(id: UUID, projectUUID: UUID, reason: String, lane: HydrangeaProjectWriterLane) {
        self.id = id
        self.projectUUID = projectUUID
        self.reason = reason
        self.lane = lane
    }
}

/// What a writer in one lane is waiting behind right now, for diagnostics and the waiting
/// writer's own status line. Empty `activeWriterReasons` and zero `activeReaders` with
/// `queuedAhead` zero means it is about to be granted.
package struct HydrangeaProjectWriterBlockers: Sendable, Equatable {
    /// Periodic captures or dispatch barriers holding the project.
    package let activeReaders: Int
    /// The reason of the writer holding this lane, if any.
    package let activeWriterReasons: [String]
    /// Writers queued in this lane ahead of a new request, oldest first.
    package let queuedAhead: [String]

    package var isEmpty: Bool {
        activeReaders == 0 && activeWriterReasons.isEmpty && queuedAhead.isEmpty
    }
}

/// FIFO writer-preferred arbitration between project readers — periodic durability capture and the
/// dispatch barrier — and project writers: integration, session transfer, and destination
/// materialization. A queued writer immediately closes admission to later readers for its project.
/// Writers are arbitrated per `HydrangeaProjectWriterLane`.
///
/// This is the outer lock of the global project-then-session order. Every path that needs both
/// takes its lease here before `HydrangeaTransferClaimAuthority` and releases in reverse; nothing
/// may acquire a project lease while already holding a session lease.
package actor HydrangeaProjectMutationFence {
    private struct LaneKey: Hashable {
        let projectUUID: UUID
        let lane: HydrangeaProjectWriterLane
    }

    private struct ActiveWriter {
        let leaseID: UUID
        let reason: String
    }

    private typealias PendingReaderContinuation =
        CheckedContinuation<HydrangeaProjectReaderLease, Error>
    private typealias PendingWriterContinuation =
        CheckedContinuation<HydrangeaProjectWriterLease, Error>

    private struct PendingReader {
        let requestID: UUID
        let projectUUID: UUID
        let continuation: PendingReaderContinuation
    }

    private struct PendingWriter {
        let requestID: UUID
        let key: LaneKey
        let reason: String
        let continuation: PendingWriterContinuation
    }

    private var readersByProject: [UUID: Int] = [:]
    private var readerLeases: [UUID: [UUID]] = [:]
    private var activeWriters: [LaneKey: ActiveWriter] = [:]
    private var writerLeases: [UUID: LaneKey] = [:]
    private var pendingReaders: [UUID: [PendingReader]] = [:]
    private var pendingWriters: [LaneKey: [PendingWriter]] = [:]

    package init() {}

    /// Nonblocking periodic-capture admission. The result may contain zero or only a subset of
    /// the requested projects; it never waits behind an active or queued writer.
    package func tryAcquireReaders(
        projectUUIDs: [UUID]
    ) -> HydrangeaProjectReaderLease {
        let requested = Array(Set(projectUUIDs)).sorted { $0.uuidString < $1.uuidString }
        let granted = requested.filter { !hasActiveWriter($0) && !hasPendingWriter(projectUUID: $0) }
        return grantReaders(granted)
    }

    /// Waiting reader used by the dispatch barrier. Cancellation removes a queued request; if
    /// cancellation races a grant, the granted lease is released before cancellation is thrown.
    package func acquireReader(
        projectUUID: UUID
    ) async throws -> HydrangeaProjectReaderLease {
        // One answer for a cancelled caller on both paths: an uncontended project must not hand
        // a lease to a task that is already going away, because the caller that throws instead
        // of returning has no lease to release and the fence would keep the project closed.
        try Task.checkCancellation()
        if !hasActiveWriter(projectUUID), !hasPendingWriter(projectUUID: projectUUID) {
            return grantReaders([projectUUID])
        }

        let requestID = UUID()
        let lease: HydrangeaProjectReaderLease = try await withTaskCancellationHandler {
            try await enqueueAndAwaitReader(requestID: requestID, projectUUID: projectUUID)
        } onCancel: {
            Task { await self.cancelPendingReader(requestID) }
        }
        if Task.isCancelled {
            // The writer-release and cancellation tasks may actor-order either way. If release
            // granted first, return that lease here before surfacing cancellation.
            releaseReader(lease)
            throw CancellationError()
        }
        return lease
    }

    package func releaseReader(_ lease: HydrangeaProjectReaderLease) {
        guard let held = readerLeases.removeValue(forKey: lease.id) else { return }
        for projectUUID in held {
            let remaining = max(0, (readersByProject[projectUUID] ?? 0) - 1)
            if remaining == 0 {
                readersByProject[projectUUID] = nil
                grantNextWaitersIfPossible(projectUUID: projectUUID)
            } else {
                readersByProject[projectUUID] = remaining
            }
        }
    }

    /// FIFO, writer-preferred exclusive project mutation lease within `lane`.
    package func acquireWriter(
        projectUUID: UUID, reason: String,
        lane: HydrangeaProjectWriterLane = .integration
    ) async throws -> HydrangeaProjectWriterLease {
        // A lease with no reason cannot be attributed in a diagnostic or a deadlock report, so an
        // empty one is a programmer error rather than a runtime condition to recover from.
        precondition(!reason.isEmpty, "HydrangeaProjectMutationFence writer requires a reason")
        // Same rule as the reader: a cancelled caller never wins an uncontended fast path, or an
        // abandoned exclusive lease would shut the project's readers out for good.
        try Task.checkCancellation()
        let key = LaneKey(projectUUID: projectUUID, lane: lane)
        let blockers = writerBlockers(projectUUID: projectUUID, lane: lane)
        if blockers.isEmpty {
            return grantWriter(key: key, reason: reason)
        }
        // Only the slow path logs: a writer that waits is the one a stall report has to explain.
        lockLog.notice("LOCKTRACE project-fence writer waiting project=\(projectUUID.uuidString, privacy: .public) lane=\(lane.rawValue, privacy: .public) reason=\(reason, privacy: .public) readers=\(blockers.activeReaders, privacy: .public) holder=\(blockers.activeWriterReasons.joined(separator: ","), privacy: .public) queued=\(blockers.queuedAhead.joined(separator: ","), privacy: .public)")

        let requestID = UUID()
        let lease: HydrangeaProjectWriterLease = try await withTaskCancellationHandler {
            try await enqueueAndAwaitWriter(requestID: requestID, key: key, reason: reason)
        } onCancel: {
            Task { await self.cancelPendingWriter(requestID) }
        }
        if Task.isCancelled {
            releaseWriter(lease)
            throw CancellationError()
        }
        lockLog.notice("LOCKTRACE project-fence writer granted project=\(projectUUID.uuidString, privacy: .public) lane=\(lane.rawValue, privacy: .public) reason=\(reason, privacy: .public)")
        return lease
    }

    package func releaseWriter(_ lease: HydrangeaProjectWriterLease) {
        guard let key = writerLeases[lease.id], key.projectUUID == lease.projectUUID,
              let writer = activeWriters[key],
              writer.leaseID == lease.id
        else { return }
        writerLeases[lease.id] = nil
        activeWriters[key] = nil
        grantNextWaitersIfPossible(projectUUID: lease.projectUUID)
    }

    /// Deterministic race-test seam: true as soon as writer preference has closed later readers.
    package func hasPendingWriter(projectUUID: UUID) -> Bool {
        HydrangeaProjectWriterLane.allCases.contains {
            !(pendingWriters[LaneKey(projectUUID: projectUUID, lane: $0)]?.isEmpty ?? true)
        }
    }

    /// What a writer requesting `lane` now would wait behind — the diagnostics a stalled merge
    /// reports instead of an unexplained "Shipping…".
    package func writerBlockers(
        projectUUID: UUID, lane: HydrangeaProjectWriterLane
    ) -> HydrangeaProjectWriterBlockers {
        let key = LaneKey(projectUUID: projectUUID, lane: lane)
        return HydrangeaProjectWriterBlockers(
            activeReaders: readersByProject[projectUUID] ?? 0,
            activeWriterReasons: activeWriters[key].map { [$0.reason] } ?? [],
            queuedAhead: pendingWriters[key]?.map(\.reason) ?? [])
    }

    private func hasActiveWriter(_ projectUUID: UUID) -> Bool {
        HydrangeaProjectWriterLane.allCases.contains {
            activeWriters[LaneKey(projectUUID: projectUUID, lane: $0)] != nil
        }
    }

    /// Queues this request and suspends until a grant or cancellation resumes it. Kept out of
    /// `acquireReader`'s cancellation-handler closure: nesting the continuation there crashes the
    /// 2026-07-14 6.4 snapshot's IRGen ("Cannot dereference a null Type!") at -O with
    /// -enable-default-cmo.
    private func enqueueAndAwaitReader(
        requestID: UUID,
        projectUUID: UUID
    ) async throws -> HydrangeaProjectReaderLease {
        try await withCheckedThrowingContinuation {
            (continuation: PendingReaderContinuation) in
            guard !Task.isCancelled else {
                continuation.resume(throwing: CancellationError())
                return
            }
            pendingReaders[projectUUID, default: []].append(PendingReader(
                requestID: requestID,
                projectUUID: projectUUID,
                continuation: continuation))
        }
    }

    /// The writer twin of `enqueueAndAwaitReader`, extracted for the same IRGen reason.
    private func enqueueAndAwaitWriter(
        requestID: UUID,
        key: LaneKey,
        reason: String
    ) async throws -> HydrangeaProjectWriterLease {
        try await withCheckedThrowingContinuation {
            (continuation: PendingWriterContinuation) in
            guard !Task.isCancelled else {
                continuation.resume(throwing: CancellationError())
                return
            }
            pendingWriters[key, default: []].append(PendingWriter(
                requestID: requestID,
                key: key,
                reason: reason,
                continuation: continuation))
        }
    }

    private func grantReaders(_ projectUUIDs: [UUID]) -> HydrangeaProjectReaderLease {
        let lease = HydrangeaProjectReaderLease(id: UUID(), projectUUIDs: projectUUIDs)
        readerLeases[lease.id] = projectUUIDs
        for projectUUID in projectUUIDs { readersByProject[projectUUID, default: 0] += 1 }
        return lease
    }

    private func grantWriter(key: LaneKey, reason: String) -> HydrangeaProjectWriterLease {
        let lease = HydrangeaProjectWriterLease(
            id: UUID(), projectUUID: key.projectUUID, reason: reason, lane: key.lane)
        activeWriters[key] = ActiveWriter(leaseID: lease.id, reason: reason)
        writerLeases[lease.id] = key
        return lease
    }

    /// Writers first, one at a time per lane; only once no lane has a writer active or queued are
    /// all readers that were already waiting at that boundary granted together.
    private func grantNextWaitersIfPossible(projectUUID: UUID) {
        guard (readersByProject[projectUUID] ?? 0) == 0 else { return }
        for lane in HydrangeaProjectWriterLane.allCases {
            let key = LaneKey(projectUUID: projectUUID, lane: lane)
            guard activeWriters[key] == nil, var queue = pendingWriters[key], !queue.isEmpty
            else { continue }
            let next = queue.removeFirst()
            pendingWriters[key] = queue.isEmpty ? nil : queue
            next.continuation.resume(returning: grantWriter(key: key, reason: next.reason))
        }
        guard !hasActiveWriter(projectUUID), !hasPendingWriter(projectUUID: projectUUID)
        else { return }
        grantWaitingReaders(projectUUID: projectUUID)
    }

    private func grantWaitingReaders(projectUUID: UUID) {
        guard let queue = pendingReaders.removeValue(forKey: projectUUID) else { return }
        for pending in queue {
            pending.continuation.resume(returning: grantReaders([pending.projectUUID]))
        }
    }

    private func cancelPendingReader(_ requestID: UUID) {
        for (projectUUID, queue) in pendingReaders {
            guard let index = queue.firstIndex(where: { $0.requestID == requestID }) else {
                continue
            }
            var updated = queue
            let pending = updated.remove(at: index)
            pendingReaders[projectUUID] = updated.isEmpty ? nil : updated
            pending.continuation.resume(throwing: CancellationError())
            return
        }
    }

    private func cancelPendingWriter(_ requestID: UUID) {
        for (key, queue) in pendingWriters {
            guard let index = queue.firstIndex(where: { $0.requestID == requestID }) else {
                continue
            }
            var updated = queue
            let pending = updated.remove(at: index)
            pendingWriters[key] = updated.isEmpty ? nil : updated
            pending.continuation.resume(throwing: CancellationError())
            // Cancelling the last queued writer reopens the project: readers that queued only
            // because of it must not stay parked behind a request that no longer exists.
            if !hasActiveWriter(key.projectUUID), !hasPendingWriter(projectUUID: key.projectUUID) {
                grantWaitingReaders(projectUUID: key.projectUUID)
            }
            return
        }
    }
}
