import Foundation
import Testing

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import HydrangeaProtocol

/// Builders shared by the vault audit tests in this target.
enum VaultAuditTesting {
    static let chainA = Data((0..<16).map { UInt8($0) })
    static let chainB = Data((0..<16).map { UInt8($0) &+ 0x80 })
    static let chainC = Data((0..<16).map { UInt8($0) &+ 0x40 })
    static let entryID = "0b5e3c2a-7d41-4f6e-9a10-000000000001"
    static let baseMilliseconds: UInt64 = 1_793_664_000_000

    /// An unsigned event with only the required fields.
    /// `atOffset` moves the event's time (`baseMilliseconds + seq + atOffset`), so a later chain can be written later
    /// (the verifier accepts a restart only from a first event newer than its head, review fixes 2026-11-13, item 7).
    static func bare(
        origin: String = "origin-a", chainID: Data = chainA, seq: UInt64 = 1,
        prevHash: Data = AuditChain.genesisPrevHash, kind: VaultAuditKind = .held,
        reason: String? = nil, atOffset: UInt64 = 0
    ) -> VaultAuditEvent {
        VaultAuditEvent(
            origin: origin, chainID: chainID, seq: seq, prevHash: prevHash,
            atMilliseconds: baseMilliseconds + seq + atOffset, kind: kind, reason: reason)
    }

    /// An unsigned event with every optional field set.
    static func full() -> VaultAuditEvent {
        VaultAuditEvent(
            origin: "origin-a", chainID: chainA, seq: 2,
            prevHash: Data(repeating: 0x11, count: 32), atMilliseconds: baseMilliseconds,
            kind: .refused, entryID: entryID, entryVersion: 5,
            labelDigest: VaultAuditEvent.labelDigest(of: "Fixture web login", entryID: entryID),
            peerDeviceID: "peer-device", authorDeviceID: "author-device", reason: "badSignature",
            fields: ["grantMode", "bindings"], requesterDeviceID: "requester-device",
            executorHostDeviceID: "executor-host", sessionID: "session-1")
    }

    /// `count` signed events on one chain, each linked to the one before, starting at `firstSeq`
    /// after `prevHash`.
    static func chain(
        _ identity: DeviceIdentity, origin: String = "origin-a", chainID: Data = chainA,
        count: Int, firstSeq: UInt64 = 1, prevHash: Data = AuditChain.genesisPrevHash,
        kind: VaultAuditKind = .held, atOffset: UInt64 = 0
    ) throws -> [VaultAuditEvent] {
        var events: [VaultAuditEvent] = []
        var previous = prevHash
        for offset in 0..<count {
            let seq = firstSeq + UInt64(offset)
            let event = try bare(
                origin: origin, chainID: chainID, seq: seq, prevHash: previous, kind: kind, atOffset: atOffset
            ).signed(with: identity.sign)
            previous = try event.eventHash()
            events.append(event)
        }
        return events
    }

    /// The payload with one top-level key replaced (or removed, for nil).
    static func rewriting(_ payload: Data, key: String, to value: CBORValue?) throws -> Data {
        guard case .map(let pairs) = try CBORValue.parse(Array(payload)) else {
            throw RewriteError.notAMap
        }
        var rewritten = pairs.filter { $0.0 != .text(key) }
        if let value { rewritten.append((.text(key), value)) }
        return Data(CBORValue.map(rewritten).serialized())
    }

    enum RewriteError: Error { case notAMap }

    /// The text keys of a parsed CBOR map, in order.
    static func textKeys(_ pairs: [(CBORValue, CBORValue)]) -> [String] {
        pairs.compactMap { pair -> String? in
            if case .text(let key) = pair.0 { return key }
            return nil
        }
    }
}

@Suite struct VaultAuditEventTests {
    // MARK: Kinds and constants

    @Test func kindsHaveTheirNamesAsRawValues() {
        let kinds: [VaultAuditKind] = [
            .accepted, .rotated, .narrowed, .held, .heldSuperseded, .confirmed, .dismissed,
            .refused, .withdrawn, .conflict, .deleted, .deletionRefused, .chainStarted,
        ]
        #expect(kinds.map(\.rawValue) == [
            "accepted", "rotated", "narrowed", "held", "heldSuperseded", "confirmed", "dismissed",
            "refused", "withdrawn", "conflict", "deleted", "deletionRefused", "chainStarted",
        ])
        #expect(kinds.allSatisfy { !$0.isFillEvent })
        for fill in ["fillRequested", "filled", "fillRefused", "fill"] {
            #expect(VaultAuditKind(rawValue: fill).isFillEvent)
        }
        #expect(!VaultAuditKind(rawValue: "refill").isFillEvent)
        #expect(!VaultAuditKind(rawValue: "Fill").isFillEvent)
    }

    @Test func constantsArePinned() {
        #expect(VaultAuditEvent.typeID == "hydrangea.vault.audit.v1")
        #expect(VaultAuditEvent.signingDomain == Data("hydrangea-vault-audit-v1\u{0}".utf8))
        #expect(VaultAuditEvent.maximumCanonicalBytes == 3072)
        #expect(AuditChain.genesisPrevHash == Data(repeating: 0, count: 32))
    }

    /// (Review fixes 2026-11-13, item 10; was "SHA-256 of the UTF-8") Salted with the entry ID under its own domain, so
    /// a dictionary of common service names does not recover which services the user keeps.
    @Test func labelDigestIsSaltedWithTheEntryID() {
        let entry = VaultAuditTesting.entryID
        let digest = VaultAuditEvent.labelDigest(of: "Fixture web login", entryID: entry)
        var expected = Data("hydrangea-vault-label-v1".utf8) + Data([0])
        expected.append(Data(entry.utf8))
        expected.append(0)
        expected.append(Data("Fixture web login".utf8))
        #expect(digest == Data(SHA256.hash(data: expected)))
        #expect(digest.count == 32)
        // Not the bare digest a dictionary attack would compute.
        #expect(digest != Data(SHA256.hash(data: Data("Fixture web login".utf8))))
        // The same label on another entry digests differently; the entry ID is taken in lowercase.
        #expect(digest != VaultAuditEvent.labelDigest(of: "Fixture web login", entryID: "0b5e3c2a-7d41-4f6e-9a10-000000000002"))
        #expect(digest == VaultAuditEvent.labelDigest(of: "Fixture web login", entryID: entry.uppercased()))
        // The separator keeps the entry ID and the label apart.
        #expect(VaultAuditEvent.labelDigest(of: "b", entryID: "a") != VaultAuditEvent.labelDigest(of: "", entryID: "a\u{0}b"))
    }

    // MARK: Canonical bytes

    @Test func canonicalBytesLeaveNilFieldsOut() throws {
        let tree = try CBORValue.parse(Array(try VaultAuditTesting.bare().canonicalBytes()))
        guard case .map(let pairs) = tree else {
            Issue.record("canonical bytes are not a map")
            return
        }
        #expect(Set(VaultAuditTesting.textKeys(pairs)) == [
            "origin", "chainID", "seq", "prevHash", "atMilliseconds", "kind",
        ])

        let fullTree = try CBORValue.parse(Array(try VaultAuditTesting.full().canonicalBytes()))
        guard case .map(let fullPairs) = fullTree else {
            Issue.record("canonical bytes are not a map")
            return
        }
        #expect(fullPairs.count == 16)
        #expect(!VaultAuditTesting.textKeys(fullPairs).contains("signature"))
    }

    @Test func canonicalBytesNormaliseFields() throws {
        var messy = VaultAuditTesting.bare()
        messy.fields = ["grantMode", "bindings", "grantMode"]
        var tidy = VaultAuditTesting.bare()
        tidy.fields = ["bindings", "grantMode"]
        #expect(try messy.canonicalBytes() == tidy.canonicalBytes())

        guard case .map(let pairs) = try CBORValue.parse(Array(try messy.canonicalBytes())),
              let fields = pairs.first(where: { $0.0 == .text("fields") })?.1
        else {
            Issue.record("no fields key")
            return
        }
        #expect(fields == .array([.text("bindings"), .text("grantMode")]))

        // An empty list is left out, like nil.
        var empty = VaultAuditTesting.bare()
        empty.fields = []
        #expect(try empty.canonicalBytes() == VaultAuditTesting.bare().canonicalBytes())
    }

    @Test func canonicalBytesExcludeTheSignatureAndHashIsSHA256() throws {
        let identity = DeviceIdentity()
        let unsigned = VaultAuditTesting.full()
        let signed = try unsigned.signed(with: identity.sign)
        #expect(try signed.canonicalBytes() == unsigned.canonicalBytes())
        #expect(try signed.eventHash() == Data(SHA256.hash(data: try unsigned.canonicalBytes())))
        #expect(try signed.eventHash().count == 32)
    }

    // MARK: Caps

    enum CapCase: String, CaseIterable, Sendable {
        case emptyOrigin, longOrigin, shortChainID, longChainID, seqZero, shortPrevHash
        case emptyKind, longKind, uppercaseEntryID, malformedEntryID, shortLabelDigest
        case longPeer, emptyPeer, longAuthor, longReason, emptyReason, seventeenFields
        case longField, emptyField, longRequester, longExecutorHost, longSession, longSignature

        func apply(to event: inout VaultAuditEvent) {
            let long = String(repeating: "x", count: 129)
            switch self {
            case .emptyOrigin: event.origin = ""
            case .longOrigin: event.origin = long
            case .shortChainID: event.chainID = Data(count: 15)
            case .longChainID: event.chainID = Data(count: 17)
            case .seqZero: event.seq = 0
            case .shortPrevHash: event.prevHash = Data(count: 31)
            case .emptyKind: event.kind = VaultAuditKind(rawValue: "")
            case .longKind: event.kind = VaultAuditKind(rawValue: long)
            case .uppercaseEntryID: event.entryID = VaultAuditTesting.entryID.uppercased()
            case .malformedEntryID: event.entryID = VaultAuditTesting.entryID + "0"
            case .shortLabelDigest: event.labelDigest = Data(count: 31)
            case .longPeer: event.peerDeviceID = long
            case .emptyPeer: event.peerDeviceID = ""
            case .longAuthor: event.authorDeviceID = long
            case .longReason: event.reason = String(repeating: "r", count: 65)
            case .emptyReason: event.reason = ""
            case .seventeenFields: event.fields = (0..<17).map { "field\($0)" }
            case .longField: event.fields = [long]
            case .emptyField: event.fields = [""]
            case .longRequester: event.requesterDeviceID = long
            case .longExecutorHost: event.executorHostDeviceID = long
            case .longSession: event.sessionID = long
            case .longSignature: event.signature = Data(count: 65)
            }
        }
    }

    @Test(arguments: CapCase.allCases)
    func eachCapIsEnforcedEverywhere(_ cap: CapCase) throws {
        let identity = DeviceIdentity()
        var event = VaultAuditTesting.full()
        cap.apply(to: &event)
        #expect(throws: (any Error).self) { try event.canonicalBytes() }
        #expect(throws: (any Error).self) { try event.eventHash() }
        #expect(throws: (any Error).self) { try event.signed(with: identity.sign) }

        // The same event on the wire is refused on decode, never trapped on.
        let payload = try CBOREncoder().encode(event)
        #expect(VaultAuditEvent.decode(payload: payload) == nil)
        #expect(!VaultAuditEvent.admitsGuest(payload: payload, guestDeviceID: "requester-device"))
    }

    @Test func boundaryValuesAreAccepted() throws {
        let identity = DeviceIdentity()
        var event = VaultAuditTesting.bare()
        event.origin = String(repeating: "o", count: 128)
        event.reason = String(repeating: "r", count: 64)
        event.fields = (0..<16).map { "f\($0)" }
        event.peerDeviceID = String(repeating: "p", count: 128)
        let signed = try event.signed(with: identity.sign)
        #expect(signed.verify(signingPublicKey: identity.signingPublicKey))
        // Sixteen entries with duplicates are counted before de-duplication: still within the cap.
        event.fields = Array(repeating: "same", count: 16)
        _ = try event.canonicalBytes()
    }

    @Test func wholeEncodingCapIsEnforced() throws {
        let long = String(repeating: "x", count: 128)
        var event = VaultAuditTesting.full()
        event.origin = long
        event.peerDeviceID = long
        event.authorDeviceID = long
        event.requesterDeviceID = long
        event.executorHostDeviceID = long
        event.sessionID = long
        event.kind = VaultAuditKind(rawValue: long)
        event.fields = (0..<16).map { String(repeating: Character(String($0 % 10)), count: 120) + "\($0)" }
        #expect(throws: VaultAuditEventError.self) { try event.canonicalBytes() }
        do {
            _ = try event.canonicalBytes()
        } catch let error as VaultAuditEventError {
            guard case .canonicalEncodingTooLarge(let count) = error else {
                Issue.record("expected the whole-size cap, got \(error)")
                return
            }
            #expect(count > VaultAuditEvent.maximumCanonicalBytes)
        }
    }

    // MARK: Signing and verification

    @Test func signedEventVerifiesOnlyUnderItsKey() throws {
        let identity = DeviceIdentity()
        let signed = try VaultAuditTesting.full().signed(with: identity.sign)
        #expect(signed.signature.count == 64)
        #expect(signed.verify(signingPublicKey: identity.signingPublicKey))
        #expect(!signed.verify(signingPublicKey: DeviceIdentity().signingPublicKey))
        #expect(!signed.verify(signingPublicKey: Data(identity.signingPublicKey.prefix(31))))
        #expect(!signed.verify(signingPublicKey: identity.signingPublicKey + Data([0])))
        #expect(!VaultAuditTesting.full().verify(signingPublicKey: identity.signingPublicKey))

        var truncated = signed
        truncated.signature = Data(signed.signature.prefix(63))
        #expect(!truncated.verify(signingPublicKey: identity.signingPublicKey))

        // The domain is part of the signed bytes: a signature over the bare canonical bytes fails.
        var undomained = signed
        undomained.signature = try identity.sign(try signed.canonicalBytes())
        #expect(!undomained.verify(signingPublicKey: identity.signingPublicKey))
        #expect(DeviceIdentity.verify(
            signed.signature, of: VaultAuditEvent.signingDomain + (try signed.canonicalBytes()),
            publicKey: identity.signingPublicKey))
    }

    @Test func signingRefusesASignatureOfTheWrongLength() {
        #expect(throws: VaultAuditEventError.badSignatureLength(count: 63)) {
            try VaultAuditTesting.bare().signed { _ in Data(count: 63) }
        }
        struct SignerFailed: Error {}
        #expect(throws: SignerFailed.self) {
            try VaultAuditTesting.bare().signed { _ in throw SignerFailed() }
        }
    }

    enum TamperedField: String, CaseIterable, Sendable {
        case origin, chainID, seq, prevHash, atMilliseconds, kind, entryID, entryVersion
        case labelDigest, peerDeviceID, authorDeviceID, reason, fields, requesterDeviceID
        case executorHostDeviceID, sessionID, signature

        func apply(to event: inout VaultAuditEvent) {
            switch self {
            case .origin: event.origin = "origin-b"
            case .chainID: event.chainID = VaultAuditTesting.chainB
            case .seq: event.seq += 1
            case .prevHash: event.prevHash = Data(repeating: 0x22, count: 32)
            case .atMilliseconds: event.atMilliseconds += 1
            case .kind: event.kind = .accepted
            case .entryID: event.entryID = "0b5e3c2a-7d41-4f6e-9a10-000000000002"
            case .entryVersion: event.entryVersion = 6
            case .labelDigest:
                event.labelDigest = VaultAuditEvent.labelDigest(of: "Other label", entryID: VaultAuditTesting.entryID)
            case .peerDeviceID: event.peerDeviceID = nil
            case .authorDeviceID: event.authorDeviceID = "author-other"
            case .reason: event.reason = "authorUnknown"
            case .fields: event.fields = ["bindings"]
            case .requesterDeviceID: event.requesterDeviceID = "requester-other"
            case .executorHostDeviceID: event.executorHostDeviceID = nil
            case .sessionID: event.sessionID = "session-2"
            case .signature:
                var bytes = [UInt8](event.signature)
                bytes[0] ^= 0x01
                event.signature = Data(bytes)
            }
        }
    }

    @Test(arguments: TamperedField.allCases)
    func tamperingAnyFieldBreaksTheSignature(_ field: TamperedField) throws {
        let identity = DeviceIdentity()
        var event = try VaultAuditTesting.full().signed(with: identity.sign)
        field.apply(to: &event)
        #expect(!event.verify(signingPublicKey: identity.signingPublicKey))
    }

    // MARK: Wire form

    @Test func wireFormRoundTrips() throws {
        let identity = DeviceIdentity()
        let event = try VaultAuditTesting.full().signed(with: identity.sign)
        let payload = try #require(event.encodedCastPayload())
        #expect(payload.count <= VaultAuditEvent.maximumPayloadBytes)
        let decoded = try #require(VaultAuditEvent.decode(payload: payload))
        #expect(decoded == event)
        #expect(decoded.verify(signingPublicKey: identity.signingPublicKey))

        // The byte-string form decodes to the same event.
        let byteStrings = try CBOREncoder(options: .dataAsByteString).encode(event)
        #expect(byteStrings != payload)
        #expect(VaultAuditEvent.decode(payload: byteStrings) == event)

        // So does the JSON form (base64 `Data`).
        let json = try ProtocolJSON.encode(event)
        #expect(try ProtocolJSON.decode(VaultAuditEvent.self, from: json) == event)

        // An unknown kind round-trips unchanged.
        var future = event
        future.kind = VaultAuditKind(rawValue: "somethingNew")
        let futurePayload = try #require(future.encodedCastPayload())
        #expect(VaultAuditEvent.decode(payload: futurePayload)?.kind.rawValue == "somethingNew")
    }

    @Test func largestEventFitsTheChannelPayloadCap() throws {
        let identity = DeviceIdentity()
        let long = String(repeating: "x", count: 128)
        var event = VaultAuditTesting.full()
        event.origin = long
        event.peerDeviceID = long
        event.authorDeviceID = long
        event.requesterDeviceID = long
        event.executorHostDeviceID = long
        event.sessionID = long
        event.reason = String(repeating: "r", count: 64)
        // Grow `fields` up to the whole-size cap.
        var fields: [String] = []
        for index in 0..<16 {
            var candidate = event
            candidate.fields = fields + [String(repeating: "f", count: 100) + "\(index)"]
            guard (try? candidate.canonicalBytes()) != nil else { break }
            fields = candidate.fields ?? []
        }
        event.fields = fields
        let signed = try event.signed(with: identity.sign)
        let payload = try #require(signed.encodedCastPayload())
        #expect(payload.count <= VaultAuditEvent.maximumPayloadBytes)
        #expect(VaultAuditEvent.decode(payload: payload) == signed)
    }

    // MARK: Hostile bytes

    static func bytes(_ parts: [UInt8]...) -> Data { Data(parts.flatMap { $0 }) }

    @Test func hostilePayloadsAreRefusedWithoutTrapping() throws {
        let identity = DeviceIdentity()
        let valid = try #require(
            try VaultAuditTesting.full().signed(with: identity.sign).encodedCastPayload())

        let ffs = [UInt8](repeating: 0xff, count: 8)
        var hostile: [(String, Data)] = [
            ("empty", Data()),
            ("truncated", Data(valid.dropLast())),
            ("trailing byte", valid + Data([0x00])),
            ("not a map", Data([0x01])),
            ("over the payload cap", Data(repeating: 0x00, count: VaultAuditEvent.maximumPayloadBytes + 1)),
            // A byte string, an array and a map each claiming 2^64 - 1 entries.
            ("huge byte string", Self.bytes([0x5b], ffs)),
            ("huge array", Self.bytes([0x9b], ffs)),
            ("huge map", Self.bytes([0xbb], ffs)),
            ("array longer than input", Self.bytes([0x99, 0x10, 0x00, 0x01])),
            ("indefinite map", Self.bytes([0xbf, 0xff])),
            ("tag", Self.bytes([0xc0, 0x01])),
            ("reserved info", Self.bytes([0x1c])),
            ("deep nesting", Self.bytes([UInt8](repeating: 0x81, count: 64), [0x01])),
        ]
        hostile.append(("float seq", try VaultAuditTesting.rewriting(
            valid, key: "seq", to: .float(1e30))))
        hostile.append(("negative seq", try VaultAuditTesting.rewriting(
            valid, key: "seq", to: .negative(0))))
        hostile.append(("byte over 255 in chainID", try VaultAuditTesting.rewriting(
            valid, key: "chainID", to: .array((0..<16).map { _ in .unsigned(300) }))))
        hostile.append(("negative byte in prevHash", try VaultAuditTesting.rewriting(
            valid, key: "prevHash", to: .array((0..<32).map { _ in .negative(0) }))))
        hostile.append(("missing origin", try VaultAuditTesting.rewriting(
            valid, key: "origin", to: nil)))
        hostile.append(("origin not text", try VaultAuditTesting.rewriting(
            valid, key: "origin", to: .unsigned(7))))
        hostile.append(("signature too long", try VaultAuditTesting.rewriting(
            valid, key: "signature", to: .bytes(Array(repeating: 1, count: 65)))))
        hostile.append(("reason as bytes", try VaultAuditTesting.rewriting(
            valid, key: "reason", to: .bytes([0xff]))))
        // A text string whose bytes are not UTF-8: map(1) { "reason": text(1) 0xff }.
        hostile.append(("invalid UTF-8", Self.bytes([0xa1, 0x66], Array("reason".utf8), [0x61, 0xff])))

        for (name, payload) in hostile {
            #expect(VaultAuditEvent.decode(payload: payload) == nil, "\(name) decoded")
            #expect(
                !VaultAuditEvent.admitsGuest(payload: payload, guestDeviceID: "requester-device"),
                "\(name) admitted")
        }
        #expect(AuditPayloadPreflight.isAcceptable(valid, maximumDepth: 4))
    }

    // MARK: Guest filter

    @Test func admitsGuestOnlyForFillEventsNamingIt() throws {
        let identity = DeviceIdentity()
        var fill = VaultAuditTesting.full()
        fill.kind = VaultAuditKind(rawValue: "fillRequested")
        let payload = try #require(try fill.signed(with: identity.sign).encodedCastPayload())
        #expect(VaultAuditEvent.admitsGuest(payload: payload, guestDeviceID: "requester-device"))
        #expect(VaultAuditEvent.admitsGuest(payload: payload, guestDeviceID: "executor-host"))
        #expect(!VaultAuditEvent.admitsGuest(payload: payload, guestDeviceID: "peer-device"))
        #expect(!VaultAuditEvent.admitsGuest(payload: payload, guestDeviceID: "origin-a"))
        #expect(!VaultAuditEvent.admitsGuest(payload: payload, guestDeviceID: ""))

        // The same event as a non-fill kind admits nobody.
        let held = try #require(
            try VaultAuditTesting.full().signed(with: identity.sign).encodedCastPayload())
        #expect(!VaultAuditEvent.admitsGuest(payload: held, guestDeviceID: "requester-device"))
        #expect(!VaultAuditEvent.admitsGuest(payload: held, guestDeviceID: "executor-host"))

        // Undecodable bytes admit nobody.
        #expect(!VaultAuditEvent.admitsGuest(payload: Data([0xff, 0x00]), guestDeviceID: "requester-device"))
        #expect(!VaultAuditEvent.admitsGuest(payload: Data("not cbor".utf8), guestDeviceID: "executor-host"))
    }
}
