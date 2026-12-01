import Foundation
import Testing

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import HydrangeaProtocol

/// Fixed inputs and builders shared by the vault fill tests in this target (`VaultFillMessagesTests`,
/// `VaultFillFixtureTests`). Every key comes from a fixed seed; every secret is an obviously fake sentinel, and no test
/// prints one: a failed check names a field, never a value.
enum VaultFillTesting {
    static let executorID = "5a1d0c7e-3b2f-4e6a-8c91-000000000001"
    static let entryIDText = "0b5e3c2a-7d41-4f6e-9a10-000000000001"
    static let entryID = UUID(uuidString: "0B5E3C2A-7D41-4F6E-9A10-000000000001")!
    static let workspaceID = "vm-fixture-1"
    static let nonce = Data((0..<16).map { UInt8($0) &+ 0x10 })
    static let otherNonce = Data((0..<16).map { UInt8($0) &+ 0x90 })
    static let fingerprint = Data((0..<32).map { UInt8($0) &+ 0x30 })
    static let milliseconds: UInt64 = 1_793_664_000_000
    static let entryVersion: UInt64 = 5

    static let sentinelPassword = "SENTINEL-PASSWORD-7f3a"
    static let sentinelUsername = "sentinel-user-5d2e@example.invalid"
    static let sentinelTOTP = "SENTINEL-TOTP-91c4"

    /// The device that hosts the executor. Fixed seeds, so its key and ID never move.
    static func host() throws -> DeviceIdentity {
        DeviceIdentity(
            staticKey: try Curve25519.KeyAgreement.PrivateKey(
                rawRepresentation: Data((0..<32).map { UInt8($0) &+ 0x41 })),
            signingKey: try Curve25519.Signing.PrivateKey(
                rawRepresentation: Data((0..<32).map { UInt8($0) &+ 0x61 })))
    }

    static func executorSigning() throws -> Curve25519.Signing.PrivateKey {
        try Curve25519.Signing.PrivateKey(rawRepresentation: Data((0..<32).map { UInt8($0) &+ 0x71 }))
    }

    static func executorSealing() throws -> Curve25519.KeyAgreement.PrivateKey {
        try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data((0..<32).map { UInt8($0) &+ 0x81 }))
    }

    static func executorSign(_ data: Data) throws -> Data {
        try executorSigning().signature(for: data)
    }

    static func unsignedRecord() throws -> VaultExecutorRecord {
        VaultExecutorRecord(
            executorID: executorID, executorClass: "hydrangea.fake", tier: "B",
            signingKey: try executorSigning().publicKey.rawRepresentation,
            sealingKey: try executorSealing().publicKey.rawRepresentation,
            hostDeviceID: try host().hostID, workspaceID: workspaceID, version: 3)
    }

    static func signedRecord() throws -> VaultExecutorRecord {
        try unsignedRecord().signed(with: try host().sign)
    }

    static func unsignedAttestation() throws -> VaultAttestation {
        VaultAttestation(
            executorID: executorID, deviceID: try host().hostID, workspaceID: workspaceID, nonce: nonce,
            atMilliseconds: milliseconds,
            app: .init(
                bundleID: "com.example.fixture-browser", teamID: "FIXTURE00", signatureValid: true, pid: 4242,
                frontmost: true),
            page: .init(
                topOrigin: "https://login.example.com", frameOrigin: "https://login.example.com",
                secureContext: true),
            element: .init(
                role: "AXTextField", subrole: "AXSecureTextField", masked: true, valueReadable: false, length: 0,
                focused: true, enabled: true, hitTestVisible: true, windowMain: true, windowMinimized: false,
                frame: [100, 200, 300, 40], windowID: 7),
            fillMode: .axSet, elementFingerprint: fingerprint)
    }

    static func signedAttestation() throws -> VaultAttestation {
        try unsignedAttestation().signed(with: executorSign)
    }

    static func unsignedReceipt(filled: Bool) -> VaultFillReceipt {
        if filled {
            return VaultFillReceipt(
                executorID: executorID, nonce: nonce, outcome: "filled", filled: [.username, .password],
                checks: ["secureField", "masked", "foreground", "origin"], fillMode: .axSet, watch: "running",
                atMilliseconds: milliseconds + 2_000)
        }
        return VaultFillReceipt(
            executorID: executorID, nonce: nonce, outcome: "elementChanged", filled: [],
            checks: ["secureField"], fillMode: .axSet, watch: "tripped", atMilliseconds: milliseconds + 2_000)
    }

    static func signedReceipt(filled: Bool) throws -> VaultFillReceipt {
        try unsignedReceipt(filled: filled).signed(with: executorSign)
    }

    static func payload() -> VaultFillPayload {
        VaultFillPayload(username: sentinelUsername, password: sentinelPassword)
    }

    /// The fields and `submit` of `request(digest:)`, which `aad(digest:)` binds by default.
    static let requestFields: [VaultFillField] = [.username, .password]

    static func aad(
        digest: Data, version: UInt64 = entryVersion, nonce: Data = nonce,
        fields: [VaultFillField] = requestFields, submit: Bool = true
    ) -> Data {
        VaultFillRequest.additionalData(
            nonce: nonce, attestationDigest: digest, entryID: entryID, version: version, fields: fields,
            submit: submit)
    }

    /// A real request: the payload sealed to the executor's sealing key under the §3.4 AAD.
    static func request(digest: Data) throws -> VaultFillRequest {
        let box = try SealedCredentialBox.seal(
            try payload().canonicalBytes(), to: try executorSealing().publicKey.rawRepresentation,
            additionalData: aad(digest: digest))
        return VaultFillRequest(
            executorID: executorID, nonce: nonce, attestationDigest: digest, entryID: entryIDText,
            entryVersion: entryVersion, fields: requestFields, box: box, submit: true)
    }

    // MARK: CBOR crafting

    static func map(_ pairs: [(String, CBORValue)]) -> CBORValue {
        .map(pairs.map { (CBORValue.text($0.0), $0.1) })
    }

    static func bytes(_ data: Data) -> CBORValue { .bytes(Array(data)) }

    static func serialized(_ value: CBORValue) -> Data { Data(value.serialized()) }

    /// `data` (a CBOR map) with the value at `path` replaced, or removed when `value` is nil.
    static func rewriting(_ data: Data, path: [String], to value: CBORValue?) throws -> Data {
        Data(try replace(try CBORValue.parse(Array(data)), path[...], value).serialized())
    }

    private static func replace(
        _ node: CBORValue, _ path: ArraySlice<String>, _ value: CBORValue?
    ) throws -> CBORValue {
        guard case .map(let pairs) = node, let key = path.first else { throw CraftError.notAMap }
        var rewritten = pairs.filter { $0.0 != .text(key) }
        if path.count == 1 {
            if let value { rewritten.append((.text(key), value)) }
        } else {
            guard let child = pairs.first(where: { $0.0 == .text(key) })?.1 else { throw CraftError.missingKey }
            rewritten.append((.text(key), try replace(child, path.dropFirst(), value)))
        }
        return .map(rewritten)
    }

    enum CraftError: Error { case notAMap, missingKey }

    /// The text keys of a CBOR map, in order.
    static func keys(_ data: Data) throws -> [String] {
        guard case .map(let pairs) = try CBORValue.parse(Array(data)) else { return [] }
        return pairs.compactMap { pair in
            if case .text(let key) = pair.0 { return key }
            return nil
        }
    }

    /// Whether `text` holds a sentinel (computed apart from the `#expect`, so a failure never prints `text`).
    static func leaksSentinel(_ text: String) -> Bool {
        [sentinelPassword, sentinelUsername, sentinelTOTP].contains { text.contains($0) }
    }

    /// Whether `body` throws.
    static func refuses(_ body: () throws -> Void) -> Bool {
        do {
            try body()
            return false
        } catch {
            return true
        }
    }
}

/// Credential vault V3, part P1 (vault plan §6.2.4): the fill view's wire types and the executor contract's signed
/// formats. Round trips, tamper of every signed field, every cap, hostile bytes, the AAD, the redaction of a payload,
/// the `canHostVaultExecutors` bit and its observation field.
@Suite struct VaultFillMessagesTests {
    // MARK: Signed types: round trip, tamper, wrong keys

    @Test func recordSignsAndVerifiesUnderTheHostKey() throws {
        let host = try VaultFillTesting.host()
        let record = try VaultFillTesting.signedRecord()
        #expect(record.signature.count == 64)
        #expect(record.verify(hostSigningPublicKey: host.signingPublicKey))
        #expect(!record.verify(hostSigningPublicKey: DeviceIdentity().signingPublicKey))
        let wire = try CBOREncoder().encode(record)
        let decoded = try CBORDecoder().decode(VaultExecutorRecord.self, from: wire)
        #expect(decoded == record)
        #expect(decoded.verify(hostSigningPublicKey: host.signingPublicKey))
        #expect(VaultExecutorRecord.signingDomain == Data("hydrangea-vault-executor-v1\u{0}".utf8))
        // The signature covers `domain + canonicalBytes()`, checked independently of the type.
        #expect(DeviceIdentity.verify(
            record.signature, of: VaultExecutorRecord.signingDomain + (try record.canonicalBytes()),
            publicKey: host.signingPublicKey))
    }

    @Test func recordTamperOfEverySignedFieldFailsVerification() throws {
        let key = try VaultFillTesting.host().signingPublicKey
        let base = try VaultFillTesting.signedRecord()
        let mutations: [(String, (inout VaultExecutorRecord) -> Void)] = [
            ("executorID", { $0.executorID = "5a1d0c7e-3b2f-4e6a-8c91-000000000002" }),
            ("executorClass", { $0.executorClass = "nucleic.macos-guest-ax" }),
            ("tier", { $0.tier = "C" }),
            ("signingKey", { $0.signingKey[0] ^= 1 }),
            ("sealingKey", { $0.sealingKey[0] ^= 1 }),
            ("hostDeviceID", { $0.hostDeviceID = String(repeating: "f", count: 64) }),
            ("workspaceID", { $0.workspaceID = "vm-other" }),
            ("workspaceID removed", { $0.workspaceID = nil }),
            ("version", { $0.version += 1 }),
        ]
        for (name, mutate) in mutations {
            var copy = base
            mutate(&copy)
            #expect(!copy.verify(hostSigningPublicKey: key), "record \(name) is not covered by the signature")
        }
    }

    @Test func recordFingerprintIsTheFirstSixteenBytesOfTheKeyDigest() throws {
        let record = try VaultFillTesting.unsignedRecord()
        let expected = Data(SHA256.hash(data: record.signingKey + record.sealingKey)).prefix(16)
            .map { String(format: "%02x", $0) }.joined()
        #expect(record.fingerprint == expected)
        #expect(record.fingerprint.count == 32)
        var other = record
        other.sealingKey[31] ^= 1
        #expect(other.fingerprint != record.fingerprint)
    }

    @Test func attestationSignsDigestsAndVerifiesUnderTheExecutorKey() throws {
        let executorKey = try VaultFillTesting.executorSigning().publicKey.rawRepresentation
        let attestation = try VaultFillTesting.signedAttestation()
        #expect(attestation.verify(executorSigningKey: executorKey))
        #expect(!attestation.verify(executorSigningKey: try VaultFillTesting.host().signingPublicKey))
        let canonical = try attestation.canonicalBytes()
        #expect(try attestation.digest() == Data(SHA256.hash(data: canonical)))
        // The digest names the content, not the signature: re-signing keeps it.
        #expect(try VaultFillTesting.signedAttestation().digest() == attestation.digest())
        let decoded = try CBORDecoder().decode(
            VaultAttestation.self, from: try CBOREncoder().encode(attestation))
        #expect(decoded == attestation)
        #expect(decoded.verify(executorSigningKey: executorKey))
        #expect(VaultAttestation.signingDomain == Data("hydrangea-vault-attestation-v1\u{0}".utf8))
    }

    @Test func attestationTamperOfEverySignedFieldFailsVerification() throws {
        let key = try VaultFillTesting.executorSigning().publicKey.rawRepresentation
        let base = try VaultFillTesting.signedAttestation()
        let mutations: [(String, (inout VaultAttestation) -> Void)] = [
            ("executorID", { $0.executorID = "5a1d0c7e-3b2f-4e6a-8c91-000000000002" }),
            ("deviceID", { $0.deviceID = String(repeating: "f", count: 64) }),
            ("workspaceID", { $0.workspaceID = "vm-other" }),
            ("nonce", { $0.nonce[0] ^= 1 }),
            ("atMilliseconds", { $0.atMilliseconds += 1 }),
            ("app.bundleID", { $0.app.bundleID = "com.example.other" }),
            ("app.bundleID removed", { $0.app.bundleID = nil }),
            ("app.executable", { $0.app.executable = "/usr/bin/other" }),
            ("app.teamID", { $0.app.teamID = "OTHER00000" }),
            ("app.signatureValid", { $0.app.signatureValid = false }),
            ("app.pid", { $0.app.pid += 1 }),
            ("app.frontmost", { $0.app.frontmost = false }),
            ("page.topOrigin", { $0.page?.topOrigin = "https://evil.example.net" }),
            ("page.frameOrigin", { $0.page?.frameOrigin = "https://evil.example.net" }),
            ("page.secureContext", { $0.page?.secureContext = false }),
            ("page.originKey", { $0.page?.originKey = "DocURL" }),
            ("page removed", { $0.page = nil }),
            ("element.role", { $0.element.role = "AXTextArea" }),
            ("element.subrole", { $0.element.subrole = nil }),
            ("element.inputType", { $0.element.inputType = "text" }),
            ("element.autocomplete", { $0.element.autocomplete = "username" }),
            ("element.masked", { $0.element.masked = false }),
            ("element.valueReadable", { $0.element.valueReadable = true }),
            ("element.length", { $0.element.length = 1 }),
            ("element.focused", { $0.element.focused = false }),
            ("element.enabled", { $0.element.enabled = false }),
            ("element.hitTestVisible", { $0.element.hitTestVisible = false }),
            ("element.windowMain", { $0.element.windowMain = false }),
            ("element.windowMinimized", { $0.element.windowMinimized = true }),
            ("element.frame", { $0.element.frame[3] += 1 }),
            ("element.windowID", { $0.element.windowID = 8 }),
            ("fillMode", { $0.fillMode = .typePid }),
            ("elementFingerprint", { $0.elementFingerprint[0] ^= 1 }),
        ]
        for (name, mutate) in mutations {
            var copy = base
            mutate(&copy)
            #expect(!copy.verify(executorSigningKey: key), "attestation \(name) is not covered by the signature")
        }
    }

    @Test func receiptTamperOfEverySignedFieldFailsVerification() throws {
        let key = try VaultFillTesting.executorSigning().publicKey.rawRepresentation
        let base = try VaultFillTesting.signedReceipt(filled: true)
        #expect(base.verify(executorSigningKey: key))
        #expect(VaultFillReceipt.signingDomain == Data("hydrangea-vault-receipt-v1\u{0}".utf8))
        let mutations: [(String, (inout VaultFillReceipt) -> Void)] = [
            ("executorID", { $0.executorID = "5a1d0c7e-3b2f-4e6a-8c91-000000000002" }),
            ("nonce", { $0.nonce[0] ^= 1 }),
            ("outcome", { $0.outcome = "watchTripped" }),
            ("filled", { $0.filled = [.username] }),
            ("filled order", { $0.filled = [.password, .username] }),
            ("checks", { $0.checks.removeLast() }),
            ("checks order", { $0.checks.reverse() }),
            ("fillMode", { $0.fillMode = .dom }),
            ("watch", { $0.watch = "capped" }),
            ("watch removed", { $0.watch = nil }),
            ("atMilliseconds", { $0.atMilliseconds += 1 }),
        ]
        for (name, mutate) in mutations {
            var copy = base
            mutate(&copy)
            #expect(!copy.verify(executorSigningKey: key), "receipt \(name) is not covered by the signature")
        }
        let decoded = try CBORDecoder().decode(
            VaultFillReceipt.self, from: try CBOREncoder().encode(base))
        #expect(decoded == base)
        #expect(decoded.verify(executorSigningKey: key))
        let refused = try VaultFillTesting.signedReceipt(filled: false)
        #expect(refused.verify(executorSigningKey: key))
        #expect(refused.filled.isEmpty)
    }

    @Test func signingAndVerifyingFailClosedOnWrongKeyAndSignatureLengths() throws {
        let hostKey = try VaultFillTesting.host().signingPublicKey
        let executorKey = try VaultFillTesting.executorSigning().publicKey.rawRepresentation
        let record = try VaultFillTesting.signedRecord()
        let attestation = try VaultFillTesting.signedAttestation()
        let receipt = try VaultFillTesting.signedReceipt(filled: true)

        for badKey in [Data(), Data(hostKey.prefix(31)), hostKey + Data([0])] {
            #expect(!record.verify(hostSigningPublicKey: badKey), "a key of \(badKey.count) bytes verified a record")
        }
        for badKey in [Data(), Data(executorKey.prefix(31)), executorKey + Data([0])] {
            #expect(!attestation.verify(executorSigningKey: badKey), "a key of \(badKey.count) bytes verified an attestation")
            #expect(!receipt.verify(executorSigningKey: badKey), "a key of \(badKey.count) bytes verified a receipt")
        }
        for length in [0, 63, 65] {
            var shortRecord = record
            shortRecord.signature = Data(record.signature.prefix(length)) + Data(count: max(0, length - 64))
            #expect(!shortRecord.verify(hostSigningPublicKey: hostKey), "a signature of \(length) bytes verified a record")
            var shortAttestation = attestation
            shortAttestation.signature = Data(attestation.signature.prefix(length)) + Data(count: max(0, length - 64))
            #expect(!shortAttestation.verify(executorSigningKey: executorKey))
            var shortReceipt = receipt
            shortReceipt.signature = Data(receipt.signature.prefix(length)) + Data(count: max(0, length - 64))
            #expect(!shortReceipt.verify(executorSigningKey: executorKey))
        }
        // An unsigned value never verifies.
        #expect(!(try VaultFillTesting.unsignedRecord()).verify(hostSigningPublicKey: hostKey))

        // A signer that returns anything but 64 bytes is refused, never stored.
        for count in [0, 63, 65] {
            let bad = Data(repeating: 1, count: count)
            #expect(VaultFillTesting.refuses { _ = try VaultFillTesting.unsignedRecord().signed { _ in bad } })
            #expect(VaultFillTesting.refuses { _ = try VaultFillTesting.unsignedAttestation().signed { _ in bad } })
            #expect(VaultFillTesting.refuses { _ = try VaultFillTesting.unsignedReceipt(filled: true).signed { _ in bad } })
        }
        struct SignerFailure: Error {}
        #expect(throws: SignerFailure.self) {
            _ = try VaultFillTesting.unsignedRecord().signed { _ in throw SignerFailure() }
        }
    }

    // MARK: The AAD, sealing and the payload

    @Test func additionalDataIsTheSpelledString() {
        let nonce = Data((0..<16).map { UInt8($0) })
        let digest = Data(repeating: 0xAB, count: 32)
        let baseNonce = nonce
        let baseDigest = digest
        func make(
            nonce: Data? = nil, digest: Data? = nil, entryID: UUID = VaultFillTesting.entryID, version: UInt64 = 5,
            fields: [VaultFillField] = [.username, .password], submit: Bool = true
        ) -> Data {
            VaultFillRequest.additionalData(
                nonce: nonce ?? baseNonce, attestationDigest: digest ?? baseDigest, entryID: entryID,
                version: version, fields: fields, submit: submit)
        }
        let aad = make()
        // In order: the literal, the nonce, the digest, the entry, the version, the fields (a sorted set, each with its
        // byte count), `submit`.
        #expect(String(decoding: aad, as: UTF8.self) ==
            "hydrangea-vault-fill-v1|000102030405060708090a0b0c0d0e0f|" + String(repeating: "ab", count: 32)
            + "|0b5e3c2a-7d41-4f6e-9a10-000000000001|5|8:password,8:username|1")
        #expect(String(decoding: make(fields: [], submit: false), as: UTF8.self).hasSuffix("|5||0"))
        // Every part is bound.
        #expect(aad != make(version: 6))
        #expect(aad != make(digest: Data(repeating: 0xAC, count: 32)))
        #expect(aad != make(nonce: Data(repeating: 1, count: 16)))
        #expect(aad != make(entryID: UUID()))
        #expect(aad != make(submit: false))
        #expect(aad != make(fields: [.username]))
        #expect(aad != make(fields: [.username, .password, .totp]))
        #expect(aad != make(fields: [.username, VaultFillField(rawValue: "passwor")]))
        #expect(aad != make(fields: []))
        // A large version is written in decimal.
        #expect(String(decoding: make(version: UInt64.max), as: UTF8.self)
            .contains("|18446744073709551615|"))
    }

    @Test func additionalDataBindsTheFieldsAsASetInACanonicalOrder() {
        let nonce = Data(repeating: 7, count: 16)
        let digest = Data(repeating: 9, count: 32)
        func make(_ fields: [VaultFillField], submit: Bool = false) -> Data {
            VaultFillRequest.additionalData(
                nonce: nonce, attestationDigest: digest, entryID: VaultFillTesting.entryID, version: 1, fields: fields,
                submit: submit)
        }
        // The order of `fields` and a repeated field carry no meaning: the same request, the same bytes.
        #expect(make([.username, .password]) == make([.password, .username]))
        #expect(make([.totp, .username, .password]) == make([.password, .totp, .username]))
        #expect(make([.password]) == make([.password, .password]))
        #expect(make([.username, .password, .username]) == make([.password, .username]))
        // A different set is different bytes: added, removed, swapped.
        #expect(make([.password]) != make([.password, .username]))
        #expect(make([.password, .username]) != make([.password]))
        #expect(make([.password]) != make([.username]))
        #expect(make([.password]) != make([]))
        // `submit` is bound whatever the fields.
        #expect(make([.password], submit: true) != make([.password], submit: false))
        #expect(make([], submit: true) != make([], submit: false))
        // Fields whose text holds the separators cannot be confused with a list of other fields.
        let comma = VaultFillField(rawValue: "a,1:b")
        let pipe = VaultFillField(rawValue: "a|1")
        #expect(make([comma]) != make([VaultFillField(rawValue: "a"), VaultFillField(rawValue: "b")]))
        #expect(make([comma]) != make([VaultFillField(rawValue: "a"), VaultFillField(rawValue: "1:b")]))
        #expect(make([pipe]) != make([VaultFillField(rawValue: "a"), VaultFillField(rawValue: "1")]))
        // Ordering is by UTF-8 bytes, not by locale: "Z" (0x5A) sorts before "a" (0x61), and "é" (0xC3 0xA9) after both.
        let text = String(decoding: make([VaultFillField(rawValue: "é"), VaultFillField(rawValue: "a"), VaultFillField(rawValue: "Z")]), as: UTF8.self)
        #expect(text.contains("|1:Z,1:a,2:é|"))
        // Equal bytes are one field; text that only compares equal as Unicode (composed and decomposed é) is two.
        let composed = VaultFillField(rawValue: "\u{00E9}")
        let decomposed = VaultFillField(rawValue: "e\u{0301}")
        #expect(make([composed, decomposed]) != make([composed]))
        #expect(make([composed, decomposed]) == make([decomposed, composed]))
    }

    @Test func sealedFieldsOpenOnlyWithTheExecutorKeyAndTheSameAAD() throws {
        let digest = try VaultFillTesting.signedAttestation().digest()
        let request = try VaultFillTesting.request(digest: digest)
        let sealing = try VaultFillTesting.executorSealing()
        let aad = VaultFillTesting.aad(digest: digest)

        let opened = try request.box.open(with: sealing, additionalData: aad)
        let payload = try VaultFillPayload(canonicalBytes: opened)
        #expect(payload == VaultFillTesting.payload())
        #expect(request.fields == [.username, .password])

        // Another version, another attestation digest, another nonce, no AAD: nothing opens.
        let broken: [(String, Data)] = [
            ("version", VaultFillTesting.aad(digest: digest, version: VaultFillTesting.entryVersion + 1)),
            ("digest", VaultFillTesting.aad(digest: Data(repeating: 0xEE, count: 32))),
            ("nonce", VaultFillTesting.aad(digest: digest, nonce: VaultFillTesting.otherNonce)),
            ("empty", Data()),
            // What a relaying host can change in the unsigned request: `submit`, and the set of fields.
            ("submit", VaultFillTesting.aad(digest: digest, submit: !request.submit)),
            ("a field added", VaultFillTesting.aad(digest: digest, fields: request.fields + [.totp])),
            ("a field removed", VaultFillTesting.aad(digest: digest, fields: [.password])),
            ("a field swapped", VaultFillTesting.aad(digest: digest, fields: [.username, .totp])),
            ("every field removed", VaultFillTesting.aad(digest: digest, fields: [])),
        ]
        for (name, changed) in broken {
            let opens = !VaultFillTesting.refuses { _ = try request.box.open(with: sealing, additionalData: changed) }
            #expect(!opens, "a changed \(name) still opened the box")
        }
        // The same field set in another order, or with a field repeated, is the same request: the box opens.
        for fields: [VaultFillField] in [[.password, .username], [.username, .password, .username]] {
            let same = VaultFillTesting.aad(digest: digest, fields: fields)
            #expect(same == aad)
            let opened = try request.box.open(with: sealing, additionalData: same)
            #expect(try VaultFillPayload(canonicalBytes: opened) == VaultFillTesting.payload())
        }
        // Another key: nothing opens. The host's identity key is not the executor's sealing key.
        #expect(VaultFillTesting.refuses {
            _ = try request.box.open(with: Curve25519.KeyAgreement.PrivateKey(), additionalData: aad)
        })
        #expect(VaultFillTesting.refuses {
            _ = try request.box.open(with: try VaultFillTesting.host().staticKey, additionalData: aad)
        })
    }

    @Test func requestRoundTripsAndKeepsTheBoxSealed() throws {
        let digest = Data(repeating: 0x42, count: 32)
        let request = try VaultFillTesting.request(digest: digest)
        let wire = try CBOREncoder().encode(request)
        let decoded = try CBORDecoder().decode(VaultFillRequest.self, from: wire)
        #expect(decoded == request)
        // The plaintext is not on the wire in any form.
        for sentinel in [VaultFillTesting.sentinelPassword, VaultFillTesting.sentinelUsername] {
            let found = wire.range(of: Data(sentinel.utf8)) != nil
            #expect(!found, "the sealed request carries a plaintext value")
        }
        // The shape: one map with these keys, the box a map of two byte strings.
        #expect(Set(try VaultFillTesting.keys(wire)) == [
            "executorID", "nonce", "attestationDigest", "entryID", "entryVersion", "fields", "box", "submit",
        ])
        guard case .map(let pairs) = try CBORValue.parse(Array(wire)),
              case .map(let box)? = pairs.first(where: { $0.0 == .text("box") })?.1
        else { Issue.record("the box is not a map"); return }
        #expect(box.count == 2)
        for (_, value) in box {
            guard case .bytes = value else { Issue.record("a box member is not a byte string"); continue }
        }
    }

    @Test func payloadPrintsNoSecretByAnyRoute() {
        let payload = VaultFillTesting.payload()
        #expect(payload.description == "VaultFillPayload(redacted)")
        let full = VaultFillPayload(
            username: VaultFillTesting.sentinelUsername, password: VaultFillTesting.sentinelPassword,
            totpCode: VaultFillTesting.sentinelTOTP)
        var dumped = ""
        dump(payload, to: &dumped)
        var dumpedFull = ""
        dump(full, to: &dumpedFull)
        let routes: [(String, String)] = [
            ("description", payload.description),
            ("String(describing:)", String(describing: payload)),
            ("String(reflecting:)", String(reflecting: payload)),
            ("interpolation", "\(payload)"),
            ("dump", dumped),
            ("dump (every field)", dumpedFull),
            ("String(describing:) (every field)", String(describing: full)),
            ("array", String(describing: [payload, full])),
            ("optional", String(describing: Optional(payload))),
        ]
        for (name, text) in routes {
            let leaked = VaultFillTesting.leaksSentinel(text)
            #expect(!leaked, "\(name) of a VaultFillPayload shows a value")
        }
        #expect(Mirror(reflecting: payload).children.isEmpty)
        #expect(Mirror(reflecting: full).children.isEmpty)
    }

    @Test func requestAndInputPrintNoPlaintext() throws {
        let request = try VaultFillTesting.request(digest: Data(repeating: 0x42, count: 32))
        var dumped = ""
        dump(VaultFillInput.fill(request), to: &dumped)
        let routes: [(String, String)] = [
            ("request description", String(describing: request)),
            ("request reflecting", String(reflecting: request)),
            ("input description", String(describing: VaultFillInput.fill(request))),
            ("input dump", dumped),
        ]
        for (name, text) in routes {
            let leaked = VaultFillTesting.leaksSentinel(text)
            #expect(!leaked, "\(name) shows a plaintext value")
        }
    }

    @Test func payloadRoundTripsAndRefusesOversizeValuesWithoutEchoingThem() throws {
        let payload = VaultFillPayload(
            username: VaultFillTesting.sentinelUsername, password: VaultFillTesting.sentinelPassword,
            totpCode: VaultFillTesting.sentinelTOTP)
        #expect(try VaultFillPayload(canonicalBytes: payload.canonicalBytes()) == payload)
        // Keys, and nothing for a value that is not set.
        #expect(Set(try VaultFillTesting.keys(payload.canonicalBytes())) == ["username", "password", "totpCode"])
        #expect(try VaultFillTesting.keys(VaultFillPayload(password: "x").canonicalBytes()) == ["password"])
        // An empty password is a valid entry and a valid fill.
        let empty = VaultFillPayload(password: "")
        #expect(try VaultFillPayload(canonicalBytes: empty.canonicalBytes()) == empty)

        let limit = VaultFillLimits.maximumPayloadValueBytes
        let atLimit = VaultFillPayload(password: String(repeating: "p", count: limit))
        #expect(try VaultFillPayload(canonicalBytes: atLimit.canonicalBytes()) == atLimit)
        let oversize = VaultFillTesting.sentinelPassword + String(repeating: "p", count: limit)
        let over = VaultFillPayload(password: oversize)
        do {
            _ = try over.canonicalBytes()
            Issue.record("a password over the cap encoded")
        } catch {
            let leaked = VaultFillTesting.leaksSentinel("\(error)")
            #expect(!leaked, "the error for an oversize password shows its value")
        }
        // On decode too: a hand-made map with an oversize value is refused, and its error names no value.
        let crafted = VaultFillTesting.serialized(VaultFillTesting.map([("password", .text(oversize))]))
        do {
            _ = try VaultFillPayload(canonicalBytes: crafted)
            Issue.record("an oversize password decoded")
        } catch {
            let leaked = VaultFillTesting.leaksSentinel("\(error)")
            #expect(!leaked, "the decode error for an oversize password shows its value")
        }
        // Anything but a map of strings is an error, never a trap.
        for hostile in [Data(), Data([0xFF]), Data([0xA1]), Data([0x9F, 0xFF]), Data(repeating: 0xA1, count: 12)] {
            #expect(VaultFillTesting.refuses { _ = try VaultFillPayload(canonicalBytes: hostile) })
        }
    }

    // MARK: Round trips and the view's messages

    private static func everyInput() throws -> [VaultFillInput] {
        let digest = Data(repeating: 0x42, count: 32)
        return [
            .listExecutors(workspaceID: nil),
            .listExecutors(workspaceID: VaultFillTesting.workspaceID),
            .attest(VaultAttestRequest(
                executorID: VaultFillTesting.executorID, nonce: VaultFillTesting.nonce,
                target: VaultFillTarget(workspaceID: VaultFillTesting.workspaceID, ref: "e17"))),
            .attest(VaultAttestRequest(
                executorID: VaultFillTesting.executorID, nonce: VaultFillTesting.nonce,
                target: VaultFillTarget(workspaceID: VaultFillTesting.workspaceID))),
            .fill(try VaultFillTesting.request(digest: digest)),
            .cancel(executorID: VaultFillTesting.executorID, nonce: VaultFillTesting.nonce),
        ]
    }

    private static func everyOutput() throws -> [VaultFillOutput] {
        [
            .executors([]),
            .executors([try VaultFillTesting.signedRecord()]),
            .attestation(try VaultFillTesting.signedAttestation()),
            .receipt(try VaultFillTesting.signedReceipt(filled: true)),
            .receipt(try VaultFillTesting.signedReceipt(filled: false)),
            .refused(nonce: VaultFillTesting.nonce, reason: "elementChanged"),
            .refused(nonce: nil, reason: "unsupported"),
        ]
    }

    @Test func everyInputCaseRoundTripsThroughTheMessageHelpers() throws {
        for input in try Self.everyInput() {
            let message = try input.encodedMessage()
            #expect(message.count <= VaultFillChannel.maximumMessageBytes)
            #expect(VaultFillInput.decode(message: message) == input)
            #expect(try CBORDecoder().decode(VaultFillInput.self, from: message) == input)
            // The helper writes exactly what the shared encoder writes.
            #expect(message == (try CBOREncoder(wireDialect: .v1).encode(input)))
        }
    }

    @Test func everyOutputCaseRoundTripsThroughTheMessageHelpers() throws {
        for output in try Self.everyOutput() {
            let message = try output.encodedMessage()
            #expect(message.count <= VaultFillChannel.maximumMessageBytes)
            #expect(VaultFillOutput.decode(message: message) == output)
            #expect(try CBORDecoder().decode(VaultFillOutput.self, from: message) == output)
            #expect(message == (try CBOREncoder(wireDialect: .v1).encode(output)))
        }
    }

    @Test func eachCaseIsOneMapWithATypeKeyAndExactlyItsKeys() throws {
        func inputKeys(_ input: VaultFillInput) throws -> Set<String> {
            Set(try VaultFillTesting.keys(try input.encodedMessage()))
        }
        func outputKeys(_ output: VaultFillOutput) throws -> Set<String> {
            Set(try VaultFillTesting.keys(try output.encodedMessage()))
        }
        #expect(try inputKeys(.listExecutors(workspaceID: nil)) == ["type"])
        #expect(try inputKeys(.listExecutors(workspaceID: "w")) == ["type", "workspaceID"])
        #expect(try inputKeys(.attest(VaultAttestRequest(
            executorID: VaultFillTesting.executorID, nonce: VaultFillTesting.nonce,
            target: VaultFillTarget(workspaceID: "w")))) == ["type", "request"])
        #expect(try inputKeys(.fill(VaultFillTesting.request(digest: Data(repeating: 1, count: 32)))) == ["type", "request"])
        #expect(try inputKeys(.cancel(executorID: VaultFillTesting.executorID, nonce: VaultFillTesting.nonce))
            == ["type", "executorID", "nonce"])
        #expect(try outputKeys(.executors([])) == ["type", "records"])
        #expect(try outputKeys(.attestation(VaultFillTesting.signedAttestation())) == ["type", "attestation"])
        #expect(try outputKeys(.receipt(VaultFillTesting.signedReceipt(filled: true))) == ["type", "receipt"])
        #expect(try outputKeys(.refused(nonce: nil, reason: "r")) == ["type", "reason"])
        #expect(try outputKeys(.refused(nonce: VaultFillTesting.nonce, reason: "r")) == ["type", "nonce", "reason"])

        // The type value of each case.
        func type(_ data: Data) throws -> String? {
            guard case .map(let pairs) = try CBORValue.parse(Array(data)),
                  case .text(let value)? = pairs.first(where: { $0.0 == .text("type") })?.1
            else { return nil }
            return value
        }
        #expect(try type(VaultFillInput.listExecutors(workspaceID: nil).encodedMessage()) == "listExecutors")
        #expect(try type(VaultFillInput.cancel(
            executorID: VaultFillTesting.executorID, nonce: VaultFillTesting.nonce).encodedMessage()) == "cancel")
        #expect(try type(VaultFillOutput.executors([]).encodedMessage()) == "executors")
        #expect(try type(VaultFillOutput.refused(nonce: nil, reason: "r").encodedMessage()) == "refused")
    }

    @Test func byteFieldsAreByteStringsOnTheWire() throws {
        let message = try VaultFillInput.cancel(
            executorID: VaultFillTesting.executorID, nonce: VaultFillTesting.nonce).encodedMessage()
        guard case .map(let pairs) = try CBORValue.parse(Array(message)),
              case .bytes(let nonce)? = pairs.first(where: { $0.0 == .text("nonce") })?.1
        else { Issue.record("the nonce is not a byte string"); return }
        #expect(Data(nonce) == VaultFillTesting.nonce)
    }

    @Test func aDecoderReadsBothFormsOfAByteField() throws {
        let record = try VaultFillTesting.signedRecord()
        let wire = try CBOREncoder().encode(record)
        let asIntegers = try VaultFillTesting.rewriting(
            wire, path: ["signingKey"],
            to: .array(record.signingKey.map { CBORValue.unsigned(UInt64($0)) }))
        #expect(try CBORDecoder().decode(VaultExecutorRecord.self, from: asIntegers) == record)
        // An integer above 255 in a byte array is an error, never a trap.
        var broken = record.signingKey.map { CBORValue.unsigned(UInt64($0)) }
        broken[0] = .unsigned(256)
        let overflow = try VaultFillTesting.rewriting(wire, path: ["signingKey"], to: .array(broken))
        #expect(VaultFillTesting.refuses { _ = try CBORDecoder().decode(VaultExecutorRecord.self, from: overflow) })
    }

    @Test func extraKeysAreIgnoredAndAnUnknownTypeIsRefused() throws {
        let input = VaultFillInput.cancel(executorID: VaultFillTesting.executorID, nonce: VaultFillTesting.nonce)
        let withExtra = try VaultFillTesting.rewriting(
            try input.encodedMessage(), path: ["futureKey"], to: .text("ignored"))
        #expect(VaultFillInput.decode(message: withExtra) == input)
        let output = VaultFillOutput.refused(nonce: nil, reason: "r")
        let outputExtra = try VaultFillTesting.rewriting(
            try output.encodedMessage(), path: ["futureKey"], to: .unsigned(7))
        #expect(VaultFillOutput.decode(message: outputExtra) == output)

        // An unknown `type` fails to decode (the view answers `refused` / `unsupported`).
        let unknownInput = try VaultFillTesting.rewriting(
            try input.encodedMessage(), path: ["type"], to: .text("somethingNew"))
        #expect(VaultFillInput.decode(message: unknownInput) == nil)
        #expect(VaultFillTesting.refuses { _ = try CBORDecoder().decode(VaultFillInput.self, from: unknownInput) })
        let unknownOutput = try VaultFillTesting.rewriting(
            try output.encodedMessage(), path: ["type"], to: .text("somethingNew"))
        #expect(VaultFillOutput.decode(message: unknownOutput) == nil)
        // A missing or non-text `type`, and a case's own missing key, fail the same way.
        #expect(VaultFillInput.decode(message: try VaultFillTesting.rewriting(
            try input.encodedMessage(), path: ["type"], to: nil)) == nil)
        #expect(VaultFillInput.decode(message: try VaultFillTesting.rewriting(
            try input.encodedMessage(), path: ["type"], to: .unsigned(1))) == nil)
        #expect(VaultFillInput.decode(message: try VaultFillTesting.rewriting(
            try input.encodedMessage(), path: ["nonce"], to: nil)) == nil)
        #expect(VaultFillOutput.decode(message: try VaultFillTesting.rewriting(
            try output.encodedMessage(), path: ["reason"], to: nil)) == nil)
        // An enum is not synthesised: the `{"<case>": {...}}` shape does not decode.
        let synthesised = VaultFillTesting.serialized(
            VaultFillTesting.map([("cancel", VaultFillTesting.map([("executorID", .text("x"))]))]))
        #expect(VaultFillInput.decode(message: synthesised) == nil)
    }

    // MARK: Caps

    @Test func everyStringIsCappedAtTwoHundredFiftySixBytesAndNonEmpty() throws {
        let atLimit = String(repeating: "a", count: 256)
        let over = String(repeating: "a", count: 257)
        // Accepted at the cap.
        _ = try CBOREncoder().encode(VaultFillTarget(workspaceID: atLimit, ref: atLimit))
        // Refused over it, empty, and (multi-byte) by bytes rather than characters.
        let multibyte = String(repeating: "é", count: 129)  // 258 UTF-8 bytes
        for bad in [over, "", multibyte] {
            #expect(VaultFillTesting.refuses { _ = try CBOREncoder().encode(VaultFillTarget(workspaceID: bad)) })
            #expect(VaultFillTesting.refuses {
                _ = try CBOREncoder().encode(VaultFillTarget(workspaceID: "w", ref: bad))
            })
            var record = try VaultFillTesting.unsignedRecord()
            record.executorClass = bad
            let badRecord = record
            #expect(VaultFillTesting.refuses { _ = try badRecord.canonicalBytes() })
            #expect(!badRecord.verify(hostSigningPublicKey: try VaultFillTesting.host().signingPublicKey))
            var attestation = try VaultFillTesting.unsignedAttestation()
            attestation.page?.topOrigin = bad
            let badAttestation = attestation
            #expect(VaultFillTesting.refuses { _ = try badAttestation.canonicalBytes() })
            var receipt = VaultFillTesting.unsignedReceipt(filled: true)
            receipt.checks = [bad]
            let badReceipt = receipt
            #expect(VaultFillTesting.refuses { _ = try badReceipt.canonicalBytes() })
            #expect(VaultFillTesting.refuses { _ = try VaultFillOutput.refused(nonce: nil, reason: bad).encodedMessage() })
            #expect(VaultFillTesting.refuses { _ = try VaultFillInput.listExecutors(workspaceID: bad).encodedMessage() })
        }
        // On decode: a hand-made message with an oversize string is refused.
        let crafted = VaultFillTesting.serialized(VaultFillTesting.map([
            ("type", .text("refused")), ("reason", .text(over)),
        ]))
        #expect(VaultFillOutput.decode(message: crafted) == nil)
        let ok = VaultFillTesting.serialized(VaultFillTesting.map([
            ("type", .text("refused")), ("reason", .text(atLimit)),
        ]))
        #expect(VaultFillOutput.decode(message: ok) == .refused(nonce: nil, reason: atLimit))
    }

    @Test func exactLengthsAreEnforcedOnEveryByteField() throws {
        for count in [0, 15, 17] {
            let bad = Data(repeating: 1, count: count)
            var attestation = try VaultFillTesting.unsignedAttestation()
            attestation.nonce = bad
            let badAttestation = attestation
            #expect(VaultFillTesting.refuses { _ = try badAttestation.canonicalBytes() })
            var receipt = VaultFillTesting.unsignedReceipt(filled: true)
            receipt.nonce = bad
            let badReceipt = receipt
            #expect(VaultFillTesting.refuses { _ = try badReceipt.canonicalBytes() })
            #expect(VaultFillTesting.refuses {
                _ = try VaultFillInput.cancel(executorID: VaultFillTesting.executorID, nonce: bad).encodedMessage()
            })
            #expect(VaultFillTesting.refuses {
                _ = try VaultFillOutput.refused(nonce: bad, reason: "r").encodedMessage()
            })
        }
        for count in [0, 31, 33] {
            let bad = Data(repeating: 1, count: count)
            var attestation = try VaultFillTesting.unsignedAttestation()
            attestation.elementFingerprint = bad
            let badAttestation = attestation
            #expect(VaultFillTesting.refuses { _ = try badAttestation.canonicalBytes() })
            var signingRecord = try VaultFillTesting.unsignedRecord()
            signingRecord.signingKey = bad
            let badSigning = signingRecord
            #expect(VaultFillTesting.refuses { _ = try badSigning.canonicalBytes() })
            var sealingRecord = try VaultFillTesting.unsignedRecord()
            sealingRecord.sealingKey = bad
            let badSealing = sealingRecord
            #expect(VaultFillTesting.refuses { _ = try badSealing.canonicalBytes() })
            var request = try VaultFillTesting.request(digest: Data(repeating: 1, count: 32))
            request.attestationDigest = bad
            let badRequest = request
            #expect(VaultFillTesting.refuses { _ = try CBOREncoder().encode(badRequest) })
        }
        // The frame holds exactly four values.
        for count in [0, 3, 5] {
            var attestation = try VaultFillTesting.unsignedAttestation()
            attestation.element.frame = Array(repeating: 1, count: count)
            let badAttestation = attestation
            #expect(VaultFillTesting.refuses { _ = try badAttestation.canonicalBytes() })
        }
        // The same on decode, from hand-made bytes.
        let valid = try CBOREncoder().encode(try VaultFillTesting.signedAttestation())
        for count in [0, 3, 5, 5000] {
            let frame = CBORValue.array(Array(repeating: CBORValue.unsigned(1), count: count))
            let crafted = try VaultFillTesting.rewriting(valid, path: ["element", "frame"], to: frame)
            #expect(VaultFillTesting.refuses { _ = try CBORDecoder().decode(VaultAttestation.self, from: crafted) })
        }
        // A signature over 64 bytes is refused on decode.
        let oversizeSignature = try VaultFillTesting.rewriting(
            valid, path: ["signature"], to: VaultFillTesting.bytes(Data(repeating: 1, count: 65)))
        #expect(VaultFillTesting.refuses { _ = try CBORDecoder().decode(VaultAttestation.self, from: oversizeSignature) })
        // The box: a key of the wrong length, a ciphertext over or under its bounds.
        let template = try VaultFillTesting.request(digest: Data(repeating: 1, count: 32))
        let boxes = [
            SealedCredentialBox(ephemeralPublicKey: Data(count: 31), ciphertext: template.box.ciphertext),
            SealedCredentialBox(
                ephemeralPublicKey: template.box.ephemeralPublicKey,
                ciphertext: Data(count: VaultFillLimits.maximumCiphertextBytes + 1)),
            SealedCredentialBox(
                ephemeralPublicKey: template.box.ephemeralPublicKey,
                ciphertext: Data(count: VaultFillLimits.minimumCiphertextBytes - 1)),
        ]
        for box in boxes {
            var request = template
            request.box = box
            let badRequest = request
            #expect(VaultFillTesting.refuses { _ = try CBOREncoder().encode(badRequest) })
        }
    }

    @Test func idsAndTiersAreChecked() throws {
        for bad in ["", "not-a-uuid", "5A1D0C7E-3B2F-4E6A-8C91-000000000001", String(repeating: "a", count: 300)] {
            var record = try VaultFillTesting.unsignedRecord()
            record.executorID = bad
            let badRecord = record
            #expect(VaultFillTesting.refuses { _ = try badRecord.canonicalBytes() })
        }
        for bad in ["", "D", "a", "AB"] {
            var record = try VaultFillTesting.unsignedRecord()
            record.tier = bad
            let badRecord = record
            #expect(VaultFillTesting.refuses { _ = try badRecord.canonicalBytes() })
        }
        for good in ["A", "B", "C"] {
            var record = try VaultFillTesting.unsignedRecord()
            record.tier = good
            _ = try record.canonicalBytes()
        }
        var request = try VaultFillTesting.request(digest: Data(repeating: 1, count: 32))
        request.entryID = "0B5E3C2A-7D41-4F6E-9A10-000000000001"
        let badRequest = request
        #expect(VaultFillTesting.refuses { _ = try CBOREncoder().encode(badRequest) })
    }

    @Test func everyExecutorIDIsALowercaseUUIDOnEncodeAndOnDecode() throws {
        let bad = [
            "", "x", "5A1D0C7E-3B2F-4E6A-8C91-000000000001", "5a1d0c7e-3b2f-4e6a-8c91-00000000000",
            "5a1d0c7e3b2f4e6a8c91000000000001", "{5a1d0c7e-3b2f-4e6a-8c91-000000000001}",
            "revoked.5a1d0c7e-3b2f-4e6a-8c91-000000000001", String(repeating: "a", count: 256),
            String(repeating: "a", count: 300),
        ]
        let digest = Data(repeating: 1, count: 32)
        let attestRequest = VaultAttestRequest(
            executorID: VaultFillTesting.executorID, nonce: VaultFillTesting.nonce,
            target: VaultFillTarget(workspaceID: VaultFillTesting.workspaceID))
        let attestation = try VaultFillTesting.signedAttestation()
        let receipt = try VaultFillTesting.signedReceipt(filled: true)
        let fill = try VaultFillTesting.request(digest: digest)
        let cancel = VaultFillInput.cancel(executorID: VaultFillTesting.executorID, nonce: VaultFillTesting.nonce)

        // The control: rewriting an ID to the good one decodes, so each refusal below is the ID's.
        let good = CBORValue.text(VaultFillTesting.executorID)
        #expect(try CBORDecoder().decode(VaultAttestRequest.self, from: VaultFillTesting.rewriting(
            CBOREncoder().encode(attestRequest), path: ["executorID"], to: good)) == attestRequest)
        #expect(try CBORDecoder().decode(VaultAttestation.self, from: VaultFillTesting.rewriting(
            CBOREncoder().encode(attestation), path: ["executorID"], to: good)) == attestation)
        #expect(try CBORDecoder().decode(VaultFillReceipt.self, from: VaultFillTesting.rewriting(
            CBOREncoder().encode(receipt), path: ["executorID"], to: good)) == receipt)
        #expect(try CBORDecoder().decode(VaultFillRequest.self, from: VaultFillTesting.rewriting(
            CBOREncoder().encode(fill), path: ["executorID"], to: good)) == fill)
        #expect(VaultFillInput.decode(message: try VaultFillTesting.rewriting(
            cancel.encodedMessage(), path: ["executorID"], to: good)) == cancel)

        for text in bad {
            let id = CBORValue.text(text)
            // Encode.
            var request = attestRequest
            request.executorID = text
            let badAttestRequest = request
            #expect(VaultFillTesting.refuses { _ = try CBOREncoder().encode(badAttestRequest) }, "attest request: \(text.count)")
            #expect(VaultFillTesting.refuses { _ = try VaultFillInput.attest(badAttestRequest).encodedMessage() })
            var unsignedAttestation = try VaultFillTesting.unsignedAttestation()
            unsignedAttestation.executorID = text
            let badAttestation = unsignedAttestation
            #expect(VaultFillTesting.refuses { _ = try badAttestation.canonicalBytes() }, "attestation: \(text.count)")
            #expect(VaultFillTesting.refuses { _ = try badAttestation.signed(with: VaultFillTesting.executorSign) })
            #expect(!badAttestation.verify(executorSigningKey: try VaultFillTesting.executorSigning().publicKey.rawRepresentation))
            var unsignedReceipt = VaultFillTesting.unsignedReceipt(filled: true)
            unsignedReceipt.executorID = text
            let badReceipt = unsignedReceipt
            #expect(VaultFillTesting.refuses { _ = try badReceipt.canonicalBytes() }, "receipt: \(text.count)")
            #expect(VaultFillTesting.refuses { _ = try badReceipt.signed(with: VaultFillTesting.executorSign) })
            #expect(VaultFillTesting.refuses {
                _ = try VaultFillInput.cancel(executorID: text, nonce: VaultFillTesting.nonce).encodedMessage()
            }, "cancel: \(text.count)")
            var fillRequest = fill
            fillRequest.executorID = text
            let badFill = fillRequest
            #expect(VaultFillTesting.refuses { _ = try CBOREncoder().encode(badFill) }, "fill request: \(text.count)")

            // Decode, from hand-made bytes: the shared decoder and the message helpers both refuse.
            #expect(VaultFillTesting.refuses {
                _ = try CBORDecoder().decode(VaultAttestRequest.self, from: VaultFillTesting.rewriting(
                    CBOREncoder().encode(attestRequest), path: ["executorID"], to: id))
            }, "attest request, decode: \(text.count)")
            #expect(VaultFillInput.decode(message: try VaultFillTesting.rewriting(
                VaultFillInput.attest(attestRequest).encodedMessage(), path: ["request", "executorID"], to: id)) == nil)
            #expect(VaultFillTesting.refuses {
                _ = try CBORDecoder().decode(VaultAttestation.self, from: VaultFillTesting.rewriting(
                    CBOREncoder().encode(attestation), path: ["executorID"], to: id))
            }, "attestation, decode: \(text.count)")
            #expect(VaultFillOutput.decode(message: try VaultFillTesting.rewriting(
                VaultFillOutput.attestation(attestation).encodedMessage(), path: ["attestation", "executorID"], to: id)) == nil)
            #expect(VaultFillTesting.refuses {
                _ = try CBORDecoder().decode(VaultFillReceipt.self, from: VaultFillTesting.rewriting(
                    CBOREncoder().encode(receipt), path: ["executorID"], to: id))
            }, "receipt, decode: \(text.count)")
            #expect(VaultFillOutput.decode(message: try VaultFillTesting.rewriting(
                VaultFillOutput.receipt(receipt).encodedMessage(), path: ["receipt", "executorID"], to: id)) == nil)
            #expect(VaultFillInput.decode(message: try VaultFillTesting.rewriting(
                cancel.encodedMessage(), path: ["executorID"], to: id)) == nil, "cancel, decode: \(text.count)")
            #expect(VaultFillTesting.refuses {
                _ = try CBORDecoder().decode(VaultFillRequest.self, from: VaultFillTesting.rewriting(
                    CBOREncoder().encode(fill), path: ["executorID"], to: id))
            }, "fill request, decode: \(text.count)")
            #expect(VaultFillInput.decode(message: try VaultFillTesting.rewriting(
                VaultFillInput.fill(fill).encodedMessage(), path: ["request", "executorID"], to: id)) == nil)
        }
    }

    @Test func listsAreCountedBeforeTheyAreRead() throws {
        let record = try VaultFillTesting.signedRecord()
        // Encoding refuses 65 records; 64 fit the count cap (their size is a separate cap, below).
        #expect(VaultFillTesting.refuses {
            _ = try CBOREncoder().encode(VaultFillOutput.executors(Array(repeating: record, count: 65)))
        })
        // A hand-made message naming 65 (empty, invalid) records is refused on the count, whatever the elements are.
        let crafted = VaultFillTesting.serialized(VaultFillTesting.map([
            ("type", .text("executors")), ("records", .array(Array(repeating: .map([]), count: 65))),
        ]))
        #expect(VaultFillOutput.decode(message: crafted) == nil)
        #expect(VaultFillTesting.refuses { _ = try CBORDecoder().decode(VaultFillOutput.self, from: crafted) })

        // Fields, checks and receipts.
        var request = try VaultFillTesting.request(digest: Data(repeating: 1, count: 32))
        request.fields = (0..<9).map { VaultFillField(rawValue: "f\($0)") }
        let nineFields = request
        #expect(VaultFillTesting.refuses { _ = try CBOREncoder().encode(nineFields) })
        request.fields = (0..<8).map { VaultFillField(rawValue: "f\($0)") }
        _ = try CBOREncoder().encode(request)
        var receipt = VaultFillTesting.unsignedReceipt(filled: true)
        receipt.checks = (0..<33).map { "check\($0)" }
        let manyChecks = receipt
        #expect(VaultFillTesting.refuses { _ = try manyChecks.canonicalBytes() })
        receipt.checks = (0..<32).map { "check\($0)" }
        _ = try receipt.canonicalBytes()
        receipt.filled = (0..<9).map { VaultFillField(rawValue: "f\($0)") }
        let manyFilled = receipt
        #expect(VaultFillTesting.refuses { _ = try manyFilled.canonicalBytes() })
    }

    @Test func aMessageOverTheCapIsNotEncodedAndNotDecoded() throws {
        // 64 records of realistic size (a 64-digit host ID) are over the 16 KiB message cap: the message cap, not the count
        // cap, bounds a list of that many (about 40 fit; plan §6.2.4 gives both caps).
        var record = try VaultFillTesting.signedRecord()
        record.hostDeviceID = String(repeating: "a", count: 64)
        let many = VaultFillOutput.executors(Array(repeating: record, count: 64))
        #expect(VaultFillTesting.refuses { _ = try many.encodedMessage() })
        // The shared encoder writes it (the count cap holds); the helper refuses to read it back, unparsed.
        let wire = try CBOREncoder().encode(many)
        #expect(wire.count > VaultFillChannel.maximumMessageBytes)
        #expect(VaultFillOutput.decode(message: wire) == nil)
        let oversize = Data(repeating: 0x00, count: VaultFillChannel.maximumMessageBytes + 1)
        #expect(VaultFillOutput.decode(message: oversize) == nil)
        #expect(VaultFillInput.decode(message: oversize) == nil)
        // A handful of records fit.
        let few = VaultFillOutput.executors(Array(repeating: record, count: 20))
        #expect(VaultFillOutput.decode(message: try few.encodedMessage()) == few)
    }

    @Test func hostileBytesNeverTrapAndNeverDecode() throws {
        let valid = try VaultFillOutput.attestation(VaultFillTesting.signedAttestation()).encodedMessage()
        // An integer outside its field's range (a pid above Int32, a negative length).
        let badIntegers: [([String], CBORValue)] = [
            (["attestation", "app", "pid"], .unsigned(1 << 40)),
            (["attestation", "element", "length"], .negative(0)),
            (["attestation", "element", "length"], .unsigned(1 << 33)),
            (["attestation", "atMilliseconds"], .negative(4)),
            (["attestation", "element", "frame"], .array([.unsigned(1 << 40), .unsigned(1), .unsigned(1), .unsigned(1)])),
        ]
        for (path, value) in badIntegers {
            let crafted = try VaultFillTesting.rewriting(valid, path: path, to: value)
            #expect(VaultFillOutput.decode(message: crafted) == nil, "\(path.joined(separator: ".")) accepted a bad integer")
        }
        // A float where an integer belongs, a tag, an indefinite length: refused before the parser.
        let withFloat = try VaultFillTesting.rewriting(valid, path: ["attestation", "app", "pid"], to: .float(1.5))
        #expect(VaultFillOutput.decode(message: withFloat) == nil)
        let tagged = Data([0xA2, 0x64] + Array("type".utf8) + [0xC1, 0x61, 0x78])
        #expect(VaultFillOutput.decode(message: tagged) == nil)
        #expect(VaultFillOutput.decode(message: Data([0xBF, 0xFF])) == nil)
        // A length longer than the input, and a huge count.
        #expect(VaultFillOutput.decode(message: Data([0xA1, 0x64, 0x74])) == nil)
        #expect(VaultFillOutput.decode(message: Data([0x9B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])) == nil)
        #expect(VaultFillOutput.decode(message: Data([0xBB, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])) == nil)
        // Nesting past the helper's bound.
        var deep = CBORValue.text("x")
        for _ in 0..<20 { deep = VaultFillTesting.map([("type", deep)]) }
        #expect(VaultFillOutput.decode(message: VaultFillTesting.serialized(deep)) == nil)
        // Not a map, empty, truncated at many lengths of a valid message.
        for hostile in [Data(), Data([0x00]), Data([0xF6]), Data([0x80]), Data("{}".utf8)] {
            #expect(VaultFillInput.decode(message: hostile) == nil)
            #expect(VaultFillOutput.decode(message: hostile) == nil)
        }
        for length in stride(from: 0, to: valid.count, by: 7) {
            #expect(VaultFillOutput.decode(message: Data(valid.prefix(length))) == nil, "a truncation to \(length) bytes decoded")
        }
        // Bytes of a valid message flipped in turn never trap (a flip may or may not still decode).
        for index in stride(from: 0, to: valid.count, by: 5) {
            var flipped = valid
            flipped[index] ^= 0xFF
            _ = VaultFillOutput.decode(message: flipped)
        }
    }

    @Test func noFloatsAppearInAnyCanonicalForm() throws {
        func containsFloat(_ value: CBORValue) -> Bool {
            switch value {
            case .float: return true
            case .array(let items): return items.contains(where: containsFloat)
            case .map(let pairs): return pairs.contains { containsFloat($0.0) || containsFloat($0.1) }
            default: return false
            }
        }
        let blobs: [Data] = [
            try VaultFillTesting.signedRecord().canonicalBytes(),
            try VaultFillTesting.signedAttestation().canonicalBytes(),
            try VaultFillTesting.signedReceipt(filled: true).canonicalBytes(),
            try CBOREncoder().encode(try VaultFillTesting.request(digest: Data(repeating: 1, count: 32))),
            try VaultFillTesting.payload().canonicalBytes(),
        ]
        for blob in blobs {
            #expect(!containsFloat(try CBORValue.parse(Array(blob))))
        }
        // The canonical map's keys are in the encoder's bytewise order of their encoded form (shorter keys first).
        let record = try VaultFillTesting.signedRecord().canonicalBytes()
        #expect(try VaultFillTesting.keys(record) == [
            "tier", "version", "executorID", "sealingKey", "signingKey", "workspaceID", "hostDeviceID", "executorClass",
        ])
        // The signature is not part of the canonical map; it is part of the wire map.
        #expect(!(try VaultFillTesting.keys(record)).contains("signature"))
        #expect((try VaultFillTesting.keys(CBOREncoder().encode(VaultFillTesting.signedRecord()))).contains("signature"))
    }

    @Test func openStringsRoundTripAnUnknownValue() throws {
        #expect(VaultFillMode.axSet.rawValue == "axSet")
        #expect(VaultFillMode.typePid.rawValue == "typePid")
        #expect(VaultFillMode.typeUinput.rawValue == "typeUinput")
        #expect(VaultFillMode.dom.rawValue == "dom")
        #expect(VaultFillField.username.rawValue == "username")
        #expect(VaultFillField.password.rawValue == "password")
        #expect(VaultFillField.totp.rawValue == "totp")
        var attestation = try VaultFillTesting.unsignedAttestation()
        attestation.fillMode = VaultFillMode(rawValue: "futureMode")
        let signed = try attestation.signed(with: VaultFillTesting.executorSign)
        let decoded = try CBORDecoder().decode(VaultAttestation.self, from: try CBOREncoder().encode(signed))
        #expect(decoded.fillMode.rawValue == "futureMode")
        #expect(decoded.verify(executorSigningKey: try VaultFillTesting.executorSigning().publicKey.rawRepresentation))
        var request = try VaultFillTesting.request(digest: Data(repeating: 1, count: 32))
        request.fields = [VaultFillField(rawValue: "futureField")]
        let roundTrip = try CBORDecoder().decode(VaultFillRequest.self, from: try CBOREncoder().encode(request))
        #expect(roundTrip.fields == [VaultFillField(rawValue: "futureField")])
        // An empty or oversize open string is refused on decode.
        let empty = VaultFillTesting.serialized(.text(""))
        let oversize = VaultFillTesting.serialized(.text(String(repeating: "a", count: 257)))
        for bad in [empty, oversize] {
            #expect(VaultFillTesting.refuses { _ = try CBORDecoder().decode(VaultFillMode.self, from: bad) })
            #expect(VaultFillTesting.refuses { _ = try CBORDecoder().decode(VaultFillField.self, from: bad) })
        }
    }

    @Test func channelConstantsAreTheFrozenValues() {
        #expect(VaultFillChannel.namespace == "org.hydrangea.vault.fill")
        #expect(VaultFillChannel.version == 1)
        #expect(VaultFillChannel.maximumMessageBytes == 16_384)
    }

    // MARK: The `canHostVaultExecutors` bit

    private static let bitKey = "canHostVaultExecutors"

    @Test(arguments: HydrangeaWireDialect.allCases)
    func theBitIsEncodedOnlyWhenTrue(_ dialect: HydrangeaWireDialect) throws {
        let encoder = CBOREncoder(wireDialect: dialect)
        let absent = WireCapabilities(canModifyToolInput: true, allowAlwaysScopes: [], canSyncRoster: true)
        let explicitFalse = WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canSyncRoster: true, canHostVaultExecutors: false)
        let on = WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canSyncRoster: true, canHostVaultExecutors: true)
        let absentBytes = try encoder.encode(absent)
        let falseBytes = try encoder.encode(explicitFalse)
        let onBytes = try encoder.encode(on)

        // An absent bit changes no existing bytes: false encodes exactly as the build before it did.
        #expect(absentBytes == falseBytes)
        #expect(try !VaultFillTesting.keys(absentBytes).contains(Self.bitKey))
        #expect(try !VaultFillTesting.keys(falseBytes).contains(Self.bitKey))
        #expect(try VaultFillTesting.keys(onBytes).contains(Self.bitKey))
        // Removing the key from the true form gives exactly the bytes of the false form: nothing else moved.
        #expect(try VaultFillTesting.rewriting(onBytes, path: [Self.bitKey], to: nil) == absentBytes)
        // Decode.
        #expect(try CBORDecoder().decode(WireCapabilities.self, from: onBytes).canHostVaultExecutors)
        #expect(try !CBORDecoder().decode(WireCapabilities.self, from: absentBytes).canHostVaultExecutors)
        #expect(try !CBORDecoder().decode(WireCapabilities.self, from: falseBytes).canHostVaultExecutors)
        #expect(try CBORDecoder().decode(WireCapabilities.self, from: onBytes) == on)
        // A peer that wrote the key as false reads as false.
        let writtenFalse = try VaultFillTesting.rewriting(onBytes, path: [Self.bitKey], to: .bool(false))
        #expect(try !CBORDecoder().decode(WireCapabilities.self, from: writtenFalse).canHostVaultExecutors)
    }

    @Test func theBitIsIndependentOfTheVaultEntryBit() throws {
        let hosting = WireCapabilities(canModifyToolInput: true, allowAlwaysScopes: [], canHostVaultExecutors: true)
        let decodedHosting = try CBORDecoder().decode(WireCapabilities.self, from: CBOREncoder().encode(hosting))
        #expect(decodedHosting.canHostVaultExecutors)
        #expect(!decodedHosting.canHoldVaultEntries)
        let holding = WireCapabilities(canModifyToolInput: true, allowAlwaysScopes: [], canHoldVaultEntries: true)
        let decodedHolding = try CBORDecoder().decode(WireCapabilities.self, from: CBOREncoder().encode(holding))
        #expect(decodedHolding.canHoldVaultEntries)
        #expect(!decodedHolding.canHostVaultExecutors)
        let both = WireCapabilities(
            canModifyToolInput: true, allowAlwaysScopes: [], canHoldVaultEntries: true, canHostVaultExecutors: true)
        let decodedBoth = try CBORDecoder().decode(WireCapabilities.self, from: CBOREncoder().encode(both))
        #expect(decodedBoth.canHoldVaultEntries && decodedBoth.canHostVaultExecutors)
        #expect(!WireCapabilities(canModifyToolInput: true, allowAlwaysScopes: []).canHostVaultExecutors)
    }

    @Test func theBitIsAHostFactAndNotOnTheClientCapabilities() throws {
        let labels = Mirror(reflecting: WireClientCapabilities()).children.compactMap(\.label)
        #expect(!labels.contains(Self.bitKey))
        let clientBytes = try CBOREncoder().encode(WireClientCapabilities(mesh: 1, canHost: true, canHoldVaultEntries: true))
        #expect(try !VaultFillTesting.keys(clientBytes).contains(Self.bitKey))
        let hostLabels = Mirror(reflecting: WireCapabilities(canModifyToolInput: true, allowAlwaysScopes: []))
            .children.compactMap(\.label)
        #expect(hostLabels.contains(Self.bitKey))
    }

    @Test func olderHostFramesDecodeFalse() throws {
        for dialect in HydrangeaWireDialect.allCases {
            let encoder = CBOREncoder(wireDialect: dialect)
            let v2Host = try encoder.encode(WireCapabilities(
                canModifyToolInput: false, allowAlwaysScopes: [], canSyncRoster: true,
                canHoldGuests: true, canEnforceGuests: true, canHoldVaultEntries: true))
            let decoded = try CBORDecoder().decode(WireCapabilities.self, from: v2Host)
            #expect(decoded.canHoldVaultEntries)
            #expect(!decoded.canHostVaultExecutors)
        }
    }

    // MARK: The observation field

    @Test func observationRecordsTheBitLiveNotSticky() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var record = PeerWireObservation(observedAt: t0, lastAdvertisedCanHostVaultExecutors: true)
        #expect(record.lastAdvertisedCanHostVaultExecutors == true)
        // A later handshake without the bit clears it: live, not sticky.
        record.merge(PeerWireObservation(observedAt: t0 + 10, lastAdvertisedCanHostVaultExecutors: false))
        #expect(record.lastAdvertisedCanHostVaultExecutors == false)
        // An observation that did not record it (nil) keeps what is known.
        record.merge(PeerWireObservation(observedAt: t0 + 20, lastAdvertisedCanHostVaultExecutors: true))
        record.merge(PeerWireObservation(observedAt: t0 + 30))
        #expect(record.lastAdvertisedCanHostVaultExecutors == true)
        // A demonstrably older observation is dropped.
        record.merge(PeerWireObservation(observedAt: t0 + 5, lastAdvertisedCanHostVaultExecutors: false))
        #expect(record.lastAdvertisedCanHostVaultExecutors == true)
        // `merging` folds the same way, and the default is nil (not observed).
        #expect(PeerWireObservation().lastAdvertisedCanHostVaultExecutors == nil)
        #expect(PeerWireObservation().merging(PeerWireObservation(lastAdvertisedCanHostVaultExecutors: true))
            .lastAdvertisedCanHostVaultExecutors == true)
    }

    @Test func observationIsIndependentOfTheVaultEntryField() {
        let record = PeerWireObservation(
            lastAdvertisedCanHoldVaultEntries: true, lastAdvertisedCanHostVaultExecutors: false)
        #expect(record.lastAdvertisedCanHoldVaultEntries == true)
        #expect(record.lastAdvertisedCanHostVaultExecutors == false)
        var folded = PeerWireObservation(lastAdvertisedCanHostVaultExecutors: true)
        folded.merge(PeerWireObservation(lastAdvertisedCanHoldVaultEntries: true))
        #expect(folded.lastAdvertisedCanHostVaultExecutors == true)
        #expect(folded.lastAdvertisedCanHoldVaultEntries == true)
    }

    @Test func observationRoundTripsAndAnOlderRecordDecodesNil() throws {
        for value in [true, false] {
            let record = PeerWireObservation(
                observedAt: Date(timeIntervalSince1970: 1_800_000_000), lastAdvertisedCanHostVaultExecutors: value)
            let decoded = try CBORDecoder().decode(
                PeerWireObservation.self, from: try CBOREncoder().encode(record))
            #expect(decoded.lastAdvertisedCanHostVaultExecutors == value)
            #expect(decoded == record)
        }
        // A record that never had the field (every stored one before V3) decodes nil, and encodes without the key.
        let older = PeerWireObservation(observedAt: Date(timeIntervalSince1970: 1_800_000_000))
        let bytes = try CBOREncoder().encode(older)
        #expect(try !VaultFillTesting.keys(bytes).contains("lastAdvertisedCanHostVaultExecutors"))
        #expect(try CBORDecoder().decode(PeerWireObservation.self, from: bytes)
            .lastAdvertisedCanHostVaultExecutors == nil)
    }
}
