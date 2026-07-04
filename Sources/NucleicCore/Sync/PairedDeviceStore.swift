import Foundation
import NucleicProtocol

/// A device the user has paired (SYNC §4.2). The host pins `staticPublicKey` at pairing and
/// checks it on every reconnect; revoking a device removes the row so its next handshake
/// fails `.unauthorized`.
public struct PairedDevice: Sendable, Codable, Equatable {
    public let deviceID: String
    public var label: String
    public var staticPublicKey: Data
    public var scope: DeviceScope
    public var pushToken: String?
    public var pairedAt: Date
    public var lastSeenAt: Date?
    /// What kind of device this is (mesh P4). Defaults to `.iphone` — every pin written before
    /// the field existed is a phone — so existing JSON stores load unchanged.
    public var kind: PeerKind
    /// What the peer can do (host / run agents). Defaults to none for pre-mesh pins.
    public var capabilities: PeerCapabilities
    /// Where this peer can be dialed (mesh P4) — refreshed from `Hello.addresses` on every
    /// connect and by `ClientMsg.addressUpdate`. A Mac uses these (plus the pinned static key)
    /// to dial a sibling Mac back without a new pairing QR. Nil for phones and pre-mesh pins.
    public var addresses: PeerAddresses?

    public init(
        deviceID: String, label: String, staticPublicKey: Data,
        scope: DeviceScope = .approve, pushToken: String? = nil,
        pairedAt: Date, lastSeenAt: Date? = nil,
        kind: PeerKind = .iphone, capabilities: PeerCapabilities = .none,
        addresses: PeerAddresses? = nil
    ) {
        self.deviceID = deviceID
        self.label = label
        self.staticPublicKey = staticPublicKey
        self.scope = scope
        self.pushToken = pushToken
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
        self.kind = kind
        self.capabilities = capabilities
        self.addresses = addresses
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID, label, staticPublicKey, scope, pushToken, pairedAt, lastSeenAt
        case kind, capabilities, addresses
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.deviceID = try c.decode(String.self, forKey: .deviceID)
        self.label = try c.decode(String.self, forKey: .label)
        self.staticPublicKey = try c.decode(Data.self, forKey: .staticPublicKey)
        self.scope = try c.decode(DeviceScope.self, forKey: .scope)
        self.pushToken = try c.decodeIfPresent(String.self, forKey: .pushToken)
        self.pairedAt = try c.decode(Date.self, forKey: .pairedAt)
        self.lastSeenAt = try c.decodeIfPresent(Date.self, forKey: .lastSeenAt)
        // Mesh P4 — pins from before these fields default to an iPhone with no capabilities.
        self.kind = try c.decodeIfPresent(PeerKind.self, forKey: .kind) ?? .iphone
        self.capabilities = try c.decodeIfPresent(PeerCapabilities.self, forKey: .capabilities) ?? .none
        self.addresses = try c.decodeIfPresent(PeerAddresses.self, forKey: .addresses)
    }
}

public protocol PairedDeviceStore: Sendable {
    func device(_ id: String) async -> PairedDevice?
    func all() async -> [PairedDevice]
    func upsert(_ device: PairedDevice) async
    func remove(_ id: String) async
}

/// Default store. The app can persist these (GRDB) later; held in memory for now so pairing
/// works without a schema migration, and so tests are hermetic.
public actor InMemoryPairedDeviceStore: PairedDeviceStore {
    private var devices: [String: PairedDevice] = [:]

    public init(seed: [PairedDevice] = []) {
        for d in seed { devices[d.deviceID] = d }
    }

    public func device(_ id: String) async -> PairedDevice? { devices[id] }
    public func all() async -> [PairedDevice] { Array(devices.values) }
    public func upsert(_ device: PairedDevice) async { devices[device.deviceID] = device }
    public func remove(_ id: String) async { devices[id] = nil }
}
