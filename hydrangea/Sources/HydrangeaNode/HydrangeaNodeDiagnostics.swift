import Foundation

public enum HydrangeaServerState: String, Codable, Sendable, Equatable, CaseIterable {
    case off
    case starting
    case running
}

public enum HydrangeaClientState: String, Codable, Sendable {
    case off
    case starting
    case running
}

public enum HydrangeaTransportState: String, Codable, Sendable, Equatable, CaseIterable {
    case starting
    case active
    case degraded
    case unavailable
}

public struct HydrangeaTransportHealthRow: Codable, Sendable, Equatable {
    public let transport: ListenerTransport
    public let state: HydrangeaTransportState
    public let message: String?
    public let loginURL: URL?
    public let changedAt: Date

    public init(
        transport: ListenerTransport,
        state: HydrangeaTransportState,
        message: String? = nil,
        loginURL: URL? = nil,
        changedAt: Date
    ) {
        self.transport = transport
        self.state = state
        self.message = message
        self.loginURL = loginURL
        self.changedAt = changedAt
    }
}

/// A stable, serializable node-level failure. Per-listener failures remain on their health rows;
/// this value describes only why the server generation as a whole could not run.
public struct HydrangeaNodeFailure: Error, Codable, Sendable, Equatable {
    public enum Code: String, Codable, Sendable, Equatable, CaseIterable {
        case noViableListener
        case identityUnavailable
        case hostStartFailed
        case transportFailed
    }

    public let code: Code
    public let message: String

    public init(code: Code, message: String) {
        self.code = code
        self.message = message
    }
}

public struct HydrangeaClientDiagnostics: Codable, Sendable, Equatable {
    public let state: HydrangeaClientState
    public let generationID: UInt64?
    public let peerCount: Int
    public let lastError: HydrangeaNodeFailure?

    public init(
        state: HydrangeaClientState,
        generationID: UInt64? = nil,
        peerCount: Int,
        lastError: HydrangeaNodeFailure? = nil
    ) {
        self.state = state
        self.generationID = generationID
        self.peerCount = peerCount
        self.lastError = lastError
    }
}

public struct HydrangeaServerDiagnostics: Codable, Sendable, Equatable {
    public let state: HydrangeaServerState
    public let enabledTransports: Set<ListenerTransport>
    public let activeTransports: Set<ListenerTransport>
    public let transportRows: [HydrangeaTransportHealthRow]
    public let lastError: HydrangeaNodeFailure?
    public let pairedDevices: [HydrangeaPairedDevice]
    public let pairingWindow: HydrangeaPairingWindow?

    public init(
        state: HydrangeaServerState,
        enabledTransports: Set<ListenerTransport>,
        activeTransports: Set<ListenerTransport>,
        transportRows: [HydrangeaTransportHealthRow],
        lastError: HydrangeaNodeFailure? = nil,
        pairedDevices: [HydrangeaPairedDevice],
        pairingWindow: HydrangeaPairingWindow? = nil
    ) {
        self.state = state
        self.enabledTransports = enabledTransports
        self.activeTransports = activeTransports
        self.transportRows = transportRows
        self.lastError = lastError
        self.pairedDevices = pairedDevices
        self.pairingWindow = pairingWindow
    }

    private enum CodingKeys: String, CodingKey {
        case state, enabledTransports, activeTransports, transportRows
        case lastError, pairedDevices, pairingWindow
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.state = try container.decode(HydrangeaServerState.self, forKey: .state)
        self.enabledTransports = Set(try container.decode(
            [ListenerTransport].self, forKey: .enabledTransports))
        self.activeTransports = Set(try container.decode(
            [ListenerTransport].self, forKey: .activeTransports))
        self.transportRows = try container.decode(
            [HydrangeaTransportHealthRow].self, forKey: .transportRows)
        self.lastError = try container.decodeIfPresent(
            HydrangeaNodeFailure.self, forKey: .lastError)
        self.pairedDevices = try container.decode(
            [HydrangeaPairedDevice].self, forKey: .pairedDevices)
        self.pairingWindow = try container.decodeIfPresent(
            HydrangeaPairingWindow.self, forKey: .pairingWindow)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(state, forKey: .state)
        try container.encode(
            ListenerTransport.allCases.filter(enabledTransports.contains),
            forKey: .enabledTransports)
        try container.encode(
            ListenerTransport.allCases.filter(activeTransports.contains),
            forKey: .activeTransports)
        try container.encode(transportRows, forKey: .transportRows)
        try container.encodeIfPresent(lastError, forKey: .lastError)
        try container.encode(pairedDevices, forKey: .pairedDevices)
        try container.encodeIfPresent(pairingWindow, forKey: .pairingWindow)
    }
}

/// Actor-backed read-only diagnostics facade for independently observable server and client
/// lifecycles. Later checkpoints add replication and store snapshots without changing these APIs.
public actor HydrangeaDiagnostics {
    private var server: HydrangeaServerDiagnostics
    private var client: HydrangeaClientDiagnostics

    init(
        initialSnapshot: HydrangeaServerDiagnostics,
        initialClientSnapshot: HydrangeaClientDiagnostics
    ) {
        self.server = initialSnapshot
        self.client = initialClientSnapshot
    }

    public func serverSnapshot() -> HydrangeaServerDiagnostics {
        server
    }

    public func clientSnapshot() -> HydrangeaClientDiagnostics {
        client
    }

    func replaceServerSnapshot(_ snapshot: HydrangeaServerDiagnostics) {
        server = snapshot
    }

    func replaceClientSnapshot(_ snapshot: HydrangeaClientDiagnostics) {
        client = snapshot
    }
}

extension HydrangeaNode {
    func publishStartingDiagnostics(for enabled: Set<ListenerTransport>) async {
        let now = serverDependencies.clock.now()
        let rows = ListenerTransport.allCases.compactMap { transport in
            enabled.contains(transport)
                ? HydrangeaTransportHealthRow(
                    transport: transport,
                    state: .starting,
                    changedAt: now)
                : nil
        }
        await publishServerDiagnostics(
            state: .starting,
            activeTransports: [],
            rows: rows,
            lastError: nil)
    }

    func publishServerDiagnostics(
        state: HydrangeaServerState,
        activeTransports: Set<ListenerTransport>,
        rows: [HydrangeaTransportHealthRow],
        lastError: HydrangeaNodeFailure?
    ) async {
        diagnosticState = state
        diagnosticActiveTransports = activeTransports
        diagnosticRows = rows
        diagnosticLastError = lastError
        await publishCurrentServerDiagnostics()
    }

    func publishCurrentServerDiagnostics() async {
        let snapshot = HydrangeaServerDiagnostics(
            state: diagnosticState,
            enabledTransports: configuration.transports.enabled,
            activeTransports: diagnosticActiveTransports,
            transportRows: diagnosticRows,
            lastError: diagnosticLastError,
            pairedDevices: pairedDeviceSnapshot,
            pairingWindow: pairingWindowSnapshot)
        await diagnostics.replaceServerSnapshot(snapshot)
        eventsContinuation.yield(.serverDiagnosticsChanged(snapshot))
    }

    func transportStatusChanged(
        generationID: UInt64,
        revision: UInt64,
        transport: ListenerTransport,
        state: HydrangeaTransportState,
        message: String?,
        loginURL: URL?
    ) async {
        let isCommitted = currentCommittedServer(
            expectedGenerationID: generationID) != nil
        let isStarting = startingGenerationID == generationID
            && desiredRevision == revision
            && desiredRunning
        guard isCommitted || isStarting else { return }

        let row = HydrangeaTransportHealthRow(
            transport: transport,
            state: state,
            message: message,
            loginURL: loginURL,
            changedAt: serverDependencies.clock.now())
        if let index = diagnosticRows.firstIndex(where: { $0.transport == transport }) {
            diagnosticRows[index] = row
        } else {
            diagnosticRows.append(row)
            diagnosticRows.sort {
                ListenerTransport.allCases.firstIndex(of: $0.transport)!
                    < ListenerTransport.allCases.firstIndex(of: $1.transport)!
            }
        }
        if state == .active {
            diagnosticActiveTransports.insert(transport)
        } else {
            diagnosticActiveTransports.remove(transport)
        }
        await publishCurrentServerDiagnostics()
    }
}
