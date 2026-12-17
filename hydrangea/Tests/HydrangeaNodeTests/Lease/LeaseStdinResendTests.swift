import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

// OPT-0.7.1: a heartbeat sends again only the stdin the grantor may really have lost, and the
// grantor closes stdin only once every byte before the EOF is in. Since fix round 7 (F1) "may have
// lost" is: sent on an earlier channel or whose send failed (everything from it, once); on the
// live channel, a probe (at most 4 KiB) at a cursor that stands still, and everything from the
// cursor once when the cursor stops exactly at a probe's end. The invariant under test: no stdin
// byte is lost, and none reaches the command twice, across heartbeats, reconnects, resumes and EOF.
// Every clock here is one the test moves; no test waits on wall-clock time for its outcome.
// `StdinFIFOLink` (below) is the realistic link the re-send rule is checked against: one in-order
// queue at a rate in bytes per second of test clock, as the transport behaves.

/// A clock the test moves by hand: wall time (`now`) and monotonic time (`instant`). `advance` is
/// time passing, on both; `step` is the wall clock set to another time (NTP, a user, a VM guest
/// resumed), which the monotonic clock does not see.
final class StdinTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = LeaseNodeFixtures.t0
    private let origin = ContinuousClock.now
    private var elapsed: TimeInterval = 0
    func now() -> Date { lock.withLock { current } }
    func instant() -> ContinuousClock.Instant { lock.withLock { origin + .seconds(elapsed) } }
    func advance(_ seconds: TimeInterval) {
        lock.withLock {
            current += seconds
            elapsed += seconds
        }
    }
    func step(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
}

/// What one remote process handed to its transport, in order.
final class StdinSendLog: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [(input: WorkspaceLeaseInput, blob: Data?)] = []
    /// A test that sends many large chunks again counts them and keeps no bytes.
    private let keepsBlobs: Bool
    init(keepsBlobs: Bool = true) { self.keepsBlobs = keepsBlobs }
    @discardableResult
    func add(_ input: WorkspaceLeaseInput, _ blob: Data?) -> UInt64? {
        lock.withLock {
            all.append((input, keepsBlobs ? blob : nil))
            return UInt64(all.count)
        }
    }
    var count: Int { lock.withLock { all.count } }
    /// The input seq (`add`'s answer) of the first / the last stdin input at `offset`.
    func seq(ofOffset offset: UInt64, eof: Bool) -> UInt64? {
        lock.withLock { all.firstIndex { Self.isStdin($0.input, offset, eof) }.map { UInt64($0 + 1) } }
    }
    func lastSeq(ofOffset offset: UInt64, eof: Bool) -> UInt64? {
        lock.withLock { all.lastIndex { Self.isStdin($0.input, offset, eof) }.map { UInt64($0 + 1) } }
    }
    private static func isStdin(_ input: WorkspaceLeaseInput, _ offset: UInt64, _ eof: Bool) -> Bool {
        guard case .stdin(let stdin) = input else { return false }
        return stdin.offset == offset && stdin.eof == eof
    }
    var signals: Int {
        lock.withLock { all.filter { if case .signal = $0.input { return true } else { return false } }.count }
    }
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

/// The link between a remote process and the real grantor, with a fate per copy: delivered at
/// once, held in flight (a slow link) until the test releases it, lost (the connection dropped
/// under it; the send itself "succeeded"), or refused (the send throws).
final class StdinLink: @unchecked Sendable {
    enum Fate { case deliver, hold, lose, fail }
    struct Failed: Error {}

    private let lock = NSLock()
    private let grantor: HydrangeaLeaseGrantor
    private var copies: [String: Int] = [:]
    private var flight: [(WorkspaceLeaseInput, Data?)] = []
    private var handed = 0
    private var signals = 0
    /// The fate of the n-th copy (1-based) of the input at `offset` (EOF or not).
    var fate: @Sendable (_ offset: UInt64, _ eof: Bool, _ copy: Int) -> Fate = { _, _, _ in .deliver }

    init(grantor: HydrangeaLeaseGrantor) { self.grantor = grantor }

    /// Inputs handed to the link so far, whatever their fate.
    var handedCount: Int { lock.withLock { handed } }
    var inFlight: Int { lock.withLock { flight.count } }
    /// Signals handed to the link so far (the tests' end-of-queue markers).
    var signalCount: Int { lock.withLock { signals } }

    /// Returns no input seq: this link never answers with a refusal frame.
    @discardableResult
    func send(_ input: WorkspaceLeaseInput, _ blob: Data?) async throws -> UInt64? {
        let decided = lock.withLock { () -> Fate in
            handed += 1
            guard case .stdin(let stdin) = input else {
                signals += 1
                return .deliver
            }
            let key = "\(stdin.offset)/\(stdin.eof)"
            copies[key, default: 0] += 1
            let fate = self.fate(stdin.offset, stdin.eof, copies[key]!)
            if fate == .hold { flight.append((input, blob)) }
            return fate
        }
        switch decided {
        case .deliver: await grantor.receive(input, blob: blob, from: LeaseNodeFixtures.borrowerID)
        case .hold, .lose: return nil
        case .fail: throw Failed()
        }
        return nil
    }

    /// Deliver the oldest copy in flight, as a slow link carries one chunk at a time.
    func landNext() async {
        let next = lock.withLock { () -> (WorkspaceLeaseInput, Data?)? in
            flight.isEmpty ? nil : flight.removeFirst()
        }
        if let (input, blob) = next {
            await grantor.receive(input, blob: blob, from: LeaseNodeFixtures.borrowerID)
        }
    }

    /// Deliver what is in flight, in order (or newest first), as a slow link finally does.
    func land(reversed: Bool = false) async {
        let landing = lock.withLock { () -> [(WorkspaceLeaseInput, Data?)] in
            defer { flight = [] }
            return reversed ? flight.reversed() : flight
        }
        for (input, blob) in landing {
            await grantor.receive(input, blob: blob, from: LeaseNodeFixtures.borrowerID)
        }
    }
}

/// A byte-native command that counts how often its stdin was closed.
final class CloseCountingProcess: ProcessHandle, @unchecked Sendable {
    let inner: FakeLeaseProcess
    private let lock = NSLock()
    private var closes = 0
    init(_ inner: FakeLeaseProcess) { self.inner = inner }

    var closeCount: Int { lock.withLock { closes } }
    var stdoutLines: AsyncThrowingStream<Data, Error> { inner.stdoutLines }
    var stderrLines: AsyncThrowingStream<Data, Error> { inner.stderrLines }
    var hasByteStreams: Bool { inner.hasByteStreams }
    var stdoutBytes: AsyncThrowingStream<Data, Error> { inner.stdoutBytes }
    var stderrBytes: AsyncThrowingStream<Data, Error> { inner.stderrBytes }
    var processID: Int32 { inner.processID }
    func writeLine(_ data: Data) throws { try inner.writeLine(data) }
    func writeBytes(_ data: Data) throws { try inner.writeBytes(data) }
    func closeStdin() {
        lock.withLock { closes += 1 }
        inner.closeStdin()
    }
    func sendSignal(_ sig: Int32) { inner.sendSignal(sig) }
    func wait() async -> Int32 { await inner.wait() }
}

/// The grantor's serving port, whose commands count their stdin closes.
final class CloseCountingServing: WorkspaceLeaseServing, @unchecked Sendable {
    let base = FakeLeaseServing(byteStreams: true)
    private let lock = NSLock()
    private var started: [CloseCountingProcess] = []
    var processes: [CloseCountingProcess] { lock.withLock { started } }

    var leasableClasses: Set<WorkspaceClass> { get async { await base.leasableClasses } }
    func acquire(_ offer: WorkspaceLeaseOffer, adopting: WorkspaceLease?) async throws
        -> (lease: WorkspaceLease, resolution: WorkspaceLeaseResolution)
    {
        try await base.acquire(offer, adopting: adopting)
    }
    func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        let inner = try await base.exec(exec, in: lease)
        guard let fake = inner as? FakeLeaseProcess else { throw LeaseTestFailure("not a fake process") }
        let process = CloseCountingProcess(fake)
        lock.withLock { started.append(process) }
        return process
    }
    func release(_ lease: WorkspaceLease) async { await base.release(lease) }
}

@Suite("Workspace leases: stdin is sent again only when it may be lost (OPT-0.7.1)", .serialized,
    .timeLimit(.minutes(10)))
struct LeaseStdinResendTests {
    typealias F = LeaseNodeFixtures

    // MARK: - The resend rule, on a recorded transport

    private func remote(_ log: StdinSendLog, _ clock: StdinTestClock) -> HydrangeaLeaseRemoteProcess {
        HydrangeaLeaseRemoteProcess(
            leaseID: UUID(), execID: UUID(), send: { input, blob in log.add(input, blob) },
            now: { clock.now() }, monotonic: { clock.instant() })
    }

    /// Everything queued before this point has been handed over: a signal queued now is handed
    /// over after it (one queue, in order).
    private func settle(_ remote: HydrangeaLeaseRemoteProcess, _ log: StdinSendLog) async -> Bool {
        let before = log.signals
        remote.sendSignal(0)
        return await leaseEventually { log.signals == before + 1 }
    }

    @Test("A heartbeat that reports a lower offset for stdin sent a moment ago sends none of it again")
    func aNormalHeartbeatResendsNoStdin() async throws {
        let log = StdinSendLog()
        let clock = StdinTestClock()
        let remote = remote(log, clock)
        try remote.writeBytes(Data("hello ".utf8))      // 0..<6
        try remote.writeBytes(Data("big\u{0}".utf8))    // 6..<10
        remote.closeStdin()                            // eof at 10
        #expect(await settle(remote, log))
        #expect(log.stdin.count == 3)

        // The grantor computed its heartbeat before these arrived: 0, then 6, then 10 open.
        clock.advance(0.1)
        remote.grantorHoldsStdin(through: 0, closed: false)
        remote.grantorHoldsStdin(through: 6, closed: false)
        remote.grantorHoldsStdin(through: 10, closed: false)
        #expect(await settle(remote, log))
        #expect(log.stdin.count == 3, "no stdin is sent again: nothing stood still")
    }

    @Test("On the live channel a cursor that stands still gets a probe of at most 4 KiB, with backoff, never the retained window (fix round 7)")
    func aStandingCursorIsProbedNotFlooded() async throws {
        let log = StdinSendLog()
        let clock = StdinTestClock()
        let remote = remote(log, clock)
        let c = Self.chunk
        let payload = pattern(2 * 1024 * 1024)          // 8 chunks
        try remote.writeBytes(payload)
        remote.closeStdin()
        #expect(await settle(remote, log))
        #expect(log.stdin.count == 9)
        func beat(_ seconds: TimeInterval, _ cursor: UInt64) async -> [(offset: UInt64, eof: Bool, bytes: Data)] {
            let before = log.stdin.count
            clock.advance(seconds)
            remote.grantorHoldsStdin(through: cursor, closed: false)
            _ = await settle(remote, log)
            return Array(log.stdin.dropFirst(before))
        }
        // The cursor reaches chunk 1 and stays there (the rest in flight, or lost).
        #expect(await beat(5, c).isEmpty, "a cursor that just moved is not standing still")
        let probe = await beat(5, c)
        #expect(probe.count == 1, "one probe, not the seven chunks and the EOF the cursor has not passed")
        #expect(probe.first.map { $0.offset == c && !$0.eof && $0.bytes.count == HydrangeaLeaseRemoteProcess.probeBytes } == true)
        #expect(probe.first.map { sameBytes($0.bytes, Data(payload[Int(c)..<Int(c) + 4096])) } == true)
        #expect(await beat(5, c).isEmpty, "5 s after a probe: the backoff (10 s) holds the next")
        #expect(await beat(5, c).count == 1, "10 s after the first probe: the second")
        #expect(await beat(10, c).isEmpty, "the backoff doubles: 20 s")
        #expect(await beat(10, c).count == 1)
        // The cursor moves on by a whole chunk (the probe was a duplicate): nothing is sent.
        #expect(await beat(5, 2 * c).isEmpty)
        // Closed on the grantor: everything is freed and nothing more is ever sent.
        remote.grantorHoldsStdin(through: 8 * c, closed: true)
        #expect(await beat(60, 0).isEmpty)
        #expect(await beat(60, 0).isEmpty)
    }

    @Test("A cursor that stops exactly at a probe's end proves the loss: everything retained from it goes once, then the EOF (fix round 7)")
    func aCursorAtAProbesEndSendsTheRestOnce() async throws {
        let log = StdinSendLog()
        let clock = StdinTestClock()
        let remote = remote(log, clock)
        let c = Self.chunk
        let payload = pattern(1024 * 1024)              // 4 chunks
        try remote.writeBytes(payload)
        remote.closeStdin()
        #expect(await settle(remote, log))
        let sent = log.stdin.count
        for _ in 0..<2 {
            clock.advance(5)
            remote.grantorHoldsStdin(through: c, closed: false)
        }
        #expect(await settle(remote, log))
        #expect(log.stdin.count == sent + 1, "the probe")
        let probeEnd = c + UInt64(HydrangeaLeaseRemoteProcess.probeBytes)
        clock.advance(5)
        remote.grantorHoldsStdin(through: probeEnd, closed: false)
        #expect(await settle(remote, log))
        let again = Array(log.stdin.dropFirst(sent + 1))
        #expect(again.map(\.offset) == [probeEnd, 2 * c, 3 * c, 4 * c])
        #expect(again.last?.eof == true)
        #expect(again.first.map { sameBytes($0.bytes, Data(payload[Int(probeEnd)..<Int(2 * c)])) } == true)
        // Once: the same report a second later sends nothing more.
        clock.advance(1)
        remote.grantorHoldsStdin(through: probeEnd, closed: false)
        #expect(await settle(remote, log))
        #expect(log.stdin.count == sent + 1 + again.count)
        #expect(!remote.isComplete)
    }

    @Test("After the channel is re-opened, everything unheld is sent again at the first heartbeat")
    func aReopenedChannelResendsEverythingUnheld() async throws {
        let log = StdinSendLog()
        let clock = StdinTestClock()
        let remote = remote(log, clock)
        try remote.writeBytes(Data("abc".utf8))
        try remote.writeBytes(Data("def".utf8))
        remote.closeStdin()
        #expect(await settle(remote, log))
        remote.channelReopened()
        remote.grantorHoldsStdin(through: 3, closed: false)
        #expect(await settle(remote, log))
        let again = Array(log.stdin.dropFirst(3))
        #expect(again.map(\.offset) == [3, 6])
        #expect(again.last?.eof == true)
    }

    @Test("A send that failed is sent again at the next heartbeat, without waiting")
    func aFailedSendIsResentAtOnce() async throws {
        let log = StdinSendLog()
        let clock = StdinTestClock()
        let attempts = StdinSendLog()
        let remote = HydrangeaLeaseRemoteProcess(
            leaseID: UUID(), execID: UUID(),
            send: { input, blob in
                attempts.add(input, blob)
                if case .stdin(let stdin) = input, stdin.offset == 3, attempts.stdin.count == 2 {
                    throw StdinLink.Failed()
                }
                return log.add(input, blob)
            }, now: { clock.now() }, monotonic: { clock.instant() })
        try remote.writeBytes(Data("abc".utf8))
        try remote.writeBytes(Data("def".utf8))      // its first send fails
        #expect(await settle(remote, log))
        #expect(log.stdin.map(\.offset) == [0])
        remote.grantorHoldsStdin(through: 3, closed: false)
        #expect(await settle(remote, log))
        #expect(log.stdin.map(\.offset) == [0, 3])
    }

    // MARK: - Adversarial orderings against the real grantor's de-duplication

    private struct Rig {
        let mesh: LeaseTestMesh
        let borrower: HydrangeaLeaseBorrower
        let serving: CloseCountingServing
        let command: CloseCountingProcess
        let link: StdinLink
        let clock: StdinTestClock
        let remote: HydrangeaLeaseRemoteProcess
        let grantor: HydrangeaLeaseGrantor

        /// The grantor's position, as its heartbeat would report it now (stage 1: bytes received
        /// into the command's writer), once the writer has written what it holds to the command.
        func held() async -> UInt64 {
            await stdinWriterSettles(grantor, remote)
            return await grantor.stdinState(leaseID: remote.leaseID, execID: remote.execID)?.received
                ?? UInt64(command.inner.receivedBytes.count)
        }
        /// The command's stdin was closed (the writer closes it once it wrote every byte).
        func closed() async -> Bool { await closeCount() > 0 }
        func closeCount() async -> Int {
            await stdinWriterSettles(grantor, remote)
            return command.closeCount
        }
        /// What the command has read from its stdin, once the writer settled.
        func bytes() async -> Data {
            await stdinWriterSettles(grantor, remote)
            return command.inner.receivedBytes
        }
        /// The grantor's heartbeat as it would carry this command's stdin now.
        func beat() async {
            let state = await grantor.stdinState(leaseID: remote.leaseID, execID: remote.execID)
            remote.grantorHoldsStdin(
                through: state?.received ?? UInt64(command.inner.receivedBytes.count),
                closed: state?.closed ?? (command.closeCount > 0))
        }
    }

    /// A lease and a running command on the real grantor; stdin reaches it from a remote process
    /// of the same command over `StdinLink`, so the test decides each copy's fate.
    private func rig() async throws -> Rig {
        let serving = CloseCountingServing()
        let mesh = try await LeaseTestMesh.make(runServing: serving)
        let client = try await mesh.connect()
        let borrower = mesh.borrower(over: client)
        let grantor = try await mesh.grantor()
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        let request = F.exec(lease.id)
        _ = try await borrower.exec(request)
        #expect(await leaseEventually { serving.processes.count == 1 })
        let command = try #require(serving.processes.first)
        let link = StdinLink(grantor: grantor)
        let clock = StdinTestClock()
        let remote = HydrangeaLeaseRemoteProcess(
            leaseID: lease.id, execID: request.execID,
            send: { input, blob in try await link.send(input, blob) }, now: { clock.now() },
            monotonic: { clock.instant() })
        return Rig(
            mesh: mesh, borrower: borrower, serving: serving, command: command, link: link,
            clock: clock, remote: remote, grantor: grantor)
    }

    private func finish(_ rig: Rig) async {
        rig.command.inner.finish(0)
        await rig.borrower.stop()
        await rig.mesh.stop()
    }

    /// Queue a signal behind everything and wait until the link has seen it (and so everything
    /// queued before it: one queue, in order).
    private func handed(_ rig: Rig) async -> Bool {
        let before = rig.link.signalCount
        rig.remote.sendSignal(0)
        return await leaseEventually { rig.link.signalCount > before }
    }

    @Test("An EOF that crosses a gap does not close stdin; once the gap is filled it closes, once")
    func anEOFAcrossAGapWaitsForTheMissingBytes() async throws {
        let rig = try await rig()
        // The second chunk is lost with the connection; the EOF behind it gets through.
        rig.link.fate = { offset, eof, copy in offset == 3 && !eof && copy == 1 ? .lose : .deliver }
        try rig.remote.writeBytes(Data("abc".utf8))
        try rig.remote.writeBytes(Data("def".utf8))
        rig.remote.closeStdin()
        #expect(await handed(rig))
        #expect(await leaseEventually { (await rig.bytes()) == Data("abc".utf8) })
        #expect(!(await rig.closed()), "stdin must stay open while a byte before the EOF is missing")

        // The heartbeats report 3, open: once the cursor has stood still a probe ("de") lands, and
        // the heartbeat that finds the cursor at its end sends the rest ("f") and the EOF once.
        for _ in 0..<4 {
            if await rig.closed() { break }
            rig.clock.advance(5)
            await rig.beat()
            #expect(await handed(rig))
        }
        #expect(await leaseEventually { await rig.closed() })
        #expect((await rig.bytes()) == Data("abcdef".utf8))
        #expect((await rig.closeCount()) == 1)

        // A duplicate EOF (and a duplicate chunk) after the close change nothing.
        rig.remote.channelReopened()
        rig.remote.grantorHoldsStdin(through: 3, closed: false)
        #expect(await handed(rig))
        #expect((await rig.bytes()) == Data("abcdef".utf8))
        #expect((await rig.closeCount()) == 1)
        await finish(rig)
    }

    @Test("EOF sent, the connection drops, the view resumes: no byte lost, none twice, closed once")
    func eofThenResume() async throws {
        let rig = try await rig()
        // Everything after the first chunk is lost with the old connection, EOF included.
        rig.link.fate = { offset, _, copy in offset >= 4 && copy == 1 ? .lose : .deliver }
        try rig.remote.writeBytes(Data("in-1".utf8))
        try rig.remote.writeBytes(Data("in-2".utf8))
        rig.remote.closeStdin()
        #expect(await handed(rig))
        #expect(await leaseEventually { await rig.held() == 4 })
        // The resumed view's first frame is a heartbeat; no time has passed.
        rig.remote.channelReopened()
        await rig.beat()
        #expect(await handed(rig))
        #expect(await leaseEventually { await rig.closed() })
        #expect((await rig.bytes()) == Data("in-1in-2".utf8))
        #expect((await rig.closeCount()) == 1)
        await finish(rig)
    }

    @Test("A reconnect in the middle of a chunk: what the grantor holds is skipped exactly, the rest once")
    func aReconnectMidChunk() async throws {
        let rig = try await rig()
        let payload = Data((0..<600_000).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ ($0 >> 11)) })
        // Three chunks (256 KiB, 256 KiB, the rest): the second is lost with the connection, the
        // third is held in flight across the reconnect and lands after the resend.
        let second = UInt64(HydrangeaLeaseRemoteProcess.maxStdinChunkBytes)
        let third = 2 * second
        rig.link.fate = { offset, _, copy in
            if offset == second && copy == 1 { return .lose }
            if offset == third && copy == 1 { return .hold }
            return .deliver
        }
        try rig.remote.writeBytes(payload)
        #expect(await handed(rig))
        #expect(await leaseEventually { await rig.held() == second })
        rig.remote.channelReopened()
        // A heartbeat computed mid-way: lower than what the grantor holds by now.
        rig.remote.grantorHoldsStdin(through: second - 1000, closed: false)
        #expect(await handed(rig))
        #expect(await leaseEventually { await rig.held() == UInt64(payload.count) })
        await rig.link.land()            // the old copy of the third chunk, late
        rig.remote.closeStdin()
        #expect(await handed(rig))
        #expect(await leaseEventually { await rig.closed() })
        #expect((await rig.bytes()) == payload, "every byte once, in order")
        #expect((await rig.closeCount()) == 1)
        await finish(rig)
    }

    @Test("A slow link: the resend fires while the first copy is still in flight; the command sees each byte once")
    func aSlowLinkNeverDuplicates() async throws {
        for reversed in [false, true] {
            let rig = try await rig()
            // Every first copy is held in flight; resends are delivered.
            rig.link.fate = { _, _, copy in copy == 1 ? .hold : .deliver }
            try rig.remote.writeBytes(Data("slow-".utf8))
            try rig.remote.writeBytes(Data("link".utf8))
            rig.remote.closeStdin()
            #expect(await handed(rig))
            #expect(rig.link.inFlight == 3)
            rig.clock.advance(0.1)
            let before = rig.link.handedCount
            rig.remote.grantorHoldsStdin(through: 0, closed: false)
            #expect(await handed(rig))
            #expect(rig.link.handedCount == before + 1, "young: only the marker signal, nothing sent twice")
            // Standing still: a probe ("slow") lands, then the rest goes once from its end. This
            // link holds the FIRST copy of every offset, so the go-back's piece from the probe's
            // end is held too and the cursor stands still again: probe, go-back, then the EOF
            // probed at the end (about seven heartbeats; bounded at ten).
            for _ in 0..<10 {
                if await rig.closed() { break }
                rig.clock.advance(5)
                await rig.beat()
                #expect(await handed(rig))
            }
            #expect(await leaseEventually { await rig.closed() })
            // The first copies land late, in order or newest first.
            await rig.link.land(reversed: reversed)
            #expect((await rig.bytes()) == Data("slow-link".utf8))
            #expect((await rig.closeCount()) == 1)
            await finish(rig)
        }
    }

    @Test("Stale heartbeats at every offset, long after the bytes arrived, never deliver a byte twice")
    func staleHeartbeatsNeverDuplicate() async throws {
        let rig = try await rig()
        let payload = Data("0123456789abcdef".utf8)
        for index in stride(from: 0, to: payload.count, by: 4) {
            try rig.remote.writeBytes(Data(payload[index..<(index + 4)]))
        }
        #expect(await handed(rig))
        #expect(await leaseEventually { await rig.held() == UInt64(payload.count) })
        for offset in [UInt64(0), 3, 4, 9, 15] {
            rig.clock.advance(1)
            rig.remote.grantorHoldsStdin(through: offset, closed: false)
            #expect(await handed(rig))
        }
        #expect((await rig.bytes()) == payload)
        await finish(rig)
    }

    // MARK: - End to end through the borrower and the mux

    @Test("Stdin written as the connection drops is not lost: the resumed view's heartbeat repairs it")
    func noStdinByteIsLostAcrossAReconnect() async throws {
        let serving = CloseCountingServing()
        let mesh = try await LeaseTestMesh.make(runServing: serving)
        let first = try await mesh.connect()
        let box = LeaseClientBox(first)
        let borrower = mesh.borrower(via: box)
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        let handle = try await borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { serving.processes.count == 1 })
        let command = try #require(serving.processes.first)
        try handle.writeBytes(Data("in-1".utf8))
        #expect(await leaseEventually { command.inner.receivedBytes == Data("in-1".utf8) })

        let second = try await mesh.reconnect()
        box.set(second)
        await first.disconnect()
        try handle.writeBytes(Data("in-2".utf8))        // may go to the dead view
        try handle.writeBytes(Data("in-3".utf8))        // a gap if in-2 went nowhere
        handle.closeStdin()                             // must not close across that gap
        let all = Data("in-1in-2in-3".utf8)
        for _ in 0..<8 where command.closeCount == 0 {
            await mesh.advance(by: 6, armed: 1)
            _ = await leaseEventually(timeout: .milliseconds(500)) { command.closeCount > 0 }
        }
        #expect(command.inner.receivedBytes == all)
        #expect(command.closeCount == 1)
        command.inner.finish(0)
        #expect(await handle.wait() == 0)
        await borrower.stop()
        await mesh.stop()
    }

    // MARK: - Round 4 (fix4): the retention bound (F3), the clock (F4), overflow (F6), overlap

    /// 20 MiB in 256 KiB chunks: 80 chunks, of which the retention bound (16 MiB) drops the first 16.
    private static let twentyMiB = 20 * 1024 * 1024
    private static let chunk = UInt64(HydrangeaLeaseRemoteProcess.maxStdinChunkBytes)

    /// Byte equality by `memcmp`: `Data ==` on 20 MiB takes minutes in a debug build.
    private func sameBytes(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        return a.withUnsafeBytes { left in
            b.withUnsafeBytes { right in
                guard let l = left.baseAddress, let r = right.baseAddress else { return true }
                return memcmp(l, r, a.count) == 0
            }
        }
    }

    /// `count` bytes of a repeating block whose length (a prime) divides no chunk size, so a lost,
    /// repeated or shifted chunk shows in an exact comparison. (A debug build maps 20 M elements
    /// far too slowly, so the block is built once and appended.)
    private func pattern(_ count: Int) -> Data {
        let block = Data((0..<65_521).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ ($0 >> 8)) })
        var data = Data(capacity: count + block.count)
        while data.count < count { data.append(block) }
        return Data(data.prefix(count))
    }

    @Test("20 MiB written, early chunks lost on a reconnect: the writer is told within one heartbeat, nothing more is sent")
    func lostStdinBeyondTheRetentionBoundFailsTheProcess() async throws {
        let rig = try await rig()
        let c = Self.chunk
        // Chunks 5...15 (all dropped from retention later) are lost with the old connection.
        rig.link.fate = { offset, eof, copy in
            !eof && offset >= 5 * c && offset < 16 * c && copy == 1 ? .lose : .deliver
        }
        let payload = pattern(Self.twentyMiB)
        try rig.remote.writeBytes(payload)
        #expect(await handed(rig))
        // The grantor holds chunks 0...4 and drops every later chunk as a gap.
        #expect(await rig.held() == 5 * c)
        #expect(!rig.remote.isComplete, "a dropped chunk is not a failure by itself: nothing needs it yet")

        // The reopened view's first frame is a heartbeat: the grantor's cursor is below the oldest
        // byte still retained (chunk 16), and the chunks that would fill the gap are gone.
        rig.remote.channelReopened()
        await rig.beat()
        #expect(rig.remote.isComplete, "failed within that one heartbeat")
        // (Bounded: without the failure, `wait()` and the stream below would never return.)
        guard rig.remote.isComplete else {
            await finish(rig)
            return
        }

        // What the writer sees: write throws, the streams end with the error, wait returns -1.
        #expect(throws: HydrangeaLeaseClientError.stdinLost) { try rig.remote.writeBytes(Data("more".utf8)) }
        do {
            for try await _ in rig.remote.stdoutBytes {}
            Issue.record("stdout ended without the error")
        } catch {
            #expect(error as? HydrangeaLeaseClientError == .stdinLost)
        }
        #expect(await rig.remote.wait() == -1)
        #expect(HydrangeaLeaseClientError.stdinLost.localizedDescription.contains("input stream"))

        // The command was stopped (SIGTERM reached it), and no stdin went out after the failure.
        #expect(await leaseEventually { rig.command.inner.receivedSignals.contains(SIGTERM) })
        let sent = rig.link.handedCount
        rig.remote.grantorHoldsStdin(through: await rig.held(), closed: false)
        rig.remote.channelReopened()
        rig.remote.closeStdin()
        try? await Task.sleep(for: .milliseconds(200))
        #expect(rig.link.handedCount == sent, "nothing is sent again, and no EOF")
        #expect(!(await rig.closed()))
        #expect(sameBytes((await rig.bytes()), Data(payload.prefix(Int(5 * c)))), "no byte after the gap")
        await finish(rig)
    }

    @Test("20 MiB written with nothing lost: every byte arrives once and stdin closes once")
    func twentyMiBWithNoLossIsDeliveredOnce() async throws {
        let rig = try await rig()
        let payload = pattern(Self.twentyMiB)
        try rig.remote.writeBytes(payload)
        rig.remote.closeStdin()
        #expect(await handed(rig))
        #expect(await leaseEventually { await rig.closed() })
        rig.clock.advance(1)
        await rig.beat()
        #expect(!rig.remote.isComplete)
        #expect(sameBytes((await rig.bytes()), payload))
        #expect((await rig.closeCount()) == 1)
        await finish(rig)
    }

    @Test("Dropped chunks that are still in flight are not a failure: they land, the rest is sent again, every byte once")
    func droppedChunksInFlightAreNotAFailure() async throws {
        let rig = try await rig()
        let c = Self.chunk
        // The first 16 chunks (the ones the bound drops) are held in flight on a slow link.
        rig.link.fate = { offset, eof, copy in !eof && offset < 16 * c && copy == 1 ? .hold : .deliver }
        let payload = pattern(Self.twentyMiB)
        try rig.remote.writeBytes(payload)
        rig.remote.closeStdin()
        #expect(await handed(rig))
        #expect(await rig.held() == 0)
        rig.clock.advance(1)       // older than the resend age, far younger than the failure grace
        rig.remote.grantorHoldsStdin(through: 0, closed: false)
        #expect(!rig.remote.isComplete, "the dropped chunks are in flight, not lost")
        #expect(await handed(rig))
        #expect(await rig.held() == 0)
        await rig.link.land()
        #expect(await rig.held() == 16 * c)
        // The grantor refused chunks 16...79 as a gap (this link reorders): once the cursor stands
        // still a probe lands, and the cursor at its end sends them again, once.
        for _ in 0..<6 {
            if await rig.closed() { break }
            rig.clock.advance(5)
            await rig.beat()
            #expect(!rig.remote.isComplete)
            #expect(await handed(rig))
        }
        #expect(await leaseEventually { await rig.closed() })
        #expect(sameBytes((await rig.bytes()), payload))
        #expect((await rig.closeCount()) == 1)
        #expect(!rig.remote.isComplete)
        await finish(rig)
    }

    @Test("A slow link that carries one dropped chunk per heartbeat for two minutes is never failed: every byte arrives once (P4-1)")
    func aSlowLinkCarryingTheDroppedChunksIsNotAFailure() async throws {
        let rig = try await rig()
        let c = Self.chunk
        // The first 16 chunks (the ones the retention bound drops) are in flight on a slow link: the
        // link delivers one of them per heartbeat, 7.5 s apart, 120 s in all. The oldest of them is
        // far past 30 s when the last lands, but the cursor rises at every heartbeat.
        rig.link.fate = { offset, eof, copy in !eof && offset < 16 * c && copy == 1 ? .hold : .deliver }
        let payload = pattern(Self.twentyMiB)
        try rig.remote.writeBytes(payload)
        rig.remote.closeStdin()
        #expect(await handed(rig))
        #expect(await rig.held() == 0)
        for beat in 1...16 {
            rig.clock.advance(7.5)
            await rig.link.landNext()
            #expect(await rig.held() == UInt64(beat) * c)
            await rig.beat()
            #expect(!rig.remote.isComplete, "heartbeat \(beat): the cursor is moving, the link is only slow")
            guard !rig.remote.isComplete else {
                await finish(rig)
                return
            }
            #expect(await handed(rig))
        }
        // The last dropped chunk landed; the retained rest (refused as a gap by this reordering
        // link) goes again once a probe at the standing cursor has proved it missing.
        for _ in 0..<6 {
            if await rig.closed() { break }
            rig.clock.advance(5)
            await rig.beat()
            #expect(!rig.remote.isComplete)
            #expect(await handed(rig))
        }
        #expect(await leaseEventually { await rig.closed() })
        #expect(!rig.remote.isComplete)
        #expect(sameBytes((await rig.bytes()), payload), "every byte, once, in order")
        #expect((await rig.closeCount()) == 1)
        await finish(rig)
    }

    @Test("A dropped chunk really lost on the live channel is found by the frozen cursor within one heartbeat of the grace")
    func aDroppedChunkLostOnTheLiveChannelIsFoundByTheFrozenCursor() async throws {
        let rig = try await rig()
        let c = Self.chunk
        // Chunk 5 (one the retention bound drops) is lost on the connection that stays up (refused
        // as busy, say): the grantor drops every chunk after it as a gap, so its cursor freezes.
        rig.link.fate = { offset, eof, copy in !eof && offset == 5 * c && copy == 1 ? .lose : .deliver }
        let payload = pattern(Self.twentyMiB)
        try rig.remote.writeBytes(payload)
        #expect(await handed(rig))
        #expect(await rig.held() == 5 * c)
        var failedAt: TimeInterval?
        for beat in 1...12 where failedAt == nil {
            rig.clock.advance(5)
            await rig.beat()
            if rig.remote.isComplete { failedAt = TimeInterval(beat * 5) }
            else { #expect(await handed(rig)) }   // the retained chunks, refused as a gap again
        }
        let bound = HydrangeaLeaseRemoteProcess.droppedChunkGrace + 5
        #expect(failedAt.map { $0 <= bound } == true, "failed within the grace and one heartbeat, not never")
        #expect(throws: HydrangeaLeaseClientError.stdinLost) { try rig.remote.writeBytes(Data("more".utf8)) }
        #expect(await leaseEventually { rig.command.inner.receivedSignals.contains(SIGTERM) })
        #expect(sameBytes((await rig.bytes()), Data(payload.prefix(Int(5 * c)))), "no byte after the gap")
        await finish(rig)
    }

    @Test("A dropped chunk the grantor never got, with the cursor standing still for the grace on the same channel, fails the process")
    func aDroppedChunkMissingOnTheLiveChannelFailsAfterTheGrace() async throws {
        let log = StdinSendLog(keepsBlobs: false)
        let clock = StdinTestClock()
        let remote = remote(log, clock)
        let c = Self.chunk
        try remote.writeBytes(pattern(Self.twentyMiB))
        #expect(await settle(remote, log))
        // Everything was handed over on this channel; the grantor's cursor stays at 0 (chunk 0 lost
        // on the same connection, for instance refused as busy). A heartbeat every 5 s: not lost
        // while the cursor has stood still for less than the grace, lost within one heartbeat of it.
        var failedAt: TimeInterval?
        for beat in 1...12 where failedAt == nil {
            clock.advance(5)
            remote.grantorHoldsStdin(through: 0, closed: false)
            if remote.isComplete { failedAt = TimeInterval(beat * 5) }
        }
        #expect(failedAt == HydrangeaLeaseRemoteProcess.droppedChunkGrace,
            "detected at the first heartbeat after the cursor stood still for the grace")
        #expect(log.stdin.count >= Int(UInt64(Self.twentyMiB) / c),
            "every chunk went out once; the retained ones may have been sent again")
        #expect(throws: HydrangeaLeaseClientError.stdinLost) { try remote.writeBytes(Data("x".utf8)) }
    }

    @Test("A silence of the heartbeats says nothing about the cursor: the timing starts again after it")
    func aHeartbeatAfterALongSilenceStartsTheTimingAgain() async throws {
        let log = StdinSendLog(keepsBlobs: false)
        let clock = StdinTestClock()
        let remote = remote(log, clock)
        try remote.writeBytes(pattern(Self.twentyMiB))
        #expect(await settle(remote, log))
        // The grantor was blocked (a command that reads nothing) for two minutes: the first
        // heartbeat after it still shows the old cursor, which proves nothing.
        clock.advance(120)
        remote.grantorHoldsStdin(through: 0, closed: false)
        #expect(!remote.isComplete)
        // The cursor then stands still for real: the grace counts from that heartbeat.
        for _ in 1...5 {
            clock.advance(5)
            remote.grantorHoldsStdin(through: 0, closed: false)
            #expect(!remote.isComplete)
        }
        clock.advance(5)
        remote.grantorHoldsStdin(through: 0, closed: false)
        #expect(remote.isComplete)
    }

    @Test("Every move of the cursor starts the grace again")
    func aMovingCursorResetsTheGrace() async throws {
        let log = StdinSendLog(keepsBlobs: false)
        let clock = StdinTestClock()
        let remote = remote(log, clock)
        let c = Self.chunk
        try remote.writeBytes(pattern(Self.twentyMiB))
        #expect(await settle(remote, log))
        // 25 s standing still, a move of one chunk, 25 s again, a move, 25 s: never 30 s without one.
        var cursor: UInt64 = 0
        for _ in 0..<3 {
            for _ in 1...5 {
                clock.advance(5)
                remote.grantorHoldsStdin(through: cursor, closed: false)
                #expect(!remote.isComplete)
            }
            cursor += c
            clock.advance(5)
            remote.grantorHoldsStdin(through: cursor, closed: false)
            #expect(!remote.isComplete)
        }
        // And then it stands still for the whole grace.
        for _ in 1...6 {
            clock.advance(5)
            remote.grantorHoldsStdin(through: cursor, closed: false)
        }
        #expect(remote.isComplete)
    }

    @Test("A dropped chunk whose own send failed is lost at the next heartbeat, whatever the cursor does")
    func aDroppedChunkWhoseSendFailedIsLostAtOnce() async throws {
        let log = StdinSendLog(keepsBlobs: false)
        let clock = StdinTestClock()
        let remote = HydrangeaLeaseRemoteProcess(
            leaseID: UUID(), execID: UUID(),
            send: { input, blob in
                if case .stdin(let stdin) = input, stdin.offset == 0, !stdin.eof { throw StdinLink.Failed() }
                return log.add(input, blob)
            }, now: { clock.now() }, monotonic: { clock.instant() })
        try remote.writeBytes(pattern(Self.twentyMiB))
        #expect(await settle(remote, log))
        remote.grantorHoldsStdin(through: 0, closed: false)
        #expect(remote.isComplete, "chunk 0 was never handed over and its bytes are gone")
    }

    @Test("A wall clock stepped back or forward while the dropped chunks are in flight does not fail the process (P4-2)")
    func aWallClockStepDoesNotFailAHealthyTransfer() async throws {
        for stepSeconds in [-60.0, 60.0, -3600.0, 86_400.0] {
            let log = StdinSendLog(keepsBlobs: false)
            let clock = StdinTestClock()
            let remote = remote(log, clock)
            try remote.writeBytes(pattern(Self.twentyMiB))
            #expect(await settle(remote, log))
            clock.advance(1)
            remote.grantorHoldsStdin(through: 0, closed: false)
            #expect(!remote.isComplete)
            clock.step(stepSeconds)
            remote.grantorHoldsStdin(through: 0, closed: false)
            #expect(!remote.isComplete, "a wall clock step of \(stepSeconds) s is not time passing")
            remote.grantorHoldsStdin(through: Self.chunk, closed: false)
            #expect(!remote.isComplete)
            #expect(throws: Never.self) { try remote.writeBytes(Data("still writable".utf8)) }
        }
    }

    @Test("A wall clock step too small to look like a silence neither hastens nor delays the verdict (P4-2)")
    func aSmallWallStepDoesNotMoveTheVerdict() async throws {
        for stepSeconds in [8.0, -20.0] {
            let log = StdinSendLog(keepsBlobs: false)
            let clock = StdinTestClock()
            let remote = remote(log, clock)
            try remote.writeBytes(pattern(Self.twentyMiB))
            #expect(await settle(remote, log))
            for _ in 1...5 {                       // 25 s of the cursor standing still
                clock.advance(5)
                remote.grantorHoldsStdin(through: 0, closed: false)
            }
            #expect(!remote.isComplete)
            clock.step(stepSeconds)                // the wall clock moves, no time passes
            remote.grantorHoldsStdin(through: 0, closed: false)
            #expect(!remote.isComplete, "25 s of real time: not yet (wall step \(stepSeconds) s)")
            clock.advance(5)                       // 30 s of real time
            remote.grantorHoldsStdin(through: 0, closed: false)
            #expect(remote.isComplete, "30 s of real time: lost (wall step \(stepSeconds) s)")
        }
    }

    @Test("A dropped range the grantor's cursor passes costs nothing")
    func aCursorThatPassesTheDroppedRangeIsNormal() async throws {
        let log = StdinSendLog()
        let clock = StdinTestClock()
        let remote = remote(log, clock)
        try remote.writeBytes(pattern(Self.twentyMiB))
        #expect(await settle(remote, log))
        clock.advance(120)
        remote.grantorHoldsStdin(through: 17 * Self.chunk, closed: false)   // past chunks 0...15 and 16
        #expect(!remote.isComplete)
        remote.grantorHoldsStdin(through: UInt64(Self.twentyMiB), closed: false)
        #expect(!remote.isComplete)
        #expect(throws: Never.self) { try remote.writeBytes(Data("still writable".utf8)) }
    }

    @Test("A wall clock stepped back or forward neither holds a probe back nor sends one early: it comes after 5 s of monotonic time")
    func aWallClockStepDoesNotMoveTheProbe() async throws {
        for stepSeconds in [-3600.0, 3600.0] {
            let log = StdinSendLog()
            let clock = StdinTestClock()
            let remote = remote(log, clock)
            try remote.writeBytes(Data("busy".utf8))   // refused as busy by the grantor's mux
            #expect(await settle(remote, log))
            #expect(log.stdin.count == 1)
            clock.step(stepSeconds)
            remote.grantorHoldsStdin(through: 0, closed: false)
            clock.advance(4)
            remote.grantorHoldsStdin(through: 0, closed: false)
            #expect(await settle(remote, log))
            #expect(log.stdin.count == 1, "4 s of real time: not yet (wall step \(stepSeconds) s)")
            clock.step(-stepSeconds)
            clock.advance(1)
            remote.grantorHoldsStdin(through: 0, closed: false)
            #expect(await settle(remote, log))
            #expect(log.stdin.count == 2, "5 s of real time: the probe (wall step \(stepSeconds) s)")
            #expect(log.stdin.last?.bytes == Data("bus".utf8), "a probe ends inside the chunk")
        }
    }

    @Test("An input whose range would overflow UInt64 is dropped: the grantor does not trap and keeps serving")
    func anOverflowingInputIsDropped() async throws {
        let rig = try await rig()
        let remote = rig.remote
        let hostile = LeaseExecStdin(leaseID: remote.leaseID, execID: remote.execID, offset: UInt64.max - 3)
        try await rig.link.send(.stdin(hostile), Data(repeating: 0x41, count: 10))
        let hostileEOF = LeaseExecStdin(
            leaseID: remote.leaseID, execID: remote.execID, offset: UInt64.max - 3, eof: true)
        try await rig.link.send(.stdin(hostileEOF), Data(repeating: 0x42, count: 10))
        let exact = LeaseExecStdin(leaseID: remote.leaseID, execID: remote.execID, offset: UInt64.max)
        try await rig.link.send(.stdin(exact), Data("z".utf8))
        // Dropped like a gap: nothing delivered, the cursor did not move, stdin is still open.
        try remote.writeBytes(Data("alive".utf8))
        #expect(await handed(rig))
        #expect(await leaseEventually { (await rig.bytes()) == Data("alive".utf8) })
        #expect(await rig.held() == 5)
        #expect(!(await rig.closed()))
        remote.closeStdin()
        #expect(await handed(rig))
        #expect(await leaseEventually { await rig.closed() })
        #expect((await rig.closeCount()) == 1)
        await finish(rig)
    }

    @Test("A hostile heartbeat offset (UInt64.max) does not trap the borrower and sends nothing")
    func aHostileHeartbeatOffsetDoesNotTrap() async throws {
        let log = StdinSendLog()
        let clock = StdinTestClock()
        let remote = remote(log, clock)
        try remote.writeBytes(Data("abc".utf8))
        remote.closeStdin()
        #expect(await settle(remote, log))
        clock.advance(10)
        for offset in [UInt64.max - 1, UInt64.max] {
            remote.grantorHoldsStdin(through: offset, closed: false)
        }
        #expect(await settle(remote, log))
        #expect(log.stdin.count == 2, "everything was 'held': nothing, not even the EOF, is sent again")
        #expect(!remote.isComplete)
    }

    @Test("A re-sent chunk that starts before the cursor and ends after it delivers only the new tail")
    func aPartiallyOverlappingChunkDeliversOnlyItsTail() async throws {
        let rig = try await rig()
        let remote = rig.remote
        func input(_ offset: UInt64, _ text: String, eof: Bool = false) async throws {
            let stdin = LeaseExecStdin(leaseID: remote.leaseID, execID: remote.execID, offset: offset, eof: eof)
            try await rig.link.send(.stdin(stdin), Data(text.utf8))
        }
        try await input(0, "abcdef")                 // cursor 6
        #expect((await rig.bytes()) == Data("abcdef".utf8))
        try await input(3, "defghi")                 // 3..<9 overlaps 3..<6: only "ghi" is new
        #expect((await rig.bytes()) == Data("abcdefghi".utf8))
        try await input(0, "abcdefghi")              // a whole duplicate: nothing
        try await input(5, "fghij")                  // 5..<10: only "j"
        #expect((await rig.bytes()) == Data("abcdefghij".utf8))
        // The same with the EOF: starts before the cursor, ends exactly at the new cursor.
        try await input(8, "ijkl", eof: true)        // 8..<12: "kl", then it closes
        #expect((await rig.bytes()) == Data("abcdefghijkl".utf8))
        #expect((await rig.closeCount()) == 1)
        try await input(8, "ijkl", eof: true)        // a duplicate EOF after the close
        #expect((await rig.bytes()) == Data("abcdefghijkl".utf8))
        #expect((await rig.closeCount()) == 1)
        await finish(rig)
    }
}

// MARK: - A realistic link (fix round 7)

/// The stdin path as the transport really behaves (fix round 7). Handing an input to the transport
/// is a synchronous enqueue with no back-pressure (`LiveView.send` → `SyncClient.send` →
/// `channel.send`), and the channel delivers in order at the link's rate. So: one in-order queue
/// per channel; every send, first copy or re-send, is appended to it and lands on the REAL grantor
/// only once the bytes before it have crossed, at `rate` bytes per second of TEST clock (nil:
/// unlimited, every input lands at once, in order). Faults the test controls: refuse one delivered
/// input as busy (the grantor's mux drops it: `refuse`), break the channel with its queue lost
/// (`breakChannel`). Signal 0 is the tests' marker: it does not cross the link, it tells the test
/// that everything the remote process queued before it has been handed over (`barrier`).
final class StdinFIFOLink: @unchecked Sendable {
    struct Item {
        let input: WorkspaceLeaseInput
        let blob: Data?
        /// Stdin only: where it starts, how many bytes, and whether it is the end of stdin.
        let offset: UInt64?
        let count: Int
        let eof: Bool
    }

    private let lock = NSLock()
    private let grantor: HydrangeaLeaseGrantor
    let rate: Double?
    private var queue: [Item] = []
    private var head = 0
    private var headLeft = 0.0
    private var markers: [CheckedContinuation<Void, Never>] = []
    private var handedBytes = 0
    private var deliveredData = 0
    private var refused = 0
    /// Busy: refuse this delivered input (index: 1-based among delivered stdin inputs that carry
    /// bytes, or 0 for an EOF). At most one input is ever refused.
    var refuse: @Sendable (_ index: Int, _ item: Item) -> Bool = { _, _ in false }

    init(grantor: HydrangeaLeaseGrantor, rate: Double?) {
        self.grantor = grantor
        self.rate = rate
    }

    /// Stdin bytes handed to the link, every copy counted.
    var stdinBytesHanded: Int { lock.withLock { handedBytes } }
    /// Stdin bytes queued and not yet landed.
    var queuedBytes: Int { lock.withLock { queue[head...].reduce(0) { $0 + $1.count } } }
    var refusedCount: Int { lock.withLock { refused } }

    /// Returns no input seq: this link's refusals are silent (the fix-7 model); the stage-1 grid
    /// (`StdinGridLink`) answers refusals with the mux's frame.
    @discardableResult
    func send(_ input: WorkspaceLeaseInput, _ blob: Data?) async throws -> UInt64? {
        if case .signal(let signal) = input, signal.signal == 0 {
            let marker = lock.withLock { markers.isEmpty ? nil : markers.removeFirst() }
            marker?.resume()
            return nil
        }
        return lock.withLock {
            let item: Item
            if case .stdin(let stdin) = input {
                item = Item(input: input, blob: blob, offset: stdin.offset, count: blob?.count ?? 0, eof: stdin.eof)
                handedBytes += item.count
            } else {
                item = Item(input: input, blob: blob, offset: nil, count: 0, eof: false)
            }
            if head == queue.count { headLeft = Double(item.count) }
            queue.append(item)
            return nil
        }
    }

    /// Wait until everything the process queued so far has been handed to the link.
    func barrier(_ remote: HydrangeaLeaseRemoteProcess) async {
        guard !remote.isComplete else { return }   // its stdin stream ended with it
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.withLock { markers.append(continuation) }
            remote.sendSignal(0)
        }
    }

    /// Seconds until the head input has crossed; nil when nothing is queued.
    var headDue: Double? {
        lock.withLock {
            guard head < queue.count else { return nil }
            guard let rate else { return 0 }
            return max(headLeft, 0) / rate
        }
    }

    /// The link carries for `seconds`.
    func carry(_ seconds: Double) {
        lock.withLock {
            if head < queue.count, let rate { headLeft -= seconds * rate }
        }
    }

    /// The head input lands on the grantor, unless the grantor refuses it as busy.
    func deliverHead() async {
        let landing = lock.withLock { () -> Item? in
            guard head < queue.count else { return nil }
            let item = queue[head]
            head += 1
            if head < queue.count { headLeft = Double(queue[head].count) }
            if head > 4096 {
                queue.removeFirst(head)
                head = 0
            }
            guard item.offset != nil else { return item }
            var index = 0
            if item.count > 0 {
                deliveredData += 1
                index = deliveredData
            }
            if refused == 0, refuse(index, item) {
                refused += 1
                return nil
            }
            return item
        }
        if let landing {
            await grantor.receive(landing.input, blob: landing.blob, from: LeaseNodeFixtures.borrowerID)
        }
    }

    /// The channel breaks: what is queued is lost with it. Returns the bytes lost.
    @discardableResult
    func breakChannel() -> Int {
        lock.withLock {
            let lost = queue[head...].reduce(0) { $0 + $1.count }
            queue = []
            head = 0
            headLeft = 0
            return lost
        }
    }

    /// The cursor the grantor reaches from `cursor` if everything queued now lands and nothing
    /// more is sent: what can still arrive.
    func reachable(from cursor: UInt64) -> UInt64 {
        lock.withLock {
            var reached = cursor
            for item in queue[head...] {
                guard let offset = item.offset, item.count > 0 else { continue }
                if offset <= reached, offset + UInt64(item.count) > reached { reached = offset + UInt64(item.count) }
            }
            return reached
        }
    }
}

/// Waits (bounded, 10 s of real time) until the grantor's stdin writer for `remote`'s command has
/// nothing queued and no write in flight, or the command has no writer (not started, or ended).
/// Stage 1 writes to the command off the grantor's actor, so what the command read lags the
/// grantor's cursor by however long the writer's thread takes; with a command that reads at once
/// that is microseconds. A writer blocked in a command that does not read never settles: callers
/// with such a command use `stdinWriterQuiesces` instead.
func stdinWriterSettles(_ grantor: HydrangeaLeaseGrantor, _ remote: HydrangeaLeaseRemoteProcess) async {
    let deadline = ContinuousClock.now + .seconds(10)
    var spins = 0
    while ContinuousClock.now < deadline {
        guard let state = await grantor.stdinState(leaseID: remote.leaseID, execID: remote.execID),
            !state.idle
        else { return }
        spins += 1
        if spins < 200 { await Task.yield() } else { try? await Task.sleep(for: .milliseconds(1)) }
    }
}

/// A lease and a running command on the real grantor, fed by a remote process over `StdinFIFOLink`.
struct StdinFIFORig {
    let mesh: LeaseTestMesh
    let borrower: HydrangeaLeaseBorrower
    let command: CloseCountingProcess
    let link: StdinFIFOLink
    let clock: StdinTestClock
    let remote: HydrangeaLeaseRemoteProcess
    let grantor: HydrangeaLeaseGrantor

    /// The grantor's cursor and closed flag, as its heartbeat would carry them now (stage 1: the
    /// cursor counts bytes received into the command's writer, as before it counted bytes written).
    func position() async -> (held: UInt64, closed: Bool) {
        let state = await grantor.stdinState(leaseID: remote.leaseID, execID: remote.execID)
        return (state?.received ?? UInt64(command.inner.receivedBytes.count),
            state?.closed ?? (command.closeCount > 0))
    }

    static func make(rate: Double?, rules: HydrangeaLeaseRemoteProcess.StdinRules = .stage1) async throws -> StdinFIFORig {
        let serving = CloseCountingServing()
        let mesh = try await LeaseTestMesh.make(runServing: serving)
        let client = try await mesh.connect()
        let borrower = mesh.borrower(over: client)
        let grantor = try await mesh.grantor()
        let lease = try await borrower.offer(LeaseNodeFixtures.offer(), to: LeaseNodeFixtures.grantorID)
        let request = LeaseNodeFixtures.exec(lease.id)
        _ = try await borrower.exec(request)
        guard await leaseEventually({ serving.processes.count == 1 }), let command = serving.processes.first else {
            throw LeaseTestFailure("the command did not start")
        }
        let link = StdinFIFOLink(grantor: grantor, rate: rate)
        let clock = StdinTestClock()
        let remote = HydrangeaLeaseRemoteProcess(
            leaseID: lease.id, execID: request.execID,
            send: { input, blob in try await link.send(input, blob) }, now: { clock.now() },
            monotonic: { clock.instant() }, rules: rules)
        return StdinFIFORig(
            mesh: mesh, borrower: borrower, command: command, link: link, clock: clock, remote: remote,
            grantor: grantor)
    }

    func finish() async {
        command.inner.finish(0)
        await borrower.stop()
        await mesh.stop()
    }
}

enum StdinWriter: CustomStringConvertible {
    /// Everything in one `writeBytes` at the start.
    case burst
    /// 256 KiB pieces at this many bytes per second of test clock.
    case paced(Double)
    var description: String {
        switch self {
        case .burst: return "burst"
        case .paced(let rate): return "paced \(Int(rate / 1024)) KiB/s"
        }
    }
}

enum StdinFault: CustomStringConvertible {
    case none
    /// The grantor refuses the 3rd delivered stdin input as busy.
    case busyEarly
    /// The grantor refuses the first delivered input that starts at or past the chunk at 80% of
    /// the total.
    case busyLate
    /// The grantor refuses the end of stdin as busy.
    case busyEOF
    /// The channel breaks half-way through (in time), its queue lost, and is reopened at once.
    case breakMidway
    /// The wall clock is set this many seconds away half-way through.
    case wallStep(Double)
    var description: String {
        switch self {
        case .none: return "none"
        case .busyEarly: return "busy early"
        case .busyLate: return "busy late"
        case .busyEOF: return "busy EOF"
        case .breakMidway: return "break and reopen"
        case .wallStep(let seconds): return "wall step \(Int(seconds)) s"
        }
    }
}

struct StdinTransferOutcome {
    var completed = false
    var failedAt: Double?
    var stdinLost = false
    /// The first moment a byte the grantor still needs could no longer arrive: neither queued on
    /// the link nor retained by the borrower (its retention modelled here independently).
    var trueLossAt: Double?
    /// A chunk left the borrower's retention before the grantor held it.
    var droppedAhead = false
    var timedOut = false
    var endAt = 0.0
    var received = Data()
    var closes = 0
    /// Stdin bytes handed to the link beyond the total: every re-sent and probe byte.
    var extraBytes = 0
}

/// `count` bytes of a repeating block (see `LeaseStdinResendTests.pattern`).
func stdinPattern(_ count: Int) -> Data {
    let block = Data((0..<65_521).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ ($0 >> 8)) })
    var data = Data(capacity: count + block.count)
    while data.count < count { data.append(block) }
    return Data(data.prefix(count))
}

/// Byte equality by `memcmp` (both may be slices).
func stdinSameBytes(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    return a.withUnsafeBytes { left in
        b.withUnsafeBytes { right in
            guard let l = left.baseAddress, let r = right.baseAddress else { return true }
            return memcmp(l, r, a.count) == 0
        }
    }
}

/// Drive the REAL remote process and the REAL grantor through `StdinFIFOLink`, event by event on
/// the test clock (no sleeps): deliveries at the link's rate, the writer's pieces, the grantor's
/// heartbeat every `heartbeat` seconds (its cursor and whether stdin is closed, read off the
/// command), and the fault. Ends when stdin is closed with every byte in, when the process fails,
/// or at `limit` seconds of test clock.
func runStdinTransfer(
    rate: Double?, writer: StdinWriter, total: Int, fault: StdinFault = .none,
    heartbeat: Double = 5, payload: Data, limit: Double,
    rules: HydrangeaLeaseRemoteProcess.StdinRules = .stage1
) async throws -> StdinTransferOutcome {
    let rig = try await StdinFIFORig.make(rate: rate, rules: rules)
    let c = HydrangeaLeaseRemoteProcess.maxStdinChunkBytes
    let bound = HydrangeaLeaseRemoteProcess.maxRetainedStdinBytes
    switch fault {
    case .busyEarly: rig.link.refuse = { index, _ in index == 3 }
    case .busyLate:
        let late = UInt64((total + c - 1) / c * 8 / 10 * c)   // the chunk at 80%
        rig.link.refuse = { index, item in index > 0 && (item.offset ?? 0) >= late }
    case .busyEOF: rig.link.refuse = { _, item in item.eof }
    default: break
    }
    let writerRate: Double? = { if case .paced(let r) = writer { return r } else { return nil } }()
    let effective = min(rate ?? 4 * 1024 * 1024, writerRate ?? .infinity)
    var faultAt: Double? = nil
    switch fault {
    case .breakMidway, .wallStep: faultAt = Double(total) / 2 / effective
    default: break
    }
    var outcome = StdinTransferOutcome()
    var t = 0.0
    var written = 0
    var nextWrite = 0.0
    var nextBeat = heartbeat
    // The borrower's retention, modelled: chunk starts in order, the oldest it still holds.
    var starts: [Int] = []
    var sizes: [Int] = []
    var front = 0
    var retained = 0
    // The grantor's cursor and closed flag, read at every step (a heartbeat would carry them).
    var cursor: UInt64 = 0
    var grantorClosed = false
    func noteWritten(_ from: Int, _ to: Int) {
        var at = from
        while at < to {
            let size = min(c, to - at)
            starts.append(at)
            sizes.append(size)
            retained += size
            at += size
            while retained > bound, starts.count - front > 1 {
                if UInt64(starts[front] + sizes[front]) > cursor { outcome.droppedAhead = true }
                retained -= sizes[front]
                front += 1
            }
        }
    }
    func noteLoss() {
        let oldest = front < starts.count ? UInt64(starts[front]) : UInt64(written)
        if outcome.trueLossAt == nil, !grantorClosed, rig.link.reachable(from: cursor) < oldest {
            outcome.trueLossAt = t
        }
    }
    while true {
        (cursor, grantorClosed) = await rig.position()
        let held = cursor
        if rig.remote.isComplete {
            outcome.failedAt = t
            break
        }
        if grantorClosed, held == UInt64(total) {
            outcome.completed = true
            break
        }
        // A re-send flood (the rule before fix round 7) grows the queue without bound: the run is
        // stopped as timed out rather than exhausting memory.
        if t > limit || rig.link.queuedBytes > 8 * total + 64 * 1024 * 1024 {
            outcome.timedOut = true
            break
        }
        noteLoss()
        let due = rig.link.headDue.map { t + $0 } ?? .infinity
        let writeAt = written < total ? nextWrite : .infinity
        let faultTime = faultAt ?? .infinity
        let next = min(due, writeAt, nextBeat, faultTime)
        if next > t {
            rig.link.carry(next - t)
            rig.clock.advance(next - t)
            t = next
        }
        if next == due {
            await rig.link.deliverHead()
        } else if next == faultTime {
            faultAt = nil
            switch fault {
            case .breakMidway:
                rig.link.breakChannel()
                noteLoss()
                rig.remote.channelReopened()
                // The reopened view's first frame is a heartbeat.
                (cursor, grantorClosed) = await rig.position()
                rig.remote.grantorHoldsStdin(through: cursor, closed: grantorClosed)
                await rig.link.barrier(rig.remote)
            case .wallStep(let seconds):
                rig.clock.step(seconds)
            default: break
            }
        } else if next == writeAt {
            let piece = writerRate == nil ? total : min(c, total - written)
            do {
                try rig.remote.writeBytes(payload[written..<(written + piece)])
            } catch {
                written = total   // the process failed: the writer stops
                continue
            }
            noteWritten(written, written + piece)
            written += piece
            if let writerRate { nextWrite += Double(piece) / writerRate }
            if written == total { rig.remote.closeStdin() }
            await rig.link.barrier(rig.remote)
        } else {
            nextBeat += heartbeat
            (cursor, grantorClosed) = await rig.position()
            rig.remote.grantorHoldsStdin(through: cursor, closed: grantorClosed)
            await rig.link.barrier(rig.remote)
        }
    }
    outcome.endAt = t
    // The writer writes to the command off the grantor's actor: what the command read, once it settled.
    await stdinWriterSettles(rig.grantor, rig.remote)
    outcome.received = rig.command.inner.receivedBytes
    outcome.closes = rig.command.closeCount
    outcome.extraBytes = rig.link.stdinBytesHanded - min(written, total)
    if outcome.failedAt != nil {
        do {
            try rig.remote.writeBytes(Data([0]))
        } catch let error as HydrangeaLeaseClientError {
            outcome.stdinLost = error == .stdinLost
        }
    }
    await rig.finish()
    return outcome
}

extension LeaseStdinResendTests {
    /// The realistic link: the cases the earlier rounds' instant link could not show (fix round 7).
    @Suite("Workspace leases: stdin over an in-order link at a rate (fix round 7)", .serialized)
    struct Link {
        static let K = 1024
        static let M = 1024 * 1024
        static let payload = stdinPattern(64 * 1024 * 1024)

        private func expectDeliveredOnce(_ outcome: StdinTransferOutcome, _ total: Int, _ label: String) {
            #expect(!outcome.timedOut, "\(label): ended by its own bound")
            #expect(outcome.failedAt == nil, "\(label): not failed (failed at \(outcome.failedAt ?? -1) s)")
            #expect(outcome.completed, "\(label): stdin closed with every byte in")
            #expect(outcome.closes == 1, "\(label): closed once")
            #expect(stdinSameBytes(outcome.received, Self.payload.prefix(total)), "\(label): every byte once, in order")
        }

        @Test("Review 6 F1: 40 MiB written at 1 MiB/s over a 100 KiB/s link completes, every byte once")
        func aWriterAheadOfASlowLinkIsNotKilled() async throws {
            let total = 40 * Self.M
            let outcome = try await runStdinTransfer(
                rate: Double(100 * Self.K), writer: .paced(Double(Self.M)), total: total,
                payload: Self.payload, limit: 2000)
            expectDeliveredOnce(outcome, total, "100 KiB/s, 1 MiB/s, 40 MiB")
            #expect(outcome.extraBytes == 0, "the cursor moves at every heartbeat: nothing is sent twice (\(outcome.extraBytes) B)")
        }

        @Test("Review 6 F1: 64 MiB written at 4 MiB/s over a 400 KiB/s link completes, every byte once")
        func aFastWriterAheadOfA400KiBLinkIsNotKilled() async throws {
            let total = 64 * Self.M
            let outcome = try await runStdinTransfer(
                rate: Double(400 * Self.K), writer: .paced(Double(4 * Self.M)), total: total,
                payload: Self.payload, limit: 2000)
            expectDeliveredOnce(outcome, total, "400 KiB/s, 4 MiB/s, 64 MiB")
            #expect(outcome.extraBytes == 0, "nothing is sent twice (\(outcome.extraBytes) B)")
        }

        @Test("A 10 KiB/s link (one chunk per 25.6 s) carries a 20 MiB burst: never failed, probes only")
        func aTenKiBLinkIsNotKilled() async throws {
            let total = 20 * Self.M
            let outcome = try await runStdinTransfer(
                rate: Double(10 * Self.K), writer: .burst, total: total, payload: Self.payload, limit: 4000)
            expectDeliveredOnce(outcome, total, "10 KiB/s, burst, 20 MiB")
            #expect(outcome.droppedAhead, "the premise: the burst left the retention bound behind")
            #expect(outcome.extraBytes <= total / 16, "probes only (\(outcome.extraBytes) B)")
        }

        @Test("The known limit: a 5 KiB/s link (one chunk per 51 s, longer than the 30 s grace) with a writer more than 16 MiB ahead is failed")
        func aFiveKiBLinkWithAWriterFarAheadIsFailed() async throws {
            let total = 20 * Self.M
            let outcome = try await runStdinTransfer(
                rate: Double(5 * Self.K), writer: .burst, total: total, payload: Self.payload, limit: 4000)
            #expect(outcome.droppedAhead)
            #expect(outcome.trueLossAt == nil, "nothing was really lost: a false positive of the loss rule")
            #expect(outcome.stdinLost, "failed with stdinLost")
            #expect(outcome.failedAt.map { $0 >= 30 && $0 <= 40 } == true, "at the grace and one heartbeat (\(outcome.failedAt ?? -1) s)")
            #expect(outcome.closes == 0)
            #expect(stdinSameBytes(outcome.received, Self.payload.prefix(outcome.received.count)), "no byte out of order")
        }

        @Test("A 1 MiB burst over a 5 KiB/s link (nothing dropped from retention) completes")
        func aFiveKiBLinkWithAllRetainedCompletes() async throws {
            let total = Self.M
            let outcome = try await runStdinTransfer(
                rate: Double(5 * Self.K), writer: .burst, total: total, payload: Self.payload, limit: 2000)
            expectDeliveredOnce(outcome, total, "5 KiB/s, burst, 1 MiB")
            #expect(outcome.extraBytes <= total / 16, "probes only (\(outcome.extraBytes) B)")
        }

        @Test("A chunk refused as busy on the live channel is repaired by a probe and one go-back: every byte once, bounded traffic")
        func aBusyRefusalIsRepaired() async throws {
            let total = 8 * Self.M
            let outcome = try await runStdinTransfer(
                rate: Double(400 * Self.K), writer: .burst, total: total, fault: .busyEarly,
                payload: Self.payload, limit: 2000)
            expectDeliveredOnce(outcome, total, "400 KiB/s, burst, 8 MiB, busy early")
            #expect(outcome.trueLossAt == nil)
            #expect(outcome.extraBytes <= total + 4 * HydrangeaLeaseRemoteProcess.probeBytes,
                "one go-back of at most the rest, and probes (\(outcome.extraBytes) B)")
        }

        @Test("An end of stdin refused as busy is probed at the standing cursor and closes stdin once")
        func aRefusedEOFIsSentAgain() async throws {
            let total = Self.M
            let outcome = try await runStdinTransfer(
                rate: Double(100 * Self.K), writer: .burst, total: total, fault: .busyEOF,
                payload: Self.payload, limit: 2000)
            expectDeliveredOnce(outcome, total, "100 KiB/s, burst, 1 MiB, EOF refused")
            #expect(outcome.extraBytes == 0, "the end of stdin carries no bytes (\(outcome.extraBytes) B)")
        }

        @Test("A channel broken mid-transfer with everything undelivered still retained: one re-send from the gap, every byte once")
        func aBreakWithEverythingRetainedIsRepaired() async throws {
            let total = 8 * Self.M
            let outcome = try await runStdinTransfer(
                rate: Double(400 * Self.K), writer: .paced(Double(800 * Self.K)), total: total,
                fault: .breakMidway, payload: Self.payload, limit: 2000)
            expectDeliveredOnce(outcome, total, "400 KiB/s, 800 KiB/s, 8 MiB, break")
            #expect(outcome.extraBytes <= total, "(\(outcome.extraBytes) B)")
        }

        @Test("A channel broken with bytes already dropped from retention fails at once with stdinLost, no byte after the gap")
        func aBreakBeyondRetentionFailsAtOnce() async throws {
            let total = 64 * Self.M
            let outcome = try await runStdinTransfer(
                rate: Double(400 * Self.K), writer: .burst, total: total, fault: .breakMidway,
                payload: Self.payload, limit: 2000)
            #expect(outcome.trueLossAt != nil)
            #expect(outcome.stdinLost)
            #expect(outcome.failedAt != nil && outcome.failedAt == outcome.trueLossAt, "at the reopened view's first heartbeat")
            #expect(outcome.closes == 0)
            #expect(stdinSameBytes(outcome.received, Self.payload.prefix(outcome.received.count)))
        }
    }
}

/// Item 4 of fix round 7: the real borrower and the real grantor through the link model for every
/// link rate × writer × size × fault. Expectations come from the model, never from the rule: with
/// no byte really lost (`trueLossAt == nil`) the command must get every byte once, in order, and
/// stdin must close once, unless the combination is a listed false positive of the loss rule (a
/// link slower than one chunk per grace with a chunk dropped from retention ahead of the grantor);
/// with a real loss the process must fail with `stdinLost` within 40 s, no byte out of order.
@Suite("Workspace leases: stdin property table over the link model (fix round 7)", .serialized,
    .timeLimit(.minutes(30)))
struct LeaseStdinLinkTableTests {
    static let K = 1024
    static let M = 1024 * 1024
    static let rates: [Double?] = [5 * 1024, 10 * 1024, 100 * 1024, 400 * 1024, 4 * 1024 * 1024, nil]
    static let totals = [M, 20 * M, 64 * M]
    static let faults: [StdinFault] = [.none, .busyEarly, .busyLate, .breakMidway, .wallStep(-3600), .wallStep(3600)]

    @Test("rate x writer x size x fault: each byte once in order and closed once, or stdinLost after a real loss", arguments: rates)
    func table(rate: Double?) async throws {
        let started = ContinuousClock.now
        let payload = LeaseStdinResendTests.Link.payload
        let base = rate ?? Double(4 * Self.M)
        let writers: [StdinWriter] = [.burst, .paced(base / 2), .paced(base * 2), .paced(base * 10)]
        let grace = HydrangeaLeaseRemoteProcess.droppedChunkGrace
        let chunk = Double(HydrangeaLeaseRemoteProcess.maxStdinChunkBytes)
        var rows = (success: 0, lost: 0, expectedFailures: [String]())
        for writer in writers {
            for total in Self.totals {
                for fault in Self.faults {
                    let label = "\(rate.map { "\(Int($0) / 1024) KiB/s" } ?? "unlimited"), \(writer), \(total / Self.M) MiB, \(fault)"
                    let effective = min(base, { () -> Double in
                        if case .paced(let r) = writer { return r } else { return .infinity }
                    }())
                    let limit = Double(total) / effective * 4 + 2000
                    let outcome = try await runStdinTransfer(
                        rate: rate, writer: writer, total: total, fault: fault, payload: payload, limit: limit)
                    #expect(!outcome.timedOut, "\(label): ended by its own bound (\(limit) s)")
                    #expect(outcome.closes <= 1, "\(label): closed at most once")
                    #expect(stdinSameBytes(outcome.received, payload.prefix(outcome.received.count)),
                        "\(label): no byte twice, none out of order")
                    let healthy: Bool = { if case .none = fault { return true }; if case .wallStep = fault { return true }; return false }()
                    let extraBound = total / 16 + (healthy ? 0 : HydrangeaLeaseRemoteProcess.maxRetainedStdinBytes + HydrangeaLeaseRemoteProcess.maxStdinChunkBytes)
                    if let lossAt = outcome.trueLossAt {
                        rows.lost += 1
                        #expect(outcome.stdinLost, "\(label): a real loss fails with stdinLost")
                        #expect(outcome.failedAt.map { $0 - lossAt <= grace + 10 } == true,
                            "\(label): within the grace and two heartbeats of the loss (lost at \(lossAt) s, failed at \(outcome.failedAt ?? -1) s)")
                        #expect(outcome.closes == 0, "\(label)")
                    } else if rate.map({ $0 < chunk / grace }) == true, outcome.droppedAhead {
                        rows.expectedFailures.append(label)
                        #expect(outcome.stdinLost, "\(label): the listed false positive (one chunk per \(chunk / rate! ) s > \(grace) s, a chunk dropped ahead)")
                        #expect(outcome.closes == 0, "\(label)")
                    } else {
                        rows.success += 1
                        #expect(outcome.failedAt == nil, "\(label): not failed (failed at \(outcome.failedAt ?? -1) s)")
                        #expect(outcome.completed && outcome.closes == 1, "\(label): closed once with every byte in")
                        #expect(outcome.received.count == total, "\(label): every byte (\(outcome.received.count) of \(total))")
                        #expect(outcome.extraBytes <= extraBound, "\(label): re-sent \(outcome.extraBytes) B, bound \(extraBound) B")
                    }
                    print("STDIN-TABLE\t\(label)\t\(outcome.completed ? "done" : outcome.stdinLost ? "stdinLost" : outcome.timedOut ? "timeout" : "failed")\tend \(Int(outcome.endAt)) s\ttrueLoss \(outcome.trueLossAt.map { "\(Int($0)) s" } ?? "-")\tresent \(outcome.extraBytes)")
                }
            }
        }
        let elapsed = ContinuousClock.now - started
        print("STDIN-TABLE-SUMMARY\t\(rate.map { "\(Int($0) / 1024) KiB/s" } ?? "unlimited")\tsuccess \(rows.success)\tstdinLost \(rows.lost)\texpected failures \(rows.expectedFailures.count)\t\(elapsed)")
        for label in rows.expectedFailures { print("STDIN-TABLE-EXPECTED-FAILURE\t\(label)") }
    }
}

/// OPT-0.7.6, the grantor's half: output frames are sized to the lease namespace's own append caps
/// (a window plus two of them stays under the cap), the same constants the mux reads.
@Suite("Workspace leases: output frame size (OPT-0.7.6)")
struct LeaseFrameBytesTests {
    @Test("Lease frames are about 102 KiB on the LAN and 25.6 KiB relayed")
    func leaseFramesAreLargerOnLAN() {
        let window = LiveViewLimits.windowRange.upperBound + 2
        #expect(HydrangeaLeaseGrantor.frameBytes(for: .lan) == (1024 * 1024) / window)
        #expect(HydrangeaLeaseGrantor.frameBytes(for: .relayed) == (256 * 1024) / window)
        #expect(HydrangeaLeaseGrantor.frameBytes(for: .lan) * window <= LiveViewAppendCaps.workspaceLease.local)
        #expect(HydrangeaLeaseGrantor.frameBytes(for: .relayed) * window <= LiveViewAppendCaps.workspaceLease.relayed)
    }
}
