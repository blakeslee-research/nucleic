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
