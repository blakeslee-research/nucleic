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

    // MARK: Round trips and the view's messages

    // MARK: Caps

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

    // MARK: The `canHostVaultExecutors` bit

    // MARK: The observation field

}
