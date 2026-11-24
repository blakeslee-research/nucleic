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

@Suite("vault binding cover")
struct VaultBindingCoverTests {
    @Test("exact host covers only the same exact host")
    func exactHost() {
        #expect(web("login.example.com").covers(web("login.example.com")))
        #expect(!web("login.example.com").covers(web("www.example.com")))
        #expect(!web("login.example.com").covers(web("login.example.com", match: .registrableDomain)))
        #expect(web("xn--bcher-kva.example").covers(web("xn--bcher-kva.example")))
        #expect(!web("xn--bcher-kva.example").covers(web("bcher-kva.example")))
    }

    @Test("registrable domain covers every host and match under the same registrable domain (PSL)")
    func registrableDomain() {
        let example = web("www.example.com", match: .registrableDomain)
        #expect(example.covers(web("login.example.com")))
        #expect(example.covers(web("example.com")))
        #expect(example.covers(web("a.b.example.com", match: .registrableDomain)))
        #expect(!example.covers(web("example.org")))
        let bbc = web("shop.bbc.co.uk", match: .registrableDomain)
        #expect(bbc.covers(web("news.bbc.co.uk")))
        #expect(!bbc.covers(web("itv.co.uk")))
        let user = web("user.github.io", match: .registrableDomain)
        #expect(user.covers(web("www.user.github.io")))
        #expect(!user.covers(web("other.github.io")))
        // A bare public suffix or an IP literal has no registrable domain and covers nothing.
        #expect(!web("github.io", match: .registrableDomain).covers(web("user.github.io")))
        #expect(!web("co.uk", match: .registrableDomain).covers(web("bbc.co.uk")))
        #expect(!web("192.168.1.10", match: .registrableDomain).covers(web("192.168.1.10")))
    }

    @Test("scheme, port, path and allowInsecure")
    func schemePortPath() {
        #expect(web("a.example.com", port: 443).covers(web("a.example.com")))
        #expect(web("a.example.com").covers(web("a.example.com", port: 443)))
        #expect(!web("a.example.com").covers(web("a.example.com", port: 8443)))
        #expect(!web("a.example.com", scheme: "http", allowInsecure: true).covers(web("a.example.com")))
        #expect(
            web("localhost", scheme: "http", port: 80, allowInsecure: true)
                .covers(web("localhost", scheme: "http", allowInsecure: true)))
        #expect(
            !web("localhost", scheme: "http").covers(web("localhost", scheme: "http", allowInsecure: true)))
        #expect(web("a.example.com").covers(web("a.example.com", path: "/app")))
        #expect(web("a.example.com", path: "/app").covers(web("a.example.com", path: "/app/x")))
        #expect(web("a.example.com", path: "/app").covers(web("a.example.com", path: "/app")))
        #expect(web("a.example.com", path: "/app/").covers(web("a.example.com", path: "/app/x")))
        #expect(!web("a.example.com", path: "/app").covers(web("a.example.com", path: "/application")))
        #expect(!web("a.example.com", path: "/app").covers(web("a.example.com")))
        #expect(!web("a.example.com", path: "/app/x").covers(web("a.example.com", path: "/app")))
    }

    @Test("app bindings: same bundle or executable; a nil team or AT-SPI name covers any")
    func apps() {
        #expect(VaultBinding.appMacOS(bundleID: "com.a", teamID: nil).covers(.appMacOS(bundleID: "com.a", teamID: "T")))
        #expect(VaultBinding.appMacOS(bundleID: "com.a", teamID: "T").covers(.appMacOS(bundleID: "com.a", teamID: "T")))
        #expect(!VaultBinding.appMacOS(bundleID: "com.a", teamID: "T").covers(.appMacOS(bundleID: "com.a", teamID: nil)))
        #expect(!VaultBinding.appMacOS(bundleID: "com.a", teamID: nil).covers(.appMacOS(bundleID: "com.b", teamID: nil)))
        #expect(VaultBinding.appLinux(executable: "/bin/a", atspiName: nil).covers(.appLinux(executable: "/bin/a", atspiName: "A")))
        #expect(!VaultBinding.appLinux(executable: "/bin/a", atspiName: "A").covers(.appLinux(executable: "/bin/a", atspiName: "B")))
        #expect(!VaultBinding.appLinux(executable: "/bin/a", atspiName: nil).covers(.appLinux(executable: "/bin/b", atspiName: nil)))
        #expect(!VaultBinding.appMacOS(bundleID: "com.a", teamID: nil).covers(web("a.example.com")))
        #expect(!web("a.example.com").covers(.appLinux(executable: "/bin/a", atspiName: nil)))
    }
}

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
    @Test("every policy field has a case")
    func complete() {
        #expect(Set(VaultPolicyFieldCase.all.map(\.field)) == Set(VaultPolicyField.allCases))
        #expect(VaultPolicyFieldCase.all.count == VaultPolicyField.allCases.count)
    }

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

    @Test("fields mixed: every field widened at once, then every field narrowed at once")
    func allAtOnce() {
        let narrow = base { entry in VaultPolicyFieldCase.all.forEach { $0.narrow(&entry) } }
        let wide = base { entry in VaultPolicyFieldCase.all.forEach { $0.wide(&entry) } }
        #expect(VaultPolicyDiff.compare(from: narrow, to: wide).widened == Set(VaultPolicyField.allCases))
        let down = VaultPolicyDiff.compare(from: wide, to: narrow)
        #expect(down.widened == [.kind, .unknownFields])
        #expect(down.narrowed == Set(VaultPolicyField.allCases).subtracting([.kind, .unknownFields]))
    }

    @Test("a set field can be both widened and narrowed; one field narrowed and another widened")
    func mixed() {
        let a = base { $0.grant.devices = ["a"] }
        let b = base { $0.grant.devices = ["b"] }
        let swap = VaultPolicyDiff.compare(from: a, to: b)
        #expect(swap.widened == [.grantDevices])
        #expect(swap.narrowed == [.grantDevices])
        let both = VaultPolicyDiff.compare(
            from: base(), to: base { $0.limits.perDay = 1; $0.revealUsername = true })
        #expect(both.widened == [.revealUsername])
        #expect(both.narrowed == [.limitsPerDay])
        #expect(both.fieldNames == ["revealUsername"])
        let narrowOnly = VaultPolicyDiff.compare(from: base(), to: base { $0.limits.perDay = 1; $0.grant.mode = .disabled })
        #expect(narrowOnly.fieldNames == ["grantMode", "limitsPerDay"])
    }

    @Test("delivery (V2-D9): a device added or autoAccept on widens; removed or autoAccept off narrows")
    func delivery() {
        let off = base { $0.delivery = [VaultDelivery(deviceID: "a")] }
        let on = base { $0.delivery = [VaultDelivery(deviceID: "a", autoAccept: true)] }
        #expect(VaultPolicyDiff.compare(from: off, to: on).widened == [.delivery])
        #expect(VaultPolicyDiff.compare(from: on, to: off).narrowed == [.delivery])
        let removed = base { $0.delivery = [] }
        #expect(VaultPolicyDiff.compare(from: off, to: removed).narrowed == [.delivery])
        // A duplicate device can only add widenings.
        let duplicated = base { $0.delivery = [VaultDelivery(deviceID: "a"), VaultDelivery(deviceID: "a", autoAccept: true)] }
        #expect(VaultPolicyDiff.compare(from: off, to: duplicated).widened == [.delivery])
    }

    @Test("lease: nil to a lease widens, a lease to nil narrows, renewedBy alone is neutral")
    func lease() {
        let none = base { $0.grantLease = nil }
        let lease = base { $0.grantLease = VaultGrantLease(expiresAt: VaultTestData.date(800_000_000), renewedBy: "r") }
        let other = base { $0.grantLease = VaultGrantLease(expiresAt: VaultTestData.date(800_000_000), renewedBy: "s") }
        #expect(VaultPolicyDiff.compare(from: none, to: lease).widened == [.grantLease])
        #expect(VaultPolicyDiff.compare(from: lease, to: none).narrowed == [.grantLease])
        #expect(VaultPolicyDiff.compare(from: lease, to: other) == VaultPolicyDiff())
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

    @Test("rotation: secret, username, TOTP or lineage, compared byte for byte; label and history are not")
    func rotation() {
        #expect(VaultPolicyDiff.compare(from: base(), to: base { $0.secret = .password("other") }) == VaultPolicyDiff(rotated: true))
        #expect(VaultPolicyDiff.compare(from: base(), to: base { $0.secret = .token("arrival-password-1") }).rotated)
        #expect(VaultPolicyDiff.compare(from: base(), to: base { $0.username = nil }).rotated)
        #expect(VaultPolicyDiff.compare(from: base(), to: base { $0.totp = VaultTOTP(seedBase32: "JBSWY3DP") }).rotated)
        #expect(VaultPolicyDiff.compare(from: base(), to: base { $0.lineage = VaultTestData.date(790_000_000) }).rotated)
        let nfc = base { $0.secret = .password("caf\u{E9}") }
        let nfd = base { $0.secret = .password("cafe\u{301}") }
        #expect(VaultPolicyDiff.compare(from: nfc, to: nfd).rotated)
        #expect(VaultPolicyDiff.compare(from: base(), to: base { $0.label = "x"; $0.history = [] }) == VaultPolicyDiff())
    }
}

// MARK: - The meet

@Suite("vault effective policy")
struct VaultEffectivePolicyTests {
    @Test("no active record is not fillable; no held record returns the active one unchanged")
    func trivial() {
        #expect(VaultEffectivePolicy.effective(active: nil, held: base(), heldContent: true) == nil)
        #expect(VaultEffectivePolicy.effective(active: nil, held: base(), heldContent: false) == nil)
        let active = base { $0.grant.mode = .standing }
        let result = VaultEffectivePolicy.effective(active: active, held: nil, heldContent: true)
        #expect(result.map(vaultCanonical) == vaultCanonical(active))
    }

    @Test("the meet of each field: the narrower side wins", arguments: VaultPolicyFieldCase.all)
    func meetPerField(_ field: VaultPolicyFieldCase) {
        let narrow = base(field.narrow)
        var wide = base(field.wide)
        wide.version = 2
        wide.clock.ms += 1000
        // Whichever side is narrow, the effective entry's policy is the narrow one (kind and unknown
        // fields: always A's).
        let heldWide = VaultEffectivePolicy.effective(active: narrow, held: wide, heldContent: true)
        let heldNarrow = VaultEffectivePolicy.effective(active: wide, held: narrow, heldContent: true)
        #expect(heldWide.map { VaultPolicyDiff.compare(from: narrow, to: $0).widened } == [])
        if !field.symmetric {
            #expect(heldNarrow.map { VaultPolicyDiff.compare(from: narrow, to: $0).widened } == [])
        }
    }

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

    @Test("two window lists meet to the windows in both, possibly none; a nil lease on either side is nil")
    func emptyMeets() throws {
        let w1 = VaultTimeWindow(weekdays: [1], startMinute: 0, endMinute: 60, timeZone: "UTC")
        let w2 = VaultTimeWindow(weekdays: [2], startMinute: 0, endMinute: 60, timeZone: "UTC")
        let a = base { $0.limits.window = [w1] }
        var h = base { $0.limits.window = [w2]; $0.grantLease = nil }
        h.version = 2
        let e = try #require(VaultEffectivePolicy.effective(active: a, held: h, heldContent: true))
        #expect(e.limits.window == [])
        #expect(e.grantLease == nil)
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

    @Test("A's unknown fields and kind are kept")
    func unknownAndKind() throws {
        var a = base()
        a.unknownFields["mine"] = .string("a")
        var h = base { $0.kind = .apiToken }
        h.unknownFields["theirs"] = .string("h")
        h.version = 2
        let e = try #require(VaultEffectivePolicy.effective(active: a, held: h, heldContent: true))
        #expect(e.unknownFieldNames == ["mine"])
        #expect(e.kind == .webLogin)
    }

    // MARK: The kept narrowing (review fixes 2026-11-13, item 2)

    @Test("the kept narrowing joins the meet; folding keeps policy only, the narrower of each field, and unknown fields")
    func keptNarrowing() throws {
        let a = base { $0.grant.mode = .standing }
        var first = base {
            $0.grant.mode = .disabled
            $0.secret = .password("first-secret")
            $0.username = "first-user"
        }
        first.unknownFields["futureA"] = .bool(true)
        let second = base {
            $0.grant.mode = .standing
            $0.limits.perHour = 1
            $0.version = 3
        }
        let once = VaultEffectivePolicy.foldNarrowing(nil, first)
        #expect(once.secret.value.isEmpty && once.username == nil && once.totp == nil && once.history.isEmpty)
        #expect(once.label.isEmpty && once.authoredBy == nil)
        let twice = VaultEffectivePolicy.foldNarrowing(once, second)
        #expect(twice.grant.mode == .disabled)
        #expect(twice.limits.perHour == 1)
        #expect(twice.unknownFieldNames == ["futureA"])
        #expect(twice.version == 3)
        let e = try #require(VaultEffectivePolicy.effective(active: a, held: nil, narrowing: twice, heldContent: true))
        #expect(e.grant.mode == .disabled)
        #expect(e.limits.perHour == 1)
        // A's secret and kind, never the narrowing's.
        #expect(e.secret == a.secret)
        #expect(e.unknownFieldNames.isEmpty)
        #expect(VaultEffectivePolicy.effective(active: a, held: nil, narrowing: nil, heldContent: true) == a)
    }

    @Test("the classification base: A met with the sibling and kept narrowing, and with H only when the arrival is newer")
    func policyBase() throws {
        let a = try F.stored(try F.signed(base { $0.grant.mode = .standing }, by: F.macAuthor), at: F.receiverMac)
        let held = try F.stored(
            try F.signed(base { $0.version = 3; $0.limits.perHour = 1; $0.grant.mode = .standing }, by: F.macAuthor),
            at: F.receiverMac)
        let view = VaultLocalView(active: a, held: held)
        let older = VaultOrder(version: 2, clock: VaultEntryClock(ms: 0, deviceID: F.macAuthor.deviceID))
        let newer = VaultOrder(version: 4, clock: VaultEntryClock(ms: 0, deviceID: F.macAuthor.deviceID))
        #expect(view.policyBase(forArrivalAt: older) == nil)
        #expect(view.policyBase(forArrivalAt: newer)?.limits.perHour == 1)
        #expect(VaultLocalView(active: a).policyBase(forArrivalAt: newer) == nil)
        #expect(VaultLocalView(held: held).policyBase(forArrivalAt: newer) == nil)
    }

    // MARK: Lease

    @Test("effective lease: a later renewal for the same version extends it, with its renewedBy")
    func effectiveLease() {
        let lease = VaultGrantLease(expiresAt: VaultTestData.date(800_000_000), renewedBy: "relay-mac")
        let entry = base { $0.grantLease = lease; $0.version = 4 }
        let later = VaultLeaseRenewal(version: 4, expiresAt: VaultTestData.date(800_100_000), renewedBy: "receiver-mac")
        #expect(
            VaultEffectivePolicy.effectiveLease(entry, renewal: later)
                == VaultGrantLease(expiresAt: VaultTestData.date(800_100_000), renewedBy: "receiver-mac"))
        #expect(VaultEffectivePolicy.effectiveLease(entry, renewal: nil) == lease)
        let earlier = VaultLeaseRenewal(version: 4, expiresAt: VaultTestData.date(799_000_000), renewedBy: "x")
        #expect(VaultEffectivePolicy.effectiveLease(entry, renewal: earlier) == lease)
        let otherVersion = VaultLeaseRenewal(version: 3, expiresAt: VaultTestData.date(900_000_000), renewedBy: "x")
        #expect(VaultEffectivePolicy.effectiveLease(entry, renewal: otherVersion) == lease)
        let nan = VaultLeaseRenewal(version: 4, expiresAt: Date(timeIntervalSinceReferenceDate: .nan), renewedBy: "x")
        #expect(VaultEffectivePolicy.effectiveLease(entry, renewal: nan) == lease)
        // A renewal never creates a lease the entry does not carry.
        #expect(VaultEffectivePolicy.effectiveLease(base { $0.grantLease = nil; $0.version = 4 }, renewal: later) == nil)
    }
}
