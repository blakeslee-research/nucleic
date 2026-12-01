import Foundation
import HydrangeaProtocol

// The effective policy of an entry while a version is held (hydrangea/docs/
// HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §3.3 Conflicts, §6.1.3 tables O and H, §6.1.4 W2 "Wider and the
// meet"): A stays byte-identical and in force, but every policy field is the meet of A, the held
// record H and A's sibling, so a version that narrows one field and widens another narrows at
// once, and a narrowing is never lost to a race.
//
// Pure. The result is never validated, stored or sent: a meet may leave an empty list.

// MARK: - Binding cover

extension VaultBinding {
    /// Every origin `other` matches, `self` matches too.
    ///
    /// - Web: the same scheme and port (after the scheme's default); `allowInsecure` at least
    ///   `other`'s; `path` nil, or a segment prefix of `other`'s path; the same host when `self` is
    ///   exactHost (and `other` is exactHost too), or the same registrable domain (the PSL function
    ///   `VaultOriginMatcher` uses) when `self` is registrableDomain.
    /// - macOS app: the same bundle ID, and `self.teamID` nil or equal.
    /// - Linux app: the same executable, and `self.atspiName` nil or equal.
    ///
    /// Fails closed: a host with no registrable domain covers nothing by domain, and different
    /// shapes never cover each other.
    package func covers(_ other: VaultBinding) -> Bool {
        switch (self, other) {
        case (.web(let mine), .web(let theirs)):
            return mine.covers(theirs)
        case (.appMacOS(let bundleID, let teamID), .appMacOS(let otherBundleID, let otherTeamID)):
            guard sameText(bundleID, otherBundleID) else { return false }
            guard let teamID else { return true }
            return sameOptionalText(teamID, otherTeamID)
        case (.appLinux(let executable, let atspiName), .appLinux(let otherExecutable, let otherName)):
            guard sameText(executable, otherExecutable) else { return false }
            guard let atspiName else { return true }
            return sameOptionalText(atspiName, otherName)
        default:
            return false
        }
    }
}

extension VaultWebBinding {
    func covers(_ other: VaultWebBinding) -> Bool {
        guard sameText(scheme, other.scheme) else { return false }
        guard effectivePort == other.effectivePort else { return false }
        guard allowInsecure || !other.allowInsecure else { return false }
        guard Self.pathCovers(path, other.path) else { return false }
        switch match {
        case .exactHost:
            return other.match == .exactHost && sameText(host, other.host)
        case .registrableDomain:
            let list = PublicSuffixList.shared
            guard let mine = list.registrableDomain(ofASCIIHost: host),
                let theirs = list.registrableDomain(ofASCIIHost: other.host)
            else { return false }
            return sameText(mine, theirs)
        }
    }

    /// The port after the scheme's default; nil for a scheme with no default and no port.
    private var effectivePort: Int? {
        if let port { return port }
        switch scheme {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }

    /// nil covers every path; otherwise `other` must have a path equal to `mine` or continuing it
    /// at a segment boundary.
    private static func pathCovers(_ mine: String?, _ other: String?) -> Bool {
        guard let mine else { return true }
        guard let other else { return false }
        let wanted = Array(mine.utf8)
        let actual = Array(other.utf8)
        guard actual.starts(with: wanted) else { return false }
        if actual.count == wanted.count { return true }
        // `actual` is longer than `wanted` here, so `wanted.count` is a valid index.
        return wanted.last == UInt8(ascii: "/") || actual[wanted.count] == UInt8(ascii: "/")
    }
}

// MARK: - Effective policy

package enum VaultEffectivePolicy {
    /// nil when `active` is nil (a held new entry is not fillable). Every `VaultPolicyField` is
    /// the meet of `active`, `held` and `sibling`. `held == nil` (with no sibling) returns `active`
    /// unchanged. `sibling` joins the meet for policy fields only; its secret is never used.
    /// (Review fixes 2026-11-13, item 2) `narrowing`, the kept narrowing, joins the meet like the
    /// sibling.
    ///
    /// (V3, rule E of §6.2.3) `heldContent` says whether the held record's content may be used; it
    /// has no default, because a default of `true` would fail open. When it is true and `held` is
    /// newer than `active`, `version`, `clock`, `label`, `history` and `authoredBy` come from
    /// `held`, and, when `held` has `active`'s kind, so do `secret`, `username`, `totp` and
    /// `lineage`. When it is false, all nine come from `active`, so the secret, the username, the
    /// TOTP seed, the version (the fill's associated data and audit event), the label and the
    /// author all name one record. The replicator (`VaultReplicator.heldLendsContent`) passes false
    /// for a record held for a rotation, for one held for a reason this build does not know (fail
    /// closed), and (review fix R2, 2026-11-14) for one whose author was not a trusted Mac when it
    /// was held and whose content rotates against the `active` in force now, an item V2 wrote
    /// included.
    package static func effective(
        active: VaultEntry?, held: VaultEntry?, sibling: VaultEntry? = nil, narrowing: VaultEntry? = nil,
        heldContent: Bool
    ) -> VaultEntry? {
        guard let active else { return nil }
        if held == nil && sibling == nil && narrowing == nil { return active }

        var result = active
        if heldContent, let held, VaultOrder(held) > VaultOrder(active) {
            // Content from the newer record. Everything else is set from the meet below.
            result.version = held.version
            result.clock = held.clock
            result.label = held.label
            result.history = held.history
            result.authoredBy = held.authoredBy
            if held.kind.rawValue == active.kind.rawValue {
                result.secret = held.secret
                result.username = held.username
                result.totp = held.totp
                result.lineage = held.lineage
            }
        }

        for other in [held, sibling, narrowing].compactMap({ $0 }) {
            result = meet(result, other)
        }
        // A's kind and unknown fields, whatever the others say.
        result.kind = active.kind
        result.unknownFields = active.unknownFields
        return result
    }

    /// (Review fixes 2026-11-13, item 2) What of a held record was in force under `active`, for folding
    /// into the kept narrowing: H with A's kind and unknown fields (a kind change and unknown fields
    /// are widenings, never in force while held; the meet takes A's).
    package static func heldPolicy(_ held: VaultEntry, under active: VaultEntry) -> VaultEntry {
        var policy = held
        policy.kind = active.kind
        policy.unknownFields = active.unknownFields
        return policy
    }

    /// (Review fixes 2026-11-13, item 2) `record`'s policy folded into the kept narrowing `kept`: the
    /// meet of the two, policy fields only. The secret's value, the username, TOTP, history, label
    /// and signature are cleared (the narrowing never fills and is never sent), and unknown
    /// top-level fields are kept from both (the first seen wins on a shared name), so a restriction
    /// a newer build expressed keeps the entry unfillable here (choice 15). Identity, version and
    /// clock are `record`'s, so the item names the entry.
    package static func foldNarrowing(_ kept: VaultEntry?, _ record: VaultEntry) -> VaultEntry {
        var folded: VaultEntry
        if let kept {
            folded = meet(kept, record)
            for (name, value) in record.unknownFields where folded.unknownFields[name] == nil {
                folded.unknownFields[name] = value
            }
        } else {
            folded = record
        }
        folded.id = record.id
        folded.version = max(kept?.version ?? 0, record.version)
        folded.clock = record.clock
        folded.label = ""
        folded.secret = VaultSecret(field: record.secret.field, value: "")
        folded.username = nil
        folded.totp = nil
        folded.history = []
        folded.authoredBy = nil
        return folded
    }

    /// `base` with every policy field met with `other`'s; every other field from `base`.
    static func meet(_ base: VaultEntry, _ other: VaultEntry) -> VaultEntry {
        var result = base

        result.bindings = meetBindings(base.bindings, other.bindings)
        result.ssoOrigins = intersection(base.ssoOrigins, other.ssoOrigins)
        result.revealUsername = base.revealUsername && other.revealUsername

        result.grant.mode =
            VaultPolicyDiff.modeRank(other.grant.mode) < VaultPolicyDiff.modeRank(base.grant.mode)
            ? other.grant.mode : base.grant.mode
        result.grant.devices = intersection(base.grant.devices, other.grant.devices)
        result.grant.executors = intersection(base.grant.executors, other.grant.executors)
        result.grant.minTier = min(base.grant.minTier, other.grant.minTier)
        switch (base.grant.products, other.grant.products) {
        case (nil, let x), (let x, nil):
            result.grant.products = x
        case (.some(let a), .some(let b)):
            result.grant.products = intersection(a, b)
        }

        result.limits.perHour = min(base.limits.perHour, other.limits.perHour)
        result.limits.perDay = min(base.limits.perDay, other.limits.perDay)
        result.limits.concurrent = min(base.limits.concurrent, other.limits.concurrent)
        switch (base.limits.window, other.limits.window) {
        case (nil, let x), (let x, nil):
            result.limits.window = x
        case (.some(let a), .some(let b)):
            // The windows in both; an empty list allows nothing.
            result.limits.window = a.filter { b.contains($0) }
        }
        // nil (and a date that is not a number) never expires, so the other side wins.
        result.limits.notAfter =
            VaultPolicyDiff.notAfterKey(other.limits.notAfter)
                < VaultPolicyDiff.notAfterKey(base.limits.notAfter)
            ? other.limits.notAfter : base.limits.notAfter
        // nil if either is nil; else the earlier expiry, with its renewedBy.
        switch (base.grantLease, other.grantLease) {
        case (nil, _), (_, nil):
            result.grantLease = nil
        case (.some(let a), .some(let b)):
            result.grantLease =
                VaultPolicyDiff.leaseKey(b) < VaultPolicyDiff.leaseKey(a) ? b : a
        }

        // delivery: the devices in both, each autoAccept the AND.
        result.delivery = base.delivery.compactMap { mine in
            let theirs = other.delivery.filter { sameText($0.deviceID, mine.deviceID) }
            guard !theirs.isEmpty else { return nil }
            return VaultDelivery(
                deviceID: mine.deviceID,
                autoAccept: mine.autoAccept && theirs.allSatisfy(\.autoAccept))
        }
        return result
    }

    /// Active bindings covered by some held binding, plus held bindings covered by some active
    /// binding, without exact duplicates, in that order.
    static func meetBindings(_ a: [VaultBinding], _ b: [VaultBinding]) -> [VaultBinding] {
        let candidates =
            a.filter { mine in b.contains { $0.covers(mine) } }
            + b.filter { theirs in a.contains { $0.covers(theirs) } }
        var result: [VaultBinding] = []
        for binding in candidates where !result.contains(binding) {
            result.append(binding)
        }
        return result
    }

    /// The elements of `a` (in `a`'s order) that `b` holds, byte for byte.
    static func intersection(_ a: [String], _ b: [String]) -> [String] {
        let other = Set(b.map(VaultBytes.init))
        return a.filter { other.contains(VaultBytes($0)) }
    }

    /// `entry.grantLease` extended by a local renewal for the same `version` (V2-D1: V4's
    /// transport writes the renewal); the later `expiresAt` wins, with its `renewedBy`. A
    /// renewal never creates a lease the entry does not carry, and an expiry that is not a number
    /// never wins.
    package static func effectiveLease(
        _ entry: VaultEntry, renewal: VaultLeaseRenewal?
    ) -> VaultGrantLease? {
        guard let lease = entry.grantLease else { return nil }
        guard let renewal, renewal.version == entry.version else { return lease }
        let renewed = VaultGrantLease(expiresAt: renewal.expiresAt, renewedBy: renewal.renewedBy)
        return VaultPolicyDiff.leaseKey(renewed) > VaultPolicyDiff.leaseKey(lease) ? renewed : lease
    }
}
