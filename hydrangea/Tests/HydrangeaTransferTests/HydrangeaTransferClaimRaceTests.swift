import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore

@testable import HydrangeaTransfer

@Suite struct HydrangeaTransferClaimRaceTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func transferWriterWinsBeforeLaterDurabilityCapture() async throws {
        let authority = HydrangeaTransferClaimAuthority()
        let sessionID = SessionID(rawValue: "writer-first")
        let (writer, claimed) = try await authority.acquireTransfer(
            sessionID: sessionID, transferID: "move-1")

        #expect(claimed.sessionIDs == [sessionID])
        let staleBatchCapture = await authority.acquireDurabilityCapture(sessionIDs: [sessionID])
        #expect(staleBatchCapture.sessionIDs.isEmpty)

        let released = await authority.releaseTransfer(writer)
        #expect(released.sessionIDs.isEmpty)
        let afterRestore = await authority.acquireDurabilityCapture(sessionIDs: [sessionID])
        #expect(afterRestore.sessionIDs == [sessionID])
        await authority.releaseDurabilityCapture(afterRestore)
        // Double release is deliberately harmless.
        await authority.releaseDurabilityCapture(staleBatchCapture)
        _ = await authority.releaseTransfer(writer)
    }

    @Test func secondMoveCannotDisplaceTheFirstWriter() async throws {
        let authority = HydrangeaTransferClaimAuthority()
        let sessionID = SessionID(rawValue: "two-moves")
        let (first, claimed) = try await authority.acquireTransfer(
            sessionID: sessionID, transferID: "move-first")
        #expect(claimed.sessionIDs == [sessionID])

        await #expect(throws: SessionTransferError.alreadyTransferring(sessionID)) {
            _ = try await authority.acquireTransfer(
                sessionID: sessionID, transferID: "move-second")
        }
        #expect((await authority.snapshot()).sessionIDs == [sessionID])
        _ = await authority.releaseTransfer(first)
    }

    @Test func exclusiveSessionLeaseBlocksCapturesAndTransfersUntilRelease() async throws {
        let authority = HydrangeaTransferClaimAuthority()
        let sessionID = SessionID(rawValue: "exclusive-rebuild")
        let lease = try await authority.acquireExclusiveSessionLease(
            sessionID: sessionID, reason: "rebuild")

        let capture = await authority.acquireDurabilityCapture(sessionIDs: [sessionID])
        #expect(capture.sessionIDs.isEmpty)
        await #expect(throws: SessionTransferError.alreadyTransferring(sessionID)) {
            _ = try await authority.acquireTransfer(
                sessionID: sessionID, transferID: "move-during-rebuild")
        }

        await authority.releaseExclusiveSessionLease(lease)
        let admitted = await authority.acquireDurabilityCapture(sessionIDs: [sessionID])
        #expect(admitted.sessionIDs == [sessionID])
        await authority.releaseDurabilityCapture(admitted)
        await authority.releaseDurabilityCapture(capture)
    }

    @Test func durabilityCaptureWinsAndQueuedWriterClosesLaterReaderAdmission() async throws {
        let authority = HydrangeaTransferClaimAuthority()
        let sessionID = SessionID(rawValue: "reader-first")
        let firstCapture = await authority.acquireDurabilityCapture(sessionIDs: [sessionID])
        let writerTask = Task {
            try await authority.acquireTransfer(sessionID: sessionID, transferID: "move-2")
        }
        #expect(await waitUntilWriterQueued(authority, sessionID: sessionID))

        // Writer preference starts at queue admission: a later capture cannot leapfrog.
        let laterCapture = await authority.acquireDurabilityCapture(sessionIDs: [sessionID])
        #expect(laterCapture.sessionIDs.isEmpty)
        #expect((await authority.snapshot()).sessionIDs.isEmpty)

        await authority.releaseDurabilityCapture(firstCapture)
        let (writer, claimed) = try await writerTask.value
        #expect(claimed.sessionIDs == [sessionID])
        await authority.releaseDurabilityCapture(laterCapture)
        _ = await authority.releaseTransfer(writer)
    }

    @Test func cancellingQueuedWriterReopensReaderAdmissionWithoutLeakingClaim() async throws {
        let authority = HydrangeaTransferClaimAuthority()
        let sessionID = SessionID(rawValue: "cancelled-writer")
        let firstCapture = await authority.acquireDurabilityCapture(sessionIDs: [sessionID])
        let writerTask = Task {
            try await authority.acquireTransfer(sessionID: sessionID, transferID: "move-cancel")
        }
        #expect(await waitUntilWriterQueued(authority, sessionID: sessionID))
        writerTask.cancel()
        _ = await writerTask.result
        #expect(await waitUntilWriterNotQueued(authority, sessionID: sessionID))

        let laterCapture = await authority.acquireDurabilityCapture(sessionIDs: [sessionID])
        #expect(laterCapture.sessionIDs == [sessionID])
        #expect((await authority.snapshot()).sessionIDs.isEmpty)
        await authority.releaseDurabilityCapture(laterCapture)
        await authority.releaseDurabilityCapture(firstCapture)
    }

    @Test func committedButUnconfirmedAndRelaunchBootstrapKeepWriterUntilConfirmation() async throws {
        let sessionID = SessionID(rawValue: "durable-writer")
        let lock = SessionTransferLock(
            transferID: "move-durable", sessionID: sessionID, direction: .outbound,
            peerDeviceID: "peer", state: .tombstoned, createdAt: now, updatedAt: now)

        // A reconstructed authority gets the durable writer before any producer may capture.
        let relaunched = HydrangeaTransferClaimAuthority()
        let bootstrapped = await relaunched.bootstrap(from: [lock])
        #expect(bootstrapped.sessionIDs == [sessionID])
        let blockedCapture = await relaunched.acquireDurabilityCapture(sessionIDs: [sessionID])
        #expect(blockedCapture.sessionIDs.isEmpty)

        // Recovery adopts, rather than conflicts with, its matching durable transfer. Only the
        // confirmed cleanup edge returns the writer and makes a post-release revision visible.
        let (recoveryWriter, adopted) = try await relaunched.acquireTransfer(
            sessionID: sessionID, transferID: lock.transferID)
        #expect(adopted == bootstrapped)
        let confirmed = await relaunched.releaseTransfer(recoveryWriter)
        #expect(confirmed.sessionIDs.isEmpty)
        #expect(confirmed.revision > bootstrapped.revision)
        let admitted = await relaunched.acquireDurabilityCapture(sessionIDs: [sessionID])
        #expect(admitted.sessionIDs == [sessionID])
        await relaunched.releaseDurabilityCapture(admitted)
        await relaunched.releaseDurabilityCapture(blockedCapture)
    }

    @Test func projectReaderBlocksMaterializationWriterUntilItDrains() async throws {
        let fence = HydrangeaProjectMutationFence()
        let project = UUID()
        let periodic = await fence.tryAcquireReaders(projectUUIDs: [project])
        #expect(periodic.projectUUIDs == [project])

        let writerTask = Task {
            try await fence.acquireWriter(projectUUID: project, reason: "materialize")
        }
        #expect(await waitUntilProjectWriterQueued(fence, projectUUID: project))

        // Writer preference starts at queue admission, exactly as the session authority's does:
        // a periodic pass arriving after the writer queued gets nothing for this project.
        let laterPeriodic = await fence.tryAcquireReaders(projectUUIDs: [project])
        #expect(laterPeriodic.projectUUIDs.isEmpty)

        await fence.releaseReader(periodic)
        let writer = try await writerTask.value
        #expect(writer.projectUUID == project)
        #expect(writer.reason == "materialize")

        // And an active writer keeps periodic capture out for as long as it is held.
        let blocked = await fence.tryAcquireReaders(projectUUIDs: [project])
        #expect(blocked.projectUUIDs.isEmpty)

        await fence.releaseWriter(writer)
        let admitted = await fence.tryAcquireReaders(projectUUIDs: [project])
        #expect(admitted.projectUUIDs == [project])
        await fence.releaseReader(admitted)
        // Double release is deliberately harmless, keyed by lease id.
        await fence.releaseReader(admitted)
        await fence.releaseWriter(writer)
    }

    @Test func waitingDispatchReaderRunsOnlyAfterTheWriterReleases() async throws {
        let fence = HydrangeaProjectMutationFence()
        let project = UUID()
        let order = OrderRecorder()
        let periodic = await fence.tryAcquireReaders(projectUUIDs: [project])

        let writerTask = Task {
            try await fence.acquireWriter(projectUUID: project, reason: "integrate")
        }
        #expect(await waitUntilProjectWriterQueued(fence, projectUUID: project))

        // The dispatch barrier's reader queues behind the writer that is already waiting.
        let dispatchTask = Task { () -> HydrangeaProjectReaderLease in
            let lease = try await fence.acquireReader(projectUUID: project)
            await order.record("dispatch-reader")
            return lease
        }

        await fence.releaseReader(periodic)
        let writer = try await writerTask.value
        await order.record("writer")

        await fence.releaseWriter(writer)
        let dispatchLease = try await dispatchTask.value
        #expect(dispatchLease.projectUUIDs == [project])
        #expect(await order.entries == ["writer", "dispatch-reader"])
        await fence.releaseReader(dispatchLease)
    }

    @Test func projectFenceArbitratesEachProjectIndependently() async throws {
        let fence = HydrangeaProjectMutationFence()
        let projects = [UUID(), UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        let blocked = projects[1]
        let writer = try await fence.acquireWriter(projectUUID: blocked, reason: "integrate")

        // A batch grant is canonically sorted and omits only the projects actually blocked.
        let batch = await fence.tryAcquireReaders(projectUUIDs: projects.reversed())
        #expect(batch.projectUUIDs == [projects[0], projects[2]])
        await fence.releaseReader(batch)

        // The other projects' writers are unaffected by the one that is held.
        let otherWriter = try await fence.acquireWriter(
            projectUUID: projects[2], reason: "materialize")
        #expect(otherWriter.projectUUID == projects[2])
        await fence.releaseWriter(otherWriter)

        await fence.releaseWriter(writer)
        let all = await fence.tryAcquireReaders(projectUUIDs: projects)
        #expect(all.projectUUIDs == projects)
        await fence.releaseReader(all)
    }

    @Test func cancellingQueuedProjectWaitersLeaksNoLeaseOrContinuation() async throws {
        let fence = HydrangeaProjectMutationFence()
        let project = UUID()
        let held = try await fence.acquireWriter(projectUUID: project, reason: "integrate")

        let queuedWriter = Task {
            try await fence.acquireWriter(projectUUID: project, reason: "materialize")
        }
        #expect(await waitUntilProjectWriterQueued(fence, projectUUID: project))
        let queuedReader = Task { try await fence.acquireReader(projectUUID: project) }

        queuedWriter.cancel()
        queuedReader.cancel()
        await #expect(throws: CancellationError.self) { _ = try await queuedWriter.value }
        await #expect(throws: CancellationError.self) { _ = try await queuedReader.value }
        #expect(await waitUntilProjectWriterNotQueued(fence, projectUUID: project))

        // Nothing the cancelled pair touched is still held: releasing the one real lease
        // readmits periodic capture, and no phantom writer keeps the project closed.
        await fence.releaseWriter(held)
        let admitted = await fence.tryAcquireReaders(projectUUIDs: [project])
        #expect(admitted.projectUUIDs == [project])
        #expect(!(await fence.hasPendingWriter(projectUUID: project)))
        await fence.releaseReader(admitted)

        // A writer taken after the cancelled waiters is granted without waiting.
        let after = try await fence.acquireWriter(projectUUID: project, reason: "integrate")
        await fence.releaseWriter(after)
    }

    @Test func cancelledCallerIsRefusedOnTheUncontendedFastPath() async throws {
        let fence = HydrangeaProjectMutationFence()
        let project = UUID()

        // Both tasks park until the test cancels them, so each enters a completely uncontended
        // fence already cancelled. The queued path has always thrown here; the fast path used to
        // hand the lease over instead — and a caller that throws never releases it, so that lease
        // would keep the project fenced for the rest of the process.
        let reader = Task { () -> HydrangeaProjectReaderLease in
            while !Task.isCancelled { await Task.yield() }
            return try await fence.acquireReader(projectUUID: project)
        }
        reader.cancel()
        await #expect(throws: CancellationError.self) { _ = try await reader.value }

        let writer = Task { () -> HydrangeaProjectWriterLease in
            while !Task.isCancelled { await Task.yield() }
            return try await fence.acquireWriter(projectUUID: project, reason: "materialize")
        }
        writer.cancel()
        await #expect(throws: CancellationError.self) { _ = try await writer.value }

        // Neither refusal left anything behind: periodic capture is still admitted, no writer is
        // queued, and an exclusive writer is granted without waiting on a phantom reader.
        let admitted = await fence.tryAcquireReaders(projectUUIDs: [project])
        #expect(admitted.projectUUIDs == [project])
        #expect(!(await fence.hasPendingWriter(projectUUID: project)))
        await fence.releaseReader(admitted)
        let exclusive = try await fence.acquireWriter(projectUUID: project, reason: "integrate")
        await fence.releaseWriter(exclusive)
    }

    @Test func aSessionTransferNeverHoldsBackAnIntegrationInTheSameProject() async throws {
        let fence = HydrangeaProjectMutationFence()
        let project = UUID()
        // A move that is waiting on the other Mac — the stall this lane split exists for.
        let move = try await fence.acquireWriter(
            projectUUID: project, reason: "session-transfer-outbound", lane: .sessionTransfer)

        // The merge is granted on the fast path, not queued behind the move.
        let merge = try await fence.acquireWriter(projectUUID: project, reason: "integrate-autoship")
        #expect(merge.lane == .integration)
        #expect(!(await fence.hasPendingWriter(projectUUID: project)))

        // Either lane still keeps capture out.
        #expect((await fence.tryAcquireReaders(projectUUIDs: [project])).projectUUIDs.isEmpty)
        await fence.releaseWriter(merge)
        #expect((await fence.tryAcquireReaders(projectUUIDs: [project])).projectUUIDs.isEmpty)
        await fence.releaseWriter(move)
        let admitted = await fence.tryAcquireReaders(projectUUIDs: [project])
        #expect(admitted.projectUUIDs == [project])
        await fence.releaseReader(admitted)
    }

    @Test func writersInOneLaneStillSerializeAndDoNotWaitOnTheOtherLanesQueue() async throws {
        let fence = HydrangeaProjectMutationFence()
        let project = UUID()
        let firstMove = try await fence.acquireWriter(
            projectUUID: project, reason: "move-1", lane: .sessionTransfer)
        let secondMove = Task {
            try await fence.acquireWriter(
                projectUUID: project, reason: "move-2", lane: .sessionTransfer)
        }
        #expect(await waitUntilProjectWriterQueued(fence, projectUUID: project))

        // A queued move ahead of it is not the merge's business either.
        let merge = try await fence.acquireWriter(projectUUID: project, reason: "integrate-autoship")
        await fence.releaseWriter(merge)

        await fence.releaseWriter(firstMove)
        let second = try await secondMove.value
        #expect(second.reason == "move-2")
        await fence.releaseWriter(second)
    }

    @Test func readersDrainToEveryLanesQueuedWriterAtOnce() async throws {
        let fence = HydrangeaProjectMutationFence()
        let project = UUID()
        let capture = await fence.tryAcquireReaders(projectUUIDs: [project])
        let move = Task {
            try await fence.acquireWriter(
                projectUUID: project, reason: "move", lane: .sessionTransfer)
        }
        let merge = Task {
            try await fence.acquireWriter(projectUUID: project, reason: "integrate-autoship")
        }
        for _ in 0..<1_000 {
            let blockers = await fence.writerBlockers(projectUUID: project, lane: .integration)
            let transferQueue = await fence.writerBlockers(projectUUID: project, lane: .sessionTransfer)
            if !blockers.queuedAhead.isEmpty && !transferQueue.queuedAhead.isEmpty { break }
            await Task.yield()
        }

        await fence.releaseReader(capture)
        let granted = (try await move.value, try await merge.value)
        #expect(granted.0.lane == .sessionTransfer)
        #expect(granted.1.lane == .integration)
        await fence.releaseWriter(granted.0)
        await fence.releaseWriter(granted.1)
    }

    @Test func writerBlockersNameWhatAMergeWaitsBehind() async throws {
        let fence = HydrangeaProjectMutationFence()
        let project = UUID()
        #expect((await fence.writerBlockers(projectUUID: project, lane: .integration)).isEmpty)

        let capture = await fence.tryAcquireReaders(projectUUIDs: [project])
        let behindCapture = await fence.writerBlockers(projectUUID: project, lane: .integration)
        #expect(behindCapture.activeReaders == 1)
        #expect(behindCapture.activeWriterReasons.isEmpty)
        await fence.releaseReader(capture)

        let merge = try await fence.acquireWriter(projectUUID: project, reason: "integrate-autoship")
        let behindMerge = await fence.writerBlockers(projectUUID: project, lane: .integration)
        #expect(behindMerge.activeWriterReasons == ["integrate-autoship"])
        // A move's lane is not blocked by the merge at all.
        #expect((await fence.writerBlockers(projectUUID: project, lane: .sessionTransfer)).isEmpty)
        await fence.releaseWriter(merge)
    }

    @Test func anExclusiveSessionLeaseIsNotProjectedAsAMove() async throws {
        let authority = HydrangeaTransferClaimAuthority()
        let sessionID = SessionID(rawValue: "being-merged")
        let lease = try await authority.acquireExclusiveSessionLease(
            sessionID: sessionID, reason: "integrate-autoship")
        // The projection's guards treat a claimed session as gone from this Mac; a chat that is
        // merely being merged must not vanish from the sidebar for the length of the merge.
        #expect((await authority.snapshot()).sessionIDs.isEmpty)
        // It still excludes a move of the same chat.
        await #expect(throws: SessionTransferError.alreadyTransferring(sessionID)) {
            _ = try await authority.acquireTransfer(sessionID: sessionID, transferID: "move")
        }
        await authority.releaseExclusiveSessionLease(lease)
    }

    private actor OrderRecorder {
        var entries: [String] = []
        func record(_ entry: String) { entries.append(entry) }
    }

    private func waitUntilProjectWriterQueued(
        _ fence: HydrangeaProjectMutationFence, projectUUID: UUID
    ) async -> Bool {
        for _ in 0..<1_000 {
            if await fence.hasPendingWriter(projectUUID: projectUUID) { return true }
            await Task.yield()
        }
        return await fence.hasPendingWriter(projectUUID: projectUUID)
    }

    private func waitUntilProjectWriterNotQueued(
        _ fence: HydrangeaProjectMutationFence, projectUUID: UUID
    ) async -> Bool {
        for _ in 0..<1_000 {
            if !(await fence.hasPendingWriter(projectUUID: projectUUID)) { return true }
            await Task.yield()
        }
        return !(await fence.hasPendingWriter(projectUUID: projectUUID))
    }

    private func waitUntilWriterQueued(
        _ authority: HydrangeaTransferClaimAuthority, sessionID: SessionID
    ) async -> Bool {
        for _ in 0..<1_000 {
            if await authority.hasPendingTransfer(sessionID: sessionID) { return true }
            await Task.yield()
        }
        return await authority.hasPendingTransfer(sessionID: sessionID)
    }

    private func waitUntilWriterNotQueued(
        _ authority: HydrangeaTransferClaimAuthority, sessionID: SessionID
    ) async -> Bool {
        for _ in 0..<1_000 {
            if !(await authority.hasPendingTransfer(sessionID: sessionID)) { return true }
            await Task.yield()
        }
        return !(await authority.hasPendingTransfer(sessionID: sessionID))
    }
}
