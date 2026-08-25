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

        public init(channel: ReleaseChannel, cryptoFloor: Gate, decodeGate: Gate) {
            self.channel = channel
            self.cryptoFloor = cryptoFloor
            self.decodeGate = decodeGate
        }
    }

    /// §7.4 step 5 — can every device that *holds sealed shards* open a v2 blob?
    public let cryptoFloor: Gate
    /// §7.4 step 2 — can every device that participates in the wire *decode* both dialects?
    public let decodeGate: Gate
    /// Per-channel breakdown, sorted by `ReleaseChannel.rawValue`. An array rather than a
    /// dictionary on purpose: a `[ReleaseChannel: Gate]` does not encode as a JSON object (Swift
    /// emits alternating key/value arrays for non-`CodingKeyRepresentable` keys) and its ordering
    /// is not deterministic, which this file's `encode` otherwise takes care to guarantee.
    public let byChannel: [ChannelGate]
    /// Devices whose channel was never observed, so the per-channel rows are known to be partial.
    public let unknownChannel: Int

    public init(
        cryptoFloor: Gate, decodeGate: Gate,
        byChannel: [ChannelGate], unknownChannel: Int
    ) {
        self.cryptoFloor = cryptoFloor
        self.decodeGate = decodeGate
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
    public init(pairedDevices: [HydrangeaPairedDevice]) {
        self.init(rows: pairedDevices.map(Row.init))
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

    public init(rows: [Row]) {
        self.cryptoFloor = Gate.cryptoFloor(over: rows.filter { $0.kind.canOwnSessions })
        self.decodeGate = Gate.decode(over: rows)
        self.byChannel = Dictionary(grouping: rows.compactMap { row in
            row.observation?.channel.map { (channel: $0, row: row) }
        }, by: { $0.channel })
            .sorted { $0.key.rawValue < $1.key.rawValue }
            .map { channel, pairs in
                let scoped = pairs.map(\.row)
                return ChannelGate(
                    channel: channel,
                    cryptoFloor: Gate.cryptoFloor(over: scoped.filter { $0.kind.canOwnSessions }),
                    decodeGate: Gate.decode(over: scoped))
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
    public var mode: HydrangeaGCMode
    public var intervalSeconds: TimeInterval
    public var lastAttemptAt: Date?
    public var lastCompletedAt: Date?
    public var projects: [HydrangeaGCProjectReport]

    public init(
        mode: HydrangeaGCMode,
        intervalSeconds: TimeInterval,
        lastAttemptAt: Date? = nil,
        lastCompletedAt: Date? = nil,
        projects: [HydrangeaGCProjectReport] = []
    ) {
        self.mode = mode
        self.intervalSeconds = intervalSeconds
        self.lastAttemptAt = lastAttemptAt
        self.lastCompletedAt = lastCompletedAt
        self.projects = projects.sorted { $0.projectUUID.uuidString < $1.projectUUID.uuidString }
    }

    private enum CodingKeys: String, CodingKey {
        case mode, intervalSeconds, lastAttemptAt, lastCompletedAt, projects
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            mode: try container.decode(HydrangeaGCMode.self, forKey: .mode),
            intervalSeconds: try container.decode(TimeInterval.self, forKey: .intervalSeconds),
            lastAttemptAt: try container.decodeIfPresent(Date.self, forKey: .lastAttemptAt),
            lastCompletedAt: try container.decodeIfPresent(Date.self, forKey: .lastCompletedAt),
            projects: try container.decode([HydrangeaGCProjectReport].self, forKey: .projects))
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
    }
}

struct HydrangeaGarbageCollectionScheduleState {
    var startedAt: Date?
    var firstEligibleAt: Date?
    var lastAttemptByProject: [UUID: Date] = [:]
    var lastConsideredProjectUUID: UUID?
    var reportsByProject: [UUID: HydrangeaGCProjectReport] = [:]
    var diagnosticLastAttemptAt: Date?
    var diagnosticLastCompletedAt: Date?
}

/// Actor-backed read-only diagnostics facade for independently observable server, client, and
/// durability lifecycles plus operation-shaped store reads.
public actor HydrangeaDiagnostics {
    private var server: HydrangeaServerDiagnostics
    private var client: HydrangeaClientDiagnostics
    private var durability: HydrangeaDurabilityDiagnostics
    private var garbageCollection: HydrangeaGarbageCollectionDiagnostics
    private var durabilityPeers: [String] = []
    private let durabilityRuntimeBox: HydrangeaDurabilityRuntimeBox
    private let persistenceCoordinator: HydrangeaPersistenceCoordinator
    private let dispatchStore: (any MeshDispatchPersisting)?
    private let sessionDiagnosticsProvider: (any HydrangeaSessionDiagnosticsProviding)?

    init(
        initialSnapshot: HydrangeaServerDiagnostics,
        initialClientSnapshot: HydrangeaClientDiagnostics,
        initialDurabilitySnapshot: HydrangeaDurabilityDiagnostics,
        initialGarbageCollectionSnapshot: HydrangeaGarbageCollectionDiagnostics,
        durabilityRuntimeBox: HydrangeaDurabilityRuntimeBox,
        persistenceCoordinator: HydrangeaPersistenceCoordinator,
        dispatchStore: (any MeshDispatchPersisting)?,
        sessionDiagnosticsProvider: (any HydrangeaSessionDiagnosticsProviding)?
    ) {
        self.server = initialSnapshot
        self.client = initialClientSnapshot
        self.durability = initialDurabilitySnapshot
        self.garbageCollection = initialGarbageCollectionSnapshot
        self.durabilityRuntimeBox = durabilityRuntimeBox
        self.persistenceCoordinator = persistenceCoordinator
        self.dispatchStore = dispatchStore
        self.sessionDiagnosticsProvider = sessionDiagnosticsProvider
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
