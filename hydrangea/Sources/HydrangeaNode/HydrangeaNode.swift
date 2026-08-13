import Foundation
import HydrangeaProtocol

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
    }

    public nonisolated let diagnostics: HydrangeaDiagnostics
    public nonisolated let events: AsyncStream<Event>

    var configuration: Configuration
    let delegates: Delegates
    let serverDependencies: HydrangeaNodeServerDependencies
    let clientOwnership: HydrangeaNodeClientOwnership
    let eventsContinuation: AsyncStream<Event>.Continuation

    var desiredRunning = false
    var desiredRevision: UInt64 = 0
    var nextGenerationID: UInt64 = 0
    var startingGenerationID: UInt64?
    var serverReconcileInFlight = false
    var serverTeardownInFlight = false
    var serverResetInFlight = false
    var committedServer: HydrangeaCommittedServer?

    var startingClientGenerationID: UInt64?
    var startingClientTask: Task<Void, Never>?
    var committedClient: HydrangeaCommittedClient?
    var outboundPairingTasks: [UUID: Task<MeshPeer, Error>] = [:]
    var peerSnapshot: HydrangeaPeerSnapshot?
    var nextPeerSequence: UInt64 = 0
    var lastGossipedRoster: MeshRosterPush?
    var chatStartedWaiters: [CorrelationIdentity: PendingCorrelation<WireChatStarted>] = [:]
    var projectCreatedWaiters: [CorrelationIdentity: PendingCorrelation<WireProjectCreated>] = [:]

    var diagnosticState: HydrangeaServerState = .off
    var diagnosticActiveTransports: Set<ListenerTransport> = []
    var diagnosticRows: [HydrangeaTransportHealthRow] = []
    var diagnosticLastError: HydrangeaNodeFailure?
    var pairedDeviceSnapshot: [HydrangeaPairedDevice] = []
    var pairingWindowSnapshot: HydrangeaPairingWindow?
    var pairingWindowGenerationID: UInt64?
    var pendingInboundPairing: HydrangeaPendingInboundPairing?

    public init(configuration: Configuration, delegates: Delegates) {
        self.init(
            configuration: configuration,
            delegates: delegates,
            serverDependencies: .live(hostDelegate: delegates.host))
    }

    init(
        configuration: Configuration,
        delegates: Delegates,
        serverDependencies: HydrangeaNodeServerDependencies
    ) {
        let eventChannel = AsyncStream<Event>.makeStream()
        let initialDiagnostics = HydrangeaServerDiagnostics(
            state: .off,
            enabledTransports: configuration.transports.enabled,
            activeTransports: [],
            transportRows: [],
            pairedDevices: [])
        let initialClientDiagnostics = HydrangeaClientDiagnostics(
            state: .off,
            peerCount: 0)
        self.configuration = configuration
        self.delegates = delegates
        self.serverDependencies = serverDependencies
        self.clientOwnership = serverDependencies.clientOwnership
        self.diagnostics = HydrangeaDiagnostics(
            initialSnapshot: initialDiagnostics,
            initialClientSnapshot: initialClientDiagnostics)
        self.events = eventChannel.stream
        self.eventsContinuation = eventChannel.continuation
    }

    /// Idempotent and single-flight. Failures are reported through diagnostics.
    public func start() async {
        if !desiredRunning {
            desiredRunning = true
            desiredRevision &+= 1
        }
        guard committedServer == nil else { return }
        await reconcileServerIfNeeded()
    }

    /// Invalidates the active generation, closes pairing fail-closed, and drains its resources.
    public func stop() async {
        desiredRunning = false
        desiredRevision &+= 1
        startingGenerationID = nil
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
        if desiredRunning { await reconcileServerIfNeeded() }
    }
}
