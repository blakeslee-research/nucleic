import Foundation
import Testing

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import HydrangeaProtocol

/// Byte-for-byte pins for the vault audit event and its chain (`hydrangea/fixtures/vault-audit/v1/`,
/// credential vault plan §6.1.6).
///
/// Generate or refresh it from the `hydrangea/` package root with:
///
///     HYDRANGEA_UPDATE_VAULT_AUDIT_FIXTURES=1 swift test --filter VaultAuditFixtureTests
///
/// The updater rewrites every file from the fixed values below **except** the `*.signature.hex`
/// files, which it writes only when they do not exist. CryptoKit's Ed25519 signatures are
/// randomized, so a stored signature is created once and afterwards only verified; the updater fails
/// when one no longer verifies. A deliberate format change deletes the signature files, reruns the
/// updater, and is reviewed as a wire change; a change that is not additive starts `v2/` with a new
/// signing domain.
@Suite struct VaultAuditFixtureTests {
    static let corpus: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // HydrangeaProtocolTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // package root
        .appendingPathComponent("fixtures/vault-audit/v1", isDirectory: true)

    static let updateVariable = "HYDRANGEA_UPDATE_VAULT_AUDIT_FIXTURES"
    static let updaterCommand =
        "HYDRANGEA_UPDATE_VAULT_AUDIT_FIXTURES=1 swift test --filter VaultAuditFixtureTests"

    // MARK: Fixed inputs

    /// The writing device. Fixed seeds, so its public key and device ID never move.
    static func writer() throws -> DeviceIdentity {
        DeviceIdentity(
            staticKey: try Curve25519.KeyAgreement.PrivateKey(
                rawRepresentation: Data((0..<32).map { UInt8($0) &+ 0x50 })),
            signingKey: try Curve25519.Signing.PrivateKey(
                rawRepresentation: Data((0..<32).map { UInt8($0) &+ 0x20 })))
    }

    static let chainID = Data((0..<16).map { UInt8($0) &+ 0xC0 })
    static let restartedChainID = Data((0..<16).map { UInt8($0) &+ 0xD0 })
    static let startMilliseconds: UInt64 = 1_793_664_000_000
    static let entryID = "0b5e3c2a-7d41-4f6e-9a10-000000000001"
    static let peerDeviceID = String(repeating: "b", count: 64)
    static let requesterDeviceID = String(repeating: "c", count: 64)
    static let executorHostDeviceID = String(repeating: "d", count: 64)
    static let thirdDeviceID = String(repeating: "e", count: 64)

    /// The three chained events before signing. Event 2's list is out of order and repeats an
    /// entry, so the corpus also pins normalisation.
    static func unsignedChain() throws -> [VaultAuditEvent] {
        let origin = try writer().hostID
        let first = VaultAuditEvent(
            origin: origin, chainID: chainID, seq: 1, prevHash: AuditChain.genesisPrevHash,
            atMilliseconds: startMilliseconds, kind: .chainStarted)
        let second = VaultAuditEvent(
            origin: origin, chainID: chainID, seq: 2, prevHash: try first.eventHash(),
            atMilliseconds: startMilliseconds + 1_000, kind: .held, entryID: entryID,
            entryVersion: 2,
            // Salted with the entry ID (review fixes 2026-11-13, item 10): event 2's bytes, and so events 2 and 3
            // and the fill event, changed with it, and their signatures were deleted and made again once.
            labelDigest: VaultAuditEvent.labelDigest(of: "Fixture web login", entryID: entryID),
            peerDeviceID: peerDeviceID, authorDeviceID: peerDeviceID,
            fields: ["grantMode", "bindings", "grantMode"])
        let third = VaultAuditEvent(
            origin: origin, chainID: chainID, seq: 3, prevHash: try second.eventHash(),
            atMilliseconds: startMilliseconds + 2_000, kind: .refused, entryID: entryID,
            entryVersion: 5, peerDeviceID: peerDeviceID, reason: "badSignature")
        return [first, second, third]
    }

    /// A case's verdict is what `AuditChainVerifier.ingest` returns for its wire form after the
    /// verifier has appended events 1 to 3 with the writer's key; a payload that does not decode
    /// is `rejected`.
    enum Case: String, CaseIterable, Sendable {
        case changedKind = "changed-kind"
        case changedPrevHash = "changed-prev-hash"
        case truncatedSignature = "truncated-signature"
        case oversizedFields = "oversized-fields"
        case skippedSeq = "skipped-seq"
        case forkedSeq = "forked-seq"
        case restartedChain = "restarted-chain"

        var verdict: AuditChainVerdict {
            switch self {
            case .changedKind, .changedPrevHash, .truncatedSignature, .oversizedFields: return .rejected
            case .skippedSeq: return .heldGap
            case .forkedSeq: return .fork
            case .restartedChain: return .restart
            }
        }

        /// Cases that are new, validly signed events, each with its own stored signature.
        var isSigned: Bool {
            switch self {
            case .skippedSeq, .forkedSeq, .restartedChain: return true
            default: return false
            }
        }

        /// The unsigned event of a signed case.
        func unsigned(chain: [VaultAuditEvent]) throws -> VaultAuditEvent? {
            let origin = chain[0].origin
            switch self {
            case .skippedSeq:
                return VaultAuditEvent(
                    origin: origin, chainID: VaultAuditFixtureTests.chainID, seq: 5,
                    prevHash: Data(repeating: 0xAA, count: 32),
                    atMilliseconds: VaultAuditFixtureTests.startMilliseconds + 4_000,
                    kind: .refused, entryID: VaultAuditFixtureTests.entryID, entryVersion: 6,
                    peerDeviceID: VaultAuditFixtureTests.peerDeviceID, reason: "divergent")
            case .forkedSeq:
                return VaultAuditEvent(
                    origin: origin, chainID: VaultAuditFixtureTests.chainID, seq: 2,
                    prevHash: try chain[0].eventHash(),
                    atMilliseconds: VaultAuditFixtureTests.startMilliseconds + 1_000,
                    kind: .refused, entryID: VaultAuditFixtureTests.entryID, entryVersion: 2,
                    peerDeviceID: VaultAuditFixtureTests.peerDeviceID, reason: "authorUnknown")
            case .restartedChain:
                return VaultAuditEvent(
                    origin: origin, chainID: VaultAuditFixtureTests.restartedChainID, seq: 1,
                    prevHash: AuditChain.genesisPrevHash,
                    atMilliseconds: VaultAuditFixtureTests.startMilliseconds + 3_000,
                    kind: .chainStarted)
            default:
                return nil
            }
        }

        /// The tampered event of an unsigned case, derived from the stored signed chain and keeping
        /// its signature.
        func tampered(chain stored: [VaultAuditEvent]) -> VaultAuditEvent? {
            switch self {
            case .changedKind:
                var event = stored[1]
                event.kind = .accepted
                return event
            case .changedPrevHash:
                var event = stored[1]
                event.prevHash = Data(repeating: 0x01, count: 32)
                return event
            case .truncatedSignature:
                var event = stored[2]
                event.signature = Data(event.signature.prefix(63))
                return event
            case .oversizedFields:
                var event = stored[2]
                event.fields = (0..<17).map { "field\(String(format: "%02d", $0))" }
                return event
            default:
                return nil
            }
        }
    }

    /// The fill event, before signing: seq 4 of the chain.
    static func unsignedFillEvent(chain: [VaultAuditEvent]) throws -> VaultAuditEvent {
        VaultAuditEvent(
            origin: chain[0].origin, chainID: chainID, seq: 4, prevHash: try chain[2].eventHash(),
            atMilliseconds: startMilliseconds + 3_000, kind: VaultAuditKind(rawValue: "fillRequested"),
            entryID: entryID, entryVersion: 5, requesterDeviceID: requesterDeviceID,
            executorHostDeviceID: executorHostDeviceID, sessionID: "session-fixture-1")
    }

    /// `admitsGuest` for the fill event's requester, its executor host and a third device.
    static let guestVerdicts: [String: Bool] = [
        requesterDeviceID: true, executorHostDeviceID: true, thirdDeviceID: false,
    ]

    /// Every file the corpus holds.
    static let pinnedFiles: Set<String> = {
        var names: Set<String> = ["README.md", "writer.signing-public-key.hex"]
        for index in 1...3 {
            for suffix in ["canonical.cbor.hex", "signature.hex", "hash.hex", "cbor.hex"] {
                names.insert("event-\(index).\(suffix)")
            }
        }
        for item in Case.allCases {
            names.insert("\(item.rawValue).cbor.hex")
            names.insert("\(item.rawValue).verdict")
            if item.isSigned { names.insert("\(item.rawValue).signature.hex") }
        }
        names.formUnion([
            "fill-event.cbor.hex", "fill-event.signature.hex", "fill-event.guest-verdicts.json",
        ])
        // V3 (credential vault plan §6.2.4): five fill-broker events on a chain of their own (`VaultAuditFillEventTests`).
        names.formUnion([
            "fill-filled.cbor.hex", "fill-filled.signature.hex",
            "fill-refused.cbor.hex", "fill-refused.signature.hex",
            "fill-approval-requested.cbor.hex", "fill-approval-requested.signature.hex",
            "breaker-tripped.cbor.hex", "breaker-tripped.signature.hex",
            "held-rotation.cbor.hex", "held-rotation.signature.hex",
            "fill-filled.site-digest.txt", "fill-filled.v2-verdict.txt",
        ])
        return names
    }()

    // MARK: Stored values

    /// `unsigned` carrying the signature stored in `name`.
    static func withStoredSignature(_ unsigned: VaultAuditEvent, _ name: String) throws -> VaultAuditEvent {
        var event = unsigned
        event.signature = try readHex(name)
        return event
    }

    static func storedChain() throws -> [VaultAuditEvent] {
        try unsignedChain().enumerated().map { index, event in
            try withStoredSignature(event, "event-\(index + 1).signature.hex")
        }
    }

    /// The wire form of a case, as the corpus derives it.
    static func expectedPayload(_ item: Case) throws -> Data {
        let stored = try storedChain()
        let event: VaultAuditEvent
        if let tampered = item.tampered(chain: stored) {
            event = tampered
        } else if let unsigned = try item.unsigned(chain: stored) {
            event = try withStoredSignature(unsigned, "\(item.rawValue).signature.hex")
        } else {
            throw CorpusError.malformed(item.rawValue)
        }
        return try CBOREncoder().encode(event)
    }

    /// The verdict a case's payload reaches after events 1 to 3.
    static func verdict(of payload: Data, writerKey: Data) throws -> AuditChainVerdict {
        guard let event = VaultAuditEvent.decode(payload: payload) else { return .rejected }
        var verifier = AuditChainVerifier<VaultAuditEvent>()
        for index in 1...3 {
            guard let chained = VaultAuditEvent.decode(payload: try readHex("event-\(index).cbor.hex")),
                  verifier.ingest(chained, signingPublicKey: writerKey) == .appended
            else { throw CorpusError.malformed("event-\(index).cbor.hex") }
        }
        return verifier.ingest(event, signingPublicKey: writerKey)
    }

    // MARK: Updater

    static let updateFailure: String? = {
        guard ProcessInfo.processInfo.environment[VaultAuditFixtureTests.updateVariable] == "1"
        else { return nil }
        do {
            try VaultAuditFixtureTests.updateCorpus()
            return nil
        } catch {
            return "\(error)"
        }
    }()

    /// Writes `name` with a fresh signature of `unsigned` only when it does not exist, then checks
    /// that the stored one verifies.
    private static func ensureSignature(
        _ unsigned: VaultAuditEvent, _ name: String, _ identity: DeviceIdentity
    ) throws -> VaultAuditEvent {
        if !FileManager.default.fileExists(atPath: corpus.appendingPathComponent(name).path) {
            try writeHex(try unsigned.signed(with: identity.sign).signature, to: name)
        }
        let stored = try withStoredSignature(unsigned, name)
        guard stored.verify(signingPublicKey: identity.signingPublicKey) else {
            throw UpdateError.storedSignatureNoLongerVerifies(name)
        }
        return stored
    }

    private static func updateCorpus() throws {
        try FileManager.default.createDirectory(at: corpus, withIntermediateDirectories: true)
        let identity = try writer()
        try writeHex(identity.signingPublicKey, to: "writer.signing-public-key.hex")

        var stored: [VaultAuditEvent] = []
        for (index, unsigned) in try unsignedChain().enumerated() {
            let name = "event-\(index + 1)"
            try writeHex(try unsigned.canonicalBytes(), to: "\(name).canonical.cbor.hex")
            try writeHex(try unsigned.eventHash(), to: "\(name).hash.hex")
            let event = try ensureSignature(unsigned, "\(name).signature.hex", identity)
            try writeHex(try CBOREncoder().encode(event), to: "\(name).cbor.hex")
            stored.append(event)
        }

        for item in Case.allCases {
            if let unsigned = try item.unsigned(chain: stored) {
                _ = try ensureSignature(unsigned, "\(item.rawValue).signature.hex", identity)
            }
            try writeHex(try expectedPayload(item), to: "\(item.rawValue).cbor.hex")
            try writeText(item.verdict.rawValue + "\n", to: "\(item.rawValue).verdict")
        }

        let fill = try ensureSignature(
            try unsignedFillEvent(chain: stored), "fill-event.signature.hex", identity)
        try writeHex(try CBOREncoder().encode(fill), to: "fill-event.cbor.hex")
        try ProtocolJSON.encode(guestVerdicts).write(
            to: corpus.appendingPathComponent("fill-event.guest-verdicts.json"), options: .atomic)
    }

    enum UpdateError: Error, CustomStringConvertible {
        case storedSignatureNoLongerVerifies(String)

        var description: String {
            switch self {
            case .storedSignatureNoLongerVerifies(let name):
                return "\(name) no longer verifies against the canonical bytes; if the change is "
                    + "intentional, delete it and rerun the updater (it never re-signs on its own)"
            }
        }
    }

    // MARK: Tests

    @Test func writerKeyIsPinned() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let identity = try Self.writer()
        #expect(try Self.readHex("writer.signing-public-key.hex") == identity.signingPublicKey)
    }

    @Test func chainEventsMatchCorpus() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let key = try Self.readHex("writer.signing-public-key.hex")
        let stored = try Self.storedChain()
        for (index, event) in stored.enumerated() {
            let name = "event-\(index + 1)"
            let canonical = try event.canonicalBytes()
            #expect(canonical == (try Self.readHex("\(name).canonical.cbor.hex")), "\(name) canonical drift")
            #expect(try event.eventHash() == Self.readHex("\(name).hash.hex"), "\(name) hash drift")
            #expect(Data(SHA256.hash(data: canonical)) == (try Self.readHex("\(name).hash.hex")))
            #expect(event.signature.count == 64)
            #expect(event.verify(signingPublicKey: key), "\(name) signature does not verify")
            // Independent of the type: the stored canonical bytes behind the domain verify.
            #expect(DeviceIdentity.verify(
                event.signature, of: VaultAuditEvent.signingDomain + canonical, publicKey: key))

            let wire = try Self.readHex("\(name).cbor.hex")
            #expect(event.encodedCastPayload() == wire, "\(name) wire drift")
            #expect(VaultAuditEvent.decode(payload: wire) == event)
        }
        #expect(try stored[1].prevHash == Self.readHex("event-1.hash.hex"))
        #expect(try stored[2].prevHash == Self.readHex("event-2.hash.hex"))
        #expect(stored[0].prevHash == AuditChain.genesisPrevHash)
        #expect(stored[1].fields == ["grantMode", "bindings", "grantMode"])
        // The label digest is salted with the entry ID (item 10), never the bare SHA-256 of the label.
        #expect(stored[1].labelDigest == VaultAuditEvent.labelDigest(of: "Fixture web login", entryID: Self.entryID))
        #expect(stored[1].labelDigest != Data(SHA256.hash(data: Data("Fixture web login".utf8))))
    }

    @Test func canonicalLayoutIsPinned() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let canonical = try Self.readHex("event-2.canonical.cbor.hex")
        guard case .map(let pairs) = try CBORValue.parse(Array(canonical)) else {
            Issue.record("event-2 canonical bytes are not a map")
            return
        }
        // Keys in the encoder's bytewise order of their encoded form: shorter keys first.
        #expect(VaultAuditTesting.textKeys(pairs) == [
            "seq", "kind", "fields", "origin", "chainID", "entryID", "prevHash", "labelDigest",
            "entryVersion", "peerDeviceID", "atMilliseconds", "authorDeviceID",
        ])
        let fields = pairs.first(where: { $0.0 == CBORValue.text("fields") })?.1
        #expect(fields == CBORValue.array([.text("bindings"), .text("grantMode")]))
        #expect(VaultAuditEvent.signingDomain == Data("hydrangea-vault-audit-v1\u{0}".utf8))
    }

    @Test func storedChainVerifiesFromItsWireForm() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let key = try Self.readHex("writer.signing-public-key.hex")
        var verifier = AuditChainVerifier<VaultAuditEvent>()
        for index in 1...3 {
            let event = try #require(
                VaultAuditEvent.decode(payload: try Self.readHex("event-\(index).cbor.hex")))
            #expect(verifier.ingest(event, signingPublicKey: key) == .appended)
        }
        #expect(verifier.through(origin: try Self.writer().hostID) == 3)
        let first = try #require(VaultAuditEvent.decode(payload: try Self.readHex("event-1.cbor.hex")))
        #expect(!first.verify(signingPublicKey: DeviceIdentity().signingPublicKey))
    }

    @Test(arguments: Case.allCases)
    func caseReachesItsVerdict(_ item: Case) throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let key = try Self.readHex("writer.signing-public-key.hex")
        let stored = try Self.readHex("\(item.rawValue).cbor.hex")
        #expect(stored == (try Self.expectedPayload(item)), "\(item.rawValue).cbor.hex drift")
        let verdictText = try Self.readText("\(item.rawValue).verdict")
        #expect(verdictText == item.verdict.rawValue)
        #expect(try Self.verdict(of: stored, writerKey: key) == item.verdict)
        if item.isSigned {
            let event = try #require(VaultAuditEvent.decode(payload: stored))
            #expect(event.verify(signingPublicKey: key), "\(item.rawValue) is not validly signed")
        }
    }

    @Test func fillEventGuestVerdictsMatch() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let key = try Self.readHex("writer.signing-public-key.hex")
        let fill = try Self.withStoredSignature(
            try Self.unsignedFillEvent(chain: try Self.storedChain()), "fill-event.signature.hex")
        #expect(fill.verify(signingPublicKey: key))
        let payload = try Self.readHex("fill-event.cbor.hex")
        #expect(fill.encodedCastPayload() == payload, "fill-event.cbor.hex drift")

        let json = try Data(contentsOf: try Self.corpusFile("fill-event.guest-verdicts.json"))
        #expect(try ProtocolJSON.encode(Self.guestVerdicts) == json, "guest verdicts drift")
        let verdicts = try ProtocolJSON.decode([String: Bool].self, from: json)
        #expect(verdicts.count == 3)
        for (device, admitted) in verdicts {
            #expect(
                VaultAuditEvent.admitsGuest(payload: payload, guestDeviceID: device) == admitted,
                "admitsGuest(\(device)) is not \(admitted)")
        }
    }

    @Test func corpusHasExactlyThePinnedFiles() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: Self.corpus.path))
        let missing = Self.pinnedFiles.subtracting(names)
        #expect(missing.isEmpty, "missing \(missing.sorted()); generate them with: \(Self.updaterCommand)")
        #expect(names == Self.pinnedFiles)
        #expect(Self.pinnedFiles.count == 46)
    }

    // MARK: Files

    private static func writeHex(_ data: Data, to name: String) throws {
        try writeText(data.vaultAuditHex + "\n", to: name)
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
        try String(contentsOf: try corpusFile(name), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func readHex(_ name: String) throws -> Data {
        guard let data = Data(vaultAuditHex: try readText(name)) else { throw CorpusError.malformed(name) }
        return data
    }

    enum CorpusError: Error, CustomStringConvertible {
        case missing(String)
        case malformed(String)

        var description: String {
            switch self {
            case .missing(let name):
                return "fixtures/vault-audit/v1/\(name) is missing; generate the corpus from the "
                    + "hydrangea/ package root with: \(VaultAuditFixtureTests.updaterCommand)"
            case .malformed(let name):
                return "fixtures/vault-audit/v1/\(name) is malformed"
            }
        }
    }
}

private extension Data {
    var vaultAuditHex: String { map { String(format: "%02x", $0) }.joined() }

    init?(vaultAuditHex text: String) {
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
