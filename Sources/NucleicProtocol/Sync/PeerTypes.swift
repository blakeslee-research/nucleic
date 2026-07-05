import Foundation

/// What kind of device a mesh peer is (mesh P4). Raw-string-backed for forward compatibility:
/// a future kind decodes to its raw value rather than throwing, so an old build never fails to
/// read a newer peer record. A cloud `nucleicd` host slots in as `.cloud` with zero new mechanism.
public struct PeerKind: RawRepresentable, Sendable, Codable, Equatable, Hashable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let mac = PeerKind(rawValue: "mac")
    public static let iphone = PeerKind(rawValue: "iphone")
    public static let cloud = PeerKind(rawValue: "cloud")

    /// Whether this kind can own sessions / accept transfers (Mac and cloud, not a phone).
    public var canOwnSessions: Bool { self == .mac || self == .cloud }
}

/// What a peer can *do*, orthogonal to what it's *allowed* (`DeviceScope`). All fields decode with
/// a `false` default so a record from a build that predates a capability reads cleanly.
public struct PeerCapabilities: Sendable, Codable, Equatable, Hashable {
    /// Accepts inbound sync connections (a Mac host, a cloud host).
    public var canHost: Bool
    /// Owns `SessionController`s / runs agents locally (Mac, cloud — not a phone).
    public var canRunAgents: Bool

    public init(canHost: Bool = false, canRunAgents: Bool = false) {
        self.canHost = canHost
        self.canRunAgents = canRunAgents
    }

    public static let none = PeerCapabilities()
    public static let hostAndAgents = PeerCapabilities(canHost: true, canRunAgents: true)

    private enum CodingKeys: String, CodingKey { case canHost, canRunAgents }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.canHost = try c.decodeIfPresent(Bool.self, forKey: .canHost) ?? false
        self.canRunAgents = try c.decodeIfPresent(Bool.self, forKey: .canRunAgents) ?? false
    }
}

/// Where a mesh peer can be dialed (mesh P4). Rides optionally in `Hello` (the client's own
/// addresses) and `Welcome` (the host's), and is persisted per peer so a Mac can dial a sibling
/// Mac later without a fresh pairing QR. Every field is optional — a peer advertises only the
/// paths it actually has (no LAN listener → no `lanHint`), and a record from a build that
/// predates a field reads it as nil.
public struct PeerAddresses: Sendable, Codable, Equatable, Hashable {
    /// Last-known LAN endpoint as "host:port". The port is the OS-assigned listener port, so
    /// this hint goes stale across restarts — fresh values arrive on every connect.
    public var lanHint: String?
    /// The peer's tailnet IP (v4 preferred). The sync port on a tailnet is fixed
    /// (`SyncTransportSetting.tailnetPort`), so the host alone is enough to dial.
    public var tailnet: String?
    /// The peer's relay room (hex SHA-256 of its static key — same string as its `HostID`).
    /// Populated once the relay data path ships (mesh P2 deploy-gated).
    public var relayRoomID: String?
    /// When these addresses were computed, so a reader can prefer the freshest record.
    public var updatedAt: Date?

    public init(
        lanHint: String? = nil, tailnet: String? = nil,
        relayRoomID: String? = nil, updatedAt: Date? = nil
    ) {
        self.lanHint = lanHint
        self.tailnet = tailnet
        self.relayRoomID = relayRoomID
        self.updatedAt = updatedAt
    }

    /// Whether there is anything here to dial.
    public var isEmpty: Bool { lanHint == nil && tailnet == nil && relayRoomID == nil }

    private enum CodingKeys: String, CodingKey { case lanHint, tailnet, relayRoomID, updatedAt }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.lanHint = try c.decodeIfPresent(String.self, forKey: .lanHint)
        self.tailnet = try c.decodeIfPresent(String.self, forKey: .tailnet)
        self.relayRoomID = try c.decodeIfPresent(String.self, forKey: .relayRoomID)
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt)
    }
}

/// What a connecting client advertises about itself in `Hello` (mesh P4). `mesh` is a feature
/// level (0 = pre-mesh); a host only pushes mesh-only `HostMsg`s to a client that advertised
/// `mesh >= 1`. Optional on the wire, so an old client that omits it reads as pre-mesh.
public struct WireClientCapabilities: Sendable, Codable, Equatable {
    public let mesh: Int
    public let canHost: Bool
    public let canRunAgents: Bool
    /// Whether this device speaks mesh roster gossip (`meshRoster` in both directions) — it
    /// pushes its own roster and merges what the host pushes. Gates the host's `HostMsg.meshRoster`
    /// exactly like `WireCapabilities.canListPeers` gates `peerList`. Omitted ⇒ `false`, so an
    /// older device that only knows the display-only `listPeers` path is left on it.
    public let canSyncRoster: Bool

    public init(
        mesh: Int = 0, canHost: Bool = false, canRunAgents: Bool = false,
        canSyncRoster: Bool = false
    ) {
        self.mesh = mesh
        self.canHost = canHost
        self.canRunAgents = canRunAgents
        self.canSyncRoster = canSyncRoster
    }

    private enum CodingKeys: String, CodingKey { case mesh, canHost, canRunAgents, canSyncRoster }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.mesh = try c.decodeIfPresent(Int.self, forKey: .mesh) ?? 0
        self.canHost = try c.decodeIfPresent(Bool.self, forKey: .canHost) ?? false
        self.canRunAgents = try c.decodeIfPresent(Bool.self, forKey: .canRunAgents) ?? false
        self.canSyncRoster = try c.decodeIfPresent(Bool.self, forKey: .canSyncRoster) ?? false
    }
}

/// One peer as reported by a host in answer to `ClientMsg.listPeers` (mesh P4). Powers the mesh
/// device list in Settings and the session-transfer destination picker (which Macs are reachable
/// right now to receive a session).
public struct PeerSummary: Sendable, Codable, Equatable {
    public let deviceID: String
    public let label: String
    public let kind: PeerKind
    public let capabilities: PeerCapabilities
    /// Whether this peer currently has a live connection to the reporting host.
    public let online: Bool
    public let lastSeenAt: Date?

    public init(
        deviceID: String, label: String, kind: PeerKind,
        capabilities: PeerCapabilities = .none, online: Bool = false, lastSeenAt: Date? = nil
    ) {
        self.deviceID = deviceID
        self.label = label
        self.kind = kind
        self.capabilities = capabilities
        self.online = online
        self.lastSeenAt = lastSeenAt
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID, label, kind, capabilities, online, lastSeenAt
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.deviceID = try c.decode(String.self, forKey: .deviceID)
        self.label = try c.decode(String.self, forKey: .label)
        self.kind = try c.decodeIfPresent(PeerKind.self, forKey: .kind) ?? .iphone
        self.capabilities = try c.decodeIfPresent(PeerCapabilities.self, forKey: .capabilities) ?? .none
        self.online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? false
        self.lastSeenAt = try c.decodeIfPresent(Date.self, forKey: .lastSeenAt)
    }
}
