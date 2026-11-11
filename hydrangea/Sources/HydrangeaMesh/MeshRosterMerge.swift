import Foundation
import HydrangeaProtocol

public extension MeshMember {
    /// Build a gossipable member from a local pin. Every field a receiver needs to pin and dial
    /// this device — including the Noise static key and last-known addresses — already lives on
    /// `PairedDevice`, so the roster is a straight projection of the store.
    init(pinned d: PairedDevice) {
        self.init(
            deviceID: d.deviceID, label: d.label, kind: d.kind, capabilities: d.capabilities,
            staticPublicKey: d.staticPublicKey, signingPublicKey: d.signingPublicKey,
            addresses: d.addresses,
            pairedAt: d.pairedAt, lastSeenAt: d.lastSeenAt,
            // A member's entry carries neither key (absent means member), so a roster with no
            // guests encodes exactly as it did before the fields existed.
            trust: d.isGuest ? d.trust : nil,
            grant: d.isGuest ? d.grant : nil)
    }
}

/// The one merge path for a gossiped `MeshRosterPush` (mesh "join"), shared by the accepting-host
/// side (`ConnectionHandler` → `SyncHostBridge.mergeMeshRoster`) and the Mac-dialer side
/// (`PeerClient`). Pure store-level policy: it auto-trusts members an already-trusted peer
/// introduced (locked decision — scanning any member joins you to the whole group), but rejects a
/// forged `(deviceID, staticPublicKey)` pair, never overwrites an existing pin from gossip, and
/// honors the revocation-tombstone ordering. Returns whether the store changed, so the caller
/// knows to reconcile dial loops and re-gossip onward (and the `changed`-guard breaks the gossip
/// loop: an idempotent re-merge reports no change, so it doesn't re-push).
///
/// Guest rules (tenancy plan §3.4, §3.5), all fail-closed:
/// 1. A push whose `sender` is pinned as a guest is ignored whole (`apply`).
/// 2. The forged-identity check covers session-owning kinds and `headless` (`isForged`).
/// 3. A `trust: guest` member needs a grant that verifies against the pinned signing key of its
///    `grantedBy`, a pinned member `mac`; otherwise it is dropped. A new one is pinned at the
///    grant's scope floor (`verifiedGrant`, `pinNewGuest`).
/// 4. Gossip never changes an existing guest's kind, trust or scope; only a strictly newer grant
///    that verifies replaces its grant, and the scope is recomputed from it (`mergeExistingGuest`).
/// 5. An unknown `headless` member introduced by a sender that has not advertised
///    `canHoldGuests` is pinned as a grantless guest at `.view` (`apply`).
/// 6. Tombstones still dominate everything, guests included (`apply`, step 1 and the death check).
public enum MeshRosterMerge {
    /// Merge `push` into `store`. `sender` is the device ID of the authenticated peer that sent
    /// it; nil (callers that predate guests) skips the guest-sender check and reads as a sender
    /// without `canHoldGuests`, so an unknown `headless` member is pinned as a grantless guest.
    public static func apply(
        _ push: MeshRosterPush, into store: any PairedDeviceStore, selfDeviceID: String,
        sender: String? = nil
    ) async -> Bool {
        let senderPin: PairedDevice?
        if let sender { senderPin = await store.device(sender) } else { senderPin = nil }
        // Rule 1: a guest never introduces, and never revokes either.
        if let sender, let senderPin, senderPin.isGuest {
            MeshRosterLog.notice(
                "mesh: roster from \(MeshRosterLog.shortID(sender)) ignored: sender is a guest")
            return false
        }
        let senderHoldsGuests = senderPin?.wireObservation?.lastAdvertisedCanHoldGuests == true
        let senderShort = sender.map(MeshRosterLog.shortID) ?? "unknown"
        var changed = false

        // 1. Tombstones first — a death dominates a concurrent re-add in the same push. Never
        //    record a tombstone for *ourselves* (we'd then gossip "self is dead" forever, even
        //    after a re-join); others tombstone us, and we learn by our dials being rejected.
        for t in push.tombstones where t.deviceID != selfDeviceID {
            let devBefore = await store.device(t.deviceID) != nil
            let tombBefore = await store.isTombstoned(t.deviceID)
            await store.tombstone(t)
            let devAfter = await store.device(t.deviceID) != nil
            let tombAfter = await store.isTombstoned(t.deviceID)
            if devAfter != devBefore || tombAfter != tombBefore { changed = true }
        }

        // Snapshot the death set after step 1 for the domination check below.
        let deaths = Dictionary(
            (await store.tombstones()).map { ($0.deviceID, $0) }, uniquingKeysWith: { a, _ in a })

        // 2. Members. Guest entries go after every member entry, so a guest whose granting Mac
        //    is introduced by this same push is checked against that Mac's pin (rule 3). With no
        //    guest in the push the order is the push's own.
        let orderedMembers = push.members.filter { !DeviceTrust.resolved($0.trust).isGuest }
            + push.members.filter { DeviceTrust.resolved($0.trust).isGuest }
        for m in orderedMembers where m.deviceID != selfDeviceID {
            // A mac/cloud/headless deviceID *is* `sha256(staticPublicKey)`, so a forged (id, key)
            // pair can't be self-consistent — reject it. (A phone id isn't a hash, so this only
            // gates the kinds we actually pin-and-dial, plus `headless`: rule 2.)
            if isForged(m) {
                MeshRosterLog.notice(
                    "mesh: rejected forged member \(MeshRosterLog.shortID(m.deviceID)) "
                        + "(kind=\(m.kind.rawValue)) from \(senderShort)")
                continue
            }
            // Dominated by a known revocation → stays dead until deliberately re-paired later
            // (a fresh pin with `pairedAt > revokedAt`). Guests included (rule 6).
            if let death = deaths[m.deviceID], death.revokedAt >= m.pairedAt { continue }
            let introducedSigningKey = m.signingPublicKey.flatMap { $0.count == 32 ? $0 : nil }
            let memberIsGuest = DeviceTrust.resolved(m.trust).isGuest

            if let existing = await store.device(m.deviceID) {
                // Never trust a *key* change from gossip — a genuine rotation needs a fresh scan.
                guard existing.staticPublicKey == m.staticPublicKey else { continue }
                // Rule 4: a pinned guest keeps its kind, trust and scope whatever gossip says.
                if existing.isGuest {
                    if await mergeExistingGuest(
                        existing, from: m, introducedSigningKey: introducedSigningKey,
                        store: store, senderShort: senderShort)
                    {
                        changed = true
                    }
                    continue
                }
                // A pinned member stays a member: an entry's `trust` and `grant` are ignored here.
                var upd = existing
                upd.label = m.label
                upd.kind = m.kind
                upd.capabilities = m.capabilities
                // The authenticated introducer may fill a legacy missing pin, but gossip can
                // never rotate one already learned through pairing/Noise.
                upd.signingPublicKey = existing.signingPublicKey ?? introducedSigningKey
                upd.addresses = fresher(existing.addresses, m.addresses)
                // "Changed" is what the caller reconciles dial loops and re-gossips on — so it
                // must mean something actionable moved: identity metadata or a dialable address
                // FIELD. Freshness bookkeeping alone (a lastSeenAt bump — which every hello
                // anywhere in the mesh produces — or an addresses.updatedAt restamp with
                // identical fields) is persisted silently below; counting it re-gossiped the
                // roster mesh-wide per hello and echoed between members indefinitely.
                let meaningful = upd.label != existing.label
                    || upd.kind != existing.kind
                    || upd.capabilities != existing.capabilities
                    || upd.signingPublicKey != existing.signingPublicKey
                    || !dialFieldsEqual(upd.addresses, existing.addresses)
                upd.lastSeenAt = later(existing.lastSeenAt, m.lastSeenAt)
                if upd != existing { await store.upsert(upd) }
                if meaningful { changed = true }
            } else if memberIsGuest {
                // Rule 3: an unknown guest needs a grant a member Mac signed; it is pinned at the
                // grant's floor, never at control.
                switch await verifiedGrant(m.grant, for: m.deviceID, store: store) {
                case .valid(let grant):
                    await pinNewGuest(
                        m, trust: m.trust ?? .guest, grant: grant, scope: grant.scopeFloor,
                        introducedSigningKey: introducedSigningKey, store: store)
                    changed = true
                case .invalid(let reason):
                    MeshRosterLog.notice(
                        "mesh: dropped guest \(MeshRosterLog.shortID(m.deviceID)) "
                            + "from \(senderShort): grant \(reason)")
                }
            } else if m.kind == .headless, !senderHoldsGuests {
                // Rule 5: a sender that does not implement the guest rules may be relaying a
                // guest it pinned as a member. Hold it as a guest with no grant until a Mac
                // confirms it; its hello is refused meanwhile (`ConnectionHandler`).
                await pinNewGuest(
                    m, trust: .guest, grant: nil, scope: .view,
                    introducedSigningKey: introducedSigningKey, store: store)
                MeshRosterLog.notice(
                    "mesh: pinned \(MeshRosterLog.shortID(m.deviceID)) (headless) as grantless "
                        + "guest: introduced by \(senderShort) without canHoldGuests")
                changed = true
            } else {
                // Unknown member vouched for by a trusted introducer → auto-pin (control scope,
                // matching a directly-paired Mac). Preserve the origin `pairedAt` so the tombstone
                // ordering stays correct across every hop.
                await store.upsert(PairedDevice(
                    deviceID: m.deviceID, label: m.label, staticPublicKey: m.staticPublicKey,
                    signingPublicKey: introducedSigningKey,
                    scope: .control, pairedAt: m.pairedAt, lastSeenAt: m.lastSeenAt,
                    kind: m.kind, capabilities: m.capabilities, addresses: m.addresses))
                changed = true
            }
        }
        return changed
    }

    // MARK: Guest rules

    /// Rule 2: a kind whose device ID is a static-key hash must be self-consistent.
    static func isForged(_ m: MeshMember) -> Bool {
        guard m.kind.canOwnSessions || m.kind == .headless else { return false }
        return DeviceIdentity.hostID(ofStaticKey: m.staticPublicKey) != m.deviceID
    }

    enum GrantVerdict: Equatable {
        case valid(GuestGrant)
        /// Why it was refused, as it appears after `grant ` in the log line.
        case invalid(String)
    }

    /// Rule 3: `grant` is for `deviceID`, was signed by a device this store pins as a member
    /// `mac`, and its signature verifies against that device's pinned signing key. Every other
    /// outcome is `.invalid`.
    static func verifiedGrant(
        _ grant: GuestGrant?, for deviceID: String, store: any PairedDeviceStore
    ) async -> GrantVerdict {
        guard let grant else { return .invalid("missing") }
        guard grant.deviceID == deviceID else { return .invalid("names another device") }
        let granterShort = MeshRosterLog.shortID(grant.grantedBy)
        guard let granter = await store.device(grant.grantedBy) else {
            return .invalid("granter \(granterShort) is not pinned")
        }
        guard !granter.isGuest, granter.kind == .mac else {
            return .invalid("granter \(granterShort) is not a member mac")
        }
        guard let signingKey = granter.signingPublicKey else {
            return .invalid("granter \(granterShort) has no pinned signing key")
        }
        guard grant.verify(signingPublicKey: signingKey) else {
            return .invalid("signature does not verify")
        }
        return .valid(grant)
    }

    /// Rule 4: gossip may refresh a pinned guest's label, signing key (when none is pinned),
    /// addresses and last-seen time. Its kind, trust, capabilities and scope stay as pinned; its
    /// grant is replaced only by a strictly newer revision that verifies, and the scope is then
    /// the new grant's floor. Returns whether something actionable changed.
    private static func mergeExistingGuest(
        _ existing: PairedDevice, from m: MeshMember, introducedSigningKey: Data?,
        store: any PairedDeviceStore, senderShort: String
    ) async -> Bool {
        var upd = existing
        upd.label = m.label
        upd.signingPublicKey = existing.signingPublicKey ?? introducedSigningKey
        upd.addresses = fresher(existing.addresses, m.addresses)
        var grantReplaced = false
        if let offered = m.grant,
           existing.grant.map({ offered.revision > $0.revision }) ?? true
        {
            switch await verifiedGrant(offered, for: existing.deviceID, store: store) {
            case .valid(let grant):
                upd.grant = grant
                upd.scope = grant.scopeFloor
                grantReplaced = true
            case .invalid(let reason):
                MeshRosterLog.notice(
                    "mesh: dropped guest \(MeshRosterLog.shortID(m.deviceID)) "
                        + "from \(senderShort): grant \(reason)")
            }
        }
        let meaningful = grantReplaced
            || upd.label != existing.label
            || upd.signingPublicKey != existing.signingPublicKey
            || !dialFieldsEqual(upd.addresses, existing.addresses)
        upd.lastSeenAt = later(existing.lastSeenAt, m.lastSeenAt)
        if upd != existing { await store.upsert(upd) }
        return meaningful
    }

    /// Pin an unknown guest. The origin `pairedAt` is kept, as for a member, so tombstone
    /// ordering holds across hops.
    private static func pinNewGuest(
        _ m: MeshMember, trust: DeviceTrust, grant: GuestGrant?, scope: DeviceScope,
        introducedSigningKey: Data?, store: any PairedDeviceStore
    ) async {
        await store.upsert(PairedDevice(
            deviceID: m.deviceID, label: m.label, staticPublicKey: m.staticPublicKey,
            signingPublicKey: introducedSigningKey,
            scope: scope, pairedAt: m.pairedAt, lastSeenAt: m.lastSeenAt,
            kind: m.kind, capabilities: m.capabilities, addresses: m.addresses,
            trust: trust, grant: grant))
    }

    /// Merge two address sets per field, letting the one with the later `updatedAt` win each field
    /// it actually carries while the other backfills the fields it omits. A blob-replace here would
    /// let a fresher LAN-only gossip drop a still-valid tailnet IP (see `PeerAddresses.merged`),
    /// which is exactly what strands a peer once it's no longer on the same LAN.
    private static func fresher(_ existing: PeerAddresses?, _ incoming: PeerAddresses?) -> PeerAddresses? {
        guard let incoming, !incoming.isEmpty else { return existing }
        guard let existing, !existing.isEmpty else { return incoming }
        let e = existing.updatedAt ?? .distantPast
        let i = incoming.updatedAt ?? .distantPast
        // `merged(with:)` lets the argument's present fields win, so pass the fresher set as the
        // argument and the staler as the receiver (which only fills the gaps).
        return i >= e ? existing.merged(with: incoming) : incoming.merged(with: existing)
    }

    private static func later(_ a: Date?, _ b: Date?) -> Date? {
        switch (a, b) {
        case (let a?, let b?): return max(a, b)
        default: return a ?? b
        }
    }

    /// Whether two address sets agree on every *dialable* field — `updatedAt` deliberately
    /// excluded (a restamp with identical endpoints isn't a change anyone can act on).
    static func dialFieldsEqual(_ a: PeerAddresses?, _ b: PeerAddresses?) -> Bool {
        a?.lanHint == b?.lanHint && a?.tailnet == b?.tailnet && a?.relayRoomID == b?.relayRoomID
    }
}
