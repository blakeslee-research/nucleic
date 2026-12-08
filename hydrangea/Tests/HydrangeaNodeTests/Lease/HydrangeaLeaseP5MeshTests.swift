import Foundation
import HydrangeaConvergence
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

/// C5 P5 on the fake mesh (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §8.9): the grantor follows the
/// owner's session lane as `.lease` and serves the lease's write-back lane, and an exit is held
/// for the owner's applied cursor. The lane services run on the same virtual clock as the lease
/// timers; the lane wire between them can be severed.
@Suite("Workspace leases, P5: lanes both ways", .serialized, .timeLimit(.minutes(2)))
struct HydrangeaLeaseP5MeshTests {
    typealias F = LeaseNodeFixtures

    private func ownerFollowsWriteBack(_ mesh: LeaseLaneMesh, _ leaseID: UUID) async -> Bool {
        await mesh.ownerLanes.replica(.lease(leaseID: leaseID))?.cursor != nil
    }

    // MARK: - Forward: the grantor follows the session lane

    // MARK: - Back: the write-back fence

    @Test("An owner edit made after the exec started is not lost when the write-back lands")
    func ownerEditsSurviveWriteBack() async throws {
        let mesh = try await LeaseLaneMesh.make()
        defer { Task { await mesh.stop() } }
        let lease = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(await mesh.drive { await ownerFollowsWriteBack(mesh, lease.id) })
        let handle = try await mesh.borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.lease.serving.processes.count == 1 })

        // The guest writes one file; the owner (the agent or the user) edits another meanwhile.
        try await mesh.guestWrite("generated.txt", "g\n")
        try mesh.ownerWrite("notes.txt", "mine\n")
        for _ in 0..<5 { await mesh.advance(0.5) }
        // h3-sdk-fix-7 (class T): the wait before the writes only records its failure; an index past the end ends the test process.
        guard mesh.lease.serving.processes.count >= 1 else {
            Issue.record("only \(mesh.lease.serving.processes.count) of the 1 expected command processes started (h3-sdk-fix-7: index after a wait)")
            return
        }
        mesh.lease.serving.processes[0].finish(0)
        let code = LeaseFlag()
        let waiting = Task { code.set(await handle.wait()) }
        #expect(await mesh.drive { code.value == 0 })
        waiting.cancel()
        #expect(mesh.ownerRead("generated.txt") == "g\n")
        #expect(mesh.ownerRead("notes.txt") == "mine\n")
        #expect(await mesh.drive { await mesh.guestRead("notes.txt") == "mine\n" })
    }

    // MARK: - Grantor restart mid write-back

    // MARK: - The host's presence probe

}

final class LeaseBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
}

extension Result {
    var isFailure: Bool {
        if case .failure = self { return true }
        return false
    }
}
