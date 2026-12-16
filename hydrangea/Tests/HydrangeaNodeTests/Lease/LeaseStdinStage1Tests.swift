import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Lease stdin flow control, STAGE 1 (design `lease-stdin-flow-design.md` §11): the grantor writes a
// command's stdin off its actor through a bounded per-command writer (C); the borrower honours the
// mux's `inputRejected` frame (D); a proof at the same heartbeat as a failed send goes back from the
// proven chunk (R8-2); a go-back is coalesced (R8-4). Everything here runs against the in-order link
// model on a test clock the test moves; no test waits on wall-clock time for its verdict.

// MARK: - A command whose stdin is a pipe (the host-kernel engine)

/// A byte-native command whose stdin behaves as a host pipe: a write blocks while the pipe holds
/// more than `capacity` unread bytes, until the test's reader reads; it fails with EPIPE once the
/// command closed its stdin or exited. The writes block on the CALLING thread (the grantor's writer
/// runs them on a dedicated thread). Every blocked write ends by `safety` of real time at the latest
/// (and records it), so a regression fails instead of hanging.
final class StdinPipeProcess: ProcessHandle, @unchecked Sendable {
    struct BrokenPipe: Error {}
    struct StuckWrite: Error {}

    let capacity: Int
    let safety: TimeInterval
    private let condition = NSCondition()
    private var all = Data()
    private var unread = 0
    private var peakUnread = 0
    private var readEndClosed = false
    private var code: Int32?
    private var closes = 0
    private var blockedWriters = 0
    private var activeWriters = 0
    private var stuck = 0
    private var signals: [Int32] = []
    private var waiters: [CheckedContinuation<Int32, Never>] = []
    private let out: AsyncThrowingStream<Data, Error>
    private let outContinuation: AsyncThrowingStream<Data, Error>.Continuation
    private let err: AsyncThrowingStream<Data, Error>
    private let errContinuation: AsyncThrowingStream<Data, Error>.Continuation

    init(capacity: Int = 64 * 1024, safety: TimeInterval = 120) {
        self.capacity = capacity
        self.safety = safety
        (out, outContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
        (err, errContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
    }

    var stdoutLines: AsyncThrowingStream<Data, Error> { out }
    var stderrLines: AsyncThrowingStream<Data, Error> { err }
    var stdoutBytes: AsyncThrowingStream<Data, Error> { out }
    var stderrBytes: AsyncThrowingStream<Data, Error> { err }
    var hasByteStreams: Bool { true }
    var processID: Int32 { 4343 }

    func writeLine(_ data: Data) throws {
        var line = data
        line.append(0x0A)
        try writeBytes(line)
    }

    /// Blocks while the pipe is full; the whole `data` is taken once there is room (a pipe takes
    /// part of it; the difference does not matter to the grantor's writer).
    func writeBytes(_ data: Data) throws {
        condition.lock()
        defer { condition.unlock() }
        activeWriters += 1
        defer { activeWriters -= 1 }
        let deadline = Date().addingTimeInterval(safety)
        while !readEndClosed, code == nil, unread > capacity {
            blockedWriters += 1
            let woke = condition.wait(until: deadline)
            blockedWriters -= 1
            if !woke, unread > capacity, !readEndClosed, code == nil {
                stuck += 1
                throw StuckWrite()
            }
        }
        guard !readEndClosed, code == nil else { throw BrokenPipe() }
        all.append(data)
        unread += data.count
        peakUnread = max(peakUnread, unread)
        condition.broadcast()
    }

    func closeStdin() {
        condition.lock()
        closes += 1
        condition.broadcast()
        condition.unlock()
    }

    func sendSignal(_ sig: Int32) {
        condition.lock()
        signals.append(sig)
        condition.unlock()
        if sig == SIGKILL || sig == SIGTERM { exit(128 + sig) }
    }

    func wait() async -> Int32 {
        await withCheckedContinuation { continuation in
            condition.lock()
            if let code {
                condition.unlock()
                continuation.resume(returning: code)
                return
            }
            waiters.append(continuation)
            condition.unlock()
        }
    }

    // MARK: The test's side

    /// The command reads up to `count` bytes (all with nil).
    @discardableResult
    func read(_ count: Int? = nil) -> Int {
        condition.lock()
        defer { condition.unlock() }
        let taken = min(count ?? unread, unread)
        unread -= taken
        condition.broadcast()
        return taken
    }

    /// The command closes its stdin (`exec 0<&-`): every write from now on fails.
    func closeReadEnd() {
        condition.lock()
        readEndClosed = true
        condition.broadcast()
        condition.unlock()
    }

    /// The command exits: its pipe's read end goes with it.
    func exit(_ status: Int32) {
        condition.lock()
        guard code == nil else {
            condition.unlock()
            return
        }
        code = status
        readEndClosed = true
        let waiting = waiters
        waiters = []
        condition.broadcast()
        condition.unlock()
        outContinuation.finish()
        errContinuation.finish()
        for waiter in waiting { waiter.resume(returning: status) }
    }

    var bytes: Data { condition.withLock { all } }
    var unreadBytes: Int { condition.withLock { unread } }
    var peakUnreadBytes: Int { condition.withLock { peakUnread } }
    var closeCount: Int { condition.withLock { closes } }
    /// Writes in progress (each on its own thread) and those waiting for room.
    var activeWriteCount: Int { condition.withLock { activeWriters } }
    /// A write is waiting AND cannot go on: the pipe is still full (a write the reader just made room
    /// for, but whose thread has not woken yet, is not blocked).
    var isBlocked: Bool {
        condition.withLock { blockedWriters > 0 && unread > capacity && !readEndClosed && code == nil }
    }
    /// Writes that gave up after `safety`: a writer that was never released.
    var stuckWrites: Int { condition.withLock { stuck } }
    var receivedSignals: [Int32] { condition.withLock { signals } }
}

/// The grantor's serving port; each command is made by `make` (in exec order), and the offer
/// numbered `gatedOffer` (1-based) waits in `acquire` until `openGate()`.
final class StdinCommandServing: WorkspaceLeaseServing, @unchecked Sendable {
    let base = FakeLeaseServing(byteStreams: true)
    private let lock = NSLock()
    private let make: @Sendable (Int, FakeLeaseProcess) -> any ProcessHandle
    private var made: [any ProcessHandle] = []
    private var offers = 0
    private let gatedOffer: Int?
    private var gate: CheckedContinuation<Void, Never>?
    private var gateOpen = false

    init(gatedOffer: Int? = nil, make: @escaping @Sendable (Int, FakeLeaseProcess) -> any ProcessHandle) {
        self.gatedOffer = gatedOffer
        self.make = make
    }

    var commands: [any ProcessHandle] { lock.withLock { made } }
    var leasableClasses: Set<WorkspaceClass> { get async { await base.leasableClasses } }

    func acquire(_ offer: WorkspaceLeaseOffer, adopting: WorkspaceLease?) async throws
        -> (lease: WorkspaceLease, resolution: WorkspaceLeaseResolution)
    {
        let number = lock.withLock { () -> Int in
            offers += 1
            return offers
        }
        if number == gatedOffer {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let open = lock.withLock { () -> Bool in
                    if gateOpen { return true }
                    gate = continuation
                    return false
                }
                if open { continuation.resume() }
            }
        }
        return try await base.acquire(offer, adopting: adopting)
    }

    func openGate() {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            gateOpen = true
            defer { gate = nil }
            return gate
        }
        waiting?.resume()
    }

    func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        let inner = try await base.exec(exec, in: lease)
        guard let fake = inner as? FakeLeaseProcess else { throw LeaseTestFailure("not a fake process") }
        let handle = lock.withLock { () -> any ProcessHandle in
            let handle = make(made.count, fake)
            made.append(handle)
            return handle
        }
        return handle
    }

    func release(_ lease: WorkspaceLease) async { await base.release(lease) }
}

/// Waits (bounded, `timeout` of real time) until the grantor's writer for `leaseID`/`execID` is idle,
/// or its one write in flight is blocked in `pipe` (the command does not read): the state no event
/// of the test changes any more.
func stdinWriterQuiesces(
    _ grantor: HydrangeaLeaseGrantor, leaseID: UUID, execID: UUID, pipe: StdinPipeProcess?,
    timeout: Duration = .seconds(10)
) async {
    let deadline = ContinuousClock.now + timeout
    var spins = 0
    while ContinuousClock.now < deadline {
        guard let state = await grantor.stdinState(leaseID: leaseID, execID: execID) else { return }
        if state.idle { return }
        if let pipe, state.writing, pipe.isBlocked { return }
        spins += 1
        if spins < 200 { await Task.yield() } else { try? await Task.sleep(for: .milliseconds(1)) }
    }
}

// MARK: - The reference peer of the current version: the grantor's stdin rule before stage 1

/// The grantor's stdin delivery exactly as it was before stage 1 (`deliverToProcess` at
/// `refs/nucleic-recovery/opt-stdin-stage1-base`): dedupe at the cursor, a gap dropped, the bytes
/// written to the command ON THE ACTOR with a failed write swallowed, the EOF acted on only with
/// every byte before it in. The compatibility runs pair it with a stage-1 borrower.
actor LegacyStdinGrantorDouble {
    let command: any ProcessHandle
    private(set) var received: UInt64 = 0
    private(set) var closed = false

    init(command: any ProcessHandle) { self.command = command }

    func receive(_ input: WorkspaceLeaseInput, blob: Data?) {
        guard case .stdin(let stdin) = input, !closed else { return }
        let bytes = blob ?? Data()
        let (end, overflowed) = stdin.offset.addingReportingOverflow(UInt64(bytes.count))
        guard !overflowed else { return }
        if stdin.offset <= received, end > received {
            let fresh = Data(bytes.dropFirst(Int(received - stdin.offset)))
            received = end
            try? command.writeBytes(fresh)
        }
        if stdin.eof, received >= end {
            closed = true
            command.closeStdin()
        }
    }

    func position() -> (UInt64, Bool) { (received, closed) }
}

// MARK: - The stage-1 link model: the design's grid

/// What sits at the grantor's end of `StdinGridLink`.
enum StdinGridGrantor: String, Sendable {
    /// The real grantor of this build (stage 1).
    case stage1
    /// `LegacyStdinGrantorDouble`: the rule before stage 1.
    case current
}

/// The command's stdin engine.
enum StdinGridEngine: Sendable, Equatable {
    /// Takes every write at once (`FakeLeaseProcess`): the design's 'async' engine for cursor
    /// purposes (the paced engines' unbounded stream, before and after stage 1).
    case instant
    /// A host pipe (`StdinPipeProcess`, 64 KiB): the HostKernel engine. `cap` is the writer's bound.
    case pipe(cap: Int?)
}

enum StdinGridFault: Sendable, CustomStringConvertible, Equatable {
    case none
    /// The mux refuses the 3rd delivered stdin input that carries bytes (busy).
    case busyEarly
    /// The mux refuses the input that holds the byte at 80% of the total, once.
    case busyLate
    /// The channel breaks once the grantor holds half, its queue lost; reopened 1 s later.
    case breakMid
    /// The view's input loop stalls for 20 s once the grantor holds a quarter (the R8-6 kind): the
    /// mux queues, and refuses past 64.
    case stall20
    /// Like `stall20` for this many seconds (a consumer slower than the sender for minutes).
    case stallFor(Double)
    /// The command reads nothing for this many seconds once the grantor holds a quarter.
    case readerStop(Double)
    /// The command closes its stdin once the grantor holds this fraction (pipe engine only).
    case closeEarly(Double)

    var description: String {
        switch self {
        case .none: return "none"
        case .busyEarly: return "busy_early"
        case .busyLate: return "busy_late"
        case .breakMid: return "break_mid"
        case .stall20: return "stall20"
        case .stallFor(let s): return "stall_\(Int(s))s"
        case .readerStop(let s): return s == 300 ? "reader_stop" : "reader_stop_\(Int(s))s"
        case .closeEarly(let f): return "close_early_\(Int(f * 100))"
        }
    }
}

struct StdinGridOutcome {
    var completed = false
    var failedAt: Double?
    var stdinLost = false
    var timedOut = false
    var trueLossAt: Double?
    var droppedAhead = false
    var endAt = 0.0
    var received = Data()
    var closes = 0
    var extraBytes = 0
    var refused = 0
    var honoured = 0
    /// The most bytes the grantor held for the command and the command had not read: its writer's
    /// queue plus what sat unread in the engine (pipe, or the instant engine's stream).
    var maxGrantorQueue = 0
    var maxMux = 0
    /// The most bytes that sat in the link's outbound queue at once (what the borrower had handed to
    /// the transport and the link had not yet serialised).
    var maxLinkQueue = 0
    /// The command closed its stdin: the borrower's writer was told (`stdinClosed`).
    var writerToldClosed = false
    /// Real seconds the slowest single call to the grantor took (the isolation property).
    var slowestGrantorCall = 0.0
    /// The isolation runs: the neighbour lease's command (which never reads) still has its write
    /// blocked at the end, and no write of it gave up (was never released).
    var neighbourStillBlocked = false
    var neighbourStuckWrites = 0

    var verdict: String {
        if completed { return "done" }
        if stdinLost { return "stdinLost" }
        if timedOut { return "timeout" }
        if writerToldClosed { return "closed" }
        return "failed"
    }
}

/// The design's link (sim.py): one in-order queue per channel serialised at `rate` bytes/s, then
/// `latency` of propagation; the grantor's mux with at most 64 queued inputs, refusing with an
/// `inputRejected` frame that reaches the borrower `latency` later; heartbeats every 5 s that reach
/// it `latency` later; a channel that breaks with its queue lost and reopens 1 s later.
final class StdinGridLink: @unchecked Sendable {
    struct Item {
        let input: WorkspaceLeaseInput
        let blob: Data?
        let offset: UInt64?
        let count: Int
        let eof: Bool
        let seq: UInt64
        let generation: Int
    }
    struct Down: Error {}

    private let lock = NSLock()
    let rate: Double?
    private(set) var fifo: [Item] = []
    private var head = 0
    private(set) var generation = 0
    private var seq: UInt64 = 0
    private(set) var down = false
    private(set) var handedBytes = 0
    private var markers: [CheckedContinuation<Void, Never>] = []

    init(rate: Double?) { self.rate = rate }

    @discardableResult
    func send(_ input: WorkspaceLeaseInput, _ blob: Data?) throws -> UInt64? {
        if case .signal(let signal) = input, signal.signal == 0 {
            let marker = lock.withLock { markers.isEmpty ? nil : markers.removeFirst() }
            marker?.resume()
            return nil
        }
        return try lock.withLock {
            guard !down else { throw Down() }
            seq += 1
            var offset: UInt64?
            var eof = false
            var count = 0
            if case .stdin(let stdin) = input {
                offset = stdin.offset
                eof = stdin.eof
                count = blob?.count ?? 0
                handedBytes += count
            }
            fifo.append(Item(
                input: input, blob: blob, offset: offset, count: count, eof: eof, seq: seq,
                generation: generation))
            return seq
        }
    }

    func barrier(_ remote: HydrangeaLeaseRemoteProcess) async {
        guard !remote.isComplete else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.withLock { markers.append(continuation) }
            remote.sendSignal(0)
        }
    }

    /// The next item to serialise, taken off the queue.
    func take() -> Item? {
        lock.withLock {
            guard head < fifo.count else { return nil }
            let item = fifo[head]
            head += 1
            if head > 4096 {
                fifo.removeFirst(head)
                head = 0
            }
            return item
        }
    }

    var queued: [Item] { lock.withLock { Array(fifo[head...]) } }
    var queuedBytes: Int { lock.withLock { fifo[head...].reduce(0) { $0 + $1.count } } }

    func breakNow() {
        lock.withLock {
            down = true
            generation += 1
            fifo = []
            head = 0
        }
    }

    func reopen() {
        lock.withLock {
            down = false
            seq = 0   // a new view numbers its inputs from 1
        }
    }
}

/// Drive one transfer of the grid: the REAL remote process (with `rules`) over `StdinGridLink` to
/// the real stage-1 grantor (or the reference double), event by event on the test clock.
func runStdinGrid(
    rate: Double?, writer: StdinWriter, total: Int, fault: StdinGridFault,
    rules: HydrangeaLeaseRemoteProcess.StdinRules, grantorKind: StdinGridGrantor = .stage1,
    engine: StdinGridEngine = .instant, latency: Double = 0.05, heartbeat: Double = 5,
    payload: Data, limit: Double, neighbour: Bool = false,
    pieceBytes: Int? = nil
) async throws -> StdinGridOutcome {
    let c = pieceBytes ?? HydrangeaLeaseRemoteProcess.maxStdinChunkBytes
    let bound = HydrangeaLeaseRemoteProcess.maxRetainedStdinBytes
    let pipeEngine: Bool = { if case .pipe = engine { return true } else { return false } }()
    let serving = StdinCommandServing { index, fake in
        if neighbour && index == 0 { return StdinPipeProcess(safety: 60) }
        if pipeEngine { return StdinPipeProcess() }
        return CloseCountingProcess(fake)
    }
    let mesh = try await LeaseTestMesh.make(runServing: serving)
    let client = try await mesh.connect()
    let borrower = mesh.borrower(over: client)
    let grantor = try await mesh.grantor()
    if case .pipe(let cap) = engine { await grantor.setUnpacedStdinQueueBytes(cap) }
    var neighbourLease: (lease: MeshWorkspaceLease, exec: LeaseExecRequest)?
    if neighbour {
        let lease = try await borrower.offer(LeaseNodeFixtures.offer(), to: LeaseNodeFixtures.grantorID)
        let request = LeaseNodeFixtures.exec(lease.id)
        _ = try await borrower.exec(request)
        neighbourLease = (lease, request)
        guard await leaseEventually({ serving.commands.count == 1 }) else {
            throw LeaseTestFailure("the neighbour did not start")
        }
    }
    let lease = try await borrower.offer(LeaseNodeFixtures.offer(), to: LeaseNodeFixtures.grantorID)
    let request = LeaseNodeFixtures.exec(lease.id)
    _ = try await borrower.exec(request)
    let index = neighbour ? 1 : 0
    guard await leaseEventually({ serving.commands.count == index + 1 }) else {
        throw LeaseTestFailure("the command did not start")
    }
    let handle = serving.commands[index]
    let pipe = handle as? StdinPipeProcess
    let counting = handle as? CloseCountingProcess
    let legacy: LegacyStdinGrantorDouble? = grantorKind == .current
        ? LegacyStdinGrantorDouble(command: handle) : nil
    let link = StdinGridLink(rate: rate)
    let clock = StdinTestClock()
    let remote = HydrangeaLeaseRemoteProcess(
        leaseID: lease.id, execID: request.execID,
        send: { input, blob in try link.send(input, blob) }, now: { clock.now() },
        monotonic: { clock.instant() }, rules: rules)
    var outcome = StdinGridOutcome()
    func timed<T>(_ body: () async -> T) async -> T {
        let start = ContinuousClock.now
        let value = await body()
        let took = ContinuousClock.now - start
        let seconds = Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
        outcome.slowestGrantorCall = max(outcome.slowestGrantorCall, seconds)
        return value
    }
    if let neighbourLease, let neighbourPipe = serving.commands.first as? StdinPipeProcess {
        // The neighbour lease's command never reads: 1 MiB to it fills its pipe, and its writer
        // blocks (stage 1: on its own thread). Before stage 1 the grantor's actor blocked here.
        let grantorRef = grantor
        let first = WorkspaceLeaseInput.stdin(LeaseExecStdin(
            leaseID: neighbourLease.lease.id, execID: neighbourLease.exec.execID, offset: 0))
        let second = WorkspaceLeaseInput.stdin(LeaseExecStdin(
            leaseID: neighbourLease.lease.id, execID: neighbourLease.exec.execID, offset: 1024 * 1024))
        Task.detached {
            // The pipe takes the first megabyte unread; the write of the second input blocks.
            await grantorRef.receive(first, blob: Data(repeating: 0x4E, count: 1024 * 1024),
                from: LeaseNodeFixtures.borrowerID)
            await grantorRef.receive(second, blob: Data(repeating: 0x4E, count: 1024 * 1024),
                from: LeaseNodeFixtures.borrowerID)
        }
        _ = await leaseEventually(timeout: .seconds(2)) { neighbourPipe.isBlocked }
    }
    typealias Item = StdinGridLink.Item
    func deliver(_ item: Item) async {
        if let legacy {
            await legacy.receive(item.input, blob: item.blob)
        } else {
            await timed {
                await grantor.receive(item.input, blob: item.blob, from: LeaseNodeFixtures.borrowerID)
            }
            if pipeEngine {
                await stdinWriterQuiesces(grantor, leaseID: lease.id, execID: request.execID, pipe: pipe)
            }
        }
    }
    func position() async -> (UInt64, Bool) {
        if let legacy { return await legacy.position() }
        let state = await timed { await grantor.stdinState(leaseID: lease.id, execID: request.execID) }
        return (state?.received ?? 0, state?.closed ?? false)
    }
    func queueNow() async -> Int {
        guard legacy == nil,
            let state = await grantor.stdinState(leaseID: lease.id, execID: request.execID)
        else { return 0 }
        return state.queuedBytes
    }

    // Events, on the test clock.
    enum Event {
        case serialized(Item)
        case arrive(Item)
        case rejection(UInt64, Int)
        case retry
        case beat
        case beatArrives(UInt64, Bool)
        case write
        case stallEnds
        case readerResumes
        case reopen
    }
    var events: [(at: Double, order: Int, event: Event)] = []
    var order = 0
    func push(_ at: Double, _ event: Event) {
        order += 1
        events.append((at, order, event))
    }
    var t = 0.0
    var serializing = false
    // The item on the wire (taken off the queue, not yet serialised): still reachable.
    var onWire: Item?
    var mux: [Item] = []
    var propagating: [Item] = []
    var stalledUntil: Double?
    var readerPausedUntil: Double?
    var consumed: UInt64 = 0
    var cursor: UInt64 = 0
    var grantorClosed = false
    var dataIndex = 0
    var busyLateDone = false
    var stallDone = false
    var breakDone = false
    var readerStopDone = false
    var closeEarlyDone = false
    var written = 0
    var nextWrite = 0.0
    let writerRate: Double? = { if case .paced(let r) = writer { return r } else { return nil } }()
    // The borrower's retention, modelled independently, for the true-loss witness.
    var starts: [Int] = []
    var sizes: [Int] = []
    var front = 0
    var retained = 0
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
        guard outcome.trueLossAt == nil, !grantorClosed else { return }
        var reach = cursor
        let inFlight = mux + propagating + (onWire.map { [$0] } ?? []) + link.queued
        var moved = true
        while moved {
            moved = false
            for item in inFlight where item.count > 0 {
                guard let offset = item.offset else { continue }
                if offset <= reach, offset + UInt64(item.count) > reach {
                    reach = offset + UInt64(item.count)
                    moved = true
                }
            }
        }
        let oldest = front < starts.count ? UInt64(starts[front]) : UInt64(written)
        if reach < oldest, reach < UInt64(written) { outcome.trueLossAt = t }
    }
    func kickLink() {
        guard !serializing, let item = link.take() else { return }
        serializing = true
        onWire = item
        push(t + (rate.map { Double(item.count) / $0 } ?? 0), .serialized(item))
    }
    func readerReads() {
        if readerPausedUntil != nil { return }
        consumed = cursor
        pipe?.read()
    }
    func triggers() {
        let tot = UInt64(total)
        if case .stall20 = fault, !stallDone, cursor * 4 >= tot {
            stallDone = true
            stalledUntil = t + 20
            push(t + 20, .stallEnds)
        }
        if case .stallFor(let seconds) = fault, !stallDone, cursor * 4 >= tot {
            stallDone = true
            stalledUntil = t + seconds
            push(t + seconds, .stallEnds)
        }
        if case .breakMid = fault, !breakDone, cursor * 2 >= tot {
            breakDone = true
            link.breakNow()
            serializing = false
            onWire = nil
            propagating = []
            events.removeAll {
                if case .serialized = $0.event { return true }
                if case .arrive = $0.event { return true }
                return false
            }
            noteLoss()
            push(t + 1, .reopen)
        }
        if case .readerStop(let seconds) = fault, !readerStopDone, cursor * 4 >= tot {
            readerStopDone = true
            readerPausedUntil = t + seconds
            push(t + seconds, .readerResumes)
        }
        if case .closeEarly(let fraction) = fault, !closeEarlyDone, Double(cursor) >= fraction * Double(tot) {
            closeEarlyDone = true
            pipe?.closeReadEnd()
        }
    }
    func applyMux() async {
        while stalledUntil == nil, !mux.isEmpty {
            let item = mux.removeFirst()
            await deliver(item)
            (cursor, grantorClosed) = await position()
            triggers()
            // Measured before the reader reads: what the grantor held unread at this moment.
            let held = pipe != nil
                ? await queueNow() + (pipe?.unreadBytes ?? 0) : Int(cursor - min(consumed, cursor))
            outcome.maxGrantorQueue = max(outcome.maxGrantorQueue, held)
            readerReads()
        }
    }

    push(heartbeat, .beat)
    push(0, .write)
    var closedBeatSeen = false
    while true {
        if remote.isComplete {
            outcome.failedAt = t
            break
        }
        if grantorClosed {
            if cursor == UInt64(total), readerPausedUntil == nil {
                if pipeEngine {
                    pipe?.read()
                    _ = await leaseEventually(timeout: .seconds(30)) {
                        pipe?.read()
                        return pipe?.closeCount ?? 0 > 0
                    }
                } else if legacy == nil {
                    await stdinWriterSettles(grantor, remote)
                }
                outcome.completed = true
                break
            }
            if case .closeEarly = fault, closedBeatSeen, written == total || outcome.writerToldClosed { break }
        }
        outcome.maxLinkQueue = max(outcome.maxLinkQueue, link.queuedBytes)
        if t > limit || link.queuedBytes > 8 * total + 64 * 1024 * 1024 {
            outcome.timedOut = true
            break
        }
        noteLoss()
        guard let nextIndex = events.indices.min(by: {
            (events[$0].at, events[$0].order) < (events[$1].at, events[$1].order)
        }) else {
            outcome.timedOut = true
            break
        }
        let next = events.remove(at: nextIndex)
        if next.at > t {
            clock.advance(next.at - t)
            t = next.at
        }
        switch next.event {
        case .serialized(let item):
            serializing = false
            onWire = nil
            if item.generation == link.generation, !link.down {
                propagating.append(item)
                push(t + latency, .arrive(item))
            }
            kickLink()
        case .arrive(let item):
            propagating.removeAll { $0.seq == item.seq && $0.generation == item.generation }
            guard item.generation == link.generation, !link.down else { break }
            var refuse = false
            if item.count > 0, item.offset != nil {
                dataIndex += 1
                if case .busyEarly = fault, dataIndex == 3 { refuse = true }
                if case .busyLate = fault, !busyLateDone, let offset = item.offset {
                    let mark = UInt64(Double(total) * 0.8)
                    if offset <= mark, mark < offset + UInt64(item.count) {
                        refuse = true
                        busyLateDone = true
                    }
                }
            }
            if !refuse, mux.count >= LiveViewLimits.maxPendingInputs { refuse = true }
            if refuse {
                outcome.refused += 1
                push(t + latency, .rejection(item.seq, item.generation))
                break
            }
            mux.append(item)
            outcome.maxMux = max(outcome.maxMux, mux.count)
            await applyMux()
        case .rejection(let seq, let generation):
            // The borrower acts only on its current view's refusals.
            guard generation == link.generation else { break }
            if let wait = remote.inputRejected(seq: seq) {
                outcome.honoured += 1
                push(t + wait + 1e-6, .retry)
            }
        case .retry:
            remote.retryRefusedStdin()
            await link.barrier(remote)
            kickLink()
        case .beat:
            push(t + heartbeat, .beat)
            let (held, closed) = await position()
            push(t + latency, .beatArrives(held, closed))
        case .beatArrives(let held, let closed):
            remote.grantorHoldsStdin(through: held, closed: closed)
            if closed { closedBeatSeen = true }
            await link.barrier(remote)
            kickLink()
        case .write:
            guard written < total else { break }
            let piece = writerRate == nil ? total : min(c, total - written)
            do {
                if let pieceBytes {
                    var at = written
                    while at < written + piece {
                        let n = min(pieceBytes, written + piece - at)
                        try remote.writeBytes(payload[at..<(at + n)])
                        at += n
                    }
                } else {
                    try remote.writeBytes(payload[written..<(written + piece)])
                }
            } catch let error as HydrangeaLeaseClientError {
                if error == .stdinClosed { outcome.writerToldClosed = true }
                written = total
                break
            }
            noteWritten(written, written + piece)
            written += piece
            if let writerRate { nextWrite += Double(piece) / writerRate }
            if written == total { remote.closeStdin() } else { push(nextWrite, .write) }
            await link.barrier(remote)
            kickLink()
        case .stallEnds:
            stalledUntil = nil
            await applyMux()
        case .readerResumes:
            readerPausedUntil = nil
            readerReads()
            if pipeEngine {
                await stdinWriterQuiesces(grantor, leaseID: lease.id, execID: request.execID, pipe: pipe)
                (cursor, grantorClosed) = await position()
            }
        case .reopen:
            link.reopen()
            remote.channelReopened()
            // The reopened view's first frame is a heartbeat.
            let (held, closed) = await position()
            push(t + latency, .beatArrives(held, closed))
        }
        if pipeEngine, readerPausedUntil == nil {
            pipe?.read()
            await stdinWriterQuiesces(grantor, leaseID: lease.id, execID: request.execID, pipe: pipe)
        }
        (cursor, grantorClosed) = await position()
    }
    outcome.endAt = t
    if let pipe {
        if !outcome.completed { await stdinWriterQuiesces(grantor, leaseID: lease.id, execID: request.execID, pipe: pipe) }
        outcome.received = pipe.bytes
        outcome.closes = pipe.closeCount
    } else if let counting {
        if legacy == nil { await stdinWriterSettles(grantor, remote) }
        outcome.received = counting.inner.receivedBytes
        outcome.closes = counting.closeCount
    }
    outcome.extraBytes = link.handedBytes - min(written, total)
    if outcome.failedAt != nil {
        do {
            try remote.writeBytes(Data([0]))
        } catch let error as HydrangeaLeaseClientError {
            outcome.stdinLost = error == .stdinLost
        }
    }
    if let neighbourPipe = serving.commands.first as? StdinPipeProcess, neighbour {
        outcome.neighbourStillBlocked = neighbourPipe.isBlocked
        outcome.neighbourStuckWrites = neighbourPipe.stuckWrites
        neighbourPipe.exit(0)
    }
    pipe?.exit(0)
    counting?.inner.finish(0)
    await borrower.stop()
    await mesh.stop()
    return outcome
}

// MARK: - D, R8-2, R8-4 and `stdinClosed` on the remote process alone

@Suite("Lease stdin stage 1: the borrower's refusal handling (D), R8-2, R8-4, closed stdin", .serialized,
    .timeLimit(.minutes(5)))
struct LeaseStdinStage1BorrowerTests {
    private func remote(
        _ log: StdinSendLog, _ clock: StdinTestClock,
        rules: HydrangeaLeaseRemoteProcess.StdinRules = .stage1,
        failing: (@Sendable (UInt64, Bool) -> Bool)? = nil
    ) -> HydrangeaLeaseRemoteProcess {
        HydrangeaLeaseRemoteProcess(
            leaseID: UUID(), execID: UUID(),
            send: { input, blob in
                if let failing, case .stdin(let stdin) = input, failing(stdin.offset, stdin.eof) {
                    throw StdinLink.Failed()
                }
                return log.add(input, blob)
            },
            now: { clock.now() }, monotonic: { clock.instant() }, rules: rules)
    }

    private func settle(_ remote: HydrangeaLeaseRemoteProcess, _ log: StdinSendLog) async -> Bool {
        let before = log.signals
        remote.sendSignal(0)
        return await leaseEventually { log.signals == before + 1 }
    }

    @Test("A refusal re-sends from the refused input after 0.25 s, in order, coalesced, then the EOF, once")
    func aRefusalResendsFromTheRefusedInputAfterTheBackoff() async throws {
        let log = StdinSendLog()
        let clock = StdinTestClock()
        let remote = remote(log, clock)
        try remote.writeBytes(Data("abc".utf8))
        try remote.writeBytes(Data("def".utf8))
        try remote.writeBytes(Data("ghi".utf8))
        remote.closeStdin()
        #expect(await settle(remote, log))
        let refused = try #require(log.seq(ofOffset: 3, eof: false))
        #expect(remote.inputRejected(seq: refused) == HydrangeaLeaseRemoteProcess.refusalBackoff)
        let sent = log.stdin.count
        clock.advance(0.2)
        remote.retryRefusedStdin()
        #expect(await settle(remote, log))
        #expect(log.stdin.count == sent, "not before the backoff")
        clock.advance(0.051)   // just past the backoff (the instants are Doubles)
        remote.retryRefusedStdin()
        #expect(await settle(remote, log))
        let again = Array(log.stdin.dropFirst(sent))
        #expect(again.map(\.offset) == [3, 9], "from the refused input; the two chunks as one input")
        #expect(again.first?.bytes == Data("defghi".utf8))
        #expect(again.last?.eof == true)
        clock.advance(5)
        remote.retryRefusedStdin()
        #expect(await settle(remote, log))
        #expect(log.stdin.count == sent + again.count, "once")
    }

    @Test("Before stage 1 a refusal is ignored: nothing is re-sent until a probe (the reference rule)")
    func theCurrentRuleIgnoresARefusal() async throws {
        let log = StdinSendLog()
        let clock = StdinTestClock()
        let remote = remote(log, clock, rules: .current)
        try remote.writeBytes(Data("abc".utf8))
        try remote.writeBytes(Data("def".utf8))
        #expect(await settle(remote, log))
        let refused = try #require(log.seq(ofOffset: 3, eof: false))
        #expect(remote.inputRejected(seq: refused) == nil)
        clock.advance(1)
        remote.retryRefusedStdin()
        #expect(await settle(remote, log))
        #expect(log.stdin.count == 2)
    }

    @Test("Repeated refusals back off 0.25, 0.5, 1, 2, 4, 4 s; the cursor moving resets it")
    func repeatedRefusalsBackOff() async throws {
        let log = StdinSendLog()
        let clock = StdinTestClock()
        let remote = remote(log, clock)
        try remote.writeBytes(Data("abc".utf8))
        try remote.writeBytes(Data("def".utf8))
        #expect(await settle(remote, log))
        var waits: [TimeInterval] = []
        for _ in 0..<6 {
            // The newest copy of "def" is refused each time.
            let seq = try #require(log.lastSeq(ofOffset: 3, eof: false))
            let wait = try #require(remote.inputRejected(seq: seq))
            waits.append(wait)
            clock.advance(wait + 0.001)
            remote.retryRefusedStdin()
            #expect(await settle(remote, log))
        }
        #expect(waits == [0.25, 0.5, 1, 2, 4, 4])
        // The grantor takes "def": the next refusal starts again at 0.25 s.
        try remote.writeBytes(Data("ghi".utf8))
        #expect(await settle(remote, log))
        clock.advance(1)
        remote.grantorHoldsStdin(through: 6, closed: false)
        let seq = try #require(log.lastSeq(ofOffset: 6, eof: false))
        #expect(remote.inputRejected(seq: seq) == 0.25)
    }

    @Test("A refusal of an input the grantor already passed, of a probe, of an older copy, or from an earlier view is ignored")
    func refusalsThatNameNothingMissingAreIgnored() async throws {
        let log = StdinSendLog()
        let clock = StdinTestClock()
        let remote = remote(log, clock)
        try remote.writeBytes(Data(repeating: 0x61, count: 10_000))
        try remote.writeBytes(Data("tail".utf8))
        #expect(await settle(remote, log))
        // Passed: the heartbeat says the grantor holds the first chunk.
        let first = try #require(log.seq(ofOffset: 0, eof: false))
        clock.advance(1)
        remote.grantorHoldsStdin(through: 10_000, closed: false)
        #expect(remote.inputRejected(seq: first) == nil, "already acknowledged")
        // A probe at a standing cursor is refused: ignored, the next probe repeats it.
        clock.advance(5)
        remote.grantorHoldsStdin(through: 10_000, closed: false)
        clock.advance(5)
        remote.grantorHoldsStdin(through: 10_000, closed: false)
        #expect(await settle(remote, log))
        let probe = try #require(log.lastSeq(ofOffset: 10_000, eof: false))
        #expect(log.stdin.last?.bytes == Data("tai".utf8), "the probe")
        #expect(remote.inputRejected(seq: probe) == nil, "a probe")
        // An older copy: "tail" was sent again since (a reopen); the first copy's refusal names a
        // send that is no longer the last.
        let older = try #require(log.seq(ofOffset: 10_000, eof: false))
        remote.channelReopened()
        remote.grantorHoldsStdin(through: 10_000, closed: false)
        #expect(await settle(remote, log))
        #expect(remote.inputRejected(seq: older) == nil, "an earlier view's input seq names nothing now")
        let newest = try #require(log.lastSeq(ofOffset: 10_000, eof: false))
        #expect(remote.inputRejected(seq: newest) != nil, "the current view's copy is honoured")
        #expect(remote.refusalCount == 1)
    }

    @Test("R8-2: a probe's proof and a later chunk's failed send at the same heartbeat go back from the proven chunk")
    func aProofAndAFailedSendGoBackFromTheProvenChunk() async throws {
        for rules in [HydrangeaLeaseRemoteProcess.StdinRules.stage1, .stage1.subtracting(.provenFirst)] {
            let log = StdinSendLog()
            let clock = StdinTestClock()
            let once = FailOnce()
            let remote = remote(log, clock, rules: rules, failing: { offset, eof in
                // The first copy of the second chunk fails to send.
                offset == 10_000 && !eof && !once.used()
            })
            try remote.writeBytes(Data(repeating: 0x61, count: 10_000))
            #expect(await settle(remote, log))
            // The cursor stands at 0: a probe of chunk 0 (4096 bytes) goes out.
            clock.advance(5)
            remote.grantorHoldsStdin(through: 0, closed: false)
            clock.advance(5)
            remote.grantorHoldsStdin(through: 0, closed: false)
            #expect(await settle(remote, log))
            #expect(log.stdin.last.map { $0.offset == 0 && $0.bytes.count == 4096 } == true)
            // Then chunk 1, whose send fails.
            try remote.writeBytes(Data(repeating: 0x62, count: 10_000))
            #expect(await settle(remote, log))
            let sent = log.stdin.count
            // The heartbeat finds the cursor at the probe's end (proof) and chunk 1 stale.
            clock.advance(5)
            remote.grantorHoldsStdin(through: 4096, closed: false)
            #expect(await settle(remote, log))
            let again = Array(log.stdin.dropFirst(sent))
            if rules.contains(.provenFirst) {
                #expect(again.first?.offset == 4096, "from the proven chunk, trimmed at the cursor")
                #expect(again.reduce(0) { $0 + $1.bytes.count } == 20_000 - 4096)
            } else {
                #expect(again.first?.offset == 10_000, "the reference rule: from the stale chunk only")
            }
        }
    }

    @Test("R8-4: a go-back of 3000 ten-byte lines is two inputs (one of 30000 bytes and the EOF), not 3001")
    func aGoBackOfManyLinesIsCoalesced() async throws {
        for rules in [HydrangeaLeaseRemoteProcess.StdinRules.stage1, .stage1.subtracting(.coalesceGoBack)] {
            let log = StdinSendLog()
            let clock = StdinTestClock()
            let remote = remote(log, clock, rules: rules)
            var all = Data()
            for line in 0..<3000 {
                let bytes = Data(String(format: "line %04d\n", line).utf8)
                all.append(bytes)
                try remote.writeBytes(bytes)
            }
            remote.closeStdin()
            #expect(await settle(remote, log))
            let sent = log.stdin.count
            remote.channelReopened()
            remote.grantorHoldsStdin(through: 0, closed: false)
            #expect(await settle(remote, log))
            let again = Array(log.stdin.dropFirst(sent))
            var joined = Data()
            for input in again where !input.eof { joined.append(input.bytes) }
            #expect(joined == all, "the same bytes, in order")
            if rules.contains(.coalesceGoBack) {
                #expect(again.count == 2)
            } else {
                #expect(again.count == 3001)
            }
        }
    }

    @Test("Stdin closed on the grantor without this side closing it: a later write throws stdinClosed; after our own EOF it does not")
    func aWriteAfterTheCommandClosedItsStdinThrows() async throws {
        let log = StdinSendLog()
        let clock = StdinTestClock()
        let remote = remote(log, clock)
        try remote.writeBytes(Data("abc".utf8))
        #expect(await settle(remote, log))
        remote.grantorHoldsStdin(through: 3, closed: true)
        #expect(throws: HydrangeaLeaseClientError.stdinClosed) { try remote.writeBytes(Data("more".utf8)) }
        #expect(HydrangeaLeaseClientError.stdinClosed.localizedDescription.contains("closed"))
        #expect(!remote.isComplete, "the process itself is not failed: its output and exit still come")

        let own = self.remote(StdinSendLog(), clock)
        try own.writeBytes(Data("abc".utf8))
        own.closeStdin()
        own.grantorHoldsStdin(through: 3, closed: true)
        #expect(throws: Never.self) { try own.writeBytes(Data("ignored".utf8)) }

        let reference = self.remote(StdinSendLog(), clock, rules: .current)
        try reference.writeBytes(Data("abc".utf8))
        reference.grantorHoldsStdin(through: 3, closed: true)
        #expect(throws: Never.self) { try reference.writeBytes(Data("more".utf8)) }
    }

    @Test("The mux's refusal frame decodes to its input seq; nothing else does")
    func theRefusalFrameDecodes() {
        let frame: JSONValue = .object(["inputRejected": .number(42), "reason": .string("busy")])
        #expect(HydrangeaLeaseBorrower.refusedInputSeq(frame) == 42)
        #expect(HydrangeaLeaseBorrower.refusedInputSeq(.object(["inputRejected": .number(-1)])) == nil)
        #expect(HydrangeaLeaseBorrower.refusedInputSeq(.object(["inputRejected": .number(1.5)])) == nil)
        #expect(HydrangeaLeaseBorrower.refusedInputSeq(.object(["type": .string("heartbeat")])) == nil)
        #expect(HydrangeaLeaseBorrower.refusedInputSeq(.null) == nil)
    }

    @Test("A mux that stays full: the first round sends everything retained, each later round one input; the cursor moving gives the window back")
    func aMuxThatStaysFullIsProbedWithOneInputPerRound() async throws {
        let log = StdinSendLog(keepsBlobs: false)
        let clock = StdinTestClock()
        let remote = remote(log, clock)
        let piece = 200 * 1024
        let pieces = 8
        for _ in 0..<pieces { try remote.writeBytes(Data(repeating: 0x61, count: piece)) }
        #expect(await settle(remote, log))
        func refuseAll(offsets: [UInt64]) async throws -> TimeInterval? {
            var wait: TimeInterval?
            for offset in offsets {
                let seq = try #require(log.lastSeq(ofOffset: offset, eof: false))
                if let due = remote.inputRejected(seq: seq) { wait = due }
            }
            return wait
        }
        let all = (0..<pieces).map { UInt64($0 * piece) }
        // The whole window was refused: ONE retry is scheduled, not one per refusal.
        let first = try await refuseAll(offsets: all)
        #expect(first == HydrangeaLeaseRemoteProcess.refusalBackoff)
        #expect(remote.refusalCount == pieces)
        clock.advance(first! + 0.001)
        remote.retryRefusedStdin()
        #expect(await settle(remote, log))
        #expect(log.stdin.count == 2 * pieces, "round 0: everything retained from the lowest refused input, once")
        #expect(remote.resentStdinBytes == pieces * piece)
        // Refused again, and again: every later round is ONE input, the lowest refused.
        var wait = try await refuseAll(offsets: all)
        for round in 1...6 {
            clock.advance(try #require(wait) + 0.001)
            remote.retryRefusedStdin()
            #expect(await settle(remote, log))
            #expect(log.stdin.count == 2 * pieces + round, "round \(round): one input")
            #expect(log.stdin.last?.offset == 0, "the lowest refused input")
            #expect(remote.resentStdinBytes == (pieces + round) * piece)
            let seq = try #require(log.lastSeq(ofOffset: 0, eof: false))
            wait = remote.inputRejected(seq: seq)
        }
        // The grantor took the first input: refusals start from the beginning again and the rest of
        // the window goes at once (rule 1 of the heartbeat), in order.
        let before = log.stdin.count
        remote.grantorHoldsStdin(through: UInt64(piece), closed: false)
        #expect(await settle(remote, log))
        let sent = Array(log.stdin.dropFirst(before))
        #expect(sent.map(\.offset) == (1..<pieces).map { UInt64($0 * piece) }, "the window again, from the next refused input")
        #expect(remote.refusalRounds == 1)
    }

    @Test("A refusal that comes in before the send registered is applied when it registers; the heartbeat sends it again")
    func aRefusalBeforeTheSendRegisteredIsNotLost() async throws {
        let log = StdinSendLog()
        let clock = StdinTestClock()
        let gate = StdinTestGate()
        let remote = HydrangeaLeaseRemoteProcess(
            leaseID: UUID(), execID: UUID(),
            send: { input, blob in
                let seq = log.add(input, blob)
                if case .stdin(let stdin) = input, stdin.offset == 0, !stdin.eof { await gate.wait() }
                return seq
            },
            now: { clock.now() }, monotonic: { clock.instant() }, rules: .stage1)
        try remote.writeBytes(Data("abc".utf8))
        #expect(await leaseEventually { log.stdin.count == 1 })
        // The transport has the input (seq 1) and has not returned yet: the mux's refusal arrives.
        #expect(remote.inputRejected(seq: 1) == nil)
        await gate.open()
        #expect(await settle(remote, log))
        #expect(remote.refusalCount == 1, "applied once the send registered")
        remote.grantorHoldsStdin(through: 0, closed: false)
        #expect(await settle(remote, log))
        #expect(log.stdin.map(\.offset) == [0, 0], "sent again at the next heartbeat")
        #expect(log.stdin.last?.bytes == Data("abc".utf8))
    }
}

/// One failure, for the R8-2 test's failing send.
final class FailOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var spent = false
    /// False the first time (and marks it), true after.
    func used() -> Bool {
        lock.withLock {
            defer { spent = true }
            return spent
        }
    }
}

/// Holds a send until the test opens it (a transport that has the input and has not returned).
actor StdinTestGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

// MARK: - C on the grantor: the writer off the actor

@Suite("Lease stdin stage 1: the grantor's writer off its actor (C)", .serialized, .timeLimit(.minutes(10)))
struct LeaseStdinStage1GrantorTests {
    typealias F = LeaseNodeFixtures

    /// A lease and a command (a pipe nobody reads) on the real grantor.
    private struct PipeRig {
        let mesh: LeaseTestMesh
        let borrower: HydrangeaLeaseBorrower
        let grantor: HydrangeaLeaseGrantor
        let serving: StdinCommandServing
        let lease: MeshWorkspaceLease
        let request: LeaseExecRequest
        let pipe: StdinPipeProcess

        func stdin(_ offset: UInt64, _ bytes: Data, eof: Bool = false) async {
            await grantor.receive(
                .stdin(LeaseExecStdin(leaseID: lease.id, execID: request.execID, offset: offset, eof: eof)),
                blob: bytes, from: F.borrowerID)
        }
        func state() async -> HydrangeaLeaseGrantor.StdinState? {
            await grantor.stdinState(leaseID: lease.id, execID: request.execID)
        }
    }

    private func pipeRig(safety: TimeInterval = 30, cap: Int? = nil) async throws -> PipeRig {
        let serving = StdinCommandServing { _, _ in StdinPipeProcess(safety: safety) }
        let mesh = try await LeaseTestMesh.make(runServing: serving)
        let client = try await mesh.connect()
        let borrower = mesh.borrower(over: client)
        let grantor = try await mesh.grantor()
        if let cap { await grantor.setUnpacedStdinQueueBytes(cap) }
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        let request = F.exec(lease.id)
        _ = try await borrower.exec(request)
        guard await leaseEventually({ serving.commands.count == 1 }),
            let pipe = serving.commands.first as? StdinPipeProcess
        else { throw LeaseTestFailure("the command did not start") }
        _ = await leaseEventually { await grantor.stdinState(leaseID: lease.id, execID: request.execID) != nil }
        return PipeRig(
            mesh: mesh, borrower: borrower, grantor: grantor, serving: serving, lease: lease,
            request: request, pipe: pipe)
    }

    /// 1 MiB to a command that reads nothing: its pipe fills and its writer's write blocks on its
    /// own thread; the grantor's actor answers at once.
    private func blockWriter(_ rig: PipeRig) async -> Bool {
        let started = ContinuousClock.now
        await rig.stdin(0, Data(repeating: 0x41, count: 1024 * 1024))    // the pipe takes it, unread
        await rig.stdin(1024 * 1024, Data(repeating: 0x41, count: 1024))  // this write blocks
        let answered = ContinuousClock.now - started < .seconds(5)
        let blocked = await leaseEventually { rig.pipe.isBlocked }
        return answered && blocked && rig.pipe.activeWriteCount == 1
    }

    @Test("A command that does not read its stdin blocks only its own writer: the grantor answers, the cursor counts what it received")
    func aFullPipeDoesNotBlockTheGrantor() async throws {
        let rig = try await pipeRig()
        #expect(await blockWriter(rig))
        let state = try #require(await rig.state())
        #expect(state.received == 1024 * 1024 + 1024, "received into the writer: the meaning the borrower knows")
        #expect(state.writing && !state.idle)
        // More input is taken while the write is blocked.
        await rig.stdin(1024 * 1024 + 1024, Data(repeating: 0x42, count: 1024))
        #expect(await rig.state()?.received == 1024 * 1024 + 2048)
        // The command reads: everything arrives once, in order.
        for _ in 0..<64 where rig.pipe.bytes.count < 1024 * 1024 + 2048 {
            rig.pipe.read()
            await stdinWriterQuiesces(rig.grantor, leaseID: rig.lease.id, execID: rig.request.execID, pipe: rig.pipe)
        }
        var expected = Data(repeating: 0x41, count: 1024 * 1024 + 1024)
        expected.append(Data(repeating: 0x42, count: 1024))
        #expect(rig.pipe.bytes == expected)
        rig.pipe.exit(0)
        await rig.borrower.stop()
        await rig.mesh.stop()
    }

    @Test("A failed write (the command closed its stdin) closes stdin and reports it closed; nothing is delivered after")
    func aFailedPipeWriteClosesStdinAndSaysSo() async throws {
        let rig = try await pipeRig()
        await rig.stdin(0, Data("first".utf8))
        await stdinWriterQuiesces(rig.grantor, leaseID: rig.lease.id, execID: rig.request.execID, pipe: rig.pipe)
        #expect(rig.pipe.bytes == Data("first".utf8))
        rig.pipe.closeReadEnd()
        await rig.stdin(5, Data("second".utf8))
        #expect(await leaseEventually { await rig.state()?.closed == true }, "reported closed")
        #expect(await leaseEventually { rig.pipe.closeCount == 1 }, "the command's stdin closed once")
        await rig.stdin(11, Data("third".utf8))
        await rig.stdin(11, Data(), eof: true)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(rig.pipe.bytes == Data("first".utf8), "nothing after the failed write")
        #expect(rig.pipe.closeCount == 1)
        #expect(rig.pipe.activeWriteCount == 0)
        rig.pipe.exit(0)
        await rig.borrower.stop()
        await rig.mesh.stop()
    }

    @Test("A blocked write is released when the command exits: its thread ends")
    func aBlockedWriteEndsWhenTheCommandExits() async throws {
        let rig = try await pipeRig()
        #expect(await blockWriter(rig))
        rig.pipe.exit(0)
        #expect(await leaseEventually { rig.pipe.activeWriteCount == 0 })
        #expect(rig.pipe.stuckWrites == 0)
        #expect(await leaseEventually { await rig.state() == nil }, "the grantor forgot the command's stdin")
        await rig.borrower.stop()
        await rig.mesh.stop()
    }

    @Test("A blocked write is released when the lease ends (the borrower releases it): the command is killed, the thread ends")
    func aBlockedWriteEndsWhenTheLeaseEnds() async throws {
        let rig = try await pipeRig()
        #expect(await blockWriter(rig))
        await rig.borrower.release(rig.lease.id)
        #expect(await leaseEventually { rig.pipe.receivedSignals.contains(SIGKILL) })
        #expect(await leaseEventually { rig.pipe.activeWriteCount == 0 })
        #expect(rig.pipe.stuckWrites == 0)
        #expect(await rig.state() == nil)
        await rig.borrower.stop()
        await rig.mesh.stop()
    }

    @Test("A blocked write is released when the grantor forgets the command (a newer owner fences the lease)")
    func aBlockedWriteEndsWhenTheGrantorForgetsTheCommand() async throws {
        let rig = try await pipeRig()
        #expect(await blockWriter(rig))
        let offer = F.offer()
        await rig.grantor.observeOwnerGeneration((offer.ownerGeneration ?? 1) + 5, for: offer.sessionID)
        #expect(await leaseEventually { rig.pipe.receivedSignals.contains(SIGKILL) })
        #expect(await leaseEventually { rig.pipe.activeWriteCount == 0 })
        #expect(rig.pipe.stuckWrites == 0)
        #expect(await rig.state() == nil)
        await rig.borrower.stop()
        await rig.mesh.stop()
    }

    @Test("A blocked write is released when the node stops")
    func aBlockedWriteEndsWhenTheNodeStops() async throws {
        let rig = try await pipeRig()
        #expect(await blockWriter(rig))
        await rig.grantor.stop()
        #expect(await leaseEventually { rig.pipe.receivedSignals.contains(SIGKILL) })
        #expect(await leaseEventually { rig.pipe.activeWriteCount == 0 })
        #expect(rig.pipe.stuckWrites == 0)
        await rig.borrower.stop()
        await rig.mesh.stop()
    }

    @Test("The queue bound: at the cap the next input is dropped like a gap (the cursor stays), and taken once there is room")
    func aFullQueueDropsTheInputAsAGap() async throws {
        let rig = try await pipeRig(cap: 512 * 1024)
        let pipe = rig.pipe
        let payload = stdinPattern(1024 * 1024)
        let k256 = 256 * 1024
        func send(_ chunk: Int) async {
            await rig.stdin(UInt64(chunk * k256), Data(payload[(chunk * k256)..<((chunk + 1) * k256)]))
            await stdinWriterQuiesces(rig.grantor, leaseID: rig.lease.id, execID: rig.request.execID, pipe: pipe)
        }
        func received() async -> UInt64? { await rig.state()?.received }
        await send(0)     // taken by the pipe (empty): 256 KiB unread
        await send(1)     // its write blocks (the pipe holds more than 64 KiB): 256 KiB queued
        await send(2)     // queued: 512 KiB, the bound
        #expect(await received() == UInt64(3 * k256))
        await send(3)     // past the bound: a gap
        #expect(await received() == UInt64(3 * k256), "refused: the cursor did not move")
        #expect(pipe.bytes.count == k256)
        pipe.read()       // the command reads: room again
        await stdinWriterQuiesces(rig.grantor, leaseID: rig.lease.id, execID: rig.request.execID, pipe: pipe)
        await send(3)     // sent again (the borrower's repair): taken now
        #expect(await received() == UInt64(4 * k256))
        for _ in 0..<16 where pipe.bytes.count < payload.count {
            pipe.read()
            await stdinWriterQuiesces(rig.grantor, leaseID: rig.lease.id, execID: rig.request.execID, pipe: pipe)
        }
        #expect(stdinSameBytes(pipe.bytes, payload), "every byte once, in order")
        let peak = await rig.state()?.peakQueuedBytes ?? 0
        #expect(peak <= 512 * 1024, "never above the bound (\(peak) B)")
        pipe.exit(0)
        await rig.borrower.stop()
        await rig.mesh.stop()
    }
}

// MARK: - The grid: the design's table, before and after, and the compatibility runs

enum StdinGrid {
    static let K = 1024
    static let M = 1024 * 1024
    static let payload = stdinPattern(100 * 1024 * 1024)
    static let rates: [Double?] = [5 * 1024, 10 * 1024, 100 * 1024, 400 * 1024, 4 * 1024 * 1024, nil]
    static let multipliers: [Double?] = [nil, 0.5, 1.5, 2, 3, 10]   // nil: burst
    static let totals = [1, 20, 64]
    static let faults: [StdinGridFault] = [.none, .busyEarly, .busyLate, .breakMid, .stall20, .readerStop(300)]

    static func rateLabel(_ rate: Double?) -> String {
        guard let rate else { return "unl" }
        return rate >= Double(M) ? "\(Int(rate) / M)M" : "\(Int(rate) / K)K"
    }
    static func writerLabel(_ multiplier: Double?) -> String {
        guard let multiplier else { return "burst" }
        return multiplier == multiplier.rounded() ? "\(Int(multiplier))" : "\(multiplier)"
    }
    /// The sim's time bound: 4 x total / min(effective rate, base x (0.5 for the 0.5 writer)) + 3000.
    static func limit(rate: Double?, multiplier: Double?, total: Int) -> Double {
        let base = rate ?? Double(4 * M)
        let effective = rate ?? 1e9
        return 4 * Double(total) / min(effective, base * (multiplier == 0.5 ? 0.5 : 1)) + 3000
    }
    static func writer(rate: Double?, multiplier: Double?) -> StdinWriter {
        guard let multiplier else { return .burst }
        return .paced(multiplier * (rate ?? Double(4 * M)))
    }

    static func line(_ mode: String, _ rate: Double?, _ multiplier: Double?, _ total: Int,
        _ fault: StdinGridFault, _ o: StdinGridOutcome) -> String
    {
        let extra = Double(max(0, o.extraBytes)) / Double(M)
        return "STDIN-GRID\t\(mode)\t\(rateLabel(rate))\t\(writerLabel(multiplier))\t\(total)\t\(fault)\t"
            + "\(o.verdict)\t\(String(format: "%.1f", o.completed ? o.endAt : (o.failedAt ?? o.endAt)))\t"
            + "\(o.trueLossAt.map { String(format: "%.1f", $0) } ?? "-")\t\(String(format: "%.2f", extra))\t"
            + "\(o.refused)\t\(o.honoured)\t\(String(format: "%.2f", Double(o.maxGrantorQueue) / Double(M)))\t\(o.maxMux)"
    }

    /// The invariants every run keeps, whatever its verdict.
    static func expectSafe(_ o: StdinGridOutcome, _ total: Int, _ label: String) {
        #expect(!o.timedOut, "\(label): ended by its own bound")
        #expect(o.closes <= 1, "\(label): closed at most once")
        #expect(stdinSameBytes(o.received, payload.prefix(o.received.count)), "\(label): no byte twice, none out of order")
        if o.completed {
            #expect(o.received.count == total && o.closes == 1, "\(label): every byte, closed once")
        }
        if o.trueLossAt != nil {
            #expect(o.stdinLost, "\(label): a real loss fails visibly with stdinLost")
        }
    }
}

@Suite("Lease stdin stage 1: the design's grid on the link model, before and after, both peer versions", .serialized,
    .timeLimit(.minutes(60)))
struct LeaseStdinStage1GridTests {
    @Test("rate x writer x size x fault: stage 1 never worse than the current rules, in both peer pairings", arguments: StdinGrid.rates)
    func grid(rate: Double?) async throws {
        let started = ContinuousClock.now
        var counts: [String: [String: Int]] = [:]
        for multiplier in StdinGrid.multipliers {
            for total in StdinGrid.totals {
                for fault in StdinGrid.faults {
                    let bytes = total * StdinGrid.M
                    let writer = StdinGrid.writer(rate: rate, multiplier: multiplier)
                    let limit = StdinGrid.limit(rate: rate, multiplier: multiplier, total: bytes)
                    let label = "\(StdinGrid.rateLabel(rate)) \(StdinGrid.writerLabel(multiplier)) \(total) MiB \(fault)"
                    var verdicts: [String: StdinGridOutcome] = [:]
                    for (mode, rules, grantor) in [
                        ("legacy", HydrangeaLeaseRemoteProcess.StdinRules.current, StdinGridGrantor.stage1),
                        ("stage1", .stage1, .stage1),
                        ("compat", .stage1, .current),
                    ] {
                        let outcome = try await runStdinGrid(
                            rate: rate, writer: writer, total: bytes, fault: fault, rules: rules,
                            grantorKind: grantor, payload: StdinGrid.payload, limit: limit)
                        StdinGrid.expectSafe(outcome, bytes, "\(mode) \(label)")
                        print(StdinGrid.line(mode, rate, multiplier, total, fault, outcome))
                        verdicts[mode] = outcome
                        counts[mode, default: [:]][outcome.verdict + (outcome.trueLossAt == nil ? "" : "+loss"), default: 0] += 1
                    }
                    if verdicts["legacy"]?.completed == true {
                        #expect(verdicts["stage1"]?.completed == true, "\(label): stage 1 is not worse (current rules completed)")
                        #expect(verdicts["compat"]?.completed == true, "\(label): a stage-1 borrower with a current grantor is not worse")
                    }
                }
            }
        }
        for (mode, byVerdict) in counts.sorted(by: { $0.key < $1.key }) {
            print("STDIN-GRID-SUMMARY\t\(StdinGrid.rateLabel(rate))\t\(mode)\t\(byVerdict.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))\t\(ContinuousClock.now - started)")
        }
    }

    @Test("The queue bound, for the owner: the reader-stop rows on the pipe engine with no bound and with 64 MiB", arguments: StdinGrid.rates)
    func readerStopRowsWithAndWithoutTheBound(rate: Double?) async throws {
        for multiplier in StdinGrid.multipliers {
            for total in StdinGrid.totals {
                let bytes = total * StdinGrid.M
                let limit = StdinGrid.limit(rate: rate, multiplier: multiplier, total: bytes)
                for (mode, cap) in [("pipe-nocap", Int?.none), ("pipe-cap64", 64 * StdinGrid.M)] {
                    let outcome = try await runStdinGrid(
                        rate: rate, writer: StdinGrid.writer(rate: rate, multiplier: multiplier), total: bytes,
                        fault: .readerStop(300), rules: .stage1, engine: .pipe(cap: cap),
                        payload: StdinGrid.payload, limit: limit)
                    StdinGrid.expectSafe(outcome, bytes, "\(mode) \(StdinGrid.rateLabel(rate)) \(StdinGrid.writerLabel(multiplier)) \(total)")
                    print(StdinGrid.line(mode, rate, multiplier, total, .readerStop(300), outcome))
                }
            }
        }
    }
}

// MARK: - The rows the last review asked for, the isolation property, the bound's own rows

@Suite("Lease stdin stage 1: new rows and the isolation property on the link model", .serialized,
    .timeLimit(.minutes(30)))
struct LeaseStdinStage1RowTests {
    let K = 1024
    let M = 1024 * 1024


    @Test("A mux that refuses for minutes (R8-6): what the borrower re-sends and keeps queued stays bounded, and the transfer completes when it recovers",
        arguments: [Double?.none, 400.0 * 1024, 4.0 * 1024 * 1024], [120.0, 600.0])
    func aMuxThatRefusesForMinutesCostsABoundedResend(rate: Double?, stall: Double) async throws {
        let total = 16 * M
        let window = HydrangeaLeaseRemoteProcess.maxRetainedStdinBytes
        let outcome = try await runStdinGrid(
            rate: rate, writer: .burst, total: total, fault: .stallFor(stall), rules: .stage1,
            payload: StdinGrid.payload, limit: StdinGrid.limit(rate: rate, multiplier: nil, total: total) + stall,
            pieceBytes: 64 * K)
        let label = "\(StdinGrid.rateLabel(rate)) 16 MiB in 64 KiB inputs, mux stalled \(Int(stall)) s"
        print(StdinGrid.line("stage1", rate, nil, 16, .stallFor(stall), outcome))
        StdinGrid.expectSafe(outcome, total, label)
        #expect(outcome.completed, "\(label): completes once the consumer catches up")
        // The window once (the first round), then one input per backoff and per heartbeat while the
        // mux stays full (256 KiB at most each), then the window once more when the cursor moves.
        // Before the fix: a window per backoff and heartbeat (2136 MiB for 600 s at no link rate).
        let rounds = Int(stall / HydrangeaLeaseRemoteProcess.refusalBackoffCap + stall / 5) + 16
        let bound = 2 * window + rounds * HydrangeaLeaseRemoteProcess.maxStdinChunkBytes + 4 * M
        #expect(outcome.extraBytes <= bound, "\(label): re-sent \(outcome.extraBytes / M) MiB, bound \(bound / M) MiB")
        #expect(outcome.maxLinkQueue <= window + 2 * M, "\(label): the transport's queue held \(outcome.maxLinkQueue / K) KiB")
        // Recovers within a backoff and a heartbeat of the stall's end, plus what the link needs.
        let transfer = rate.map { Double(total) / $0 } ?? 0
        #expect(outcome.endAt <= stall + 20 + transfer, "\(label): done at \(outcome.endAt) s")
    }

    @Test("Review 8's band: writers at 1.5 and 3 times a 100 KiB/s link with a busy refusal complete, every byte once", arguments: [1.5, 3.0])
    func reviewEightsBand(multiplier: Double) async throws {
        for total in [20 * M, 64 * M] {
            for fault in [StdinGridFault.busyEarly, .busyLate] {
                let rate = Double(100 * K)
                let outcome = try await runStdinGrid(
                    rate: rate, writer: .paced(multiplier * rate), total: total, fault: fault, rules: .stage1,
                    payload: StdinGrid.payload, limit: StdinGrid.limit(rate: rate, multiplier: multiplier, total: total))
                let label = "100K x\(multiplier) \(total / M) MiB \(fault)"
                StdinGrid.expectSafe(outcome, total, label)
                print(StdinGrid.line("stage1", rate, multiplier, total / M, fault, outcome))
                #expect(outcome.completed, "\(label): completes (\(outcome.verdict) at \(outcome.failedAt ?? outcome.endAt) s)")
                #expect(outcome.honoured >= 1, "\(label): the refusal was acted on without a probe")
            }
        }
    }

    @Test("A command that reads nothing for 60 s or 10 min, then everything: completes on both engines; past the bound and retention it fails visibly")
    func aReaderThatPausesThenReadsEverything() async throws {
        let rate = Double(4 * M)
        for pause in [60.0, 600.0] {
            for (mode, engine) in [("instant", StdinGridEngine.instant), ("pipe-cap64", .pipe(cap: 64 * M))] {
                for total in [20 * M, 64 * M] {
                    let outcome = try await runStdinGrid(
                        rate: rate, writer: .burst, total: total, fault: .readerStop(pause), rules: .stage1,
                        engine: engine, payload: StdinGrid.payload, limit: pause + 3000)
                    let label = "\(mode) 4M burst \(total / M) MiB pause \(Int(pause)) s"
                    StdinGrid.expectSafe(outcome, total, label)
                    print(StdinGrid.line(mode, rate, nil, total / M, .readerStop(pause), outcome))
                    #expect(outcome.completed, "\(label): completes")
                    #expect(outcome.endAt >= pause, "\(label): after the pause")
                }
            }
            // 100 MiB with the 64 MiB bound: the command read the first quarter before it paused, so
            // the writer is 75 MiB ahead of its reads: within the bound (64) plus the retention (16).
            // The refused tail is still retained: repaired, every byte once.
            let total = 100 * M
            let within = try await runStdinGrid(
                rate: rate, writer: .burst, total: total, fault: .readerStop(pause), rules: .stage1,
                engine: .pipe(cap: 64 * M), payload: StdinGrid.payload, limit: pause + 3000)
            StdinGrid.expectSafe(within, total, "pipe-cap64 100 MiB pause \(Int(pause)) s")
            print(StdinGrid.line("pipe-cap64", rate, nil, 100, .readerStop(pause), within))
            #expect(within.completed, "within the bound plus retention: completes")
            #expect(within.maxGrantorQueue <= 64 * M + 64 * K + 256 * K, "the grantor held at most the bound (\(within.maxGrantorQueue) B)")
            // More than the bound plus the retention ahead of what the command read (a 32 MiB bound:
            // 25 MiB read, 32 MiB held, 16 MiB retained of 100): the bytes past the bound are refused
            // and leave retention: a real loss, failed visibly with stdinLost, nothing twice.
            let beyond = try await runStdinGrid(
                rate: rate, writer: .burst, total: total, fault: .readerStop(pause), rules: .stage1,
                engine: .pipe(cap: 32 * M), payload: StdinGrid.payload, limit: pause + 3000)
            let label = "pipe-cap32 4M burst 100 MiB pause \(Int(pause)) s"
            StdinGrid.expectSafe(beyond, total, label)
            print(StdinGrid.line("pipe-cap32", rate, nil, 100, .readerStop(pause), beyond))
            #expect(beyond.stdinLost && beyond.trueLossAt != nil, "\(label): fails with stdinLost after a real loss")
            #expect(beyond.maxGrantorQueue <= 32 * M + 64 * K + 256 * K, "\(label): the grantor held at most the bound (\(beyond.maxGrantorQueue) B)")
        }
    }

    @Test("The bound filled: the next input is a gap, the reader resumes, the go-back repairs it, every byte once")
    func aFilledBoundIsRepairedByTheGoBack() async throws {
        let rate = Double(4 * M)
        let total = 10 * M
        let outcome = try await runStdinGrid(
            rate: rate, writer: .burst, total: total, fault: .readerStop(60), rules: .stage1,
            engine: .pipe(cap: 4 * M), payload: StdinGrid.payload, limit: 3000)
        StdinGrid.expectSafe(outcome, total, "cap 4 MiB, 10 MiB burst, pause 60 s")
        print(StdinGrid.line("pipe-cap4", rate, nil, 10, .readerStop(60), outcome))
        #expect(outcome.completed)
        #expect(outcome.extraBytes > 0, "the gap was repaired by sending again")
        #expect(outcome.maxGrantorQueue <= 4 * M + 64 * K + 256 * K, "(\(outcome.maxGrantorQueue) B)")
    }

    @Test("A command that closes its stdin with bytes in flight: the writer is told, nothing is delivered after, nothing hangs")
    func aCommandThatClosesItsStdinEarly() async throws {
        let rate = Double(400 * K)
        let total = 20 * M
        for rules in [HydrangeaLeaseRemoteProcess.StdinRules.stage1, .current] {
            let outcome = try await runStdinGrid(
                rate: rate, writer: .paced(rate / 2), total: total, fault: .closeEarly(0.5), rules: rules,
                engine: .pipe(cap: 64 * M), payload: StdinGrid.payload, limit: 3000)
            let label = "close early, rules \(rules.rawValue)"
            #expect(!outcome.timedOut, "\(label): ended")
            #expect(outcome.closes == 1, "\(label): the command's stdin closed once")
            #expect(stdinSameBytes(outcome.received, StdinGrid.payload.prefix(outcome.received.count)), "\(label)")
            #expect(outcome.received.count < total, "\(label): nothing after the close")
            if rules.contains(.closedThrows) {
                #expect(outcome.writerToldClosed, "\(label): the writer sees stdinClosed")
            }
            print(StdinGrid.line(rules == .stage1 ? "stage1" : "legacy", rate, 0.5, 20, .closeEarly(0.5), outcome))
        }
    }

    @Test("Isolation: a neighbour lease's command that never reads does not slow another lease's 20 MiB, nor the heartbeats")
    func aCommandThatDoesNotReadStallsOnlyItself() async throws {
        let rate = Double(4 * M)
        let total = 20 * M
        let control = try await runStdinGrid(
            rate: rate, writer: .burst, total: total, fault: .none, rules: .stage1,
            payload: StdinGrid.payload, limit: 3000)
        let started = ContinuousClock.now
        let outcome = try await runStdinGrid(
            rate: rate, writer: .burst, total: total, fault: .none, rules: .stage1,
            payload: StdinGrid.payload, limit: 3000, neighbour: true)
        let wall = ContinuousClock.now - started
        StdinGrid.expectSafe(outcome, total, "isolation")
        #expect(outcome.completed, "the other lease's transfer completes")
        #expect(abs(outcome.endAt - control.endAt) <= 1, "at the link's rate: \(outcome.endAt) s vs \(control.endAt) s alone")
        #expect(outcome.neighbourStillBlocked && outcome.neighbourStuckWrites == 0,
            "the neighbour's write stayed blocked on its own thread the whole time, never timed out")
        #expect(outcome.slowestGrantorCall < 5, "every call to the grantor answered promptly (slowest \(outcome.slowestGrantorCall) s)")
        print("STDIN-ISOLATION\tcontrol end \(control.endAt) s, slowest call \(control.slowestGrantorCall) s\twith neighbour end \(outcome.endAt) s, slowest call \(outcome.slowestGrantorCall) s\twall \(wall)")
    }
}

// MARK: - D end to end: the real mux refuses, the real borrower repairs

@Suite("Lease stdin stage 1: a busy refusal from the real mux is repaired by the real borrower without a probe", .serialized,
    .timeLimit(.minutes(5)))
struct LeaseStdinStage1MuxTests {
    typealias F = LeaseNodeFixtures

    @Test("The view's input loop stalls behind an offer (R8-6): past 64 queued inputs the mux refuses; the borrower re-sends after the backoff, before any heartbeat")
    func aRealBusyRefusalIsRepairedWithoutAProbe() async throws {
        let serving = StdinCommandServing(gatedOffer: 2) { _, fake in CloseCountingProcess(fake) }
        let mesh = try await LeaseTestMesh.make(runServing: serving)
        let client = try await mesh.connect()
        let borrower = mesh.borrower(over: client)
        let lease = try await borrower.offer(F.offer(), to: F.grantorID)
        let handle = try await borrower.exec(F.exec(lease.id))
        #expect(await leaseEventually { serving.commands.count == 1 })
        let command = try #require(serving.commands.first as? CloseCountingProcess)
        // A second lease's admission waits in `acquire`: the view's input loop waits with it.
        let second = Task { try await borrower.offer(F.offer(), to: F.grantorID) }
        try? await Task.sleep(for: .milliseconds(200))
        var all = Data()
        for line in 0..<100 {
            let bytes = Data(String(format: "line %03d\n", line).utf8)
            all.append(bytes)
            try handle.writeBytes(bytes)
        }
        handle.closeStdin()
        try? await Task.sleep(for: .milliseconds(300))
        serving.openGate()
        _ = try? await second.value
        // The backoff (0.25 s, monotonic) has passed in real time; the retry sleeps on the node's
        // virtual clock: 1 s of it, less than a heartbeat interval (5 s).
        try? await Task.sleep(for: .milliseconds(300))
        await mesh.advance(by: 1, armed: 1)
        #expect(await leaseEventually { command.closeCount > 0 }, "repaired by the refusal handling, no heartbeat needed")
        #expect(command.inner.receivedBytes == all, "every byte once, in order")
        #expect(command.closeCount == 1)
        command.inner.finish(0)
        _ = await handle.wait()
        await borrower.stop()
        await mesh.stop()
    }
}

// MARK: - Measurement: 100 MiB through a lease, in process

@Suite("Lease stdin stage 1: measurement (100 MiB through a lease, in process)", .serialized, .timeLimit(.minutes(10)))
struct LeaseStdinStage1MeasureTests {
    /// The process's resident memory now, in bytes.
    static func residentBytes() -> Int {
        #if os(Linux)
        guard let text = try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8),
            let pages = text.split(separator: " ").dropFirst().first.flatMap({ Int($0) })
        else { return 0 }
        return pages * Int(sysconf(Int32(_SC_PAGESIZE)))
        #else
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Int(info.resident_size) : 0
        #endif
    }

    @Test("100 MiB written in 256 KiB pieces through the real borrower, mux and grantor: every byte once, nothing re-sent beyond a bound, whatever the machine's load")
    func oneHundredMiB() async throws {
        let total = 100 * 1024 * 1024
        let payload = StdinGrid.payload
        let serving = CloseCountingServing()
        let mesh = try await LeaseTestMesh.make(runServing: serving)
        let client = try await mesh.connect()
        let borrower = mesh.borrower(over: client)
        let grantor = try await mesh.grantor()
        let lease = try await borrower.offer(LeaseNodeFixtures.offer(), to: LeaseNodeFixtures.grantorID)
        let request = LeaseNodeFixtures.exec(lease.id)
        let handle = try await borrower.exec(request)
        let remote = try #require(handle as? HydrangeaLeaseRemoteProcess)
        #expect(await leaseEventually { serving.processes.count == 1 })
        let command = try #require(serving.processes.first)
        // The node's lease timers (a refusal's retry, the heartbeats) run on a virtual clock that
        // nothing advances here: let it run with real time, one second per second, as in
        // production, so a mux that refuses while the machine is busy is repaired.
        let stop = StdinStopFlag()
        let clock = mesh.clock
        let ticker = Thread {
            while !stop.isSet {
                usleep(100_000)
                clock.advance(by: .milliseconds(100))
            }
        }
        ticker.start()
        defer { stop.set() }
        let baseline = Self.residentBytes()
        let peak = ManagedPeak(baseline)
        let sampler = Task.detached {
            while !Task.isCancelled {
                peak.note(Self.residentBytes())
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        // What the grantor received, and what its writer already gave the command.
        func state() async -> (received: Int, taken: Int, peakQueue: Int) {
            guard let state = await grantor.stdinState(leaseID: lease.id, execID: request.execID) else { return (0, 0, 0) }
            return (Int(state.received), Int(state.received) - state.queuedBytes, state.peakQueuedBytes)
        }
        // No wall-clock bound on the transfer: it fails only when nothing moved for three minutes of
        // real time (a busy target slows it, it does not stop it).
        var lastProgress = (bytes: -1, at: ContinuousClock.now)
        func stalled() async -> Bool {
            let now = await state().taken
            if now != lastProgress.bytes { lastProgress = (now, ContinuousClock.now) }
            return ContinuousClock.now - lastProgress.at > .seconds(180)
        }
        let started = ContinuousClock.now
        // The writer is held back while more than 8 MiB are ahead of what the command took: the
        // borrower's `writeBytes` never waits (stage 2 adds credit), and a writer that hands over
        // 100 MiB at once leaves 84 MiB outside the 16 MiB it keeps to send again.
        // (What the command took, not what the grantor received: a writer paced on the cursor alone
        // fills the grantor's 64 MiB writer queue when its drain is starved, and the cursor then
        // stands still for the 15 s of a probe cycle: seen in the whole-target runs.)
        let window = 8 * 1024 * 1024
        var at = 0
        var gaveUp = false
        while at < total, !gaveUp {
            while at - (await state().taken) > window {
                if await stalled() { gaveUp = true; break }
                try? await Task.sleep(for: .milliseconds(5))
            }
            if gaveUp { break }
            let piece = min(256 * 1024, total - at)
            try handle.writeBytes(payload[at..<(at + piece)])
            at += piece
        }
        handle.closeStdin()
        while command.closeCount == 0, !gaveUp {
            if await stalled() { gaveUp = true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let elapsed = ContinuousClock.now - started
        sampler.cancel()
        peak.note(Self.residentBytes())
        #expect(!gaveUp, "the transfer moved to the end")
        #expect(command.closeCount == 1, "closed once")
        #expect(stdinSameBytes(command.inner.receivedBytes, payload.prefix(total)))
        // What the borrower queued to send again: nothing while the grantor keeps up, and never more
        // than the two windows a refusal round may carry (it was once 1.7 GiB of resident memory
        // in a loaded whole-target run: that was the other tests of the process).
        #expect(remote.resentStdinBytes <= 2 * HydrangeaLeaseRemoteProcess.maxRetainedStdinBytes,
            "re-sent \(remote.resentStdinBytes / 1048576) MiB")
        print("STDIN-MEASURE-100MiB\ttime \(elapsed)\tre-sent \(remote.resentStdinBytes / 1048576) MiB\trefusals honoured \(remote.refusalCount)\tgrantor writer queue peak \((await state().peakQueue) / 1048576) MiB\tprocess peak resident over baseline (every test of the process) \(String(format: "%.1f", Double(peak.value - baseline) / 1048576)) MiB\tbaseline \(baseline / 1048576) MiB")
        command.inner.finish(0)
        _ = await handle.wait()
        await borrower.stop()
        await mesh.stop()
    }
}

final class StdinStopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

final class ManagedPeak: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: Int
    init(_ start: Int) { peak = start }
    func note(_ value: Int) { lock.withLock { peak = max(peak, value) } }
    var value: Int { lock.withLock { peak } }
}
