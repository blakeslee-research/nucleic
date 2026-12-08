import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@Suite("Workspace leases and exec attribution")
struct WorkspaceLeaseTests {
    private let session = SessionID(rawValue: "11111111-2222-3333-4444-555555555555")

    @Test("a newer fence generation for the same owner fences an older lease")
    func fencing() {
        func lease(_ owner: SessionID, _ generation: UInt64?) -> WorkspaceLease {
            WorkspaceLease(
                workspace: WorkspaceID(name: "c", workspaceClass: .sessionContainer), physicalName: "c",
                generation: 1, owner: owner, ownerGeneration: generation, acquiredAt: Date())
        }
        let other = SessionID(rawValue: "other")
        #expect(lease(session, 1).isFenced(by: lease(session, 2)))
        #expect(!lease(session, 2).isFenced(by: lease(session, 1)))
        #expect(!lease(session, 2).isFenced(by: lease(session, 2)))
        #expect(!lease(session, 1).isFenced(by: lease(other, 9)))
        #expect(!lease(session, nil).isFenced(by: lease(session, 9)))
    }

}

private final class PhaseLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [WorkspaceExecPhase] = []
    func append(_ phase: WorkspaceExecPhase) { lock.withLock { storage.append(phase) } }
    var phases: [WorkspaceExecPhase] { lock.withLock { storage } }
}
