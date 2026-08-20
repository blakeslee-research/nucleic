import Foundation
import HydrangeaProtocol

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
        package let stagingRoot: URL
        package let now: @Sendable () -> Date
        package let makeTransferID: @Sendable () -> String

        package init(
            payloadDelegate: (any HydrangeaTransferPayloadDelegate)?,
            persistence: any HydrangeaTransferPersistence,
            repository: any HydrangeaTransferRepository,
            transport: any HydrangeaTransferTransport,
            mirrorSource: any HydrangeaTransferMirrorSource,
            claimAuthority: HydrangeaTransferClaimAuthority,
            claimProjection: any HydrangeaTransferClaimProjection,
            stagingRoot: URL,
            now: @escaping @Sendable () -> Date = Date.init,
            makeTransferID: @escaping @Sendable () -> String = { UUID().uuidString }
        ) {
            self.payloadDelegate = payloadDelegate
            self.persistence = persistence
            self.repository = repository
            self.transport = transport
            self.mirrorSource = mirrorSource
            self.claimAuthority = claimAuthority
            self.claimProjection = claimProjection
            self.stagingRoot = stagingRoot
            self.now = now
            self.makeTransferID = makeTransferID
        }
    }

    private let dependencies: Dependencies
    private let importer: SessionTransferImporter
    private var started = false
    private var inboundClaims: [String: HydrangeaTransferClaimLease] = [:]
    private var retainedOutboundClaims: [String: HydrangeaTransferClaimLease] = [:]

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

    @discardableResult
    public func transfer(_ request: TransferRequest) async throws -> TransferResult {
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
        let claim: HydrangeaTransferClaimLease
        do {
            let acquired = try await dependencies.claimAuthority.acquireTransfer(
                sessionID: request.sessionID, transferID: transferID)
            claim = acquired.0
            await dependencies.claimProjection.publishTransferClaims(acquired.1)
        } catch {
            await dependencies.transport.closeTransferChannel(to: request.destinationDeviceID)
            throw error
        }

        let coordinator = SessionTransferCoordinator(
            request: request,
            transferID: transferID,
            payloadDelegate: dependencies.payloadDelegate,
            channel: channel,
            persistence: dependencies.persistence,
            repository: dependencies.repository)
        do {
            let result = try await coordinator.run(now: dependencies.now())
            await dependencies.transport.closeTransferChannel(to: request.destinationDeviceID)
            await releaseAndPublish(claim)
            return result
        } catch SessionTransferError.committedButUnconfirmed {
            // The durable tombstone and writer survive both the task and a process relaunch.
            retainedOutboundClaims[transferID] = claim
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

    public func receiveOffer(_ offer: TransferOffer, from deviceID: String) async -> [HostMsg] {
        guard (try? await start()) != nil else {
            return [.transferReject(TransferReject(
                transferID: offer.transferID, reason: .transferUnavailable))]
        }
        guard dependencies.payloadDelegate != nil else {
            return [.transferReject(TransferReject(
                transferID: offer.transferID, reason: .transferUnavailable))]
        }
        var acquiredHere: HydrangeaTransferClaimLease?
        if inboundClaims[offer.transferID] == nil {
            do {
                let acquired = try await dependencies.claimAuthority.acquireTransfer(
                    sessionID: offer.record.sessionID, transferID: offer.transferID)
                acquiredHere = acquired.0
                await dependencies.claimProjection.publishTransferClaims(acquired.1)
            } catch {
                return [.transferReject(TransferReject(
                    transferID: offer.transferID, reason: .alreadyTransferring))]
            }
        }
        let replies = await importer.receiveOffer(offer, from: deviceID)
        if replies.contains(where: { if case .transferAccept = $0 { true } else { false } }) {
            if let acquiredHere { inboundClaims[offer.transferID] = acquiredHere }
        } else if let acquiredHere {
            if await transferJournalIsActive(offer.transferID) {
                inboundClaims[offer.transferID] = acquiredHere
            } else {
                await releaseAndPublish(acquiredHere)
            }
        }
        return replies
    }

    public func receiveChunk(_ chunk: TransferChunk) async -> [HostMsg] {
        guard (try? await start()) != nil else { return [] }
        return await importer.receiveChunk(chunk)
    }

    public func receiveCommit(_ transferID: String) async -> [HostMsg] {
        guard (try? await start()) != nil else { return [] }
        let durableLock = try? await dependencies.persistence.transfer(transferID: transferID)
        let replies = await importer.receiveCommit(transferID)
        if replies.contains(where: { if case .transferCommitted = $0 { true } else { false } }) {
            if let claim = inboundClaims.removeValue(forKey: transferID) {
                await releaseAndPublish(claim)
            } else if let durableLock {
                await releaseDurableClaim(durableLock)
            }
        }
        return replies
    }

    public func receiveCancel(_ transferID: String) async {
        guard (try? await start()) != nil else { return }
        let durableLock = try? await dependencies.persistence.transfer(transferID: transferID)
        await importer.receiveCancel(transferID)
        if !(await transferJournalIsActive(transferID)) {
            await releaseKnownOrDurableClaim(transferID: transferID, durableLock: durableLock)
        }
    }

    public func recoverInterruptedTransfers() async -> [TransferRecoverableInboundTransfer] {
        guard (try? await start()) != nil else { return [] }
        guard let locks = try? await dependencies.persistence.allActiveTransfers() else { return [] }
        let staleInbound = locks.filter { $0.direction == .inbound && $0.state == .staging }
        if !staleInbound.isEmpty { await importer.discardStaleInboundTransfers() }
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
                if let claim = inboundClaims.removeValue(forKey: transferID) {
                    await releaseAndPublish(claim)
                }
            }
        }
        return await importer.recoverableInboundTransfers()
    }

    public func recoverableInboundTransfers() async -> [TransferRecoverableInboundTransfer] {
        guard (try? await start()) != nil else { return [] }
        return await importer.recoverableInboundTransfers()
    }

    public func activateRecoveredTransfer(_ transferID: String) async throws {
        _ = try await start()
        let lock = try await dependencies.persistence.transfer(transferID: transferID)
        _ = try await importer.activateRecoveredTransfer(transferID)
        if let lock { await releaseDurableClaim(lock) }
    }

    public func discardRecoveredTransfer(_ transferID: String) async throws {
        _ = try await start()
        let lock = try await dependencies.persistence.transfer(transferID: transferID)
        try await importer.discardRecoveredTransfer(transferID)
        if let lock { await releaseDurableClaim(lock) }
    }

    private func recoverTombstoned(_ lock: SessionTransferLock) async {
        guard let payloadDelegate = dependencies.payloadDelegate,
              let recovery = try? await dependencies.persistence.sourceRecoveryFacts(
                transferID: lock.transferID)
        else { return }
        let claim: HydrangeaTransferClaimLease
        if let retained = retainedOutboundClaims[lock.transferID] {
            claim = retained
        } else {
            do {
                let acquired = try await dependencies.claimAuthority.acquireTransfer(
                    sessionID: lock.sessionID, transferID: lock.transferID)
                claim = acquired.0
                retainedOutboundClaims[lock.transferID] = claim
                await dependencies.claimProjection.publishTransferClaims(acquired.1)
            } catch {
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

    private func releaseDurableClaim(_ lock: SessionTransferLock) async {
        do {
            let acquired = try await dependencies.claimAuthority.acquireTransfer(
                sessionID: lock.sessionID, transferID: lock.transferID)
            await releaseAndPublish(acquired.0)
        } catch {
            // A live lease still owns this transfer; its normal completion path releases it.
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

    private func releaseAndPublish(_ claim: HydrangeaTransferClaimLease) async {
        let snapshot = await dependencies.claimAuthority.releaseTransfer(claim)
        await dependencies.claimProjection.publishTransferClaims(snapshot)
    }
}
