import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces

/// Why the borrower's client could not do what was asked.
enum HydrangeaLeaseClientError: Error, Sendable, Equatable {
    /// The lease is not held here (never granted, released, or lost).
    case leaseNotHeld
    /// The lease was lost while the request waited.
    case lost(WorkspaceLeaseLoss)
    /// Stdin the grantor is missing was dropped by the bound on unacknowledged stdin kept for
    /// sending again (`HydrangeaLeaseRemoteProcess.maxRetainedStdinBytes`), so the command can
    /// never get its whole input. The command was stopped and the process failed (OPT-0.7, F3).
    case stdinLost
    /// The remote command's stdin was closed on the grantor without this side closing it (the
    /// command closed its stdin or exited, so a write to it failed): nothing written now can reach
    /// it, as a local pipe fails with EPIPE (lease stdin flow control, stage 1).
    case stdinClosed
}

extension HydrangeaLeaseClientError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .leaseNotHeld: "The workspace lease is not held."
        case .lost(let loss): "The workspace lease was lost (\(loss))."
        case .stdinLost:
            "The input stream to the remote command was lost (more input was written than the "
                + "host had acknowledged, and part of it did not arrive), so the command was "
                + "stopped."
        case .stdinClosed:
            "The remote command's input is closed (the command closed its stdin or exited)."
        }
    }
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
            send: { [weak self] input, blob in try await self?.send(input, blob: blob, to: grantor) },
            now: { [clock] in clock.now() })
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
        // The open clears its own in-flight entry, on this actor, together with attaching the view
        // (OPT-0.7.5): no caller can find a finished open with no channel, and an older open never
        // clears a newer one's entry. Its first hop reads the entry, which is set below before this
        // call suspends.
        let task = Task<Void, any Error> { [weak self] in
            let own = await self?.openingTask(for: grantor)
            do {
                let view = try await opener(grantor, resume)
                await self?.opened(view, from: grantor, task: own)
            } catch {
                await self?.opened(nil, from: grantor, task: own)
                throw error
            }
        }
        opening[grantor] = task
        try await task.value
    }

    private func openingTask(for grantor: String) -> Task<Void, any Error>? { opening[grantor] }

    /// An open ended: its entry goes (when it is still its own) in the same step as its view is
    /// attached.
    private func opened(_ view: LiveView?, from grantor: String, task: Task<Void, any Error>?) {
        if let task, opening[grantor] == task { opening[grantor] = nil }
        guard let view else { return }
        attach(view, from: grantor)
        // A new channel: stdin sent on the old one may be lost with it, so its first heartbeat
        // sends again everything the grantor does not hold (OPT-0.7.1).
        for command in commands.values where command.grantor == grantor {
            command.process.channelReopened()
        }
    }

    private func attach(_ view: LiveView, from grantor: String) {
        guard !stopped else {
            Task { await view.close() }
            return
        }
        let reader = Task { [weak self] in
            do {
                for try await frame in view.frames {
                    await self?.receive(frame, from: grantor, on: view)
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

    /// Returns the input's `inputSeq` on the view it went out on: a busy refusal names it
    /// (`inputRejected`), and the stdin send that owns it is repaired from it (stage 1, D).
    @discardableResult
    private func send(
        _ input: WorkspaceLeaseInput, blob: Data? = nil, to grantor: String
    ) async throws -> UInt64 {
        try await ensureChannel(grantor)
        guard let view = channels[grantor]?.view else {
            throw HydrangeaLeaseClientError.lost(.grantorUnreachable)
        }
        return try await view.send(input.body(), blob: blob)
    }

    // MARK: - Frames

    private func receive(_ frame: LiveViewFrame, from grantor: String, on view: LiveView) async {
        let now = clock.now()
        var effects = table.channelEpoch(frame.epoch, from: grantor, now: now)
        // The mux refused an input (`{"inputRejected": seq, "reason": …}`): a stdin input among
        // them is marked unsent and sent again from there after a backoff, without waiting for a
        // probe (lease stdin flow control, stage 1, D). Only the current view's: an input seq
        // numbers inputs of one view, so an older view's refusal names nothing sent now.
        if let refused = Self.refusedInputSeq(frame.body), channels[grantor]?.view === view {
            refuse(refused, grantor: grantor)
        }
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

    /// The seq of a mux refusal frame `{"inputRejected": seq, "reason": …}`; nil for anything else.
    static func refusedInputSeq(_ body: JSONValue) -> UInt64? {
        guard case .object(let fields) = body, case .number(let seq)? = fields["inputRejected"],
            seq >= 1, seq <= Double(UInt64.max / 2), seq.rounded() == seq
        else { return nil }
        return UInt64(seq)
    }

    /// A refused input: the command whose stdin send it was marks it unsent, and its re-send runs
    /// at the backoff's end (or at the next heartbeat, whichever comes first).
    private func refuse(_ seq: UInt64, grantor: String) {
        for command in commands.values where command.grantor == grantor {
            guard let due = command.process.inputRejected(seq: seq) else { continue }
            let process = command.process
            let clock = clock
            Task {
                try? await clock.sleep(.milliseconds(Int64((due * 1000).rounded(.up))))
                process.retryRefusedStdin()
            }
            return
        }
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
    /// Hands one input to the transport; returns its `inputSeq` on the current view (nil when
    /// unknown), which a busy refusal names.
    typealias Send = @Sendable (WorkspaceLeaseInput, Data?) async throws -> UInt64?

    /// The rules of lease stdin flow control stage 1 that the borrower applies; all on in
    /// production. Off, the borrower behaves as before stage 1 (tests use that as the reference
    /// peer of the current version, and the proof rows).
    struct StdinRules: OptionSet, Sendable {
        let rawValue: Int
        /// D: a busy refusal (`inputRejected`) re-sends from the refused input after a backoff.
        static let honourRefusals = StdinRules(rawValue: 1 << 0)
        /// R8-2: a proof at the same heartbeat as a later failed send re-sends from the proven chunk.
        static let provenFirst = StdinRules(rawValue: 1 << 1)
        /// R8-4: a go-back sends adjacent retained chunks as inputs of up to `maxStdinChunkBytes`.
        static let coalesceGoBack = StdinRules(rawValue: 1 << 2)
        /// C, as the borrower sees it: a write after the grantor closed stdin that this side did
        /// not close throws `stdinClosed`.
        static let closedThrows = StdinRules(rawValue: 1 << 3)
        static let stage1: StdinRules = [.honourRefusals, .provenFirst, .coalesceGoBack, .closedThrows]
        static let current: StdinRules = []
    }

    /// The first wait after a refusal before the refused input is sent again; doubled at every
    /// further refusal up to ``refusalBackoffCap``, and reset when the grantor's cursor moves.
    static let refusalBackoff: TimeInterval = 0.25
    static let refusalBackoffCap: TimeInterval = 4

    /// The most stdin bytes in one input: well under `LiveViewLimits.maxInputBlobBytes`.
    static let maxStdinChunkBytes = 256 * 1024
    /// The most unacknowledged stdin kept per command to send again.
    static let maxRetainedStdinBytes = 16 * 1024 * 1024
    /// How long the grantor's cursor may stand still, with a dropped chunk ahead of it that was
    /// handed over on the live channel, before that chunk counts as lost: the failure it causes is
    /// final (a chunk that is kept is simply sent again). Six heartbeats at the default 5 s. It is
    /// the time WITHOUT PROGRESS, not the age of the chunk: a link that carries at least one chunk
    /// (256 KiB) per 30 s moves the cursor often enough and is never failed (P4-1). Nothing is
    /// re-sent ahead of a dropped chunk on the live channel (fix round 7), so a slower link is the
    /// one case that still reads as standing still.
    static let droppedChunkGrace: TimeInterval = 30
    /// The most bytes in one probe: a re-send of the start of the chunk at a cursor that stands
    /// still on the live channel. It ends strictly inside that chunk, so a cursor that later stops
    /// exactly at its end proves the probe, not an earlier copy, delivered those bytes (fix round 7).
    static let probeBytes = 4096
    /// The least time the chunk at a standing cursor must have been in flight before the first
    /// probe: one heartbeat at the default 5 s.
    static let firstProbeWait: TimeInterval = 5
    /// The wait before probing the same cursor again: doubled at every repeat from this, up to
    /// ``probeBackoffCap``.
    static let probeBackoff: TimeInterval = 10
    static let probeBackoffCap: TimeInterval = 80
    /// The longest silence between two heartbeats that still counts as time without progress:
    /// three heartbeats at the default 5 s. A longer one says nothing about the cursor (the grantor
    /// was busy, blocked writing to a command that does not read its stdin, or the machine slept),
    /// so the timing starts again from the heartbeat that ends it.
    static let heartbeatGapBound: TimeInterval = 15

    let leaseID: UUID
    let execID: UUID
    let grantorDeviceID: String
    let stdoutBytes: AsyncThrowingStream<Data, Error>
    let stderrBytes: AsyncThrowingStream<Data, Error>
    private let stdoutView: ProcessLineAdapter
    private let stderrView: ProcessLineAdapter
    private let stdoutContinuation: AsyncThrowingStream<Data, Error>.Continuation
    private let stderrContinuation: AsyncThrowingStream<Data, Error>.Continuation
    private let stdinOps: AsyncStream<StdinOp>.Continuation
    private var stdinTask: Task<Void, Never>?

    private let lock = NSLock()
    private var receivedBytes: [LeaseExecStream: UInt64] = [:]
    private var exit: LeaseExecExit?
    private var failure: HydrangeaLeaseClientError?
    private var completed = false
    private var stdinOffset: UInt64 = 0
    /// Stdin sent and not yet reported held by the grantor, oldest first, each with its last send,
    /// and where stdin was closed (with the EOF's last send).
    private var sentStdin: [SentStdin] = []
    private var sentStdinBytes = 0
    /// Chunks the retention bound dropped before the grantor reported holding them, oldest first:
    /// the bytes are gone, the send state stays. One still in flight (handed over on this channel,
    /// the grantor's cursor still moving) will arrive; one that would have to be sent again cannot
    /// be (OPT-0.7, F3; P4-1).
    private var droppedStdin: [DroppedStdin] = []
    /// A chunk the grantor is missing was dropped: the command was stopped and the process failed.
    /// Nothing is kept or sent after it, and `writeBytes` throws.
    private var stdinIntegrityLost = false
    private var stdinEOFAt: UInt64?
    private var eofSend = StdinSend()
    /// The grantor reported stdin closed: nothing is ever sent again, whatever a later (stale,
    /// reordered) heartbeat says.
    private var stdinClosedOnGrantor = false
    /// Bumped each time the borrower's channel to the grantor is (re)opened: what was sent on an
    /// earlier channel may have been lost with it, whatever its age.
    private var channelGeneration: UInt64 = 0
    /// The clock both rules are timed on: monotonic, so a step of the wall clock during a large
    /// transfer changes nothing (P4-2; fix round 7 moved the re-send rule onto it too).
    private let monotonic: @Sendable () -> ContinuousClock.Instant
    /// The highest cursor the grantor reported, when it last moved (or, with no progress to wait
    /// for, when the oldest dropped chunk was dropped, or the timing was started again), and when
    /// the last heartbeat arrived: what the no-progress rule is measured from.
    private var reportedCursor: UInt64 = 0
    private var progressAt: ContinuousClock.Instant?
    private var lastHeartbeatAt: ContinuousClock.Instant?
    /// The live channel's probe state (fix round 7): the cursor the previous heartbeat on this
    /// channel reported, when the current cursor was first reported, the ends of the probes sent
    /// on this channel and not yet passed, and the repeats at the cursor last probed.
    private var lastBeatCursor: UInt64?
    private var cursorSeenAt: ContinuousClock.Instant
    private var probeEnds: [UInt64] = []
    private var probedCursor: UInt64?
    private var probeCount = 0
    private var lastProbeAt: ContinuousClock.Instant?
    private var waiters: [CheckedContinuation<Int32, Never>] = []
    let rules: StdinRules
    /// The stdin inputs handed over on the current channel and not yet passed by the cursor, by
    /// their `inputSeq`: what a refusal names (stage 1, D).
    private var sentBySeq: [UInt64: SentInput] = [:]
    /// When the refused input is sent again, and the wait the next refusal schedules.
    private var refusalRetryAt: ContinuousClock.Instant?
    private var refusalWait = HydrangeaLeaseRemoteProcess.refusalBackoff
    /// Refusals this process acted on, and re-sends their retries made (tests, diagnostics).
    private var refusalsHonoured = 0
    /// Re-send rounds a refusal caused since the grantor's cursor last moved. The first round sends
    /// everything retained from the lowest refused input (the mux had no room for it a moment ago,
    /// and may have room now); every later round, while the cursor has not moved, sends that one
    /// input only (at most ``maxStdinChunkBytes``): a mux that stays full costs one input per
    /// backoff, not the retained window (up to 16 MiB) per backoff. The cursor moving ends it.
    private var refusalRound = 0
    /// Refusals that named an input whose send had not registered yet (the transport returned its
    /// `inputSeq`, the refusal came in before `didSend` recorded it): applied when it registers.
    /// Bounded; cleared with the channel.
    private var earlyRefusals: Set<UInt64> = []
    private static let maxEarlyRefusals = 256
    /// Stdin bytes queued by re-send rounds (go-backs and refusal retries; not first sends, not
    /// probes): what a stalled mux costs in traffic (tests, diagnostics).
    private var resentBytes = 0

    /// One queued input: stdin and its EOF say which record their send completes.
    private struct StdinOp: Sendable {
        let input: WorkspaceLeaseInput
        let blob: Data?
        let record: StdinRecord?
        /// Stdin only: where the input ends.
        var end: UInt64 = 0
    }

    private enum StdinRecord: Sendable, Equatable {
        /// The chunk that starts at this offset.
        case chunk(UInt64)
        /// Adjacent chunks sent as one input by a go-back (R8-4), by their start offsets.
        case chunks([UInt64])
        case eof
        /// A probe (part of a chunk): no send state, but stdin all the same.
        case probe
    }

    /// One stdin input as it was handed over: which records it completes, on which channel, at
    /// which send, and where it ends.
    private struct SentInput {
        let record: StdinRecord
        let channel: UInt64
        let sentAt: ContinuousClock.Instant
        let end: UInt64
    }

    /// When an input was last handed to the transport, and on which channel (OPT-0.7.1).
    private struct StdinSend {
        /// Copies queued and not yet handed over: one of them will go out, so none is added.
        var queued = 0
        /// Nil: never handed over, or the last attempt failed. On the monotonic clock.
        var sentAt: ContinuousClock.Instant?
        var channel: UInt64 = 0
        /// The `inputSeq` the last successful send had on its view (what a refusal names); a
        /// refusal acts only on the send that still holds it, whatever the clock says.
        var seq: UInt64?
        /// The last send was refused by the mux (busy): the chunk is stale because of that.
        var refused = false
    }

    private struct SentStdin {
        let offset: UInt64
        let data: Data
        var send = StdinSend()
    }

    /// A chunk without its bytes (see ``droppedStdin``).
    private struct DroppedStdin {
        let offset: UInt64
        let end: UInt64
        var send: StdinSend
    }

    /// - Parameters:
    ///   - now: the node's wall clock. Since fix round 7 no stdin rule is timed on it (a step of
    ///     the wall clock must not move a verdict); kept for the call site.
    ///   - monotonic: the clock the re-send and loss rules are timed on.
    ///   - roundTrip: unused since fix round 7 (the live channel no longer re-sends by age); kept
    ///     for the call site.
    init(
        leaseID: UUID, execID: UUID, grantorDeviceID: String = "grantor", send: @escaping Send,
        now: @escaping @Sendable () -> Date = { Date() },
        monotonic: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        roundTrip: @escaping @Sendable () -> TimeInterval? = { nil },
        rules: StdinRules = .stage1
    ) {
        self.leaseID = leaseID
        self.execID = execID
        self.grantorDeviceID = grantorDeviceID
        self.monotonic = monotonic
        self.rules = rules
        // The first heartbeat is timed from here: a command's input is waited for from its start.
        let start = monotonic()
        self.lastHeartbeatAt = start
        self.cursorSeenAt = start
        (stdoutBytes, stdoutContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
        (stderrBytes, stderrContinuation) = AsyncThrowingStream<Data, Error>.makeStream()
        stdoutView = ProcessLineAdapter(stdoutBytes)
        stderrView = ProcessLineAdapter(stderrBytes)
        let (ops, opsContinuation) = AsyncStream<StdinOp>.makeStream()
        stdinOps = opsContinuation
        stdinTask = Task { [weak self] in
            for await op in ops {
                // After the stdin integrity was lost nothing of stdin goes out (a signal does).
                if op.record != nil, self?.stdinIntegrityIsLost == true { continue }
                let channel = self?.willSend(op.record)
                do {
                    let seq = try await send(op.input, op.blob)
                    self?.didSend(op.record, on: channel, sent: true, seq: seq, end: op.end)
                } catch {
                    self?.didSend(op.record, on: channel, sent: false, seq: nil, end: op.end)
                }
            }
        }
    }

    deinit { stdinTask?.cancel() }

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
    ///
    /// Throws `HydrangeaLeaseClientError.stdinLost` once a chunk the grantor is missing was dropped
    /// by the retention bound (see ``grantorHoldsStdin(through:closed:)``): the input can no longer
    /// reach the command whole, and the command was stopped. Throws
    /// `HydrangeaLeaseClientError.stdinClosed` once the grantor reported the command's stdin closed
    /// without this side closing it (the command closed it, or a write to it failed).
    func writeBytes(_ data: Data) throws {
        guard !data.isEmpty else { return }
        try lock.withLock {
            guard !stdinIntegrityLost else { throw HydrangeaLeaseClientError.stdinLost }
            if rules.contains(.closedThrows), stdinClosedOnGrantor, stdinEOFAt == nil {
                throw HydrangeaLeaseClientError.stdinClosed
            }
            var start = data.startIndex
            while start < data.endIndex {
                let end = data.index(start, offsetBy: Self.maxStdinChunkBytes, limitedBy: data.endIndex)
                    ?? data.endIndex
                let chunk = Data(data[start..<end])
                keepForResend(chunk, at: stdinOffset)
                stdinOps.yield(StdinOp(
                    input: .stdin(LeaseExecStdin(leaseID: leaseID, execID: execID, offset: stdinOffset)),
                    blob: chunk, record: .chunk(stdinOffset), end: stdinOffset + UInt64(chunk.count)))
                stdinOffset += UInt64(chunk.count)
                start = end
            }
        }
    }

    /// Stdin is kept until the grantor reports holding it (the heartbeat's `stdin`), so what a
    /// dropped connection lost can be sent again; bounded for a grantor that never reports.
    /// Called with the lock held; the chunk is queued once.
    private func keepForResend(_ chunk: Data, at offset: UInt64) {
        sentStdin.append(SentStdin(offset: offset, data: chunk, send: StdinSend(queued: 1)))
        sentStdinBytes += chunk.count
        // Past the bound the oldest chunk's bytes go. It is not lost for that: the grantor may
        // receive it, or hold it already. Its send state is kept, and only if the grantor's cursor
        // later shows it missing and it is no longer in flight is the failure reported (the
        // heartbeat does it): never a silent gap that later chunks and the EOF wait behind.
        while sentStdinBytes > Self.maxRetainedStdinBytes, sentStdin.count > 1 {
            let dropped = sentStdin.removeFirst()
            sentStdinBytes -= dropped.data.count
            // The first dropped chunk starts the wait for the cursor to pass it.
            if droppedStdin.isEmpty { progressAt = monotonic() }
            droppedStdin.append(DroppedStdin(
                offset: dropped.offset, end: dropped.offset + UInt64(dropped.data.count),
                send: dropped.send))
        }
    }

    func closeStdin() {
        lock.withLock {
            guard stdinEOFAt == nil else { return }
            stdinEOFAt = stdinOffset
            eofSend = StdinSend(queued: 1)
            stdinOps.yield(StdinOp(
                input: .stdin(LeaseExecStdin(
                    leaseID: leaseID, execID: execID, offset: stdinOffset, eof: true)),
                blob: Data(), record: .eof, end: stdinOffset))
        }
    }

    /// The grantor holds `offset` bytes of this command's stdin (and has closed it, or not): free
    /// what it holds, and send again only what the grantor demonstrably needs (fix round 7, F1).
    /// The transport delivers each channel's inputs in order, and handing it an input only queues
    /// it, so a copy sent again on the channel the first one went out on arrives behind everything
    /// queued before it: re-sending on a timer only lengthens that queue. So:
    ///
    /// - After a send failed or the channel was reopened: every retained chunk from the first one
    ///   whose last send failed or went out on an earlier channel is sent again once, in offset
    ///   order, then the end of stdin. The later chunks are included because their copies, queued
    ///   ahead of the re-sent one, reach the grantor before the gap is filled and are dropped.
    /// - On the live channel, when the cursor stands still (two heartbeats in sequence report the
    ///   same cursor, and the chunk at it has been in flight for ``firstProbeWait``): a PROBE, the
    ///   first bytes (at most ``probeBytes``) of the chunk at the cursor, ending strictly inside it.
    ///   Repeated at the same cursor after ``probeBackoff``, doubling, up to ``probeBackoffCap``.
    ///   A cursor still in flight costs one small duplicate; nothing else is queued.
    /// - When a heartbeat reports the cursor exactly at a probe's end, the probe delivered those
    ///   bytes, so every copy of that chunk queued before it was lost, and every later chunk queued
    ///   before it was dropped as a gap: everything retained from the cursor is sent again once
    ///   (go-back), then the end of stdin.
    /// - At a cursor standing at the end of stdin, not closed, the end of stdin is probed the same
    ///   way (it carries no bytes).
    ///
    /// Nothing the grantor has not reported holding is dropped (save by the retention bound), and a
    /// copy that crosses another is dropped by the grantor's offset cursor, so the command gets each
    /// byte once. A heartbeat that finds nothing missing sends nothing.
    ///
    /// When the grantor's `offset` shows missing a chunk the retention bound dropped, and that chunk
    /// can no longer arrive, the input can never be completed: nothing is sent again, the retained
    /// chunks are released, the command is stopped (SIGTERM) and the process fails with
    /// `HydrangeaLeaseClientError.stdinLost`, so the writer is told (OPT-0.7, F3). It can no longer
    /// arrive when its send failed or it went out on an earlier channel (at once); when a probe
    /// proved the loss on this channel (at once); or when it went out on this channel and the
    /// cursor has not moved for ``droppedChunkGrace`` (P4-1; see ``heartbeatGapBound`` for the
    /// heartbeats that count). A dropped chunk the grantor's cursor has passed costs nothing, and
    /// neither does a slow link that moves the cursor at least once per grace: the age of the chunk
    /// is never the test.
    func grantorHoldsStdin(through offset: UInt64, closed: Bool) {
        let lost = lock.withLock { () -> Bool in
            guard !completed, !stdinClosedOnGrantor, !stdinIntegrityLost else { return false }
            while let first = sentStdin.first, first.offset + UInt64(first.data.count) <= offset {
                sentStdinBytes -= first.data.count
                sentStdin.removeFirst()
            }
            while let first = droppedStdin.first, first.end <= offset { droppedStdin.removeFirst() }
            guard !closed else {
                sentStdin = []
                sentStdinBytes = 0
                droppedStdin = []
                probeEnds = []
                sentBySeq = [:]
                refusalRetryAt = nil
                refusalRound = 0
                earlyRefusals = []
                stdinClosedOnGrantor = true
                return false
            }
            // The no-progress timing, on the monotonic clock. The cursor moving is the one sign the
            // dropped chunks are arriving (the grantor drops every input that starts past its
            // cursor, so a chunk that is really lost freezes it for good). A heartbeat after a
            // silence longer than ``heartbeatGapBound`` says nothing about the time before it.
            let tick = monotonic()
            let silence = lastHeartbeatAt.map { tick - $0 }
            lastHeartbeatAt = tick
            let inSequence = silence.map { $0 <= .seconds(Self.heartbeatGapBound) } ?? false
            if offset > reportedCursor {
                reportedCursor = offset
                progressAt = tick
                cursorSeenAt = tick
                // The grantor took more: refusals back off from the start again, and the inputs
                // it passed can no longer be refused into a loss.
                refusalWait = Self.refusalBackoff
                refusalRound = 0
                if !sentBySeq.isEmpty {
                    sentBySeq = sentBySeq.filter { $0.value.end > offset || $0.value.record == .eof }
                }
            } else if !inSequence {
                progressAt = tick
            }
            let previous = lastBeatCursor
            lastBeatCursor = offset
            // A cursor exactly at a probe's end: only that probe can have put it there (it ends
            // inside a chunk, every other input at a chunk's end), so everything queued on this
            // channel before it has arrived, and the bytes after the cursor were dropped.
            let proven = offset == reportedCursor && probeEnds.contains(offset)
            probeEnds.removeAll { $0 <= offset }
            // A dropped chunk the cursor has not passed and that cannot arrive any more: its bytes
            // are gone, and every later chunk would only leave the gap the grantor refuses. The
            // failure is final, so it is declared only when the chunk cannot arrive: its send
            // failed, or it went out on an earlier channel (lost with it), or a probe proved the
            // queue ahead of it drained: at once; or it went out on this channel and the cursor has
            // not moved for ``droppedChunkGrace`` while it is the next one the grantor needs. (A
            // slow link is not a loss however old the chunk is.)
            let unreachable = droppedStdin.contains { dropped in
                dropped.send.queued == 0
                    && (dropped.send.sentAt == nil || dropped.send.channel != channelGeneration)
            }
            let standingStill = droppedStdin.first.map { head in
                head.send.queued == 0 && progressAt.map { tick - $0 >= .seconds(Self.droppedChunkGrace) } == true
            } ?? false
            if unreachable || standingStill || (proven && !droppedStdin.isEmpty) {
                stdinIntegrityLost = true
                sentStdin = []
                sentStdinBytes = 0
                droppedStdin = []
                probeEnds = []
                sentBySeq = [:]
                refusalRetryAt = nil
                refusalRound = 0
                earlyRefusals = []
                return true
            }
            // A failed send, a refusal or an earlier channel: from the first such chunk,
            // everything once. When a probe proved a loss at this same heartbeat the go-back
            // starts at the cursor instead, which covers both (R8-2: otherwise the proven chunk
            // waited for a new probe cycle, long enough to leave retention).
            if let first = sentStdin.firstIndex(where: { isStale($0.send) }) {
                let from = proven && rules.contains(.provenFirst) ? sentStdin.startIndex : first
                // A chunk stale because the mux refused it is sent again in rounds (see `refusalRound`).
                let single = from == first && refusalSingle(refused: sentStdin[first].send.refused)
                resendRetained(from: from, cursor: offset, single: single)
                return false
            }
            // A probe proved a loss on this channel: everything from the cursor, once.
            if proven {
                resendRetained(from: sentStdin.startIndex, cursor: offset)
                return false
            }
            if let eof = stdinEOFAt, offset <= eof, isStale(eofSend) {
                resendEOF(at: eof)
                return false
            }
            // The live channel: a probe at a cursor that stands still.
            guard inSequence, previous == offset, offset == reportedCursor else { return false }
            if let index = chunkIndex(containing: offset) {
                let send = sentStdin[index].send
                guard send.queued == 0, let sentAt = send.sentAt, send.channel == channelGeneration,
                    probeDue(at: offset, since: max(sentAt, cursorSeenAt), tick: tick)
                else { return false }
                sendProbe(from: index, cursor: offset)
            } else if let eof = stdinEOFAt, offset == eof, eofSend.queued == 0,
                let sentAt = eofSend.sentAt, eofSend.channel == channelGeneration,
                probeDue(at: offset, since: max(sentAt, cursorSeenAt), tick: tick)
            {
                resendEOF(at: eof)
            }
            return false
        }
        if lost {
            sendSignal(SIGTERM)
            fail(.stdinLost)
        }
    }

    private var stdinIntegrityIsLost: Bool { lock.withLock { stdinIntegrityLost } }

    /// The borrower's channel to the grantor was (re)opened: everything unheld may have been lost
    /// with the old one, so the next heartbeat (the view's first frame) sends it all again. What
    /// the old channel's heartbeats and probes said is no evidence about the new one.
    func channelReopened() {
        lock.withLock {
            channelGeneration &+= 1
            lastBeatCursor = nil
            probeEnds = []
            probedCursor = nil
            probeCount = 0
            // Input seqs number one view's inputs: none names anything on the new one. Rule 1
            // re-sends everything from the old channel at the first heartbeat.
            sentBySeq = [:]
            refusalRetryAt = nil
            refusalRound = 0
            earlyRefusals = []
        }
    }

    /// The mux refused input `seq` as busy (`inputRejected`; stage 1, D). When it was a stdin
    /// input of this command on the current channel that the grantor has not passed, and its
    /// records' last send was that very input, they are marked unsent, and the re-send from the
    /// first of them is due after the backoff (0.25 s, doubling to 4 s at each further refusal,
    /// reset when the cursor moves; the next heartbeat may do it earlier, by rule 1). Returns the
    /// seconds until that re-send when this refusal scheduled it, else nil. A refused probe is
    /// ignored (the next probe repeats it); so is a refusal of an input already passed, or of one
    /// sent again since.
    func inputRejected(seq: UInt64) -> TimeInterval? {
        lock.withLock { () -> TimeInterval? in
            guard rules.contains(.honourRefusals), !completed, !stdinClosedOnGrantor,
                !stdinIntegrityLost
            else { return nil }
            guard let sent = sentBySeq.removeValue(forKey: seq) else {
                // Not registered (yet): the transport returned this input's seq and the refusal came
                // in before `didSend` recorded it. Kept (bounded) and applied when it registers.
                if earlyRefusals.count < Self.maxEarlyRefusals { earlyRefusals.insert(seq) }
                return nil
            }
            guard sent.channel == channelGeneration else { return nil }
            return applyRefusal(seq: seq, sent: sent, schedule: true)
        }
    }

    /// The refusal of input `seq`, which was recorded as `sent`: marks the records of that very send
    /// unsent (matched by the input's seq, not by the clock). `schedule`: sets the retry's due time
    /// and returns the wait; false when no timer can follow (the refusal was applied by `didSend`:
    /// the next heartbeat's rule 1 re-sends). Called with the lock held.
    private func applyRefusal(seq: UInt64, sent: SentInput, schedule: Bool) -> TimeInterval? {
        var marked = false
        func unsend(_ send: inout StdinSend) {
            guard send.seq == seq, send.channel == sent.channel else { return }
            send.sentAt = nil
            send.refused = true
            marked = true
        }
        switch sent.record {
        case .chunk(let offset):
            guard sent.end > reportedCursor else { return nil }
            if let index = sentIndex(of: offset) {
                unsend(&sentStdin[index].send)
            } else if let index = droppedIndex(of: offset) {
                unsend(&droppedStdin[index].send)
            }
        case .chunks(let offsets):
            guard sent.end > reportedCursor else { return nil }
            for offset in offsets {
                if let index = sentIndex(of: offset) {
                    unsend(&sentStdin[index].send)
                } else if let index = droppedIndex(of: offset) {
                    unsend(&droppedStdin[index].send)
                }
            }
        case .eof:
            unsend(&eofSend)
        case .probe:
            return nil
        }
        guard marked else { return nil }
        refusalsHonoured += 1
        guard schedule, refusalRetryAt == nil else { return nil }
        let wait = refusalWait
        refusalWait = min(refusalWait * 2, Self.refusalBackoffCap)
        refusalRetryAt = monotonic() + .seconds(wait)
        return wait
    }

    /// When the re-send a refusal scheduled is due (tests drive it on their own clock).
    var refusalRetryDue: ContinuousClock.Instant? { lock.withLock { refusalRetryAt } }

    /// Refusals acted on so far.
    var refusalCount: Int { lock.withLock { refusalsHonoured } }

    /// Stdin bytes queued by re-send rounds (not the first sends, not probes), and the rounds a
    /// refusal caused since the cursor last moved (tests, diagnostics).
    var resentStdinBytes: Int { lock.withLock { resentBytes } }
    var refusalRounds: Int { lock.withLock { refusalRound } }

    /// The re-send a refusal scheduled, once due: rule 1 from the first unsent retained chunk
    /// (every retained chunk from it, once, trimmed at the cursor, coalesced), then the end of
    /// stdin; or the end of stdin alone when it is what was refused. A chunk refused after it left
    /// retention cannot be sent: the next heartbeat's loss rule fails the process (it is lost).
    func retryRefusedStdin() {
        lock.withLock {
            guard let due = refusalRetryAt, monotonic() >= due else { return }
            refusalRetryAt = nil
            guard !completed, !stdinClosedOnGrantor, !stdinIntegrityLost else { return }
            if let first = sentStdin.firstIndex(where: { isStale($0.send) }) {
                resendRetained(
                    from: first, cursor: reportedCursor,
                    single: refusalSingle(refused: sentStdin[first].send.refused))
            } else if let eof = stdinEOFAt, isStale(eofSend) {
                resendEOF(at: eof)
            }
        }
    }

    /// Whether a probe at `cursor` is due: the first once the chunk has been in flight (and the
    /// cursor at it) for ``firstProbeWait``, each repeat at the same cursor once the backoff since
    /// the last one has passed. Records the probe. Called with the lock held.
    private func probeDue(
        at cursor: UInt64, since start: ContinuousClock.Instant, tick: ContinuousClock.Instant
    ) -> Bool {
        if probedCursor != cursor {
            probedCursor = cursor
            probeCount = 0
        }
        if probeCount == 0 {
            guard tick - start >= .seconds(Self.firstProbeWait) else { return false }
        } else {
            let wait = min(
                Self.probeBackoff * Double(1 << min(probeCount - 1, 16)), Self.probeBackoffCap)
            guard let last = lastProbeAt, tick - last >= .seconds(wait) else { return false }
        }
        probeCount += 1
        lastProbeAt = tick
        return true
    }

    /// Send the start of the chunk at `cursor` (index `index`), ending strictly inside a chunk when
    /// it can: inside this one, or inside the next when only one byte of this one is left. A probe
    /// that must end at a chunk's end (single bytes) still re-sends, but proves nothing. Called with
    /// the lock held.
    private func sendProbe(from index: Int, cursor: UInt64) {
        let chunk = sentStdin[index]
        let skip = Int(cursor - chunk.offset)
        let left = chunk.data.count - skip
        var bytes = Data(chunk.data.dropFirst(skip).prefix(min(Self.probeBytes, max(left - 1, 1))))
        var provable = left >= 2
        if left == 1, index + 1 < sentStdin.endIndex {
            let next = sentStdin[index + 1]
            if next.offset == chunk.offset + UInt64(chunk.data.count), next.data.count >= 2 {
                bytes.append(next.data.prefix(min(Self.probeBytes - 1, next.data.count - 1)))
                provable = true
            }
        }
        if provable { probeEnds.append(cursor + UInt64(bytes.count)) }
        stdinOps.yield(StdinOp(
            input: .stdin(LeaseExecStdin(leaseID: leaseID, execID: execID, offset: cursor)),
            blob: bytes, record: .probe, end: cursor + UInt64(bytes.count)))
    }

    /// Every retained chunk from `index` on, once, in offset order (the first from `cursor` when it
    /// holds it), then the end of stdin. Adjacent chunks go as one input of up to
    /// ``maxStdinChunkBytes`` (R8-4), so a go-back of many small chunks (lines) is a few inputs, not
    /// thousands that would fill the grantor's 64-input queue by themselves. Every input still
    /// ends at a chunk's end, so a probe's end (inside a chunk) stays the only proof. Called with
    /// the lock held.
    private func resendRetained(from index: Int, cursor: UInt64, single: Bool = false) {
        probeEnds = []
        var at = index
        while at < sentStdin.endIndex {
            let first = sentStdin[at]
            let skip = first.offset < cursor ? Int(cursor - first.offset) : 0
            var blob = Data(first.data.dropFirst(skip))
            var offsets = [first.offset]
            var end = first.offset + UInt64(first.data.count)
            sentStdin[at].send.queued += 1
            at += 1
            while rules.contains(.coalesceGoBack), at < sentStdin.endIndex,
                sentStdin[at].offset == end,
                blob.count + sentStdin[at].data.count <= Self.maxStdinChunkBytes
            {
                blob.append(sentStdin[at].data)
                offsets.append(sentStdin[at].offset)
                end += UInt64(sentStdin[at].data.count)
                sentStdin[at].send.queued += 1
                at += 1
            }
            stdinOps.yield(StdinOp(
                input: .stdin(LeaseExecStdin(
                    leaseID: leaseID, execID: execID, offset: first.offset + UInt64(skip))),
                blob: blob, record: offsets.count == 1 ? .chunk(first.offset) : .chunks(offsets),
                end: end))
            resentBytes += blob.count
            // A single-input round stops here; the end of stdin is not sent then (it would overtake
            // the chunks left out).
            if single { return }
        }
        // Queued after the chunks, so it never overtakes them (a copy queued earlier would reach
        // the gap first and be ignored); the grantor closes stdin only once every byte before it
        // is in.
        if let eof = stdinEOFAt { resendEOF(at: eof) }
    }

    /// Whether the re-send round that is starting carries ONE input (the first stale chunk, coalesced up
    /// to ``maxStdinChunkBytes``) instead of everything retained from it. `refused`: the stale chunk is
    /// stale because the mux refused it. Called with the lock held; counts the round.
    private func refusalSingle(refused: Bool) -> Bool {
        guard refused, rules.contains(.honourRefusals) else { return false }
        defer { refusalRound += 1 }
        return refusalRound > 0
    }

    /// Called with the lock held.
    private func resendEOF(at eof: UInt64) {
        eofSend.queued += 1
        stdinOps.yield(StdinOp(
            input: .stdin(LeaseExecStdin(leaseID: leaseID, execID: execID, offset: eof, eof: true)),
            blob: Data(), record: .eof, end: eof))
    }

    /// A send that may have been lost whatever the cursor shows: not queued, and its last attempt
    /// failed or went out on an earlier channel. (Age is not a reason: on the live channel a copy
    /// sent again only queues behind the one in flight.) Called with the lock held.
    private func isStale(_ send: StdinSend) -> Bool {
        guard send.queued == 0 else { return false }
        return send.sentAt == nil || send.channel != channelGeneration
    }

    /// The retained chunk that holds byte `offset`. Called with the lock held.
    private func chunkIndex(containing offset: UInt64) -> Int? {
        var low = sentStdin.startIndex
        var high = sentStdin.endIndex
        while low < high {
            let mid = (low + high) / 2
            if sentStdin[mid].offset + UInt64(sentStdin[mid].data.count) <= offset {
                low = mid + 1
            } else {
                high = mid
            }
        }
        guard low < sentStdin.endIndex, sentStdin[low].offset <= offset else { return nil }
        return low
    }

    /// The send task takes `record`'s input: the channel it goes out on is the current one, or a
    /// later one (which makes it stale sooner, never later).
    private func willSend(_ record: StdinRecord?) -> UInt64? {
        guard record != nil else { return nil }
        return lock.withLock { channelGeneration }
    }

    private func didSend(
        _ record: StdinRecord?, on channel: UInt64?, sent: Bool, seq: UInt64?, end: UInt64
    ) {
        guard let record, let channel else { return }
        lock.withLock {
            let at = sent ? monotonic() : nil
            // A success times the input from now; a failure leaves its last good send as it was
            // (none: it is stale, and the next heartbeat that finds it missing sends it).
            func settle(_ send: inout StdinSend) {
                send.queued = max(0, send.queued - 1)
                if let at {
                    send.sentAt = at
                    send.channel = channel
                    send.seq = seq
                    send.refused = false
                }
            }
            func settle(chunk offset: UInt64) {
                if let index = sentIndex(of: offset) {
                    settle(&sentStdin[index].send)
                } else if let index = droppedIndex(of: offset) {
                    settle(&droppedStdin[index].send)  // dropped by the bound: only its state stays
                }  // else already held: freed
            }
            switch record {
            case .chunk(let offset):
                settle(chunk: offset)
            case .chunks(let offsets):
                for offset in offsets { settle(chunk: offset) }
            case .eof:
                settle(&eofSend)
            case .probe:
                break  // timed by the probe state, not by a send
            }
            // What a refusal of this input would name (D). Only while it can matter: sent on the
            // channel that is current now, not yet passed, stdin open on the grantor.
            if let at, let seq, record != .probe, rules.contains(.honourRefusals),
                channel == channelGeneration, !stdinClosedOnGrantor, !stdinIntegrityLost,
                end > reportedCursor || record == .eof
            {
                sentBySeq[seq] = SentInput(record: record, channel: channel, sentAt: at, end: end)
                // Refused before it registered: apply it now (a timer cannot follow from here; the next
                // heartbeat's rule 1 sends it again). Entries below this seq cannot name this process's
                // later inputs: dropped.
                if earlyRefusals.remove(seq) != nil, let sent = sentBySeq.removeValue(forKey: seq) {
                    _ = applyRefusal(seq: seq, sent: sent, schedule: false)
                }
                earlyRefusals = earlyRefusals.filter { $0 > seq }
            }
        }
    }

    /// The kept chunk that starts at `offset` (kept in offset order). Called with the lock held.
    private func sentIndex(of offset: UInt64) -> Int? {
        var low = sentStdin.startIndex
        var high = sentStdin.endIndex
        while low < high {
            let mid = (low + high) / 2
            if sentStdin[mid].offset < offset { low = mid + 1 } else { high = mid }
        }
        return low < sentStdin.endIndex && sentStdin[low].offset == offset ? low : nil
    }

    /// The dropped chunk that starts at `offset` (kept in offset order). Called with the lock held.
    private func droppedIndex(of offset: UInt64) -> Int? {
        var low = droppedStdin.startIndex
        var high = droppedStdin.endIndex
        while low < high {
            let mid = (low + high) / 2
            if droppedStdin[mid].offset < offset { low = mid + 1 } else { high = mid }
        }
        return low < droppedStdin.endIndex && droppedStdin[low].offset == offset ? low : nil
    }

    func sendSignal(_ sig: Int32) {
        stdinOps.yield(StdinOp(
            input: .signal(LeaseExecSignal(leaseID: leaseID, execID: execID, signal: sig)),
            blob: nil, record: nil))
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
