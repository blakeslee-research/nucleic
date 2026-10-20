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
    private var changeHandler: (@Sendable ([SessionID]) -> Void)?

    public init() {}

    /// Sorted grantor device ids for `session`; empty when it borrows nothing.
    public func grantorIDs(for session: SessionID) -> [String] {
        lock.withLock { grantors[session] ?? [] }
    }

    /// Called, after the new answer is readable, with the sessions whose grantors changed (a
    /// lease granted, released or lost). The host republishes their summaries from it, as it does
    /// for `standbyAssignmentsChanged`. Replaces any earlier handler.
    func onChange(_ handler: (@Sendable ([SessionID]) -> Void)?) {
        lock.withLock { changeHandler = handler }
    }

    /// Replaces the map; returns the sessions whose answer changed, sorted, and tells the change
    /// handler about them.
    @discardableResult
    func replace(_ next: [SessionID: [String]]) -> [SessionID] {
        let (changed, handler) = lock.withLock { () -> ([SessionID], (@Sendable ([SessionID]) -> Void)?) in
            let changed = Set(grantors.keys).union(next.keys).filter { grantors[$0] != next[$0] }
            grantors = next.filter { !$0.value.isEmpty }
            return (changed.sorted { $0.rawValue < $1.rawValue }, changeHandler)
        }
        if !changed.isEmpty { handler?(changed) }
        return changed
    }
}

/// The borrower's side of the lease channel (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §2.1):
/// one live view per grantor, opened through the node's client, driving a
/// `WorkspaceLeaseBorrowerTable` on the node clock. It implements `WorkspaceLeaseClient`, which
/// P6's `MeshWorkspaceExecProvider` drives.
///
/// - every frame renews the grantor, and the first frame's epoch (a heartbeat leads every view)
///   tells a restarted grantor from a reconnect;
/// - output is reassembled per command by offset (`LeaseOutputAssembler`), and new bytes are
///   acknowledged with an `ack{outputs}` input, which frees the grantor's ring and anchors its
///   re-send after a resync. Acks are batched: one per `ackBatchInterval` (50 ms), or sooner once
///   `ackBatchBytes` (64 KiB) arrived; a command's completion acks at once, and an empty `ack`
///   every heartbeat interval is the borrower's keepalive;
/// - a command's exit completes its handle only once its streams reached the exit's lengths, so
///   bytes re-sent behind the exit after a resync are never lost;
/// - a grantor silent for `grantorSilence` is suspected and its presence asked of the relay (B4's
///   `HydrangeaRelayPresenceProbe`, through the host): only `hostAbsent` loses its leases at once;
///   a grantor the relay still sees, or a relay that cannot be asked, leaves the lease suspected,
///   asked again every silence window, until `grantorSuspectGrace` ends it. Any frame clears it.
actor HydrangeaLeaseBorrower: WorkspaceLeaseClient {
    typealias Opener = @Sendable (_ grantor: String, _ resume: LiveViewResume?) async throws
        -> LiveView
    /// The relay's answer for a grantor's own room.
    typealias Probe = @Sendable (_ grantor: String) async -> HydrangeaRelayPresenceProbeResult

    /// The paths a lease's write-back parked in the write-back op range `(after, through]`.
    typealias ParkedPaths = @Sendable (_ leaseID: UUID, _ after: UInt64, _ through: UInt64) async
        -> [String]

    /// The owner's trace ingest for a lease's ring (C5 §8.16): records `events` (the lease's, as
    /// the grantor numbered them) in the owner's trace for `session` under the lease's owner
    /// generation. The node's is `HydrangeaNodeTrace.ingestLeaseTrace`.
    typealias TraceIngest = @Sendable (
        _ session: SessionID, _ ownerGeneration: UInt64?, _ events: [HydrangeaTraceEvent]
    ) async -> HydrangeaLeaseTraceIngest

    /// No probe installed: the relay cannot be asked, which is never a reason to give a lease up
    /// before the grace.
    static let noProbe: Probe = { _ in .unreachable("no relay presence probe installed") }

    /// No trace installed: a lease's ring is done with as it arrives, as a disabled trace does.
    static let noTrace: TraceIngest = { _, _, _ in .discarded }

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
    private let probe: Probe
    private let parkedPaths: ParkedPaths
    private let traceIngest: TraceIngest
    /// Per lease, the trace ring position this owner ingested through (C5 §8.16): a resent run is
    /// dropped below it, and it is what the next trace ack reports.
    private var traceIngested: [UUID: UInt64] = [:]
    /// Per adopting lease, the ring position its grant promised the owner would have received.
    private var traceExpected: [UUID: UInt64] = [:]
    private var traceWaiters: [UUID: [UUID: TraceWaiter]] = [:]
    /// The write-back op each lease's parked paths were last reported through, so a command's
    /// note names what its own write-back parked.
    private var parkedReported: [UUID: UInt64] = [:]
    private var table: WorkspaceLeaseBorrowerTable
    /// Offers whose workspace is a lane checkout of the session (`spec.worktree`): the leases
    /// whose write-back lane the owner follows.
    private var laneOffers: Set<UUID> = []
    private var channels: [String: Channel] = [:]
    private var opening: [String: Task<Void, any Error>] = [:]
    private var resumePoints: [String: LiveViewResume] = [:]
    private var offerWaiters: [UUID: CheckedContinuation<MeshWorkspaceLease, any Error>] = [:]
    private var commands: [ExecKey: Command] = [:]
    private var acksOwed: Set<String> = []
    private var ackBytesOwed: [String: Int] = [:]
    private var ackTimers: [String: Task<Void, Never>] = [:]
    private var lastAckSent: [String: Date] = [:]
    private var outputFrames = 0
    private var outputAcks = 0
    private var timer: Task<Void, Never>?
    private var stopped = false
    private nonisolated let hub = HydrangeaLeaseEventHub()

    init(
        deviceID: String, opener: @escaping Opener, clock: HydrangeaNodeClock,
        configuration: WorkspaceLeaseConfiguration = .default,
        stamps: HydrangeaLeaseGrantorStamps = HydrangeaLeaseGrantorStamps(),
        probe: @escaping Probe = HydrangeaLeaseBorrower.noProbe,
        parkedPaths: @escaping ParkedPaths = { _, _, _ in [] },
        traceIngest: @escaping TraceIngest = HydrangeaLeaseBorrower.noTrace
    ) {
        self.opener = opener
        self.clock = clock
        self.probe = probe
        self.parkedPaths = parkedPaths
        self.traceIngest = traceIngest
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
        if let worktree = offer.spec.worktree, worktree.sessionID == offer.sessionID {
            laneOffers.insert(offer.leaseID)
        }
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
            leaseID: request.leaseID, execID: request.execID, grantorDeviceID: grantor,
            send: { [weak self] input, blob in try await self?.send(input, blob: blob, to: grantor) })
        commands[key] = Command(grantor: grantor, process: process)
        try await send(.exec(request), to: grantor)
        return process
    }

    func release(_ leaseID: UUID) async {
        let grantor = table.held[leaseID]?.lease.grantorDeviceID
            ?? table.pending[leaseID]?.grantorDeviceID
        parkedReported[leaseID] = nil
        forgetTrace(leaseID)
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

    func heldExitCount() -> Int { table.heldExitCount }

    /// The owner applied the lease's write-back lane through `opSeq` (the lane service feeds it
    /// from its follower of `LaneSubject.lease`): commands whose exit waited for that op complete.
    func writeBackApplied(leaseID: UUID, through opSeq: UInt64) async {
        await perform(table.writeBackApplied(leaseID: leaseID, through: opSeq, now: clock.now()))
        reschedule()
    }

    /// What the grantor's causal stamps say about the owner's edit published as session-lane op
    /// `forward` (C5 P9), for the lease's write-back baseline.
    func writeBackCover(leaseID: UUID, forward: LaneCursor) -> HydrangeaLeaseCausalCover {
        guard table.isCausallyStamped(leaseID) else { return .unstamped }
        guard let covered = table.causalCoverage(leaseID: leaseID, forward: forward) else {
            return .awaiting
        }
        return .requires(covered)
    }

    /// The held leases whose write-back lane this node follows as the session's owner.
    func laneBorrows() -> [HydrangeaLeaseLaneBorrow] {
        laneOffers.formIntersection(Set(table.held.keys).union(table.pending.keys))
        return table.held.values.map(\.lease).filter { laneOffers.contains($0.id) }
            .sorted { $0.id.uuidString < $1.id.uuidString }
            .map {
                HydrangeaLeaseLaneBorrow(
                    leaseID: $0.id, sessionID: $0.local.owner, grantorDeviceID: $0.grantorDeviceID,
                    ownerGeneration: $0.local.ownerGeneration)
            }
    }

    // MARK: - Observation

    func heldLeases() -> [MeshWorkspaceLease] {
        table.held.values.map(\.lease).sorted { $0.id.uuidString < $1.id.uuidString }
    }

    func isConnected(to grantor: String) -> Bool { channels[grantor] != nil }

    /// Output frames that delivered new bytes, and the output acks sent for them (keepalives and
    /// completion acks excluded): the batching's measure.
    func outputTraffic() -> (frames: Int, acks: Int) { (outputFrames, outputAcks) }

    /// Offers sent and not yet answered.
    func pendingOfferCount() -> Int { offerWaiters.count }

    /// Grantors the table suspects now, sorted.
    func suspectedGrantors() -> [String] { table.suspectedGrantors }

    func stop() async {
        stopped = true
        timer?.cancel()
        timer = nil
        for task in ackTimers.values { task.cancel() }
        ackTimers = [:]
        for channel in channels.values {
            channel.reader.cancel()
            await channel.view.close()
        }
        channels = [:]
        for task in opening.values { task.cancel() }
        opening = [:]
        for waiter in offerWaiters.values { waiter.resume(throwing: CancellationError()) }
        offerWaiters = [:]
        for leaseID in Array(traceWaiters.keys) { forgetTrace(leaseID) }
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
            if case .grant(let grant) = event, let through = grant.traceThrough {
                traceExpected[grant.leaseID] = through
            }
            if case .output(let header) = event, effects.contains(.output(header)) {
                accept(header, bytes: frame.blob ?? Data(), from: grantor)
            }
            if case .heartbeat(let heartbeat) = event {
                // A lease this process does not know is a previous process's (this device
                // restarted): release it, or the grantor renews it on this process's keepalives.
                for leaseID in table.unheld(heartbeat.leaseIDs) {
                    try? await send(.release(WorkspaceLeaseRelease(leaseID: leaseID)), to: grantor)
                }
                // Stdin the grantor does not hold is sent again (a dropped connection loses it).
                for position in heartbeat.stdin ?? [] {
                    commands[ExecKey(leaseID: position.leaseID, execID: position.execID)]?.process
                        .grantorHoldsStdin(through: position.offset, closed: position.closed)
                }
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
            outputFrames += 1
            let owed = (ackBytesOwed[grantor] ?? 0) + fresh.count
            ackBytesOwed[grantor] = owed
            commands[key] = command
            let configuration = table.configuration
            if configuration.ackBatchInterval <= 0 || owed >= configuration.ackBatchBytes {
                Task { [weak self] in await self?.flushAck(grantor, output: true) }
            } else {
                armAckTimer(for: grantor, after: configuration.ackBatchInterval)
            }
        }
        commands[key] = command
    }

    /// The first byte owed starts the batch's clock; the ack goes out when it ends, or earlier at
    /// `ackBatchBytes`.
    private func armAckTimer(for grantor: String, after interval: TimeInterval) {
        guard ackTimers[grantor] == nil else { return }
        let clock = clock
        ackTimers[grantor] = Task { [weak self] in
            do { try await clock.sleep(.milliseconds(Int64((interval * 1000).rounded(.up)))) } catch {
                return
            }
            await self?.ackTimerFired(grantor)
        }
    }

    private func ackTimerFired(_ grantor: String) async {
        ackTimers[grantor] = nil
        await flushAck(grantor, output: true)
    }

    /// One `ack` carrying every command's position on `grantor`'s channel. `output` marks the
    /// batched acknowledgement of new bytes, which the traffic counters count.
    private func flushAck(_ grantor: String, keepalive: Bool = false, output: Bool = false) async {
        guard acksOwed.remove(grantor) != nil || keepalive else { return }
        ackBytesOwed[grantor] = nil
        ackTimers.removeValue(forKey: grantor)?.cancel()
        if output { outputAcks += 1 }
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
                forgetTrace(lease.id)
                for key in commands.keys where key.leaseID == lease.id {
                    commands.removeValue(forKey: key)?.process.fail(.lost(loss))
                }
                hub.yield(.lost(lease, loss))
            case .output:
                break
            case .exit(var exit):
                let key = ExecKey(leaseID: exit.leaseID, execID: exit.execID)
                // The exit's lengths are what the handle waits for. A completed command leaves
                // with the next ack, so the grantor's ring always hears its final position.
                guard let command = commands[key] else { break }
                if exit.parkedPaths.isEmpty, let through = exit.writeBackOpSeq {
                    // What this command's write-back parked on the owner (the exit was held for
                    // it, so the records are in): the completion note says so.
                    let after = parkedReported[exit.leaseID] ?? 0
                    let paths = await parkedPaths(exit.leaseID, after, through)
                    parkedReported[exit.leaseID] = max(after, through)
                    if !paths.isEmpty {
                        exit = LeaseExecExit(
                            leaseID: exit.leaseID, execID: exit.execID, exitCode: exit.exitCode,
                            signal: exit.signal, stdoutLength: exit.stdoutLength,
                            stderrLength: exit.stderrLength, writeBackOpSeq: exit.writeBackOpSeq,
                            writeBackPending: exit.writeBackPending, parkedPaths: paths,
                            failure: exit.failure)
                    }
                }
                command.process.exited(exit)
                if command.process.isComplete {
                    acksOwed.insert(command.grantor)
                    Task { [weak self] in await self?.flushAck(command.grantor) }
                }
            case .trace(let batch):
                await ingestTrace(batch)
            case .suspect(let grantor):
                // Only the relay saying the grantor holds no room loses its leases early. Present
                // (silent on this path only) or unreachable (this Mac's own outage) keep them
                // suspected: the table asks again, and `grantorSuspectGrace` ends it.
                if await probe(grantor) == .hostAbsent, table.suspectedGrantors.contains(grantor) {
                    // (A frame that arrived while the probe was out has cleared the suspicion.)
                    await perform(table.confirmLost(grantor: grantor, now: clock.now()))
                }
            }
        }
        failUnansweredOffers()
        restamp()
    }

    /// An offer whose grantor was given up never gets a grant or a refusal: fail its waiter.
    private func failUnansweredOffers() {
        for leaseID in offerWaiters.keys
        where table.pending[leaseID] == nil && table.held[leaseID] == nil {
            offerWaiters.removeValue(forKey: leaseID)?
                .resume(throwing: HydrangeaLeaseClientError.lost(.grantorUnreachable))
        }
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

    // MARK: - Trace (C5 §8.16)

    private struct TraceWaiter {
        let continuation: CheckedContinuation<Bool, Never>
        let timeout: Task<Void, Never>
    }

    /// One run of a lease's trace ring from the grantor. The table already dropped a batch whose
    /// generation is not the lease's. What is new (the ring's numbering is the dedupe, and a hole
    /// is made an explicit loss marker) is recorded in the owner's trace under the owner's fence;
    /// only what the trace settled is acknowledged, so the grantor keeps the rest. A run that was
    /// all ingested before (the ack was lost) is acknowledged again.
    private func ingestTrace(_ batch: LeaseTraceBatch) async {
        guard let lease = table.held[batch.leaseID]?.lease else { return }
        let grantor = lease.grantorDeviceID
        let done = traceIngested[batch.leaseID] ?? 0
        let fresh = LeaseTraceRing.fresh(in: batch.events, after: done)
        guard let through = fresh.last?.seq else {
            if done > 0 { await ackTrace(batch.leaseID, to: grantor) }
            return
        }
        let result = await traceIngest(lease.local.owner, batch.ownerGeneration, fresh)
        // The lease may have ended, or a later run been ingested, while the ingest was out.
        guard table.held[batch.leaseID] != nil, result.isSettled,
            through > (traceIngested[batch.leaseID] ?? 0)
        else { return }
        traceIngested[batch.leaseID] = through
        settleTraceWaiters(batch.leaseID)
        await ackTrace(batch.leaseID, to: grantor)
    }

    private func ackTrace(_ leaseID: UUID, to grantor: String) async {
        guard let through = traceIngested[leaseID] else { return }
        let ack = LeaseChannelAck(trace: [LeaseTracePosition(leaseID: leaseID, through: through)])
        try? await send(.ack(ack), to: grantor)
    }

    /// The trace ring position this owner has ingested for `leaseID` (0 before any).
    func traceIngestedThrough(_ leaseID: UUID) -> UInt64 { traceIngested[leaseID] ?? 0 }

    /// Whether the undelivered trace an adopting grant promised has all been ingested (trivially
    /// true for a grant that promised none).
    private func traceComplete(_ leaseID: UUID) -> Bool {
        (traceExpected[leaseID] ?? 0) <= (traceIngested[leaseID] ?? 0)
    }

    /// Waits until the trace ring the lease's (adopting) grant promised is in the owner's trace:
    /// the point at which B7's redo decision may read the interrupted step by the grantor's
    /// evidence. True at once for a grant that promised none. False if the lease is not held (or
    /// ends meanwhile), `timeout` seconds of the node clock pass first, or the waiting task is
    /// cancelled (a caller with its own deadline, on any clock, ends the wait with it).
    func awaitAdoptedTrace(leaseID: UUID, timeout: TimeInterval = 10) async -> Bool {
        guard table.held[leaseID] != nil else { return false }
        if traceComplete(leaseID) { return true }
        let id = UUID()
        let clock = clock
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let expiry = Task { [weak self] in
                    do { try await clock.sleep(.milliseconds(Int64((timeout * 1000).rounded(.up)))) } catch {
                        return
                    }
                    await self?.expireTraceWaiter(leaseID, id)
                }
                traceWaiters[leaseID, default: [:]][id] = TraceWaiter(
                    continuation: continuation, timeout: expiry)
                // Cancelled before the waiter was registered: the handler found nothing to end.
                if Task.isCancelled { expireTraceWaiter(leaseID, id) }
            }
        } onCancel: {
            Task { [weak self] in await self?.expireTraceWaiter(leaseID, id) }
        }
    }

    private func expireTraceWaiter(_ leaseID: UUID, _ id: UUID) {
        guard let waiter = traceWaiters[leaseID]?.removeValue(forKey: id) else { return }
        if traceWaiters[leaseID]?.isEmpty == true { traceWaiters[leaseID] = nil }
        waiter.continuation.resume(returning: false)
    }

    private func settleTraceWaiters(_ leaseID: UUID) {
        guard traceComplete(leaseID), let waiters = traceWaiters.removeValue(forKey: leaseID) else {
            return
        }
        for waiter in waiters.values {
            waiter.timeout.cancel()
            waiter.continuation.resume(returning: true)
        }
    }

    /// The lease ended (released, lost, or the client stopped): its trace bookkeeping goes, and
    /// whoever waits for its adopted trace is told it will not come.
    private func forgetTrace(_ leaseID: UUID) {
        traceIngested[leaseID] = nil
        traceExpected[leaseID] = nil
        guard let waiters = traceWaiters.removeValue(forKey: leaseID) else { return }
        for waiter in waiters.values {
            waiter.timeout.cancel()
            waiter.continuation.resume(returning: false)
        }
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

/// A command running on the grantor, as the borrower's tool sees it. Byte-native (§8.19): the
/// reassembled output is delivered as the bytes the command wrote, and stdin is sent as the bytes
/// the tool wrote, in order, with byte offsets the grantor deduplicates, in chunks under the live
/// view's input limit. The line port is an adapter over the byte port (`ProcessLineAdapter`, an
/// unterminated tail delivered at the end).
final class HydrangeaLeaseRemoteProcess: WorkspaceExecCompletionNoting, @unchecked Sendable {
    typealias Send = @Sendable (WorkspaceLeaseInput, Data?) async throws -> Void

    /// The most stdin bytes in one input: well under `LiveViewLimits.maxInputBlobBytes`.
    static let maxStdinChunkBytes = 256 * 1024
    /// The most unacknowledged stdin kept per command to send again.
    static let maxRetainedStdinBytes = 16 * 1024 * 1024

    let leaseID: UUID
    let execID: UUID
    let grantorDeviceID: String
    let stdoutBytes: AsyncThrowingStream<Data, Error>
    let stderrBytes: AsyncThrowingStream<Data, Error>
    private let stdoutView: ProcessLineAdapter
    private let stderrView: ProcessLineAdapter
    private let stdoutContinuation: AsyncThrowingStream<Data, Error>.Continuation
    private let stderrContinuation: AsyncThrowingStream<Data, Error>.Continuation
    private let stdinOps: AsyncStream<(WorkspaceLeaseInput, Data?)>.Continuation
    private let stdinTask: Task<Void, Never>

    private let lock = NSLock()
    private var receivedBytes: [LeaseExecStream: UInt64] = [:]
    private var exit: LeaseExecExit?
    private var failure: HydrangeaLeaseClientError?
    private var completed = false
    private var stdinOffset: UInt64 = 0
    /// Stdin sent and not yet reported held by the grantor, oldest first, and where stdin was closed.
    private var sentStdin: [(offset: UInt64, data: Data)] = []
    private var sentStdinBytes = 0
    private var stdinEOFAt: UInt64?
    private var waiters: [CheckedContinuation<Int32, Never>] = []

    init(leaseID: UUID, execID: UUID, grantorDeviceID: String = "grantor", send: @escaping Send) {
        self.leaseID = leaseID
        self.execID = execID
        self.grantorDeviceID = grantorDeviceID
        (stdoutBytes, stdoutContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
        (stderrBytes, stderrContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
        stdoutView = ProcessLineAdapter(stdoutBytes)
        stderrView = ProcessLineAdapter(stderrBytes)
        let (ops, opsContinuation) = AsyncStream<(WorkspaceLeaseInput, Data?)>.makeStream()
        stdinOps = opsContinuation
        stdinTask = Task {
            for await (input, blob) in ops { try? await send(input, blob) }
        }
    }

    deinit { stdinTask.cancel() }

    var processID: Int32 { -1 }

    var stdoutLines: AsyncThrowingStream<Data, Error> { stdoutView.lines }
    var stderrLines: AsyncThrowingStream<Data, Error> { stderrView.lines }
    var hasByteStreams: Bool { true }

    var completionNote: WorkspaceExecCompletionNote? {
        lock.withLock {
            guard completed, failure == nil, let exit else { return nil }
            if !exit.parkedPaths.isEmpty {
                return .parked(
                    host: grantorDeviceID, paths: exit.parkedPaths,
                    writeBackPending: exit.writeBackPending)
            }
            return exit.writeBackPending ? .writeBackPending(host: grantorDeviceID) : nil
        }
    }

    var isComplete: Bool { lock.withLock { completed } }

    func writeLine(_ data: Data) throws {
        var line = data
        line.append(0x0A)
        try writeBytes(line)
    }

    /// The bytes as given, at the next stdin offsets, in inputs of at most `maxStdinChunkBytes`.
    /// The offsets are taken and the inputs queued together, so concurrent writers cannot
    /// interleave inside one write or queue out of offset order.
    func writeBytes(_ data: Data) throws {
        guard !data.isEmpty else { return }
        lock.withLock {
            var start = data.startIndex
            while start < data.endIndex {
                let end = data.index(start, offsetBy: Self.maxStdinChunkBytes, limitedBy: data.endIndex)
                    ?? data.endIndex
                let chunk = Data(data[start..<end])
                stdinOps.yield((.stdin(LeaseExecStdin(
                    leaseID: leaseID, execID: execID, offset: stdinOffset)), chunk))
                keepForResend(chunk, at: stdinOffset)
                stdinOffset += UInt64(chunk.count)
                start = end
            }
        }
    }

    /// Stdin is kept until the grantor reports holding it (the heartbeat's `stdin`), so what a
    /// dropped connection lost can be sent again; bounded for a grantor that never reports.
    /// Called with the lock held.
    private func keepForResend(_ chunk: Data, at offset: UInt64) {
        sentStdin.append((offset, chunk))
        sentStdinBytes += chunk.count
        while sentStdinBytes > Self.maxRetainedStdinBytes, sentStdin.count > 1 {
            sentStdinBytes -= sentStdin.removeFirst().data.count
        }
    }

    func closeStdin() {
        lock.withLock {
            guard stdinEOFAt == nil else { return }
            stdinEOFAt = stdinOffset
            stdinOps.yield((.stdin(LeaseExecStdin(
                leaseID: leaseID, execID: execID, offset: stdinOffset, eof: true)), Data()))
        }
    }

    /// The grantor holds `offset` bytes of this command's stdin (and has closed it, or not): free
    /// what it holds and send the rest, and the end of stdin, again (it deduplicates by offset). A
    /// heartbeat that finds nothing missing sends nothing.
    func grantorHoldsStdin(through offset: UInt64, closed: Bool) {
        lock.withLock {
            guard !completed else { return }
            while let first = sentStdin.first, first.offset + UInt64(first.data.count) <= offset {
                sentStdinBytes -= first.data.count
                sentStdin.removeFirst()
            }
            guard !closed else {
                sentStdin = []
                sentStdinBytes = 0
                return
            }
            // (A start the retention bound already dropped cannot be sent again.)
            for (chunkOffset, chunk) in sentStdin {
                let skip = chunkOffset < offset ? Int(offset - chunkOffset) : 0
                stdinOps.yield((.stdin(LeaseExecStdin(
                    leaseID: leaseID, execID: execID, offset: chunkOffset + UInt64(skip))),
                    Data(chunk.dropFirst(skip))))
            }
            if let eof = stdinEOFAt, offset <= eof {
                stdinOps.yield((.stdin(LeaseExecStdin(
                    leaseID: leaseID, execID: execID, offset: eof, eof: true)), Data()))
            }
        }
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

    /// New bytes, in order, exactly as the command wrote them.
    func deliver(_ bytes: Data, on stream: LeaseExecStream) {
        guard !bytes.isEmpty else { return }
        (stream == .stderr ? stderrContinuation : stdoutContinuation).yield(bytes)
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
        let ready = lock.withLock { () -> (code: Int32, waiters: [CheckedContinuation<Int32, Never>])? in
            guard !completed, let exit,
                (receivedBytes[.stdout] ?? 0) >= exit.stdoutLength,
                (receivedBytes[.stderr] ?? 0) >= exit.stderrLength
            else { return nil }
            completed = true
            defer { waiters = [] }
            return (exitCode, waiters)
        }
        guard let ready else { return }
        stdoutContinuation.finish()
        stderrContinuation.finish()
        stdinOps.finish()
        for waiter in ready.waiters { waiter.resume(returning: ready.code) }
    }
}
