import Foundation

package struct HydrangeaProjectReaderLease: Sendable, Equatable {
    package let id: UUID
    /// Canonically sorted; a nonblocking batch contains only the projects actually granted.
    package let projectUUIDs: [UUID]

    fileprivate init(id: UUID, projectUUIDs: [UUID]) {
        self.id = id
        self.projectUUIDs = projectUUIDs
    }
}

package struct HydrangeaProjectWriterLease: Sendable, Equatable {
    package let id: UUID
    package let projectUUID: UUID
    package let reason: String

    fileprivate init(id: UUID, projectUUID: UUID, reason: String) {
        self.id = id
        self.projectUUID = projectUUID
        self.reason = reason
    }
}

/// FIFO writer-preferred arbitration between project readers — periodic durability capture and the
/// dispatch barrier — and project writers: integration, session transfer, and destination
/// materialization. A queued writer immediately closes admission to later readers for its project.
///
/// This is the outer lock of the global project-then-session order. Every path that needs both
/// takes its lease here before `HydrangeaTransferClaimAuthority` and releases in reverse; nothing
/// may acquire a project lease while already holding a session lease.
package actor HydrangeaProjectMutationFence {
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
        let projectUUID: UUID
        let reason: String
        let continuation: PendingWriterContinuation
    }

    private var readersByProject: [UUID: Int] = [:]
    private var readerLeases: [UUID: [UUID]] = [:]
    private var activeWriters: [UUID: ActiveWriter] = [:]
    private var writerLeases: [UUID: UUID] = [:]
    private var pendingReaders: [UUID: [PendingReader]] = [:]
    private var pendingWriters: [UUID: [PendingWriter]] = [:]

    package init() {}

    /// Nonblocking periodic-capture admission. The result may contain zero or only a subset of
    /// the requested projects; it never waits behind an active or queued writer.
    package func tryAcquireReaders(
        projectUUIDs: [UUID]
    ) -> HydrangeaProjectReaderLease {
        let requested = Array(Set(projectUUIDs)).sorted { $0.uuidString < $1.uuidString }
        let granted = requested.filter {
            activeWriters[$0] == nil && (pendingWriters[$0]?.isEmpty ?? true)
        }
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
        if activeWriters[projectUUID] == nil, pendingWriters[projectUUID]?.isEmpty ?? true {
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
                grantNextWaiterIfPossible(projectUUID: projectUUID)
            } else {
                readersByProject[projectUUID] = remaining
            }
        }
    }

    /// FIFO, writer-preferred exclusive project mutation lease.
    package func acquireWriter(
        projectUUID: UUID, reason: String
    ) async throws -> HydrangeaProjectWriterLease {
        // A lease with no reason cannot be attributed in a diagnostic or a deadlock report, so an
        // empty one is a programmer error rather than a runtime condition to recover from.
        precondition(!reason.isEmpty, "HydrangeaProjectMutationFence writer requires a reason")
        // Same rule as the reader: a cancelled caller never wins an uncontended fast path, or an
        // abandoned exclusive lease would shut the project's readers out for good.
        try Task.checkCancellation()
        if activeWriters[projectUUID] == nil,
           (readersByProject[projectUUID] ?? 0) == 0,
           pendingWriters[projectUUID]?.isEmpty ?? true
        {
            return grantWriter(projectUUID: projectUUID, reason: reason)
        }

        let requestID = UUID()
        let lease: HydrangeaProjectWriterLease = try await withTaskCancellationHandler {
            try await enqueueAndAwaitWriter(
                requestID: requestID, projectUUID: projectUUID, reason: reason)
        } onCancel: {
            Task { await self.cancelPendingWriter(requestID) }
        }
        if Task.isCancelled {
            releaseWriter(lease)
            throw CancellationError()
        }
        return lease
    }

    package func releaseWriter(_ lease: HydrangeaProjectWriterLease) {
        guard writerLeases.removeValue(forKey: lease.id) == lease.projectUUID,
              let writer = activeWriters[lease.projectUUID],
              writer.leaseID == lease.id
        else { return }
        activeWriters[lease.projectUUID] = nil
        grantNextWaiterIfPossible(projectUUID: lease.projectUUID)
    }

    /// Deterministic race-test seam: true as soon as writer preference has closed later readers.
    package func hasPendingWriter(projectUUID: UUID) -> Bool {
        !(pendingWriters[projectUUID]?.isEmpty ?? true)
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
        projectUUID: UUID,
        reason: String
    ) async throws -> HydrangeaProjectWriterLease {
        try await withCheckedThrowingContinuation {
            (continuation: PendingWriterContinuation) in
            guard !Task.isCancelled else {
                continuation.resume(throwing: CancellationError())
                return
            }
            pendingWriters[projectUUID, default: []].append(PendingWriter(
                requestID: requestID,
                projectUUID: projectUUID,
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

    private func grantWriter(
        projectUUID: UUID, reason: String
    ) -> HydrangeaProjectWriterLease {
        let lease = HydrangeaProjectWriterLease(
            id: UUID(), projectUUID: projectUUID, reason: reason)
        activeWriters[projectUUID] = ActiveWriter(leaseID: lease.id, reason: reason)
        writerLeases[lease.id] = projectUUID
        return lease
    }

    /// Writers first, one at a time; only once the queue is empty are all readers that were
    /// already waiting at that boundary granted together.
    private func grantNextWaiterIfPossible(projectUUID: UUID) {
        guard activeWriters[projectUUID] == nil,
              (readersByProject[projectUUID] ?? 0) == 0
        else { return }
        if var queue = pendingWriters[projectUUID], !queue.isEmpty {
            let next = queue.removeFirst()
            pendingWriters[projectUUID] = queue.isEmpty ? nil : queue
            next.continuation.resume(
                returning: grantWriter(projectUUID: next.projectUUID, reason: next.reason))
            return
        }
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
        for (projectUUID, queue) in pendingWriters {
            guard let index = queue.firstIndex(where: { $0.requestID == requestID }) else {
                continue
            }
            var updated = queue
            let pending = updated.remove(at: index)
            pendingWriters[projectUUID] = updated.isEmpty ? nil : updated
            pending.continuation.resume(throwing: CancellationError())
            // Cancelling the last queued writer reopens the project: readers that queued only
            // because of it must not stay parked behind a request that no longer exists.
            if activeWriters[projectUUID] == nil,
               pendingWriters[projectUUID]?.isEmpty ?? true
            {
                grantWaitingReaders(projectUUID: projectUUID)
            }
            return
        }
    }
}
