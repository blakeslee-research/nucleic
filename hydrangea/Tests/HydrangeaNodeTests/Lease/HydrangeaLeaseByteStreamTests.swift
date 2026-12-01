import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

/// The inputs a remote process sent, in order.
final class LeaseInputLog: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [(input: WorkspaceLeaseInput, blob: Data?)] = []
    func add(_ input: WorkspaceLeaseInput, _ blob: Data?) { lock.withLock { all.append((input, blob)) } }
    var count: Int { lock.withLock { all.count } }
    /// Each stdin input as (offset, eof, bytes).
    var stdin: [(offset: UInt64, eof: Bool, bytes: Data)] {
        lock.withLock {
            all.compactMap { entry in
                guard case .stdin(let stdin) = entry.input else { return nil }
                return (stdin.offset, stdin.eof, entry.blob ?? Data())
            }
        }
    }
}

/// C5 §8.19: stdin the grantor does not hold is sent again from where it says it stands.
@Suite("Workspace leases: stdin the grantor does not hold is sent again", .serialized, .timeLimit(.minutes(1)))
struct HydrangeaLeaseStdinResendTests {
    private func process(_ log: LeaseInputLog) -> HydrangeaLeaseRemoteProcess {
        HydrangeaLeaseRemoteProcess(
            leaseID: UUID(), execID: UUID(), send: { input, blob in log.add(input, blob) })
    }

    @Test("a position short of what was sent sends the rest again, from the exact byte, and the end of stdin")
    func resendsFromThePosition() async throws {
        let log = LeaseInputLog()
        let remote = process(log)
        try remote.writeBytes(Data("hello ".utf8))      // 0..<6
        try remote.writeBytes(Data("big\u{0}".utf8))     // 6..<10
        try remote.writeBytes(Data("world".utf8))        // 10..<15
        remote.closeStdin()                             // eof at 15
        #expect(await leaseEventually { log.count == 4 })

        // The grantor holds 8 bytes: "hello big"'s first 8 ("hello bi"), mid-chunk.
        remote.grantorHoldsStdin(through: 8, closed: false)
        #expect(await leaseEventually { log.count == 4 + 3 })
        let again = Array(log.stdin.dropFirst(4))
        #expect(again.map(\.offset) == [8, 10, 15])
        // h3-sdk-fix-7 (class T): the wait above only records its failure; an index past the end ends the test process.
        guard again.count >= 3 else {
            Issue.record("only \(again.count) of the 3 resent inputs arrived (h3-sdk-fix-7: index after a wait)")
            return
        }
        #expect(again[0].bytes == Data("g\u{0}".utf8))
        #expect(again[1].bytes == Data("world".utf8))
        #expect(again[2].eof && again[2].bytes.isEmpty)
    }

    @Test("a position that is everything sent sends nothing; only the end of stdin is missing, only that is sent")
    func nothingMissing() async throws {
        let log = LeaseInputLog()
        let remote = process(log)
        try remote.writeBytes(Data("abc".utf8))
        #expect(await leaseEventually { log.count == 1 })
        remote.grantorHoldsStdin(through: 3, closed: false)
        try await Task.sleep(for: .milliseconds(100))
        #expect(log.count == 1, "the grantor holds it all and stdin is still open")

        remote.closeStdin()
        #expect(await leaseEventually { log.count == 2 })
        remote.grantorHoldsStdin(through: 3, closed: false)
        #expect(await leaseEventually { log.count == 3 })
        let last = try #require(log.stdin.last)
        #expect(last.offset == 3 && last.eof && last.bytes.isEmpty)

        // Closed on the grantor: what was kept is freed, and nothing more is sent.
        remote.grantorHoldsStdin(through: 3, closed: true)
        remote.grantorHoldsStdin(through: 0, closed: true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(log.count == 3)
    }

    @Test("a held position frees what it covers: a later short position does not send it again")
    func heldBytesAreFreed() async throws {
        let log = LeaseInputLog()
        let remote = process(log)
        try remote.writeBytes(Data("one".utf8))
        try remote.writeBytes(Data("two".utf8))
        #expect(await leaseEventually { log.count == 2 })
        remote.grantorHoldsStdin(through: 3, closed: false)      // the first chunk is held
        #expect(await leaseEventually { log.count == 3 })        // the second is sent again
        remote.grantorHoldsStdin(through: 0, closed: false)      // a stale, lower position
        #expect(await leaseEventually { log.count == 4 })
        // h3-sdk-fix-7 (class T): the wait above only records its failure; an index past the end ends the test process.
        let sentStdin = log.stdin
        guard sentStdin.count >= 4 else {
            Issue.record("only \(sentStdin.count) of the 4 stdin inputs arrived (h3-sdk-fix-7: index after a wait)")
            return
        }
        #expect(sentStdin[3].offset == 3, "the freed chunk is not sent again, whatever the position says")
        #expect(sentStdin[3].bytes == Data("two".utf8))
    }
}

/// Bytes a test has read so far, observable while the stream is still open.
final class LeaseByteSink: @unchecked Sendable {
    private let lock = NSLock()
    private var all = Data()
    var data: Data { lock.withLock { all } }
    var count: Int { lock.withLock { all.count } }
    func add(_ chunk: Data) { lock.withLock { all.append(chunk) } }
}

/// C5 §8.19 on the fake mesh: output and stdin cross the lease as the bytes the command wrote and
/// the tool wrote, with no newline split, added or joined at either end, and the offsets are byte
/// offsets through a resync and a reconnect.
@Suite("Workspace leases: byte-exact output and stdin", .serialized, .timeLimit(.minutes(2)))
struct HydrangeaLeaseByteStreamTests {
    typealias F = LeaseNodeFixtures

    /// Bytes a line-based layer would have mangled: a NUL, CRLF, lone CRs, an empty line, and no
    /// final newline.
    private static let awkward = Data([
        0x61, 0x00, 0x62, 0x0D, 0x0A, 0x63, 0x0D, 0x0D, 0x0A, 0x0A, 0x00, 0x64, 0xFF, 0x65,
    ])

    private func random(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }

    /// Everything the stream delivers, until it ends.
    private func drain(_ stream: AsyncThrowingStream<Data, Error>) -> Task<Data, Never> {
        Task {
            var all = Data()
            do { for try await chunk in stream { all.append(chunk) } } catch {}
            return all
        }
    }

    private func started(byteStreams: Bool = true) async throws -> (mesh: LeaseTestMesh, borrower: HydrangeaLeaseBorrower, grantor: HydrangeaLeaseGrantor,
        lease: MeshWorkspaceLease, handle: any ProcessHandle, process: FakeLeaseProcess, execID: UUID)
    {
        let mesh = try await LeaseTestMesh.make(serving: FakeLeaseServing(byteStreams: byteStreams))
        let client = try await mesh.connect()
        let borrower = mesh.borrower(over: client)
        let grantor = try await mesh.grantor()
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        let request = F.exec(lease.id)
        let handle = try await borrower.exec(request)
        #expect(await leaseEventually { mesh.serving.processes.count == 1 })
        let process = try #require(mesh.serving.processes.first)
        return (mesh, borrower, grantor, lease, handle, process, request.execID)
    }

    // MARK: - Output

    @Test("Output with no newline, a NUL, CRLF and an empty line arrives byte for byte on both streams")
    func outputIsByteExact() async throws {
        let run = try await started()
        defer { Task { await run.mesh.stop() } }
        let out = drain(run.handle.stdoutBytes)
        let err = drain(run.handle.stderrBytes)
        #expect(run.process.hasByteStreams)

        // Pieces cut mid-line and mid-CRLF.
        run.process.writeRaw(Data(Self.awkward.prefix(2)))
        run.process.writeRaw(Data(Self.awkward.dropFirst(2).prefix(3)))
        run.process.writeRaw(Data("err".utf8) + Data([0x00]), stream: .stderr)
        run.process.writeRaw(Data(Self.awkward.dropFirst(5)))
        run.process.finish(0)
        #expect(await out.value == Self.awkward)
        #expect(await err.value == Data("err".utf8) + Data([0x00]))
        #expect(await run.handle.wait() == 0)
        await run.borrower.stop()
    }

    @Test("The line port over the borrower's bytes splits at LF only, keeps a CR, and delivers the tail")
    func lineAdapterAtTheBorrower() async throws {
        let run = try await started()
        defer { Task { await run.mesh.stop() } }
        let lines = Task {
            var lines: [Data] = []
            do { for try await line in run.handle.stdoutLines { lines.append(line) } } catch {}
            return lines
        }
        run.process.writeRaw(Data("a\r\nb\u{0}\n\ntail".utf8))
        run.process.finish(0)
        #expect(await lines.value == [Data("a\r".utf8), Data("b\u{0}".utf8), Data(), Data("tail".utf8)])
        await run.borrower.stop()
    }

    @Test("A resync between two halves of a line loses nothing and joins nothing: the bytes are one stream")
    func resyncMidLine() async throws {
        let run = try await started()
        defer { Task { await run.mesh.stop() } }
        let seen = LeaseByteSink()
        let out = Task {
            do { for try await chunk in run.handle.stdoutBytes { seen.add(chunk) } } catch {}
        }
        run.process.writeRaw(Data("abc".utf8))
        #expect(await leaseEventually { seen.count == 3 })
        let channel = try #require(await run.grantor.channelID(of: F.borrowerID))
        await run.grantor.resync(borrower: F.borrowerID, channel: channel)
        run.process.writeRaw(Data("def\n".utf8))
        run.process.writeRaw(Data("gh".utf8))
        await run.grantor.resync(borrower: F.borrowerID, channel: channel)
        run.process.finish(0)
        await out.value
        #expect(seen.data == Data("abcdef\ngh".utf8))
        await run.borrower.stop()
    }

    @Test("Several megabytes of output survive repeated resyncs byte for byte")
    func multiMegabyteOutputWithResyncs() async throws {
        let run = try await started()
        defer { Task { await run.mesh.stop() } }
        let payload = random(3 * 1024 * 1024 + 5)
        let out = drain(run.handle.stdoutBytes)
        var offset = 0
        var piece = 1
        while offset < payload.count {
            let end = min(offset + 700_001, payload.count)
            run.process.writeRaw(Data(payload[offset..<end]))
            offset = end
            piece += 1
            if let channel = await run.grantor.channelID(of: F.borrowerID) {
                await run.grantor.resync(borrower: F.borrowerID, channel: channel)
            }
        }
        run.process.finish(0)
        let received = await out.value
        #expect(received.count == payload.count)
        #expect(received == payload)
        #expect(await leaseEventually {
            await run.grantor.bufferedBytes(leaseID: run.lease.id, execID: run.execID) == 0
        })
        await run.borrower.stop()
    }

    @Test("A single chunk larger than the grantor's 8 MiB ring is fed through as the borrower acknowledges")
    func chunkLargerThanTheRing() async throws {
        let run = try await started()
        defer { Task { await run.mesh.stop() } }
        let size = 9 * 1024 * 1024 + 3
        let payload = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ ($0 >> 9)) })
        let out = drain(run.handle.stdoutBytes)
        run.process.writeRaw(payload)
        run.process.writeRaw(Data("end".utf8))
        run.process.finish(0)
        let received = await out.value
        #expect(received.count == size + 3)
        #expect(received == payload + Data("end".utf8))
        #expect(await run.handle.wait() == 0)
        await run.borrower.stop()
    }

    @Test("A command that writes then exits delivers its whole tail before the exit completes")
    func streamCloseDeliversTheTail() async throws {
        let run = try await started()
        defer { Task { await run.mesh.stop() } }
        let out = drain(run.handle.stdoutBytes)
        run.process.writeRaw(Data("no newline at the end".utf8))
        run.process.finish(9)
        #expect(await run.handle.wait() == 9)
        #expect(await out.value == Data("no newline at the end".utf8))
        await run.borrower.stop()
    }

    // MARK: - Stdin

    @Test("Stdin written in pieces, without newlines, with a NUL and CRLF, reaches the command exactly, then EOF")
    func stdinIsByteExact() async throws {
        let run = try await started()
        defer { Task { await run.mesh.stop() } }
        var expected = Data()
        for piece in [Data("no newline".utf8), Data([0x00, 0x0D]), Data([0x0A]), Data(), Data("tail".utf8)] {
            try run.handle.writeBytes(piece)
            expected.append(piece)
        }
        try run.handle.writeLine(Data("line".utf8))
        expected.append(Data("line\n".utf8))
        run.handle.closeStdin()
        let wanted = expected
        #expect(await leaseEventually { run.process.receivedBytes == wanted && run.process.receivedEOF })
        #expect(run.process.received.isEmpty, "a byte-native command is never written a line: the line API's newline travels as a byte")
        run.process.finish(0)
        #expect(await run.handle.wait() == 0)
        await run.borrower.stop()
    }

    @Test("Several megabytes of stdin cross in input-sized chunks and arrive exactly")
    func multiMegabyteStdin() async throws {
        let run = try await started()
        defer { Task { await run.mesh.stop() } }
        let payload = random(2 * 1024 * 1024 + 11)
        try run.handle.writeBytes(payload)
        run.handle.closeStdin()
        #expect(await leaseEventually(timeout: .seconds(30)) {
            run.process.receivedBytes.count == payload.count && run.process.receivedEOF
        })
        #expect(run.process.receivedBytes == payload)
        #expect(await run.grantor.isAttached(F.borrowerID), "no input was over the live view's limit")
        run.process.finish(0)
        #expect(await run.handle.wait() == 0)
        await run.borrower.stop()
    }

    @Test("A line-only command still gets stdin as whole lines, a fragment held for its newline")
    func lineOnlyCommandKeepsLineStdin() async throws {
        let run = try await started(byteStreams: false)
        defer { Task { await run.mesh.stop() } }
        #expect(!run.process.hasByteStreams)
        try run.handle.writeBytes(Data("one\ntw".utf8))
        #expect(await leaseEventually { run.process.received == [Data("one".utf8)] })
        try run.handle.writeBytes(Data("o\nthree".utf8))
        #expect(await leaseEventually { run.process.received == [Data("one".utf8), Data("two".utf8)] })
        run.handle.closeStdin()
        #expect(await leaseEventually {
            run.process.received == [Data("one".utf8), Data("two".utf8), Data("three".utf8)]
                && run.process.receivedEOF
        })
        run.process.finish(0)
        #expect(await run.handle.wait() == 0)
        await run.borrower.stop()
    }

    @Test("A line-only command's output keeps its newlines in the borrower's byte view")
    func lineOnlyCommandOutput() async throws {
        let run = try await started(byteStreams: false)
        defer { Task { await run.mesh.stop() } }
        let out = drain(run.handle.stdoutBytes)
        run.process.write("one")
        run.process.write("")
        run.process.write("two")
        run.process.finish(0)
        #expect(await out.value == Data("one\n\ntwo\n".utf8))
        await run.borrower.stop()
    }

    // MARK: - Reconnect

    @Test("Stdin written as the connection drops is not lost, and what follows it is not refused as a gap")
    func stdinWrittenAsTheConnectionDrops() async throws {
        let mesh = try await LeaseTestMesh.make(serving: FakeLeaseServing(byteStreams: true))
        defer { Task { await mesh.stop() } }
        let first = try await mesh.connect()
        let box = LeaseClientBox(first)
        let borrower = mesh.borrower(via: box)
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        let handle = try await borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { mesh.serving.processes.count == 1 })
        let process = try #require(mesh.serving.processes.first)
        try handle.writeBytes(Data("in-1".utf8))
        #expect(await leaseEventually { process.receivedBytes == Data("in-1".utf8) })

        let second = try await mesh.reconnect()
        box.set(second)
        await first.disconnect()
        try handle.writeBytes(Data("in-2".utf8))        // may go to the dead view
        try await Task.sleep(for: .seconds(1))
        try handle.writeBytes(Data("in-3".utf8))        // would be a gap if in-2 were missing
        handle.closeStdin()
        #expect(await leaseEventually {
            process.receivedBytes == Data("in-1in-2in-3".utf8) && process.receivedEOF
        })
        process.finish(0)
        #expect(await handle.wait() == 0)
        await borrower.stop()
    }

    @Test("After a dropped connection output and stdin resume at the exact byte offsets")
    func reconnectResumesAtExactOffsets() async throws {
        let mesh = try await LeaseTestMesh.make(serving: FakeLeaseServing(byteStreams: true))
        defer { Task { await mesh.stop() } }
        let first = try await mesh.connect()
        let box = LeaseClientBox(first)
        let borrower = mesh.borrower(via: box)
        let grantor = try await mesh.grantor()
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        let request = F.exec(lease.id)
        let handle = try await borrower.exec(request)
        #expect(await leaseEventually { mesh.serving.processes.count == 1 })
        let process = try #require(mesh.serving.processes.first)
        let out = drain(handle.stdoutBytes)

        let before = Data("before\u{0}\r\n".utf8) + random(5_000)
        let during = random(300_000) + Data("mid-line, no newline".utf8)
        let after = random(40_000)
        var stdin = Data()

        process.writeRaw(before)
        try handle.writeBytes(Data("in-1".utf8))
        stdin.append(Data("in-1".utf8))
        let firstStdin = stdin
        #expect(await leaseEventually { process.receivedBytes == firstStdin })

        // The connection drops; output and stdin go on across it.
        let second = try await mesh.reconnect()
        box.set(second)
        await first.disconnect()
        process.writeRaw(during)
        // Stdin written at the instant the connection drops may go nowhere: the grantor's heartbeat
        // on the re-opened view reports what it holds, and the borrower sends the rest again.
        try handle.writeBytes(Data([0x00, 0x0D, 0x0A]))
        stdin.append(Data([0x00, 0x0D, 0x0A]))
        #expect(await leaseEventually { box.resumes.count == 2 })
        process.writeRaw(after)
        try handle.writeBytes(Data("in-2".utf8))
        stdin.append(Data("in-2".utf8))
        handle.closeStdin()
        // The command exits only after it has read its stdin (a finished command takes no more).
        // A heartbeat on the virtual clock repairs whatever the dropped view swallowed.
        let allStdin = stdin
        for _ in 0..<8 where !(process.receivedBytes == allStdin && process.receivedEOF) {
            await mesh.advance(by: 6, armed: 1)
            _ = await leaseEventually(timeout: .milliseconds(300)) {
                process.receivedBytes == allStdin && process.receivedEOF
            }
        }
        #expect(process.receivedBytes == allStdin)
        #expect(process.receivedEOF)
        process.finish(0)

        let expected = before + during + after
        let received = await out.value
        #expect(received.count == expected.count)
        #expect(received == expected, "every byte once, in order, none added")
        #expect(await handle.wait() == 0)
        // The final position acknowledged is the stream's exact byte length.
        #expect(await leaseEventually {
            await grantor.bufferedBytes(leaseID: lease.id, execID: request.execID) == 0
        })
        await borrower.stop()
    }
}
