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
/// (`PeerClient`). Pure store-level policy: it auto-trusts members a member Mac introduced
/// (locked decision — scanning any member Mac joins you to the whole group), but rejects a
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
/// 5. An unknown `headless` member introduced by a member Mac that has not advertised
///    `canHoldGuests` is pinned as a grantless guest at `.view` (`apply`).
/// 6. Tombstones still dominate everything, guests included (`apply`, step 1 and the death check).
/// 7. (T3-10, owner decision x) Only a member Mac introduces members: an unknown non-guest entry
///    from any other sender (a runner, a phone, a member `headless` node, an unpinned or nil
///    sender) is pinned as a grantless guest at `.view` (a hold) until a Mac confirms it, a member
///    Mac vouches for it (rule 9) or it pairs with this device; and such a sender may refresh an
///    existing member's missing signing key, addresses and last-seen time, never its kind,
///    capabilities or label (`senderIntroducesMembers`; rule 12). No capability bit gates this.
/// 8. (T3-9, owner decision w) Guest wins: a guest entry for a pinned member, with the same static
///    key and a grant that verifies against a pinned member Mac, turns the pin into that guest at
///    the grant's floor, keeping its kind and capabilities (`mergeGuestEntryIntoMember`). Gossip
///    never makes a guest a member; that takes a revoke and a fresh pairing. The one exception is
///    rule 9's hold, which is not a guest by the user's decision.
/// 9. (T3-13, beside owner decision x) A hold ends when a member Mac vouches: a pinned grantless
///    guest (a hold, pinned by rule 5 or 7) that a member Mac sends as a member is pinned as a
///    member at `.control`, as that Mac's introduction of an unknown device would be (rule 5's
///    `headless` condition included). A sender that is not a member Mac, and the held device
///    itself (rule 1), never end a hold; a pin that carries a grant is a guest by the user's
///    decision and no member entry changes it (`endsHold`).
/// 10. (T3, finding 2) A revocation separates trusts: a guest entry's time for the tombstone check
///    is the earlier of its unsigned `pairedAt` and its grant's signed `grantedAtMilliseconds`
///    (`entryTime`), so a grant signed before a known revocation is dropped wherever it is offered
///    (a new guest, an existing guest's revision, or rule 8's guest-wins), however fresh a sender
///    claims its `pairedAt` is. Stores keep a device's tombstone after it is re-paired, so the
///    revocation still reaches a member that was offline for it.
/// 11. (T3, finding 3) Gossip never makes an existing pin a `mac`, whoever sends it: kind `mac`
///    introduces members and signs grants, so it comes only from this device's own user (a pairing
///    here, or the promotion ask in `ConnectionHandler.helloWelcome`). Rule 9's hold is the one
///    pin a member Mac's entry may set to `mac`, exactly as its introduction would have.
/// 12. (T3, finding 7) A sender that is not a member Mac may not change an existing pin's label
///    either (labels feed the app's retirement of a superseded Mac identity).
public enum MeshRosterMerge {
    /// Merge `push` into `store`. `sender` is the device ID of the authenticated peer that sent
    /// it; nil (no production caller passes it) skips the guest-sender check and reads as a
    /// sender that is not a member Mac, so every unknown non-guest entry is pinned as a grantless
    /// guest (rule 7).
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
        // Refreshes of a pinned member's own record (a last-seen bump, newer addresses) are held
        // here and written together, so the store's group commit covers a whole push with one
        // write instead of one per member. Anything that could read or change another pin first
        // writes what is held (`flushRefreshes`), so every decision sees the pins exactly as the
        // one-write-per-member order left them.
        var heldRefreshes: [String: (before: PairedDevice, after: PairedDevice)] = [:]
        func flushRefreshes() async {
            guard !heldRefreshes.isEmpty else { return }
            let refreshes = Array(heldRefreshes.values)
            heldRefreshes = [:]
            await withTaskGroup(of: Void.self) { group in
                for refresh in refreshes {
                    group.addTask {
                        // A pin another path removed, revoked or changed meanwhile is not
                        // resurrected by a stale refresh: the next hello refreshes it again.
                        guard await store.device(refresh.after.deviceID) == refresh.before else {
                            return
                        }
                        await store.upsert(refresh.after)
                    }
                }
            }
        }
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
            // (a fresh pin with `pairedAt > revokedAt`). Guests included (rule 6), by the earlier of
            // the entry's unsigned `pairedAt` and its grant's signed time (rule 10): a grant signed
            // before the revocation is dead however fresh the gossiped `pairedAt` is.
            if let death = deaths[m.deviceID], death.revokedAt >= entryTime(m) {
                if DeviceTrust.resolved(m.trust).isGuest, m.grant != nil,
                   death.revokedAt < m.pairedAt
                {
                    MeshRosterLog.notice(
                        "mesh: dropped guest \(MeshRosterLog.shortID(m.deviceID)) from "
                            + "\(senderShort): grant signed before its revocation")
                }
                continue
            }
            let introducedSigningKey = m.signingPublicKey.flatMap { $0.count == 32 ? $0 : nil }
            let memberIsGuest = DeviceTrust.resolved(m.trust).isGuest

            var pinned: PairedDevice?
            if let held = heldRefreshes[m.deviceID] {
                pinned = held.after
            } else {
                pinned = await store.device(m.deviceID)
            }
            // Only a plain member entry for a pinned member takes the held path below; every
            // other path may read or write other pins, so what is held goes to the store first.
            if memberIsGuest || pinned == nil || pinned?.isGuest == true {
                await flushRefreshes()
                pinned = await store.device(m.deviceID)
            }
            if let existing = pinned {
                // Never trust a *key* change from gossip — a genuine rotation needs a fresh scan.
                guard existing.staticPublicKey == m.staticPublicKey else { continue }
                // Rule 9 (T3-13): a hold (a grantless guest pinned by rule 5 or 7) ends when a member
                // Mac sends the device as a member, on the terms of that Mac's introduction.
                if existing.isGuest, existing.grant == nil, !memberIsGuest,
                   endsHold(entry: m, senderPin: senderPin, senderHoldsGuests: senderHoldsGuests)
                {
                    await pinHeldAsMember(
                        existing, from: m, introducedSigningKey: introducedSigningKey,
                        store: store, senderShort: senderShort)
                    changed = true
                    continue
                }
                // Rule 4: a pinned guest keeps its kind, trust and scope whatever gossip says.
                if existing.isGuest {
                    if await mergeExistingGuest(
                        existing, from: m, introducedSigningKey: introducedSigningKey,
                        store: store, senderShort: senderShort,
                        senderIsMemberMac: senderIntroducesMembers(senderPin))
                    {
                        changed = true
                    }
                    continue
                }
                // T3-9 (owner decision w): guest wins. A guest entry for a pinned member whose
                // grant verifies against a pinned member Mac turns the pin into that guest; the
                // same entry without such a grant changes nothing. A member entry never makes a
                // guest a member (rule 4, above).
                if memberIsGuest {
                    if await mergeGuestEntryIntoMember(
                        existing, from: m, introducedSigningKey: introducedSigningKey,
                        store: store, senderShort: senderShort)
                    {
                        changed = true
                    }
                    continue
                }
                // A pinned member stays a member. Only a member Mac may change its kind,
                // capabilities or label (T3-10, beside owner decision x; rule 12): any other sender
                // (a runner, a phone, a `headless` member, an unpinned or unnamed sender) may
                // refresh only a missing signing key, the addresses and the last-seen time, so it
                // cannot gossip a phone's pin into a Mac or rename one of the user's Macs. No sender
                // makes a pin that is not a Mac into one (rule 11).
                var upd = existing
                if senderIntroducesMembers(senderPin) {
                    upd.label = m.label
                    upd.capabilities = m.capabilities
                    if m.kind == .mac, existing.kind != .mac {
                        MeshRosterLog.notice(
                            "mesh: kept \(MeshRosterLog.shortID(m.deviceID))'s kind "
                                + "\(existing.kind.rawValue): gossip from \(senderShort) never "
                                + "makes a pin a mac")  // G13
                    } else {
                        upd.kind = m.kind
                    }
                } else if m.kind != existing.kind || m.capabilities != existing.capabilities
                    || m.label != existing.label
                {
                    MeshRosterLog.notice(
                        "mesh: kept \(MeshRosterLog.shortID(m.deviceID))'s kind, capabilities and "
                            + "label: \(senderShort) is not a member mac")  // G13
                }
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
                if upd != existing {
                    heldRefreshes[m.deviceID] = (
                        before: heldRefreshes[m.deviceID]?.before ?? existing, after: upd)
                }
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
            } else if !senderIntroducesMembers(senderPin) {
                // T3-10 (owner decision x): only a member Mac introduces members. A device first
                // learned from any other sender (a runner, a phone, a member `headless` node, an
                // unpinned or unnamed sender) is held as a grantless guest at `.view` and refused
                // until a Mac confirms it; a node that cannot issue grants cannot choose trust.
                await pinNewGuest(
                    m, trust: .guest, grant: nil, scope: .view,
                    introducedSigningKey: introducedSigningKey, store: store)
                let senderKind = sender == nil ? "none" : (senderPin?.kind.rawValue ?? "unknown")
                MeshRosterLog.notice(
                    "mesh: pinned \(MeshRosterLog.shortID(m.deviceID)) (\(m.kind.rawValue)) as "
                        + "grantless guest: introduced by \(senderShort) (kind=\(senderKind)), "
                        + "not a member mac")  // G13
                changed = true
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
                // Unknown member vouched for by a member Mac → auto-pin (control scope,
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
        await flushRefreshes()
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

    /// Rule 4: gossip may refresh a pinned guest's label (from a member Mac only, rule 12),
    /// signing key (when none is pinned), addresses and last-seen time. Its kind, trust,
    /// capabilities and scope stay as pinned; its grant is replaced only by a strictly newer
    /// revision that verifies, and the scope is then the new grant's floor. A grant signed before
    /// a known revocation never reaches here (rule 10, the death check in `apply`). Returns whether
    /// something actionable changed.
    private static func mergeExistingGuest(
        _ existing: PairedDevice, from m: MeshMember, introducedSigningKey: Data?,
        store: any PairedDeviceStore, senderShort: String, senderIsMemberMac: Bool
    ) async -> Bool {
        var upd = existing
        if senderIsMemberMac { upd.label = m.label }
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

    /// T3-10: whether a roster from `senderPin` may introduce members, end a hold, or change an existing member's
    /// kind, capabilities or label: only a pin that is a member (`!isGuest`) of kind `mac`. Nil (an unpinned or unnamed
    /// sender) never. `senderPin` is read once, before the push is applied, and gossip never makes a pin a `mac`
    /// (rule 11), so a runner cannot become an introducer within a push or by gossip; only the user's promotion ask
    /// on this device (`ConnectionHandler.helloWelcome`) or a pairing here can make it one.
    private static func senderIntroducesMembers(_ senderPin: PairedDevice?) -> Bool {
        guard let senderPin else { return false }
        return !senderPin.isGuest && senderPin.kind == .mac
    }

    /// Rule 10: the time an entry is weighed against a tombstone. A member entry has only its gossiped `pairedAt`; a
    /// guest entry that carries a grant is as old as the earlier of that and the grant's signed `grantedAtMilliseconds`,
    /// so a sender cannot lift a grant signed before a revocation past it with a fresh `pairedAt`. The grant is not
    /// verified yet: a forged one can only make the entry older, which fails closed.
    static func entryTime(_ m: MeshMember) -> Date {
        guard DeviceTrust.resolved(m.trust).isGuest, let grant = m.grant else { return m.pairedAt }
        return min(m.pairedAt, Date(timeIntervalSince1970: Double(grant.grantedAtMilliseconds) / 1_000))
    }

    /// Rule 9 (T3-13): whether member entry `m` from `senderPin` ends a hold, on exactly the terms on which the same
    /// sender's roster would introduce `m` were it unknown: the sender is a member Mac, and a `headless` entry comes
    /// from one that advertised `canHoldGuests` (rule 5). The held device never reaches here (rule 1: its own roster
    /// is ignored, since its pin is a guest).
    private static func endsHold(
        entry m: MeshMember, senderPin: PairedDevice?, senderHoldsGuests: Bool
    ) -> Bool {
        guard senderIntroducesMembers(senderPin) else { return false }
        if m.kind == .headless, !senderHoldsGuests { return false }
        return true
    }

    /// Rule 9: a hold `existing` becomes a member at `.control`, with the kind, capabilities, label and `pairedAt` the
    /// vouching member Mac sends, as its introduction would have pinned it (the hold's own `pairedAt` came from the
    /// sender that is not a Mac, and is not carried into a member pin); a missing signing key and the addresses are
    /// refreshed as for any pin.
    private static func pinHeldAsMember(
        _ existing: PairedDevice, from m: MeshMember, introducedSigningKey: Data?,
        store: any PairedDeviceStore, senderShort: String
    ) async {
        var upd = existing
        upd.trust = nil
        upd.grant = nil
        upd.scope = .control
        upd.kind = m.kind
        upd.capabilities = m.capabilities
        upd.label = m.label
        upd.pairedAt = m.pairedAt
        upd.signingPublicKey = existing.signingPublicKey ?? introducedSigningKey
        upd.addresses = fresher(existing.addresses, m.addresses)
        upd.lastSeenAt = later(existing.lastSeenAt, m.lastSeenAt)
        await store.upsert(upd)
        MeshRosterLog.notice(
            "mesh: held \(MeshRosterLog.shortID(m.deviceID)) (\(m.kind.rawValue)) is now a member: "
                + "vouched for by member mac \(senderShort)")  // G13
    }

    /// T3-9 (owner decision w), guest wins: a member pin `existing` meets a gossiped guest entry `m` for the same
    /// device and static key. When `m`'s grant verifies against a pinned member Mac (`verifiedGrant`), the pin becomes
    /// that guest at the grant's floor, keeping its pinned kind and capabilities and refreshing the label, a missing
    /// signing key, the addresses and the last-seen time as the member arm does; its push token is dropped, since a
    /// guest is never woken. Otherwise nothing changes. Returns whether the pin changed. The change reaches the node's
    /// `refreshPairedDevices`, whose `SyncHost.reauthorizeGuests()` closes the device's connections, and `PeerClient`
    /// stops dialing it (`isDialable`).
    private static func mergeGuestEntryIntoMember(
        _ existing: PairedDevice, from m: MeshMember, introducedSigningKey: Data?,
        store: any PairedDeviceStore, senderShort: String
    ) async -> Bool {
        let grant: GuestGrant
        switch await verifiedGrant(m.grant, for: existing.deviceID, store: store) {
        case .valid(let verified):
            grant = verified
        case .invalid(let reason):
            MeshRosterLog.notice(
                "mesh: kept member \(MeshRosterLog.shortID(m.deviceID)) from \(senderShort): "
                    + "guest entry's grant \(reason)")
            return false
        }
        var upd = existing
        upd.trust = .guest
        upd.grant = grant
        upd.scope = grant.scopeFloor
        upd.label = m.label
        upd.signingPublicKey = existing.signingPublicKey ?? introducedSigningKey
        upd.addresses = fresher(existing.addresses, m.addresses)
        upd.lastSeenAt = later(existing.lastSeenAt, m.lastSeenAt)
        upd.pushToken = nil
        await store.upsert(upd)
        MeshRosterLog.notice(
            "mesh: member \(MeshRosterLog.shortID(m.deviceID)) is now guest r\(grant.revision) "
                + "(grant by \(MeshRosterLog.shortID(grant.grantedBy)); roster from \(senderShort))")  // G14
        return true
    }

    /// Pin an unknown guest. The origin `pairedAt` is kept, as for a member, so tombstone
    /// ordering holds across hops.
    private static func pinNewGuest(
        _ m: MeshMember, trust: DeviceTrust, grant: GuestGrant?, scope: DeviceScope,
        introducedSigningKey: Data?, store: any PairedDeviceStore
    ) async {
        // The gossiped `pairedAt` is unsigned, and a pin dated in the future would outlive every
        // revocation older than that date (`PairedDeviceStore.tombstone` keeps a newer pin). So a
        // guest is never dated after its grant's signed time, and a hold never after now; a genuine
        // pairing is dated at its hello, before the grant was signed, so neither bound moves it.
        let ceiling = grant.map {
            Date(timeIntervalSince1970: Double($0.grantedAtMilliseconds) / 1_000)
        } ?? Date()
        await store.upsert(PairedDevice(
            deviceID: m.deviceID, label: m.label, staticPublicKey: m.staticPublicKey,
            signingPublicKey: introducedSigningKey,
            scope: scope, pairedAt: min(m.pairedAt, ceiling), lastSeenAt: m.lastSeenAt,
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
