import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing
@testable import HydrangeaNode

@Suite("C5 P6 completion notes", .serialized, .timeLimit(.minutes(1)))
struct HydrangeaLeaseP6MeshTests {
    typealias F = LeaseNodeFixtures
    @Test(arguments: [SyncTransportHint.relay, .lan])
    func pendingPerHeldExitAndAbsentOnDirect(transport: SyncTransportHint) async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect(transport: transport)
        let borrower = mesh.borrower(over: client)
        // Stopping the borrower fails whatever command is still waited on, so a failed expectation
        // below leaves no waiter parked.
        defer { Task { await borrower.stop() } }
        let grantor = try await mesh.grantor()
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        await grantor.setWriteBackCursor { _ in 7 }
        let first = try await borrower.exec(F.exec(lease.id))
        let second = try await borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.serving.processes.count == 2 })
        mesh.serving.processes.forEach { $0.finish(0) }
        #expect(await leaseEventually { await borrower.heldExitCount() == 2 })
        #expect((first as? any WorkspaceExecCompletionNoting)?.completionNote == nil)
        await mesh.advance(by: 29, armed: 2)
        #expect(await borrower.heldExitCount() == 2)
        await mesh.advance(by: 1, armed: 2)
        #expect(
            await Self.passWriteBackWait(mesh, borrower),
            "the held exits were not delivered once the clock passed the write-back wait")
        #expect(await Self.exitCode(first) == 0)
        #expect(await Self.exitCode(second) == 0)
        #expect((first as? any WorkspaceExecCompletionNoting)?.completionNote == .writeBackPending(host: F.grantorID))
        #expect((second as? any WorkspaceExecCompletionNoting)?.completionNote == .writeBackPending(host: F.grantorID))
        await borrower.writeBackApplied(leaseID: lease.id, through: 7)
        #expect(await borrower.heldExitCount() == 0)
        #expect(await Self.exitCode(first) == 0)
        let direct = try await borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.serving.processes.count == 3 })
        // h3-sdk-fix-7 (class T): the wait above only records its failure; an index past the end ends the test process.
        guard mesh.serving.processes.count >= 3 else {
            Issue.record("only \(mesh.serving.processes.count) of the 3 expected command processes started (h3-sdk-fix-7: index after a wait)")
            return
        }
        mesh.serving.processes[2].finish(0)
        #expect(await Self.exitCode(direct) == 0)
        #expect((direct as? any WorkspaceExecCompletionNoting)?.completionNote == nil)
        await borrower.stop()
    }

    /// Waits, on real time, for the borrower to deliver its held exits once the virtual clock is at
    /// the write-back wait; false if it never does.
    ///
    /// The borrower's timer sleeps for a delay it computes from the clock when it re-arms, and it
    /// re-arms on every frame. The grantor's heartbeat from the +29 s tick reaches it through the
    /// mux about when `advance` steps to +30 s (within the 50 ms flush tick on `.lan`; the 200 ms
    /// relayed tick lands it after the step). A re-arm computed at +29 s whose sleep registers
    /// after the step sleeps until +31 s, which the virtual clock never reaches on its own, and
    /// real time would. So while the exits stay held, the clock is moved on a second at a time, a
    /// few times at most: a borrower that never delivers them still fails here.
    private static func passWriteBackWait(
        _ mesh: LeaseTestMesh, _ borrower: HydrangeaLeaseBorrower
    ) async -> Bool {
        for _ in 0..<5 {
            if await leaseEventually(timeout: .seconds(2), { await borrower.heldExitCount() == 0 }) {
                return true
            }
            mesh.clock.advance(by: .seconds(1))
        }
        return await borrower.heldExitCount() == 0
    }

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
    @Test func sameTickCaptureAdvancesExactBarrier() async throws {
        let mesh = try await LeaseLaneMesh.make()
        defer { Task { await mesh.stop() } }
        _ = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(await mesh.drive { await mesh.guestRead("README.md") != nil })
        let before = try #require(await mesh.ownerLanes.servedCursor(mesh.sessionSubject)?.opSeq)
        try mesh.ownerWrite("same-tick.txt", "new\n")
        let exact = try #require(await mesh.ownerLanes.leaseExecCursor(mesh.session))
        #expect(exact > before)
        #expect(await mesh.ownerLanes.servedCursor(mesh.sessionSubject)?.opSeq == exact)
    }

    @Test func initialCursorStartsOneLaneAndFollowReusesIt() async throws {
        let mesh = try await LeaseLaneMesh.make()
        defer { Task { await mesh.stop() } }
        #expect(await mesh.ownerLanes.servedCursor(mesh.sessionSubject) == nil)
        #expect(await mesh.ownerLanes.leaseExecCursor(mesh.session) != nil)
        let initial = try #require(await mesh.ownerLanes.servedCursor(mesh.sessionSubject))
        _ = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
        #expect(await mesh.drive { await mesh.guestRead("README.md") != nil })
        #expect(await mesh.ownerLanes.servedCursor(mesh.sessionSubject)?.epoch == initial.epoch)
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
