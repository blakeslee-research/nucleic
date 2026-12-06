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
    /// A non-app node that is not the owner's cloud runner (tenancy plan §3.4). Its device ID is a
    /// static-key hash like a Mac's, but it does not own sessions by kind: `canOwnSessions` stays
    /// `false`, so a build that predates the kind treats it fail-closed.
    public static let headless = PeerKind(rawValue: "headless")

    /// Whether this kind can own sessions / accept transfers (Mac and cloud, not a phone).
    public var canOwnSessions: Bool { self == .mac || self == .cloud }

    /// A human label for when a paired device carries no custom name of its own.
    public var displayName: String {
        switch rawValue {
        case "mac": return "Mac"
        case "iphone": return "iPhone"
        case "cloud": return "Cloud"
        case "headless": return "Headless"
        default: return rawValue.isEmpty ? "Device" : rawValue.capitalized
        }
    }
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

public enum WireHydrangeaStorageMode: String, Codable, Sendable, Equatable {
    case all
    case optimize
}

public struct WireHydrangeaStoragePresence: Codable, Sendable, Equatable, Hashable {
    public let hydrangeaStorageMode: WireHydrangeaStorageMode
    public let hydrangeaRemainingBudgetBytes: UInt64
    public let hydrangeaAcceptsNewPlacements: Bool
    public let hydrangeaAlwaysOn: Bool

    public init(
        hydrangeaStorageMode: WireHydrangeaStorageMode,
        hydrangeaRemainingBudgetBytes: UInt64,
        hydrangeaAcceptsNewPlacements: Bool,
        hydrangeaAlwaysOn: Bool
    ) {
        self.hydrangeaStorageMode = hydrangeaStorageMode
        self.hydrangeaRemainingBudgetBytes = hydrangeaRemainingBudgetBytes
        self.hydrangeaAcceptsNewPlacements = hydrangeaAcceptsNewPlacements
        self.hydrangeaAlwaysOn = hydrangeaAlwaysOn
    }
}

/// What a peer's handshakes have said about its Hydrangea wire readiness (SDK design §7.1.1,
/// §7.4 steps 2/5), recorded durably per paired device so the fleet gate survives a restart and
/// still counts a device that is currently offline — which is the whole point, since the device
/// most likely to be missed is the one that has been in a drawer for a month.
///
/// Learned **first-hand from a handshake only** and deliberately *not* gossiped. Gossip would let
/// one Mac answer the fleet question for peers it never dialed, but it means trusting a third
/// party's report about another device's crypto readiness — and the raise it gates is irreversible
/// in effect, so a second-hand claim is not evidence.
public struct PeerWireObservation: Sendable, Codable, Equatable, Hashable {
    /// When this peer was most recently seen advertising `canOpenSealedV2`. **Sticky**: advanced on
    /// every affirmative observation and never cleared, because §7.1.1 asks whether a device "has
    /// been *seen* advertising" — the historical reading, which is the one whose rationale is
    /// written down and the one that keeps a long-offline Mac counted. A timestamp rather than a
    /// flag so the UI can say "last confirmed 3 days ago" instead of showing a bare green light.
    /// `nil` ⇒ never seen.
    public var canOpenSealedV2At: Date?
    /// The most recent observation, affirmative or not. Not redundant with the timestamp: a peer
    /// that rolls back to a build with no v2 opener stops advertising, and because the sticky date
    /// deliberately does not erase that history this is the only regression signal — so
    /// confirmed-then-regressed stays visibly distinct from confirmed.
    public var lastAdvertisedCanOpenSealedV2: Bool
    /// When this peer was most recently seen advertising `canRestoreHydrangeaRetainedRootsV1`.
    /// **Sticky** on exactly the `canOpenSealedV2At` model, and for the same reason: the question a
    /// retention gate asks is whether a device has been *seen* able to honor a pinned restore root,
    /// and the device most likely to be missed is the one that has been in a drawer for a month.
    /// `nil` ⇒ never seen.
    public var canRestoreHydrangeaRetainedRootsV1At: Date?
    /// The most recent advertisement of that capability, affirmative or not — the regression signal
    /// the sticky date deliberately cannot give, mirroring `lastAdvertisedCanOpenSealedV2`.
    public var lastAdvertisedCanRestoreHydrangeaRetainedRootsV1: Bool
    /// The decode ceiling the peer advertised. Never `nil` after any handshake, since an absent
    /// wire key decodes to `1` at ingestion — so `nil` means only "no handshake since this field
    /// shipped", which is deliberately distinct from "observed as v1-only".
    public var maxDecodableWireDialect: Int?
    /// The dialect the peer's last connection actually *selected*, as opposed to the ceiling it
    /// could decode. `nil` ⇒ not recorded.
    public var negotiatedWireDialect: Int?
    /// The peer's release channel, because §7.6 measures the floor per channel.
    public var channel: ReleaseChannel?
    /// The peer's most recently advertised storage posture. Unlike the sticky crypto facts above,
    /// this is live state and is replaced only by a non-older observation.
    public var hydrangeaStorage: WireHydrangeaStoragePresence?
    /// When this record was last written.
    public var observedAt: Date?
    /// Whether the peer's most recent handshake advertised `canHoldGuests` (on `Welcome` or
    /// `Hello`). Live state, like `hydrangeaStorage`, not a sticky fact: a peer that rolls back
    /// must stop receiving guest roster entries. `nil` ⇒ not observed (a handshake from before the
    /// field was recorded), which callers read as `false`.
    public var lastAdvertisedCanHoldGuests: Bool?
    /// Whether the peer's most recent handshake advertised `canHoldVaultEntries` (credential vault plan §6.1). Live, not
    /// sticky, like `lastAdvertisedCanHoldGuests`. Informational only: the transport gates vault traffic on the bit of the
    /// live connection, never on this record. `nil` ⇒ not observed, read as `false`.
    public var lastAdvertisedCanHoldVaultEntries: Bool?
    /// Whether the host's most recent `Welcome` advertised `canHostVaultExecutors` (credential vault plan §6.2). A host
    /// fact, so only the welcome observation writes it (the inbound `Hello` path leaves it nil). Live, not sticky.
    /// Informational only: a broker opens the fill view on the bit of the live connection, never on this record.
    /// `nil` ⇒ not observed, read as `false`.
    public var lastAdvertisedCanHostVaultExecutors: Bool?

    public init(
        canOpenSealedV2At: Date? = nil,
        lastAdvertisedCanOpenSealedV2: Bool = false,
        canRestoreHydrangeaRetainedRootsV1At: Date? = nil,
        lastAdvertisedCanRestoreHydrangeaRetainedRootsV1: Bool = false,
        maxDecodableWireDialect: Int? = nil,
        negotiatedWireDialect: Int? = nil,
        channel: ReleaseChannel? = nil,
        hydrangeaStorage: WireHydrangeaStoragePresence? = nil,
        observedAt: Date? = nil,
        lastAdvertisedCanHoldGuests: Bool? = nil,
        lastAdvertisedCanHoldVaultEntries: Bool? = nil,
        lastAdvertisedCanHostVaultExecutors: Bool? = nil
    ) {
        self.canOpenSealedV2At = canOpenSealedV2At
        self.lastAdvertisedCanOpenSealedV2 = lastAdvertisedCanOpenSealedV2
        self.canRestoreHydrangeaRetainedRootsV1At = canRestoreHydrangeaRetainedRootsV1At
        self.lastAdvertisedCanRestoreHydrangeaRetainedRootsV1 =
            lastAdvertisedCanRestoreHydrangeaRetainedRootsV1
        self.maxDecodableWireDialect = maxDecodableWireDialect
        self.negotiatedWireDialect = negotiatedWireDialect
        self.channel = channel
        self.hydrangeaStorage = hydrangeaStorage
        self.observedAt = observedAt
        self.lastAdvertisedCanHoldGuests = lastAdvertisedCanHoldGuests
        self.lastAdvertisedCanHoldVaultEntries = lastAdvertisedCanHoldVaultEntries
        self.lastAdvertisedCanHostVaultExecutors = lastAdvertisedCanHostVaultExecutors
    }

    /// Fold a fresh handshake observation onto this record. This is the **single** place the
    /// sticky/advance rules live, and both ingestion sides (the inbound `Hello` path and the
    /// outbound `Welcome` path) call it — two independently written merge rules on two sides of the
    /// wire is precisely how a fleet gate ends up reporting different answers on different Macs.
    ///
    /// The sticky dates (`canOpenSealedV2At`, `canRestoreHydrangeaRetainedRootsV1At`) only ever
    /// move forward; every other field takes the incoming value when present and otherwise keeps
    /// what it had, so a partial observation never erases a known fact. A **demonstrably older**
    /// observation is dropped for the live fields — see below.
    public mutating func merge(_ observed: PeerWireObservation) {
        let affirmedAt = observed.lastAdvertisedCanOpenSealedV2
            ? (observed.canOpenSealedV2At ?? observed.observedAt)
            : observed.canOpenSealedV2At
        if let affirmedAt, affirmedAt > (canOpenSealedV2At ?? .distantPast) {
            canOpenSealedV2At = affirmedAt
        }
        // Same rule, same reasons, for the retained-restore-roots capability.
        let restoreAffirmedAt = observed.lastAdvertisedCanRestoreHydrangeaRetainedRootsV1
            ? (observed.canRestoreHydrangeaRetainedRootsV1At ?? observed.observedAt)
            : observed.canRestoreHydrangeaRetainedRootsV1At
        if let restoreAffirmedAt,
            restoreAffirmedAt > (canRestoreHydrangeaRetainedRootsV1At ?? .distantPast)
        {
            canRestoreHydrangeaRetainedRootsV1At = restoreAffirmedAt
        }
        // The remaining fields describe the peer *now*, so only a newer observation may rewrite
        // them. Two ingestion paths write this record — the inbound `Hello` and the outbound
        // `Welcome` — and a reconnect can land them out of order; without this guard a
        // late-delivered older handshake rewinds `lastAdvertisedCanOpenSealedV2` to `false` and
        // flaps a healthy peer into the gate's `regressed` list, which reads as a fleet moving
        // backwards when nothing moved at all. An observation carrying no `observedAt` is not
        // evidence of age and still applies; a tie is last-writer-wins. The sticky advance above
        // stays unconditional, because it only ever moves forward on its own terms.
        if let incoming = observed.observedAt, let recorded = observedAt, incoming < recorded {
            return
        }
        lastAdvertisedCanOpenSealedV2 = observed.lastAdvertisedCanOpenSealedV2
        lastAdvertisedCanRestoreHydrangeaRetainedRootsV1 =
            observed.lastAdvertisedCanRestoreHydrangeaRetainedRootsV1
        maxDecodableWireDialect = observed.maxDecodableWireDialect ?? maxDecodableWireDialect
        negotiatedWireDialect = observed.negotiatedWireDialect ?? negotiatedWireDialect
        channel = observed.channel ?? channel
        // Assigned unconditionally, unlike the fields above: this is a live posture, not an
        // accumulated fact, so a peer that has *stopped* advertising storage must go back to nil
        // rather than keeping a stale budget forever. The not-older guard above is what makes that
        // safe, and it matches the live `Welcome` folds.
        hydrangeaStorage = observed.hydrangeaStorage
        // Optional, unlike the two `lastAdvertised…` booleans above, so an observation that did
        // not record it (nil) keeps what is known instead of reading as a regression.
        lastAdvertisedCanHoldGuests =
            observed.lastAdvertisedCanHoldGuests ?? lastAdvertisedCanHoldGuests
        lastAdvertisedCanHoldVaultEntries =
            observed.lastAdvertisedCanHoldVaultEntries ?? lastAdvertisedCanHoldVaultEntries
        lastAdvertisedCanHostVaultExecutors =
            observed.lastAdvertisedCanHostVaultExecutors ?? lastAdvertisedCanHostVaultExecutors
        observedAt = observed.observedAt ?? observedAt
    }

    /// `self` folded with `observed`, for call sites holding an immutable record.
    public func merging(_ observed: PeerWireObservation) -> PeerWireObservation {
        var copy = self
        copy.merge(observed)
        return copy
    }

    /// Fold a live storage-posture push (`HostMsg.hydrangeaStorageChanged`) onto this record.
    ///
    /// `merge(_:)` is for a **handshake** observation only: `lastAdvertisedCanOpenSealedV2` and
    /// `lastAdvertisedCanRestoreHydrangeaRetainedRootsV1` are non-optional, so they cannot say "not
    /// observed", and `merge` copies them verbatim. Handing it a storage-only observation
    /// (`PeerWireObservation(hydrangeaStorage:observedAt:)`) therefore rewrote both to their
    /// default `false` — and a device with a sticky confirmation plus a `false` live advertisement
    /// is exactly what the fleet gate reports as *regressed*. A peer that pushed a storage change
    /// a few seconds after its handshake flipped a passing gate to FAIL without ever advertising
    /// anything false. A push carries no capability evidence, so this touches only the live storage
    /// posture (and the not-older guard) and leaves every handshake-derived field alone.
    public mutating func mergeStorage(
        _ storage: WireHydrangeaStoragePresence?, observedAt: Date
    ) {
        if let recorded = self.observedAt, observedAt < recorded { return }
        hydrangeaStorage = storage
        self.observedAt = observedAt
    }

    private enum CodingKeys: String, CodingKey {
        case canOpenSealedV2At, lastAdvertisedCanOpenSealedV2, maxDecodableWireDialect
        case canRestoreHydrangeaRetainedRootsV1At
        case lastAdvertisedCanRestoreHydrangeaRetainedRootsV1
        case negotiatedWireDialect, channel, hydrangeaStorage, observedAt
        case lastAdvertisedCanHoldGuests
        case lastAdvertisedCanHoldVaultEntries
        case lastAdvertisedCanHostVaultExecutors
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.canOpenSealedV2At = try c.decodeIfPresent(Date.self, forKey: .canOpenSealedV2At)
        self.lastAdvertisedCanOpenSealedV2 =
            try c.decodeIfPresent(Bool.self, forKey: .lastAdvertisedCanOpenSealedV2) ?? false
        self.canRestoreHydrangeaRetainedRootsV1At =
            try c.decodeIfPresent(Date.self, forKey: .canRestoreHydrangeaRetainedRootsV1At)
        self.lastAdvertisedCanRestoreHydrangeaRetainedRootsV1 =
            try c.decodeIfPresent(
                Bool.self, forKey: .lastAdvertisedCanRestoreHydrangeaRetainedRootsV1) ?? false
        self.maxDecodableWireDialect =
            try c.decodeIfPresent(Int.self, forKey: .maxDecodableWireDialect)
        self.negotiatedWireDialect =
            try c.decodeIfPresent(Int.self, forKey: .negotiatedWireDialect)
        self.channel = try c.decodeIfPresent(ReleaseChannel.self, forKey: .channel)
        self.hydrangeaStorage =
            try c.decodeIfPresent(WireHydrangeaStoragePresence.self, forKey: .hydrangeaStorage)
        self.observedAt = try c.decodeIfPresent(Date.self, forKey: .observedAt)
        self.lastAdvertisedCanHoldGuests =
            try c.decodeIfPresent(Bool.self, forKey: .lastAdvertisedCanHoldGuests)
        self.lastAdvertisedCanHoldVaultEntries =
            try c.decodeIfPresent(Bool.self, forKey: .lastAdvertisedCanHoldVaultEntries)
        self.lastAdvertisedCanHostVaultExecutors =
            try c.decodeIfPresent(Bool.self, forKey: .lastAdvertisedCanHostVaultExecutors)
    }
}

/// Where a mesh peer can be dialed (mesh P4). Rides optionally in `Hello` (the client's own
/// addresses) and `Welcome` (the host's), and is persisted per peer so a Mac can dial a sibling
/// Mac later without a fresh pairing QR. Every field is optional — a peer advertises only the
/// paths it actually has (no LAN listener → no `lanHint`), and a record from a build that
/// predates a field reads it as nil.
public struct PeerAddresses: Sendable, Codable, Equatable, Hashable {
    /// Legacy first LAN endpoint as "host:port". The listener normally reuses its channel-stable
    /// port; fresh values still arrive on every connect for ephemeral fallback and interface churn.
    public var lanHint: String?
    /// Every current listener-bound LAN endpoint in preferred dial order. `lanHint` mirrors the
    /// first entry for peers that predate this additive field.
    public var lanCandidates: [WireLANEndpoint]?
    /// The peer's tailnet IP (v4 preferred). The sync port on a tailnet is fixed
    /// (`SyncTransportSetting.tailnetPort`), so the host alone is enough to dial.
    public var tailnet: String?
    /// The peer's relay room (hex SHA-256 of its static key — same string as its `HostID`).
    /// Populated once the relay data path ships (mesh P2 deploy-gated).
    public var relayRoomID: String?
    /// When these addresses were computed, so a reader can prefer the freshest record.
    public var updatedAt: Date?

    public init(
        lanHint: String? = nil, lanCandidates: [WireLANEndpoint]? = nil, tailnet: String? = nil,
        relayRoomID: String? = nil, updatedAt: Date? = nil
    ) {
        self.lanHint = lanHint ?? lanCandidates?.first?.legacyHint
        self.lanCandidates = lanCandidates
        self.tailnet = tailnet
        self.relayRoomID = relayRoomID
        self.updatedAt = updatedAt
    }

    /// Whether there is anything here to dial.
    public var isEmpty: Bool {
        lanHint == nil && (lanCandidates?.isEmpty ?? true) && tailnet == nil && relayRoomID == nil
    }

    /// Fold an incoming snapshot onto this one **per field**: a present (non-nil) field in
    /// `incoming` wins; a field `incoming` omits keeps the current value. This is deliberately
    /// *not* a wholesale replace — the LAN hints are regenerated constantly (interfaces can churn
    /// and a blocked channel-stable port can fall back to an ephemeral one), and those frequent
    /// LAN-only refreshes are often produced at a moment when the tailnet IP isn't in the snapshot
    /// yet (the tsnet node is still coming up). A blob-replace on each one would erase a still-valid
    /// `tailnet`/`relayRoomID`, leaving nothing to dial once the peers are no longer on one LAN.
    /// `updatedAt` takes the incoming stamp when present so freshness ordering still advances.
    ///
    /// Trade-off: a field the peer genuinely dropped (e.g. it turned tailnet off) lingers until a
    /// later snapshot carries a replacement, so a dial may hit a dead tailnet endpoint once and
    /// time out — strictly better than never having a tailnet candidate at all.
    public func merged(with incoming: PeerAddresses) -> PeerAddresses {
        PeerAddresses(
            lanHint: incoming.lanHint ?? lanHint,
            lanCandidates: incoming.lanCandidates ?? lanCandidates,
            tailnet: incoming.tailnet ?? tailnet,
            relayRoomID: incoming.relayRoomID ?? relayRoomID,
            updatedAt: incoming.updatedAt ?? updatedAt)
    }

    private enum CodingKeys: String, CodingKey {
        case lanHint, lanCandidates, tailnet, relayRoomID, updatedAt
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.lanHint = try c.decodeIfPresent(String.self, forKey: .lanHint)
        self.lanCandidates = try c.decodeIfPresent([WireLANEndpoint].self, forKey: .lanCandidates)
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
    /// Whether this device can execute delegated intelligence requests on its local Apple
    /// Foundation Models (`HostMsg.intelligenceRequest` → `ClientMsg.intelligenceResult`) — an
    /// AFM-capable Mac/iPhone standing in for the models a cloud runner doesn't have
    /// (docs/HYDRANGEA_RUNNER.md §5). A host only pushes requests to devices that set this.
    /// Omitted ⇒ `false`.
    public let canProvideIntelligence: Bool
    /// How this device rates as an intelligence worker (device class + Apple Silicon chip) —
    /// the mesh queue's placement gate and power-bias key. Meaningful only alongside
    /// `canProvideIntelligence`; omitted ⇒ scheduled as an unranked mobile device.
    public let intelligenceProfile: IntelligenceWorkerProfile?
    /// Whether this device consumes mesh casts (`CastMessages.swift`) — the host only pushes
    /// `HostMsg.casts`/`castCatchUp` to clients that set this (the `.unknown` fallback already
    /// protects old clients; this bit saves the metered relay bytes). Omitted ⇒ `false`.
    public let canCast: Bool
    /// Whether this device runs the direct-path upgrade of a relay session (Hydrangea direct,
    /// SYNC_PROTOCOL §3.3) — it may send `ClientMsg.directOffer`/`directSelect` and it acts on
    /// `HostMsg.directAnswer`/`directGo`. A host only answers offers from devices that set this
    /// (and only sends `directAnswer` to them). Omitted ⇒ `false`.
    public let canDirectConnect: Bool
    /// Whether this device mirrors Hydrangea shards (docs/HYDRANGEA_SHARDING.md §5.1) — Macs and
    /// runners only, never phones. A placement input (a member must set this to be counted in
    /// a replica set) and the gate for `HostMsg.hydrangeaHeadAdvanced` pushes: a host only pushes
    /// heads to clients that set it. Omitted ⇒ `false`.
    public let canMirrorHydrangea: Bool
    /// Whether this member is always-on (D4: a runner, or a user-pinned Mac) — pinned into
    /// every replica set it's eligible for (spec §5.2). Omitted ⇒ `false`.
    public let alwaysOn: Bool
    /// The device's current Hydrangea storage posture. Omitted by clients that do not own a store.
    public let hydrangeaStorage: WireHydrangeaStoragePresence?
    /// Whether this device can *open* a v2-sealed Hydrangea blob (SDK design §7.1.1, §7.4 step 5).
    /// Unlike every capability above it this gates **no verb** — nothing is sent or withheld on
    /// account of it, so do not go looking for the message it unlocks. It is a fleet-readiness
    /// assertion: the crypto floor may not be raised until every shard-holding device has been
    /// *seen* advertising it, because a device that cannot open a v2 blob is left with a permanent
    /// hole in that project's state and no re-seal to undo it. The key is the spelling pinned by
    /// `HydrangeaCryptoFloor.capabilityKey`, duplicated textually here because a `CodingKeys` case
    /// cannot reference a `let`. It rides `Hello` as well as `Welcome` because a mesh connection is
    /// asymmetric — the dialer sends `Hello`, the receiver answers `Welcome` — so a Mac that is
    /// only ever *dialed* could otherwise never attest its dialer, and the gap would land on
    /// exactly the long-offline device §7.1.1 exists to protect. Omitted ⇒ `false`.
    public let canOpenSealedV2: Bool
    /// The highest wire dialect this device can *decode* (`SyncProtocol.version`) — the only honest
    /// instrument for §7.4 step 2's "every participating release channel can decode both dialects"
    /// gate. Nothing else on the wire reports decode ability: `HandshakePreamble` emits
    /// `defaultOutboundVersion` by design and `Hello`/`Welcome` carry the *selected* version, so all
    /// three read `1` on every device until step 3 flips the emit default, making "highest offered
    /// dialect" a column that proves nothing. This reports the ceiling and does **not** raise the
    /// offer — `PeerClient.Config.outboundProtocolVersion` remains step 3's sole knob. It defaults
    /// to what this build links, so every construction site is honest without being touched;
    /// omitted on the wire ⇒ `1`, the correct reading for a deployed peer that predates the field.
    public let maxDecodableWireDialect: Int
    /// Whether this device understands `HydrangeaHead.retention` — the restore roots a GC pass pins
    /// outside the live `parentManifest` chain — and honors them when it decides what to keep.
    /// Like `canOpenSealedV2` it gates no verb: the retention field rides every head regardless and
    /// an older peer simply ignores it. What it gates is *deletion*, which is why the answer must
    /// be truthful rather than optimistic — a peer that reads a retention-bearing head as "retains
    /// nothing" would collect exactly the manifests an older-generation restore needs, and there is
    /// no undo. Never defaulted `true` anywhere in this module: a protocol-only client (iOS,
    /// `nucleic-smoke`) links no restore path at all, so `false` is its honest answer; the node/app
    /// overlays that do link one set it explicitly. Encoded unconditionally in both dialects, like
    /// the fleet-gate bits above. Omitted ⇒ `false`.
    public let canRestoreHydrangeaRetainedRootsV1: Bool
    /// Negotiated receive-side support for descendant approval carriers.
    public let canServeTreeApprovals: Bool
    /// Whether this client can receive schema-blind application events.
    public let canRouteAppMessages: Bool
    /// Whether this client understands the unified generic projection contract.
    public let canServeUnifiedProjection: Bool
    /// Whether this client can receive more than one writer-discriminated project-content head
    /// for a bare stream key. Omitted means `false` for mixed-version serving.
    public let canReadHydrangeaWriterHeads: Bool
    /// Whether this client consumes live views: it accepts `viewFrames`/`viewClosed` pushes and
    /// returns credit (docs/REMOTE_LIVE_VIEWS.md §4). Omitted ⇒ `false`.
    public let canReceiveLiveViews: Bool
    /// Whether this client's `AgentEvent.Kind` decoder knows the A4 step markers
    /// (`stepStarted`/`stepCompleted`). Unlike `canOpenSealedV2` this one **does** gate traffic: a
    /// host sends those kinds only to a client that set it and downconverts them to `raw` (same
    /// seq) for every other one, because an older decoder throws on the tag and fails the whole
    /// batch. Truthful-or-false on the `canOpenSealedV2` model: never defaulted `true` in this
    /// module, so a protocol-only client (iOS, `nucleic-smoke`), whose transcript surfaces have no
    /// use for step markers, keeps the honest-false memberwise default; the node/app overlay
    /// (`PeerClient.Config.clientCaps`) sets it. Encoded only when `true`, like
    /// `canReceiveLiveViews`, so every existing `Hello` stays byte-identical. Omitted ⇒ `false`.
    public let canReceiveStepEvents: Bool
    /// Whether this client's stream decoder knows the `trace` stream kind (C3,
    /// hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.3). It **gates traffic**: heads decode
    /// all-or-nothing, so a host removes every `trace` head from `hydrangeaHeads` replies and
    /// `hydrangeaHeadAdvanced` pushes to a client that did not set it; one leaked head would fail
    /// that peer's whole heads exchange for the project. Truthful-or-false like
    /// `canReceiveStepEvents`, and encoded only when `true`, so every existing `Hello` stays
    /// byte-identical. Omitted ⇒ `false`.
    public let canServeHydrangeaTrace: Bool
    /// Whether this client reassembles a paged `hydrangeaHeads` reply (`pageIndex`/`pageCount`
    /// under one `requestID`). It **gates traffic**: a host pages a heads snapshot larger than
    /// one frame only for a client that set it; any other client whose snapshot exceeds the frame
    /// cap gets an empty `hydrangeaHeads` reply under its requestID instead, never a partial
    /// snapshot (a peer that ignores an id-less refusal would wait on it forever).
    /// Encoded only when `true`, so every existing `Hello` stays byte-identical. Omitted ⇒ `false`.
    public let canPageHydrangeaHeads: Bool
    /// Whether this client completes a bounded head's retention from the
    /// `org.hydrangea.retention.roots` live view (`HydrangeaRetentionRootsChannel`). Every head a
    /// host serves carries at most the newest `HydrangeaHeadRetention` tail; this bit decides only
    /// whether the host also states the full `retainedRestoreRootCount` and
    /// `retainedRestoreRootsDigest`, which a client that cannot page would misread as nothing.
    /// Encoded only when `true`, so every existing `Hello` stays byte-identical. Omitted ⇒ `false`.
    public let canPageHydrangeaRetentionRoots: Bool
    /// Whether this client sends per-project heads digests with `fetchHydrangeaHeads`
    /// (`HydrangeaHeadsFetch.projectDigests`) and applies a reply's `unchangedProjects`. A host
    /// answers digests only from a client that set it; any other client gets every project's
    /// heads, as today. Encoded only when `true`, so every existing `Hello` stays byte-identical.
    /// Omitted ⇒ `false`.
    public let canDigestHydrangeaHeads: Bool
    /// Whether this client's `CBORDecoder` takes a CBOR byte string wherever it expects `Data`.
    /// It gates the wire form, not a verb: a host seals every frame to a client that set it with
    /// `CBOREncoder.Options.dataAsByteString`, so lane ops and shard blobs cost one byte per byte
    /// instead of `Data`'s integer array (1.9× for sealed bytes). An older decoder fails the whole
    /// frame on a byte string, hence truthful-or-false on the `canReceiveStepEvents` model: the
    /// node/app overlay (`PeerClient.Config.clientCaps`) sets it. Encoded only when `true`, so
    /// every existing `Hello` stays byte-identical. Omitted ⇒ `false`.
    public let canReceiveByteStrings: Bool
    /// Whether this client implements the guest rules (tenancy plan §3.5): it pins a guest
    /// introduced by roster gossip at its grant's floor, never lets a guest introduce members, and
    /// filters its own roster pushes per recipient. The same bit as
    /// `WireCapabilities.canHoldGuests`, carried on `Hello` because a host pushes its roster to the
    /// devices that dial it and sees only their `Hello`. It **gates traffic**: a host never pushes
    /// a guest roster entry to a client that did not set it. Encoded only when `true`, so every
    /// existing `Hello` stays byte-identical. Omitted ⇒ `false`.
    public let canHoldGuests: Bool
    /// T3 (tenancy plan §7.1): this node enforces the guest rules at every serving site. It gates traffic: a node never sends a
    /// guest roster entry to a peer that did not set it. Implies `canHoldGuests`. Encoded only when true; omitted means false.
    public let canEnforceGuests: Bool
    /// V2 (credential vault plan §6.1): this client holds, replicates and audits `vault-entry/<uuid>` records. The same bit
    /// as `WireCapabilities.canHoldVaultEntries`, carried on `Hello`. It gates traffic: a host never sends a vault kind or a
    /// `vault.audit` cast to a client that did not set it. Encoded only when true; omitted means false.
    public let canHoldVaultEntries: Bool

    public init(
        mesh: Int = 0, canHost: Bool = false, canRunAgents: Bool = false,
        canSyncRoster: Bool = false, canProvideIntelligence: Bool = false,
        intelligenceProfile: IntelligenceWorkerProfile? = nil,
        canCast: Bool = false,
        canDirectConnect: Bool = false,
        canMirrorHydrangea: Bool = false,
        alwaysOn: Bool = false,
        hydrangeaStorage: WireHydrangeaStoragePresence? = nil,
        canOpenSealedV2: Bool = false,
        maxDecodableWireDialect: Int = SyncProtocol.version,
        canRestoreHydrangeaRetainedRootsV1: Bool = false,
        canServeTreeApprovals: Bool = false,
        canRouteAppMessages: Bool = false,
        canServeUnifiedProjection: Bool = false,
        canReadHydrangeaWriterHeads: Bool = false,
        canReceiveLiveViews: Bool = false,
        canReceiveStepEvents: Bool = false,
        canServeHydrangeaTrace: Bool = false,
        canPageHydrangeaHeads: Bool = false,
        canPageHydrangeaRetentionRoots: Bool = false,
        canDigestHydrangeaHeads: Bool = false,
        canReceiveByteStrings: Bool = false,
        canHoldGuests: Bool = false,
        canEnforceGuests: Bool = false,
        canHoldVaultEntries: Bool = false
    ) {
        self.mesh = mesh
        self.canHost = canHost
        self.canRunAgents = canRunAgents
        self.canSyncRoster = canSyncRoster
        self.canProvideIntelligence = canProvideIntelligence
        self.intelligenceProfile = intelligenceProfile
        self.canCast = canCast
        self.canDirectConnect = canDirectConnect
        self.canMirrorHydrangea = canMirrorHydrangea
        self.alwaysOn = alwaysOn
        self.hydrangeaStorage = hydrangeaStorage
        self.canOpenSealedV2 = canOpenSealedV2
        self.maxDecodableWireDialect = maxDecodableWireDialect
        self.canRestoreHydrangeaRetainedRootsV1 = canRestoreHydrangeaRetainedRootsV1
        self.canServeTreeApprovals = canServeTreeApprovals
        self.canRouteAppMessages = canRouteAppMessages
        self.canServeUnifiedProjection = canServeUnifiedProjection
        self.canReadHydrangeaWriterHeads = canReadHydrangeaWriterHeads
        self.canReceiveLiveViews = canReceiveLiveViews
        self.canReceiveStepEvents = canReceiveStepEvents
        self.canServeHydrangeaTrace = canServeHydrangeaTrace
        self.canPageHydrangeaHeads = canPageHydrangeaHeads
        self.canPageHydrangeaRetentionRoots = canPageHydrangeaRetentionRoots
        self.canDigestHydrangeaHeads = canDigestHydrangeaHeads
        self.canReceiveByteStrings = canReceiveByteStrings
        self.canHoldGuests = canHoldGuests
        self.canEnforceGuests = canEnforceGuests
        self.canHoldVaultEntries = canHoldVaultEntries
    }

    private enum CodingKeys: String, CodingKey {
        case mesh, canHost, canRunAgents, canSyncRoster, canProvideIntelligence
        case intelligenceProfile
        case canCast
        case canDirectConnect
        // Pinned to its pre-Hydrangea spelling — peers already advertise this key.
        case canMirrorHydrangea = "canMirrorCarbon"
        case canMirrorHydrangeaV2 = "canMirrorHydrangea"
        case alwaysOn
        case hydrangeaStorage
        // Must stay spelled exactly as `HydrangeaCryptoFloor.capabilityKey`.
        case canOpenSealedV2
        case maxDecodableWireDialect
        case canRestoreHydrangeaRetainedRootsV1
        case canServeTreeApprovals, canRouteAppMessages, canServeUnifiedProjection
        case canReadHydrangeaWriterHeads, canReceiveLiveViews
        case canReceiveStepEvents
        case canServeHydrangeaTrace
        case canPageHydrangeaHeads
        case canPageHydrangeaRetentionRoots
        case canDigestHydrangeaHeads
        case canReceiveByteStrings
        case canHoldGuests
        case canEnforceGuests
        case canHoldVaultEntries
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.mesh = try c.decodeIfPresent(Int.self, forKey: .mesh) ?? 0
        self.canHost = try c.decodeIfPresent(Bool.self, forKey: .canHost) ?? false
        self.canRunAgents = try c.decodeIfPresent(Bool.self, forKey: .canRunAgents) ?? false
        self.canSyncRoster = try c.decodeIfPresent(Bool.self, forKey: .canSyncRoster) ?? false
        self.canProvideIntelligence =
            try c.decodeIfPresent(Bool.self, forKey: .canProvideIntelligence) ?? false
        self.intelligenceProfile =
            try c.decodeIfPresent(IntelligenceWorkerProfile.self, forKey: .intelligenceProfile)
        self.canCast = try c.decodeIfPresent(Bool.self, forKey: .canCast) ?? false
        self.canDirectConnect = try c.decodeIfPresent(Bool.self, forKey: .canDirectConnect) ?? false
        self.canMirrorHydrangea = try c.decodeIfPresent(Bool.self, forKey: .canMirrorHydrangeaV2)
            ?? c.decodeIfPresent(Bool.self, forKey: .canMirrorHydrangea)
            ?? false
        self.alwaysOn = try c.decodeIfPresent(Bool.self, forKey: .alwaysOn) ?? false
        self.hydrangeaStorage =
            try c.decodeIfPresent(WireHydrangeaStoragePresence.self, forKey: .hydrangeaStorage)
        self.canOpenSealedV2 =
            try c.decodeIfPresent(Bool.self, forKey: .canOpenSealedV2) ?? false
        self.maxDecodableWireDialect =
            try c.decodeIfPresent(Int.self, forKey: .maxDecodableWireDialect)
            ?? HydrangeaWireDialect.v1.rawValue
        self.canRestoreHydrangeaRetainedRootsV1 =
            try c.decodeIfPresent(Bool.self, forKey: .canRestoreHydrangeaRetainedRootsV1) ?? false
        self.canServeTreeApprovals =
            try c.decodeIfPresent(Bool.self, forKey: .canServeTreeApprovals) ?? false
        self.canRouteAppMessages =
            try c.decodeIfPresent(Bool.self, forKey: .canRouteAppMessages) ?? false
        self.canServeUnifiedProjection =
            try c.decodeIfPresent(Bool.self, forKey: .canServeUnifiedProjection) ?? false
        self.canReadHydrangeaWriterHeads =
            try c.decodeIfPresent(Bool.self, forKey: .canReadHydrangeaWriterHeads) ?? false
        self.canReceiveLiveViews =
            try c.decodeIfPresent(Bool.self, forKey: .canReceiveLiveViews) ?? false
        self.canReceiveStepEvents =
            try c.decodeIfPresent(Bool.self, forKey: .canReceiveStepEvents) ?? false
        self.canServeHydrangeaTrace =
            try c.decodeIfPresent(Bool.self, forKey: .canServeHydrangeaTrace) ?? false
        self.canPageHydrangeaHeads =
            try c.decodeIfPresent(Bool.self, forKey: .canPageHydrangeaHeads) ?? false
        self.canPageHydrangeaRetentionRoots =
            try c.decodeIfPresent(Bool.self, forKey: .canPageHydrangeaRetentionRoots) ?? false
        self.canDigestHydrangeaHeads =
            try c.decodeIfPresent(Bool.self, forKey: .canDigestHydrangeaHeads) ?? false
        self.canReceiveByteStrings =
            try c.decodeIfPresent(Bool.self, forKey: .canReceiveByteStrings) ?? false
        self.canHoldGuests = try c.decodeIfPresent(Bool.self, forKey: .canHoldGuests) ?? false
        self.canEnforceGuests = try c.decodeIfPresent(Bool.self, forKey: .canEnforceGuests) ?? false
        self.canHoldVaultEntries = try c.decodeIfPresent(Bool.self, forKey: .canHoldVaultEntries) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(mesh, forKey: .mesh)
        try c.encode(canHost, forKey: .canHost)
        try c.encode(canRunAgents, forKey: .canRunAgents)
        try c.encode(canSyncRoster, forKey: .canSyncRoster)
        try c.encode(canProvideIntelligence, forKey: .canProvideIntelligence)
        try c.encodeIfPresent(intelligenceProfile, forKey: .intelligenceProfile)
        try c.encode(canCast, forKey: .canCast)
        try c.encode(canDirectConnect, forKey: .canDirectConnect)
        try c.encode(canMirrorHydrangea, forKey: .canMirrorHydrangea)
        if encoder.hydrangeaWireDialect == .v2 {
            try c.encode(canMirrorHydrangea, forKey: .canMirrorHydrangeaV2)
        }
        try c.encode(alwaysOn, forKey: .alwaysOn)
        try c.encodeIfPresent(hydrangeaStorage, forKey: .hydrangeaStorage)
        try c.encode(canOpenSealedV2, forKey: .canOpenSealedV2)
        try c.encode(maxDecodableWireDialect, forKey: .maxDecodableWireDialect)
        try c.encode(
            canRestoreHydrangeaRetainedRootsV1, forKey: .canRestoreHydrangeaRetainedRootsV1)
        try c.encode(canServeTreeApprovals, forKey: .canServeTreeApprovals)
        try c.encode(canRouteAppMessages, forKey: .canRouteAppMessages)
        try c.encode(canServeUnifiedProjection, forKey: .canServeUnifiedProjection)
        if canReadHydrangeaWriterHeads {
            try c.encode(true, forKey: .canReadHydrangeaWriterHeads)
        }
        if canReceiveLiveViews {
            try c.encode(true, forKey: .canReceiveLiveViews)
        }
        if canReceiveStepEvents {
            try c.encode(true, forKey: .canReceiveStepEvents)
        }
        if canServeHydrangeaTrace {
            try c.encode(true, forKey: .canServeHydrangeaTrace)
        }
        if canPageHydrangeaHeads {
            try c.encode(true, forKey: .canPageHydrangeaHeads)
        }
        if canPageHydrangeaRetentionRoots {
            try c.encode(true, forKey: .canPageHydrangeaRetentionRoots)
        }
        if canDigestHydrangeaHeads {
            try c.encode(true, forKey: .canDigestHydrangeaHeads)
        }
        if canReceiveByteStrings {
            try c.encode(true, forKey: .canReceiveByteStrings)
        }
        if canHoldGuests {
            try c.encode(true, forKey: .canHoldGuests)
        }
        if canEnforceGuests {
            try c.encode(true, forKey: .canEnforceGuests)
        }
        if canHoldVaultEntries {
            try c.encode(true, forKey: .canHoldVaultEntries)
        }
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
    /// Bridged direct (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3.2): the non-relay transport the
    /// reporting host currently reaches this peer over (`.lan`, `.tailnet`, or a punched
    /// `.direct`), so a client can bridge to the peer through the reporting host. Nil when the
    /// host reaches it only over the relay, through a bridge itself, or not at all. Omitted when
    /// nil, so every older encoding is unchanged.
    public let bridgeTransport: SyncTransportHint?

    public init(
        deviceID: String, label: String, kind: PeerKind,
        capabilities: PeerCapabilities = .none, online: Bool = false, lastSeenAt: Date? = nil,
        bridgeTransport: SyncTransportHint? = nil
    ) {
        self.deviceID = deviceID
        self.label = label
        self.kind = kind
        self.capabilities = capabilities
        self.online = online
        self.lastSeenAt = lastSeenAt
        self.bridgeTransport = bridgeTransport
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID, label, kind, capabilities, online, lastSeenAt, bridgeTransport
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.deviceID = try c.decode(String.self, forKey: .deviceID)
        self.label = try c.decode(String.self, forKey: .label)
        self.kind = try c.decodeIfPresent(PeerKind.self, forKey: .kind) ?? .iphone
        self.capabilities = try c.decodeIfPresent(PeerCapabilities.self, forKey: .capabilities) ?? .none
        self.online = try c.decodeIfPresent(Bool.self, forKey: .online) ?? false
        self.lastSeenAt = try c.decodeIfPresent(Date.self, forKey: .lastSeenAt)
        // A transport this build does not know reads as "not bridgeable", never as a bad peer.
        self.bridgeTransport =
            (try? c.decodeIfPresent(SyncTransportHint.self, forKey: .bridgeTransport)) ?? nil
    }
}

/// A full mesh-group member, as gossiped between devices (mesh "join"). Where `PeerSummary` is
/// display-only, a `MeshMember` carries the two things that make a peer *pinnable and dialable*
/// without a fresh QR — its Noise `staticPublicKey` (the pin) and its `addresses` (where to dial)
/// — plus `pairedAt`, the origin's membership-birth clock that the revocation-tombstone ordering
/// compares against. Rides in `MeshRosterPush`; a receiver merges unknown members into its own
/// `PairedDeviceStore` (auto-trusting the introducer) so the mesh converges: scanning any one
/// member's QR joins the scanner to the whole group.
public struct MeshMember: Sendable, Codable, Equatable {
    public let deviceID: String
    public let label: String
    public let kind: PeerKind
    public let capabilities: PeerCapabilities
    /// The member's Noise static public key — the pin a receiver stores to authenticate it on an
    /// IK reconnect. A public key, already broadcast in the pairing QR and every `Welcome`, so
    /// gossiping it leaks nothing. For a mac/cloud member the id is `sha256(key)`, so a receiver
    /// can verify `hostID(ofStaticKey:) == deviceID` and reject a forged (id, key) pair.
    public let staticPublicKey: Data
    /// The member's Ed25519 rendezvous key, vouched for by the same trusted introducer.
    public let signingPublicKey: Data?
    /// Where the member can be dialed (nil for a phone, which is never dialed by a Mac).
    public let addresses: PeerAddresses?
    /// When the *origin* member first pinned this device — carried verbatim through every hop of
    /// gossip (never "when I learned about them"). The tombstone rule compares `revokedAt` against
    /// this, so a re-paired member (fresh, larger `pairedAt`) beats a stale revocation.
    public let pairedAt: Date
    public let lastSeenAt: Date?
    /// Member or guest (tenancy plan §3.4). Absent (nil) means member, and members are gossiped
    /// without the key, so a roster with no guests is byte-identical to one from before the field.
    public let trust: DeviceTrust?
    /// A guest's signed grant, verified by each receiver against `grant.grantedBy`'s pinned signing
    /// key (§3.5). Nil for a member. Absent from the encoding when nil. A grant that fails to
    /// decode (malformed, or over `GuestGrant`'s caps) decodes as nil rather than failing the push.
    public let grant: GuestGrant?

    public init(
        deviceID: String, label: String, kind: PeerKind,
        capabilities: PeerCapabilities = .none, staticPublicKey: Data,
        signingPublicKey: Data? = nil,
        addresses: PeerAddresses? = nil, pairedAt: Date, lastSeenAt: Date? = nil,
        trust: DeviceTrust? = nil, grant: GuestGrant? = nil
    ) {
        self.deviceID = deviceID
        self.label = label
        self.kind = kind
        self.capabilities = capabilities
        self.staticPublicKey = staticPublicKey
        self.signingPublicKey = signingPublicKey
        self.addresses = addresses
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
        self.trust = trust
        self.grant = grant
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID, label, kind, capabilities, staticPublicKey, signingPublicKey
        case addresses, pairedAt, lastSeenAt
        case trust, grant
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.deviceID = try c.decode(String.self, forKey: .deviceID)
        self.label = try c.decode(String.self, forKey: .label)
        self.kind = try c.decodeIfPresent(PeerKind.self, forKey: .kind) ?? .iphone
        self.capabilities = try c.decodeIfPresent(PeerCapabilities.self, forKey: .capabilities) ?? .none
        self.staticPublicKey = try c.decode(Data.self, forKey: .staticPublicKey)
        self.signingPublicKey = try c.decodeIfPresent(Data.self, forKey: .signingPublicKey)
        self.addresses = try c.decodeIfPresent(PeerAddresses.self, forKey: .addresses)
        self.pairedAt = try c.decodeIfPresent(Date.self, forKey: .pairedAt) ?? Date(timeIntervalSince1970: 0)
        self.lastSeenAt = try c.decodeIfPresent(Date.self, forKey: .lastSeenAt)
        self.trust = try c.decodeIfPresent(DeviceTrust.self, forKey: .trust)
        // A malformed or over-cap grant must not fail the whole roster push it rides in: it reads
        // as nil, and a `trust: guest` entry without a grant is dropped by the merge (§3.5.2).
        self.grant = try? c.decodeIfPresent(GuestGrant.self, forKey: .grant)
    }
}

/// A revocation marker (mesh "join"): the group-wide record that a device was removed, so it
/// can't be re-gossiped back in by a member that hasn't heard yet. Rides in every `MeshRosterPush`
/// alongside live members. `revokedAt` is the ordering clock — a member record re-enters the mesh
/// only if it was re-paired *after* the revocation (`member.pairedAt > tombstone.revokedAt`).
public struct MeshTombstone: Sendable, Codable, Equatable {
    public let deviceID: String
    public let revokedAt: Date

    public init(deviceID: String, revokedAt: Date) {
        self.deviceID = deviceID
        self.revokedAt = revokedAt
    }
}

/// One gossip payload (mesh "join"): the sender's current view of the group — every live member
/// plus every revocation it knows. Pushed on connect (both directions) and whenever membership
/// changes. Merging is idempotent and monotonic, so over-gossiping only costs a few bytes and the
/// mesh converges once all stores agree.
public struct MeshRosterPush: Sendable, Codable, Equatable {
    public let members: [MeshMember]
    public let tombstones: [MeshTombstone]

    public init(members: [MeshMember] = [], tombstones: [MeshTombstone] = []) {
        self.members = members
        self.tombstones = tombstones
    }
}
