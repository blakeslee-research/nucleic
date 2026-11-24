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

    /// Record the embedder's credential deletions; returns the ones that changed the table. Credential vault plan §6.1
    /// (W4, as on the thirteenth path): a vault deletion originates only through the replicator, never from the
    /// embedder, so every `vault-entry/` kind (a malformed one included) is dropped first. A vault tombstone recorded here
    /// would skip the replicator's checks and audit and be served to members after every hello.
    @discardableResult
    func recordCredentialTombstones(
        _ tombstones: [CredentialTombstone]
    ) async throws -> [CredentialTombstone] {
        let ordinary = tombstones.filter { !$0.kind.isVaultEntry }
        if ordinary.count != tombstones.count {
            diagnosticsLog.append(
                subsystem: .server,
                message: "vault: dropped \(tombstones.count - ordinary.count) tombstone(s) from the embedder",
                at: serverDependencies.clock.now())
        }
        guard !ordinary.isEmpty else { return [] }
        return try await persistenceCoordinator.recordCredentialTombstones(ordinary)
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

/// B9 W0: standby and lane miss visibility, read by the app's Mesh Viewer and standby picker.
public extension HydrangeaNode {
    /// Per session this host owns and the election left with no standby: every peer's misses
    /// (an empty map: no peers). A session with a standby is absent. Never awaits.
    nonisolated var standbyMisses: [SessionID: [String: [HydrangeaStandbyElection.Miss]]] {
        standbyAssignments.standbyMisses
    }

    /// Logs `lanes: session <id> not served: <reason>` once per change of `reason`. The host
    /// calls it where its capturable-session predicate excludes an owned session (no controller,
    /// terminal, transferring).
    func noteSessionNotServed(_ sessionID: SessionID, reason: String) async {
        await laneService?.noteSessionNotServed(sessionID, reason: reason)
    }

    /// The session is capturable again; a later exclusion logs again.
    func noteSessionServable(_ sessionID: SessionID) async {
        await laneService?.noteSessionServable(sessionID)
    }
}

/// B9 W3: the session worktree mirrors, read by the app's Mesh Viewer.
public extension HydrangeaNode {
    /// The mirrors this Mac keeps of other Macs' sessions (session, worktree, owner, and whether
    /// following, held, set down or waiting for disk or strain) and serves them, with its lane and
    /// mirror counts. Empty before the lanes start. Read-only.
    func laneMirrorReport() async -> HydrangeaLaneMirrorReport {
        await laneService?.mirrorReport() ?? HydrangeaLaneMirrorReport()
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

/// The mesh lifecycle and transport rollup rendered above the detailed peer and graph snapshots.
public struct MeshStatus: Codable, Sendable, Equatable {
    public let state: HydrangeaServerState
    public let enabledTransports: Set<ListenerTransport>
    public let activeTransports: Set<ListenerTransport>
    public let transportRows: [HydrangeaTransportHealthRow]
    public let connectedPeerCount: Int
    public let totalPeerCount: Int
    public let connectedControllerCount: Int
    public let pairedDeviceCount: Int

    public init(
        state: HydrangeaServerState,
        enabledTransports: Set<ListenerTransport>,
        activeTransports: Set<ListenerTransport>,
        transportRows: [HydrangeaTransportHealthRow],
        connectedPeerCount: Int,
        totalPeerCount: Int,
        connectedControllerCount: Int,
        pairedDeviceCount: Int
    ) {
        self.state = state
        self.enabledTransports = enabledTransports
        self.activeTransports = activeTransports
        self.transportRows = transportRows
        self.connectedPeerCount = connectedPeerCount
        self.totalPeerCount = totalPeerCount
        self.connectedControllerCount = connectedControllerCount
        self.pairedDeviceCount = pairedDeviceCount
    }

    static func connectedPeerUnionCount(
        inboundConnectedDeviceIDs: Set<String>, meshPeers: [MeshPeer]
    ) -> Int {
        inboundConnectedDeviceIDs.union(
            meshPeers.filter(\.connected).map(\.deviceID)
        ).count
    }

    private enum CodingKeys: String, CodingKey {
        case state, enabledTransports, activeTransports, transportRows
        case connectedPeerCount, totalPeerCount, connectedControllerCount, pairedDeviceCount
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            state: try container.decode(HydrangeaServerState.self, forKey: .state),
            enabledTransports: Set(try container.decode(
                [ListenerTransport].self, forKey: .enabledTransports)),
            activeTransports: Set(try container.decode(
                [ListenerTransport].self, forKey: .activeTransports)),
            transportRows: try container.decode(
                [HydrangeaTransportHealthRow].self, forKey: .transportRows),
            connectedPeerCount: try container.decode(Int.self, forKey: .connectedPeerCount),
            totalPeerCount: try container.decode(Int.self, forKey: .totalPeerCount),
            connectedControllerCount: try container.decode(
                Int.self, forKey: .connectedControllerCount),
            pairedDeviceCount: try container.decode(Int.self, forKey: .pairedDeviceCount))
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
        try container.encode(connectedPeerCount, forKey: .connectedPeerCount)
        try container.encode(totalPeerCount, forKey: .totalPeerCount)
        try container.encode(connectedControllerCount, forKey: .connectedControllerCount)
        try container.encode(pairedDeviceCount, forKey: .pairedDeviceCount)
    }
}

/// One in-flight transfer row, promoted from the viewer's durable `SessionTransferLock` reading.
public struct TransferDiagnostic: Codable, Sendable, Equatable, Identifiable {
    public enum Direction: String, Codable, Sendable, Equatable, CaseIterable {
        case outbound
        case inbound
    }

    public enum Status: String, Codable, Sendable, Equatable, CaseIterable {
        case offering
        case streaming
        case awaitingReady
        case tombstoned
        case committed
        case staging
        case ready
        case activated

        public var isActive: Bool {
            switch self {
            case .committed, .activated: false
            default: true
            }
        }
    }

    public var id: String { transferID }

    public let transferID: String
    public let sessionID: SessionID
    public let direction: Direction
    public let peerDeviceID: String
    public let status: Status
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        transferID: String,
        sessionID: SessionID,
        direction: Direction,
        peerDeviceID: String,
        status: Status,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.transferID = transferID
        self.sessionID = sessionID
        self.direction = direction
        self.peerDeviceID = peerDeviceID
        self.status = status
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case transferID, sessionID, direction, peerDeviceID, status, createdAt, updatedAt
    }
}

/// The Systems panel's terse Hydrangea facts without collapsing distinct repair paths into one
/// health enum. Counts deliberately preserve the store snapshot's raw sidebar inputs.
public struct HydrangeaHealthSummary: Codable, Sendable, Equatable {
    public let meshState: HydrangeaServerState
    public let activeTransports: Set<ListenerTransport>
    public let connectedPeerCount: Int
    public let totalPeerCount: Int
    public let connectedControllerCount: Int
    public let pairedDeviceCount: Int
    public let blockedProjectCount: Int
    public let missingKeyProjectCount: Int
    public let quarantinedItemCount: Int
    /// False while the durability runtime cannot serve a snapshot; its zero counts are unknown,
    /// not evidence that the live store is empty.
    public let storeAvailable: Bool
    public let isStoreEmpty: Bool
    public let emptyProjectCount: Int
    public let projectCount: Int
    public let shardCount: Int
    public let overCap: Bool
    public let diskCapDeclinedProjectCount: Int
    /// Measured free space is under the low-water mark in the Optimized role.
    public let diskPressure: Bool
    /// The eviction history could not be read, so this device cannot answer "was this project
    /// evicted here?" and snapshot capture is running on the degraded presence probe.
    public let evictionHistoryUnreadable: Bool

    public init(
        meshState: HydrangeaServerState,
        activeTransports: Set<ListenerTransport>,
        connectedPeerCount: Int,
        totalPeerCount: Int,
        connectedControllerCount: Int,
        pairedDeviceCount: Int,
        blockedProjectCount: Int,
        missingKeyProjectCount: Int,
        quarantinedItemCount: Int,
        storeAvailable: Bool,
        isStoreEmpty: Bool,
        emptyProjectCount: Int,
        projectCount: Int,
        shardCount: Int,
        overCap: Bool = false,
        diskCapDeclinedProjectCount: Int = 0,
        diskPressure: Bool = false,
        evictionHistoryUnreadable: Bool = false
    ) {
        self.meshState = meshState
        self.activeTransports = activeTransports
        self.connectedPeerCount = connectedPeerCount
        self.totalPeerCount = totalPeerCount
        self.connectedControllerCount = connectedControllerCount
        self.pairedDeviceCount = pairedDeviceCount
        self.blockedProjectCount = blockedProjectCount
        self.missingKeyProjectCount = missingKeyProjectCount
        self.quarantinedItemCount = quarantinedItemCount
        self.storeAvailable = storeAvailable
        self.isStoreEmpty = isStoreEmpty
        self.emptyProjectCount = emptyProjectCount
        self.projectCount = projectCount
        self.shardCount = shardCount
        self.overCap = overCap
        self.diskCapDeclinedProjectCount = diskCapDeclinedProjectCount
        self.diskPressure = diskPressure
        self.evictionHistoryUnreadable = evictionHistoryUnreadable
    }

    private enum CodingKeys: String, CodingKey {
        case meshState, activeTransports, connectedPeerCount, totalPeerCount
        case connectedControllerCount, pairedDeviceCount, blockedProjectCount
        case missingKeyProjectCount, quarantinedItemCount, storeAvailable, isStoreEmpty
        case emptyProjectCount, projectCount, shardCount, overCap, diskCapDeclinedProjectCount
        case diskPressure, evictionHistoryUnreadable
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            meshState: try container.decode(HydrangeaServerState.self, forKey: .meshState),
            activeTransports: Set(try container.decode(
                [ListenerTransport].self, forKey: .activeTransports)),
            connectedPeerCount: try container.decode(Int.self, forKey: .connectedPeerCount),
            totalPeerCount: try container.decode(Int.self, forKey: .totalPeerCount),
            connectedControllerCount: try container.decode(
                Int.self, forKey: .connectedControllerCount),
            pairedDeviceCount: try container.decode(Int.self, forKey: .pairedDeviceCount),
            blockedProjectCount: try container.decode(Int.self, forKey: .blockedProjectCount),
            missingKeyProjectCount: try container.decode(
                Int.self, forKey: .missingKeyProjectCount),
            quarantinedItemCount: try container.decode(
                Int.self, forKey: .quarantinedItemCount),
            storeAvailable: try container.decode(Bool.self, forKey: .storeAvailable),
            isStoreEmpty: try container.decode(Bool.self, forKey: .isStoreEmpty),
            emptyProjectCount: try container.decode(Int.self, forKey: .emptyProjectCount),
            projectCount: try container.decode(Int.self, forKey: .projectCount),
            shardCount: try container.decode(Int.self, forKey: .shardCount),
            overCap: try container.decodeIfPresent(Bool.self, forKey: .overCap) ?? false,
            diskCapDeclinedProjectCount: try container.decodeIfPresent(
                Int.self, forKey: .diskCapDeclinedProjectCount) ?? 0,
            diskPressure: try container.decodeIfPresent(Bool.self, forKey: .diskPressure) ?? false,
            evictionHistoryUnreadable: try container.decodeIfPresent(
                Bool.self, forKey: .evictionHistoryUnreadable) ?? false)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(meshState, forKey: .meshState)
        try container.encode(
            ListenerTransport.allCases.filter(activeTransports.contains),
            forKey: .activeTransports)
        try container.encode(connectedPeerCount, forKey: .connectedPeerCount)
        try container.encode(totalPeerCount, forKey: .totalPeerCount)
        try container.encode(connectedControllerCount, forKey: .connectedControllerCount)
        try container.encode(pairedDeviceCount, forKey: .pairedDeviceCount)
        try container.encode(blockedProjectCount, forKey: .blockedProjectCount)
        try container.encode(missingKeyProjectCount, forKey: .missingKeyProjectCount)
        try container.encode(quarantinedItemCount, forKey: .quarantinedItemCount)
        try container.encode(storeAvailable, forKey: .storeAvailable)
        try container.encode(isStoreEmpty, forKey: .isStoreEmpty)
        try container.encode(emptyProjectCount, forKey: .emptyProjectCount)
        try container.encode(projectCount, forKey: .projectCount)
        try container.encode(shardCount, forKey: .shardCount)
        try container.encode(overCap, forKey: .overCap)
        try container.encode(diskCapDeclinedProjectCount, forKey: .diskCapDeclinedProjectCount)
        try container.encode(diskPressure, forKey: .diskPressure)
        try container.encode(evictionHistoryUnreadable, forKey: .evictionHistoryUnreadable)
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

public struct HydrangeaStorageDiagnostics: Codable, Sendable, Equatable {
    public let role: HydrangeaStorageRole?
    public let bytesUsed: UInt64
    public let bytesCountedAgainstCap: UInt64
    public let capBytes: UInt64?
    public let overCap: Bool
    public let declinedProjectCount: Int
    public let evictionCandidateCount: Int
    public let unreadableLedgerCount: Int
    /// Measured free space is under the low-water mark in the Optimized role. Reported separately
    /// from `overCap` because the two have different causes and different remedies.
    public let diskPressure: Bool
    /// The eviction history could not be read. Snapshot capture falls back to a per-project
    /// presence probe while this is true, so it is an operator-visible degraded state rather than
    /// an internal detail.
    public let evictionHistoryUnreadable: Bool
    /// Prepared evictions crash recovery put back at install time.
    public let recoveredEvictions: Int
    /// Prepared evictions recovery could neither restore nor finalize. Those projects still have
    /// their serving gate on, so a non-zero count is a state an operator has to see.
    public let unresolvedEvictions: Int

    public init(
        role: HydrangeaStorageRole?, bytesUsed: UInt64, bytesCountedAgainstCap: UInt64,
        capBytes: UInt64?, overCap: Bool, declinedProjectCount: Int,
        evictionCandidateCount: Int, unreadableLedgerCount: Int,
        diskPressure: Bool = false,
        evictionHistoryUnreadable: Bool = false,
        recoveredEvictions: Int = 0,
        unresolvedEvictions: Int = 0
    ) {
        self.role = role
        self.bytesUsed = bytesUsed
        self.bytesCountedAgainstCap = bytesCountedAgainstCap
        self.capBytes = capBytes
        self.overCap = overCap
        self.declinedProjectCount = declinedProjectCount
        self.evictionCandidateCount = evictionCandidateCount
        self.unreadableLedgerCount = unreadableLedgerCount
        self.diskPressure = diskPressure
        self.evictionHistoryUnreadable = evictionHistoryUnreadable
        self.recoveredEvictions = recoveredEvictions
        self.unresolvedEvictions = unresolvedEvictions
    }

    private enum CodingKeys: String, CodingKey {
        case role, bytesUsed, bytesCountedAgainstCap, capBytes, overCap, declinedProjectCount
        case evictionCandidateCount, unreadableLedgerCount, diskPressure, evictionHistoryUnreadable
        case recoveredEvictions, unresolvedEvictions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            role: try container.decodeIfPresent(HydrangeaStorageRole.self, forKey: .role),
            bytesUsed: try container.decode(UInt64.self, forKey: .bytesUsed),
            bytesCountedAgainstCap: try container.decode(
                UInt64.self, forKey: .bytesCountedAgainstCap),
            capBytes: try container.decodeIfPresent(UInt64.self, forKey: .capBytes),
            overCap: try container.decode(Bool.self, forKey: .overCap),
            declinedProjectCount: try container.decode(Int.self, forKey: .declinedProjectCount),
            evictionCandidateCount: try container.decode(
                Int.self, forKey: .evictionCandidateCount),
            unreadableLedgerCount: try container.decode(Int.self, forKey: .unreadableLedgerCount),
            diskPressure: try container.decodeIfPresent(Bool.self, forKey: .diskPressure) ?? false,
            evictionHistoryUnreadable: try container.decodeIfPresent(
                Bool.self, forKey: .evictionHistoryUnreadable) ?? false,
            recoveredEvictions: try container.decodeIfPresent(
                Int.self, forKey: .recoveredEvictions) ?? 0,
            unresolvedEvictions: try container.decodeIfPresent(
                Int.self, forKey: .unresolvedEvictions) ?? 0)
    }
}

public struct HydrangeaDurabilityDiagnostics: Codable, Sendable, Equatable {
    public let state: HydrangeaDurabilityState
    public let producerGenerationID: UInt64?
    public let replicationGenerationID: UInt64?
    public let lastTickAt: Date?
    public let lastError: HydrangeaNodeFailure?
    public let storage: HydrangeaStorageDiagnostics?
    /// `storage` was carried over from the previous snapshot (or is absent) because the per-project
    /// store walk had not finished when `.running` was published: the node starts serving without
    /// waiting for that walk and replaces the snapshot, with this false, once it lands. A reader
    /// that quotes the storage figures (Mesh Viewer, a soak) must not treat them as measured now.
    public let storageSnapshotStale: Bool

    public init(
        state: HydrangeaDurabilityState,
        producerGenerationID: UInt64? = nil,
        replicationGenerationID: UInt64? = nil,
        lastTickAt: Date? = nil,
        lastError: HydrangeaNodeFailure? = nil,
        storage: HydrangeaStorageDiagnostics? = nil,
        storageSnapshotStale: Bool = false
    ) {
        self.state = state
        self.producerGenerationID = producerGenerationID
        self.replicationGenerationID = replicationGenerationID
        self.lastTickAt = lastTickAt
        self.lastError = lastError
        self.storage = storage
        self.storageSnapshotStale = storageSnapshotStale
    }

    private enum CodingKeys: String, CodingKey {
        case state, producerGenerationID, replicationGenerationID, lastTickAt, lastError, storage
        case storageSnapshotStale
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            state: try container.decode(HydrangeaDurabilityState.self, forKey: .state),
            producerGenerationID: try container.decodeIfPresent(
                UInt64.self, forKey: .producerGenerationID),
            replicationGenerationID: try container.decodeIfPresent(
                UInt64.self, forKey: .replicationGenerationID),
            lastTickAt: try container.decodeIfPresent(Date.self, forKey: .lastTickAt),
            lastError: try container.decodeIfPresent(HydrangeaNodeFailure.self, forKey: .lastError),
            storage: try container.decodeIfPresent(
                HydrangeaStorageDiagnostics.self, forKey: .storage),
            storageSnapshotStale: try container.decodeIfPresent(
                Bool.self, forKey: .storageSnapshotStale) ?? false)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(state, forKey: .state)
        try container.encodeIfPresent(producerGenerationID, forKey: .producerGenerationID)
        try container.encodeIfPresent(replicationGenerationID, forKey: .replicationGenerationID)
        try container.encodeIfPresent(lastTickAt, forKey: .lastTickAt)
        try container.encodeIfPresent(lastError, forKey: .lastError)
        try container.encodeIfPresent(storage, forKey: .storage)
        if storageSnapshotStale { try container.encode(true, forKey: .storageSnapshotStale) }
    }
}

/// How ready the paired fleet is for the two gates that stand between here and a raised crypto
/// floor (SDK design §7.1.1, §7.4 steps 2/5, §7.6). A **pure function of the paired-device list** —
/// it reads the per-device `PeerWireObservation`s and aggregates, nothing more.
///
/// Two things this deliberately is not:
///
/// 1. **It is necessary evidence, never sufficient.** It can only enumerate devices that are
///    *paired to this host*. It cannot see an uninstalled-but-linkable TestFlight build, or a
///    device paired to a sibling Mac but never to this one. §7.1.1 lists two conditions precisely
///    because a green readout is not the second one: raising the floor stays a deliberate owner
///    action, and this summary informs that action rather than authorizing it.
/// 2. **It reports coverage, not consensus.** "12 of 14 confirmed, 2 never seen" is the useful
///    readout; "every peer currently connected says yes" is the wrong question, and a bare
///    green/red boolean would actively mislead by answering it. Hence the counts and the named
///    `unattested` list rather than a flag.
public struct HydrangeaFleetGateSummary: Codable, Sendable, Equatable {
    /// One gate's coverage over whichever devices that gate applies to.
    public struct Gate: Codable, Sendable, Equatable {
        /// How many devices this gate applies to — its denominator.
        public let applicable: Int
        /// How many of those have ever been seen satisfying it.
        public let confirmed: Int
        /// The `deviceID`s that have not, sorted so the encoding is deterministic. Named rather
        /// than counted, because "which two?" is the question an owner actually has.
        public let unattested: [String]
        /// Devices confirmed once that are no longer advertising — a rollback to a build without
        /// the capability. Kept separate from `unattested` because confirmed-then-regressed and
        /// never-confirmed call for different actions. Always empty for the decode gate, which
        /// keeps no sticky history to regress from.
        public let regressed: [String]
        /// The oldest evidence backing any confirmation, so stale attestations are visible.
        public let oldestConfirmation: Date?

        /// Where this gate stands, in the three states it actually has. A two-state answer forces
        /// "no devices this gate applies to" to be spelled as a failure, which is wrong in the
        /// per-channel readout: a channel carrying only phones has no crypto floor to clear, and
        /// reporting it as failing would report a problem that cannot be fixed.
        public enum Status: String, Codable, Sendable, Equatable {
            /// Nothing for this gate to prove — no applicable devices. Not a pass and not a fail.
            case notApplicable
            /// Every applicable device is confirmed and none has regressed.
            case passing
            /// At least one applicable device is unattested or has rolled backwards.
            case failing
        }

        /// Three-state, so a caller can tell "nothing to prove" from "proven not ready". The
        /// top-level gates are read through `passes`; the per-channel rows should read this,
        /// because `applicable == 0` is a routine shape there and a pathological one fleet-wide.
        public var status: Status {
            guard applicable > 0 else { return .notApplicable }
            return unattested.isEmpty && regressed.isEmpty ? .passing : .failing
        }

        /// Whether the gate is currently satisfied. `applicable > 0` guards the vacuous pass: a
        /// host with nothing paired has proven nothing, and must not read as ready. `regressed`
        /// must be empty too — a device confirmed once and now advertising `false` is running a
        /// build that cannot open a v2 blob *today*, which is the only tense that matters to a
        /// floor about to rise. Its sticky date keeps it out of `unattested` (it is not a
        /// never-contacted stranger), so without this clause a fleet visibly rolling backwards
        /// would read as ready.
        public var passes: Bool { status == .passing }

        public init(
            applicable: Int, confirmed: Int, unattested: [String],
            regressed: [String], oldestConfirmation: Date?
        ) {
            self.applicable = applicable
            self.confirmed = confirmed
            self.unattested = unattested
            self.regressed = regressed
            self.oldestConfirmation = oldestConfirmation
        }
    }

    /// One release channel's readiness, because §7.6 measures the floor per channel (a pinned old
    /// build on a slow channel is exactly what a fleet-wide average hides).
    ///
    /// Read these two through `Gate.status`, not `Gate.passes`. A channel is a slice of the fleet,
    /// so `cryptoFloor.applicable == 0` is routine here — a phone-only channel holds no sealed
    /// shards and has no floor to clear — and `passes` would render that as a standing failure
    /// nobody can act on. `status` reports it as `.notApplicable`, which is what it is.
    public struct ChannelGate: Codable, Sendable, Equatable {
        public let channel: ReleaseChannel
        public let cryptoFloor: Gate
        public let decodeGate: Gate
        public let retainedRestoreRoots: Gate

        public init(
            channel: ReleaseChannel, cryptoFloor: Gate, decodeGate: Gate,
            retainedRestoreRoots: Gate
        ) {
            self.channel = channel
            self.cryptoFloor = cryptoFloor
            self.decodeGate = decodeGate
            self.retainedRestoreRoots = retainedRestoreRoots
        }
    }

    /// §7.4 step 5 — can every device that *holds sealed shards* open a v2 blob?
    public let cryptoFloor: Gate
    /// §7.4 step 2 — can every device that participates in the wire *decode* both dialects?
    public let decodeGate: Gate
    /// Can every device that could be holding shards honor a *pinned retained restore root* —
    /// i.e. restore from a root the retention ledger has pinned rather than silently collecting it?
    public let retainedRestoreRoots: Gate
    /// Per-channel breakdown, sorted by `ReleaseChannel.rawValue`. An array rather than a
    /// dictionary on purpose: a `[ReleaseChannel: Gate]` does not encode as a JSON object (Swift
    /// emits alternating key/value arrays for non-`CodingKeyRepresentable` keys) and its ordering
    /// is not deterministic, which this file's `encode` otherwise takes care to guarantee.
    public let byChannel: [ChannelGate]
    /// Devices whose channel was never observed, so the per-channel rows are known to be partial.
    public let unknownChannel: Int

    public init(
        cryptoFloor: Gate, decodeGate: Gate, retainedRestoreRoots: Gate,
        byChannel: [ChannelGate], unknownChannel: Int
    ) {
        self.cryptoFloor = cryptoFloor
        self.decodeGate = decodeGate
        self.retainedRestoreRoots = retainedRestoreRoots
        self.byChannel = byChannel
        self.unknownChannel = unknownChannel
    }

    /// Aggregate the gates over a paired-device list.
    ///
    /// The two gates have **different denominators**, deliberately. `decodeGate` counts every
    /// paired device: a phone participates in the wire, so a phone that cannot decode v2 would
    /// split the mesh at step 3. `cryptoFloor` counts only shard holders (`kind.canOwnSessions` —
    /// Macs and cloud runners), because §7.1.1's harm is "a permanent hole in that project's state
    /// with no re-seal to undo it", and a device that holds no sealed shards can have no hole.
    /// Counting phones there would also make the gate unpassable in perpetuity while any phone is
    /// paired, since iOS links no Hydrangea crypto and so cannot honestly advertise the bit.
    /// Guest pins are left out of every gate (tenancy plan §7.1.2 table F): a guest is never a
    /// durability placement member and holds no shards, whatever kind it declares, so a guest
    /// declaring `mac` must neither count toward nor hold down the crypto floor.
    public init(pairedDevices: [HydrangeaPairedDevice]) {
        self.init(rows: pairedDevices.filter { !$0.isGuest }.map(Row.init))
    }

    /// The three facts a paired device contributes to the gates — and the whole input surface.
    ///
    /// Public so a caller holding a *different* paired-device record (the mesh-side `PairedDevice`
    /// the viewer already has in hand) can feed the same aggregation instead of re-deriving the
    /// rules locally; a second copy of these rules is exactly how a readout that governs the
    /// crypto floor starts quietly disagreeing with itself. Kept as a narrow row rather than an
    /// overload on the other type so this module needs no dependency on the mesh's store.
    public struct Row: Sendable, Equatable {
        public let deviceID: String
        public let kind: PeerKind
        public let observation: PeerWireObservation?

        public init(deviceID: String, kind: PeerKind, observation: PeerWireObservation?) {
            self.deviceID = deviceID
            self.kind = kind
            self.observation = observation
        }

        public init(_ device: HydrangeaPairedDevice) {
            self.init(
                deviceID: device.deviceID, kind: device.kind,
                observation: device.wireObservation)
        }
    }

    /// The retained-restore-roots denominator: **every paired device that is not a known iPhone**,
    /// online or offline.
    ///
    /// Deliberately *broader* than `cryptoFloor`'s `kind.canOwnSessions` filter, and the difference
    /// is the whole point. `canOwnSessions` is an allowlist — `.mac` and `.cloud` — so a device of
    /// a kind this build has never heard of falls silently out of the denominator. For the crypto
    /// floor that is survivable; for a pinned restore root it is not, because the device most
    /// likely to still be holding shards under an old retention contract is exactly the one running
    /// a build (or reporting a kind) that predates this gate. Dropping it would let the gate read
    /// green while an old shard holder quietly cannot honor a pinned root. So the filter is a
    /// denylist instead: only `.iphone` is excluded, and only because iOS holds no shards at all
    /// and can therefore advertise `false` truthfully forever — counting it would make the gate
    /// unpassable for as long as any phone stays paired.
    private static func holdsRetainedRoots(_ row: Row) -> Bool { row.kind != .iphone }

    public init(rows: [Row]) {
        self.cryptoFloor = Gate.cryptoFloor(over: rows.filter { $0.kind.canOwnSessions })
        self.decodeGate = Gate.decode(over: rows)
        self.retainedRestoreRoots = Gate.retainedRestoreRoots(
            over: rows.filter(Self.holdsRetainedRoots))
        self.byChannel = Dictionary(grouping: rows.compactMap { row in
            row.observation?.channel.map { (channel: $0, row: row) }
        }, by: { $0.channel })
            .sorted { $0.key.rawValue < $1.key.rawValue }
            .map { channel, pairs in
                let scoped = pairs.map(\.row)
                return ChannelGate(
                    channel: channel,
                    cryptoFloor: Gate.cryptoFloor(over: scoped.filter { $0.kind.canOwnSessions }),
                    decodeGate: Gate.decode(over: scoped),
                    retainedRestoreRoots: Gate.retainedRestoreRoots(
                        over: scoped.filter(Self.holdsRetainedRoots)))
            }
        self.unknownChannel = rows.filter { $0.observation?.channel == nil }.count
    }
}

private extension HydrangeaFleetGateSummary.Gate {
    /// §7.4 step 5: confirmation is the *sticky* `canOpenSealedV2At`, so a device that has been
    /// offline since it last attested still counts (§7.1.1 asks whether it "has been seen").
    static func cryptoFloor(
        over rows: [HydrangeaFleetGateSummary.Row]
    ) -> HydrangeaFleetGateSummary.Gate {
        let confirmedAt = rows.compactMap { $0.observation?.canOpenSealedV2At }
        return .init(
            applicable: rows.count,
            confirmed: confirmedAt.count,
            unattested: rows
                .filter { $0.observation?.canOpenSealedV2At == nil }
                .map(\.deviceID).sorted(),
            regressed: rows
                .filter {
                    $0.observation?.canOpenSealedV2At != nil
                        && $0.observation?.lastAdvertisedCanOpenSealedV2 == false
                }
                .map(\.deviceID).sorted(),
            oldestConfirmation: confirmedAt.min())
    }

    /// Retained restore roots: confirmation is the *sticky* `canRestoreHydrangeaRetainedRootsV1At`,
    /// on exactly the `cryptoFloor` model and for the same reason — a shard holder that attested
    /// last month and has been closed in a bag since still counts, because the question is whether
    /// the device "has been seen" able to honor a pinned root, not whether it answered just now.
    /// Regression stays separate: a sticky date with a `false` live advertisement is a rollback to
    /// a build that cannot honor the pin *today*, which is the tense a retention decision runs in.
    static func retainedRestoreRoots(
        over rows: [HydrangeaFleetGateSummary.Row]
    ) -> HydrangeaFleetGateSummary.Gate {
        let confirmedAt = rows.compactMap { $0.observation?.canRestoreHydrangeaRetainedRootsV1At }
        return .init(
            applicable: rows.count,
            confirmed: confirmedAt.count,
            unattested: rows
                .filter { $0.observation?.canRestoreHydrangeaRetainedRootsV1At == nil }
                .map(\.deviceID).sorted(),
            regressed: rows
                .filter {
                    $0.observation?.canRestoreHydrangeaRetainedRootsV1At != nil
                        && $0.observation?
                            .lastAdvertisedCanRestoreHydrangeaRetainedRootsV1 == false
                }
                .map(\.deviceID).sorted(),
            oldestConfirmation: confirmedAt.min())
    }

    /// §7.4 step 2: a peer counts once its advertised ceiling reaches v2. An absent observation is
    /// never-observed, which is unattested — not a claim that the peer is v1-only.
    static func decode(
        over rows: [HydrangeaFleetGateSummary.Row]
    ) -> HydrangeaFleetGateSummary.Gate {
        func decodesV2(_ row: HydrangeaFleetGateSummary.Row) -> Bool {
            guard let ceiling = row.observation?.maxDecodableWireDialect else { return false }
            return ceiling >= HydrangeaWireDialect.v2.rawValue
        }
        let confirmed = rows.filter(decodesV2)
        return .init(
            applicable: rows.count,
            confirmed: confirmed.count,
            unattested: rows.filter { !decodesV2($0) }.map(\.deviceID).sorted(),
            // No sticky decode history exists to regress from — the ceiling is a fact about the
            // build a peer is currently running, not something it was once seen to have.
            regressed: [],
            oldestConfirmation: confirmed.compactMap { $0.observation?.observedAt }.min())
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
    /// Why the server is off, for display: the persistence gate that failed, the unverified
    /// gates holding a start back, or the teardown that stopped it. Nil unless `state == .off`
    /// (and nil for an off the node has no reason recorded for).
    public let offReason: String?
    /// The reason the most recent committed generation was torn down, as logged
    /// (`stop`, `restartTransports(…)`, `identityReset`, `persistenceFailure(source=… message=…)`).
    /// Kept after the server runs again.
    public let lastTeardownReason: String?
    public let lastTeardownAt: Date?
    /// Attempts made so far by the recovery from a live persistence failure; 0 when none is running.
    public let recoveryAttempts: Int
    /// The persistence gates that recovery is waiting to verify; empty when none is running.
    public let recoveringSources: [HydrangeaPersistenceSourceID]
    /// The node's own run intent: true from `start()` until `stop()`, including while the server
    /// is off with a failure; false when it is off by choice.
    public let desiredRunning: Bool

    /// Fleet readiness for the two gates ahead of a raised crypto floor (SDK design §7.1.1, §7.4).
    ///
    /// **Computed, not stored, and not an initializer parameter.** It is a pure function of
    /// `pairedDevices`, so deriving it means it can never drift from the rows it summarizes, and
    /// every existing construction site keeps compiling unchanged. It is written by `encode`
    /// below so it reaches `exportDetailedHydrangeaDiagnostics()`, and recomputed rather than read
    /// back by `init(from:)` — a decoded snapshot therefore agrees with its own device list even
    /// if it was encoded by a build whose aggregation rules differed.
    public var fleetGate: HydrangeaFleetGateSummary {
        HydrangeaFleetGateSummary(pairedDevices: pairedDevices)
    }

    public init(
        state: HydrangeaServerState,
        enabledTransports: Set<ListenerTransport>,
        activeTransports: Set<ListenerTransport>,
        transportRows: [HydrangeaTransportHealthRow],
        lastError: HydrangeaNodeFailure? = nil,
        pairedDevices: [HydrangeaPairedDevice],
        pairingWindow: HydrangeaPairingWindow? = nil,
        offReason: String? = nil,
        lastTeardownReason: String? = nil,
        lastTeardownAt: Date? = nil,
        recoveryAttempts: Int = 0,
        recoveringSources: [HydrangeaPersistenceSourceID] = [],
        desiredRunning: Bool = false
    ) {
        self.state = state
        self.enabledTransports = enabledTransports
        self.activeTransports = activeTransports
        self.transportRows = transportRows
        self.lastError = lastError
        self.pairedDevices = pairedDevices
        self.pairingWindow = pairingWindow
        self.offReason = offReason
        self.lastTeardownReason = lastTeardownReason
        self.lastTeardownAt = lastTeardownAt
        self.recoveryAttempts = recoveryAttempts
        self.recoveringSources = recoveringSources
        self.desiredRunning = desiredRunning
    }

    private enum CodingKeys: String, CodingKey {
        case state, enabledTransports, activeTransports, transportRows
        case lastError, pairedDevices, pairingWindow
        // Written only when set, so a snapshot with the defaults encodes exactly as before.
        case offReason, lastTeardownReason, lastTeardownAt, recoveryAttempts, recoveringSources
        case desiredRunning
        // Write-only: `encode` emits it, `init(from:)` recomputes instead of reading it.
        case fleetGate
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
        self.offReason = try container.decodeIfPresent(String.self, forKey: .offReason)
        self.lastTeardownReason = try container.decodeIfPresent(
            String.self, forKey: .lastTeardownReason)
        self.lastTeardownAt = try container.decodeIfPresent(Date.self, forKey: .lastTeardownAt)
        self.recoveryAttempts = try container.decodeIfPresent(
            Int.self, forKey: .recoveryAttempts) ?? 0
        self.recoveringSources = try container.decodeIfPresent(
            [HydrangeaPersistenceSourceID].self, forKey: .recoveringSources) ?? []
        self.desiredRunning = try container.decodeIfPresent(
            Bool.self, forKey: .desiredRunning) ?? false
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
        try container.encodeIfPresent(offReason, forKey: .offReason)
        try container.encodeIfPresent(lastTeardownReason, forKey: .lastTeardownReason)
        try container.encodeIfPresent(lastTeardownAt, forKey: .lastTeardownAt)
        if recoveryAttempts != 0 {
            try container.encode(recoveryAttempts, forKey: .recoveryAttempts)
        }
        if !recoveringSources.isEmpty {
            try container.encode(recoveringSources, forKey: .recoveringSources)
        }
        if desiredRunning { try container.encode(desiredRunning, forKey: .desiredRunning) }
        // Derived, but exported: `exportDetailedHydrangeaDiagnostics()` is the artifact an owner
        // reads before deciding whether raising the floor would strand anyone, and recomputing it
        // by hand from `pairedDevices` outside this type is exactly the drift this avoids.
        try container.encode(fleetGate, forKey: .fleetGate)
    }
}

/// Optional host enrichment for session rows whose complete viewer facts do not live in the node.
public protocol HydrangeaSessionDiagnosticsProviding: Sendable {
    func hydrangeaSessionDiagnosticsSnapshot() async -> [HydrangeaSessionDiagnostic]
}

public struct HydrangeaGarbageCollectionDiagnostics: Codable, Sendable, Equatable {
    /// What the most recent pass was *authorized* to do, and what it did with that (Stage 2b).
    ///
    /// Additive and purely diagnostic — nothing reads it back to decide anything. It exists
    /// because `projects` cannot answer the two questions an owner actually has while full mode
    /// is still dark: "could this host authorize a `.full` pass at all?", and when it could not,
    /// "which devices are holding it back?" A report can only say the pass was unauthorized; it
    /// cannot say why, because by then the policy that was never built is not there to ask.
    public struct FullModePolicyStatus: Codable, Sendable, Equatable {
        /// The project the pass this status describes covered — one pass collects one project, so
        /// this is what pairs the status with its row in `projects`.
        public var projectUUID: UUID
        /// Whether a policy was constructible, i.e. whether the retained-restore-roots fleet gate
        /// passed. False means the store was handed nil and refused to plan, deleting nothing.
        public var constructible: Bool
        /// The fleet view the policy quoted. Present only when one was constructed.
        public var fleetSnapshotAt: Date?
        /// The digest of the roster that authorized it. Present only when one was constructed.
        public var rosterDigest: String?
        /// The gate's denominator at capture time: every paired non-iPhone device. Zero is the
        /// vacuous case, which never authorizes.
        public var applicableDeviceCount: Int
        /// Why the gate did not pass — named rather than counted, because "which ones?" is the
        /// question an owner can act on. Both are empty when it did pass.
        public var unattestedDeviceIDs: [String]
        public var regressedDeviceIDs: [String]
        /// The pass's own account of itself, copied from its report so an authorization and its
        /// outcome can be read together. Nil for a mode that writes none.
        public var fullMode: HydrangeaGCFullModeDetail?

        public init(
            projectUUID: UUID,
            constructible: Bool,
            fleetSnapshotAt: Date? = nil,
            rosterDigest: String? = nil,
            applicableDeviceCount: Int = 0,
            unattestedDeviceIDs: [String] = [],
            regressedDeviceIDs: [String] = [],
            fullMode: HydrangeaGCFullModeDetail? = nil
        ) {
            self.projectUUID = projectUUID
            self.constructible = constructible
            self.fleetSnapshotAt = fleetSnapshotAt
            self.rosterDigest = rosterDigest
            self.applicableDeviceCount = applicableDeviceCount
            self.unattestedDeviceIDs = unattestedDeviceIDs.sorted()
            self.regressedDeviceIDs = regressedDeviceIDs.sorted()
            self.fullMode = fullMode
        }

        private enum CodingKeys: String, CodingKey {
            case projectUUID, constructible, fleetSnapshotAt, rosterDigest
            case applicableDeviceCount, unattestedDeviceIDs, regressedDeviceIDs, fullMode
        }
    }

    public var mode: HydrangeaGCMode
    public var intervalSeconds: TimeInterval
    public var lastAttemptAt: Date?
    public var lastCompletedAt: Date?
    public var projects: [HydrangeaGCProjectReport]
    /// Nil until a pass has run since launch. Replaced wholesale by each pass rather than
    /// accumulated: it describes the last authorization, not a history of them.
    public var lastFullModePolicy: FullModePolicyStatus?

    public init(
        mode: HydrangeaGCMode,
        intervalSeconds: TimeInterval,
        lastAttemptAt: Date? = nil,
        lastCompletedAt: Date? = nil,
        projects: [HydrangeaGCProjectReport] = [],
        lastFullModePolicy: FullModePolicyStatus? = nil
    ) {
        self.mode = mode
        self.intervalSeconds = intervalSeconds
        self.lastAttemptAt = lastAttemptAt
        self.lastCompletedAt = lastCompletedAt
        self.projects = projects.sorted { $0.projectUUID.uuidString < $1.projectUUID.uuidString }
        self.lastFullModePolicy = lastFullModePolicy
    }

    private enum CodingKeys: String, CodingKey {
        case mode, intervalSeconds, lastAttemptAt, lastCompletedAt, projects
        case lastFullModePolicy
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            mode: try container.decode(HydrangeaGCMode.self, forKey: .mode),
            intervalSeconds: try container.decode(TimeInterval.self, forKey: .intervalSeconds),
            lastAttemptAt: try container.decodeIfPresent(Date.self, forKey: .lastAttemptAt),
            lastCompletedAt: try container.decodeIfPresent(Date.self, forKey: .lastCompletedAt),
            projects: try container.decode([HydrangeaGCProjectReport].self, forKey: .projects),
            // Absent in anything an older build wrote, which is the additive part: such a snapshot
            // decodes with no authorization recorded rather than failing.
            lastFullModePolicy: try container.decodeIfPresent(
                FullModePolicyStatus.self, forKey: .lastFullModePolicy))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mode, forKey: .mode)
        try container.encode(intervalSeconds, forKey: .intervalSeconds)
        try container.encodeIfPresent(lastAttemptAt, forKey: .lastAttemptAt)
        try container.encodeIfPresent(lastCompletedAt, forKey: .lastCompletedAt)
        try container.encode(
            projects.sorted { $0.projectUUID.uuidString < $1.projectUUID.uuidString },
            forKey: .projects)
        try container.encodeIfPresent(lastFullModePolicy, forKey: .lastFullModePolicy)
    }
}

struct HydrangeaGarbageCollectionScheduleState: Sendable {
    var startedAt: Date?
    var firstEligibleAt: Date?
    var lastAttemptByProject: [UUID: Date] = [:]
    /// Consecutive `skippedBusy` passes per project, which pick its retry backoff
    /// (`HydrangeaNode.garbageCollectionRetryDelay(busySkips:)`); any other outcome clears it.
    var busySkipsByProject: [UUID: Int] = [:]
    /// Projects a sync-coordinator GC window asked to have collected now: they skip the busy
    /// backoff and the cursor, and the pass that runs for one removes it.
    var windowRequests: Set<UUID> = []
    var lastConsideredProjectUUID: UUID?
    var reportsByProject: [UUID: HydrangeaGCProjectReport] = [:]
    var diagnosticLastAttemptAt: Date?
    var diagnosticLastCompletedAt: Date?
    /// The GC run detached from the producer pass. At most one at a time, and it clears this
    /// itself as it ends, so the handle always names the run in flight.
    var task: Task<Void, Never>?
    /// The producer generation whose pass ended while `task` was running, so the run takes one
    /// more turn — or, when that generation is newer than the run's own (a start overlapping a
    /// stop), hands the turn to a run of that generation as it ends.
    var rerunEpoch: UInt64?
    var rerunRequested: Bool { rerunEpoch != nil }

    // MARK: Adaptive per-project interval (1037)

    /// Each project's adaptive interval and the evidence behind it. In memory only: a restart
    /// returns every project to the hourly interval and one pass re-establishes the evidence.
    var scheduleByProject: [UUID: HydrangeaGCProjectSchedule] = [:]
    /// Backoff counters since launch, for diagnostics and tests.
    var lowYieldBackoffs = 0
    /// Of the low-yield passes counted, those whose footprint peak crossed the heavy line and so
    /// counted double toward a backoff.
    var heavyLowYieldPasses = 0
    var keyMissingBackoffs = 0
    var freedResets = 0
    var growthResets = 0
    var keyReturnedResets = 0
    /// Passes that finished `skippedUnchanged` (nothing the pass reads had changed since the last
    /// completed one). They neither back a project off nor reset it, and log no schedule line.
    var gcUnchangedSkips = 0

    /// How long after its last attempt `project` is due again: the busy backoff while it is being
    /// turned away, otherwise its adaptive interval (the hour until its passes prove low-yield).
    func retryDelay(for project: UUID) -> TimeInterval {
        let busySkips = busySkipsByProject[project, default: 0]
        guard busySkips == 0 else {
            return HydrangeaNode.garbageCollectionRetryDelay(busySkips: busySkips)
        }
        return scheduleByProject[project]?.intervalSeconds ?? HydrangeaNode.garbageCollectionInterval
    }

    /// Feeds one pass's result to `project`'s schedule, counts what it did, and returns the change
    /// of interval to log (nil when the interval did not move).
    mutating func observeSchedule(
        project: UUID, _ observation: HydrangeaGCProjectSchedule.Observation
    ) -> HydrangeaGCProjectSchedule.Change? {
        // Counted, and nothing else: the schedule's evidence is passes that ran.
        if observation.outcome == .skippedUnchanged {
            gcUnchangedSkips += 1
            return nil
        }
        var schedule = scheduleByProject[project] ?? HydrangeaGCProjectSchedule()
        let result = schedule.observe(observation)
        scheduleByProject[project] = schedule
        if result.heavyLowYield { heavyLowYieldPasses += 1 }
        guard let change = result.change else { return nil }
        switch change.reason {
        case .lowYield: lowYieldBackoffs += 1
        case .resetFreed: freedResets += 1
        case .resetGrowth: growthResets += 1
        case .keyMissing: keyMissingBackoffs += 1
        case .resetKey: keyReturnedResets += 1
        }
        return change
    }
}

/// One project's GC interval, widened while its passes keep finding nothing worth the work.
///
/// Canary 1036, octopus: four hours of hourly passes over two big projects cost 681 s of GC and
/// freed under 1 MB, one pass reading 284,800 manifests for 164 s and 1.09 GB; two more projects
/// were `skippedKeyMissing` every hour. A project whose last `lowYieldStreakToBackOff` passes each
/// completed and freed under `lowYieldFloorBytes` doubles its interval (1 h, 2 h, 4 h … 24 h); a
/// pass whose footprint peak crossed `heavyPeakBytes` counts double. A pass that frees at least the
/// floor, or finds the project holding over `growthFraction` more manifests than the pass before,
/// returns it to the hour. A project whose key is missing waits 6 h, with one notice.
/// Only passes that ran (`completed`, `reportOnly`) count: a busy skip is the busy backoff's
/// business and a refusal says nothing about yield. A `skippedUnchanged` pass (1038) did not look
/// at all and counts for nothing either way.
struct HydrangeaGCProjectSchedule: Sendable, Equatable {
    static let baseInterval: TimeInterval = HydrangeaNode.garbageCollectionInterval
    static let maximumInterval: TimeInterval = 24 * 3600
    static let keyMissingInterval: TimeInterval = 6 * 3600
    static let lowYieldFloorBytes: UInt64 = 1 << 20
    static let lowYieldStreakToBackOff = 3
    static let heavyPeakBytes: UInt64 = 512 << 20
    /// What a heavy low-yield pass adds to the streak (a light one adds 1): two of them back off.
    static let heavyLowYieldWeight = 2
    static let growthFraction = 0.10

    enum Reason: String, Sendable, Equatable {
        case lowYield = "low-yield"
        case resetFreed = "reset:freed"
        case resetGrowth = "reset:growth"
        case keyMissing = "key-missing"
        case resetKey = "reset:key"
    }

    struct Change: Sendable, Equatable {
        var intervalSeconds: TimeInterval
        var reason: Reason

        /// `gc schedule: project=39E59D6F interval=120 min reason=low-yield`
        func line(project: UUID) -> String {
            "gc schedule: project=\(project.uuidString.prefix(8))"
                + " interval=\(Int((intervalSeconds / 60).rounded())) min reason=\(reason.rawValue)"
        }
    }

    /// What one pass tells the schedule.
    struct Observation: Sendable, Equatable {
        var outcome: HydrangeaGCOutcome
        /// Bytes the pass freed (a report-only pass: what it found eligible).
        var bytesFreed: UInt64
        var manifestCount: Int?
        var peakFootprintDeltaBytes: UInt64?
    }

    var intervalSeconds = HydrangeaGCProjectSchedule.baseInterval
    /// Weighted low-yield passes since the interval last moved or the project last yielded.
    var lowYieldScore = 0
    var lastManifestCount: Int?
    var keyMissing = false

    mutating func observe(_ observation: Observation) -> (change: Change?, heavyLowYield: Bool) {
        switch observation.outcome {
        case .skippedKeyMissing:
            keyMissing = true
            lowYieldScore = 0
            let target = max(intervalSeconds, Self.keyMissingInterval)
            guard target != intervalSeconds else { return (nil, false) }
            intervalSeconds = target
            return (Change(intervalSeconds: intervalSeconds, reason: .keyMissing), false)
        case .completed, .reportOnly:
            break
        case .skippedUnchanged:
            // Neither low-yield nor a reset: the pass did not look, so it is no evidence of yield,
            // and the interval stays where the last real pass left it.
            return (nil, false)
        default:
            return (nil, false)
        }

        let previous = intervalSeconds
        let previousCount = lastManifestCount
        if let count = observation.manifestCount { lastManifestCount = count }

        func reset(_ reason: Reason) -> (change: Change?, heavyLowYield: Bool) {
            lowYieldScore = 0
            intervalSeconds = Self.baseInterval
            guard previous != Self.baseInterval else { return (nil, false) }
            return (Change(intervalSeconds: intervalSeconds, reason: reason), false)
        }

        // The project is back in the store's hands: a pass ran, so its key is there again.
        if keyMissing {
            keyMissing = false
            return reset(.resetKey)
        }
        if let count = observation.manifestCount, let previousCount,
           Double(count) > Double(previousCount) * (1 + Self.growthFraction)
        {
            return reset(.resetGrowth)
        }
        if observation.bytesFreed >= Self.lowYieldFloorBytes { return reset(.resetFreed) }

        let heavy = (observation.peakFootprintDeltaBytes ?? 0) > Self.heavyPeakBytes
        lowYieldScore += heavy ? Self.heavyLowYieldWeight : 1
        guard lowYieldScore >= Self.lowYieldStreakToBackOff else { return (nil, heavy) }
        lowYieldScore = 0
        let next = min(Self.maximumInterval, intervalSeconds * 2)
        guard next != intervalSeconds else { return (nil, heavy) }
        intervalSeconds = next
        return (Change(intervalSeconds: next, reason: .lowYield), heavy)
    }
}

private struct HydrangeaLiveMeshDiagnostics: Sendable {
    let mesh: MeshStatus
    let peers: [MeshPeer]
    let graph: MeshGraph
}

private final class HydrangeaLiveMeshDiagnosticsProvider: @unchecked Sendable {
    typealias Snapshot = @Sendable () async -> HydrangeaLiveMeshDiagnostics
    typealias TransferSnapshot = @Sendable () async -> [TransferDiagnostic]

    private let lock = NSLock()
    private var snapshot: Snapshot?
    private var transferSnapshot: TransferSnapshot?

    func install(
        _ snapshot: @escaping Snapshot,
        transferSnapshot: @escaping TransferSnapshot
    ) {
        lock.lock()
        self.snapshot = snapshot
        self.transferSnapshot = transferSnapshot
        lock.unlock()
    }

    func installTransfer(_ transferSnapshot: @escaping TransferSnapshot) {
        lock.lock()
        self.transferSnapshot = transferSnapshot
        lock.unlock()
    }

    func current() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        guard let snapshot else {
            preconditionFailure("Hydrangea live diagnostics provider was not installed")
        }
        return snapshot
    }

    func currentTransfer() -> TransferSnapshot {
        lock.lock()
        defer { lock.unlock() }
        guard let transferSnapshot else {
            preconditionFailure("Hydrangea transfer diagnostics provider was not installed")
        }
        return transferSnapshot
    }
}

/// One structural event emitted by a node-owned subsystem. This is deliberately separate from
/// the app's `MeshDiagnosticsEvent`: the SDK log has its own lifetime and subsystem vocabulary.
public struct HydrangeaDiagnosticsLogEntry: Codable, Sendable, Equatable {
    public enum Subsystem: String, Codable, Sendable, Equatable, CaseIterable {
        case server
        case client
        case durability
        case garbageCollection
    }

    public let timestamp: Date
    public let subsystem: Subsystem
    public let message: String

    public init(timestamp: Date, subsystem: Subsystem, message: String) {
        self.timestamp = timestamp
        self.subsystem = subsystem
        self.message = message
    }
}

/// Process-lifetime, oldest-first node diagnostics ring. The fixed production bound of 500
/// matches the app activity log while keeping the SDK log independently owned and clearable.
final class HydrangeaNodeDiagnosticsLog: @unchecked Sendable {
    static let defaultCapacity = 500

    private let capacity: Int
    private let lock = NSLock()
    private var entries: [HydrangeaDiagnosticsLogEntry] = []

    init(capacity: Int = defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    func append(
        subsystem: HydrangeaDiagnosticsLogEntry.Subsystem,
        message: String,
        at timestamp: Date
    ) {
        lock.lock()
        entries.append(.init(timestamp: timestamp, subsystem: subsystem, message: message))
        if entries.count > capacity {
            entries.removeFirst(entries.count - capacity)
        }
        lock.unlock()
    }

    func append(_ event: HydrangeaNode.Event, at timestamp: Date) {
        switch event {
        case .serverDiagnosticsChanged(let snapshot):
            let message: String
            switch snapshot.state {
            case .off: message = "server down"
            case .starting: message = "server starting"
            case .running: message = "server up"
            }
            append(
                subsystem: .server,
                message: snapshot.lastError.map { "\(message): \($0.message)" } ?? message,
                at: timestamp)
        case .clientDiagnosticsChanged(let snapshot):
            let message: String
            switch snapshot.state {
            case .off: message = "client disconnected"
            case .starting: message = "client connecting"
            case .running: message = "client connected; peers=\(snapshot.peerCount)"
            }
            append(
                subsystem: .client,
                message: snapshot.lastError.map { "\(message): \($0.message)" } ?? message,
                at: timestamp)
        case .peersChanged(let snapshot):
            append(
                subsystem: .client,
                message: "peer connections changed; connected="
                    + "\(snapshot.peers.filter(\.connected).count); total=\(snapshot.peers.count)",
                at: timestamp)
        case .durabilityDiagnosticsChanged(let snapshot):
            let message: String
            if let error = snapshot.lastError {
                message = "durability failed: \(error.message)"
            } else if snapshot.lastTickAt != nil {
                message = "durability pass completed"
            } else {
                message = "durability \(snapshot.state.rawValue)"
            }
            append(subsystem: .durability, message: message, at: timestamp)
        default:
            break
        }
    }

    func snapshot() -> [HydrangeaDiagnosticsLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }
}

private final class HydrangeaDiagnosticsNodeProvider: @unchecked Sendable {
    typealias ProjectNameProvider = @Sendable (UUID) async -> String?

    private let lock = NSLock()
    private var projectNameProvider: ProjectNameProvider?
    private var diagnosticsLog: HydrangeaNodeDiagnosticsLog?

    func install(
        projectNameProvider: @escaping ProjectNameProvider,
        diagnosticsLog: HydrangeaNodeDiagnosticsLog
    ) {
        lock.lock()
        self.projectNameProvider = projectNameProvider
        self.diagnosticsLog = diagnosticsLog
        lock.unlock()
    }

    private func installedProjectNameProvider() -> ProjectNameProvider? {
        lock.lock()
        defer { lock.unlock() }
        return projectNameProvider
    }

    func projectName(for projectUUID: UUID) async -> String? {
        guard let provider = installedProjectNameProvider() else { return nil }
        return await provider(projectUUID)
    }

    func logSnapshot() -> [HydrangeaDiagnosticsLogEntry] {
        lock.lock()
        let log = diagnosticsLog
        lock.unlock()
        return log?.snapshot() ?? []
    }

    func clearLog() {
        lock.lock()
        let log = diagnosticsLog
        lock.unlock()
        log?.clear()
    }
}

/// The latest published server snapshot, behind a lock so the node publishes it synchronously.
private final class HydrangeaServerSnapshotCell: @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: HydrangeaServerDiagnostics

    init(_ snapshot: HydrangeaServerDiagnostics) {
        self.snapshot = snapshot
    }

    var value: HydrangeaServerDiagnostics {
        get {
            lock.lock(); defer { lock.unlock() }
            return snapshot
        }
        set {
            lock.lock(); defer { lock.unlock() }
            snapshot = newValue
        }
    }
}

/// Actor-backed read-only diagnostics facade for independently observable server, client, and
/// durability lifecycles plus operation-shaped store reads.
public actor HydrangeaDiagnostics {
    private nonisolated let nodeProvider = HydrangeaDiagnosticsNodeProvider()
    /// Written by the node in the actor turn that decides a publication, never across a hop, so
    /// a later publication can never be overtaken by an earlier one.
    private nonisolated let serverCell: HydrangeaServerSnapshotCell
    private var server: HydrangeaServerDiagnostics { serverCell.value }
    private var client: HydrangeaClientDiagnostics
    private var durability: HydrangeaDurabilityDiagnostics
    private var garbageCollection: HydrangeaGarbageCollectionDiagnostics
    private var durabilityPeers: [String] = []
    private let durabilityRuntimeBox: HydrangeaDurabilityRuntimeBox
    private let persistenceCoordinator: HydrangeaPersistenceCoordinator
    private let dispatchStore: (any MeshDispatchPersisting)?
    private let sessionDiagnosticsProvider: (any HydrangeaSessionDiagnosticsProviding)?
    private let hostObservation: any HydrangeaHostObservationDelegate
    private nonisolated let liveMeshProvider = HydrangeaLiveMeshDiagnosticsProvider()
    private var summaryMeshSnapshotProvider: (@Sendable () async -> MeshStatus)?
    private var summaryStoreSnapshotProvider:
        (@Sendable () async -> HydrangeaStoreSnapshot?)?

    init(
        initialSnapshot: HydrangeaServerDiagnostics,
        initialClientSnapshot: HydrangeaClientDiagnostics,
        initialDurabilitySnapshot: HydrangeaDurabilityDiagnostics,
        initialGarbageCollectionSnapshot: HydrangeaGarbageCollectionDiagnostics,
        durabilityRuntimeBox: HydrangeaDurabilityRuntimeBox,
        persistenceCoordinator: HydrangeaPersistenceCoordinator,
        dispatchStore: (any MeshDispatchPersisting)?,
        sessionDiagnosticsProvider: (any HydrangeaSessionDiagnosticsProviding)?,
        hostObservation: any HydrangeaHostObservationDelegate
    ) {
        self.serverCell = HydrangeaServerSnapshotCell(initialSnapshot)
        self.client = initialClientSnapshot
        self.durability = initialDurabilitySnapshot
        self.garbageCollection = initialGarbageCollectionSnapshot
        self.durabilityRuntimeBox = durabilityRuntimeBox
        self.persistenceCoordinator = persistenceCoordinator
        self.dispatchStore = dispatchStore
        self.sessionDiagnosticsProvider = sessionDiagnosticsProvider
        self.hostObservation = hostObservation
    }

    fileprivate nonisolated func installLiveMeshProvider(
        _ snapshot: @escaping HydrangeaLiveMeshDiagnosticsProvider.Snapshot,
        transferSnapshot: @escaping HydrangeaLiveMeshDiagnosticsProvider.TransferSnapshot
    ) {
        liveMeshProvider.install(snapshot, transferSnapshot: transferSnapshot)
    }

    nonisolated func installTransferDiagnosticsProvider(
        _ snapshot: @escaping @Sendable () async -> [TransferDiagnostic]
    ) {
        liveMeshProvider.installTransfer(snapshot)
    }

    private func liveMeshSnapshot() async -> HydrangeaLiveMeshDiagnostics {
        await liveMeshProvider.current()()
    }

    func installSummarySnapshotProviders(
        mesh: @escaping @Sendable () async -> MeshStatus,
        store: @escaping @Sendable () async -> HydrangeaStoreSnapshot?
    ) {
        summaryMeshSnapshotProvider = mesh
        summaryStoreSnapshotProvider = store
    }

    public var mesh: MeshStatus {
        get async { await liveMeshSnapshot().mesh }
    }

    public var selfHost: HostInfo {
        get async { await hostObservation.hostSnapshot().hostInfo }
    }

    public var peers: [MeshPeer] {
        get async { await liveMeshSnapshot().peers }
    }

    public var graph: MeshGraph {
        get async { await liveMeshSnapshot().graph }
    }

    public func serverSnapshot() -> HydrangeaServerDiagnostics {
        server
    }

    /// Fleet readiness for the gates ahead of a raised crypto floor (SDK design §7.1.1, §7.4).
    /// A convenience over `serverSnapshot().fleetGate` so a caller that wants only the gate does
    /// not carry the whole snapshot across the actor hop.
    public func fleetGateSummary() -> HydrangeaFleetGateSummary {
        server.fleetGate
    }

    public func clientSnapshot() -> HydrangeaClientDiagnostics {
        client
    }

    public func durabilitySnapshot() -> HydrangeaDurabilityDiagnostics { durability }

    public func garbageCollectionSnapshot() -> HydrangeaGarbageCollectionDiagnostics {
        garbageCollection
    }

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

    nonisolated func installNodeProvider(
        projectName: @escaping @Sendable (UUID) async -> String?,
        diagnosticsLog: HydrangeaNodeDiagnosticsLog
    ) {
        nodeProvider.install(
            projectNameProvider: projectName,
            diagnosticsLog: diagnosticsLog)
    }

    public func projectName(for projectUUID: UUID) async -> String? {
        guard let displayName = await nodeProvider.projectName(for: projectUUID),
              !displayName.isEmpty
        else { return nil }
        return displayName
    }

    public func logSnapshot() -> [HydrangeaDiagnosticsLogEntry] {
        nodeProvider.logSnapshot()
    }

    public func clearLog() {
        nodeProvider.clearLog()
    }

    public func lockFold(projectUUID: UUID) async -> HydrangeaLockFold? {
        await durabilityRuntimeBox.withRuntime { runtime in
            await runtime.lockFold(projectUUID: projectUUID)
        } ?? nil
    }

    /// Whether this observer has applied every content head guarding a published lock release.
    /// Exposed with the fold so UI projections never mistake publication for local observability.
    public func lockFenceSatisfied(
        _ heads: [HydrangeaHead], projectRoots: [UUID: String]
    ) async -> Bool {
        await durabilityRuntimeBox.withRuntime { runtime in
            await runtime.lockFenceSatisfied(heads, projectRoots: projectRoots)
        } ?? false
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

    public func transferDiagnostics() async -> [TransferDiagnostic] {
        await liveMeshProvider.currentTransfer()()
    }

    public func summary() async -> HydrangeaHealthSummary {
        let mesh: MeshStatus
        if let summaryMeshSnapshotProvider {
            mesh = await summaryMeshSnapshotProvider()
        } else {
            mesh = await liveMeshSnapshot().mesh
        }
        let store: HydrangeaStoreSnapshot?
        if let summaryStoreSnapshotProvider {
            store = await summaryStoreSnapshotProvider()
        } else {
            let peers = durabilityPeers
            store = await durabilityRuntimeBox.withRuntime { runtime in
                await runtime.storeSnapshot(peers: peers)
            }
        }
        return HydrangeaHealthSummary(
            meshState: mesh.state,
            activeTransports: mesh.activeTransports,
            connectedPeerCount: mesh.connectedPeerCount,
            totalPeerCount: mesh.totalPeerCount,
            connectedControllerCount: mesh.connectedControllerCount,
            pairedDeviceCount: mesh.pairedDeviceCount,
            blockedProjectCount: store?.blocked.count ?? 0,
            missingKeyProjectCount: store?.projects.filter(\.keyMissing).count ?? 0,
            quarantinedItemCount: store?.totalQuarantined ?? 0,
            storeAvailable: store != nil,
            isStoreEmpty: store?.projects.isEmpty ?? false,
            emptyProjectCount: store?.projects.filter { $0.usage.shardCount == 0 }.count ?? 0,
            projectCount: store?.projects.count ?? 0,
            shardCount: store?.totalShards ?? 0,
            overCap: store?.overCap ?? false,
            diskCapDeclinedProjectCount: store?.declinedForCap.count ?? 0,
            diskPressure: store?.diskPressure ?? false,
            evictionHistoryUnreadable: store?.evictionHistoryUnreadable ?? false)
    }

    nonisolated func replaceServerSnapshot(_ snapshot: HydrangeaServerDiagnostics) {
        serverCell.value = snapshot
    }

    func replaceClientSnapshot(_ snapshot: HydrangeaClientDiagnostics) {
        client = snapshot
    }

    func replaceDurabilitySnapshot(_ snapshot: HydrangeaDurabilityDiagnostics) {
        durability = snapshot
    }

    func replaceGarbageCollectionSnapshot(
        _ snapshot: HydrangeaGarbageCollectionDiagnostics
    ) {
        garbageCollection = snapshot
    }

    func replaceDurabilityPeers(_ peers: [String]) {
        durabilityPeers = peers
    }
}

extension HydrangeaNode {
    nonisolated func installLiveDiagnosticsProvider(
        transferSnapshot: @escaping @Sendable () async -> [TransferDiagnostic]
    ) {
        diagnostics.installLiveMeshProvider { [weak self] in
            guard let self else {
                return HydrangeaLiveMeshDiagnostics(
                    mesh: MeshStatus(
                        state: .off,
                        enabledTransports: [],
                        activeTransports: [],
                        transportRows: [],
                        connectedPeerCount: 0,
                        totalPeerCount: 0,
                        connectedControllerCount: 0,
                        pairedDeviceCount: 0),
                    peers: [],
                    graph: MeshGraph())
            }
            return await self.liveMeshDiagnosticsSnapshot()
        } transferSnapshot: {
            await transferSnapshot()
        }
    }

    private func liveMeshDiagnosticsSnapshot() async -> HydrangeaLiveMeshDiagnostics {
        let peers = (peerSnapshot?.peers ?? []).sorted { $0.deviceID < $1.deviceID }
        let hostSnapshot = await delegates.hostObservation.hostSnapshot()
        let inbound: Set<String>
        if let server = currentCommittedServer() {
            inbound = await server.host.connectedDeviceIDs()
        } else {
            inbound = []
        }
        let devices = pairedDeviceSnapshot.map {
            MeshGraphDevice(
                deviceID: $0.deviceID,
                label: $0.label,
                kind: $0.kind,
                lastSeenAt: $0.lastSeenAt)
        }
        let graphPeers = peers.map {
            MeshGraphPeer(
                deviceID: $0.deviceID,
                label: $0.label,
                kind: $0.kind,
                connected: $0.connected,
                transport: $0.transport,
                remotePeers: $0.remotePeers,
                canReceiveSessionTransfer: $0.canReceiveSessionTransfer,
                lastError: $0.lastError)
        }
        let peerByID = Dictionary(
            peers.map { ($0.deviceID, $0) }, uniquingKeysWith: { first, _ in first })
        let deviceByID = Dictionary(
            pairedDeviceSnapshot.map { ($0.deviceID, $0) },
            uniquingKeysWith: { first, _ in first })
        let presenceByHost = runnerPresenceByHost
        let graph = MeshGraph.build(
            selfID: hostSnapshot.hostInfo.hostID,
            selfName: hostSnapshot.hostInfo.hostName,
            peers: graphPeers,
            presenceByHost: presenceByHost,
            devices: devices,
            inbound: inbound,
            hostLabel: { hostID in
                if hostID == hostSnapshot.hostInfo.hostID {
                    return hostSnapshot.hostInfo.hostName
                }
                if let label = peerByID[hostID]?.label, !label.isEmpty { return label }
                if let name = presenceByHost[hostID]?.hostName, !name.isEmpty { return name }
                if let label = deviceByID[hostID]?.label, !label.isEmpty { return label }
                return String(hostID.prefix(8))
            })
        // Controllers are the user's own phones and member devices that do not own sessions; a
        // guest is never counted as one, whatever kind it declares (tenancy plan §7.1.2 table F).
        let controllerIDs = Set(
            pairedDeviceSnapshot.filter { !$0.kind.canOwnSessions && !$0.isGuest }
                .map(\.deviceID))
        let mesh = MeshStatus(
            state: diagnosticState,
            enabledTransports: configuration.transports.enabled,
            activeTransports: diagnosticActiveTransports,
            transportRows: diagnosticRows,
            connectedPeerCount: MeshStatus.connectedPeerUnionCount(
                inboundConnectedDeviceIDs: inbound, meshPeers: peers),
            totalPeerCount: peers.count,
            connectedControllerCount: inbound.intersection(controllerIDs).count,
            pairedDeviceCount: pairedDeviceSnapshot.count)
        return HydrangeaLiveMeshDiagnostics(mesh: mesh, peers: peers, graph: graph)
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
        lastError: HydrangeaNodeFailure?,
        offReason: String? = nil
    ) async {
        publishServerDiagnosticsNow(
            state: state,
            activeTransports: activeTransports,
            rows: rows,
            lastError: lastError,
            offReason: offReason)
    }

    /// Publishes in the caller's actor turn: the snapshot and its event are out before this
    /// returns, so a publication is never reordered behind a later one. Returns what actually
    /// went out (see `publishCurrentServerDiagnosticsNow`).
    @discardableResult
    func publishServerDiagnosticsNow(
        state: HydrangeaServerState,
        activeTransports: Set<ListenerTransport>,
        rows: [HydrangeaTransportHealthRow],
        lastError: HydrangeaNodeFailure?,
        offReason: String? = nil
    ) -> HydrangeaServerPublicationOutcome {
        diagnosticState = state
        diagnosticActiveTransports = activeTransports
        diagnosticRows = rows
        diagnosticLastError = lastError
        // An off with no stated reason shows its error, if it has one.
        diagnosticOffReason = state == .off ? (offReason ?? lastError?.message) : nil
        return publishCurrentServerDiagnosticsNow()
    }

    func publishCurrentServerDiagnostics() async {
        publishCurrentServerDiagnosticsNow()
    }

    /// The choke point every server publication passes. The committed generation's permit
    /// check, the snapshot store and the event yield run as one critical section under the
    /// coordinator's serving revision, the lock every revocation takes. A revocation therefore
    /// lands wholly before this publication (and turns `.running` into `.off` with its reason,
    /// even in the hop before the failure's handler reaches this node) or wholly after it.
    /// Nothing in the section awaits or calls out: the cell store and the stream yield are
    /// non-blocking.
    @discardableResult
    func publishCurrentServerDiagnosticsNow() -> HydrangeaServerPublicationOutcome {
        persistenceCoordinator.servingRevision.withCurrent { current in
            var outcome = HydrangeaServerPublicationOutcome.published
            if diagnosticState == .running, let committed = committedServer,
               let revocation = current.revocation(of: committed.permit)
            {
                markServingRevoked(revocation)
                outcome = .revoked(revocation)
            }
            let snapshot = HydrangeaServerDiagnostics(
                state: diagnosticState,
                enabledTransports: configuration.transports.enabled,
                activeTransports: diagnosticActiveTransports,
                transportRows: diagnosticRows,
                lastError: diagnosticLastError,
                pairedDevices: pairedDeviceSnapshot,
                pairingWindow: pairingWindowSnapshot,
                offReason: diagnosticOffReason,
                lastTeardownReason: diagnosticLastTeardownReason,
                lastTeardownAt: diagnosticLastTeardownAt,
                recoveryAttempts: serverRecovery?.attempts ?? 0,
                recoveringSources: recoveringSourcesForPublication,
                desiredRunning: desiredRunning)
            diagnostics.replaceServerSnapshot(snapshot)
            eventsContinuation.yield(.serverDiagnosticsChanged(snapshot))
            return outcome
        }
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
