import Foundation
import HydrangeaCore
import HydrangeaContinuity
import HydrangeaProtocol

public extension HydrangeaNode {
    func sessionAttributions() async throws -> [HydrangeaLegacySessionAttribution] {
        try await persistenceCoordinator.sessionAttributions()
    }

    func sessionAttribution(
        sessionID: SessionID
    ) async throws -> HydrangeaLegacySessionAttribution? {
        try await persistenceCoordinator.sessionAttribution(sessionID: sessionID.rawValue)
    }

    func setSessionAttribution(
        sessionID: SessionID, originDeviceID: String?
    ) async throws {
        try await persistenceCoordinator.setSessionAttribution(
            sessionID: sessionID.rawValue, originDeviceID: originDeviceID)
    }

    func removeSessionAttribution(sessionID: SessionID) async throws {
        try await persistenceCoordinator.removeSessionAttribution(
            sessionID: sessionID.rawValue)
    }

    func sessionMirrors() async throws -> [HydrangeaSessionMirror] {
        try await persistenceCoordinator.sessionMirrors()
    }

    func replaceSessionMirrors(_ mirrors: [HydrangeaSessionMirror]) async throws {
        try await persistenceCoordinator.replaceSessionMirrors(mirrors)
    }

    func upsertSessionMirror(_ mirror: HydrangeaSessionMirror) async throws {
        try await persistenceCoordinator.upsertSessionMirror(mirror)
    }

    func persistedCredentialTombstones() async throws -> [CredentialTombstone] {
        try await persistenceCoordinator.credentialTombstones()
    }

    @discardableResult
    func recordCredentialTombstones(
        _ tombstones: [CredentialTombstone]
    ) async throws -> [CredentialTombstone] {
        try await persistenceCoordinator.recordCredentialTombstones(tombstones)
    }

    func settings() async throws -> HydrangeaSettingsSnapshot {
        try await persistenceCoordinator.settingsSnapshot()
    }

    @discardableResult
    func applySettings(
        _ patch: HydrangeaSettingsPatch
    ) async throws -> HydrangeaSettingsSnapshot {
        let snapshot = try await persistenceCoordinator.applySettings(patch)
        eventsContinuation.yield(.settingsChanged(snapshot))
        return snapshot
    }
}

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
        case durabilityUnavailable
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

public enum HydrangeaDurabilityState: String, Codable, Sendable, Equatable {
    case off
    case running
}

public struct HydrangeaDurabilityDiagnostics: Codable, Sendable, Equatable {
    public let state: HydrangeaDurabilityState
    public let producerGenerationID: UInt64?
    public let replicationGenerationID: UInt64?
    public let lastTickAt: Date?
    public let lastError: HydrangeaNodeFailure?

    public init(
        state: HydrangeaDurabilityState,
        producerGenerationID: UInt64? = nil,
        replicationGenerationID: UInt64? = nil,
        lastTickAt: Date? = nil,
        lastError: HydrangeaNodeFailure? = nil
    ) {
        self.state = state
        self.producerGenerationID = producerGenerationID
        self.replicationGenerationID = replicationGenerationID
        self.lastTickAt = lastTickAt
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

/// Optional host enrichment for session rows whose complete viewer facts do not live in the node.
public protocol HydrangeaSessionDiagnosticsProviding: Sendable {
    func hydrangeaSessionDiagnosticsSnapshot() async -> [HydrangeaSessionDiagnostic]
}

/// Actor-backed read-only diagnostics facade for independently observable server, client, and
/// durability lifecycles plus operation-shaped store reads.
public actor HydrangeaDiagnostics {
    private var server: HydrangeaServerDiagnostics
    private var client: HydrangeaClientDiagnostics
    private var durability: HydrangeaDurabilityDiagnostics
    private var durabilityPeers: [String] = []
    private let durabilityRuntimeBox: HydrangeaDurabilityRuntimeBox
    private let persistenceCoordinator: HydrangeaPersistenceCoordinator
    private let dispatchStore: (any MeshDispatchPersisting)?
    private let sessionDiagnosticsProvider: (any HydrangeaSessionDiagnosticsProviding)?

    init(
        initialSnapshot: HydrangeaServerDiagnostics,
        initialClientSnapshot: HydrangeaClientDiagnostics,
        initialDurabilitySnapshot: HydrangeaDurabilityDiagnostics,
        durabilityRuntimeBox: HydrangeaDurabilityRuntimeBox,
        persistenceCoordinator: HydrangeaPersistenceCoordinator,
        dispatchStore: (any MeshDispatchPersisting)?,
        sessionDiagnosticsProvider: (any HydrangeaSessionDiagnosticsProviding)?
    ) {
        self.server = initialSnapshot
        self.client = initialClientSnapshot
        self.durability = initialDurabilitySnapshot
        self.durabilityRuntimeBox = durabilityRuntimeBox
        self.persistenceCoordinator = persistenceCoordinator
        self.dispatchStore = dispatchStore
        self.sessionDiagnosticsProvider = sessionDiagnosticsProvider
    }

    public func serverSnapshot() -> HydrangeaServerDiagnostics {
        server
    }

    public func clientSnapshot() -> HydrangeaClientDiagnostics {
        client
    }

    public func durabilitySnapshot() -> HydrangeaDurabilityDiagnostics { durability }

    public func persistenceStatuses() async -> [HydrangeaPersistenceGateSnapshot] {
        await persistenceCoordinator.statuses()
    }

    public func persistenceStatus(
        for source: HydrangeaPersistenceSourceID
    ) async -> HydrangeaPersistenceGateSnapshot? {
        await persistenceCoordinator.status(for: source)
    }

    public func sessionAttributions() async throws -> [HydrangeaLegacySessionAttribution] {
        try await persistenceCoordinator.sessionAttributions()
    }

    public func sessionMirrors() async throws -> [HydrangeaSessionMirror] {
        try await persistenceCoordinator.sessionMirrors()
    }

    public func settingsSnapshot() async throws -> HydrangeaSettingsSnapshot {
        try await persistenceCoordinator.settingsSnapshot()
    }

    public func credentialTombstones() async throws -> [CredentialTombstone] {
        try await persistenceCoordinator.credentialTombstones()
    }

    public func storeSnapshot() async -> HydrangeaStoreSnapshot {
        let peers = durabilityPeers
        return await durabilityRuntimeBox.withRuntime { runtime in
            await runtime.storeSnapshot(peers: peers)
        } ?? HydrangeaStoreSnapshot(projects: [], blocked: [], peers: [])
    }

    public func lockFold(projectUUID: UUID) async -> HydrangeaLockFold? {
        await durabilityRuntimeBox.withRuntime { runtime in
            await runtime.lockFold(projectUUID: projectUUID)
        } ?? nil
    }

    public func dispatchQueue() async -> [MeshDispatchRecord] {
        guard let dispatchStore else { return [] }
        return (try? await dispatchStore.queuedMeshDispatches()) ?? []
    }

    public func removeQueuedDispatch(id: String) async {
        guard let dispatchStore else { return }
        try? await dispatchStore.removeMeshDispatch(id: id)
    }

    public func sessionDiagnostics() async -> [HydrangeaSessionDiagnostic] {
        await sessionDiagnosticsProvider?.hydrangeaSessionDiagnosticsSnapshot() ?? []
    }

    func replaceServerSnapshot(_ snapshot: HydrangeaServerDiagnostics) {
        server = snapshot
    }

    func replaceClientSnapshot(_ snapshot: HydrangeaClientDiagnostics) {
        client = snapshot
    }

    func replaceDurabilitySnapshot(_ snapshot: HydrangeaDurabilityDiagnostics) {
        durability = snapshot
    }

    func replaceDurabilityPeers(_ peers: [String]) {
        durabilityPeers = peers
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
