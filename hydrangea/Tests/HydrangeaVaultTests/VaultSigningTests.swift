import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaVault

// Authorship signatures and their two domains (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md
// §6.1.1 item 3, §6.1.3 table A, §6.1.4 W2).

private typealias F = VaultArrivalFixture

@Suite("vault authorship signing")
struct VaultSigningTests {
    let author = F.macAuthor
    var key: Data { author.identity.signingPublicKey }

    func unsigned() -> VaultEntry {
        var entry = VaultTestData.webLogin()
        entry.clock.deviceID = author.deviceID
        entry.authoredBy = nil
        return entry
    }

    @Test("sign sets authoredBy and the signature verifies under its own domain only")
    func signAndVerify() throws {
        let entrySigned = try F.signed(unsigned(), by: author, domain: .entry)
        #expect(entrySigned.authoredBy?.deviceID == author.deviceID)
        #expect(entrySigned.authoredBy?.signature.count == 64)
        #expect(VaultAuthorship.verifiedDomain(of: entrySigned, signingPublicKey: key) == .entry)

        let stub = try F.signed(unsigned(), by: author, domain: .withdrawal)
        #expect(VaultAuthorship.verifiedDomain(of: stub, signingPublicKey: key) == .withdrawal)

        // Everything but the signature is the same, so the domain alone separates them.
        var swapped = entrySigned
        swapped.authoredBy?.signature = stub.authoredBy!.signature
        #expect(VaultAuthorship.verifiedDomain(of: swapped, signingPublicKey: key) == .withdrawal)
        // The signer's own closure sees exactly the signed bytes.
        var seen = Data()
        _ = try VaultAuthorship.sign(unsigned(), domain: .entry, deviceID: author.deviceID) { bytes in
            seen = bytes
            return try author.identity.sign(bytes)
        }
        #expect(seen == (try VaultAuthorship.signedBytes(for: unsigned(), domain: .entry)))
    }

    @Test("verifiedDomain fails closed: no authoredBy, a wrong key, wrong lengths")
    func failsClosed() throws {
        let signed = try F.signed(unsigned(), by: author)
        #expect(VaultAuthorship.verifiedDomain(of: unsigned(), signingPublicKey: key) == nil)
        #expect(VaultAuthorship.verifiedDomain(of: signed, signingPublicKey: F.relay.identity.signingPublicKey) == nil)
        #expect(VaultAuthorship.verifiedDomain(of: signed, signingPublicKey: Data(key.prefix(31))) == nil)
        #expect(VaultAuthorship.verifiedDomain(of: signed, signingPublicKey: key + Data([0])) == nil)
        #expect(VaultAuthorship.verifiedDomain(of: signed, signingPublicKey: Data()) == nil)
        // The X25519 key of the same device is not its signing key.
        #expect(VaultAuthorship.verifiedDomain(of: signed, signingPublicKey: author.identity.staticPublicKey) == nil)
        for signature in [
            Data(), Data(signed.authoredBy!.signature.prefix(63)), signed.authoredBy!.signature + Data([0]),
            Data(repeating: 0, count: 64), Data(repeating: 0xff, count: 64),
        ] {
            var bad = signed
            bad.authoredBy?.signature = signature
            #expect(VaultAuthorship.verifiedDomain(of: bad, signingPublicKey: key) == nil)
        }
    }

    /// One edit per field of the record, nested ones included.
    static let tampers: [(name: String, edit: @Sendable (inout VaultEntry) -> Void)] = [
        ("id", { $0.id = VaultTestData.uuid(77) }),
        ("version", { $0.version += 1 }),
        ("clock.ms", { $0.clock.ms += 1 }),
        ("clock.counter", { $0.clock.counter += 1 }),
        ("clock.deviceID", { $0.clock.deviceID = "device-fixture-b" }),
        ("lineage", { $0.lineage = $0.lineage.addingTimeInterval(1) }),
        ("label", { $0.label += "!" }),
        ("kind", { $0.kind = .apiToken }),
        ("username", { $0.username = nil }),
        ("revealUsername", { $0.revealUsername.toggle() }),
        ("secret.value", { $0.secret.value += "!" }),
        ("secret.field", { $0.secret.field = .token }),
        ("totp", { $0.totp = VaultTOTP(seedBase32: "JBSWY3DPEHPK3PXP") }),
        ("bindings.match", { $0.bindings[0] = .web(VaultWebBinding(host: "login.example.com", match: .registrableDomain)) }),
        ("bindings.order", { $0.bindings.reverse() }),
        ("bindings.added", { $0.bindings.append(.appMacOS(bundleID: "com.example.evil", teamID: nil)) }),
        ("ssoOrigins", { $0.ssoOrigins.append("evil.example.com") }),
        ("delivery.added", { $0.delivery.append(VaultDelivery(deviceID: "device-fixture-z")) }),
        ("delivery.autoAccept", { $0.delivery[0].autoAccept.toggle() }),
        ("grant.mode", { $0.grant.mode = .perUse }),
        ("grant.devices", { $0.grant.devices.append("device-fixture-z") }),
        ("grant.executors", { $0.grant.executors.append("executor-class.evil") }),
        ("grant.minTier", { $0.grant.minTier = .C }),
        ("grant.products", { $0.grant.products = nil }),
        ("limits.perHour", { $0.limits.perHour += 1 }),
        ("limits.perDay", { $0.limits.perDay += 1 }),
        ("limits.concurrent", { $0.limits.concurrent += 1 }),
        ("limits.window", { $0.limits.window = nil }),
        ("limits.notAfter", { $0.limits.notAfter = nil }),
        ("grantLease.expiresAt", { $0.grantLease?.expiresAt = .distantFuture }),
        ("grantLease.renewedBy", { $0.grantLease?.renewedBy = "device-fixture-z" }),
        ("history", { $0.history = [] }),
        ("unknownFields", { $0.unknownFields["fixtureFuture"] = .bool(true) }),
    ]

}
