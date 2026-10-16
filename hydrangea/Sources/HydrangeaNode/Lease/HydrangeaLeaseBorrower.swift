import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces

/// Why the borrower's client could not do what was asked.
enum HydrangeaLeaseClientError: Error, Sendable, Equatable {
    /// The lease is not held here (never granted, released, or lost).
    case leaseNotHeld
    /// The lease was lost while the request waited.
    case lost(WorkspaceLeaseLoss)
}

/// The devices granting each session's live leases, readable without awaiting: the host stamps
/// them on the summaries it builds (`SessionSummary.leaseGrantorIDs`), as it stamps the elected
/// standby (C5 §1.6, decision 8).
public final class HydrangeaLeaseGrantorStamps: @unchecked Sendable {
    private let lock = NSLock()
    private var grantors: [SessionID: [String]] = [:]

    public init() {}

    /// Sorted grantor device ids for `session`; empty when it borrows nothing.
    public func grantorIDs(for session: SessionID) -> [String] {
        lock.withLock { grantors[session] ?? [] }
    }

    /// Replaces the map; returns the sessions whose answer changed, sorted.
    @discardableResult
    func replace(_ next: [SessionID: [String]]) -> [SessionID] {
        lock.withLock {
            let changed = Set(grantors.keys).union(next.keys).filter { grantors[$0] != next[$0] }
            grantors = next.filter { !$0.value.isEmpty }
            return changed.sorted { $0.rawValue < $1.rawValue }
        }
    }
}

/// The borrower's side of the lease channel (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §2.1):
/// one live view per grantor, opened through the node's client, driving a
/// `WorkspaceLeaseBorrowerTable` on the node clock. It implements `WorkspaceLeaseClient`, which
/// P6's `MeshWorkspaceExecProvider` drives.
///
/// - every frame renews the grantor, and the first frame's epoch (a heartbeat leads every view)
///   tells a restarted grantor from a reconnect;
/// - output is reassembled per command by offset (`LeaseOutputAssembler`), and every new byte is
///   acknowledged with an `ack{outputs}` input, which frees the grantor's ring and anchors its
///   re-send after a resync; an empty `ack` every heartbeat interval is the borrower's keepalive;
/// - a command's exit completes its handle only once its streams reached the exit's lengths, so
///   bytes re-sent behind the exit after a resync are never lost;
/// - a silent grantor is suspected after `grantorSilence` and probed (B4's relay presence probe,
///   supplied by the host); a failed probe loses its leases.
actor HydrangeaLeaseBorrower: WorkspaceLeaseClient {
    typealias Opener = @Sendable (_ grantor: String, _ resume: LiveViewResume?) async throws
        -> LiveView

    private struct ExecKey: Hashable, Sendable {
        let leaseID: UUID
        let execID: UUID
    }

    private struct Channel {
        let view: LiveView
        let reader: Task<Void, Never>
    }

    private struct Command {
        let grantor: String
        let process: HydrangeaLeaseRemoteProcess
        var assembler = LeaseOutputAssembler()
    }

    nonisolated let stamps: HydrangeaLeaseGrantorStamps
    private let opener: Opener
    private let clock: HydrangeaNodeClock
    private let probe: @Sendable (String) async -> Bool
    private var table: WorkspaceLeaseBorrowerTable
    private var channels: [String: Channel] = [:]
    private var opening: [String: Task<Void, any Error>] = [:]
    private var resumePoints: [String: LiveViewResume] = [:]
    private var offerWaiters: [UUID: CheckedContinuation<MeshWorkspaceLease, any Error>] = [:]
    private var commands: [ExecKey: Command] = [:]
    private var acksOwed: Set<String> = []
    private var lastAckSent: [String: Date] = [:]
    private var timer: Task<Void, Never>?
    private var stopped = false
    private nonisolated let hub = HydrangeaLeaseEventHub()

    init(
        deviceID: String, opener: @escaping Opener, clock: HydrangeaNodeClock,
        configuration: WorkspaceLeaseConfiguration = .default,
        stamps: HydrangeaLeaseGrantorStamps = HydrangeaLeaseGrantorStamps(),
        probe: @escaping @Sendable (String) async -> Bool = { _ in false }
    ) {
        self.opener = opener
        self.clock = clock
        self.probe = probe
        self.stamps = stamps
        self.table = WorkspaceLeaseBorrowerTable(
            borrowerDeviceID: deviceID, configuration: configuration)
    }

    // MARK: - WorkspaceLeaseClient

    func offer(
        _ offer: WorkspaceLeaseOffer, to grantorDeviceID: String
    ) async throws -> MeshWorkspaceLease {
        try await ensureChannel(grantorDeviceID)
        table.offered(offer, to: grantorDeviceID, now: clock.now())
        // The keepalive cadence starts with the channel's first lease, not at its first ack.
        if lastAckSent[grantorDeviceID] == nil { lastAckSent[grantorDeviceID] = clock.now() }
        reschedule()
        return try await withCheckedThrowingContinuation { continuation in
            offerWaiters[offer.leaseID] = continuation
            Task { [weak self] in
                do {
                    try await self?.send(.offer(offer), to: grantorDeviceID)
                } catch {
                    await self?.failOffer(offer.leaseID, error)
                }
            }
        }
    }

    func exec(_ request: LeaseExecRequest) async throws -> any ProcessHandle {
        guard let held = table.held[request.leaseID] else {
            throw HydrangeaLeaseClientError.leaseNotHeld
        }
        let grantor = held.lease.grantorDeviceID
        guard table.execSent(request) else { throw HydrangeaLeaseClientError.leaseNotHeld }
        let key = ExecKey(leaseID: request.leaseID, execID: request.execID)
        let process = HydrangeaLeaseRemoteProcess(
            leaseID: request.leaseID, execID: request.execID,
            send: { [weak self] input, blob in try await self?.send(input, blob: blob, to: grantor) })
        commands[key] = Command(grantor: grantor, process: process)
        try await send(.exec(request), to: grantor)
        return process
    }

    func release(_ leaseID: UUID) async {
        let grantor = table.held[leaseID]?.lease.grantorDeviceID
            ?? table.pending[leaseID]?.grantorDeviceID
        guard let input = table.release(leaseID) else {
            restamp()
            return
        }
        for key in commands.keys where key.leaseID == leaseID {
            commands.removeValue(forKey: key)?.process.fail(.leaseNotHeld)
        }
        restamp()
        if let grantor { try? await send(input, to: grantor) }
    }

    nonisolated func events() -> AsyncStream<WorkspaceLeaseClientEvent> { hub.subscribe() }

    // MARK: - Observation

    func heldLeases() -> [MeshWorkspaceLease] {
        table.held.values.map(\.lease).sorted { $0.id.uuidString < $1.id.uuidString }
    }

    func isConnected(to grantor: String) -> Bool { channels[grantor] != nil }

    func stop() async {
        stopped = true
        timer?.cancel()
        timer = nil
        for channel in channels.values {
            channel.reader.cancel()
            await channel.view.close()
        }
        channels = [:]
        for task in opening.values { task.cancel() }
        opening = [:]
        for waiter in offerWaiters.values { waiter.resume(throwing: CancellationError()) }
        offerWaiters = [:]
        for command in commands.values { command.process.fail(.leaseNotHeld) }
        commands = [:]
        hub.finish()
    }

    // MARK: - The channel

    private func ensureChannel(_ grantor: String) async throws {
        if channels[grantor] != nil { return }
        if let pending = opening[grantor] {
            try await pending.value
            return
        }
        let resume = resumePoints[grantor]
        let opener = opener
        let task = Task<Void, any Error> { [weak self] in
            let view = try await opener(grantor, resume)
            await self?.attach(view, from: grantor)
        }
        opening[grantor] = task
        defer { opening[grantor] = nil }
        try await task.value
    }

    private func attach(_ view: LiveView, from grantor: String) {
        guard !stopped else {
            Task { await view.close() }
            return
        }
        let reader = Task { [weak self] in
            do {
                for try await frame in view.frames {
                    await self?.receive(frame, from: grantor)
                }
            } catch {}
            await self?.channelEnded(view, from: grantor)
        }
        channels[grantor] = Channel(view: view, reader: reader)
    }

    private func channelEnded(_ view: LiveView, from grantor: String) async {
        guard let channel = channels[grantor], channel.view === view else { return }
        if let point = view.resumePoint { resumePoints[grantor] = point }
        channels[grantor] = nil
        // Leases outlive a connection: re-open with resume while any is held. A failure leaves
        // it to the keepalive's next attempt and, past the silence, the probe.
        guard !stopped, !table.leases(from: grantor).isEmpty else { return }
        try? await ensureChannel(grantor)
    }

    private func send(
        _ input: WorkspaceLeaseInput, blob: Data? = nil, to grantor: String
    ) async throws {
        try await ensureChannel(grantor)
        guard let view = channels[grantor]?.view else {
            throw HydrangeaLeaseClientError.lost(.grantorUnreachable)
        }
        try await view.send(input.body(), blob: blob)
    }

    // MARK: - Frames

    private func receive(_ frame: LiveViewFrame, from grantor: String) async {
        let now = clock.now()
        var effects = table.channelEpoch(frame.epoch, from: grantor, now: now)
        // `inputRejected` and future shapes do not decode as an event: they still renew.
        if let event = try? WorkspaceLeaseEvent(body: frame.body) {
            effects += table.receive(event, from: grantor, now: now)
            if case .output(let header) = event, effects.contains(.output(header)) {
                accept(header, bytes: frame.blob ?? Data(), from: grantor)
            }
        }
        await perform(effects)
        reschedule()
    }

    private func accept(_ header: LeaseExecOutputHeader, bytes: Data, from grantor: String) {
        let key = ExecKey(leaseID: header.leaseID, execID: header.execID)
        guard var command = commands[key] else { return }
        if case .bytes(let fresh) = command.assembler.accept(
            header.stream, offset: header.offset, bytes: bytes)
        {
            command.process.deliver(fresh, on: header.stream)
            command.process.received(
                stdout: command.assembler.received(.stdout),
                stderr: command.assembler.received(.stderr))
            acksOwed.insert(grantor)
            commands[key] = command
            Task { [weak self] in await self?.flushAck(grantor) }
        }
        commands[key] = command
    }

    /// One `ack` carrying every command's position on `grantor`'s channel.
    private func flushAck(_ grantor: String, keepalive: Bool = false) async {
        guard acksOwed.remove(grantor) != nil || keepalive else { return }
        let positions = commands.filter { $0.value.grantor == grantor }
            .map { $0.value.assembler.position(leaseID: $0.key.leaseID, execID: $0.key.execID) }
            .sorted { ($0.leaseID.uuidString, $0.execID.uuidString) < ($1.leaseID.uuidString, $1.execID.uuidString) }
        commands = commands.filter { $0.value.grantor != grantor || !$0.value.process.isComplete }
        lastAckSent[grantor] = clock.now()
        try? await send(WorkspaceLeaseBorrowerTable.keepalive(positions), to: grantor)
    }

    private func perform(_ effects: [WorkspaceLeaseBorrowerTable.Effect]) async {
        for effect in effects {
            switch effect {
            case .granted(let lease):
                offerWaiters.removeValue(forKey: lease.id)?.resume(returning: lease)
            case .refused(let leaseID, _, let reason):
                offerWaiters.removeValue(forKey: leaseID)?
                    .resume(throwing: WorkspaceLeaseRefusalError(reason))
            case .lost(let lease, let loss, _):
                offerWaiters.removeValue(forKey: lease.id)?
                    .resume(throwing: HydrangeaLeaseClientError.lost(loss))
                for key in commands.keys where key.leaseID == lease.id {
                    commands.removeValue(forKey: key)?.process.fail(.lost(loss))
                }
                hub.yield(.lost(lease, loss))
            case .output:
                break
            case .exit(let exit):
                let key = ExecKey(leaseID: exit.leaseID, execID: exit.execID)
                // The exit's lengths are what the handle waits for. A completed command leaves
                // with the next ack, so the grantor's ring always hears its final position.
                guard let command = commands[key] else { break }
                command.process.exited(exit)
                if command.process.isComplete {
                    acksOwed.insert(command.grantor)
                    Task { [weak self] in await self?.flushAck(command.grantor) }
                }
            case .trace:
                break  // The owner's trace ingest is C5 P8.
            case .suspect(let grantor):
                let alive = await probe(grantor)
                if alive {
                    table.heard(from: grantor, now: clock.now())
                } else {
                    await perform(table.confirmLost(grantor: grantor, now: clock.now()))
                }
            }
        }
        restamp()
    }

    private func failOffer(_ leaseID: UUID, _ error: any Error) {
        offerWaiters.removeValue(forKey: leaseID)?.resume(throwing: error)
    }

    private func restamp() {
        var map: [SessionID: [String]] = [:]
        for session in Set(table.held.values.map(\.lease.local.owner)) {
            map[session] = table.grantorIDs(for: session)
        }
        stamps.replace(map)
    }

    // MARK: - The clock

    private func reschedule() {
        guard !stopped else { return }
        let now = clock.now()
        var deadlines: [Date] = []
        if let deadline = table.nextDeadline() { deadlines.append(deadline) }
        let interval = table.configuration.heartbeatInterval
        for grantor in Set(table.held.values.map(\.lease.grantorDeviceID)) {
            deadlines.append((lastAckSent[grantor] ?? now).addingTimeInterval(interval))
        }
        timer?.cancel()
        guard let next = deadlines.min() else {
            timer = nil
            return
        }
        let delay = max(0, next.timeIntervalSince(now))
        let clock = clock
        timer = Task { [weak self] in
            do { try await clock.sleep(.milliseconds(Int64((delay * 1000).rounded(.up)))) } catch {
                return
            }
            await self?.fire()
        }
    }

    private func fire() async {
        timer = nil
        guard !stopped else { return }
        let now = clock.now()
        await perform(table.tick(now: now))
        let interval = table.configuration.heartbeatInterval
        for grantor in Set(table.held.values.map(\.lease.grantorDeviceID)).sorted()
        where now.timeIntervalSince(lastAckSent[grantor] ?? .distantPast) >= interval {
            await flushAck(grantor, keepalive: true)
        }
        reschedule()
    }
}

/// Fans the borrower's loss events out to every `events()` subscriber.
final class HydrangeaLeaseEventHub: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<WorkspaceLeaseClientEvent>.Continuation] = [:]
    private var finished = false

    func subscribe() -> AsyncStream<WorkspaceLeaseClientEvent> {
        let (stream, continuation) = AsyncStream<WorkspaceLeaseClientEvent>.makeStream()
        let id = UUID()
        let accepted = lock.withLock { () -> Bool in
            guard !finished else { return false }
            continuations[id] = continuation
            return true
        }
        guard accepted else {
            continuation.finish()
            return stream
        }
        continuation.onTermination = { [weak self] _ in
            self?.lock.withLock { _ = self?.continuations.removeValue(forKey: id) }
        }
        return stream
    }

    func yield(_ event: WorkspaceLeaseClientEvent) {
        for continuation in lock.withLock({ Array(continuations.values) }) {
            continuation.yield(event)
        }
    }

    func finish() {
        let all = lock.withLock { () -> [AsyncStream<WorkspaceLeaseClientEvent>.Continuation] in
            finished = true
            defer { continuations = [:] }
            return Array(continuations.values)
        }
        for continuation in all { continuation.finish() }
    }
}

/// A command running on the grantor, as the borrower's tool sees it. `ProcessHandle` is
/// line-oriented, so the reassembled bytes are split into lines here (an unterminated tail is
/// delivered at the end), and stdin is sent in order with byte offsets the grantor deduplicates.
final class HydrangeaLeaseRemoteProcess: ProcessHandle, @unchecked Sendable {
    typealias Send = @Sendable (WorkspaceLeaseInput, Data?) async throws -> Void

    let leaseID: UUID
    let execID: UUID
    let stdoutLines: AsyncThrowingStream<Data, Error>
    let stderrLines: AsyncThrowingStream<Data, Error>
    private let stdoutContinuation: AsyncThrowingStream<Data, Error>.Continuation
    private let stderrContinuation: AsyncThrowingStream<Data, Error>.Continuation
    private let stdinOps: AsyncStream<(WorkspaceLeaseInput, Data?)>.Continuation
    private let stdinTask: Task<Void, Never>

    private let lock = NSLock()
    private var partial: [LeaseExecStream: Data] = [:]
    private var receivedBytes: [LeaseExecStream: UInt64] = [:]
    private var exit: LeaseExecExit?
    private var failure: HydrangeaLeaseClientError?
    private var completed = false
    private var stdinOffset: UInt64 = 0
    private var waiters: [CheckedContinuation<Int32, Never>] = []

    init(leaseID: UUID, execID: UUID, send: @escaping Send) {
        self.leaseID = leaseID
        self.execID = execID
        (stdoutLines, stdoutContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
        (stderrLines, stderrContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let (ops, opsContinuation) = AsyncStream<(WorkspaceLeaseInput, Data?)>.makeStream()
        stdinOps = opsContinuation
        stdinTask = Task {
            for await (input, blob) in ops { try? await send(input, blob) }
        }
    }

    deinit { stdinTask.cancel() }

    var processID: Int32 { -1 }

    var isComplete: Bool { lock.withLock { completed } }

    func writeLine(_ data: Data) throws {
        var line = data
        line.append(0x0A)
        let offset = lock.withLock { () -> UInt64 in
            defer { stdinOffset += UInt64(line.count) }
            return stdinOffset
        }
        stdinOps.yield((.stdin(LeaseExecStdin(
            leaseID: leaseID, execID: execID, offset: offset)), line))
    }

    func closeStdin() {
        let offset = lock.withLock { stdinOffset }
        stdinOps.yield((.stdin(LeaseExecStdin(
            leaseID: leaseID, execID: execID, offset: offset, eof: true)), Data()))
        stdinOps.finish()
    }

    func sendSignal(_ sig: Int32) {
        stdinOps.yield((.signal(LeaseExecSignal(leaseID: leaseID, execID: execID, signal: sig)), nil))
    }

    func wait() async -> Int32 {
        await withCheckedContinuation { continuation in
            let code = lock.withLock { () -> Int32? in
                guard completed else {
                    waiters.append(continuation)
                    return nil
                }
                return exitCode
            }
            if let code { continuation.resume(returning: code) }
        }
    }

    // MARK: - Fed by the borrower

    func deliver(_ bytes: Data, on stream: LeaseExecStream) {
        let lines = lock.withLock { () -> [Data] in
            var buffer = (partial[stream] ?? Data()) + bytes
            var lines: [Data] = []
            while let newline = buffer.firstIndex(of: 0x0A) {
                lines.append(Data(buffer[buffer.startIndex..<newline]))
                buffer.removeSubrange(buffer.startIndex...newline)
            }
            partial[stream] = buffer
            return lines
        }
        let continuation = stream == .stderr ? stderrContinuation : stdoutContinuation
        for line in lines { continuation.yield(line) }
    }

    func received(stdout: UInt64, stderr: UInt64) {
        lock.withLock {
            receivedBytes[.stdout] = stdout
            receivedBytes[.stderr] = stderr
        }
        completeIfReady()
    }

    func exited(_ exit: LeaseExecExit) {
        lock.withLock { self.exit = exit }
        completeIfReady()
    }

    func fail(_ error: HydrangeaLeaseClientError) {
        let waiting = lock.withLock { () -> [CheckedContinuation<Int32, Never>]? in
            guard !completed else { return nil }
            completed = true
            failure = error
            defer { waiters = [] }
            return waiters
        }
        guard let waiting else { return }
        stdoutContinuation.finish(throwing: error)
        stderrContinuation.finish(throwing: error)
        stdinOps.finish()
        for waiter in waiting { waiter.resume(returning: -1) }
    }

    private var exitCode: Int32 {
        guard failure == nil, let exit else { return -1 }
        if let code = exit.exitCode { return code }
        if let signal = exit.signal { return 128 + signal }
        return -1
    }

    /// Complete once the exit is known and both streams reached its lengths.
    private func completeIfReady() {
        let ready = lock.withLock { () -> (tails: [LeaseExecStream: Data], code: Int32, waiters: [CheckedContinuation<Int32, Never>])? in
            guard !completed, let exit,
                (receivedBytes[.stdout] ?? 0) >= exit.stdoutLength,
                (receivedBytes[.stderr] ?? 0) >= exit.stderrLength
            else { return nil }
            completed = true
            defer {
                waiters = []
                partial = [:]
            }
            return (partial, exitCode, waiters)
        }
        guard let ready else { return }
        if let tail = ready.tails[.stdout], !tail.isEmpty { stdoutContinuation.yield(tail) }
        if let tail = ready.tails[.stderr], !tail.isEmpty { stderrContinuation.yield(tail) }
        stdoutContinuation.finish()
        stderrContinuation.finish()
        stdinOps.finish()
        for waiter in ready.waiters { waiter.resume(returning: ready.code) }
    }
}
