import Foundation
import Testing

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import HydrangeaProtocol

/// Credential vault V3, part P1 (vault plan §6.2.4, §6.2.6): the audit events of the fill broker.
///
/// V3-Q3 (owner decision v): a fill's audit event names the executor in clear and the site as a digest salted with the
/// entry ID, and both ride **inside the event's existing `fields` list** as tagged values (`VaultFillAuditFields`), never
/// as new stored fields of `VaultAuditEvent`. A V2 build decodes an event by the fields it knows and recomputes the
/// signature over those alone, so a new top-level field would make it reject the event and hold every later one of that
/// chain as a gap. These tests hand the V3 events to the V2 verifier's rules (`AuditChainVerifier`, `VaultAuditEvent`'s
/// own decode and verify, none of which V3 changes), pin five of them in `fixtures/vault-audit/v1` (additions only, on a
/// chain of their own), and show that the alternative fails.
///
/// Generate the new corpus files, once, from the `hydrangea/` package root with:
///
///     HYDRANGEA_UPDATE_VAULT_AUDIT_FIXTURES=1 swift test --filter VaultAuditFillEventTests
///
/// The updater writes only the twelve files listed in `fileNames`, signs each event with the corpus's fixed writer key
/// only when its `.signature.hex` does not exist (CryptoKit's Ed25519 signatures are randomized), and afterwards only
/// verifies. It touches none of the 34 files V2 wrote.
@Suite struct VaultAuditFillEventTests {
    // MARK: Fixed inputs

    static let entryID = VaultFillTesting.entryID
    static let entryIDText = VaultFillTesting.entryIDText
    static let executorID = VaultFillTesting.executorID
    static let topOrigin = "https://login.example.com"
    static let sessionID = "session-fixture-1"
    /// A chain of its own: the existing chain (`VaultAuditFixtureTests.chainID`) and its files are untouched.
    static let chainID = Data((0..<16).map { UInt8($0) &+ 0xE0 })
    static let startMilliseconds: UInt64 = VaultAuditFixtureTests.startMilliseconds + 10_000
    static let requesterDeviceID = VaultAuditFixtureTests.requesterDeviceID
    static let executorHostDeviceID = VaultAuditFixtureTests.executorHostDeviceID
    static let thirdDeviceID = VaultAuditFixtureTests.thirdDeviceID

    /// The five events, in chain order (seq 1 to 5).
    enum Fixture: String, CaseIterable, Sendable {
        case fillFilled = "fill-filled"
        case fillRefused = "fill-refused"
        case fillApprovalRequested = "fill-approval-requested"
        case breakerTripped = "breaker-tripped"
        case heldRotation = "held-rotation"

        var seq: UInt64 { UInt64(Self.allCases.firstIndex(of: self)!) + 1 }

    }

    /// The five events before signing, each linked to the one before by `eventHash()`.
    static func unsignedChain() throws -> [(Fixture, VaultAuditEvent)] {
        let origin = try VaultAuditFixtureTests.writer().hostID
        let executor = VaultFillAuditFields.executor(executorID)
        var previous = AuditChain.genesisPrevHash
        var chain: [(Fixture, VaultAuditEvent)] = []
        for fixture in Fixture.allCases {
            let at = startMilliseconds + (fixture.seq - 1) * 1_000
            func event(
                _ kind: VaultAuditKind, version: UInt64 = 5, reason: String? = nil, fields: [String]? = nil,
                peers: Bool = true
            ) -> VaultAuditEvent {
                VaultAuditEvent(
                    origin: origin, chainID: chainID, seq: fixture.seq, prevHash: previous, atMilliseconds: at,
                    kind: kind, entryID: entryIDText, entryVersion: version, reason: reason, fields: fields,
                    requesterDeviceID: peers ? requesterDeviceID : nil,
                    executorHostDeviceID: peers ? executorHostDeviceID : nil, sessionID: sessionID)
            }
            let built: VaultAuditEvent
            switch fixture {
            case .fillFilled:
                // Out of order on purpose, so the corpus also pins the normalisation of `fields`.
                built = event(
                    .filled,
                    fields: [
                        siteField(), VaultFillAuditFields.filled(.password), executor,
                        VaultFillAuditFields.filled(.username),
                    ])
            case .fillRefused:
                built = event(.fillRefused, reason: "originMismatch", fields: [executor])
            case .fillApprovalRequested:
                built = event(.fillApprovalRequested, fields: [executor])
            case .breakerTripped:
                built = event(.breakerTripped, reason: "3", fields: [VaultFillAuditFields.breakerKey("session")])
            case .heldRotation:
                // V2's own event with V3's reason: a daemon's widening that also rotates, held (table P3).
                built = VaultAuditEvent(
                    origin: origin, chainID: chainID, seq: fixture.seq, prevHash: previous, atMilliseconds: at,
                    kind: .held, entryID: entryIDText, entryVersion: 6,
                    labelDigest: VaultAuditEvent.labelDigest(of: "Fixture web login", entryID: entryIDText),
                    peerDeviceID: VaultAuditFixtureTests.peerDeviceID,
                    authorDeviceID: VaultAuditFixtureTests.peerDeviceID, reason: "rotation", fields: ["bindings"])
            }
            previous = try built.eventHash()
            chain.append((fixture, built))
        }
        return chain
    }

    static func siteField() -> String {
        VaultFillAuditFields.site(origin: topOrigin, entryID: entryID)
    }

    /// The site digest as the plan spells it, computed here without `VaultFillAuditFields`.
    static func independentSiteDigest(origin: String, entryID: String) -> String {
        var bytes = Data("hydrangea-vault-site-v1".utf8)
        bytes.append(0)
        bytes.append(Data(entryID.lowercased().utf8))
        bytes.append(0)
        bytes.append(Data(origin.utf8))
        return Data(SHA256.hash(data: bytes)).map { String(format: "%02x", $0) }.joined()
    }

    /// Every file this suite owns in `fixtures/vault-audit/v1`.
    static let fileNames: [String] =
        Fixture.allCases.flatMap { ["\($0.rawValue).cbor.hex", "\($0.rawValue).signature.hex"] }
        + ["fill-filled.site-digest.txt", "fill-filled.v2-verdict.txt"]

    /// What `fill-filled.site-digest.txt` says: the rule and its inputs, so the digest can be recomputed by hand.
    static func siteDigestText() -> String {
        let digest = independentSiteDigest(origin: topOrigin, entryID: entryIDText)
        return """
            domain: hydrangea-vault-site-v1
            entryID: \(entryIDText)
            origin: \(topOrigin)
            rule: SHA-256(domain || 0x00 || entryID lowercase || 0x00 || origin), lowercase hex
            digest: \(digest)
            field: site:\(digest)

            """
    }

    // MARK: Stored values

    static func storedChain() throws -> [(Fixture, VaultAuditEvent)] {
        try unsignedChain().map { fixture, event in
            var stored = event
            stored.signature = try VaultAuditFixtureTests.readHex("\(fixture.rawValue).signature.hex")
            return (fixture, stored)
        }
    }

    static func storedWire(_ fixture: Fixture) throws -> Data {
        try VaultAuditFixtureTests.readHex("\(fixture.rawValue).cbor.hex")
    }

    // MARK: Updater

    static let updateFailure: String? = {
        guard ProcessInfo.processInfo.environment[VaultAuditFixtureTests.updateVariable] == "1" else { return nil }
        do {
            try VaultAuditFillEventTests.updateCorpus()
            return nil
        } catch {
            return "\(error)"
        }
    }()

    private static func updateCorpus() throws {
        let directory = VaultAuditFixtureTests.corpus
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let identity = try VaultAuditFixtureTests.writer()
        // The writer key file belongs to V2's corpus and must already be the key signing here.
        guard try VaultAuditFixtureTests.readHex("writer.signing-public-key.hex") == identity.signingPublicKey else {
            throw UpdateError.writerKeyMissing
        }
        for (fixture, unsigned) in try unsignedChain() {
            let signatureName = "\(fixture.rawValue).signature.hex"
            if !FileManager.default.fileExists(atPath: directory.appendingPathComponent(signatureName).path) {
                try write(try unsigned.signed(with: identity.sign).signature.vaultAuditFillHex + "\n", to: signatureName)
            }
            var stored = unsigned
            stored.signature = try VaultAuditFixtureTests.readHex(signatureName)
            guard stored.verify(signingPublicKey: identity.signingPublicKey) else {
                throw UpdateError.storedSignatureNoLongerVerifies(signatureName)
            }
            guard let wire = stored.encodedCastPayload() else {
                throw UpdateError.storedSignatureNoLongerVerifies("\(fixture.rawValue).cbor.hex")
            }
            try write(wire.vaultAuditFillHex + "\n", to: "\(fixture.rawValue).cbor.hex")
        }
        try write(siteDigestText(), to: "fill-filled.site-digest.txt")
        // What V2's verifier says of the first event, checked below by `v2VerifierAcceptsEveryEvent`.
        try write("appended\n", to: "fill-filled.v2-verdict.txt")
    }

    private static func write(_ text: String, to name: String) throws {
        try Data(text.utf8).write(to: VaultAuditFixtureTests.corpus.appendingPathComponent(name), options: .atomic)
    }

    enum UpdateError: Error, CustomStringConvertible {
        case writerKeyMissing
        case storedSignatureNoLongerVerifies(String)

        var description: String {
            switch self {
            case .writerKeyMissing:
                return "writer.signing-public-key.hex is missing or differs from the corpus writer key; "
                    + "generate the V2 corpus first (VaultAuditFixtureTests)"
            case .storedSignatureNoLongerVerifies(let name):
                return "\(name) no longer verifies against the canonical bytes; if the change is intentional, "
                    + "delete it and rerun the updater (it never re-signs on its own)"
            }
        }
    }

    // MARK: The corpus

    @Test func fixtureEventsMatchTheCorpus() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let key = try VaultAuditFixtureTests.readHex("writer.signing-public-key.hex")
        let chain = try Self.storedChain()
        #expect(chain.count == 5)
        for (fixture, event) in chain {
            let name = fixture.rawValue
            #expect(event.signature.count == 64)
            #expect(event.verify(signingPublicKey: key), "\(name) signature does not verify")
            let canonical = try event.canonicalBytes()
            #expect(canonical.count <= VaultAuditEvent.maximumCanonicalBytes)
            // Independent of the type: the canonical bytes behind the domain verify.
            #expect(DeviceIdentity.verify(
                event.signature, of: VaultAuditEvent.signingDomain + canonical, publicKey: key))
            let wire = try Self.storedWire(fixture)
            #expect(event.encodedCastPayload() == wire, "\(name) wire drift")
            #expect(VaultAuditEvent.decode(payload: wire) == event, "\(name) does not decode to itself")
            #expect(wire.count <= VaultAuditEvent.maximumPayloadBytes)
        }
        // A chain of its own: a fresh chain ID, seq 1 to 5, linked by hash from the genesis value.
        #expect(Set(chain.map { $0.1.chainID }) == [Self.chainID])
        #expect(Self.chainID != VaultAuditFixtureTests.chainID)
        #expect(chain.map { $0.1.seq } == [1, 2, 3, 4, 5])
        #expect(chain[0].1.prevHash == AuditChain.genesisPrevHash)
        for index in 1..<chain.count {
            #expect(chain[index].1.prevHash == (try chain[index - 1].1.eventHash()), "link \(index) broken")
        }
        #expect(chain.map { $0.1.kind.rawValue } == [
            "filled", "fillRefused", "fillApprovalRequested", "breakerTripped", "held",
        ])
        #expect(Set(Self.fileNames).count == 12)
    }

    @Test func v2VerifierAcceptsEveryEventUnchanged() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let key = try VaultAuditFixtureTests.readHex("writer.signing-public-key.hex")
        var verifier = AuditChainVerifier<VaultAuditEvent>()
        for fixture in Fixture.allCases {
            let event = try #require(
                VaultAuditEvent.decode(payload: try Self.storedWire(fixture)), "\(fixture.rawValue) does not decode")
            #expect(verifier.ingest(event, signingPublicKey: key) == .appended, "\(fixture.rawValue) was not appended")
        }
        #expect(verifier.through(origin: try VaultAuditFixtureTests.writer().hostID) == 5)

        // The verdict file: the first event, shown to a fresh verifier, is appended.
        #expect(try VaultAuditFixtureTests.readText("fill-filled.v2-verdict.txt") == "appended")
        var fresh = AuditChainVerifier<VaultAuditEvent>()
        let first = try #require(VaultAuditEvent.decode(payload: try Self.storedWire(.fillFilled)))
        #expect(fresh.ingest(first, signingPublicKey: key) == .appended)
        // No event of this chain is a gap, a fork or a restart; a replay is a duplicate.
        #expect(fresh.ingest(first, signingPublicKey: key) == .duplicate)
    }

    @Test func theSiteIsADigestSaltedWithTheEntryAndNeverAnOrigin() throws {
        #expect(Self.updateFailure == nil, "\(Self.updateFailure ?? "")")
        let wire = try Self.storedWire(.fillFilled)
        let filled = try #require(VaultAuditEvent.decode(payload: wire))
        let parsed = VaultFillAuditFields.parse(filled.fields)
        #expect(parsed.executorID == Self.executorID)
        #expect(parsed.siteDigest == Self.independentSiteDigest(origin: Self.topOrigin, entryID: Self.entryIDText))
        #expect(Set(parsed.filled) == [.username, .password])
        #expect(parsed.filled.count == 2)
        // The origin is nowhere in the event, in clear or as the unsalted digest.
        for form in [
            Data(Self.topOrigin.utf8), Data("login.example.com".utf8),
            Data(SHA256.hash(data: Data(Self.topOrigin.utf8))),
            Data(SHA256.hash(data: Data(Self.topOrigin.utf8))).map { String(format: "%02x", $0) }.joined().data(using: .utf8)!,
        ] {
            #expect(wire.range(of: form) == nil, "the origin or its unsalted digest is in the event")
            #expect(try filled.canonicalBytes().range(of: form) == nil)
        }
        // The text file pins the rule with its inputs.
        let text = try String(contentsOf: try VaultAuditFixtureTests.corpusFile("fill-filled.site-digest.txt"), encoding: .utf8)
        #expect(text == Self.siteDigestText(), "fill-filled.site-digest.txt drifted")
        #expect(text.contains("domain: hydrangea-vault-site-v1"))
        #expect(text.contains("field: " + Self.siteField()))
    }

    // MARK: V2's rules against a new top-level field

    /// The wire form of `event` with `extra` as a top-level key *inside the signed bytes*: what a writer that added a new
    /// stored field would produce. Signed over the canonical map with the key; V2's reader does not know the key.
    private static func payloadWithAnExtraTopLevelField(
        _ event: VaultAuditEvent, signedBy identity: DeviceIdentity, key: String = "executorID",
        value: String = VaultFillTesting.executorID
    ) throws -> (payload: Data, canonical: Data) {
        guard case .map(var pairs) = try CBORValue.parse(Array(try event.canonicalBytes())) else {
            throw VaultFillTesting.CraftError.notAMap
        }
        pairs.append((.text(key), .text(value)))
        let canonical = Data(CBORValue.map(pairs).serialized())
        let signature = try identity.sign(VaultAuditEvent.signingDomain + canonical)
        pairs.append((.text("signature"), .bytes(Array(signature))))
        return (Data(CBORValue.map(pairs).serialized()), canonical)
    }

    @Test func aNewTopLevelFieldFailsV2AndTheSameValueInFieldsDoesNot() throws {
        let identity = DeviceIdentity()
        let origin = identity.hostID
        let executor = VaultFillAuditFields.executor(Self.executorID)
        func plain(_ seq: UInt64, previous: Data, fields: [String]?) -> VaultAuditEvent {
            VaultAuditEvent(
                origin: origin, chainID: Self.chainID, seq: seq, prevHash: previous,
                atMilliseconds: Self.startMilliseconds + seq, kind: .filled, entryID: Self.entryIDText,
                entryVersion: 5, fields: fields, requesterDeviceID: Self.requesterDeviceID,
                executorHostDeviceID: Self.executorHostDeviceID, sessionID: Self.sessionID)
        }

        // Control: the executor in `fields` is accepted.
        var control = AuditChainVerifier<VaultAuditEvent>()
        let inFields = try plain(1, previous: AuditChain.genesisPrevHash, fields: [executor]).signed(with: identity.sign)
        #expect(control.ingest(inFields, signingPublicKey: identity.signingPublicKey) == .appended)

        // The cost V3-Q3 avoids: the executor as a new top-level key. V2 decodes it (the extra key is ignored), recomputes
        // the canonical bytes from the keys it knows, and the signature over the bytes with the key no longer verifies.
        let first = try plain(1, previous: AuditChain.genesisPrevHash, fields: nil).signed(with: identity.sign)
        let second = plain(2, previous: try first.eventHash(), fields: nil)
        let crafted = try Self.payloadWithAnExtraTopLevelField(second, signedBy: identity)
        let decoded = try #require(VaultAuditEvent.decode(payload: crafted.payload), "V2 cannot even decode the event")
        #expect(!decoded.verify(signingPublicKey: identity.signingPublicKey))
        #expect(try decoded.canonicalBytes() != crafted.canonical)
        var verifier = AuditChainVerifier<VaultAuditEvent>()
        #expect(verifier.ingest(first, signingPublicKey: identity.signingPublicKey) == .appended)
        #expect(verifier.ingest(decoded, signingPublicKey: identity.signingPublicKey) == .rejected)

        // And every later event of that chain is then held as a gap: the writer links the third event to the hash of the
        // bytes it signed (with the extra key), a hash V2 never computes, and V2 never appended the second.
        let thirdLinkedToTheExtraKey = try plain(
            3, previous: Data(SHA256.hash(data: crafted.canonical)), fields: nil
        ).signed(with: identity.sign)
        #expect(verifier.ingest(thirdLinkedToTheExtraKey, signingPublicKey: identity.signingPublicKey) == .heldGap)
        #expect(verifier.through(origin: origin) == 1)

        // The same event with the value in `fields` instead is accepted in the same position.
        var withFields = AuditChainVerifier<VaultAuditEvent>()
        #expect(withFields.ingest(first, signingPublicKey: identity.signingPublicKey) == .appended)
        let second2 = try plain(2, previous: try first.eventHash(), fields: [executor]).signed(with: identity.sign)
        #expect(withFields.ingest(second2, signingPublicKey: identity.signingPublicKey) == .appended)
        let third2 = try plain(3, previous: try second2.eventHash(), fields: [executor]).signed(with: identity.sign)
        #expect(withFields.ingest(third2, signingPublicKey: identity.signingPublicKey) == .appended)
        #expect(withFields.through(origin: origin) == 3)
    }

    @Test func anExtraKeyOutsideTheSignedBytesIsIgnoredNotTrusted() throws {
        // The converse: a key a forger adds to a validly signed payload is not signed, so V2 ignores it and no reader
        // acts on it. Nothing in V3 reads a top-level key V2 does not know.
        let identity = DeviceIdentity()
        let event = try VaultAuditEvent(
            origin: identity.hostID, chainID: Self.chainID, seq: 1, prevHash: AuditChain.genesisPrevHash,
            atMilliseconds: Self.startMilliseconds, kind: .filled, entryID: Self.entryIDText, entryVersion: 5,
            fields: [VaultFillAuditFields.executor(Self.executorID)]
        ).signed(with: identity.sign)
        let forged = try VaultAuditTesting.rewriting(
            try #require(event.encodedCastPayload()), key: "siteOrigin", to: .text(Self.topOrigin))
        let decoded = try #require(VaultAuditEvent.decode(payload: forged))
        #expect(decoded == event)
        #expect(decoded.verify(signingPublicKey: identity.signingPublicKey))
    }

    // MARK: The kinds

    // MARK: VaultFillAuditFields

    @Test func theCorpusNamesAreInTheAuditCorpusPinnedSet() {
        #expect(Set(Self.fileNames).isSubset(of: VaultAuditFixtureTests.pinnedFiles))
        #expect(VaultAuditFixtureTests.pinnedFiles.count == 34 + 12)
    }
}

private extension Data {
    var vaultAuditFillHex: String { map { String(format: "%02x", $0) }.joined() }
}
