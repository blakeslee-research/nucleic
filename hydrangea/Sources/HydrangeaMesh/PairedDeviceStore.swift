import Foundation
import HydrangeaProtocol

/// A device the user has paired (SYNC §4.2). The host pins `staticPublicKey` at pairing and
/// checks it on every reconnect; revoking a device removes the row so its next handshake
/// fails `.unauthorized`.
public struct PairedDevice: Sendable, Codable, Equatable {
    public let deviceID: String
    public var label: String
    public var staticPublicKey: Data
    /// Durable Ed25519 pin used only to verify short-lived rendezvous routing hints.
    public var signingPublicKey: Data?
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
    /// The relay membership token this *peer* issued us — pushed as `HostMsg.relayMembership` on
    /// every connect. It admits us to the peer's stable relay room (its permanent identity), so a
    /// sibling Mac stays dialable over the relay after its LAN port churns on relaunch/update — the
    /// port-independent fallback that heals a mesh no live LAN connection could bootstrap. Paired
    /// with `PeerAddresses.relayRoomID`; nil until the peer pushes one (or the relay is off).
    public var relayMembershipToken: String?
    /// A dev/self-host relay base-URL override the peer's membership was minted against; nil ⇒ the
    /// production relay. Mirrors `WireRelayMembership.url`.
    public var relayURL: String?
    /// What this peer's handshakes have said about its Hydrangea wire readiness (SDK design
    /// §7.1.1, §7.4 steps 2/5) — refreshed from `Hello.clientCaps` on an inbound connect and from
    /// `Welcome.capabilities` on an outbound one, always through `PeerWireObservation.merge`. Kept
    /// here rather than recomputed per connection so the fleet gate survives a restart and still
    /// counts a device that is currently offline, which is the whole point: the device most likely
    /// to be missed is the one that has been in a drawer for a month. Nil ⇒ no handshake since the
    /// field shipped.
    public var wireObservation: PeerWireObservation?
    /// Member or guest (tenancy plan §3.4). Nil means member, which is how every pin written
    /// before the field reads; nil is also left out of the stored JSON, so existing rows are
    /// unchanged. Anything that is not exactly `.member` counts as a guest (`isGuest`).
    public var trust: DeviceTrust?
    /// A guest's signed grant (§3.3), verified before it was stored. Nil for a member, and for a
    /// guest that is still awaiting confirmation (pinned grantless by roster rule 7).
    public var grant: GuestGrant?

    public init(
        deviceID: String, label: String, staticPublicKey: Data,
        signingPublicKey: Data? = nil,
        scope: DeviceScope = .approve, pushToken: String? = nil,
        pairedAt: Date, lastSeenAt: Date? = nil,
        kind: PeerKind = .iphone, capabilities: PeerCapabilities = .none,
        addresses: PeerAddresses? = nil,
        relayMembershipToken: String? = nil, relayURL: String? = nil,
        wireObservation: PeerWireObservation? = nil,
        trust: DeviceTrust? = nil, grant: GuestGrant? = nil
    ) {
        self.deviceID = deviceID
        self.label = label
        self.staticPublicKey = staticPublicKey
        self.signingPublicKey = signingPublicKey
        self.scope = scope
        self.pushToken = pushToken
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
        self.kind = kind
        self.capabilities = capabilities
        self.addresses = addresses
        self.relayMembershipToken = relayMembershipToken
        self.relayURL = relayURL
        self.wireObservation = wireObservation
        self.trust = trust
        self.grant = grant
    }

    /// Whether this pin is a guest: its rights are its grant, whatever kind it declares.
    public var isGuest: Bool { DeviceTrust.resolved(trust).isGuest }

    /// Whether this device may own sessions as a *recipient* (tenancy plan §3.4): for a member, a
    /// kind that owns sessions or `headless`; for a guest, only a grant holding `mesh.runner`,
    /// whatever its kind. Defined here and adopted at no call site yet (that is T3).
    public var mayOwnSessions: Bool {
        if isGuest { return grant?.holds(.meshRunner) ?? false }
        return kind.canOwnSessions || kind == .headless
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID, label, staticPublicKey, signingPublicKey
        case scope, pushToken, pairedAt, lastSeenAt
        case kind, capabilities, addresses, relayMembershipToken, relayURL
        case wireObservation
        case trust, grant
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.deviceID = try c.decode(String.self, forKey: .deviceID)
        self.label = try c.decode(String.self, forKey: .label)
        self.staticPublicKey = try c.decode(Data.self, forKey: .staticPublicKey)
        self.signingPublicKey = try c.decodeIfPresent(Data.self, forKey: .signingPublicKey)
        self.scope = try c.decode(DeviceScope.self, forKey: .scope)
        self.pushToken = try c.decodeIfPresent(String.self, forKey: .pushToken)
        self.pairedAt = try c.decode(Date.self, forKey: .pairedAt)
        self.lastSeenAt = try c.decodeIfPresent(Date.self, forKey: .lastSeenAt)
        // Mesh P4 — pins from before these fields default to an iPhone with no capabilities.
        self.kind = try c.decodeIfPresent(PeerKind.self, forKey: .kind) ?? .iphone
        self.capabilities = try c.decodeIfPresent(PeerCapabilities.self, forKey: .capabilities) ?? .none
        self.addresses = try c.decodeIfPresent(PeerAddresses.self, forKey: .addresses)
        self.relayMembershipToken = try c.decodeIfPresent(String.self, forKey: .relayMembershipToken)
        self.relayURL = try c.decodeIfPresent(String.self, forKey: .relayURL)
        // A store file written before the fleet gate shipped simply has no observation yet.
        self.wireObservation =
            try c.decodeIfPresent(PeerWireObservation.self, forKey: .wireObservation)
        self.trust = try c.decodeIfPresent(DeviceTrust.self, forKey: .trust)
        // A stored grant that no longer decodes (for example over a tightened cap) must not fail
        // the whole store load: it reads as nil, which leaves a guest grantless (fail-closed).
        self.grant = try? c.decodeIfPresent(GuestGrant.self, forKey: .grant)
    }
}

public protocol PairedDeviceStore: Sendable {
    func device(_ id: String) async -> PairedDevice?
    func all() async -> [PairedDevice]
    func upsert(_ device: PairedDevice) async
    func remove(_ id: String) async

    // Mesh "join" — group-wide revocation. A tombstone records that a device was removed so it
    // can't be re-gossiped back in by a member that hasn't heard yet. See `MeshRosterPush`.
    //
    // A tombstone and a live pin for the same device may coexist (tenancy T3, finding 2): `upsert`
    // keeps the tombstone when a device is re-paired after its revocation, so the revocation is
    // still gossiped and reaches a member that was offline for both. The newer pin wins wherever
    // the two meet, by time: `tombstone(_:)` ignores a death older than the live pin, and
    // `MeshRosterMerge` passes an entry paired (or, for a guest, granted) after it. Nothing may
    // read "a tombstone exists" as "this device is dead" without that comparison.
    /// Every revocation this store knows, for gossiping onward.
    func tombstones() async -> [MeshTombstone]
    /// Record a revocation. Keep-newer by `revokedAt`, and drop the live record for that device —
    /// *unless* a live record for it was paired *after* the revocation (a deliberate re-join),
    /// in which case the tombstone is stale and ignored.
    func tombstone(_ t: MeshTombstone) async
    /// Drop a tombstone (an explicit clear, such as a store reset). Nothing prunes tombstones by
    /// age or count.
    func removeTombstone(_ id: String) async
    /// Whether a revocation is recorded for `id`. Since a re-paired device keeps its tombstone,
    /// this does not mean the device is dead: compare the tombstone's `revokedAt` with the pin.
    func isTombstoned(_ id: String) async -> Bool
}

/// Defaults so a minimal/mock conformer (e.g. a test double) still compiles — the real stores
/// (`InMemoryPairedDeviceStore`, `FilePairedDeviceStore`) override all of these.
public extension PairedDeviceStore {
    func tombstones() async -> [MeshTombstone] { [] }
    func tombstone(_ t: MeshTombstone) async { await remove(t.deviceID) }
    func removeTombstone(_ id: String) async {}
    func isTombstoned(_ id: String) async -> Bool { false }
}

/// Default store. The app can persist these (GRDB) later; held in memory for now so pairing
/// works without a schema migration, and so tests are hermetic.
public actor InMemoryPairedDeviceStore: PairedDeviceStore {
    private var devices: [String: PairedDevice] = [:]
    private var deadTombstones: [String: MeshTombstone] = [:]

    public init(seed: [PairedDevice] = [], tombstones: [MeshTombstone] = []) {
        for d in seed { devices[d.deviceID] = d }
        for t in tombstones { deadTombstones[t.deviceID] = t }
    }

    public func device(_ id: String) async -> PairedDevice? { devices[id] }
    public func all() async -> [PairedDevice] { Array(devices.values) }

    public func upsert(_ device: PairedDevice) async {
        // A fresh pin (larger `pairedAt`) supersedes an older revocation — the deliberate-re-join
        // path — but the tombstone is kept and still gossiped (tenancy T3, finding 2): a member
        // that was offline for the revocation and the re-pairing learns of it, drops what it held
        // from before it (a revoked guest's old grant, say), and takes the newer pin from the
        // next roster. The newer pin wins over it by time everywhere (see the protocol's note).
        devices[device.deviceID] = device
    }

    public func remove(_ id: String) async { devices[id] = nil }

    public func tombstones() async -> [MeshTombstone] { Array(deadTombstones.values) }

    public func tombstone(_ t: MeshTombstone) async {
        // A re-pair after the revocation wins — ignore the now-stale death.
        if let dev = devices[t.deviceID], dev.pairedAt > t.revokedAt { return }
        if let existing = deadTombstones[t.deviceID], existing.revokedAt >= t.revokedAt {
            devices[t.deviceID] = nil  // keep the newer death, but ensure the record is gone
            return
        }
        deadTombstones[t.deviceID] = t
        devices[t.deviceID] = nil
    }

    public func removeTombstone(_ id: String) async { deadTombstones[id] = nil }
    public func isTombstoned(_ id: String) async -> Bool { deadTombstones[id] != nil }
}
