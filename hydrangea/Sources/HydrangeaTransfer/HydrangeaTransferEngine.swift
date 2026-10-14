import Foundation
import HydrangeaProtocol
import HydrangeaCore

package protocol HydrangeaTransferTransport: Sendable {
    /// Opens only when the committed peer runtime has a learned identity and advertises the
    /// existing receive-transfer capability. This deliberately does not use the selector helper.
    func openChannel(to deviceID: String) async -> (any TransferChannel)?
    func closeTransferChannel(to deviceID: String) async
}

package struct HydrangeaTransferTransportHandle: Sendable {
    package let channel: any TransferChannel
    private let closeOperation: @Sendable () async -> Void

    package init(
        channel: any TransferChannel,
        close: @escaping @Sendable () async -> Void
    ) {
        self.channel = channel
        self.closeOperation = close
    }

    package func close() async { await closeOperation() }
}

/// A closure-backed transport, for a caller that already owns the channel-opening decision. The
/// node's own transport conforms directly against the committed client runtime instead.
package actor ClosureHydrangeaTransferTransport: HydrangeaTransferTransport {
    package typealias Open = @Sendable (String) async -> HydrangeaTransferTransportHandle?

    private let open: Open
    private var handles: [String: HydrangeaTransferTransportHandle] = [:]

    package init(open: @escaping Open) { self.open = open }

    package func openChannel(to deviceID: String) async -> (any TransferChannel)? {
        if let stale = handles.removeValue(forKey: deviceID) { await stale.close() }
        guard let handle = await open(deviceID) else { return nil }
        handles[deviceID] = handle
        return handle.channel
    }

    package func closeTransferChannel(to deviceID: String) async {
        guard let handle = handles.removeValue(forKey: deviceID) else { return }
        await handle.close()
    }
}

package struct NoopHydrangeaTransferClaimProjection: HydrangeaTransferClaimProjection {
    package init() {}
    package func publishTransferClaims(_ snapshot: HydrangeaTransferClaimSnapshot) async {}
}

package struct UnavailableHydrangeaTransferPersistence: HydrangeaTransferPersistence {
    package init() {}
    package func beginTransfer(_ lock: SessionTransferLock) async throws {
        throw SessionTransferError.unavailable("Session transfer persistence is unavailable.")
    }
    package func updateTransferState(
        transferID: String, to state: SessionTransferState, at: Date
    ) async throws {
        throw SessionTransferError.unavailable("Session transfer persistence is unavailable.")
    }
    package func tombstoneSource(_ request: TransferSourceTombstoneRequest) async throws {
        throw SessionTransferError.unavailable("Session transfer persistence is unavailable.")
    }
    package func activateDestination(_ activation: TransferDestinationActivation) async throws {
        throw SessionTransferError.unavailable("Session transfer persistence is unavailable.")
    }
    package func clearTransfer(transferID: String) async throws {}
    package func transfer(transferID: String) async throws -> SessionTransferLock? { nil }
    package func activeTransfer(sessionID: SessionID) async throws -> SessionTransferLock? { nil }
    package func allActiveTransfers() async throws -> [SessionTransferLock] { [] }
    package func sourceRecoveryFacts(
        transferID: String
    ) async throws -> TransferSourceRecoveryFacts? { nil }
}

package struct UnavailableHydrangeaTransferRepository: HydrangeaTransferRepository {
    package init() {}
    package func createBundle(_ request: TransferBundleRequest) async throws -> URL {
        throw SessionTransferError.unavailable("Session transfer repository is unavailable.")
    }
    package func destinationFacts(
        _ request: TransferDestinationRepositoryRequest
    ) async -> TransferDestinationRepositoryFacts {
        TransferDestinationRepositoryFacts(branchExists: false, presentSHAs: [])
    }
    package func stageWorktree(
        _ request: TransferStageWorktreeRequest
    ) async throws -> TransferStagedWorktree {
        throw SessionTransferError.unavailable("Session transfer repository is unavailable.")
    }
    package func discardWorktree(_ request: TransferDiscardWorktreeRequest) async throws {}
}

/// Route-blind owner of the source coordinator, destination importer, transfer claims, and crash
/// recovery. The selected route supplies exactly one dependency set and one claim authority.
public actor HydrangeaTransferEngine {
    package struct Dependencies: Sendable {
        package let payloadDelegate: (any HydrangeaTransferPayloadDelegate)?
        package let persistence: any HydrangeaTransferPersistence
        package let repository: any HydrangeaTransferRepository
        package let transport: any HydrangeaTransferTransport
        package let mirrorSource: any HydrangeaTransferMirrorSource
        package let claimAuthority: HydrangeaTransferClaimAuthority
        package let claimProjection: any HydrangeaTransferClaimProjection
        /// The node's single project fence. Nil leaves the engine on the pre-fence session-only
        /// ordering; the node always injects one, so only narrow harnesses run without it.
        package let projectFence: HydrangeaProjectMutationFence?
        /// Authoritative local session -> project identity, re-asked per operation rather than
        /// cached: a stale answer would take the writer on the wrong project.
        package let resolveSessionProjectUUID: (@Sendable (SessionID) async -> UUID?)?
        package let stagingRoot: URL
        package let now: @Sendable () -> Date
        package let makeTransferID: @Sendable () -> String
        /// The longest an inbound offer waits for this device's project writer and session claim.
        /// The offer is handled inline on the source's connection, so an unbounded wait stalls
        /// every later message from that peer while the source's session sits detached; past this
        /// the offer is refused and the source restores it. Kept well under the source's reply
        /// timeout so the refusal is what the source hears.
        package let inboundAdmissionTimeout: Duration
        /// How long an accepted inbound transfer may go without a message from its source while
        /// it is still receiving. Past it the source has certainly given up — its own reply
        /// timeout is far shorter — and, not having heard `ready`, cannot have tombstoned its
        /// copy, so discarding the half-received move is safe.
        package let inboundIdleTimeout: Duration
        /// How long a fully staged arrival waits for its source's commit after `ready`. The
        /// source commits immediately on hearing `ready`, so silence past this means it is gone;
        /// the arrival is handed to the user (`inboundTransferStranded`) rather than guessed at.
        package let inboundCommitTimeout: Duration
        /// The source coordinator's reply waits (`SessionTransferCoordinator.Config`).
        package let coordinatorConfig: SessionTransferCoordinator.Config
        /// C3 N6, source side: seals the session's open trace segment inside the source lease and
        /// returns the chain head for the offer. Nil (or an answer of nil) sends no head.
        package let traceHandoff: TransferSourceTraceHandoffProvider?
        /// C3 N6, destination side: told the offered head once the move has committed, so the
        /// trace continues the chain under the new owner generation.
        package let traceAdopt: (@Sendable (SessionID, HydrangeaHead) async -> Void)?

        package init(
            payloadDelegate: (any HydrangeaTransferPayloadDelegate)?,
            persistence: any HydrangeaTransferPersistence,
            repository: any HydrangeaTransferRepository,
            transport: any HydrangeaTransferTransport,
            mirrorSource: any HydrangeaTransferMirrorSource,
            claimAuthority: HydrangeaTransferClaimAuthority,
            claimProjection: any HydrangeaTransferClaimProjection,
            projectFence: HydrangeaProjectMutationFence? = nil,
            resolveSessionProjectUUID: (@Sendable (SessionID) async -> UUID?)? = nil,
            stagingRoot: URL,
            now: @escaping @Sendable () -> Date = Date.init,
            makeTransferID: @escaping @Sendable () -> String = { UUID().uuidString },
            inboundAdmissionTimeout: Duration = .seconds(20),
            inboundIdleTimeout: Duration = .seconds(300),
            inboundCommitTimeout: Duration = .seconds(120),
            coordinatorConfig: SessionTransferCoordinator.Config = .init(),
            traceHandoff: TransferSourceTraceHandoffProvider? = nil,
            traceAdopt: (@Sendable (SessionID, HydrangeaHead) async -> Void)? = nil
        ) {
            self.payloadDelegate = payloadDelegate
            self.persistence = persistence
            self.repository = repository
            self.transport = transport
            self.mirrorSource = mirrorSource
            self.claimAuthority = claimAuthority
            self.claimProjection = claimProjection
            self.projectFence = projectFence
            self.resolveSessionProjectUUID = resolveSessionProjectUUID
            self.stagingRoot = stagingRoot
            self.now = now
            self.makeTransferID = makeTransferID
            self.inboundAdmissionTimeout = inboundAdmissionTimeout
            self.inboundIdleTimeout = inboundIdleTimeout
            self.inboundCommitTimeout = inboundCommitTimeout
            self.coordinatorConfig = coordinatorConfig
            self.traceHandoff = traceHandoff
            self.traceAdopt = traceAdopt
        }
    }

    /// One transfer's two leases, taken project-then-session and always released session-then-
    /// project. They are stored together so no recovery path can drop half the pair.
    ///
    /// The project lease is held only while the transfer changes the project's repository: the
    /// source until it tombstones, the destination until it has staged. From there each side only
    /// waits on the other Mac, which may never answer, so the lease is dropped early
    /// (`withoutProjectWriter`) and the session claim alone keeps the chat out of reach — a move
    /// stranded by a vanished peer then blocks nothing but the chat it is moving.
    private struct HeldClaim {
        let project: HydrangeaProjectWriterLease?
        /// The project this transfer resolved before it locked anything. Kept after the lease is
        /// dropped: it is what attributes the transfer's active row (`resolvedProjectUUID`), and an
        /// unattributable row closes periodic capture on every project.
        let projectUUID: UUID?
        let session: HydrangeaTransferClaimLease

        init(project: HydrangeaProjectWriterLease?, session: HydrangeaTransferClaimLease) {
            self.init(project: project, projectUUID: project?.projectUUID, session: session)
        }

        init(
            project: HydrangeaProjectWriterLease?, projectUUID: UUID?,
            session: HydrangeaTransferClaimLease
        ) {
            self.project = project
            self.projectUUID = projectUUID
            self.session = session
        }

        /// The same claim once its project lease has been released.
        var withoutProjectWriter: HeldClaim {
            HeldClaim(project: nil, projectUUID: projectUUID, session: session)
        }
    }

    private let dependencies: Dependencies
    private let importer: SessionTransferImporter
    private var started = false
    private var inboundClaims: [String: HeldClaim] = [:]
    private var retainedOutboundClaims: [String: HeldClaim] = [:]
    /// Outbound transfers whose coordinator is running in this process right now. Recovery runs on
    /// every peer change and must never clear, release or re-drive one of these out from under it.
    private var liveOutboundTransferIDs: Set<String> = []
    /// Inbound bookkeeping for the idle watchdog: when the source was last heard, which transfers
    /// are mid-chunk (staging can legitimately take minutes on this side), and which arrivals have
    /// already been handed to the user as stranded.
    private var inboundLastActivity: [String: ContinuousClock.Instant] = [:]
    private var inboundBusy: Set<String> = []
    private var strandedInbound: Set<String> = []
    private var inboundWatchdogs: [String: Task<Void, Never>] = [:]
    /// The trace head each accepted inbound offer carried, until its move commits or is cancelled.
    private var inboundTraceHeads: [String: (sessionID: SessionID, head: HydrangeaHead)] = [:]

    package init(dependencies: Dependencies) {
        self.dependencies = dependencies
        self.importer = SessionTransferImporter(
            persistence: dependencies.persistence,
            repository: dependencies.repository,
            payloadDelegate: dependencies.payloadDelegate,
            mirrorSource: dependencies.mirrorSource,
            stagingRoot: dependencies.stagingRoot,
            now: dependencies.now)
    }

    /// Must finish before the selected durability producer starts.
    @discardableResult
    public func start() async throws -> HydrangeaTransferClaimSnapshot {
        if started { return await dependencies.claimAuthority.snapshot() }
        let locks = try await dependencies.persistence.allActiveTransfers()
        let snapshot = await dependencies.claimAuthority.bootstrap(from: locks)
        await dependencies.claimProjection.publishTransferClaims(snapshot)
        started = true
        return snapshot
    }

    /// Moves one session. `request.evacuation` rides on the offer as is. `stepCheckpoint` is the
    /// source-side hook for a mid-turn move (B2): asked once the source lease is held, and its
    /// answer rides on the offer too. Both reach the destination's activation. `stepHandoff` is the
    /// same hook in its step-handoff form (it may throw, and may add backend payloads); when both
    /// are given it wins.
    @discardableResult
    public func transfer(
        _ request: TransferRequest,
        stepCheckpoint: TransferSourceStepCheckpointProvider? = nil,
        stepHandoff: TransferSourceStepHandoffProvider? = nil
    ) async throws -> TransferResult {
        _ = try await start()
        guard dependencies.payloadDelegate != nil else {
            throw SessionTransferError.unavailable(
                "Session transfer is unavailable on this device.")
        }
        // Capability/channel preflight is deliberately before writer acquisition and detach.
        guard let channel = await dependencies.transport.openChannel(
            to: request.destinationDeviceID)
        else {
            throw SessionTransferError.disconnected(
                "The other Mac isn't connected or can't receive transfers.")
        }

        let transferID = dependencies.makeTransferID()
        liveOutboundTransferIDs.insert(transferID)
        defer { liveOutboundTransferIDs.remove(transferID) }
        // Global order: the project writer is taken before the session claim, and an outbound
        // transfer resolves its project from the local session before either lock. A session
        // whose project cannot be resolved fails here, before any claim is taken — an
        // unattributable move is exactly the one no fence can protect.
        let projectLease: HydrangeaProjectWriterLease?
        do {
            projectLease = try await acquireProjectWriter(
                sessionID: request.sessionID, reason: "session-transfer-outbound")
        } catch {
            await dependencies.transport.closeTransferChannel(to: request.destinationDeviceID)
            throw error
        }

        let claim: HeldClaim
        do {
            let acquired = try await dependencies.claimAuthority.acquireTransfer(
                sessionID: request.sessionID, transferID: transferID)
            claim = HeldClaim(project: projectLease, session: acquired.0)
            await dependencies.claimProjection.publishTransferClaims(acquired.1)
        } catch {
            await releaseProjectWriter(projectLease)
            await dependencies.transport.closeTransferChannel(to: request.destinationDeviceID)
            throw error
        }

        let fence = dependencies.projectFence
        let coordinator = SessionTransferCoordinator(
            request: request,
            transferID: transferID,
            payloadDelegate: dependencies.payloadDelegate,
            channel: channel,
            persistence: dependencies.persistence,
            repository: dependencies.repository,
            config: dependencies.coordinatorConfig,
            onTombstoned: {
                // The tombstone was the source's last change to the project; from here it only
                // waits for the destination. Releasing is idempotent per lease, so the later
                // `releaseAndPublish` of this claim is a harmless repeat.
                if let projectLease { await fence?.releaseWriter(projectLease) }
            },
            stepCheckpoint: stepCheckpoint,
            stepHandoff: stepHandoff,
            traceHandoff: dependencies.traceHandoff)
        do {
            let result = try await coordinator.run(now: dependencies.now())
            await dependencies.transport.closeTransferChannel(to: request.destinationDeviceID)
            await releaseAndPublish(claim)
            return result
        } catch SessionTransferError.committedButUnconfirmed {
            // The durable tombstone and writer survive both the task and a process relaunch. The
            // project lease went back at the tombstone: a destination that never confirms holds
            // up only this chat, never the project.
            retainedOutboundClaims[transferID] = claim.withoutProjectWriter
            await dependencies.transport.closeTransferChannel(to: request.destinationDeviceID)
            throw SessionTransferError.committedButUnconfirmed
        } catch {
            // Coordinator.run does not return until restore + journal cleanup have completed.
            await dependencies.transport.closeTransferChannel(to: request.destinationDeviceID)
            if await transferJournalIsActive(transferID) {
                retainedOutboundClaims[transferID] = claim
            } else {
                await releaseAndPublish(claim)
            }
            throw error
        }
    }

    /// `localHostDeparting` is the destination's own presence card saying `departing` (R8): the
    /// offer is refused before any claim or lease is taken. The reason rides the existing
    /// `TransferReject.reason` field as its raw string, so no wire shape changes.
    public func receiveOffer(
        _ offer: TransferOffer, from deviceID: String, localHostDeparting: Bool = false
    ) async -> [HostMsg] {
        if localHostDeparting {
            return [.transferReject(TransferReject(
                transferID: offer.transferID, reason: .departing))]
        }
        guard (try? await start()) != nil else {
            return [.transferReject(TransferReject(
                transferID: offer.transferID, reason: .transferUnavailable))]
        }
        guard dependencies.payloadDelegate != nil else {
            return [.transferReject(TransferReject(
                transferID: offer.transferID, reason: .transferUnavailable))]
        }
        var acquiredHere: HeldClaim?
        if inboundClaims[offer.transferID] == nil {
            func refuse(_ error: Error) -> [HostMsg] {
                [.transferReject(TransferReject(
                    transferID: offer.transferID, reason: .alreadyTransferring,
                    message: error is AdmissionExpired ? Self.busyMessage : nil))]
            }
            // Inbound takes its project identity from the offer, which already carries it, so the
            // project writer is still taken before the session claim on this side too.
            let fence = dependencies.projectFence
            let projectUUID = Self.projectUUID(of: offer.project)
            let projectLease: HydrangeaProjectWriterLease?
            do {
                projectLease = try await withinAdmissionDeadline({
                    try await fence?.acquireWriter(
                        projectUUID: projectUUID, reason: "session-transfer-inbound",
                        lane: .sessionTransfer)
                }, discard: { lease in
                    if let lease { await fence?.releaseWriter(lease) }
                })
            } catch {
                return refuse(error)
            }
            let authority = dependencies.claimAuthority
            let sessionID = offer.record.sessionID
            let transferID = offer.transferID
            do {
                let acquired = try await withinAdmissionDeadline({
                    try await authority.acquireTransfer(
                        sessionID: sessionID, transferID: transferID)
                }, discard: { acquired in
                    _ = await authority.releaseTransfer(acquired.0)
                })
                acquiredHere = HeldClaim(project: projectLease, session: acquired.0)
                await dependencies.claimProjection.publishTransferClaims(acquired.1)
            } catch {
                await releaseProjectWriter(projectLease)
                return refuse(error)
            }
        }
        let replies = await importer.receiveOffer(offer, from: deviceID)
        if replies.contains(where: { if case .transferAccept = $0 { true } else { false } }) {
            if let head = offer.traceHead, dependencies.traceAdopt != nil {
                inboundTraceHeads[offer.transferID] = (offer.record.sessionID, head)
            }
            if let acquiredHere { inboundClaims[offer.transferID] = acquiredHere }
            if inboundClaims[offer.transferID] != nil { watchInbound(offer.transferID) }
        } else if let acquiredHere {
            if await transferJournalIsActive(offer.transferID) {
                inboundClaims[offer.transferID] = acquiredHere
                watchInbound(offer.transferID)
            } else {
                await releaseAndPublish(acquiredHere)
            }
        }
        return replies
    }

    public func receiveChunk(_ chunk: TransferChunk) async -> [HostMsg] {
        guard (try? await start()) != nil else { return [] }
        let transferID = chunk.transferID
        // Busy while this side works: the final chunk stages the whole session (a fetch and a
        // worktree add), and the source is the one waiting then, not the one gone quiet.
        noteInboundActivity(transferID)
        inboundBusy.insert(transferID)
        let replies = await importer.receiveChunk(chunk)
        inboundBusy.remove(transferID)
        noteInboundActivity(transferID)
        if replies.contains(where: { if case .transferReady = $0 { true } else { false } }) {
            // Staged: this side's last change to the project. Only the source's commit is left,
            // and a source that vanished here must not keep the project fenced.
            if let claim = inboundClaims[transferID], let project = claim.project {
                inboundClaims[transferID] = claim.withoutProjectWriter
                await releaseProjectWriter(project)
            }
        } else if inboundClaims[transferID] != nil, !(await transferJournalIsActive(transferID)) {
            // The importer failed staging and cleared the row; nothing will come back for these.
            await endInbound(transferID, durableLock: nil)
        }
        return replies
    }

    public func receiveCommit(_ transferID: String) async -> [HostMsg] {
        guard (try? await start()) != nil else { return [] }
        let durableLock = try? await dependencies.persistence.transfer(transferID: transferID)
        noteInboundActivity(transferID)
        let replies = await importer.receiveCommit(transferID)
        if replies.contains(where: { if case .transferCommitted = $0 { true } else { false } }) {
            if let carried = inboundTraceHeads.removeValue(forKey: transferID) {
                await dependencies.traceAdopt?(carried.sessionID, carried.head)
            }
            if inboundClaims[transferID] != nil {
                await endInbound(transferID, durableLock: nil)
            } else if let durableLock {
                await releaseDurableClaim(durableLock)
            }
        }
        return replies
    }

    public func receiveCancel(_ transferID: String) async {
        guard (try? await start()) != nil else { return }
        let durableLock = try? await dependencies.persistence.transfer(transferID: transferID)
        inboundTraceHeads[transferID] = nil
        await importer.receiveCancel(transferID)
        if !(await transferJournalIsActive(transferID)) {
            await endInbound(transferID, durableLock: durableLock)
        }
    }

    // MARK: Inbound liveness

    private func noteInboundActivity(_ transferID: String) {
        guard inboundClaims[transferID] != nil else { return }
        inboundLastActivity[transferID] = ContinuousClock.now
    }

    /// One watchdog per accepted inbound transfer, for as long as this process holds its claim.
    /// It is the only thing that notices a source that simply stops talking: recovery handles a
    /// relaunch, and a peer-change pass deliberately leaves live transfers alone.
    private func watchInbound(_ transferID: String) {
        noteInboundActivity(transferID)
        guard inboundWatchdogs[transferID] == nil else { return }
        let shortest = min(dependencies.inboundIdleTimeout, dependencies.inboundCommitTimeout)
        let tick = max(.milliseconds(20), min(.seconds(15), shortest / 4))
        inboundWatchdogs[transferID] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: tick)
                guard let self, await self.checkInbound(transferID) else { return }
            }
        }
    }

    /// One watchdog pass. Returns whether to keep watching.
    private func checkInbound(_ transferID: String) async -> Bool {
        guard inboundClaims[transferID] != nil else {
            inboundWatchdogs[transferID] = nil
            return false
        }
        guard !inboundBusy.contains(transferID),
              let last = inboundLastActivity[transferID]
        else { return true }
        let idle = ContinuousClock.now - last
        let lock = try? await dependencies.persistence.transfer(transferID: transferID)
        switch lock?.state {
        case .staging? where idle >= dependencies.inboundIdleTimeout:
            // The source never heard `ready`, so it cannot have tombstoned its copy: it has
            // restored the chat (or crashed before it could). Discarding here loses nothing.
            await importer.receiveCancel(transferID)
            await endInbound(transferID, durableLock: lock)
            return false
        case .ready? where idle >= dependencies.inboundCommitTimeout:
            guard strandedInbound.insert(transferID).inserted else { return true }
            let arrival = await importer.recoverableInboundTransfers()
                .first { $0.transferID == transferID }
            if let arrival { await dependencies.payloadDelegate?.inboundTransferStranded(arrival) }
            // Keep the session claim until the user, a late commit, or a late cancel resolves it.
            return true
        case nil, .activated?:
            await endInbound(transferID, durableLock: nil)
            return false
        default:
            return true
        }
    }

    /// Tear down every piece of in-process inbound state for a transfer and release its claim.
    private func endInbound(_ transferID: String, durableLock: SessionTransferLock?) async {
        inboundWatchdogs.removeValue(forKey: transferID)?.cancel()
        inboundLastActivity[transferID] = nil
        inboundBusy.remove(transferID)
        strandedInbound.remove(transferID)
        await releaseKnownOrDurableClaim(transferID: transferID, durableLock: durableLock)
    }

    /// Transfers a live exchange in this process owns — which recovery must leave alone. A
    /// stranded arrival is not one of them: it is waiting on the user, exactly like one found
    /// after a relaunch.
    private var liveTransferIDs: Set<String> {
        liveOutboundTransferIDs.union(Set(inboundClaims.keys).subtracting(strandedInbound))
    }

    public func recoverInterruptedTransfers() async -> [TransferRecoverableInboundTransfer] {
        guard (try? await start()) != nil else { return [] }
        guard let allLocks = try? await dependencies.persistence.allActiveTransfers() else {
            return []
        }
        // Recovery runs on every peer change (a connect, a disconnect, an address refresh), so a
        // transfer may well be mid-flight when it does. Only rows nothing in this process owns are
        // interrupted; touching a live one tore down moves that were working.
        let live = liveTransferIDs
        let locks = allLocks.filter { !live.contains($0.transferID) }
        let staleInbound = locks.filter { $0.direction == .inbound && $0.state == .staging }
        if !staleInbound.isEmpty { await importer.discardStaleInboundTransfers(excluding: live) }
        for lock in locks {
            switch (lock.direction, lock.state) {
            case (.outbound, .offering), (.outbound, .streaming), (.outbound, .awaitingReady):
                try? await dependencies.persistence.clearTransfer(transferID: lock.transferID)
                if !(await transferJournalIsActive(lock.transferID)) {
                    await releaseKnownOrDurableClaim(
                        transferID: lock.transferID, durableLock: lock)
                }
            case (.outbound, .tombstoned):
                await recoverTombstoned(lock)
            case (.inbound, .staging):
                if !(await transferJournalIsActive(lock.transferID)) {
                    await releaseKnownOrDurableClaim(
                        transferID: lock.transferID, durableLock: lock)
                }
            default:
                break
            }
        }
        if let refreshedLocks = try? await dependencies.persistence.allActiveTransfers() {
            let activeIDs = Set(refreshedLocks.map(\.transferID))
            for transferID in Array(retainedOutboundClaims.keys)
            where !activeIDs.contains(transferID) {
                if let claim = retainedOutboundClaims.removeValue(forKey: transferID) {
                    await releaseAndPublish(claim)
                }
            }
            for transferID in Array(inboundClaims.keys) where !activeIDs.contains(transferID) {
                await endInbound(transferID, durableLock: nil)
            }
        }
        return await recoverableInboundTransfers()
    }

    /// Staged arrivals waiting on the user: found after a relaunch, or stranded live by a source
    /// that went quiet. A `.ready` arrival whose source is still talking is not one of them.
    public func recoverableInboundTransfers() async -> [TransferRecoverableInboundTransfer] {
        guard (try? await start()) != nil else { return [] }
        let live = liveTransferIDs
        return await importer.recoverableInboundTransfers().filter { !live.contains($0.transferID) }
    }

    public func activateRecoveredTransfer(_ transferID: String) async throws {
        _ = try await start()
        let lock = try await dependencies.persistence.transfer(transferID: transferID)
        _ = try await importer.activateRecoveredTransfer(transferID)
        // A stranded arrival's claim is still held in this process; a relaunched one's is durable.
        await endInbound(transferID, durableLock: lock)
    }

    public func discardRecoveredTransfer(_ transferID: String) async throws {
        _ = try await start()
        let lock = try await dependencies.persistence.transfer(transferID: transferID)
        try await importer.discardRecoveredTransfer(transferID)
        await endInbound(transferID, durableLock: lock)
    }

    private func recoverTombstoned(_ lock: SessionTransferLock) async {
        guard let payloadDelegate = dependencies.payloadDelegate,
              let recovery = try? await dependencies.persistence.sourceRecoveryFacts(
                transferID: lock.transferID)
        else { return }
        let claim: HeldClaim
        if let retained = retainedOutboundClaims[lock.transferID] {
            claim = retained
        } else {
            // A relaunch reacquires in the same order it originally took them: the durable row's
            // own project identity (or the resolver, for a row written before the field existed)
            // first, then the session writer the bootstrap installed.
            let projectLease: HydrangeaProjectWriterLease?
            do {
                projectLease = try await acquireProjectWriter(
                    lock: lock, reason: "session-transfer-recovery")
            } catch {
                return
            }
            do {
                let acquired = try await dependencies.claimAuthority.acquireTransfer(
                    sessionID: lock.sessionID, transferID: lock.transferID)
                // The project lease only orders this reacquisition. The tombstone is already
                // durable, so what follows — asking the destination to confirm, then discarding the
                // source worktree — waits on a Mac that may never come back, under the session
                // claim alone.
                claim = HeldClaim(
                    project: nil, projectUUID: projectLease?.projectUUID, session: acquired.0)
                retainedOutboundClaims[lock.transferID] = claim
                await dependencies.claimProjection.publishTransferClaims(acquired.1)
                await releaseProjectWriter(projectLease)
            } catch {
                await releaseProjectWriter(projectLease)
                return
            }
        }
        guard let channel = await dependencies.transport.openChannel(to: lock.peerDeviceID)
        else { return }
        let confirmedAt = dependencies.now()
        let finalization = recovery.finalization(confirmedAt: confirmedAt)
        let confirmed = await SessionTransferCoordinator.recoverTombstoned(
            lock: lock,
            sourceWorktree: recovery.discardRequest,
            channel: channel,
            persistence: dependencies.persistence,
            repository: dependencies.repository,
            now: confirmedAt,
            beforeCleanup: { await payloadDelegate.finalizeRecoveredTransfer(finalization) })
        await dependencies.transport.closeTransferChannel(to: lock.peerDeviceID)
        if confirmed {
            retainedOutboundClaims[lock.transferID] = nil
            await releaseAndPublish(claim)
        }
    }

    private struct AdmissionExpired: Error {}

    private enum Admission<Lease: Sendable>: Sendable {
        case granted(Lease)
        case expired
    }

    static let busyMessage =
        "The other Mac is busy with this project right now. Try again in a moment."

    /// Runs one inbound lock acquisition under `inboundAdmissionTimeout`. On expiry the waiting
    /// acquisition is cancelled — the project fence and the claim authority both withdraw a
    /// cancelled waiter — and a lease granted in that same instant goes to `discard` rather than
    /// leaking a lock nobody will release.
    private func withinAdmissionDeadline<Lease: Sendable>(
        _ acquire: @escaping @Sendable () async throws -> Lease,
        discard: @escaping @Sendable (Lease) async -> Void
    ) async throws -> Lease {
        let timeout = dependencies.inboundAdmissionTimeout
        return try await withThrowingTaskGroup(of: Admission<Lease>.self) { group in
            group.addTask { .granted(try await acquire()) }
            group.addTask {
                try await Task.sleep(for: timeout)
                return .expired
            }
            guard let first = try await group.next() else { throw AdmissionExpired() }
            group.cancelAll()
            if case .granted(let lease) = first { return lease }
            while let late = try? await group.next() {
                if case .granted(let lease) = late { await discard(lease) }
            }
            throw AdmissionExpired()
        }
    }

    private func releaseDurableClaim(_ lock: SessionTransferLock) async {
        let projectLease: HydrangeaProjectWriterLease?
        do {
            projectLease = try await acquireProjectWriter(
                lock: lock, reason: "session-transfer-recovery")
        } catch {
            return
        }
        do {
            let acquired = try await dependencies.claimAuthority.acquireTransfer(
                sessionID: lock.sessionID, transferID: lock.transferID)
            await releaseAndPublish(HeldClaim(project: projectLease, session: acquired.0))
        } catch {
            // A live lease still owns this transfer; its normal completion path releases it.
            await releaseProjectWriter(projectLease)
        }
    }

    private func releaseKnownOrDurableClaim(
        transferID: String,
        durableLock: SessionTransferLock?
    ) async {
        if let claim = inboundClaims.removeValue(forKey: transferID)
            ?? retainedOutboundClaims.removeValue(forKey: transferID) {
            await releaseAndPublish(claim)
        } else if let durableLock {
            await releaseDurableClaim(durableLock)
        }
    }

    private func transferJournalIsActive(_ transferID: String) async -> Bool {
        do {
            return try await dependencies.persistence.transfer(transferID: transferID)?
                .state.isActive ?? false
        } catch {
            // A persistence read failure cannot prove that the durable writer is gone.
            return true
        }
    }

    /// Reverse order, always: the session claim goes back before the project writer, so no window
    /// exists in which a project reader could be admitted while the session is still claimed.
    private func releaseAndPublish(_ claim: HeldClaim) async {
        let snapshot = await dependencies.claimAuthority.releaseTransfer(claim.session)
        await dependencies.claimProjection.publishTransferClaims(snapshot)
        await releaseProjectWriter(claim.project)
    }

    /// Why periodic capture is closed, when it is. The transfer ids are carried out so the
    /// producer's diagnostic can name the rows that closed it rather than reporting an
    /// unattributable halt to whoever reads the log afterwards.
    package struct UnresolvedActiveTransfers: Sendable, Equatable {
        /// Canonically sorted ids of the active rows whose project this device cannot name.
        package var transferIDs: [String]
        /// True when the journal itself could not be read — a different reason for the same
        /// fail-closed answer, and one worth telling apart in the log.
        package var persistenceReadFailed: Bool

        package var closesCapture: Bool { persistenceReadFailed || !transferIDs.isEmpty }
    }

    /// True while an active transfer row exists whose project this device cannot name. Unknown is
    /// not permission to capture, so the producer closes *all* periodic capture until it resolves
    /// — a legacy row names a session whose worktree may be moving under any project.
    public func hasUnresolvedActiveTransferProjects() async -> Bool {
        await unresolvedActiveTransferProjects().closesCapture
    }

    /// The same question with its evidence attached, for the caller that logs the refusal.
    package func unresolvedActiveTransferProjects() async -> UnresolvedActiveTransfers {
        guard dependencies.projectFence != nil else {
            return UnresolvedActiveTransfers(transferIDs: [], persistenceReadFailed: false)
        }
        guard let locks = try? await dependencies.persistence.allActiveTransfers() else {
            // A persistence read failure cannot prove that no unresolved row exists.
            return UnresolvedActiveTransfers(transferIDs: [], persistenceReadFailed: true)
        }
        var unresolved: [String] = []
        for lock in locks where lock.state.isActive {
            if await resolvedProjectUUID(for: lock) == nil { unresolved.append(lock.transferID) }
        }
        return UnresolvedActiveTransfers(
            transferIDs: unresolved.sorted(), persistenceReadFailed: false)
    }

    /// A claim this process still holds answers first: that transfer resolved its project and took
    /// the project writer *before* it took the session claim, so the held lease is the answer, and
    /// neither a legacy row's empty column nor a host map that has already detached the moving
    /// session can be more current than it. Then the row's own persisted identity, and only then
    /// the host's session -> project map. Nil — a legacy row this device holds no claim on and
    /// cannot attribute — is the one answer that closes capture.
    private func resolvedProjectUUID(for lock: SessionTransferLock) async -> UUID? {
        if let held = heldProjectUUID(forTransfer: lock.transferID) { return held }
        if let persisted = lock.projectUUID { return persisted }
        return await dependencies.resolveSessionProjectUUID?(lock.sessionID)
    }

    private func heldProjectUUID(forTransfer transferID: String) -> UUID? {
        let claim = inboundClaims[transferID] ?? retainedOutboundClaims[transferID]
        return claim?.projectUUID
    }

    private static func projectUUID(of descriptor: ProjectDescriptor) -> UUID {
        UUID(uuidString: descriptor.projectID.rawValue)
            ?? HydrangeaService.derivedUUID(fromLegacyID: descriptor.projectID.rawValue)
    }

    private func acquireProjectWriter(
        sessionID: SessionID, reason: String
    ) async throws -> HydrangeaProjectWriterLease? {
        guard let fence = dependencies.projectFence else { return nil }
        guard let projectUUID = await dependencies.resolveSessionProjectUUID?(sessionID) else {
            throw SessionTransferError.unavailable(
                "This session isn't attached to a project on this Mac.")
        }
        return try await fence.acquireWriter(
            projectUUID: projectUUID, reason: reason, lane: .sessionTransfer)
    }

    private func acquireProjectWriter(
        lock: SessionTransferLock, reason: String
    ) async throws -> HydrangeaProjectWriterLease? {
        guard let fence = dependencies.projectFence else { return nil }
        guard let projectUUID = await resolvedProjectUUID(for: lock) else {
            throw SessionTransferError.unavailable(
                "This transfer isn't attached to a project on this Mac.")
        }
        return try await fence.acquireWriter(
            projectUUID: projectUUID, reason: reason, lane: .sessionTransfer)
    }

    private func releaseProjectWriter(_ lease: HydrangeaProjectWriterLease?) async {
        guard let lease, let fence = dependencies.projectFence else { return }
        await fence.releaseWriter(lease)
    }
}
