import Foundation
import HydrangeaProtocol
import HydrangeaTransfer

private struct HydrangeaNodeTransferClaimProjection: HydrangeaTransferClaimProjection {
    let downstream: any HydrangeaTransferClaimProjection
    let events: AsyncStream<HydrangeaNode.Event>.Continuation

    func publishTransferClaims(_ snapshot: HydrangeaTransferClaimSnapshot) async {
        await downstream.publishTransferClaims(snapshot)
        events.yield(.transferClaimsChanged(snapshot))
    }
}

/// The node facade. One actor owns each server/client generation, pairing lifetime, correlation
/// state, and the replacement snapshots emitted to observers.
public actor HydrangeaNode {
    public enum Event: Codable, Sendable, Equatable {
        case serverDiagnosticsChanged(HydrangeaServerDiagnostics)
        case pairingWindowChanged(HydrangeaPairingWindow?)
        case inboundPairingRequested(HydrangeaInboundPairingRequest)
        case inboundPairingClosed(
            requestID: UUID,
            reason: HydrangeaInboundPairingCloseReason
        )
        case pairedDevicesChanged([HydrangeaPairedDevice])
        case clientDiagnosticsChanged(HydrangeaClientDiagnostics)
        case peersChanged(HydrangeaPeerSnapshot)
        case dispatchOutcome(HydrangeaDispatchOutcome)
        case durabilityDiagnosticsChanged(HydrangeaDurabilityDiagnostics)
        case headAdvanced(HydrangeaHead)
        case lockLedgerAdvanced(HydrangeaHead)
        case transferClaimsChanged(HydrangeaTransferClaimSnapshot)
    }

    public nonisolated let diagnostics: HydrangeaDiagnostics
    public nonisolated let events: AsyncStream<Event>
    nonisolated let durabilityCompatibilityPort: HydrangeaNodeDurabilityCompatibilityPort

    var configuration: Configuration
    let delegates: Delegates
    let serverDependencies: HydrangeaNodeServerDependencies
    let clientOwnership: HydrangeaNodeClientOwnership
    let eventsContinuation: AsyncStream<Event>.Continuation
    let durabilityRuntimeBox: HydrangeaDurabilityRuntimeBox
    let durabilityAnnouncementIngress: HydrangeaDurabilityAnnouncementIngress
    let transferClaimAuthority: HydrangeaTransferClaimAuthority
    let transferEngine: HydrangeaTransferEngine

    var desiredRunning = false
    var desiredRevision: UInt64 = 0
    var nextGenerationID: UInt64 = 0
    var startingGenerationID: UInt64?
    var serverReconcileInFlight = false
    var serverTeardownInFlight = false
    var serverResetInFlight = false
    var committedServer: HydrangeaCommittedServer?
    var prefetchedIdentity: DeviceIdentity?

    var startingClientGenerationID: UInt64?
    var startingClientTask: Task<Void, Never>?
    var committedClient: HydrangeaCommittedClient?
    var outboundPairingTasks: [UUID: Task<MeshPeer, Error>] = [:]
    var peerSnapshot: HydrangeaPeerSnapshot?
    var nextPeerSequence: UInt64 = 0
    var lastGossipedRoster: MeshRosterPush?
    var chatStartedWaiters: [CorrelationIdentity: PendingCorrelation<WireChatStarted>] = [:]
    var projectCreatedWaiters: [CorrelationIdentity: PendingCorrelation<WireProjectCreated>] = [:]
    var currentReplicationGeneration: HydrangeaReplicationGeneration?

    var nextDurabilityProducerGenerationID: UInt64 = 0
    var activeDurabilityProducerGenerationID: UInt64?
    var durabilityProducerTask: Task<Void, Never>?
    var durabilityAnnouncementPumpTask: Task<Void, Never>?
    var pendingDurabilityAnnouncements:
        [HydrangeaDurabilityAnnouncementKey: HydrangeaDurabilityAnnouncement] = [:]
    /// Constructed on the first producer generation start under node durability ownership and
    /// memoized for the node's lifetime — the remote-session bindings it owns are the §17.5
    /// authorization records, and rebuilding it per generation would amnesty every in-flight
    /// remote session's origin. nil until then, which the lock routing reads as "fail closed".
    var lockAuthority: HydrangeaLockAuthority?
    var handledDurabilityAnnouncements: Set<HydrangeaDurabilityAnnouncementKey> = []

    var diagnosticState: HydrangeaServerState = .off
    var diagnosticActiveTransports: Set<ListenerTransport> = []
    var diagnosticRows: [HydrangeaTransportHealthRow] = []
    var diagnosticLastError: HydrangeaNodeFailure?
    var pairedDeviceSnapshot: [HydrangeaPairedDevice] = []
    var pairingWindowSnapshot: HydrangeaPairingWindow?
    var pairingWindowGenerationID: UInt64?
    var pendingInboundPairing: HydrangeaPendingInboundPairing?
    var durabilityDiagnosticSnapshot = HydrangeaDurabilityDiagnostics(state: .off)
    var durabilityDiagnosticLastTickAt: Date?

    public init(configuration: Configuration, delegates: Delegates) {
        self.init(
            configuration: configuration,
            delegates: delegates,
            serverDependencies: .live(
                hostObservation: delegates.hostObservation,
                hostControl: delegates.hostControl))
    }

    init(
        configuration: Configuration,
        delegates: Delegates,
        serverDependencies: HydrangeaNodeServerDependencies
    ) {
        let eventChannel = AsyncStream<Event>.makeStream()
        let durabilityRuntimeBox = HydrangeaDurabilityRuntimeBox()
        let durabilityAnnouncementIngress = HydrangeaDurabilityAnnouncementIngress()
        let transferClaimAuthority = HydrangeaTransferClaimAuthority()
        let initialDiagnostics = HydrangeaServerDiagnostics(
            state: .off,
            enabledTransports: configuration.transports.enabled,
            activeTransports: [],
            transportRows: [],
            pairedDevices: [])
        let initialClientDiagnostics = HydrangeaClientDiagnostics(
            state: .off,
            peerCount: 0)
        let initialDurabilityDiagnostics = HydrangeaDurabilityDiagnostics(state: .off)
        self.configuration = configuration
        self.delegates = delegates
        self.serverDependencies = serverDependencies
        self.clientOwnership = serverDependencies.clientOwnership
        self.diagnostics = HydrangeaDiagnostics(
            initialSnapshot: initialDiagnostics,
            initialClientSnapshot: initialClientDiagnostics,
            initialDurabilitySnapshot: initialDurabilityDiagnostics,
            durabilityRuntimeBox: durabilityRuntimeBox)
        self.events = eventChannel.stream
        self.eventsContinuation = eventChannel.continuation
        self.durabilityRuntimeBox = durabilityRuntimeBox
        self.durabilityAnnouncementIngress = durabilityAnnouncementIngress
        self.transferClaimAuthority = transferClaimAuthority
        self.transferEngine = HydrangeaTransferEngine(dependencies: .init(
            payloadDelegate: delegates.transferPayloads,
            persistence: serverDependencies.transferPersistence,
            repository: serverDependencies.transferRepository,
            transport: serverDependencies.transferTransport,
            mirrorSource: serverDependencies.transferMirrorSource,
            claimAuthority: transferClaimAuthority,
            claimProjection: HydrangeaNodeTransferClaimProjection(
                downstream: serverDependencies.transferClaimProjection,
                events: eventChannel.continuation),
            stagingRoot: serverDependencies.transferStagingRoot,
            now: serverDependencies.clock.now))
        self.durabilityCompatibilityPort = HydrangeaNodeDurabilityCompatibilityPort(
            runtimeBox: durabilityRuntimeBox)
    }

    /// Idempotent and single-flight. Failures are reported through diagnostics.
    public func start() async {
        if !desiredRunning {
            desiredRunning = true
            desiredRevision &+= 1
        }
        if durabilityIsNodeOwned {
            do {
                _ = try await transferEngine.start()
            } catch {
                await publishDurabilityDiagnostics(
                    state: .off,
                    producerGenerationID: nil,
                    replicationGenerationID: nil,
                    lastTickAt: durabilityDiagnosticLastTickAt,
                    lastError: HydrangeaNodeFailure(
                        code: .durabilityUnavailable,
                        message: "Couldn't rebuild session-transfer claims: \(error.localizedDescription)"))
                return
            }
        }
        await startDurabilityProducerIfNeeded()
        guard committedServer == nil else { return }
        await reconcileServerIfNeeded()
    }

    /// Invalidates the active generation, closes pairing fail-closed, and drains its resources.
    public func stop() async {
        desiredRunning = false
        desiredRevision &+= 1
        startingGenerationID = nil
        await stopDurabilityProducer()
        await closePairingState(reason: .serverStopped, cancelHostSecret: true)
        await tearDownCommittedServer(publishOff: true)
        if desiredRunning { await reconcileServerIfNeeded() }
    }

    /// Atomically replaces the desired transport value and reconciles to a fresh generation.
    public func restartTransports(_ selection: TransportSelection) async {
        guard configuration.transports != selection else {
            if desiredRunning, committedServer == nil { await reconcileServerIfNeeded() }
            return
        }
        configuration.transports = selection
        desiredRevision &+= 1
        startingGenerationID = nil
        await closePairingState(reason: .serverRestarted, cancelHostSecret: true)
        await tearDownCommittedServer(publishOff: false)
        if desiredRunning { await reconcileServerIfNeeded() }
    }

    public func openPairingWindow() async throws -> HydrangeaPairingWindow {
        try await openServerPairingWindow()
    }

    public func closePairingWindow(id: UUID) async {
        guard pairingWindowSnapshot?.id == id else { return }
        await closePairingState(reason: .pairingWindowClosed, cancelHostSecret: true)
        await refreshPairedDevices()
    }

    public func respondToInboundPairing(_ response: HydrangeaInboundPairingResponse) async {
        guard pendingInboundPairing?.request.requestID == response.requestID else { return }
        await resolveInboundPairing(
            approved: response.approved,
            reason: response.approved ? .approved : .declined)
    }

    public func pairedDevices() async -> [HydrangeaPairedDevice] {
        if currentCommittedServer() != nil { await refreshPairedDevices() }
        return pairedDeviceSnapshot
    }

    @discardableResult
    public func revokePairedDevice(id: String) async -> Bool {
        await revokeNodePairedDevice(id: id)
    }

    public func resetIdentityAndPairings() async {
        guard !serverResetInFlight else { return }
        desiredRevision &+= 1
        startingGenerationID = nil
        serverResetInFlight = true
        await stopDurabilityProducer()
        serverDependencies.ownerDeviceIDProvider.invalidate()
        await closePairingState(reason: .serverRestarted, cancelHostSecret: true)
        let previousStore = committedServer?.store
        await tearDownCommittedServer(publishOff: false)

        let store = previousStore ?? serverDependencies.pairedStoreFactory.makeStore(
            serverDependencies.pairedStoreURL)
        await serverDependencies.pairedStoreFactory.resetStore(
            serverDependencies.pairedStoreURL, store)
        await serverDependencies.identityLoader.reset()
        pairedDeviceSnapshot = []
        await publishServerDiagnostics(
            state: .off,
            activeTransports: [],
            rows: [],
            lastError: nil)
        eventsContinuation.yield(.pairedDevicesChanged([]))
        await serverDependencies.migrationHook.nodePairedDevicesChanged([])
        peerSnapshot = nil
        nextPeerSequence = 0
        lastGossipedRoster = nil

        serverResetInFlight = false
        if desiredRunning {
            do {
                let identity = try await serverDependencies.identityLoader.load()
                serverDependencies.ownerDeviceIDProvider.install(identity.hostID)
                prefetchedIdentity = identity
                await startDurabilityProducerIfNeeded()
            } catch {
                await publishDurabilityDiagnostics(
                    state: .off,
                    producerGenerationID: nil,
                    replicationGenerationID: nil,
                    lastTickAt: durabilityDiagnosticLastTickAt,
                    lastError: HydrangeaNodeFailure(
                        code: .durabilityUnavailable,
                        message: "Couldn't reload the Hydrangea owner identity: \(error.localizedDescription)"))
            }
            await reconcileServerIfNeeded()
        }
    }
}

public extension HydrangeaNode {
    func transferSession(_ request: TransferRequest) async throws -> TransferResult {
        guard durabilityIsNodeOwned else {
            throw SessionTransferError.unavailable(
                "The Hydrangea transfer node does not own this rollout route.")
        }
        return try await transferEngine.transfer(request)
    }

    func recoverInterruptedTransfers() async -> [TransferRecoverableInboundTransfer] {
        guard durabilityIsNodeOwned else { return [] }
        return await transferEngine.recoverInterruptedTransfers()
    }

    func recoverableInboundTransfers() async -> [TransferRecoverableInboundTransfer] {
        guard durabilityIsNodeOwned else { return [] }
        return await transferEngine.recoverableInboundTransfers()
    }

    func activateRecoveredTransfer(_ transferID: String) async throws {
        guard durabilityIsNodeOwned else {
            throw SessionTransferError.unavailable(
                "The Hydrangea transfer node does not own this rollout route.")
        }
        try await transferEngine.activateRecoveredTransfer(transferID)
    }

    func discardRecoveredTransfer(_ transferID: String) async throws {
        guard durabilityIsNodeOwned else {
            throw SessionTransferError.unavailable(
                "The Hydrangea transfer node does not own this rollout route.")
        }
        try await transferEngine.discardRecoveredTransfer(transferID)
    }
}

extension HydrangeaNode {
    func receiveTransferOffer(
        _ offer: TransferOffer, from deviceID: String
    ) async -> [HostMsg] {
        await transferEngine.receiveOffer(offer, from: deviceID)
    }

    func receiveTransferChunk(_ chunk: TransferChunk) async -> [HostMsg] {
        await transferEngine.receiveChunk(chunk)
    }

    func receiveTransferCommit(_ transferID: String) async -> [HostMsg] {
        await transferEngine.receiveCommit(transferID)
    }

    func receiveTransferCancel(_ transferID: String) async {
        await transferEngine.receiveCancel(transferID)
    }
}
