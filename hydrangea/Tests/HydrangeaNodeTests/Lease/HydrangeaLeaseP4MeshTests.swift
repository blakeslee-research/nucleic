import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

/// C5 P4 on the fake mesh (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §8.7): the relay presence
/// probe, the summary re-stamp, ack batching, a dropped connection re-opened with `resume`, and a
/// grantor restart.
@Suite("Workspace leases, P4: probe, re-stamp, batching, reconnect, restart", .serialized, .timeLimit(.minutes(1)))
struct HydrangeaLeaseP4MeshTests {
    typealias F = LeaseNodeFixtures

    // MARK: - The relay presence probe

    // MARK: - The summary re-stamp

    // MARK: - Ack batching

    // MARK: - Reconnect with resume

    @Test("A dropped connection re-opens with resume: the lease continues, output is whole, the write-back fence holds")
    func reconnectWithResume() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let first = try await mesh.connect()
        let box = LeaseClientBox(first)
        let borrower = mesh.borrower(via: box)
        let grantor = try await mesh.grantor()
        let events = borrower.events()
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        let request = F.exec(lease.id)
        let handle = try await borrower.exec(request)
        #expect(await leaseEventually { mesh.serving.processes.count == 1 })
        let process = try #require(mesh.serving.processes.first)
        await grantor.setWriteBackCursor { _ in 5 }
        let sink = LeaseLineSink()
        let reading = Task { await leaseRead(handle, into: sink) }

        try handle.writeLine(Data("before".utf8))
        for index in 0..<50 { process.write("pre \(index)") }
        #expect(await leaseEventually { await sink.lines.count == 50 })
        #expect(await leaseEventually { process.received == [Data("before".utf8)] })

        // The connection drops. The borrower re-opens on the new one, resuming the old view.
        let second = try await mesh.reconnect()
        box.set(second)
        await first.disconnect()
        for index in 0..<50 { process.write("gap \(index)") }
        process.finish(7)
        #expect(await leaseEventually { box.resumes.count == 2 })
        let resume = try #require(box.resumes[1])
        #expect(box.resumes[0] == nil)
        #expect(resume.epoch == grantor.epoch, "the resume names the grantor's boot instance")

        // Every byte arrives once, in order, and the exit waits for the write-back fence.
        let expected = (0..<50).map { "pre \($0)" } + (0..<50).map { "gap \($0)" }
        #expect(await leaseEventually { await sink.lines == expected })
        let completed = LeaseFlag()
        let waiting = Task {
            let code = await handle.wait()
            completed.set(code)
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(completed.value == nil, "the exit is held until the owner applied the write-back")
        await borrower.writeBackApplied(leaseID: lease.id, through: 4)
        try await Task.sleep(for: .milliseconds(100))
        #expect(completed.value == nil)
        await borrower.writeBackApplied(leaseID: lease.id, through: 5)
        #expect(await leaseEventually { completed.value == 7 })
        waiting.cancel()

        // Nothing was lost on the way: the lease is held, active, and never reported lost.
        #expect(await borrower.heldLeases().map(\.id) == [lease.id])
        #expect(await grantor.entry(lease.id)?.state == .active)
        #expect(await grantor.isAttached(F.borrowerID))
        #expect(borrower.stamps.grantorIDs(for: F.session) == [F.grantorID])
        #expect(mesh.serving.acquired.count == 1, "the same lease, not a new one")
        #expect(mesh.serving.released.isEmpty)
        // The ring drains once the final position is acknowledged.
        #expect(await leaseEventually {
            await grantor.bufferedBytes(leaseID: lease.id, execID: request.execID) == 0
        })
        reading.cancel()
        _ = events
        await borrower.stop()
    }

    // MARK: - Grantor restart

}

actor LeaseLineSink {
    private(set) var lines: [String] = []
    func add(_ line: String) { lines.append(line) }
}

func leaseRead(_ handle: any ProcessHandle, into sink: LeaseLineSink) async {
    do {
        for try await line in handle.stdoutLines { await sink.add(String(decoding: line, as: UTF8.self)) }
    } catch {}
}

final class LeaseFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int32?
    var value: Int32? { lock.withLock { stored } }
    func set(_ code: Int32) { lock.withLock { stored = code } }
}

