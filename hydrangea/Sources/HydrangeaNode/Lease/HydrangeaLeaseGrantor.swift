import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaWorkspaces

/// The grantor's lease service (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §1.4, §2.1, §8.4): it
/// owns the node's `WorkspaceLeaseGrantorTable` on the node clock, drives the host's
/// `WorkspaceLeaseServing` for every admitted offer and command, and feeds each borrower's lease
/// view.
///
/// One table for the node, not per channel: the fence view, tombstones and orphaned leases must
/// outlive a borrower's connection, since a borrower that re-opens with `resume` within the orphan
/// grace keeps its leases. For the same reason each borrower has one `LeaseOutputPump` that
/// survives re-opens; attaching a new view rewinds every ring (`pump.resync()`), so the first
/// output frame on it is a `replace`.
///
/// The output discipline is the namespace's contract: output is emitted only while the sink is not
/// congested, a command's pipes are read only while its ring has room, and an `exit` is emitted
/// only once its command's ring holds nothing unsent (a resync after it re-sends bytes behind the
/// exit, which the borrower places by the exit's lengths and offsets).
actor HydrangeaLeaseGrantor {
    struct ExecKey: Hashable, Sendable {
        let leaseID: UUID
        let execID: UUID
    }

    /// One queued event; an exit waits for its command's output to be sent.
    private struct Outgoing: Sendable {
        let event: WorkspaceLeaseEvent
        let after: ExecKey?
    }

    private struct Channel {
        let id: UUID
        let sink: any HydrangeaLeaseChannelSink
        let kick: AsyncStream<Void>.Continuation
        let drain: Task<Void, Never>
    }

    private struct Borrower {
        var pump: LeaseOutputPump
        var outbox: [Outgoing] = []
        var channel: Channel?
        var execs: Set<ExecKey> = []
    }

    private struct Running {
        let borrower: String
        var handle: (any ProcessHandle)?
        var task: Task<Void, Never>?
        /// Stdin bytes received in order, into the command's writer (lease stdin flow control,
        /// stage 1): what the heartbeat reports. The writer writes them to the command off this
        /// actor; a line-only handle gets whole lines from it (§8.19).
        var stdinReceived: UInt64 = 0
        var stdinWriter: HydrangeaLeaseStdinWriter?
        /// The end of stdin was received with every byte before it, or a write to the command
        /// failed (it closed its stdin or exited): nothing more is taken, and the heartbeat says so.
        var stdinClosed = false
        var ended = false
        var exitSent = false
        var roomWaiters: [CheckedContinuation<Void, Never>] = []
        /// Stdin and signals sent before the handle exists.
        var early: [WorkspaceLeaseInput] = []
        var earlyBlobs: [Data?] = []
    }

    nonisolated let deviceID: String
    /// This node's boot instance: every grant and every frame carries it.
    nonisolated let epoch: String
    private let serving: any WorkspaceLeaseServing
    private let servedClasses: Set<WorkspaceClass>
    private let clock: HydrangeaNodeClock
    private var table: WorkspaceLeaseGrantorTable
    private var borrowers: [String: Borrower] = [:]
    private var running: [ExecKey: Running] = [:]
    private var acquiring: Set<UUID> = []
    private var timer: Task<Void, Never>?
    private var timerDeadline: Date?
    private var stopped = false
    /// The lane cursor the grantor's checkout of `session` has applied (the lane service's
    /// follower of the session lane as `.lease`); nil holds a command that names a lane cursor
    /// until the barrier expires.
    private let laneApplied: @Sendable (SessionID) async -> UInt64?
    /// The op seq of the lease's reverse (write-back) lane after a finished command's last write;
    /// nil: no write-back to wait for. The lane service supplies it at node construction;
    /// ``setWriteBackCursor(_:)`` replaces it.
    private var writeBackCursor: @Sendable (SessionID, UUID) async -> UInt64?
    /// What the lane service needs of each lease it granted: the owner's session, project and
    /// generation. Read through ``laneGrants()``, which drops the ended ones.
    private var laneInfo: [UUID: HydrangeaLeaseLaneGrant] = [:]
    /// Worktree leases whose workspace the host was asked to prepare (`prepareCheckouts`).
    private var prepared: Set<UUID> = []
    /// The causal stamps of each lease's write-back lane, newest last (C5 P9): what the lane
    /// service reported as the checkout applied the owner's lane (`noteForwardApplied`). The
    /// borrower reads them off the lease channel's heartbeats; every heartbeat carries them all, so
    /// a lost one is repaired by the next.
    private var stamps: [UUID: [LeaseWriteBackCausal]] = [:]
    private static let stampLimit = 16
    /// Told when a lease adopted a fenced one: the lane service re-points the session's checkout
    /// at the new owner in place (the warm guest's mount stays valid).
    private let adoptedLease: @Sendable (SessionID, String, UInt64?) async -> Void

    init(
        deviceID: String, epoch: String = UUID().uuidString.lowercased(),
        serving: any WorkspaceLeaseServing, servedClasses: Set<WorkspaceClass>,
        clock: HydrangeaNodeClock, configuration: WorkspaceLeaseConfiguration = .default,
        laneApplied: @escaping @Sendable (SessionID) async -> UInt64? = { _ in nil },
        writeBackCursor: @escaping @Sendable (SessionID, UUID) async -> UInt64? = { _, _ in nil },
        adopted: @escaping @Sendable (SessionID, String, UInt64?) async -> Void = { _, _, _ in }
    ) {
        self.deviceID = deviceID
        self.epoch = epoch
        self.serving = serving
        self.servedClasses = servedClasses.filter(\.isLeasable)
        self.clock = clock
        self.laneApplied = laneApplied
        self.writeBackCursor = writeBackCursor
        self.adoptedLease = adopted
        self.table = WorkspaceLeaseGrantorTable(
            grantorDeviceID: deviceID, grantorEpoch: epoch, configuration: configuration)
    }

    // MARK: - Channels

    /// A borrower opened (or re-opened) its lease view. A re-open replaces the previous view, whose
    /// late `cancel` then detaches nothing. Returns the channel's id for the producer.
    func attach(
        borrower: String, sink: any HydrangeaLeaseChannelSink, resume: LiveViewResume?
    ) -> UUID {
        let now = clock.now()
        if let resume, !table.resume(borrower: borrower, epoch: resume.epoch, now: now) {
            // An older boot's resume: nothing of it lives here. The heartbeat below names this
            // epoch, and the borrower loses the leases it held under the old one.
        }
        table.heard(from: borrower, now: now)
        var state = borrowers[borrower] ?? Borrower(
            pump: LeaseOutputPump(ringCapacity: table.configuration.outputRingBytes))
        state.channel?.kick.finish()
        state.channel?.drain.cancel()
        let id = UUID()
        let (kicks, kick) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let drain = Task { [weak self] in
            for await _ in kicks {
                while let self, await self.flush(borrower: borrower, channel: id) {
                    await sink.waitForCredit()
                    guard sink.isOpen, !Task.isCancelled else { break }
                }
            }
        }
        state.channel = Channel(id: id, sink: sink, kick: kick, drain: drain)
        // Everything in flight on the old view is gone: rewind, and lead with a `replace`.
        state.pump.resync()
        state.outbox.insert(
            Outgoing(event: .heartbeat(heartbeat(for: borrower)), after: nil), at: 0)
        borrowers[borrower] = state
        // Trace the old view had not delivered is sent again on this one (the owner deduplicates).
        rewindTrace(for: borrower)
        kick.yield()
        reschedule()
        return id
    }

    /// The view is gone. The borrower's leases keep running; silence orphans them on the clock.
    func detach(borrower: String, channel: UUID) {
        guard let current = borrowers[borrower]?.channel, current.id == channel else { return }
        current.kick.finish()
        current.drain.cancel()
        borrowers[borrower]?.channel = nil
    }

    /// Install the reverse lane's cursor source: every `exit` then names the op the owner must
    /// have applied before it reports the command done.
    func setWriteBackCursor(_ cursor: @escaping @Sendable (SessionID) async -> UInt64?) {
        writeBackCursor = { session, _ in await cursor(session) }
    }

    /// The same, per lease: the source is told which lease's lane to fence.
    func setWriteBackCursor(forLease cursor: @escaping @Sendable (SessionID, UUID) async -> UInt64?) {
        writeBackCursor = cursor
    }

    /// The live leases whose workspace is a lane checkout of the owner's session: what the lane
    /// service follows and serves for.
    func laneGrants() -> [HydrangeaLeaseLaneGrant] {
        pruneLaneInfo()
        return laneInfo.values.filter { table.entry($0.leaseID)?.isLive == true }
            .sorted { $0.leaseID.uuidString < $1.leaseID.uuidString }
    }

    /// The fenced leases whose guest is still warm for adoption (C5 P9): their checkout and its
    /// forward follow stay until the adopting lease re-points them or the adoption grace runs out.
    func warmLaneGrants() -> [HydrangeaLeaseLaneGrant] {
        pruneLaneInfo()
        return laneInfo.values.filter { table.entry($0.leaseID).map { !$0.isLive } ?? false }
            .sorted { $0.leaseID.uuidString < $1.leaseID.uuidString }
    }

    /// An ended lease (not merely fenced) keeps no lane bookkeeping.
    private func pruneLaneInfo() {
        for leaseID in laneInfo.keys where table.entry(leaseID) == nil {
            laneInfo[leaseID] = nil
            prepared.remove(leaseID)
            stamps[leaseID] = nil
        }
    }

    /// The checkout of `session` applied the owner's lane through `forward`, and each of its
    /// write-back lanes stood at the given cursor before it did (C5 P9): the stamp that tells the
    /// owner which of its own edits the guest has seen, whichever connection the grantor's frames
    /// and acks take. Sent to each affected borrower at once, and repeated by every heartbeat.
    func noteForwardApplied(
        session: SessionID, forward: LaneCursor, writeBack: [UUID: LaneCursor]
    ) {
        var touched: Set<String> = []
        for (leaseID, cursor) in writeBack {
            guard let entry = table.entry(leaseID), entry.isLive, entry.sessionID == session else {
                continue
            }
            var ring = stamps[leaseID] ?? []
            let stamp = LeaseWriteBackCausal(leaseID: leaseID, forward: forward, writeBack: cursor)
            if ring.last == stamp { continue }
            ring.removeAll { $0.forward == forward }
            ring.append(stamp)
            if ring.count > Self.stampLimit { ring.removeFirst(ring.count - Self.stampLimit) }
            stamps[leaseID] = ring
            touched.insert(entry.borrowerDeviceID)
        }
        for borrower in touched.sorted() {
            // A stamp event supersedes the one still queued: every heartbeat carries them all.
            borrowers[borrower]?.outbox.removeAll {
                if case .heartbeat(let heartbeat) = $0.event { return heartbeat.writeBackCausal != nil }
                return false
            }
            send(.heartbeat(heartbeat(for: borrower)), to: borrower)
        }
    }

    /// The borrower's heartbeat: the table's epoch and lease list, with every live lease's stamps.
    /// The key is present, even empty, from this grantor on: the owner learns it stamps.
    private func heartbeat(for borrower: String) -> LeaseHeartbeat {
        let base = table.heartbeat(for: borrower)
        let live = Set(base.leaseIDs)
        let causal = stamps.filter { live.contains($0.key) }
            .sorted { $0.key.uuidString < $1.key.uuidString }.flatMap(\.value)
        return LeaseHeartbeat(
            grantorEpoch: base.grantorEpoch, leaseIDs: base.leaseIDs, writeBackCausal: causal,
            stdin: stdinPositions(for: borrower))
    }

    /// How much stdin this grantor has applied to each of the borrower's running commands (§8.19):
    /// the borrower sends again what a dropped connection lost. A command not yet started holds its
    /// input aside and says nothing, so the borrower does not send it twice.
    private func stdinPositions(for borrower: String) -> [LeaseStdinPosition]? {
        let positions = running.compactMap { key, process -> LeaseStdinPosition? in
            guard process.borrower == borrower, process.handle != nil, !process.ended else { return nil }
            return LeaseStdinPosition(
                leaseID: key.leaseID, execID: key.execID, offset: process.stdinReceived,
                closed: process.stdinClosed)
        }
        .sorted { ($0.leaseID.uuidString, $0.execID.uuidString) < ($1.leaseID.uuidString, $1.execID.uuidString) }
        return positions.isEmpty ? nil : positions
    }

    /// One running command's stdin as the heartbeat would report it now, with its writer's queue
    /// (tests, diagnostics). Nil before the command's handle exists or after it ended.
    struct StdinState: Sendable, Equatable {
        let received: UInt64
        let closed: Bool
        let queuedBytes: Int
        let peakQueuedBytes: Int
        let writing: Bool
        let idle: Bool
    }

    func stdinState(leaseID: UUID, execID: UUID) -> StdinState? {
        guard let process = running[ExecKey(leaseID: leaseID, execID: execID)],
            process.handle != nil, !process.ended
        else { return nil }
        let writer = process.stdinWriter
        return StdinState(
            received: process.stdinReceived, closed: process.stdinClosed,
            queuedBytes: writer?.queuedBytes ?? 0, peakQueuedBytes: writer?.peakQueuedBytes ?? 0,
            writing: writer?.isWriting ?? false, idle: writer?.isIdle ?? true)
    }

    /// The bound on a command's stdin queue when its handle does not pace
    /// (``HydrangeaLeaseStdinWriter/unpacedQueueBytes``); tests change it.
    private var unpacedStdinQueueBytes: Int? = HydrangeaLeaseStdinWriter.unpacedQueueBytes
    func setUnpacedStdinQueueBytes(_ bytes: Int?) { unpacedStdinQueueBytes = bytes }

    /// The mux discarded queued frames: every ring rewinds and the next output is a `replace`.
    func resync(borrower: String, channel: UUID) {
        guard borrowers[borrower]?.channel?.id == channel else { return }
        borrowers[borrower]?.pump.resync()
        rewindTrace(for: borrower)
        kick(borrower)
    }

    /// One input from the borrower's view, at control scope (the node forwards no other).
    func receive(_ input: WorkspaceLeaseInput, blob: Data?, from borrower: String) async {
        guard !stopped else { return }
        let now = clock.now()
        table.heard(from: borrower, now: now)
        switch input {
        case .offer(let offer):
            await admit(offer, from: borrower)
        case .exec(let request):
            await admitExec(request, from: borrower)
        case .stdin, .signal:
            deliverToProcess(input, blob: blob)
        case .release(let release):
            guard table.entry(release.leaseID)?.borrowerDeviceID == borrower,
                let revocation = table.release(release.leaseID, now: now)
            else { break }
            await apply(revocation, notify: false)
        case .ack(let ack):
            borrowers[borrower]?.pump.acknowledge(ack)
            acknowledgeTrace(ack.trace, from: borrower)
            for position in ack.outputs {
                let key = ExecKey(leaseID: position.leaseID, execID: position.execID)
                wakeReaders(key)
                retireIfDone(key)
            }
            kick(borrower)
        case .unknown:
            break
        }
        reschedule()
    }

    /// Fold an owner generation observed outside an offer (gossip, a summary; C5 P8): a newer one
    /// revokes the session's older leases and kills their commands.
    func observeOwnerGeneration(_ generation: UInt64, for session: SessionID) async {
        let revocations = table.observeOwnerGeneration(generation, for: session, now: clock.now())
        for revocation in revocations { await apply(revocation, notify: true) }
        reschedule()
    }

    /// End one lease for `reason` (capacity reclaim of an idle lease, departure at the exec
    /// boundary, serving disabled). False when the table declined (a running command).
    @discardableResult
    func revoke(_ leaseID: UUID, reason: WorkspaceLeaseEndReason) async -> Bool {
        guard let revocation = table.revoke(leaseID, reason: reason, now: clock.now()) else {
            return false
        }
        await apply(revocation, notify: true)
        reschedule()
        return true
    }

    /// Node stop: kill every command and release every hold. No frames are owed.
    func stop() async {
        stopped = true
        timer?.cancel()
        timer = nil
        for (key, process) in running {
            process.stdinWriter?.stop()
            process.handle?.sendSignal(SIGKILL)
            process.task?.cancel()
            wakeReaders(key)
        }
        for state in borrowers.values {
            state.channel?.kick.finish()
            state.channel?.drain.cancel()
        }
        let holds = table.entries.values.map(\.localHold)
        running = [:]
        borrowers = [:]
        for hold in holds { await serving.release(hold) }
    }

    // MARK: - Observation (tests, diagnostics)

    var leaseCount: Int { table.entries.count }
    func entry(_ leaseID: UUID) -> WorkspaceLeaseGrantorTable.Entry? { table.entry(leaseID) }
    /// One lease the grantor lends, as ``servedLeases()`` reports it.
    struct HydrangeaServedLease: Sendable, Equatable {
        let lease: MeshWorkspaceLease
        let session: SessionID
        let borrower: String
        let state: HydrangeaLeaseRow.State
        let runningCount: Int
        /// Whether the workspace is a lane checkout of the owner's session (a worktree lease).
        let hasLane: Bool
    }

    /// Every lease in the table, oldest grant first: what a viewer lists of the leases this node
    /// lends, with or without a lane checkout. An orphaned lease still counts as active; a fenced
    /// one is warm for adoption.
    func servedLeases() -> [HydrangeaServedLease] {
        table.entries.values.sorted {
            ($0.lease.grantedAt, $0.lease.id.uuidString) < ($1.lease.grantedAt, $1.lease.id.uuidString)
        }.map { entry in
            let state: HydrangeaLeaseRow.State
            if case .fenced = entry.state { state = .warmForAdoption } else { state = .active }
            return HydrangeaServedLease(
                lease: entry.lease, session: entry.sessionID, borrower: entry.borrowerDeviceID,
                state: state, runningCount: entry.running.count,
                hasLane: laneInfo[entry.lease.id] != nil)
        }
    }
    func isAttached(_ borrower: String) -> Bool { borrowers[borrower]?.channel != nil }
    func channelID(of borrower: String) -> UUID? { borrowers[borrower]?.channel?.id }
    func bufferedBytes(leaseID: UUID, execID: UUID) -> Int {
        borrowers.values.lazy.compactMap { $0.pump.ring(leaseID: leaseID, execID: execID) }
            .first?.bufferedBytes ?? 0
    }

    // MARK: - Offers

    private func admit(_ offer: WorkspaceLeaseOffer, from borrower: String) async {
        // A re-sent offer while the first is still acquiring is answered by that grant.
        guard !acquiring.contains(offer.leaseID) else { return }
        let now = clock.now()
        let admission = table.admit(offer, from: borrower, now: now)
        for revocation in admission.revocations { await apply(revocation, notify: true) }
        var adopting: WorkspaceLease?
        switch admission.decision {
        case .regrant(let grant):
            send(.grant(grant), to: borrower)
            return
        case .refuse(let reason):
            refuse(offer, reason, to: borrower)
            return
        case .acquire:
            break
        case .adopt(let prior):
            adopting = table.entry(prior.id)?.localHold
        }
        guard let requested = offer.spec.requestedClass, servedClasses.contains(requested),
            await serving.leasableClasses.contains(requested)
        else {
            refuse(offer, .servingDisabled, to: borrower)
            return
        }
        acquiring.insert(offer.leaseID)
        defer { acquiring.remove(offer.leaseID) }
        do {
            let (local, resolution) = try await serving.acquire(offer, adopting: adopting)
            guard !stopped else {
                await serving.release(local)
                return
            }
            let recorded = table.record(
                offer, from: borrower, local: local, architecture: resolution.architecture,
                emulated: resolution.emulated, guestWorktreePath: resolution.guestWorktreePath,
                now: clock.now())
            // An adoption inherits the fenced lease's undelivered trace (C5 §8.16): taken before
            // any suspension, while the fenced lease is still the ring's owner of record. It is
            // held here, out of every flush's reach, until the grant is queued (below).
            let (grant, inherited) = adoptTrace(for: offer, grant: recorded.grant)
            if let retired = recorded.retiredPrior { await serving.release(retired) }
            if let worktree = offer.spec.worktree, worktree.sessionID == offer.sessionID {
                laneInfo[offer.leaseID] = HydrangeaLeaseLaneGrant(
                    leaseID: offer.leaseID, sessionID: offer.sessionID,
                    projectUUID: worktree.projectUUID, borrowerDeviceID: borrower,
                    ownerGeneration: offer.ownerGeneration)
                if let prior = offer.adopt?.priorLeaseID {
                    // The adopted lease's lane bookkeeping goes with it, and the session's
                    // checkout follows the new owner in place, reset to its (promoted) lane.
                    laneInfo[prior] = nil
                    prepared.remove(prior)
                    stamps[prior] = nil
                    await adoptedLease(offer.sessionID, borrower, offer.ownerGeneration)
                }
            }
            // The grant says how far the inherited trace runs; its events follow on this lease.
            // The ring goes live in the step that queues the grant, with no suspension between:
            // the awaits above let any input kick a flush, and a ring already live then put its
            // events on the wire ahead of the grant, to an owner that holds no such lease yet and
            // drops them (the ring counts them sent and sends them again only after a heartbeat
            // interval without an ack).
            if let inherited, table.entry(offer.leaseID)?.isLive == true {
                traceRings[offer.leaseID] = inherited
            }
            send(.grant(grant), to: borrower)
        } catch let refusal as WorkspaceLeaseRefusalError {
            refuse(offer, refusal.reason, detail: refusal.detail, to: borrower)
        } catch {
            refuse(offer, .workspaceFailed, detail: "\(error)", to: borrower)
        }
    }

    private func refuse(
        _ offer: WorkspaceLeaseOffer, _ reason: WorkspaceLeaseRefusal, detail: String? = nil,
        to borrower: String
    ) {
        send(.refused(WorkspaceLeaseRefused(
            leaseID: offer.leaseID, reason: reason, detail: detail)), to: borrower)
    }

    // MARK: - Commands

    private func admitExec(_ request: LeaseExecRequest, from borrower: String) async {
        guard table.entry(request.leaseID).map({ $0.borrowerDeviceID == borrower }) ?? true else {
            return
        }
        var applied: UInt64?
        if request.laneOpSeq != nil, let session = table.entry(request.leaseID)?.sessionID {
            applied = await laneApplied(session)
        }
        switch table.admitExec(request, laneAppliedOpSeq: applied, now: clock.now()) {
        case .run:
            start(request, borrower: borrower)
        case .waitForLane:
            // Held; `tick` releases it at the barrier deadline, or P5's lane cursor earlier.
            reserve(request, borrower: borrower)
        case .duplicate, .unknownLease:
            break
        case .runAlreadyStarted:
            send(.exit(LeaseExecExit(leaseID: request.leaseID, execID: request.execID,
                exitCode: nil, signal: nil, stdoutLength: 0, stderrLength: 0,
                failure: "A run already owns this lease")), to: borrower)
        case .ended(let reason):
            send(.revoked(WorkspaceLeaseEnd(leaseID: request.leaseID, reason: reason)), to: borrower)
        }
    }

    /// Book a held command so its stdin and signals are kept until it starts.
    private func reserve(_ request: LeaseExecRequest, borrower: String) {
        let key = ExecKey(leaseID: request.leaseID, execID: request.execID)
        if running[key] == nil { running[key] = Running(borrower: borrower) }
    }

    /// Whether a received command is still reserved at its forward-lane barrier.
    func isExecAwaitingLane(leaseID: UUID, execID: UUID) -> Bool {
        guard let process = running[ExecKey(leaseID: leaseID, execID: execID)] else { return false }
        return process.task == nil && !process.ended
    }

    /// The lane checkout applied `opSeq` for `session`: held commands it satisfies run, and the
    /// session's worktree leases not yet prepared have their workspace acquired now (P8).
    func laneApplied(through opSeq: UInt64, session: SessionID) async {
        for request in table.laneApplied(through: opSeq, session: session, now: clock.now()) {
            if let borrower = table.entry(request.leaseID)?.borrowerDeviceID {
                start(request, borrower: borrower)
            }
        }
        prepareCheckouts(session)
        reschedule()
    }

    /// The prepared-checkout seam (C5 P8): the checkout a worktree lease mounts exists once the
    /// lane reports it, so the host may acquire the guest with it before the first command
    /// (`WorkspaceLeaseServing.prepare`) instead of at it. Once per lease, off this actor: a guest
    /// that takes long to boot holds neither the lane service nor the grantor.
    private func prepareCheckouts(_ session: SessionID) {
        for (leaseID, info) in laneInfo where info.sessionID == session && !prepared.contains(leaseID) {
            guard let entry = table.entry(leaseID), entry.isLive else { continue }
            prepared.insert(leaseID)
            let hold = entry.localHold
            let serving = serving
            Task { await serving.prepare(hold) }
        }
    }

    private func start(_ request: LeaseExecRequest, borrower: String) {
        guard let entry = table.entry(request.leaseID) else { return }
        let key = ExecKey(leaseID: request.leaseID, execID: request.execID)
        var process = running[key] ?? Running(borrower: borrower)
        guard process.task == nil else { return }
        borrowers[borrower, default: Borrower(
            pump: LeaseOutputPump(ringCapacity: table.configuration.outputRingBytes))]
            .pump.start(leaseID: key.leaseID, execID: key.execID)
        borrowers[borrower]?.execs.insert(key)
        let exec = WorkspaceExec(
            argv: request.argv, env: request.env, workdir: request.workdir,
            user: request.user.map { WorkspaceUser(uid: $0.uid, gid: $0.gid) },
            memoryLimitBytes: request.memoryLimitBytes,
            stdin: request.stdinClosed ? .closed : .pipe,
            attribution: WorkspaceExecAttribution(sessionID: entry.lease.local.owner))
        // The provider's own hold, never the granted id (§8.3): the provider minted its own.
        let hold = entry.localHold
        let serving = serving
        process.task = Task { [weak self] in
            let handle: any ProcessHandle
            do {
                if let run = request.run {
                    handle = try await serving.run(run, in: hold)
                } else {
                    handle = try await serving.exec(exec, in: hold)
                }
            } catch {
                await self?.ended(key, exitCode: nil, failure: "\(error)")
                return
            }
            guard await self?.started(key, handle) == true else {
                handle.sendSignal(SIGKILL)
                return
            }
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await self?.pumpOutput(handle.stdoutBytes, .stdout, key) }
                group.addTask { await self?.pumpOutput(handle.stderrBytes, .stderr, key) }
            }
            let code = await handle.wait()
            await self?.ended(key, exitCode: code, failure: nil)
        }
        running[key] = process
    }

    /// The command started: false when its lease ended meanwhile (the caller kills it).
    private func started(_ key: ExecKey, _ handle: any ProcessHandle) -> Bool {
        guard var process = running[key], !process.ended else { return false }
        process.handle = handle
        // The command's stdin writer: bounded when the engine does not pace (the host pipe, whose
        // write would otherwise block), unbounded for a pacing engine as before stage 1.
        let paced = (handle as? any ProcessStdinPacing)?.pacesStdin == true && handle.hasByteStreams
        process.stdinWriter = HydrangeaLeaseStdinWriter(
            handle: handle, maxQueuedBytes: paced ? nil : unpacedStdinQueueBytes,
            broken: { [weak self] writer, _ in
                Task { await self?.stdinBroken(key, writer) }
            })
        let early = zip(process.early, process.earlyBlobs)
        process.early = []
        process.earlyBlobs = []
        running[key] = process
        for (input, blob) in early { deliverToProcess(input, blob: blob) }
        return true
    }

    /// Read one of the command's byte streams into its ring, only while the ring has room. The
    /// bytes are the command's own, chunk for chunk (§8.19): a chunk bigger than the ring's room is
    /// fed in as room appears, and nothing is split, added or joined at a newline. (A handle with
    /// only lines gets its newline back from `ProcessHandle`'s default byte view.)
    private nonisolated func pumpOutput(
        _ bytes: AsyncThrowingStream<Data, Error>, _ stream: LeaseExecStream, _ key: ExecKey
    ) async {
        var iterator = bytes.makeAsyncIterator()
        while true {
            guard await waitForRoom(key) else { return }
            guard var pending = try? await iterator.next() else { return }
            while !pending.isEmpty {
                let taken = await append(pending, stream, key)
                guard taken >= 0 else { return }
                // A slice, not a copy: a multi-megabyte chunk is fed in over many wake-ups.
                pending = pending.dropFirst(taken)
                if !pending.isEmpty, !(await waitForRoom(key)) { return }
            }
        }
    }

    /// Buffer output; -1 when the command is gone.
    private func append(_ data: Data, _ stream: LeaseExecStream, _ key: ExecKey) -> Int {
        guard let process = running[key], !process.ended || process.handle != nil,
            borrowers[process.borrower] != nil
        else { return -1 }
        let taken = borrowers[process.borrower]?.pump.append(
            data, to: stream, leaseID: key.leaseID, execID: key.execID) ?? 0
        if taken > 0 { kick(process.borrower) }
        return taken
    }

    /// Suspends until the command's ring has room. False when the command is gone.
    private func waitForRoom(_ key: ExecKey) async -> Bool {
        while true {
            guard let process = running[key], !stopped,
                let state = borrowers[process.borrower],
                state.pump.ring(leaseID: key.leaseID, execID: key.execID) != nil
            else { return false }
            if state.pump.canRead(leaseID: key.leaseID, execID: key.execID) { return true }
            await withCheckedContinuation { continuation in
                running[key]?.roomWaiters.append(continuation)
            }
        }
    }

    private func wakeReaders(_ key: ExecKey) {
        guard let waiters = running[key]?.roomWaiters, !waiters.isEmpty else { return }
        running[key]?.roomWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    private func ended(_ key: ExecKey, exitCode: Int32?, failure: String?) async {
        guard var process = running[key], !process.ended else { return }
        process.ended = true
        process.handle = nil
        // The command is gone: what its stdin still held goes with it.
        process.stdinWriter?.stop()
        running[key] = process
        wakeReaders(key)
        let now = clock.now()
        let live = table.entry(key.leaseID)?.isLive ?? false
        let revocation = table.execFinished(leaseID: key.leaseID, execID: key.execID, now: now)
        if live, let ring = borrowers[process.borrower]?.pump.ring(
            leaseID: key.leaseID, execID: key.execID)
        {
            // The reverse lane's cursor after the command's last write: the owner holds the exit
            // until it applied that op (the write-back fence).
            var writeBackOpSeq: UInt64?
            if let session = table.entry(key.leaseID)?.sessionID {
                writeBackOpSeq = await writeBackCursor(session, key.leaseID)
            }
            let exit = LeaseExecExit(
                leaseID: key.leaseID, execID: key.execID, exitCode: exitCode,
                stdoutLength: ring.written(.stdout), stderrLength: ring.written(.stderr),
                writeBackOpSeq: writeBackOpSeq, failure: failure)
            borrowers[process.borrower]?.outbox.append(Outgoing(event: .exit(exit), after: key))
            kick(process.borrower)
        } else {
            forget(key)
        }
        if let revocation { await apply(revocation, notify: true) }
        reschedule()
    }

    private func deliverToProcess(_ input: WorkspaceLeaseInput, blob: Data?) {
        let key: ExecKey
        switch input {
        case .stdin(let stdin): key = ExecKey(leaseID: stdin.leaseID, execID: stdin.execID)
        case .signal(let signal): key = ExecKey(leaseID: signal.leaseID, execID: signal.execID)
        default: return
        }
        guard var process = running[key], !process.ended else { return }
        guard let handle = process.handle else {
            process.early.append(input)
            process.earlyBlobs.append(blob)
            running[key] = process
            return
        }
        switch input {
        case .signal(let signal):
            handle.sendSignal(signal.signal)
        case .stdin(let stdin):
            guard !process.stdinClosed else { return }
            let bytes = blob ?? Data()
            // A range that would end beyond UInt64 (an offset a peer chose) is dropped like a gap:
            // nothing is delivered, the cursor does not move, no EOF acts. The end is computed
            // with the overflow reported: a trap here would take the whole node down.
            let (end, overflowed) = stdin.offset.addingReportingOverflow(UInt64(bytes.count))
            guard !overflowed else { return }
            // Dedupe a re-sent range; a gap is dropped (the borrower re-sends from its position).
            if stdin.offset <= process.stdinReceived, end > process.stdinReceived {
                let fresh = Data(bytes.dropFirst(Int(process.stdinReceived - stdin.offset)))
                // Into the command's writer, which writes it off this actor (stage 1, decision C):
                // exactly the bytes the borrower wrote (§8.19), or whole lines for a line-only
                // handle. A writer whose bound is reached refuses the whole input: it is dropped
                // like a gap (the cursor does not move), and the borrower sends it again.
                guard process.stdinWriter?.append(fresh) == true else { return }
                process.stdinReceived = end
            }
            // The end of stdin closes it only once every byte before it is in. An EOF that crossed
            // a gap (the chunk before it lost with a connection, or refused as busy) is not acted
            // on: the borrower sends it again, after the missing bytes, from the heartbeat's
            // position (OPT-0.7.1; closing here lost those bytes for good). The close is queued
            // behind the bytes: the writer closes the command's stdin once it wrote them all.
            if stdin.eof, process.stdinReceived >= end {
                process.stdinClosed = true
                process.stdinWriter?.closeWhenDrained()
            }
            running[key] = process
        default:
            break
        }
    }

    /// Drop a command's ring once its exit went out and the borrower holds every byte.
    private func retireIfDone(_ key: ExecKey) {
        guard let process = running[key], process.ended, process.exitSent,
            borrowers[process.borrower]?.pump.isDrained(
                leaseID: key.leaseID, execID: key.execID) ?? true
        else { return }
        forget(key)
    }

    /// A write to the command's stdin failed (it closed its stdin, or exited): stdin is closed, and
    /// the heartbeat says so, where before stage 1 the failure was swallowed after the cursor had
    /// counted the bytes (review 4, F5). The writer already dropped what it held.
    private func stdinBroken(_ key: ExecKey, _ writer: HydrangeaLeaseStdinWriter) {
        guard var process = running[key], !process.ended, process.stdinWriter === writer,
            let handle = process.handle
        else { return }
        process.stdinClosed = true
        running[key] = process
        // Once: a broken writer never reaches its own close step.
        handle.closeStdin()
    }

    private func forget(_ key: ExecKey) {
        guard let process = running.removeValue(forKey: key) else { return }
        process.stdinWriter?.stop()
        for waiter in process.roomWaiters { waiter.resume() }
        borrowers[process.borrower]?.pump.finish(leaseID: key.leaseID, execID: key.execID)
        borrowers[process.borrower]?.execs.remove(key)
    }

    // MARK: - Ending

    private func apply(
        _ revocation: WorkspaceLeaseGrantorTable.Revocation, notify: Bool
    ) async {
        let leaseID = revocation.lease.id
        let borrower = revocation.lease.borrowerDeviceID
        for key in running.keys where key.leaseID == leaseID {
            running[key]?.handle?.sendSignal(SIGKILL)
            running[key]?.ended = true
            forget(key)
        }
        // A superseded owner's undelivered output is discarded with its lease (decision 7).
        borrowers[borrower]?.pump.finish(leaseID: leaseID)
        stamps[leaseID] = nil
        // A fenced lease keeps its undelivered trace for the lease that adopts it; any other end
        // takes the ring with it (nobody is left to deliver it to).
        if revocation.reason != .fenced { dropTrace(leaseID) }
        // Computed first: reading `borrowers` inside its own optional-chained modify traps.
        let doomed = borrowers[borrower]?.execs.filter { $0.leaseID == leaseID } ?? []
        borrowers[borrower]?.execs.subtract(doomed)
        borrowers[borrower]?.outbox.removeAll { $0.after?.leaseID == leaseID }
        if notify, revocation.reason != .released {
            send(.revoked(revocation.end), to: borrower)
        }
        if revocation.releasesLocal { await serving.release(revocation.localHold) }
    }

    // MARK: - Sending

    private func send(_ event: WorkspaceLeaseEvent, to borrower: String) {
        borrowers[borrower, default: Borrower(
            pump: LeaseOutputPump(ringCapacity: table.configuration.outputRingBytes))]
            .outbox.append(Outgoing(event: event, after: nil))
        kick(borrower)
    }

    private func kick(_ borrower: String) {
        borrowers[borrower]?.channel?.kick.yield()
    }

    /// Emit what is owed on `channel`. True when output is still owed and the sink is congested,
    /// so the drain waits for credit and calls again.
    private func flush(borrower: String, channel: UUID) -> Bool {
        guard var state = borrowers[borrower], let current = state.channel, current.id == channel,
            current.sink.isOpen
        else { return false }
        let sink = current.sink
        var sent = false
        func emitEvents() {
            var kept: [Outgoing] = []
            for item in state.outbox {
                if let key = item.after,
                    state.pump.ring(leaseID: key.leaseID, execID: key.execID)?.hasUnsent == true
                {
                    kept.append(item)
                    continue
                }
                guard let body = try? item.event.body() else { continue }
                _ = sink.emit(epoch: epoch, mode: item.event.frameMode, body: body, blob: nil)
                sent = true
                if let key = item.after { running[key]?.exitSent = true }
            }
            state.outbox = kept
        }
        emitEvents()
        let frameBytes = Self.frameBytes(for: sink.path)
        while !sink.isCongested, let frame = state.pump.nextFrame(maxBytes: frameBytes) {
            guard let body = try? WorkspaceLeaseEvent.output(frame.header).body() else { continue }
            _ = sink.emit(epoch: epoch, mode: frame.mode, body: body, blob: frame.bytes)
            sent = true
        }
        if !state.outbox.isEmpty { emitEvents() }
        if emitTrace(for: borrower, sink: sink) { sent = true }
        let owesOutput = state.execs.contains {
            state.pump.ring(leaseID: $0.leaseID, execID: $0.execID)?.hasUnsent == true
        } || owesTrace(for: borrower)
        borrowers[borrower] = state
        if sent { table.noteSent(to: borrower, now: clock.now()) }
        for key in state.execs { retireIfDone(key) }
        return owesOutput && sink.isOpen
    }

    /// An output frame's blob size for `path`. `isCongested` only counts frames against the credit
    /// window, so up to a full window (at most `LiveViewLimits.windowRange.upperBound`) of appends
    /// can queue in the mux between its flush ticks; past the mux's per-path append cap it
    /// discards them all and asks for a resync, and a frame at the cap would re-overflow forever.
    /// A window of these stays under the cap the mux applies to this namespace (OPT-0.7.6: 1 MiB
    /// local, 256 KiB relayed, the same constants the mux reads).
    static func frameBytes(for path: LiveViewPath) -> Int {
        let caps = LiveViewAppendCaps.workspaceLease
        let cap = path.pathClass == .relayed ? caps.relayed : caps.local
        return cap / (LiveViewLimits.windowRange.upperBound + 2)
    }

    // MARK: - The clock

    private func reschedule() {
        guard !stopped else { return }
        let now = clock.now()
        guard let deadline = table.nextDeadline(after: now) else {
            timer?.cancel()
            timer = nil
            timerDeadline = nil
            return
        }
        if timer != nil, let scheduled = timerDeadline, scheduled <= deadline { return }
        timer?.cancel()
        timerDeadline = deadline
        let delay = max(0, deadline.timeIntervalSince(now))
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
        timerDeadline = nil
        guard !stopped else { return }
        let tick = table.tick(now: clock.now())
        for request in tick.released {
            if let borrower = table.entry(request.leaseID)?.borrowerDeviceID {
                start(request, borrower: borrower)
            }
        }
        for revocation in tick.revocations { await apply(revocation, notify: true) }
        for hold in tick.reaped { await serving.release(hold) }
        for (borrower, _) in tick.heartbeats.sorted(by: { $0.key < $1.key })
        where borrowers[borrower]?.channel != nil {
            send(.heartbeat(heartbeat(for: borrower)), to: borrower)
        }
        resendStaleTrace()
        reschedule()
    }

    // MARK: - Trace rings (C5 §8.16)

    /// Each lease's undelivered trace, keyed by lease id. A ring lives until the owner acknowledged
    /// what it held, the lease ended (a fenced lease's ring is handed to the lease that adopts
    /// it), or the lease is gone from the table.
    private var traceRings: [UUID: LeaseTraceRing] = [:]
    /// When a lease's trace was last handed to its borrower's view, to resend what stays unacked.
    private var traceSentAt: [UUID: Date] = [:]
    private let traceLimits = LeaseTraceRing.Limits()

    /// The host's trace source for a leased guest: gate events, exec records and DNS answers
    /// attributed to the lease's owner session. They wait in the lease's ring, are sent to the
    /// owner on the lease channel, and stay until the owner acknowledges ingesting them. Only a
    /// live lease takes events: a fenced one's guest belongs to a superseded owner (decision 7).
    /// False when the lease is not live here.
    @discardableResult
    func noteTrace(leaseID: UUID, events: [HydrangeaTraceEvent]) -> Bool {
        guard !stopped, let entry = table.entry(leaseID), entry.isLive else { return false }
        guard !events.isEmpty else { return true }
        let session = entry.sessionID
        traceRings[leaseID, default: LeaseTraceRing(limits: traceLimits)].append(events.map {
            HydrangeaTraceEvent(
                seq: $0.seq, generation: $0.generation, atMs: $0.atMs, sessionID: session,
                attribution: $0.attribution, body: $0.body)
        })
        kick(entry.borrowerDeviceID)
        return true
    }

    /// The lease's ring as it stands: what is held for the owner (tests, diagnostics).
    func traceRing(_ leaseID: UUID) -> LeaseTraceRing? { traceRings[leaseID] }

    /// Everything on this borrower's rings is unsent again.
    private func rewindTrace(for borrower: String) {
        for (leaseID, _) in traceRings where table.entry(leaseID)?.borrowerDeviceID == borrower {
            traceRings[leaseID]?.rewind()
        }
    }

    /// The owner ingested these positions: the rings discard what they cover. A position for a
    /// lease of another borrower is ignored. An emptied ring stays for the lease's life, so its
    /// numbering goes on where it was (the owner deduplicates by it).
    private func acknowledgeTrace(_ positions: [LeaseTracePosition], from borrower: String) {
        for position in positions where table.entry(position.leaseID)?.borrowerDeviceID == borrower {
            traceRings[position.leaseID]?.acknowledge(through: position.through)
        }
    }

    private func dropTrace(_ leaseID: UUID) {
        traceRings[leaseID] = nil
        traceSentAt[leaseID] = nil
    }

    /// One chunk per lease per pass while the view has credit; true when one went out. The
    /// batch carries the lease's owner generation, which the owner checks against its fence.
    private func emitTrace(for borrower: String, sink: any HydrangeaLeaseChannelSink) -> Bool {
        var sent = false
        for leaseID in traceRings.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard !sink.isCongested, let entry = table.entry(leaseID),
                entry.borrowerDeviceID == borrower, entry.isLive,
                let chunk = traceRings[leaseID]?.nextChunk()
            else { continue }
            let event = WorkspaceLeaseEvent.trace(LeaseTraceBatch(
                leaseID: leaseID, ownerGeneration: entry.lease.local.ownerGeneration, events: chunk))
            guard let body = try? event.body() else { continue }
            _ = sink.emit(epoch: epoch, mode: event.frameMode, body: body, blob: nil)
            traceSentAt[leaseID] = clock.now()
            sent = true
        }
        return sent
    }

    private func owesTrace(for borrower: String) -> Bool {
        traceRings.contains {
            $0.value.hasUnsent && table.entry($0.key).map { $0.borrowerDeviceID == borrower && $0.isLive } == true
        }
    }

    /// An unacknowledged ring that was sent more than a heartbeat ago is sent again from its
    /// acknowledged position: the owner may not have been able to ingest it yet (no session
    /// open, the trace starting), and the view may have dropped it. Rings of leases that left the
    /// table go.
    private func resendStaleTrace() {
        let now = clock.now()
        let after = table.configuration.heartbeatInterval
        for leaseID in Array(traceRings.keys) {
            guard let entry = table.entry(leaseID) else {
                dropTrace(leaseID)
                continue
            }
            guard entry.isLive, let ring = traceRings[leaseID], !ring.isEmpty, !ring.hasUnsent,
                let sentAt = traceSentAt[leaseID], now.timeIntervalSince(sentAt) >= after
            else { continue }
            traceRings[leaseID]?.rewind()
            kick(entry.borrowerDeviceID)
        }
    }

    /// An adopting grant: the fenced lease's ring becomes the new lease's, renumbered from 1 and
    /// unsent (the events and, when the ring overflowed, its loss marker), and the grant names
    /// the position the new owner will have ingested them through. The fenced lease is retired.
    /// The ring is returned, not installed: it goes live with the grant (see `admit`), because a
    /// trace frame ahead of the grant reaches an owner that does not hold the lease yet.
    private func adoptTrace(for offer: WorkspaceLeaseOffer, grant: WorkspaceLeaseGrant)
        -> (grant: WorkspaceLeaseGrant, ring: LeaseTraceRing?)
    {
        guard let prior = offer.adopt?.priorLeaseID, var ring = traceRings.removeValue(forKey: prior)
        else { return (grant, nil) }
        traceSentAt[prior] = nil
        guard !ring.isEmpty else { return (grant, nil) }
        ring.renumber()
        let adopting = WorkspaceLeaseGrant(
            hold: grant.hold, grantorDeviceID: grant.grantorDeviceID,
            borrowerDeviceID: grant.borrowerDeviceID, grantorEpoch: grant.grantorEpoch,
            architecture: grant.architecture, emulated: grant.emulated,
            guestWorktreePath: grant.guestWorktreePath, grantedAt: grant.grantedAt,
            traceThrough: ring.tip)
        return (adopting, ring)
    }
}
