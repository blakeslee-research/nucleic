import Foundation
import NucleicProtocol

@MainActor
extension AppStore {
    // Task-local test seam: fixtures inject an immutable launch snapshot without mutating the
    // process environment or shared defaults observed by concurrently constructed AppStores.
    @TaskLocal static var hydrangeaNodeRolloutOverride: HydrangeaNodeRollout?

    // Test seam: lifecycle matrix tests replace real node factories while production stays live.
    static var hydrangeaNodeServerDependenciesOverride:
        ((AppStore, HydrangeaNodeServerDependencies) -> HydrangeaNodeServerDependencies)?

    // Test seam: the legacy matrix avoids reading or writing the process Keychain.
    static var hydrangeaLegacyIdentityLoaderOverride: (() -> DeviceIdentity)?

    func resolvedHydrangeaTransportSelection() -> TransportSelection {
        var enabled = SyncTransportSetting.resolveEnabled()
        if UserDefaults.standard.bool(forKey: SyncedSettings.resolveApprovalsViaCloudKey) {
            enabled.insert(.relay)
        }
        let pushRelay = PushRelayConfig.resolve()
        return TransportSelection(
            enabled: Set(enabled.compactMap(\.hydrangeaListenerTransport)),
            directPathEnabled: DirectPathSetting.enabled(),
            relayBaseURL: RelayAccess.resolveBaseURL(),
            pushRelay: pushRelay.map {
                PushRelayConfiguration(baseURL: $0.baseURL, apnsEnvironment: $0.apnsEnv)
            })
    }

    func hydrangeaNodeForStart(
        additionalListeners: [any SyncListener]
    ) -> HydrangeaNode {
        if let hydrangeaNode { return hydrangeaNode }
        if syncHostName == "Mac" { syncHostName = Host.current().localizedName ?? "Mac" }

        let configuration = HydrangeaNode.Configuration(
            hostName: syncHostName,
            selfKind: meshSelfKind,
            releaseChannel: releaseChannel,
            transports: resolvedHydrangeaTransportSelection(),
            inboundPairingPolicy: meshAutoApprovePairing ? .autoApprove : .requireApproval)
        let delegates = HydrangeaNode.Delegates(host: self)
        let liveDependencies = HydrangeaNodeServerDependencies(
            identityLoader: .live,
            pairedStoreFactory: .live,
            pairedStoreURL: hydrangeaNodePairedStoreURL,
            listenerFactory: .live,
            tailnetFactory: .live,
            relayFactory: .live,
            hostFactory: .live,
            clock: .continuous,
            compatibilityBridge: self,
            migrationHook: self,
            supplementalListeners: additionalListeners)
        let dependencies = Self.hydrangeaNodeServerDependenciesOverride?(
            self, liveDependencies) ?? liveDependencies
        let node = HydrangeaNode(
            configuration: configuration,
            delegates: delegates,
            serverDependencies: dependencies)
        hydrangeaNode = node
        hydrangeaNodeEventsTask = Task { [weak self, events = node.events] in
            for await event in events {
                guard let self, !Task.isCancelled else { return }
                switch event {
                case .inboundPairingRequested, .inboundPairingClosed:
                    // These arrive through HydrangeaHostDelegate too. The delegate is the single
                    // UI/broadcast publisher so one request cannot be presented twice.
                    continue
                default:
                    await self.foldHydrangeaNode(event: event)
                }
            }
        }
        return node
    }

    /// Fold the node's event/snapshot/lease vocabulary into the existing AppStore observables so
    /// RemoteAccessView and both headless hosts remain unaware of the selected owner.
    func foldHydrangeaNode(
        event: HydrangeaNode.Event? = nil,
        snapshot explicitSnapshot: HydrangeaServerDiagnostics? = nil,
        lease: HydrangeaNodeServerLease? = nil
    ) async {
        if let lease {
            syncHostID = lease.identity.hostID
            syncHost = lease.host
            syncPairedStore = lease.store
            syncStopRequested = false
        }

        var snapshot = explicitSnapshot
        if let event {
            switch event {
            case .serverDiagnosticsChanged(let diagnostics):
                snapshot = diagnostics
            case .pairingWindowChanged(let window):
                hydrangeaNodePairingWindowID = window?.id
                pairingQR = window?.qrString
            case .inboundPairingRequested(let request):
                hydrangeaInboundPairingRequestID = request.requestID
                pendingMacPairRequest = MacPairRequest(
                    deviceID: request.deviceID, label: request.label)
                broadcast(.macPairRequested(WireMacPairRequest(
                    deviceID: request.deviceID, label: request.label)))
            case .inboundPairingClosed(let requestID, let reason):
                guard hydrangeaInboundPairingRequestID == requestID else { break }
                if let pendingMacPairRequest {
                    broadcast(.macPairResolved(
                        deviceID: pendingMacPairRequest.deviceID,
                        approved: reason == .approved))
                }
                hydrangeaInboundPairingRequestID = nil
                pendingMacPairRequest = nil
            case .pairedDevicesChanged(let devices):
                pairedDevices = devices.map(PairedDevice.init)
            }
        }

        if let snapshot {
            let wasRunning = syncRunning
            syncRunning = snapshot.state == .running
            syncStartInFlight = snapshot.state == .starting
            syncActiveTransports = Set(snapshot.activeTransports.map(\.syncTransportHint))
            syncTransportHealth = Dictionary(uniqueKeysWithValues: snapshot.transportRows.compactMap {
                guard $0.state != .active, let message = $0.message else { return nil }
                return ($0.transport.syncTransportHint, message)
            })

            if let tailnet = snapshot.transportRows.first(where: { $0.transport == .tailnet }) {
                switch tailnet.state {
                case .starting:
                    tailnetStatus = tailnet.message ?? "Starting…"
                case .active:
                    tailnetStatus = tailnet.message ?? "Connected"
                case .degraded:
                    tailnetStatus = tailnet.message ?? "Degraded"
                case .unavailable:
                    tailnetStatus = tailnet.message ?? "Off"
                }
                tailnetLoginURL = tailnet.loginURL
            } else {
                tailnetStatus = nil
                tailnetLoginURL = nil
            }

            hydrangeaNodePairingWindowID = snapshot.pairingWindow?.id
            pairingQR = snapshot.pairingWindow?.qrString
            pairedDevices = snapshot.pairedDevices.map(PairedDevice.init)
            if let failure = snapshot.lastError { lastError = failure.message }

            if snapshot.state != .running, lease == nil, syncStopRequested {
                syncHost = nil
                syncPairedStore = nil
            }
            if !wasRunning, snapshot.state == .running {
                meshDiag(.peer, "mesh service started",
                    detail: syncActiveTransports.map(\.label).sorted().joined(separator: ", "))
            } else if wasRunning, snapshot.state == .off {
                meshDiag(.peer, "mesh service stopped")
            }
        }

        if lease != nil || event?.containsPairedDevices == true {
            let previousInbound = inboundConnectedDeviceIDs
            if let syncHost {
                inboundConnectedDeviceIDs = await syncHost.connectedDeviceIDs()
                recordInboundDeviceChanges(from: previousInbound, to: inboundConnectedDeviceIDs)
            }
        }
    }
}

extension AppStore: HydrangeaNode2aMigrationHook {
    func nodeServerDidCommit(_ lease: HydrangeaNodeServerLease) async {
        let snapshot = await hydrangeaNode?.diagnostics.serverSnapshot()
        await foldHydrangeaNode(snapshot: snapshot, lease: lease)
        await startPeerClient(identity: lease.identity, store: lease.store, host: lease.host)
    }

    func nodeServerWillStop(generationID: UInt64) async {
        await stopHydrangeaNodeClientSlice()
    }

    func nodePairedDevicesChanged(_ devices: [HydrangeaPairedDevice]) async {
        await foldHydrangeaNode(event: .pairedDevicesChanged(devices))
    }
}

extension AppStore: HydrangeaHostDelegate {
    public func inboundPairingConfirmationRequested(
        _ request: HydrangeaInboundPairingRequest
    ) async {
        await foldHydrangeaNode(event: .inboundPairingRequested(request))
    }

    public func inboundPairingConfirmationClosed(
        requestID: UUID,
        reason: HydrangeaInboundPairingCloseReason
    ) async {
        await foldHydrangeaNode(event: .inboundPairingClosed(
            requestID: requestID, reason: reason))
    }

    public func hostSnapshot() async -> HydrangeaHostSnapshot {
        HydrangeaHostSnapshot(
            hostInfo: hostInfo,
            hostKind: hostKind,
            capabilities: capabilities,
            modelCatalog: modelCatalog,
            intelligenceCatalog: intelligenceCatalog,
            releaseChannel: releaseChannel)
    }

    public func sessionSnapshot(_ id: SessionID, sinceSeq: UInt64?) async -> SessionSnapshot? {
        await snapshot(id, sinceSeq: sinceSeq)
    }

    public func transcriptBatch(
        _ id: SessionID,
        afterSeq: UInt64
    ) async -> HydrangeaTranscriptBatch? {
        guard let batch = await transcriptEvents(id, afterSeq: afterSeq) else { return nil }
        return HydrangeaTranscriptBatch(
            header: batch.header, revertEpoch: batch.revertEpoch, events: batch.events)
    }

    public func beginAgentLogin(
        _ request: WireAgentLoginBegin,
        from deviceID: String
    ) async -> AsyncStream<HydrangeaAgentLoginEvent> {
        AsyncStream { continuation in
            Task { [weak self] in
                await self?.beginAgentLogin(request, from: deviceID) { message in
                    switch message {
                    case .agentLoginChallenge(let challenge):
                        continuation.yield(.challenge(challenge))
                    case .agentLoginResult(let result):
                        continuation.yield(.result(result))
                        continuation.finish()
                    default:
                        break
                    }
                }
            }
            continuation.onTermination = { [weak self] _ in
                Task { await self?.cancelAgentLogin(requestID: request.requestID) }
            }
        }
    }

    public func hostEvents() async -> AsyncStream<HydrangeaHostEvent> {
        let upstream: AsyncStream<HostBroadcast> = await (self as any SyncHostBridge).broadcasts()
        return AsyncStream { continuation in
            let task = Task {
                for await event in upstream {
                    if let projected = event.hydrangeaHostEvent {
                        continuation.yield(projected)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private extension SyncTransportHint {
    var hydrangeaListenerTransport: ListenerTransport? {
        switch self {
        case .lan: .lan
        case .tailnet: .tailnet
        case .relay: .relay
        case .direct: nil
        }
    }
}

private extension ListenerTransport {
    var syncTransportHint: SyncTransportHint {
        switch self {
        case .lan: .lan
        case .tailnet: .tailnet
        case .relay: .relay
        }
    }
}

private extension PairedDevice {
    init(_ device: HydrangeaPairedDevice) {
        self.init(
            deviceID: device.deviceID,
            label: device.label,
            staticPublicKey: device.staticPublicKey,
            scope: device.scope,
            pushToken: device.pushToken,
            pairedAt: device.pairedAt,
            lastSeenAt: device.lastSeenAt,
            kind: device.kind,
            capabilities: device.capabilities,
            addresses: device.addresses,
            relayMembershipToken: device.relayMembershipToken,
            relayURL: device.relayURL)
    }
}

private extension HydrangeaNode.Event {
    var containsPairedDevices: Bool {
        if case .pairedDevicesChanged = self { return true }
        return false
    }
}

private extension HostBroadcast {
    var hydrangeaHostEvent: HydrangeaHostEvent? {
        switch self {
        case .events(let sessionID, let events): .events(sessionID: sessionID, events: events)
        case .approvalRequested(let request): .approvalRequested(request)
        case .approvalResolved(let resolution): .approvalResolved(resolution)
        case .sessionUpdated(let summary): .sessionUpdated(summary)
        case .sessionList(let summaries): .sessionListChanged(summaries)
        case .dashboard(let snapshot): .dashboardChanged(snapshot)
        case .toolSummaries(let sessionID, let summaries):
            .toolSummariesChanged(sessionID: sessionID, summaries: summaries)
        case .transcriptReverted(let sessionID, let throughSeq, let revertEpoch):
            .transcriptReverted(
                sessionID: sessionID, throughSeq: throughSeq, revertEpoch: revertEpoch)
        case .intelligenceCatalog(let catalog): .intelligenceCatalogChanged(catalog)
        default: nil
        }
    }
}
