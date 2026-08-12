import Foundation
import Testing
import HydrangeaProtocol
@testable import HydrangeaNode

@Suite("HydrangeaNode DTO coding")
struct HydrangeaNodeDTOCodingTests {
    private let instant = Date(timeIntervalSince1970: 1_704_164_645)
    private let requestID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    @Test func configurationDTOsHavePinnedStableJSON() throws {
        try expectCoding(
            InboundPairingPolicy.requireApproval,
            pinned: #""requireApproval""#)
        try expectCoding(
            ListenerTransport.relay,
            pinned: #""relay""#)

        let push = PushRelayConfiguration(
            baseURL: URL(string: "https://push.example.test/v1")!,
            apnsEnvironment: "sandbox")
        try expectCoding(
            push,
            pinned: #"{"apnsEnvironment":"sandbox","baseURL":"https://push.example.test/v1"}"#)

        let transports = TransportSelection(
            enabled: [.relay, .lan],
            directPathEnabled: true,
            relayBaseURL: URL(string: "https://relay.example.test")!,
            pushRelay: push)
        try expectCoding(
            transports,
            pinned: #"{"directPathEnabled":true,"enabled":["lan","relay"],"pushRelay":{"apnsEnvironment":"sandbox","baseURL":"https://push.example.test/v1"},"relayBaseURL":"https://relay.example.test"}"#)

        try expectCoding(
            HydrangeaNode.Configuration(
                hostName: "Studio",
                selfKind: .mac,
                releaseChannel: .beta,
                transports: transports,
                inboundPairingPolicy: .requireApproval),
            pinned: #"{"hostName":"Studio","inboundPairingPolicy":"requireApproval","releaseChannel":"beta","selfKind":"mac","transports":{"directPathEnabled":true,"enabled":["lan","relay"],"pushRelay":{"apnsEnvironment":"sandbox","baseURL":"https://push.example.test/v1"},"relayBaseURL":"https://relay.example.test"}}"#)
    }

    @Test func pairingDTOsHavePinnedStableJSON() throws {
        try expectCoding(
            HydrangeaPairingWindow(
                id: requestID,
                qrString: "nucleic://pair?d=sample",
                openedAt: instant),
            pinned: #"{"id":"11111111-2222-3333-4444-555555555555","openedAt":"2024-01-02T03:04:05Z","qrString":"nucleic://pair?d=sample"}"#)

        try expectCoding(
            HydrangeaInboundPairingRequest(
                requestID: requestID,
                deviceID: "device-1",
                label: "Travel Mac",
                requestedAt: instant,
                deadline: instant.addingTimeInterval(60)),
            pinned: #"{"deadline":"2024-01-02T03:05:05Z","deviceID":"device-1","label":"Travel Mac","requestID":"11111111-2222-3333-4444-555555555555","requestedAt":"2024-01-02T03:04:05Z"}"#)

        try expectCoding(
            HydrangeaInboundPairingResponse(requestID: requestID, approved: true),
            pinned: #"{"approved":true,"requestID":"11111111-2222-3333-4444-555555555555"}"#)
        try expectCoding(
            HydrangeaInboundPairingCloseReason.serverRestarted,
            pinned: #""serverRestarted""#)

        try expectCoding(
            pairedDevice,
            pinned: #"{"addresses":{"lanHint":"studio.local:9443","relayRoomID":"room-1","tailnet":"100.64.0.1","updatedAt":"2024-01-02T03:04:05Z"},"capabilities":{"canHost":true,"canRunAgents":true},"deviceID":"device-1","kind":"mac","label":"Travel Mac","lastSeenAt":"2024-01-02T03:05:05Z","pairedAt":"2024-01-02T03:04:05Z","pushToken":"push-token","relayMembershipToken":"relay-token","relayURL":"https://relay.example.test","scope":"control","staticPublicKey":"AQID"}"#)
    }

    @Test func diagnosticDTOsHavePinnedStableJSON() throws {
        try expectCoding(HydrangeaServerState.running, pinned: #""running""#)
        try expectCoding(HydrangeaTransportState.degraded, pinned: #""degraded""#)

        let row = HydrangeaTransportHealthRow(
            transport: .relay,
            state: .degraded,
            message: "retrying",
            loginURL: URL(string: "https://login.example.test")!,
            changedAt: instant)
        try expectCoding(
            row,
            pinned: #"{"changedAt":"2024-01-02T03:04:05Z","loginURL":"https://login.example.test","message":"retrying","state":"degraded","transport":"relay"}"#)

        try expectCoding(
            HydrangeaNodeFailure.Code.transportFailed,
            pinned: #""transportFailed""#)
        let failure = HydrangeaNodeFailure(
            code: .transportFailed,
            message: "relay unavailable")
        try expectCoding(
            failure,
            pinned: #"{"code":"transportFailed","message":"relay unavailable"}"#)

        let diagnostics = HydrangeaServerDiagnostics(
            state: .running,
            enabledTransports: [.relay, .lan],
            activeTransports: [.lan],
            transportRows: [row],
            lastError: failure,
            pairedDevices: [])
        try expectCoding(
            diagnostics,
            pinned: #"{"activeTransports":["lan"],"enabledTransports":["lan","relay"],"lastError":{"code":"transportFailed","message":"relay unavailable"},"pairedDevices":[],"state":"running","transportRows":[{"changedAt":"2024-01-02T03:04:05Z","loginURL":"https://login.example.test","message":"retrying","state":"degraded","transport":"relay"}]}"#)

        try expectCoding(
            HydrangeaNode.Event.inboundPairingClosed(
                requestID: requestID,
                reason: .timedOut),
            pinned: #"{"inboundPairingClosed":{"reason":"timedOut","requestID":"11111111-2222-3333-4444-555555555555"}}"#)
    }

    @Test func hostBoundaryDTOsHavePinnedStableJSON() throws {
        let snapshot = HydrangeaHostSnapshot(
            hostInfo: HostInfo(hostID: "host-1", hostName: "Studio"),
            hostKind: .mac,
            capabilities: WireCapabilities(
                canModifyToolInput: true,
                allowAlwaysScopes: [.session]),
            modelCatalog: .empty,
            intelligenceCatalog: .empty,
            releaseChannel: .canary)
        try expectCoding(
            snapshot,
            pinned: #"{"capabilities":{"allowAlwaysScopes":["session"],"canAcknowledgeDispatch":false,"canBrokerAgentLogin":false,"canCast":false,"canCreateProjects":false,"canDelegateIntelligence":false,"canDirectConnect":false,"canFetchDiff":false,"canListPeers":false,"canMarkSessionDone":false,"canMintPairingCode":false,"canModifyToolInput":true,"canPushLiveActivity":false,"canPushToStartLiveActivity":false,"canReceiveForegroundState":false,"canReceiveSealedCredentials":false,"canReceiveSessionTransfer":false,"canResolveProcessStall":false,"canRevokeCredentials":false,"canRouteIntelligence":false,"canServeCarbon":false,"canStreamComposer":false,"canSyncRoster":false,"canSyncSettings":false,"canSyncTranscripts":false,"canTransferOnRequest":false,"canUpdateAddresses":false},"hostInfo":{"hostID":"host-1","hostName":"Studio"},"hostKind":"mac","intelligenceCatalog":{"defaultLevel":3,"levels":[],"orchestraAvailable":false,"orchestraBlurb":"","orchestraDisplayName":"Orchestra","routes":[]},"modelCatalog":{"effortDisplayNames":{},"fallbackEffort":"high","fallbackModel":"","groups":[],"orchestraRequiresControlNote":"Requires Nucleic Control","orchestraSentinel":"orchestra"},"releaseChannel":"canary"}"#)

        try expectCoding(
            HydrangeaTranscriptBatch(header: nil, revertEpoch: 4, events: []),
            pinned: #"{"events":[],"revertEpoch":4}"#)
        try expectCoding(
            HydrangeaAgentLoginEvent.result(WireAgentLoginResult(
                requestID: "login-1",
                accountLabel: "person@example.test")),
            pinned: #"{"result":{"_0":{"accountLabel":"person@example.test","requestID":"login-1"}}}"#)
        try expectCoding(
            HydrangeaHostEvent.sessionListChanged([]),
            pinned: #"{"sessionListChanged":{"_0":[]}}"#)
    }

    private var pairedDevice: HydrangeaPairedDevice {
        HydrangeaPairedDevice(
            deviceID: "device-1",
            label: "Travel Mac",
            staticPublicKey: Data([1, 2, 3]),
            scope: .control,
            pushToken: "push-token",
            pairedAt: instant,
            lastSeenAt: instant.addingTimeInterval(60),
            kind: .mac,
            capabilities: .hostAndAgents,
            addresses: PeerAddresses(
                lanHint: "studio.local:9443",
                tailnet: "100.64.0.1",
                relayRoomID: "room-1",
                updatedAt: instant),
            relayMembershipToken: "relay-token",
            relayURL: "https://relay.example.test")
    }

    private func expectCoding<Value: Codable & Equatable>(
        _ value: Value,
        pinned: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        let encoded = try #require(String(data: data, encoding: .utf8))
        #expect(encoded == pinned, sourceLocation: sourceLocation)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        #expect(
            try decoder.decode(Value.self, from: data) == value,
            sourceLocation: sourceLocation)
        #expect(
            try decoder.decode(Value.self, from: Data(pinned.utf8)) == value,
            sourceLocation: sourceLocation)
    }
}
