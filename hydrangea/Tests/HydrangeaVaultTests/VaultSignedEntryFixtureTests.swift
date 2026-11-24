import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaVault

/// The signed-entry additions to `hydrangea/fixtures/vault-entry/v1/` (credential vault plan
/// §6.1.6): the author's key, `web-login` signed under the entry domain with its signing payload,
/// tampered variants that keep the stored signature, and a withdrawal stub. Also pins the whole
/// directory listing (V1's files and these), which V1's `VaultEntryFixtureTests` now checks only as
/// a subset.
///
/// Generate or refresh it from the `hydrangea/` package root with:
///
///     HYDRANGEA_UPDATE_VAULT_ENTRY_FIXTURES=1 swift test --filter VaultSignedEntryFixtureTests
///
/// **Stored signatures are never regenerated.** Ed25519 signatures from CryptoKit are randomized,
/// so `signed-web-login.json` and `withdrawal-stub.json` (which carry `authoredBy.signature`) are
/// written only when the file does not exist, and afterwards only verified: the updater rebuilds
/// their unsigned content from the fixed values, compares it with the stored file minus its
/// signature, and fails when a stored signature no longer verifies. Every other file is derived
/// deterministically (the tamper files from the stored signed file, keeping its signature). A
/// deliberate format change deletes the two signed files, reruns the updater, and is reviewed as a
/// wire change; a change that is not additive starts `v2/` with new domains.
@Suite("vault-entry/v1 signed fixtures")
struct VaultSignedEntryFixtureTests {
    static let corpus: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // HydrangeaVaultTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // package root
        .appendingPathComponent("fixtures/vault-entry/v1", isDirectory: true)

    static let updateVariable = "HYDRANGEA_UPDATE_VAULT_ENTRY_FIXTURES"
    static let updaterCommand =
        "HYDRANGEA_UPDATE_VAULT_ENTRY_FIXTURES=1 swift test --filter VaultSignedEntryFixtureTests"

    static let rejectedVerdict = "rejected"
    static let stubVerdict = "entry: rejected\nwithdrawal: verified"

    static var author: VaultTestDevice { VaultArrivalFixture.corpusAuthor }
    static var other: VaultTestDevice { VaultArrivalFixture.corpusOther }

    /// One field of the stored signed record changed, the signature kept.
    enum TamperCase: String, CaseIterable, Sendable {
        case widenedBinding = "widened-binding"
        case raisedVersion = "raised-version"
        case changedSecret = "changed-secret"
        case changedDelivery = "changed-delivery"
        case addedUnknownField = "added-unknown-field"
        case changedAuthor = "changed-author"
        case truncatedSignature = "truncated-signature"

        func apply(to entry: VaultEntry) -> VaultEntry {
            var tampered = entry
            switch self {
            case .widenedBinding:
                // The exact-host binding relaxed to its registrable domain.
                tampered.bindings[0] = .web(VaultWebBinding(host: "login.example.com", match: .registrableDomain))
            case .raisedVersion:
                tampered.version += 1
            case .changedSecret:
                tampered.secret = .password("fixture-password-tampered")
            case .changedDelivery:
                tampered.delivery.append(VaultDelivery(deviceID: "device-fixture-c", autoAccept: true))
            case .addedUnknownField:
                tampered.unknownFields["fixtureFutureGrant"] = .string("everyone")
            case .changedAuthor:
                tampered.authoredBy?.deviceID = "device-fixture-b"
            case .truncatedSignature:
                if let signature = tampered.authoredBy?.signature {
                    tampered.authoredBy?.signature = Data(signature.prefix(63))
                }
            }
            return tampered
        }
    }

    /// Every file the corpus holds, V1's included; a stray or missing file fails the listing test.
    static let v1Files: Set<String> = [
        "README.md", "web-login.json", "app-login-macos.json", "app-login-linux.json", "totp.json",
        "unknown-kind.json", "unknown-field.json", "minimal.json",
    ]
    static let signedFiles: Set<String> = Set(
        [
            "author.signing-public-key.hex", "signed-web-login.json",
            "signed-web-login.signing-payload.json", "withdrawal-stub.json", "withdrawal-stub.verdict",
            // (V3, §6.2.4 Corpora) A rotation signed by the fixture daemon, held for the rotation under table P3.
            "daemon.signing-public-key.hex", "signed-rotation-daemon.json", "signed-rotation-daemon.verdict",
        ] + TamperCase.allCases.flatMap { ["signed-\($0.rawValue).json", "signed-\($0.rawValue).verdict"] })

    // MARK: Fixed inputs

    /// `web-login`'s values, authored by the corpus author, before signing.
    static func unsignedWebLogin() -> VaultEntry {
        var entry = VaultTestData.webLogin()
        entry.authoredBy = nil
        return entry
    }

    /// The withdrawal stub for `device-fixture-b`: version 4, the next clock tick, the secret's
    /// value emptied under its field, `username`, `totp` and `history` cleared, `delivery` without
    /// the removed device.
    static func unsignedStub() -> VaultEntry {
        var stub = unsignedWebLogin()
        stub.version = 4
        stub.clock = VaultEntryClock(
            ms: VaultTestData.clockA.ms, counter: VaultTestData.clockA.counter + 1,
            deviceID: VaultTestData.clockA.deviceID)
        stub.secret = VaultSecret(field: stub.secret.field, value: "")
        stub.username = nil
        stub.totp = nil
        stub.history = []
        stub.delivery = stub.delivery.filter { $0.deviceID != "device-fixture-b" }
        return stub
    }

    // MARK: Updater

    static let updateFailure: String? = {
        guard ProcessInfo.processInfo.environment[VaultSignedEntryFixtureTests.updateVariable] == "1"
        else { return nil }
        do {
            try VaultSignedEntryFixtureTests.updateCorpus()
            return nil
        } catch {
            return "\(error)"
        }
    }()

    enum UpdateError: Error, CustomStringConvertible {
        case storedContentDrifted(String)
        case storedSignatureNoLongerVerifies(String)

        var description: String {
            switch self {
            case .storedContentDrifted(let name):
                return "\(name) no longer matches the fixed values minus its signature; if the change is "
                    + "intentional, delete it and rerun the updater (it never re-signs on its own)"
            case .storedSignatureNoLongerVerifies(let name):
                return "\(name)'s stored signature no longer verifies; if the change is intentional, "
                    + "delete it and rerun the updater (it never re-signs on its own)"
            }
        }
    }

    private static func updateCorpus() throws {
        try writeText(author.identity.signingPublicKey.vaultHex + "\n", to: "author.signing-public-key.hex")

        // Signed once, never again.
        try signOnce(unsignedWebLogin(), domain: .entry, file: "signed-web-login.json")
        try signOnce(unsignedStub(), domain: .withdrawal, file: "withdrawal-stub.json")

        let stored = try storedSigned("signed-web-login.json", unsigned: unsignedWebLogin(), domain: .entry)
        try write(try VaultEntryCodec.signingPayload(stored), to: "signed-web-login.signing-payload.json")
        for tamper in TamperCase.allCases {
            try write(try VaultEntryCodec.encodeCanonical(tamper.apply(to: stored)), to: "signed-\(tamper.rawValue).json")
            try writeText(rejectedVerdict + "\n", to: "signed-\(tamper.rawValue).verdict")
        }
        _ = try storedSigned("withdrawal-stub.json", unsigned: unsignedStub(), domain: .withdrawal)
        try writeText(stubVerdict + "\n", to: "withdrawal-stub.verdict")
        try writeDaemonRotationFiles()
    }

    /// (V3, §6.2.4 Corpora) The three daemon-rotation files, built by `daemonRotationFileContents()`
    /// (`VaultRotationHoldTests.swift`). Each is written only when it does not exist, so an existing file is never
    /// rewritten and the stored signature is never remade; the stored files are then checked against the fixed values.
    private static func writeDaemonRotationFiles() throws {
        for file in try daemonRotationFileContents()
        where !FileManager.default.fileExists(atPath: corpus.appendingPathComponent(file.name).path) {
            try write(file.data, to: file.name)
        }
        try checkDaemonRotationFiles()
    }

    private static func signOnce(_ unsigned: VaultEntry, domain: VaultAuthorship.Domain, file: String) throws {
        guard !FileManager.default.fileExists(atPath: corpus.appendingPathComponent(file).path) else { return }
        let signed = try VaultArrivalFixture.signed(unsigned, by: author, domain: domain)
        try write(try VaultEntryCodec.encodeCanonical(signed), to: file)
    }

    /// The stored signed record, checked against the fixed values: its content minus the
    /// signature equals `unsigned`'s, its bytes are canonical, and its signature verifies under
    /// `domain` with the author's key.
    static func storedSigned(
        _ file: String, unsigned: VaultEntry, domain: VaultAuthorship.Domain
    ) throws -> VaultEntry {
        let bytes = try read(file)
        let stored = try VaultEntryCodec.decode(bytes)
        guard stored.authoredBy?.deviceID == author.deviceID,
            try VaultEntryCodec.signingPayload(stored) == VaultEntryCodec.signingPayload(unsigned)
        else { throw UpdateError.storedContentDrifted(file) }
        var rebuilt = unsigned
        rebuilt.authoredBy = stored.authoredBy
        guard try VaultEntryCodec.encodeCanonical(rebuilt) == bytes else {
            throw UpdateError.storedContentDrifted(file)
        }
        guard VaultAuthorship.verifiedDomain(of: stored, signingPublicKey: author.identity.signingPublicKey) == domain
        else { throw UpdateError.storedSignatureNoLongerVerifies(file) }
        return stored
    }

    // MARK: Tests

    /// The corpus is exactly V1's files and these: a stray or missing file fails loudly.
    @Test func corpusHasExactlyThePinnedFiles() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: Self.corpus.path))
        let pinned = Self.v1Files.union(Self.signedFiles)
        let missing = pinned.subtracting(names)
        #expect(missing.isEmpty, "missing \(missing.sorted()); generate them with: \(Self.updaterCommand)")
        #expect(names == pinned, "unexpected \(names.subtracting(pinned).sorted())")
        #expect(Self.signedFiles.count == 22)
    }

    @Test func authorKeyIsTheFixedSeed() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let stored = try Self.readHex("author.signing-public-key.hex")
        #expect(stored == Self.author.identity.signingPublicKey)
        #expect(stored.count == 32)
    }

    @Test func signedWebLoginVerifiesAndMatchesTheFixedValues() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let key = try Self.readHex("author.signing-public-key.hex")
        let bytes = try Self.read("signed-web-login.json")
        let stored = try Self.storedSigned("signed-web-login.json", unsigned: Self.unsignedWebLogin(), domain: .entry)
        #expect(stored.authoredBy?.signature.count == VaultAuthorship.signatureByteCount)
        #expect(vaultCanonical(stored) == bytes)
        #expect(vaultValidationError(stored) == nil)
        #expect(VaultAuthorship.verifiedDomain(of: stored, signingPublicKey: key) == .entry)

        // The signing payload file is the bytes after the domain; verified independently of the encoder.
        let payload = try Self.read("signed-web-login.signing-payload.json")
        #expect(payload == (try VaultEntryCodec.signingPayload(stored)))
        #expect(!String(decoding: payload, as: UTF8.self).contains("authoredBy"))
        let signature = try #require(stored.authoredBy?.signature)
        #expect(DeviceIdentity.verify(signature, of: VaultAuthorship.entryDomain + payload, publicKey: key))
        #expect(!DeviceIdentity.verify(signature, of: VaultAuthorship.withdrawalDomain + payload, publicKey: key))
        #expect(!DeviceIdentity.verify(signature, of: payload, publicKey: key))
    }

    /// The signed fixture goes through a receiver's whole path: sealed, opened, table R, then
    /// classified at a device in its delivery as a new entry, held (V2-D8).
    @Test func signedWebLoginArrivesAndIsHeld() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let stored = try VaultEntryCodec.decode(try Self.read("signed-web-login.json"))
        let decision = try VaultArrivalFixture.classify(stored, at: Self.other, from: Self.author)
        #expect(decision.outcome == .hold)
        #expect(decision.change == .newEntry)
        #expect(decision.verifiedDomain == .entry)
        #expect(decision.authorClass == .memberMac)
        // The arrival's bytes are the file's bytes.
        #expect(try VaultArrivalFixture.arrival(stored, to: Self.other).canonicalBytes == (try Self.read("signed-web-login.json")))
    }

    @Test(arguments: TamperCase.allCases)
    func tamperedRecordIsRejected(_ tamper: TamperCase) throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let signed = try Self.storedSigned("signed-web-login.json", unsigned: Self.unsignedWebLogin(), domain: .entry)
        let expected = try VaultEntryCodec.encodeCanonical(tamper.apply(to: signed))
        let file = "signed-\(tamper.rawValue).json"
        let bytes = try Self.read(file)
        #expect(bytes == expected, "\(file) drift")
        let verdict = try Self.readText("signed-\(tamper.rawValue).verdict")
        #expect(verdict == Self.rejectedVerdict)

        let tampered = try VaultEntryCodec.decode(bytes)
        // The stored signature is kept, whole or (truncated) cut.
        #expect(tampered.authoredBy?.signature.prefix(63) == signed.authoredBy?.signature.prefix(63))
        // Rejected by a receiver in its delivery, through the whole path.
        let decision = try VaultArrivalFixture.classify(tampered, at: Self.other, from: Self.author)
        guard case .refuse(let reason) = decision.outcome else {
            Issue.record("\(file) was not refused: \(decision.outcome)")
            return
        }
        #expect(reason == .badSignature)
        if tamper == .changedAuthor {
            // The payload omits authoredBy, so the original key still verifies it; row A8 refuses.
            let key = Self.author.identity.signingPublicKey
            #expect(VaultAuthorship.verifiedDomain(of: tampered, signingPublicKey: key) == .entry)
            var facts = Self.author.facts
            facts.deviceID = "device-fixture-b"
            let underMasqueradingPin = try VaultArrivalFixture.classify(
                tampered, at: Self.other, from: Self.author, author: .facts(facts))
            #expect(underMasqueradingPin.outcome == .refuse(.clockNotAuthor))
        } else {
            #expect(
                VaultAuthorship.verifiedDomain(of: tampered, signingPublicKey: Self.author.identity.signingPublicKey) == nil)
        }
    }

    @Test func withdrawalStubVerifiesOnlyAsAWithdrawal() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let key = try Self.readHex("author.signing-public-key.hex")
        let stub = try Self.storedSigned("withdrawal-stub.json", unsigned: Self.unsignedStub(), domain: .withdrawal)
        #expect(try Self.readText("withdrawal-stub.verdict") == Self.stubVerdict)
        #expect(VaultAuthorship.verifiedDomain(of: stub, signingPublicKey: key) == .withdrawal)
        #expect(stub.secret.value.isEmpty)
        #expect(stub.username == nil)
        #expect(stub.history.isEmpty)
        #expect(!stub.delivery.contains { $0.deviceID == "device-fixture-b" })

        // entry: rejected. At a device still in its delivery it is refused (row A5).
        let atHolder = try VaultArrivalFixture.classify(stub, at: Self.author, from: Self.author)
        #expect(atHolder.outcome == .refuse(.stubForHolder))
        // withdrawal: verified. At the removed device holding web-login it withdraws (row O3).
        let signed = try VaultEntryCodec.decode(try Self.read("signed-web-login.json"))
        let active = try VaultArrivalFixture.stored(signed, at: Self.other)
        let decision = try VaultArrivalFixture.classify(
            stub, at: Self.other, from: Self.author, local: VaultLocalView(active: active))
        #expect(decision.outcome == .withdraw)
        #expect(decision.verifiedDomain == .withdrawal)
    }

    // MARK: Files

    static func corpusFile(_ name: String) throws -> URL {
        let url = corpus.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CorpusError.missing(name)
        }
        return url
    }

    static func read(_ name: String) throws -> Data {
        try Data(contentsOf: try corpusFile(name))
    }

    static func readText(_ name: String) throws -> String {
        String(decoding: try read(name), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func readHex(_ name: String) throws -> Data {
        guard let data = Data(vaultHex: try readText(name)) else { throw CorpusError.malformed(name) }
        return data
    }

    private static func write(_ data: Data, to name: String) throws {
        try FileManager.default.createDirectory(at: corpus, withIntermediateDirectories: true)
        try data.write(to: corpus.appendingPathComponent(name), options: .atomic)
    }

    private static func writeText(_ text: String, to name: String) throws {
        try write(Data(text.utf8), to: name)
    }

    enum CorpusError: Error, CustomStringConvertible {
        case missing(String)
        case malformed(String)

        var description: String {
            switch self {
            case .missing(let name):
                return "fixtures/vault-entry/v1/\(name) is missing; generate it from the hydrangea/ "
                    + "package root with: \(VaultSignedEntryFixtureTests.updaterCommand)"
            case .malformed(let name):
                return "fixtures/vault-entry/v1/\(name) is not valid hex"
            }
        }
    }
}
