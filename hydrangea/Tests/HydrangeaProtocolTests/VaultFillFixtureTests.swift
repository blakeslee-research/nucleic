import Foundation
import Testing

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import HydrangeaProtocol

/// Byte-for-byte pins for the fill view's wire types and the executor contract's signed formats
/// (`hydrangea/fixtures/vault-fill/v1/`, credential vault plan §6.2.4, "Corpora"; §8 item 10).
///
/// Generate it, once, from the `hydrangea/` package root with:
///
///     HYDRANGEA_UPDATE_VAULT_FILL_FIXTURES=1 swift test --filter VaultFillFixtureTests
///
/// The updater writes each file from the fixed values (`VaultFillTesting`) **except** the files that cannot be remade:
/// every `*.signature.hex` (CryptoKit's Ed25519 signatures are randomized) and `fill-request.cbor.hex` (a sealed box uses
/// a fresh ephemeral key and nonce). It writes those only when they do not exist, and afterwards only verifies them: the
/// updater fails when a stored signature no longer verifies or the stored request no longer opens to the fixed payload.
/// Every file derived from them (the input and output cases, the tamper cases) is written from the stored values, so it
/// regenerates deterministically. A deliberate format change deletes the affected stored files, reruns the updater, and is
/// reviewed as a wire change; a change that is not additive starts `v2/` with new domains.
@Suite struct VaultFillFixtureTests {
    static let corpus: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // HydrangeaProtocolTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // package root
        .appendingPathComponent("fixtures/vault-fill/v1", isDirectory: true)

    static let updateVariable = "HYDRANGEA_UPDATE_VAULT_FILL_FIXTURES"
    static let updaterCommand = "HYDRANGEA_UPDATE_VAULT_FILL_FIXTURES=1 swift test --filter VaultFillFixtureTests"

    // MARK: Case names

    /// One name per case of the two enums. The switches are exhaustive: a new case does not compile until it is named here
    /// and so has a corpus file.
    static func name(_ input: VaultFillInput) -> String {
        switch input {
        case .listExecutors: return "input-listExecutors"
        case .attest: return "input-attest"
        case .fill: return "input-fill"
        case .cancel: return "input-cancel"
        }
    }

    static func name(_ output: VaultFillOutput) -> String {
        switch output {
        case .executors: return "output-executors"
        case .attestation: return "output-attestation"
        case .receipt: return "output-receipt"
        case .refused: return "output-refused"
        }
    }

    /// The tamper cases: each a wire message that must not be accepted, all with verdict `rejected`.
    enum Tamper: String, CaseIterable, Sendable {
        case changedOrigin = "changed-origin"
        case changedNonce = "changed-nonce"
        case changedFingerprint = "changed-fingerprint"
        case changedHost = "changed-host"
        case truncatedSignature = "truncated-signature"
        case oversized = "oversized"

        /// The case's wire message, derived from the stored signed values (their signatures are kept).
        func payload() throws -> Data {
            switch self {
            case .changedOrigin:
                var attestation = try VaultFillFixtureTests.storedAttestation()
                attestation.page?.topOrigin = "https://evil.example.net"
                return try VaultFillOutput.attestation(attestation).encodedMessage()
            case .changedNonce:
                var attestation = try VaultFillFixtureTests.storedAttestation()
                attestation.nonce[0] ^= 0x01
                return try VaultFillOutput.attestation(attestation).encodedMessage()
            case .changedFingerprint:
                var attestation = try VaultFillFixtureTests.storedAttestation()
                attestation.elementFingerprint[0] ^= 0x01
                return try VaultFillOutput.attestation(attestation).encodedMessage()
            case .changedHost:
                var record = try VaultFillFixtureTests.storedRecord()
                record.hostDeviceID = String(repeating: "f", count: 64)
                return try VaultFillOutput.executors([record]).encodedMessage()
            case .truncatedSignature:
                var attestation = try VaultFillFixtureTests.storedAttestation()
                attestation.signature = Data(attestation.signature.prefix(63))
                return try VaultFillOutput.attestation(attestation).encodedMessage()
            case .oversized:
                // A `refused` whose reason is one byte over the 256-byte string cap: refused on decode.
                return VaultFillTesting.serialized(VaultFillTesting.map([
                    ("type", .text("refused")), ("reason", .text(String(repeating: "a", count: 257))),
                ]))
            }
        }
    }

    // MARK: Files

    /// Every file the corpus holds.
    static let pinnedFiles: Set<String> = {
        var names: Set<String> = [
            "README.md",
            "host.signing-public-key.hex", "executor.signing-public-key.hex", "executor.sealing-public-key.hex",
            "executor-record.cbor.hex", "executor-record.signature.hex",
            "attestation.cbor.hex", "attestation.signature.hex", "attestation.digest.hex",
            "fill-request.cbor.hex", "fill-request.aad.txt",
            "receipt-filled.cbor.hex", "receipt-filled.signature.hex",
            "receipt-refused.cbor.hex", "receipt-refused.signature.hex",
            "input-listExecutors.cbor.hex", "input-attest.cbor.hex", "input-fill.cbor.hex", "input-cancel.cbor.hex",
            "output-executors.cbor.hex", "output-attestation.cbor.hex", "output-receipt.cbor.hex",
            "output-refused.cbor.hex",
        ]
        for item in Tamper.allCases {
            names.insert("\(item.rawValue).cbor.hex")
            names.insert("\(item.rawValue).verdict")
        }
        return names
    }()

    // MARK: Stored values

    static func storedRecord() throws -> VaultExecutorRecord {
        var record = try VaultFillTesting.unsignedRecord()
        record.signature = try readHex("executor-record.signature.hex")
        return record
    }

    static func storedAttestation() throws -> VaultAttestation {
        var attestation = try VaultFillTesting.unsignedAttestation()
        attestation.signature = try readHex("attestation.signature.hex")
        return attestation
    }

    static func storedReceipt(filled: Bool) throws -> VaultFillReceipt {
        var receipt = VaultFillTesting.unsignedReceipt(filled: filled)
        receipt.signature = try readHex(filled ? "receipt-filled.signature.hex" : "receipt-refused.signature.hex")
        return receipt
    }

    static func storedRequest() throws -> VaultFillRequest {
        try CBORDecoder().decode(VaultFillRequest.self, from: try readHex("fill-request.cbor.hex"))
    }

    /// The four inputs of the corpus, one per case.
    static func inputs() throws -> [VaultFillInput] {
        [
            .listExecutors(workspaceID: VaultFillTesting.workspaceID),
            .attest(VaultAttestRequest(
                executorID: VaultFillTesting.executorID, nonce: VaultFillTesting.nonce,
                target: VaultFillTarget(workspaceID: VaultFillTesting.workspaceID, ref: "e17"))),
            .fill(try storedRequest()),
            .cancel(executorID: VaultFillTesting.executorID, nonce: VaultFillTesting.nonce),
        ]
    }

    /// The four outputs of the corpus, one per case.
    static func outputs() throws -> [VaultFillOutput] {
        [
            .executors([try storedRecord()]),
            .attestation(try storedAttestation()),
            .receipt(try storedReceipt(filled: true)),
            .refused(nonce: VaultFillTesting.nonce, reason: "elementChanged"),
        ]
    }

    /// What a payload is worth: `rejected` when it does not decode or a signature in it does not verify, `verified` when
    /// every signature in it verifies, `unsigned` for a message that carries none.
    static func verdict(of payload: Data) throws -> String {
        guard let output = VaultFillOutput.decode(message: payload) else { return "rejected" }
        let hostKey = try readHex("host.signing-public-key.hex")
        let executorKey = try readHex("executor.signing-public-key.hex")
        switch output {
        case .executors(let records):
            return records.allSatisfy { $0.verify(hostSigningPublicKey: hostKey) } ? "verified" : "rejected"
        case .attestation(let attestation):
            return attestation.verify(executorSigningKey: executorKey) ? "verified" : "rejected"
        case .receipt(let receipt):
            return receipt.verify(executorSigningKey: executorKey) ? "verified" : "rejected"
        case .refused:
            return "unsigned"
        }
    }

    // MARK: Updater

    static let updateFailure: String? = {
        guard ProcessInfo.processInfo.environment[VaultFillFixtureTests.updateVariable] == "1" else { return nil }
        do {
            try VaultFillFixtureTests.updateCorpus()
            return nil
        } catch {
            return "\(error)"
        }
    }()

    /// Writes `name` (a signature over `domain + canonical`) only when it does not exist, then checks that the stored one
    /// verifies under `publicKey`.
    private static func ensureSignature(
        _ name: String, domain: Data, canonical: Data, sign: (Data) throws -> Data, publicKey: Data
    ) throws {
        if !FileManager.default.fileExists(atPath: corpus.appendingPathComponent(name).path) {
            try writeHex(try sign(domain + canonical), to: name)
        }
        let stored = try readHex(name)
        guard stored.count == 64, DeviceIdentity.verify(stored, of: domain + canonical, publicKey: publicKey) else {
            throw UpdateError.storedValueNoLongerVerifies(name)
        }
    }

    private static func updateCorpus() throws {
        try FileManager.default.createDirectory(at: corpus, withIntermediateDirectories: true)
        let host = try VaultFillTesting.host()
        let executorSigning = try VaultFillTesting.executorSigning()
        let executorKey = executorSigning.publicKey.rawRepresentation
        let sealingKey = try VaultFillTesting.executorSealing().publicKey.rawRepresentation
        try writeHex(host.signingPublicKey, to: "host.signing-public-key.hex")
        try writeHex(executorKey, to: "executor.signing-public-key.hex")
        try writeHex(sealingKey, to: "executor.sealing-public-key.hex")

        let record = try VaultFillTesting.unsignedRecord()
        try writeHex(try record.canonicalBytes(), to: "executor-record.cbor.hex")
        try ensureSignature(
            "executor-record.signature.hex", domain: VaultExecutorRecord.signingDomain,
            canonical: try record.canonicalBytes(), sign: host.sign, publicKey: host.signingPublicKey)

        let attestation = try VaultFillTesting.unsignedAttestation()
        try writeHex(try attestation.canonicalBytes(), to: "attestation.cbor.hex")
        try writeHex(try attestation.digest(), to: "attestation.digest.hex")
        try ensureSignature(
            "attestation.signature.hex", domain: VaultAttestation.signingDomain,
            canonical: try attestation.canonicalBytes(), sign: VaultFillTesting.executorSign, publicKey: executorKey)

        for filled in [true, false] {
            let receipt = VaultFillTesting.unsignedReceipt(filled: filled)
            let name = filled ? "receipt-filled" : "receipt-refused"
            try writeHex(try receipt.canonicalBytes(), to: "\(name).cbor.hex")
            try ensureSignature(
                "\(name).signature.hex", domain: VaultFillReceipt.signingDomain,
                canonical: try receipt.canonicalBytes(), sign: VaultFillTesting.executorSign, publicKey: executorKey)
        }

        // The request holds a sealed box (a fresh ephemeral key and nonce), so it is written once and afterwards only
        // checked: it must still open to the fixed payload under the fixed AAD.
        let digest = try readHex("attestation.digest.hex")
        if !FileManager.default.fileExists(atPath: corpus.appendingPathComponent("fill-request.cbor.hex").path) {
            try writeHex(try CBOREncoder().encode(try VaultFillTesting.request(digest: digest)), to: "fill-request.cbor.hex")
        }
        try checkStoredRequest(digest: digest)
        try writeText(
            String(decoding: VaultFillTesting.aad(digest: digest), as: UTF8.self) + "\n", to: "fill-request.aad.txt")

        for input in try inputs() {
            try writeHex(try input.encodedMessage(), to: "\(name(input)).cbor.hex")
        }
        for output in try outputs() {
            try writeHex(try output.encodedMessage(), to: "\(name(output)).cbor.hex")
        }
        for item in Tamper.allCases {
            let payload = try item.payload()
            try writeHex(payload, to: "\(item.rawValue).cbor.hex")
            try writeText(try verdict(of: payload) + "\n", to: "\(item.rawValue).verdict")
        }
        try writeText(readme, to: "README.md")
    }

    /// The stored request opens, under the fixed key and AAD, to the fixed payload.
    private static func checkStoredRequest(digest: Data) throws {
        let request = try storedRequest()
        let opened = try request.box.open(
            with: try VaultFillTesting.executorSealing(), additionalData: VaultFillTesting.aad(digest: digest))
        guard try VaultFillPayload(canonicalBytes: opened) == VaultFillTesting.payload(),
              request.attestationDigest == digest, request.nonce == VaultFillTesting.nonce,
              request.entryID == VaultFillTesting.entryIDText, request.entryVersion == VaultFillTesting.entryVersion
        else { throw UpdateError.storedValueNoLongerVerifies("fill-request.cbor.hex") }
    }

    enum UpdateError: Error, CustomStringConvertible {
        case storedValueNoLongerVerifies(String)

        var description: String {
            switch self {
            case .storedValueNoLongerVerifies(let name):
                return "\(name) no longer verifies against the values it was made from; if the change is "
                    + "intentional, delete it and rerun the updater (it never re-signs or re-seals on its own)"
            }
        }
    }

    static let readme = """
        # vault-fill/v1

        Byte-for-byte pins for the credential vault's fill view and the executor contract's signed formats
        (`HydrangeaProtocol/Vault/VaultFillMessages.swift`; vault plan §6.2.4, §8 items 4, 7 and 10). Every payload is
        CBOR written by `CBOREncoder(wireDialect: .v1)`; every byte field is a CBOR byte string; nil fields are left out;
        no number is a float. Every fixed value (keys from fixed seeds, the nonce, the fingerprint, the times) is in
        `VaultFillTesting` (`Tests/HydrangeaProtocolTests/VaultFillMessagesTests.swift`). Nothing here holds a secret: the
        one box is sealed, and its plaintext is an obviously fake sentinel.

        | File | What it pins |
        |---|---|
        | `host.signing-public-key.hex` | the hosting device's Ed25519 key (it signs the executor record) |
        | `executor.signing-public-key.hex`, `executor.sealing-public-key.hex` | the executor's Ed25519 and X25519 public keys |
        | `executor-record.cbor.hex`, `executor-record.signature.hex` | the record's canonical bytes (every field but `signature`) and its stored signature over `"hydrangea-vault-executor-v1\\0"` + those bytes |
        | `attestation.cbor.hex`, `attestation.signature.hex`, `attestation.digest.hex` | the attestation's canonical bytes, its stored signature over `"hydrangea-vault-attestation-v1\\0"` + them, and their SHA-256 (the AAD's `<attestationDigest>`) |
        | `fill-request.cbor.hex`, `fill-request.aad.txt` | a `VaultFillRequest` whose box holds a fake payload sealed to the executor's sealing key, and the AAD string it was sealed under (the nonce, the attestation digest, the entry, its version, the requested fields as a sorted set, and `submit`). The box is random, so the file is written once and afterwards only checked |
        | `receipt-filled.*`, `receipt-refused.*` | a receipt's canonical bytes (`.cbor.hex`) and stored signature (`.signature.hex`) over `"hydrangea-vault-receipt-v1\\0"` + them |
        | `input-<case>.cbor.hex`, `output-<case>.cbor.hex` | one message per case of `VaultFillInput` and `VaultFillOutput`, as `encodedMessage()` writes it: one map with a text key `type` |
        | `<tamper>.cbor.hex`, `<tamper>.verdict` | a message that must not be accepted, and its verdict (`rejected`) |

        The tamper cases are `changed-origin` (the attested top origin), `changed-nonce`, `changed-fingerprint` and
        `changed-host` (the record's host device), each keeping the stored signature, so verification fails;
        `truncated-signature` (63 bytes); and `oversized` (a `refused` whose reason is 257 bytes, refused on decode).

        ## Regenerating

        From the `hydrangea/` package root:

        ```sh
        HYDRANGEA_UPDATE_VAULT_FILL_FIXTURES=1 swift test --filter VaultFillFixtureTests
        ```

        The updater rebuilds every file from the fixed values except every `*.signature.hex` and `fill-request.cbor.hex`,
        which it writes only when the file does not exist: Ed25519 signatures and sealed boxes are randomized, so
        remaking them would change the corpus on every run. Each is created once and afterwards only verified, and the
        updater fails if a stored signature no longer verifies or the stored request no longer opens to the fixed
        payload. The input, output and tamper cases are derived from the stored values and so regenerate
        deterministically.

        If an intentional change to a canonical encoding breaks a stored value:

        1. Delete the affected stored files deliberately.
        2. Run the updater again.
        3. Review the diff as a wire change.

        A change that is not additive starts a `v2/` corpus with new signing domains.

        """

    // MARK: Tests

    @Test func keysArePinned() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        #expect(try Self.readHex("host.signing-public-key.hex") == VaultFillTesting.host().signingPublicKey)
        #expect(try Self.readHex("executor.signing-public-key.hex")
            == VaultFillTesting.executorSigning().publicKey.rawRepresentation)
        #expect(try Self.readHex("executor.sealing-public-key.hex")
            == VaultFillTesting.executorSealing().publicKey.rawRepresentation)
    }

    @Test func recordMatchesTheCorpus() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let record = try Self.storedRecord()
        let canonical = try record.canonicalBytes()
        #expect(canonical == (try Self.readHex("executor-record.cbor.hex")), "record canonical bytes drifted")
        let hostKey = try Self.readHex("host.signing-public-key.hex")
        #expect(record.signature.count == 64)
        #expect(record.verify(hostSigningPublicKey: hostKey), "the stored record signature does not verify")
        // Independent of the type: the stored canonical bytes behind the domain verify.
        #expect(VaultExecutorRecord.signingDomain == Data("hydrangea-vault-executor-v1\u{0}".utf8))
        #expect(DeviceIdentity.verify(record.signature, of: VaultExecutorRecord.signingDomain + canonical, publicKey: hostKey))
        // The map's keys are in the encoder's bytewise order of their encoded form: shorter keys first.
        #expect(try Self.canonicalKeys("executor-record.cbor.hex") == [
            "tier", "version", "executorID", "sealingKey", "signingKey", "workspaceID", "hostDeviceID", "executorClass",
        ])
        // The record is a map of exactly the signed fields, bytes as byte strings.
        #expect(try CBORDecoder().decode(VaultExecutorRecord.self, from: CBOREncoder().encode(record)) == record)
    }

    @Test func attestationMatchesTheCorpus() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let attestation = try Self.storedAttestation()
        let canonical = try attestation.canonicalBytes()
        #expect(canonical == (try Self.readHex("attestation.cbor.hex")), "attestation canonical bytes drifted")
        let executorKey = try Self.readHex("executor.signing-public-key.hex")
        #expect(attestation.verify(executorSigningKey: executorKey), "the stored attestation signature does not verify")
        #expect(DeviceIdentity.verify(
            attestation.signature, of: VaultAttestation.signingDomain + canonical, publicKey: executorKey))
        let digest = try Self.readHex("attestation.digest.hex")
        #expect(digest == Data(SHA256.hash(data: canonical)))
        #expect(try attestation.digest() == digest)
        #expect(digest.count == 32)
        #expect(try Self.canonicalKeys("attestation.cbor.hex") == [
            "app", "page", "nonce", "element", "deviceID", "fillMode", "executorID", "workspaceID", "atMilliseconds",
            "elementFingerprint",
        ])
    }

    @Test func fillRequestMatchesTheCorpusAndOpensToTheFixedPayload() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let digest = try Self.readHex("attestation.digest.hex")
        let request = try Self.storedRequest()
        #expect(request.executorID == VaultFillTesting.executorID)
        #expect(request.nonce == VaultFillTesting.nonce)
        #expect(request.attestationDigest == digest)
        #expect(request.entryID == VaultFillTesting.entryIDText)
        #expect(request.entryVersion == VaultFillTesting.entryVersion)
        #expect(request.fields == [.username, .password])
        #expect(request.submit)
        // The AAD file is the string of §3.4, rebuilt from the stored digest.
        let aad = VaultFillTesting.aad(digest: digest)
        #expect(try Self.readText("fill-request.aad.txt") == String(decoding: aad, as: UTF8.self))
        #expect(try Self.readText("fill-request.aad.txt").hasPrefix("hydrangea-vault-fill-v1|"))
        // The stored box opens only with the executor's sealing key and that AAD.
        let sealing = try VaultFillTesting.executorSealing()
        let opened = try request.box.open(with: sealing, additionalData: aad)
        #expect(try VaultFillPayload(canonicalBytes: opened) == VaultFillTesting.payload())
        let otherVersion = VaultFillTesting.aad(digest: digest, version: VaultFillTesting.entryVersion + 1)
        #expect(VaultFillTesting.refuses { _ = try request.box.open(with: sealing, additionalData: otherVersion) })
        // The AAD binds the requested fields and `submit` too: a flipped `submit` or another field set does not open the
        // stored box, and the same set in another order does (the order carries no meaning).
        let flippedSubmit = VaultFillTesting.aad(digest: digest, submit: !request.submit)
        let fewerFields = VaultFillTesting.aad(digest: digest, fields: [.username])
        let moreFields = VaultFillTesting.aad(digest: digest, fields: request.fields + [.totp])
        for changed in [flippedSubmit, fewerFields, moreFields] {
            #expect(VaultFillTesting.refuses { _ = try request.box.open(with: sealing, additionalData: changed) })
        }
        let reordered = VaultFillTesting.aad(digest: digest, fields: request.fields.reversed())
        #expect(try VaultFillPayload(
            canonicalBytes: try request.box.open(with: sealing, additionalData: reordered)) == VaultFillTesting.payload())
        #expect(try Self.readText("fill-request.aad.txt").hasSuffix("|8:password,8:username|1"))
        // Re-encoding the decoded request gives the stored bytes.
        #expect(try CBOREncoder().encode(request) == (try Self.readHex("fill-request.cbor.hex")))
        // The file carries no plaintext.
        let wire = try Self.readHex("fill-request.cbor.hex")
        for sentinel in [VaultFillTesting.sentinelPassword, VaultFillTesting.sentinelUsername] {
            let found = wire.range(of: Data(sentinel.utf8)) != nil
            #expect(!found, "the stored request carries a plaintext value")
        }
    }

    @Test(arguments: [true, false])
    func receiptsMatchTheCorpus(_ filled: Bool) throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let name = filled ? "receipt-filled" : "receipt-refused"
        let receipt = try Self.storedReceipt(filled: filled)
        let canonical = try receipt.canonicalBytes()
        #expect(canonical == (try Self.readHex("\(name).cbor.hex")), "\(name) canonical bytes drifted")
        let executorKey = try Self.readHex("executor.signing-public-key.hex")
        #expect(receipt.verify(executorSigningKey: executorKey), "the stored \(name) signature does not verify")
        #expect(DeviceIdentity.verify(
            receipt.signature, of: VaultFillReceipt.signingDomain + canonical, publicKey: executorKey))
        #expect(receipt.outcome == (filled ? "filled" : "elementChanged"))
        #expect(receipt.filled == (filled ? [.username, .password] : []))
    }

    @Test func everyInputAndOutputCaseMatchesTheCorpus() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let inputs = try Self.inputs()
        #expect(Set(inputs.map { Self.name($0) }).count == 4)
        for input in inputs {
            let name = Self.name(input)
            let stored = try Self.readHex("\(name).cbor.hex")
            #expect(stored == (try input.encodedMessage()), "\(name) drifted")
            #expect(VaultFillInput.decode(message: stored) == input, "\(name) does not decode to its case")
            #expect(try CBORDecoder().decode(VaultFillInput.self, from: stored) == input)
            #expect(stored.count <= VaultFillChannel.maximumMessageBytes)
        }
        let outputs = try Self.outputs()
        #expect(Set(outputs.map { Self.name($0) }).count == 4)
        for output in outputs {
            let name = Self.name(output)
            let stored = try Self.readHex("\(name).cbor.hex")
            #expect(stored == (try output.encodedMessage()), "\(name) drifted")
            #expect(VaultFillOutput.decode(message: stored) == output, "\(name) does not decode to its case")
            #expect(try CBORDecoder().decode(VaultFillOutput.self, from: stored) == output)
            // A message that carries a signature still verifies from its wire form.
            #expect(try Self.verdict(of: stored) == (name == "output-refused" ? "unsigned" : "verified"))
        }
        // Each is one map with a `type` key and the keys the plan spells.
        #expect(try Self.canonicalKeys("input-listExecutors.cbor.hex") == ["type", "workspaceID"])
        #expect(try Self.canonicalKeys("input-attest.cbor.hex") == ["type", "request"])
        #expect(try Self.canonicalKeys("input-fill.cbor.hex") == ["type", "request"])
        #expect(try Self.canonicalKeys("input-cancel.cbor.hex") == ["type", "nonce", "executorID"])
        #expect(try Self.canonicalKeys("output-executors.cbor.hex") == ["type", "records"])
        #expect(try Self.canonicalKeys("output-attestation.cbor.hex") == ["type", "attestation"])
        #expect(try Self.canonicalKeys("output-receipt.cbor.hex") == ["type", "receipt"])
        #expect(try Self.canonicalKeys("output-refused.cbor.hex") == ["type", "nonce", "reason"])
    }

    @Test(arguments: Tamper.allCases)
    func tamperCaseIsRejected(_ item: Tamper) throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let stored = try Self.readHex("\(item.rawValue).cbor.hex")
        #expect(stored == (try item.payload()), "\(item.rawValue).cbor.hex drifted")
        #expect(try Self.readText("\(item.rawValue).verdict") == "rejected")
        #expect(try Self.verdict(of: stored) == "rejected")
        // Where the message decodes, the stage that refuses it is the signature, not the decoder.
        if item == .oversized {
            #expect(VaultFillOutput.decode(message: stored) == nil)
        } else {
            #expect(VaultFillOutput.decode(message: stored) != nil, "\(item.rawValue) no longer decodes")
        }
    }

    @Test func storedValuesAreEachCoveredByTheirSignature() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        // The untampered originals verify, so each tamper case above fails for its own change and nothing else.
        let hostKey = try Self.readHex("host.signing-public-key.hex")
        let executorKey = try Self.readHex("executor.signing-public-key.hex")
        #expect(try Self.storedRecord().verify(hostSigningPublicKey: hostKey))
        #expect(try Self.storedAttestation().verify(executorSigningKey: executorKey))
        #expect(try Self.storedReceipt(filled: true).verify(executorSigningKey: executorKey))
        #expect(try Self.storedReceipt(filled: false).verify(executorSigningKey: executorKey))
        // A signature does not verify under the other party's key.
        #expect(try !Self.storedRecord().verify(hostSigningPublicKey: executorKey))
        #expect(try !Self.storedAttestation().verify(executorSigningKey: hostKey))
    }

    @Test func readmeIsTheGeneratedOne() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let stored = try String(contentsOf: try Self.corpusFile("README.md"), encoding: .utf8)
        #expect(stored == Self.readme, "README.md drifted; generate it with: \(Self.updaterCommand)")
    }

    @Test func corpusHasExactlyThePinnedFiles() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: Self.corpus.path))
        let missing = Self.pinnedFiles.subtracting(names)
        #expect(missing.isEmpty, "missing \(missing.sorted()); generate them with: \(Self.updaterCommand)")
        #expect(names == Self.pinnedFiles)
        #expect(Self.pinnedFiles.count == 35)
    }

    // MARK: Files

    private static func writeHex(_ data: Data, to name: String) throws {
        try writeText(data.vaultFillHex + "\n", to: name)
    }

    private static func writeText(_ text: String, to name: String) throws {
        try Data(text.utf8).write(to: corpus.appendingPathComponent(name), options: .atomic)
    }

    static func corpusFile(_ name: String) throws -> URL {
        let url = corpus.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { throw CorpusError.missing(name) }
        return url
    }

    static func readText(_ name: String) throws -> String {
        try String(contentsOf: try corpusFile(name), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func readHex(_ name: String) throws -> Data {
        guard let data = Data(vaultFillHex: try readText(name)) else { throw CorpusError.malformed(name) }
        return data
    }

    /// The text keys of the CBOR map stored in `name`, in the encoder's order.
    static func canonicalKeys(_ name: String) throws -> [String] {
        try VaultFillTesting.keys(try readHex(name))
    }

    enum CorpusError: Error, CustomStringConvertible {
        case missing(String)
        case malformed(String)

        var description: String {
            switch self {
            case .missing(let name):
                return "fixtures/vault-fill/v1/\(name) is missing; generate the corpus from the "
                    + "hydrangea/ package root with: \(VaultFillFixtureTests.updaterCommand)"
            case .malformed(let name):
                return "fixtures/vault-fill/v1/\(name) is malformed"
            }
        }
    }
}

private extension Data {
    var vaultFillHex: String { map { String(format: "%02x", $0) }.joined() }

    init?(vaultFillHex text: String) {
        let digits = Array(text.utf8)
        guard digits.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(digits.count / 2)
        var index = 0
        while index < digits.count {
            guard let byte = UInt8(String(decoding: digits[index..<index + 2], as: UTF8.self), radix: 16)
            else { return nil }
            bytes.append(byte)
            index += 2
        }
        self = Data(bytes)
    }
}
