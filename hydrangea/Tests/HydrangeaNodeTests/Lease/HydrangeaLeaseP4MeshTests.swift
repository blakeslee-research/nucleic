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

    @Test("A grantor the relay still sees, or a relay that cannot be asked, keeps the lease suspected; absent loses it")
    func presentOrUnreachableKeepsTheLease() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let script = LeaseProbeScript([.hostPresent, .unreachable("relay down"), .hostAbsent])
        let borrower = mesh.borrower(over: client, probe: { await script.answer(for: $0) })
        let grantor = try await mesh.grantor()
        let events = borrower.events()
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)

        // The grantor stops speaking; the connection stays up.
        await grantor.stop()
        await mesh.advance(by: 15, armed: 1)
        #expect(await leaseEventually { await script.count == 1 })
        #expect(await borrower.suspectedGrantors() == [F.grantorID])
        #expect(await borrower.heldLeases().map(\.id) == [lease.id], "present on the relay: kept")
        #expect(borrower.stamps.grantorIDs(for: F.session) == [F.grantorID])

        await mesh.advance(by: 15, armed: 1)
        #expect(await leaseEventually { await script.count == 2 })
        #expect(await borrower.heldLeases().map(\.id) == [lease.id], "relay unreachable: kept")

        await mesh.advance(by: 15, armed: 1)
        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == .lost(lease, .grantorUnreachable))
        #expect(await script.count == 3)
        #expect(await script.grantors == [F.grantorID, F.grantorID, F.grantorID])
        #expect(await borrower.heldLeases().isEmpty)
        #expect(await borrower.suspectedGrantors().isEmpty)
        #expect(borrower.stamps.grantorIDs(for: F.session).isEmpty)
        await borrower.stop()
    }

    @Test("With no probe answer the grace ends the suspicion, and an unanswered offer fails with it")
    func graceEndsTheSuspicion() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let script = LeaseProbeScript([.hostPresent])
        let borrower = mesh.borrower(
            over: client, probe: { await script.answer(for: $0) },
            configuration: WorkspaceLeaseConfiguration(grantorSuspectGrace: 30))
        let grantor = try await mesh.grantor()
        let events = borrower.events()
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        await grantor.stop()
        // An offer to the silent grantor is never answered.
        let unanswered = Task { try await borrower.offer(F.offer(), to: F.grantorID) }
        #expect(await leaseEventually { await borrower.pendingOfferCount() == 1 })

        await mesh.advance(by: 15, armed: 1)   // suspected at 15: probe 1, present
        #expect(await leaseEventually { await script.count == 1 })
        await mesh.advance(by: 15, armed: 1)   // 30: probe 2, still present
        #expect(await leaseEventually { await script.count == 2 })
        #expect(await borrower.heldLeases().map(\.id) == [lease.id])
        await mesh.advance(by: 15, armed: 1)   // 45: 30 s of suspicion: given up, unasked
        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == .lost(lease, .grantorUnreachable))
        #expect(await script.count == 2)
        await #expect(throws: HydrangeaLeaseClientError.lost(.grantorUnreachable)) {
            _ = try await unanswered.value
        }
        #expect(borrower.stamps.grantorIDs(for: F.session).isEmpty)
        await borrower.stop()
    }

    @Test("The monitor exposes its relay probe to the borrower; a node without a monitor cannot ask")
    func nodeProbeUsesTheMonitor() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let node = mesh.node
        #expect(await node.leaseGrantorPresence("peer")
            == .unreachable("no resuscitation monitor or presence probe installed"))

        let asked = LeaseProbeScript([.hostAbsent])
        let monitor = HydrangeaResuscitationMonitor(
            localDeviceID: F.grantorID, clock: mesh.clock.nodeClock,
            policy: HydrangeaResuscitationPolicy(),
            environment: HydrangeaResuscitationMonitorEnvironment(
                observations: { [] }, probe: { await asked.answer(for: $0) }),
            restore: { _, _, _ in throw LeaseTestFailure("not restoring") })
        #expect(await monitor.relayPresence(of: "peer") == .hostAbsent)
        #expect(await asked.grantors == ["peer"])
    }

    // MARK: - The summary re-stamp

    @Test("A lease granted, fenced or released republishes its session through the convergence delegate")
    func restampsTheSummary() async throws {
        let recorder = LeaseRestampRecorder()
        let mesh = try await LeaseTestMesh.make(convergence: recorder)
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let grantor = try await mesh.grantor()
        // The node installs its change handler when it builds its own borrower; this test's
        // borrower shares the node's stamps, which the host reads as `leaseGrantorIDs(for:)`.
        _ = await mesh.node.workspaceLeaseBorrower()
        let borrower = mesh.borrower(over: client, stamps: mesh.node.leaseGrantorStamps)

        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        #expect(await leaseEventually { recorder.republished == [[F.session]] })
        #expect(mesh.node.leaseGrantorIDs(for: F.session) == [F.grantorID])

        await borrower.release(lease.id)
        #expect(await leaseEventually { recorder.republished == [[F.session], [F.session]] })
        #expect(mesh.node.leaseGrantorIDs(for: F.session).isEmpty)

        // Ending a lease the grantor revoked republishes too.
        let second = try await borrower.offer(F.offer(), to: F.grantorID)
        #expect(await leaseEventually { recorder.republished.count == 3 })
        await grantor.observeOwnerGeneration(2, for: F.session)
        #expect(await leaseEventually { recorder.republished.count == 4 })
        #expect(mesh.node.leaseGrantorIDs(for: F.session).isEmpty)
        #expect(await borrower.heldLeases().isEmpty)
        _ = second
        await borrower.stop()
    }

    @Test("The stamps tell their handler only the sessions whose grantors changed")
    func stampsReportChangesOnly() {
        let stamps = HydrangeaLeaseGrantorStamps()
        let seen = LeaseStampLog()
        stamps.onChange { seen.record($0) }
        let a = SessionID(rawValue: "a"), b = SessionID(rawValue: "b")
        #expect(stamps.replace([a: ["g1"]]) == [a])
        #expect(stamps.replace([a: ["g1"]]).isEmpty)
        #expect(stamps.replace([a: ["g1", "g2"], b: ["g1"]]) == [a, b])
        #expect(stamps.replace([b: ["g1"]]) == [a])
        #expect(stamps.replace([:]) == [b])
        #expect(stamps.replace([:]).isEmpty)
        #expect(seen.calls == [[a], [a, b], [a], [b]])
        stamps.onChange(nil)
        #expect(stamps.replace([a: ["g"]]) == [a])
        #expect(seen.calls.count == 4)
    }

    // MARK: - Ack batching

    @Test("Output acks coalesce: one per 50 ms, or per 64 KiB, with the 5 s keepalive unchanged")
    func acksAreBatched() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let borrower = mesh.borrower(over: client)
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        let handle = try await borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.serving.processes.count == 1 })
        let process = try #require(mesh.serving.processes.first)
        let sink = LeaseLineSink()
        let reading = Task { await leaseRead(handle, into: sink) }

        // A few lines: delivered at once, acknowledged only when the 50 ms batch ends.
        for line in ["a", "b", "c"] { process.write(line) }
        #expect(await leaseEventually { await sink.lines == ["a", "b", "c"] })
        #expect(await borrower.outputTraffic().acks == 0, "no ack before the batch's 50 ms")
        let frames = await borrower.outputTraffic().frames
        #expect(frames >= 1)
        _ = await leaseEventually { mesh.clock.pendingSleepers >= 3 }
        mesh.clock.advance(by: .milliseconds(50))
        #expect(await leaseEventually { await borrower.outputTraffic().acks == 1 })

        // A burst past 64 KiB acknowledges on the byte threshold, with no time passing.
        let line = String(repeating: "x", count: 1_000)
        for _ in 0..<500 { process.write(line) }   // ~500 KB
        #expect(await leaseEventually { await sink.lines.count == 503 })
        let traffic = await borrower.outputTraffic()
        let acks = traffic.acks - 1
        // Each ack needs 64 KiB of new bytes (at most 7 in 500 KB) and comes within one frame
        // (about 26 KiB) of it (at least 5).
        #expect(acks >= 5 && acks <= 7, "\(acks) acks for \(traffic.frames - frames) frames")
        #expect(traffic.frames - frames > acks, "the frames outnumber the acks they were batched into")
        process.finish(0)
        #expect(await handle.wait() == 0)
        reading.cancel()
        await borrower.stop()
    }

    @Test("A zero batch interval acknowledges as each frame lands, as before")
    func zeroIntervalAcksImmediately() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let client = try await mesh.connect()
        let borrower = mesh.borrower(
            over: client, configuration: WorkspaceLeaseConfiguration(ackBatchInterval: 0))
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        let handle = try await borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.serving.processes.count == 1 })
        let process = try #require(mesh.serving.processes.first)
        let sink = LeaseLineSink()
        let reading = Task { await leaseRead(handle, into: sink) }
        process.write("a")
        #expect(await leaseEventually { await sink.lines == ["a"] })
        #expect(await leaseEventually { await borrower.outputTraffic().acks >= 1 })
        process.finish(0)
        #expect(await handle.wait() == 0)
        reading.cancel()
        await borrower.stop()
    }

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

    @Test("A command's stdin continues across a reconnect, each byte once")
    func stdinSurvivesAReconnect() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let first = try await mesh.connect()
        let box = LeaseClientBox(first)
        let borrower = mesh.borrower(via: box)
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        let handle = try await borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.serving.processes.count == 1 })
        let process = try #require(mesh.serving.processes.first)

        try handle.writeLine(Data("one".utf8))
        #expect(await leaseEventually { process.received == [Data("one".utf8)] })
        let second = try await mesh.reconnect()
        box.set(second)
        await first.disconnect()
        #expect(await leaseEventually { box.resumes.count == 2 })
        try handle.writeLine(Data("two".utf8))
        handle.closeStdin()
        #expect(await leaseEventually {
            process.received == [Data("one".utf8), Data("two".utf8)] && process.receivedEOF
        })
        process.finish(0)
        #expect(await handle.wait() == 0)
        await borrower.stop()
    }

    // MARK: - Grantor restart

    @Test("A restarted grantor (a new epoch) loses every lease, keeps delivered output, drops the held exit, and serves a new lease")
    func grantorRestart() async throws {
        let mesh = try await LeaseTestMesh.make()
        defer { Task { await mesh.stop() } }
        let first = try await mesh.connect()
        let box = LeaseClientBox(first)
        let borrower = mesh.borrower(via: box)
        let oldGrantor = try await mesh.grantor()
        let events = borrower.events()
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        #expect(lease.grantorEpoch == oldGrantor.epoch)
        let handle = try await borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.serving.processes.count == 1 })
        let process = try #require(mesh.serving.processes.first)
        await oldGrantor.setWriteBackCursor { _ in 9 }
        let sink = LeaseLineSink()
        let reading = Task { await leaseRead(handle, into: sink) }

        for index in 0..<30 { process.write("run \(index)") }
        #expect(await leaseEventually { await sink.lines.count == 30 })
        // The command finishes; its exit waits at the borrower for a write-back that will never
        // be applied, because the grantor restarts first.
        process.finish(0)
        let completed = LeaseFlag()
        let waiting = Task { completed.set(await handle.wait()) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(completed.value == nil)

        // The grantor process restarts: its service is gone, the connection drops, the new
        // process serves the re-opened view under a new boot instance.
        await mesh.node.stopWorkspaceLeases()
        let second = try await mesh.reconnect()
        box.set(second)
        await first.disconnect()

        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == .lost(lease, .grantorRestarted))
        #expect(await leaseEventually { completed.value == -1 }, "the held exit is never delivered")
        waiting.cancel()
        reading.cancel()
        #expect(await sink.lines == (0..<30).map { "run \($0)" }, "what arrived before the restart arrived once")
        #expect(await borrower.heldLeases().isEmpty)
        #expect(borrower.stamps.grantorIDs(for: F.session).isEmpty)
        let resume = try #require(box.resumes[1])
        #expect(resume.epoch == oldGrantor.epoch)
        let newGrantor = try await mesh.grantor()
        #expect(newGrantor.epoch != oldGrantor.epoch)
        #expect(mesh.serving.released.count == 1, "the old process released its guest on its way down")

        // The borrower leases again on the new boot instance, and output flows from offset 0.
        let renewed = try await borrower.offer(F.offer(), to: F.grantorID)
        #expect(renewed.grantorEpoch == newGrantor.epoch)
        let again = try await borrower.exec(F.exec(renewed.id))
        #expect(await leaseEventually { mesh.serving.processes.count == 2 })
        let next = try #require(mesh.serving.processes.last)
        let fresh = LeaseLineSink()
        let rereading = Task { await leaseRead(again, into: fresh) }
        next.write("after restart")
        next.finish(2)
        #expect(await again.wait() == 2)
        #expect(await fresh.lines == ["after restart"])
        rereading.cancel()
        await borrower.stop()
    }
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

final class LeaseStampLog: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [[SessionID]] = []
    var calls: [[SessionID]] { lock.withLock { log } }
    func record(_ sessions: [SessionID]) { lock.withLock { log.append(sessions) } }
}
