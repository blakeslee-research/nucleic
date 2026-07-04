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

/// What a connecting client advertises about itself in `Hello` (mesh P4). `mesh` is a feature
/// level (0 = pre-mesh); a host only pushes mesh-only `HostMsg`s to a client that advertised
/// `mesh >= 1`. Optional on the wire, so an old client that omits it reads as pre-mesh.
public struct WireClientCapabilities: Sendable, Codable, Equatable {
    public let mesh: Int
    public let canHost: Bool
    public let canRunAgents: Bool

    public init(mesh: Int = 0, canHost: Bool = false, canRunAgents: Bool = false) {
        self.mesh = mesh
        self.canHost = canHost
        self.canRunAgents = canRunAgents
    }

    private enum CodingKeys: String, CodingKey { case mesh, canHost, canRunAgents }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.mesh = try c.decodeIfPresent(Int.self, forKey: .mesh) ?? 0
        self.canHost = try c.decodeIfPresent(Bool.self, forKey: .canHost) ?? false
        self.canRunAgents = try c.decodeIfPresent(Bool.self, forKey: .canRunAgents) ?? false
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
