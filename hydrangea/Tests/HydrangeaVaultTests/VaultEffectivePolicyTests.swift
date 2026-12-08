import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaVault

// `VaultBinding.covers`, `VaultPolicyDiff` field by field, the meet and the effective lease
// (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §6.1.4 W2, the "Wider and the meet" table).

private typealias F = VaultArrivalFixture

private func web(
    _ host: String, match: VaultWebBinding.Match = .exactHost, scheme: String = "https", port: Int? = nil,
    path: String? = nil, allowInsecure: Bool = false
) -> VaultBinding {
    .web(
        VaultWebBinding(
            scheme: scheme, host: host, port: port, match: match, path: path, allowInsecure: allowInsecure))
}

private func base(_ edit: (inout VaultEntry) -> Void = { _ in }) -> VaultEntry {
    F.entry(version: 1, author: F.macAuthor, delivery: F.delivery(F.macAuthor, F.receiverMac), edit)
}

// MARK: - covers

// MARK: - The policy diff

/// One policy field, with a narrower and a wider value of it.
struct VaultPolicyFieldCase: Sendable, CustomTestStringConvertible {
    let field: VaultPolicyField
    let narrow: @Sendable (inout VaultEntry) -> Void
    let wide: @Sendable (inout VaultEntry) -> Void
    /// `kind` and `unknownFields` widen in both directions (any change).
    var symmetric: Bool { field == .kind || field == .unknownFields }
    var testDescription: String { field.rawValue }

    static let all: [VaultPolicyFieldCase] = [
        .init(field: .kind, narrow: { $0.kind = .webLogin }, wide: { $0.kind = .apiToken }),
        .init(
            field: .bindings, narrow: { $0.bindings = [web("login.example.com")] },
            wide: { $0.bindings = [web("login.example.com", match: .registrableDomain)] }),
        .init(field: .ssoOrigins, narrow: { $0.ssoOrigins = [] }, wide: { $0.ssoOrigins = ["accounts.example.com"] }),
        .init(field: .revealUsername, narrow: { $0.revealUsername = false }, wide: { $0.revealUsername = true }),
        .init(field: .grantMode, narrow: { $0.grant.mode = .perUse }, wide: { $0.grant.mode = .standing }),
        .init(field: .grantDevices, narrow: { $0.grant.devices = ["a"] }, wide: { $0.grant.devices = ["a", "b"] }),
        .init(field: .grantExecutors, narrow: { $0.grant.executors = ["x"] }, wide: { $0.grant.executors = ["x", "y"] }),
        .init(field: .grantMinTier, narrow: { $0.grant.minTier = .B }, wide: { $0.grant.minTier = .C }),
        .init(field: .grantProducts, narrow: { $0.grant.products = ["p"] }, wide: { $0.grant.products = nil }),
        .init(field: .limitsPerHour, narrow: { $0.limits.perHour = 6 }, wide: { $0.limits.perHour = 7 }),
        .init(field: .limitsPerDay, narrow: { $0.limits.perDay = 30 }, wide: { $0.limits.perDay = 31 }),
        .init(field: .limitsConcurrent, narrow: { $0.limits.concurrent = 1 }, wide: { $0.limits.concurrent = 2 }),
        .init(
            field: .limitsWindow,
            narrow: {
                $0.limits.window = [VaultTimeWindow(weekdays: [1], startMinute: 0, endMinute: 60, timeZone: "UTC")]
            }, wide: { $0.limits.window = nil }),
        .init(
            field: .limitsNotAfter, narrow: { $0.limits.notAfter = VaultTestData.date(800_000_000) },
            wide: { $0.limits.notAfter = nil }),
        .init(
            field: .grantLease,
            narrow: { $0.grantLease = VaultGrantLease(expiresAt: VaultTestData.date(800_000_000), renewedBy: "r") },
            wide: { $0.grantLease = VaultGrantLease(expiresAt: VaultTestData.date(800_000_001), renewedBy: "r") }),
        .init(field: .unknownFields, narrow: { $0.unknownFields = [:] }, wide: { $0.unknownFields = ["f": .bool(true)] }),
        .init(
            field: .delivery, narrow: { $0.delivery = [VaultDelivery(deviceID: "a")] },
            wide: { $0.delivery = [VaultDelivery(deviceID: "a"), VaultDelivery(deviceID: "b")] }),
    ]
}

@Suite("vault policy diff")
struct VaultPolicyDiffTests {
    @Test("each field alone: widened one way, narrowed the other, unchanged against itself", arguments: VaultPolicyFieldCase.all)
    func alone(_ field: VaultPolicyFieldCase) {
        let narrow = base(field.narrow)
        let wide = base(field.wide)
        let up = VaultPolicyDiff.compare(from: narrow, to: wide)
        #expect(up.widened == [field.field])
        #expect(up.narrowed.isEmpty)
        #expect(!up.rotated)
        let down = VaultPolicyDiff.compare(from: wide, to: narrow)
        if field.symmetric {
            #expect(down.widened == [field.field])
            #expect(down.narrowed.isEmpty)
        } else {
            #expect(down.narrowed == [field.field])
            #expect(down.widened.isEmpty)
        }
        #expect(VaultPolicyDiff.compare(from: narrow, to: narrow) == VaultPolicyDiff())
        #expect(VaultPolicyDiff.compare(from: wide, to: wide) == VaultPolicyDiff())
    }

    @Test("dates that are not numbers fail closed: notAfter NaN is the widest, a NaN lease the narrowest")
    func nonNumberDates() {
        let dated = base { $0.limits.notAfter = VaultTestData.date(800_000_000) }
        let nan = base { $0.limits.notAfter = Date(timeIntervalSinceReferenceDate: .nan) }
        #expect(VaultPolicyDiff.compare(from: dated, to: nan).widened == [.limitsNotAfter])
        let minusInfinity = base { $0.limits.notAfter = Date(timeIntervalSinceReferenceDate: -.infinity) }
        #expect(VaultPolicyDiff.compare(from: dated, to: minusInfinity).narrowed == [.limitsNotAfter])
        let nanLease = base { $0.grantLease = VaultGrantLease(expiresAt: Date(timeIntervalSinceReferenceDate: .nan), renewedBy: "r") }
        #expect(VaultPolicyDiff.compare(from: nanLease, to: base()).widened == [.grantLease])
        #expect(VaultPolicyDiff.compare(from: base(), to: nanLease).narrowed == [.grantLease])
    }

}

// MARK: - The meet

@Suite("vault effective policy")
struct VaultEffectivePolicyTests {
    @Test("the meet table, field by field")
    func meetTable() throws {
        let a = base {
            $0.bindings = [web("login.example.com"), web("other.example.com"), web("example.org", match: .registrableDomain)]
            $0.ssoOrigins = ["a.example.com", "b.example.com"]
            $0.revealUsername = true
            $0.grant = VaultGrant(mode: .standing, devices: ["d1", "d2"], executors: ["x1", "x2"], minTier: .C, products: nil)
            $0.limits = VaultLimits(
                perHour: 10, perDay: 5, window: nil, notAfter: VaultTestData.date(900_000_000), concurrent: 3)
            $0.grantLease = VaultGrantLease(expiresAt: VaultTestData.date(800_000_000), renewedBy: "ra")
            $0.delivery = [VaultDelivery(deviceID: "m1", autoAccept: true), VaultDelivery(deviceID: "m2", autoAccept: true)]
        }
        let window = VaultTimeWindow(weekdays: [1, 2], startMinute: 0, endMinute: 600, timeZone: "UTC")
        var h = base {
            $0.bindings = [web("example.com", match: .registrableDomain), web("www.example.org")]
            $0.ssoOrigins = ["b.example.com", "c.example.com"]
            $0.revealUsername = false
            $0.grant = VaultGrant(mode: .perUse, devices: ["d2", "d3"], executors: ["x2"], minTier: .A, products: ["p"])
            $0.limits = VaultLimits(perHour: 2, perDay: 50, window: [window], notAfter: nil, concurrent: 1)
            $0.grantLease = VaultGrantLease(expiresAt: VaultTestData.date(700_000_000), renewedBy: "rh")
            $0.delivery = [VaultDelivery(deviceID: "m2", autoAccept: false), VaultDelivery(deviceID: "m3", autoAccept: true)]
        }
        h.version = 2
        h.clock.ms += 1000
        let e = try #require(VaultEffectivePolicy.effective(active: a, held: h, heldContent: true))
        #expect(e.bindings == [web("login.example.com"), web("other.example.com"), web("www.example.org")])
        #expect(e.ssoOrigins == ["b.example.com"])
        #expect(e.revealUsername == false)
        #expect(e.grant.mode == .perUse)
        #expect(e.grant.devices == ["d2"])
        #expect(e.grant.executors == ["x2"])
        #expect(e.grant.minTier == .A)
        #expect(e.grant.products == ["p"])
        #expect(e.limits.perHour == 2)
        #expect(e.limits.perDay == 5)
        #expect(e.limits.concurrent == 1)
        #expect(e.limits.window == [window])
        #expect(e.limits.notAfter == VaultTestData.date(900_000_000))
        #expect(e.grantLease == VaultGrantLease(expiresAt: VaultTestData.date(700_000_000), renewedBy: "rh"))
        #expect(e.delivery == [VaultDelivery(deviceID: "m2", autoAccept: false)])
        // Content from the newer record.
        #expect(e.version == 2)
    }

    @Test("content comes from the newer record, except that a kind change keeps A's secret fields")
    func content() throws {
        let a = base()
        var h = base { $0.secret = .password("newer"); $0.username = "newer-user"; $0.label = "Newer label" }
        h.version = 2
        let e = try #require(VaultEffectivePolicy.effective(active: a, held: h, heldContent: true))
        #expect(e.secret == .password("newer"))
        #expect(e.username == "newer-user")
        #expect(e.label == "Newer label")

        var kindChange = h
        kindChange.kind = .totpSeed
        kindChange.totp = VaultTOTP(seedBase32: "JBSWY3DPEHPK3PXP")
        let k = try #require(VaultEffectivePolicy.effective(active: a, held: kindChange, heldContent: true))
        #expect(k.kind == .webLogin)
        #expect(k.secret == a.secret)
        #expect(k.username == a.username)
        #expect(k.totp == nil)
        #expect(k.lineage == a.lineage)

        // (V3, rule E) Held content not used: all nine content fields come from A, so the secret, the username, the
        // TOTP, the lineage, the version (the fill's associated data), the clock, the label, the history and the author
        // name one record. The policy is still the meet.
        var rotated = base {
            $0.secret = .password("held-rotation")
            $0.username = "held-user"
            $0.label = "Held label"
            $0.totp = VaultTOTP(seedBase32: "GEZDGNBVGY3TQOJQ")
            $0.lineage = VaultTestData.date(790_000_000)
            $0.history = [VaultHistoryItem(
                secret: .password("held-history"), lineage: VaultTestData.lineage,
                replacedAt: VaultTestData.date(790_000_000))]
            $0.authoredBy = VaultAuthorship(deviceID: "held-author", signature: Data(repeating: 1, count: 64))
            $0.grant.mode = .disabled
        }
        rotated.version = 2
        rotated.clock.ms += 1000
        let r = try #require(VaultEffectivePolicy.effective(active: a, held: rotated, heldContent: false))
        #expect(r.secret == a.secret)
        let sameUsername = r.username == a.username
        #expect(sameUsername, "username is not A's")
        #expect(r.totp == a.totp)
        #expect(r.lineage == a.lineage)
        #expect(r.version == a.version)
        #expect(r.clock == a.clock)
        #expect(r.label == a.label)
        #expect(r.history == a.history)
        #expect(r.authoredBy == a.authoredBy)
        #expect(r.grant.mode == .disabled)
        // The same held record with its content allowed lends all nine.
        let lent = try #require(VaultEffectivePolicy.effective(active: a, held: rotated, heldContent: true))
        #expect(lent.secret == rotated.secret)
        #expect(lent.totp == rotated.totp)
        #expect(lent.version == 2)
        #expect(lent.clock == rotated.clock)
        #expect(lent.history == rotated.history)
        #expect(lent.authoredBy == rotated.authoredBy)
        #expect(lent.grant.mode == .disabled)
    }

    @Test("(Review fix R2) heldContent decides only for a newer held record; an older one lends nothing either way, and both meet")
    func heldContentOnlyForANewerHeld() throws {
        // A at version 6; a held record at version 5 with other content and a narrower grant.
        var a = base { $0.secret = .password("active-secret") }
        a.version = 6
        a.clock.ms += 2000
        var older = base {
            $0.secret = .password("older-held-secret")
            $0.label = "Older held"
            $0.grant.mode = .disabled
        }
        older.version = 5
        older.clock.ms += 1000
        for allowed in [true, false] {
            let e = try #require(VaultEffectivePolicy.effective(active: a, held: older, heldContent: allowed))
            #expect(e.secret == a.secret, "heldContent \(allowed)")
            #expect(e.version == 6)
            #expect(e.label == a.label)
            #expect(e.grant.mode == .disabled, "the held record's narrowing is in force either way")
        }
        // The same record at version 7 (newer than A): lent only when allowed; the meet either way.
        var newer = older
        newer.version = 7
        newer.clock.ms += 2000
        let lent = try #require(VaultEffectivePolicy.effective(active: a, held: newer, heldContent: true))
        #expect(lent.secret == newer.secret)
        #expect(lent.version == 7)
        let withheld = try #require(VaultEffectivePolicy.effective(active: a, held: newer, heldContent: false))
        #expect(withheld.secret == a.secret)
        #expect(withheld.version == 6)
        #expect(withheld.grant.mode == .disabled)
    }

    @Test("a sibling joins the meet for policy only; its secret is never used")
    func sibling() throws {
        let a = base { $0.grant.mode = .standing }
        var sibling = base { $0.grant.mode = .disabled; $0.secret = .password("sibling-secret") }
        sibling.clock.ms -= 1
        let e = try #require(VaultEffectivePolicy.effective(active: a, held: nil, sibling: sibling, heldContent: true))
        #expect(e.grant.mode == .disabled)
        #expect(e.secret == a.secret)
        // With a held record as well.
        var h = base { $0.grant.mode = .standing; $0.limits.perHour = 1 }
        h.version = 2
        let e2 = try #require(VaultEffectivePolicy.effective(active: a, held: h, sibling: sibling, heldContent: true))
        #expect(e2.grant.mode == .disabled)
        #expect(e2.limits.perHour == 1)
    }

    // MARK: The kept narrowing (review fixes 2026-11-13, item 2)

    // MARK: Lease

}
