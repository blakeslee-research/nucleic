import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing
@testable import HydrangeaNode

@Suite("C5 P6 completion notes", .serialized, .timeLimit(.minutes(1)))
struct HydrangeaLeaseP6MeshTests {
    typealias F = LeaseNodeFixtures

    /// `handle.wait()`, bounded on real time: nil when the command has not completed within
    /// `timeout`, so a completion that never comes fails the test instead of hanging the run (the
    /// bounds of one run stay well inside the suite's minute).
    private static func exitCode(
        _ handle: any ProcessHandle, timeout: Duration = .seconds(5)
    ) async -> Int32? {
        await withCheckedContinuation { continuation in
            let answer = LeaseFirstAnswer<Int32?>(continuation)
            let deadline = Task {
                try? await Task.sleep(for: timeout)
                answer.resume(nil)
            }
            Task {
                answer.resume(await handle.wait())
                deadline.cancel()
            }
        }
    }
    @Test func zeroCursorWaitsForInitialReset() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let borrower = mesh.borrower(over: client)
        defer { Task { await borrower.stop() } }
        let grantor = try await mesh.grantor()
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        let execID = UUID()
        let handle = try await borrower.exec(.init(leaseID: lease.id, execID: execID,
            argv: ["make"], workdir: "/work", laneOpSeq: 0))
        #expect(await leaseEventually { await grantor.isExecAwaitingLane(leaseID: lease.id, execID: execID) })
        #expect(mesh.serving.processes.isEmpty)
        await grantor.laneApplied(through: 0, session: F.session)
        #expect(await leaseEventually { mesh.serving.processes.count == 1 })
        // h3-sdk-fix-7 (class T): the wait above only records its failure; an index past the end ends the test process.
        guard mesh.serving.processes.count >= 1 else {
            Issue.record("only \(mesh.serving.processes.count) of the 1 expected command processes started (h3-sdk-fix-7: index after a wait)")
            return
        }
        mesh.serving.processes[0].finish(0)
        #expect(await Self.exitCode(handle) == 0)
        await borrower.stop()
    }
}

/// Resumes a continuation with the first answer given; later answers are dropped.
private final class LeaseFirstAnswer<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = continuation }

    func resume(_ value: Value) {
        let waiting = lock.withLock { () -> CheckedContinuation<Value, Never>? in
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: value)
    }
}
