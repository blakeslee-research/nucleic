import Foundation
import Testing

@testable import HydrangeaProtocol

/// The shared CBOR parser and its `Codable` bridge on bytes an attacker chose. Since tenancy T3 a
/// paired device can be a guest, served by the same connection handler and decoders, so every
/// input here must fail with a thrown error: a trap, a stack overflow, or an allocation sized by a
/// sender-chosen count would let any device that completes a handshake crash the receiving node.
///
/// Each hostile item goes through `CBORValue.parse`, the generic decoder, a frame (`ClientMsg`,
/// `HostMsg`: what `SecureChannel.open` decodes after the AEAD), a cast payload
/// (`CastPayload.decode`), and a signed record (`GuestGrant`). A test that regresses does not fail
/// an expectation: it crashes the test process, which is the point.
@Suite struct CBORHostileInputTests {
    // MARK: Helpers

    /// Bytes from hex, spaces ignored.
    static func h(_ hex: String) -> [UInt8] {
        let digits = Array(hex.filter { !$0.isWhitespace })
        precondition(digits.count % 2 == 0, "odd hex: \(hex)")
        return stride(from: 0, to: digits.count, by: 2).map {
            UInt8(String(digits[$0...$0 + 1]), radix: 16)!
        }
    }

    struct Hostile: Sendable {
        let name: String
        let bytes: [UInt8]
        init(_ name: String, _ bytes: [UInt8]) {
            self.name = name
            self.bytes = bytes
        }
    }

    struct SpliceFailure: Error {}

    /// `valid` (a CBOR map) with the value under `key` replaced by `raw`, verbatim, as the map's
    /// last pair, so a well-formed `raw` yields a well-formed map and anything after `raw` is
    /// trailing bytes at the top level.
    static func splice(_ valid: Data, key: String, raw: [UInt8]) throws -> [UInt8] {
        guard case .map(let pairs) = try CBORValue.parse(Array(valid)) else { throw SpliceFailure() }
        let kept = pairs.filter { $0.0 != .text(key) }
        guard kept.count + 1 < 24 else { throw SpliceFailure() }
        var out: [UInt8] = [0xa0 | UInt8(kept.count + 1)]
        for (k, v) in kept {
            out += k.serialized()
            out += v.serialized()
        }
        out += CBORValue.text(key).serialized()
        out += raw
        return out
    }

    static let grant = GuestGrant(
        deviceID: "guest-1", grants: [.meshView, .meshDispatch], projects: ["all"],
        kinds: ["anthropic"], revision: 7, grantedBy: "mac-a",
        grantedAtMilliseconds: 1_700_000_000_000)

    static let feedEvent = FeedEvent(
        id: UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!, kind: .finished,
        sessionID: SessionID(rawValue: "session-1"), sessionTitle: "Title", projectName: "proj",
        hostName: "Studio", at: Date(timeIntervalSinceReferenceDate: 1000))

    static let clientFrame = ClientMsg.unsubscribe(SessionID(rawValue: "session-1"))

    static func cast(_ payload: [UInt8]) -> WireCast {
        WireCast(
            originHostID: "host-a", channel: "activity", castSeq: 1, mode: .stream,
            typeID: FeedEvent.typeID, payload: Data(payload),
            sentAt: Date(timeIntervalSinceReferenceDate: 0))
    }

    // MARK: Structural hostile items: every decoder refuses these whatever type it expects

    /// Lengths of `UInt64.max` and just above `Int.max` on every length-carrying major type.
    static let hugeLengths: [Hostile] = [
        Hostile("byte string, length UInt64.max", h("5b ffffffffffffffff")),
        Hostile("byte string, length Int.max + 1", h("5b 8000000000000000")),
        Hostile("byte string, length Int.max (cursor + count overflowed)", h("5b 7fffffffffffffff 00")),
        Hostile("text string, length UInt64.max", h("7b ffffffffffffffff")),
        Hostile("text string, length Int.max + 1", h("7b 8000000000000000 61")),
        Hostile("text string, length Int.max", h("7b 7fffffffffffffff 61")),
        Hostile("array, count UInt64.max", h("9b ffffffffffffffff")),
        Hostile("array, count Int.max + 1", h("9b 8000000000000000 00")),
        Hostile("array, count Int.max (reserveCapacity trap)", h("9b 7fffffffffffffff 00")),
        Hostile("map, count UInt64.max", h("bb ffffffffffffffff")),
        Hostile("map, count Int.max + 1", h("bb 8000000000000000 00 00")),
        Hostile("map, count Int.max (reserveCapacity trap)", h("bb 7fffffffffffffff 00 00")),
    ]

    /// Counts that fit in `Int` but are far larger than the bytes that follow: the old parser
    /// reserved room for them before reading a single element.
    static let countsBeyondInput: [Hostile] = [
        Hostile("byte string of 4 GiB, one byte present", h("5a ffffffff 00")),
        Hostile("text string of 65535 bytes, two present", h("79 ffff 61 62")),
        Hostile("array of 2^31 elements (48 GB reservation), none present", h("9a 80000000")),
        Hostile("array of 2^32 - 1 elements, one present", h("9a ffffffff 00")),
        Hostile("array of 65536 elements, two present", h("9a 00010000 00 00")),
        Hostile("array of 255 elements, one present", h("98 ff 00")),
        Hostile("map of 2^31 pairs, one present", h("ba 80000000 00 00")),
        Hostile("map of 2 pairs, three items present", h("b8 02 00 00 00")),
        Hostile("map of 1 pair, one byte present", h("a1 00")),
        Hostile("array of 2^40 elements under an array of 2^40", h("9b 0000010000000000 9b 0000010000000000 00")),
    ]

    /// Nesting far past `CBORValue.maximumNestingDepth`: unbounded recursion before.
    static let deepNesting: [Hostile] = [
        Hostile("100 000 nested one-element arrays", [UInt8](repeating: 0x81, count: 100_000) + [0x00]),
        Hostile(
            "50 000 nested one-pair maps",
            Array([[UInt8]](repeating: [0xa1, 0x00], count: 50_000).joined()) + [0x00]),
        Hostile(
            "alternating arrays and text-keyed maps, 40 000 deep",
            Array([[UInt8]](repeating: [0x81, 0xa1, 0x61, 0x6b], count: 20_000).joined()) + [0xf6]),
        Hostile(
            "\(CBORValue.maximumNestingDepth + 1) nested arrays (one past the limit)",
            [UInt8](repeating: 0x81, count: CBORValue.maximumNestingDepth + 1) + [0x00]),
        Hostile("257 nested arrays (the former limit, one past)", [UInt8](repeating: 0x81, count: 257) + [0x00]),
        Hostile(
            "nested arrays declaring huge counts at every level",
            Array([[UInt8]](repeating: h("9a 7fffffff"), count: 10_000).joined())),
        Hostile("100 000 nested tags (unsupported)", [UInt8](repeating: 0xc0, count: 100_000) + [0x00]),
    ]

    /// Every major type cut short.
    static let truncated: [Hostile] = [
        Hostile("empty input", []),
        Hostile("uint, 1-byte argument missing", h("18")),
        Hostile("uint, 2-byte argument short", h("19 01")),
        Hostile("uint, 4-byte argument short", h("1a 00 00 00")),
        Hostile("uint, 8-byte argument short", h("1b 00 00 00 00 00 00 00")),
        Hostile("negative int, argument missing", h("38")),
        Hostile("negative int, 2-byte argument short", h("39 00")),
        Hostile("byte string, length missing", h("58")),
        Hostile("byte string, 2 declared, 1 present", h("42 00")),
        Hostile("text string, 3 declared, 2 present", h("63 61 62")),
        Hostile("text string, 8-byte length short", h("7b 00 00 00")),
        Hostile("array, 2 declared, 1 present", h("82 00")),
        Hostile("array, element itself truncated", h("81 19 00")),
        Hostile("map, value missing", h("a1 61 6b")),
        Hostile("map, 1-byte count missing", h("b8")),
        Hostile("tag (unsupported), item missing", h("c1")),
        Hostile("half float, 1 of 2 bytes", h("f9 00")),
        Hostile("single float, 2 of 4 bytes", h("fa 00 00")),
        Hostile("double float, 7 of 8 bytes", h("fb 00 00 00 00 00 00 00")),
    ]

    /// Indefinite lengths, reserved and unsupported encodings, and bad UTF-8.
    static let unsupported: [Hostile] = [
        Hostile("indefinite byte string", h("5f 41 00 ff")),
        Hostile("indefinite text string", h("7f 61 61 ff")),
        Hostile("indefinite array", h("9f 00 ff")),
        Hostile("indefinite map", h("bf 61 61 00 ff")),
        Hostile("indefinite uint (ill-formed)", h("1f")),
        Hostile("indefinite negative int (ill-formed)", h("3f")),
        Hostile("lone break", h("ff")),
        Hostile("reserved additional info 28", h("1c")),
        Hostile("reserved additional info 29 on a byte string", h("5d")),
        Hostile("reserved additional info 30 on an array", h("9e")),
        Hostile("one-byte simple value", h("f8 20")),
        Hostile("simple value 0", h("e0")),
        Hostile("tag 0 on a text string", h("c0 61 61")),
        Hostile("text string of invalid UTF-8", h("62 c3 28")),
        Hostile("text string of a lone continuation byte", h("61 80")),
    ]

    /// One complete item followed by more bytes.
    static let trailing: [Hostile] = [
        Hostile("two uints", h("00 00")),
        Hostile("empty array then a uint", h("80 00")),
        Hostile("two nulls", h("f6 f6")),
        Hostile("empty map then a break", h("a0 ff")),
        Hostile("byte string then a huge length", h("41 00 5b ffffffffffffffff")),
    ]

    static var structural: [Hostile] {
        hugeLengths + countsBeyondInput + deepNesting + truncated + unsupported + trailing
    }

    @Test func theParserRefusesEveryStructuralHostileItem() {
        for item in Self.structural {
            #expect(throws: CBORParseError.self, "\(item.name)") {
                try CBORValue.parse(item.bytes)
            }
        }
    }

    @Test func nestingPastTheLimitIsNestingTooDeep() {
        let depth = CBORValue.maximumNestingDepth
        #expect(throws: CBORParseError.nestingTooDeep) {
            try CBORValue.parse([UInt8](repeating: 0x81, count: depth + 1) + [0x00])
        }
        #expect(throws: CBORParseError.nestingTooDeep) {
            try CBORValue.parse([UInt8](repeating: 0x81, count: 100_000) + [0x00])
        }
        #expect(throws: CBORParseError.nestingTooDeep) {
            try CBORValue.parse(
                Array([[UInt8]](repeating: [0xa1, 0x00], count: depth + 1).joined()) + [0x00])
        }
    }

    @Test func nestingAtTheLimitStillParses() throws {
        let depth = CBORValue.maximumNestingDepth
        var value = try CBORValue.parse([UInt8](repeating: 0x81, count: depth) + [0x00])
        var levels = 0
        while case .array(let items) = value, items.count == 1 {
            levels += 1
            value = items[0]
        }
        #expect(levels == depth)
        #expect(value == .unsigned(0))
        let maps = try CBORValue.parse(
            Array([[UInt8]](repeating: [0xa1, 0x00], count: depth).joined()) + [0x00])
        guard case .map(let pairs) = maps else {
            Issue.record("expected a map")
            return
        }
        #expect(pairs.count == 1)
    }

    @Test func everyEntryPointRefusesEveryStructuralHostileItem() throws {
        let validFrame = try CBOREncoder().encode(Self.clientFrame)
        let validCast = try #require(Self.feedEvent.encodedCastPayload())
        let validGrant = try CBOREncoder().encode(Self.grant)
        for item in Self.structural {
            let raw = Data(item.bytes)
            let name = item.name
            // The generic decoder, typed loosely and strictly.
            #expect(throws: (any Error).self, "\(name)") { try CBORDecoder().decode(JSONValue.self, from: raw) }
            #expect(throws: (any Error).self, "\(name)") { try CBORDecoder().decode(Data.self, from: raw) }
            #expect(throws: (any Error).self, "\(name)") { try CBORDecoder().decode(UInt8.self, from: raw) }
            // Frames: the whole frame, then the item as one field of a valid frame.
            #expect(throws: (any Error).self, "\(name)") { try CBORDecoder().decode(ClientMsg.self, from: raw) }
            #expect(throws: (any Error).self, "\(name)") { try CBORDecoder().decode(HostMsg.self, from: raw) }
            let frame = Data(try Self.splice(validFrame, key: "sessionID", raw: item.bytes))
            #expect(throws: (any Error).self, "frame field: \(name)") {
                try CBORDecoder().decode(ClientMsg.self, from: frame)
            }
            // Cast payloads: nil-tolerant by design, so refusal is nil.
            #expect(FeedEvent.decode(Self.cast(item.bytes)) == nil, "\(name)")
            let castField = try Self.splice(validCast, key: "sessionID", raw: item.bytes)
            #expect(FeedEvent.decode(Self.cast(castField)) == nil, "cast field: \(name)")
            // A signed record: the whole record, a string field, and the signature bytes.
            #expect(throws: (any Error).self, "\(name)") { try CBORDecoder().decode(GuestGrant.self, from: raw) }
            for key in ["deviceID", "signature", "revision", "projects"] {
                let record = Data(try Self.splice(validGrant, key: key, raw: item.bytes))
                #expect(throws: (any Error).self, "grant \(key): \(name)") {
                    try CBORDecoder().decode(GuestGrant.self, from: record)
                }
            }
        }
    }

    // MARK: Numbers where the target type cannot hold them

    /// Floats no integer type can hold: `Int64(d)` / `UInt64(d)` trapped on the whole ones, the
    /// rest were already refused.
    static let floatsNoIntegerHolds: [Hostile] = [
        Hostile("double 1e300", h("fb 7e37e43c8800759c")),
        Hostile("double -1e300", h("fb fe37e43c8800759c")),
        Hostile("double +inf", h("fb 7ff0000000000000")),
        Hostile("double -inf", h("fb fff0000000000000")),
        Hostile("double NaN", h("fb 7ff8000000000000")),
        Hostile("double 2^64", h("fb 43f0000000000000")),
        Hostile("double 1.5 (not whole)", h("fb 3ff8000000000000")),
        Hostile("single +inf", h("fa 7f800000")),
        Hostile("single max (3.4e38)", h("fa 7f7fffff")),
        Hostile("single NaN", h("fa 7fc00000")),
        Hostile("half +inf", h("f9 7c00")),
        Hostile("half -inf", h("f9 fc00")),
        Hostile("half NaN", h("f9 7e00")),
        Hostile("half 1.5 (not whole)", h("f9 3e00")),
    ]

    /// Integers out of range for a byte (`UInt8(x)` trapped on the unsigned ones).
    static let integersNoByteHolds: [Hostile] = [
        Hostile("256", h("19 0100")),
        Hostile("65535", h("19 ffff")),
        Hostile("UInt32.max", h("1a ffffffff")),
        Hostile("UInt64.max", h("1b ffffffffffffffff")),
        Hostile("-1", h("20")),
        Hostile("-256", h("38 ff")),
        Hostile("-2^63", h("3b 7fffffffffffffff")),
        Hostile("-2^64", h("3b ffffffffffffffff")),
        Hostile("half 65504 (whole, too big)", h("f9 7bff")),
        Hostile("double 256.0", h("fb 4070000000000000")),
        Hostile("double -1.0", h("fb bff0000000000000")),
    ]

    static func decodeEveryIntegerType(_ bytes: [UInt8]) -> [(String, () throws -> Void)] {
        let data = Data(bytes)
        let d = CBORDecoder()
        return [
            ("Int8", { _ = try d.decode(Int8.self, from: data) }),
            ("Int16", { _ = try d.decode(Int16.self, from: data) }),
            ("Int32", { _ = try d.decode(Int32.self, from: data) }),
            ("Int", { _ = try d.decode(Int.self, from: data) }),
            ("Int64", { _ = try d.decode(Int64.self, from: data) }),
            ("UInt8", { _ = try d.decode(UInt8.self, from: data) }),
            ("UInt16", { _ = try d.decode(UInt16.self, from: data) }),
            ("UInt32", { _ = try d.decode(UInt32.self, from: data) }),
            ("UInt", { _ = try d.decode(UInt.self, from: data) }),
            ("UInt64", { _ = try d.decode(UInt64.self, from: data) }),
        ]
    }

    @Test func floatsNoIntegerHoldsAreRefusedByEveryIntegerType() {
        for item in Self.floatsNoIntegerHolds {
            for (type, decode) in Self.decodeEveryIntegerType(item.bytes) {
                #expect(throws: DecodingError.self, "\(item.name) as \(type)") { try decode() }
            }
        }
    }

    @Test func integersNoByteHoldsAreRefusedAsBytes() {
        for item in Self.integersNoByteHolds {
            let data = Data(item.bytes)
            #expect(throws: DecodingError.self, "\(item.name) as UInt8") {
                try CBORDecoder().decode(UInt8.self, from: data)
            }
            // The same value as an element of `Data`'s integer-array form.
            let array = Data([0x82, 0x00] + item.bytes)
            #expect(throws: DecodingError.self, "\(item.name) in Data") {
                try CBORDecoder().decode(Data.self, from: array)
            }
            #expect(throws: DecodingError.self, "\(item.name) in [UInt8]") {
                try CBORDecoder().decode([UInt8].self, from: array)
            }
        }
    }

    @Test func narrowSignedTypesRefuseWhatTheyCannotHold() {
        let cases: [(String, [UInt8], Any.Type)] = [
            ("128 as Int8", Self.h("18 80"), Int8.self),
            ("-129 as Int8", Self.h("38 80"), Int8.self),
            ("32768 as Int16", Self.h("19 8000"), Int16.self),
            ("2^31 as Int32", Self.h("1a 80000000"), Int32.self),
            ("2^63 as Int64", Self.h("1b 8000000000000000"), Int64.self),
            ("-2^63 - 1 as Int64", Self.h("3b 8000000000000000"), Int64.self),
            ("UInt64.max as Int", Self.h("1b ffffffffffffffff"), Int.self),
            ("double 2^63 as Int64", Self.h("fb 43e0000000000000"), Int64.self),
            ("double -2.0 as UInt64", Self.h("fb c000000000000000"), UInt64.self),
            ("-1 as UInt64", Self.h("20"), UInt64.self),
        ]
        for (name, bytes, type) in cases {
            let data = Data(bytes)
            #expect(throws: DecodingError.self, "\(name)") {
                switch type {
                case is Int8.Type: _ = try CBORDecoder().decode(Int8.self, from: data)
                case is Int16.Type: _ = try CBORDecoder().decode(Int16.self, from: data)
                case is Int32.Type: _ = try CBORDecoder().decode(Int32.self, from: data)
                case is Int.Type: _ = try CBORDecoder().decode(Int.self, from: data)
                case is Int64.Type: _ = try CBORDecoder().decode(Int64.self, from: data)
                default: _ = try CBORDecoder().decode(UInt64.self, from: data)
                }
            }
        }
    }

    @Test func numbersInRangeDecodeExactlyAsBefore() throws {
        let d = CBORDecoder()
        // Whole floats in range still satisfy integer types, as they always did.
        #expect(try d.decode(Int64.self, from: Data(Self.h("fb 4008000000000000"))) == 3)
        #expect(try d.decode(UInt8.self, from: Data(Self.h("fb 406fe00000000000"))) == 255)
        #expect(try d.decode(Int64.self, from: Data(Self.h("fb c000000000000000"))) == -2)
        #expect(try d.decode(UInt64.self, from: Data(Self.h("fb 8000000000000000"))) == 0)  // -0.0
        #expect(try d.decode(Int64.self, from: Data(Self.h("f9 7bff"))) == 65504)
        #expect(try d.decode(UInt64.self, from: Data(Self.h("fb 43e0000000000000"))) == 1 << 63)
        // Integer extremes.
        #expect(try d.decode(Int64.self, from: Data(Self.h("3b 7fffffffffffffff"))) == .min)
        #expect(try d.decode(Int64.self, from: Data(Self.h("1b 7fffffffffffffff"))) == .max)
        #expect(try d.decode(UInt64.self, from: Data(Self.h("1b ffffffffffffffff"))) == .max)
        #expect(try d.decode(Int8.self, from: Data(Self.h("38 7f"))) == -128)
        #expect(try d.decode(Int8.self, from: Data(Self.h("18 7f"))) == 127)
        #expect(try d.decode(UInt8.self, from: Data(Self.h("18 ff"))) == 255)
        // Integers still satisfy floating-point types, and floats keep their bits.
        #expect(try d.decode(Double.self, from: Data(Self.h("1b ffffffffffffffff"))) == Double(UInt64.max))
        #expect(try d.decode(Double.self, from: Data(Self.h("fb 7ff0000000000000"))) == .infinity)
        #expect(try d.decode(Float.self, from: Data(Self.h("fb 7e37e43c8800759c"))) == .infinity)
    }

    @Test func aSignedRecordRefusesHostileNumbersInItsFields() throws {
        let valid = try CBOREncoder().encode(Self.grant)
        for item in Self.floatsNoIntegerHolds + [Hostile("-1", Self.h("20"))] {
            for key in ["revision", "grantedAtMilliseconds"] {
                let record = Data(try Self.splice(valid, key: key, raw: item.bytes))
                #expect(throws: DecodingError.self, "grant \(key): \(item.name)") {
                    try CBORDecoder().decode(GuestGrant.self, from: record)
                }
            }
        }
        for item in Self.integersNoByteHolds {
            let record = Data(try Self.splice(valid, key: "signature", raw: [0x82, 0x00] + item.bytes))
            #expect(throws: DecodingError.self, "grant signature byte: \(item.name)") {
                try CBORDecoder().decode(GuestGrant.self, from: record)
            }
        }
        // A whole float in range is still read as the integer it spells.
        let three = Data(try Self.splice(valid, key: "revision", raw: Self.h("fb 4008000000000000")))
        #expect(try CBORDecoder().decode(GuestGrant.self, from: three).revision == 3)
    }

    @Test func aCastRefusesHostileNumbersInItsFields() throws {
        let valid = try #require(Self.feedEvent.encodedCastPayload())
        // `at` is a `Date`, read as a Double: hostile floats are values, not traps.
        for item in Self.floatsNoIntegerHolds {
            let payload = try Self.splice(valid, key: "at", raw: item.bytes)
            _ = FeedEvent.decode(Self.cast(payload))
        }
        // `id` is a UUID string: a number there is refused.
        for item in Self.integersNoByteHolds {
            let payload = try Self.splice(valid, key: "id", raw: item.bytes)
            #expect(FeedEvent.decode(Self.cast(payload)) == nil, "\(item.name)")
        }
    }

    @Test func jsonValueIntValueIsNilOutOfRange() {
        #expect(JSONValue.number(1e300).intValue == nil)
        #expect(JSONValue.number(-1e300).intValue == nil)
        #expect(JSONValue.number(.infinity).intValue == nil)
        #expect(JSONValue.number(-.infinity).intValue == nil)
        #expect(JSONValue.number(.nan).intValue == nil)
        #expect(JSONValue.number(9_223_372_036_854_775_808.0).intValue == nil)  // 2^63
        #expect(JSONValue.number(1.5).intValue == nil)
        #expect(JSONValue.number(42).intValue == 42)
        #expect(JSONValue.number(-7).intValue == -7)
        #expect(JSONValue.number(-9_223_372_036_854_775_808.0).intValue == .min)
        // Through the wire: a peer's 1e300 in a JSON field.
        let decoded = try? CBORDecoder().decode(JSONValue.self, from: Data(Self.h("fb 7e37e43c8800759c")))
        #expect(decoded?.intValue == nil)
    }

    // MARK: Pseudo-random bytes

    /// SplitMix64: deterministic, seeded, no wall clock.
    struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Heads that steer random bytes toward the parser's edges.
    static let interestingBytes: [UInt8] = [
        0x00, 0x17, 0x18, 0x19, 0x1a, 0x1b, 0x1f, 0x20, 0x3b, 0x40, 0x5a, 0x5b, 0x5f, 0x60,
        0x7b, 0x7f, 0x80, 0x81, 0x9a, 0x9b, 0x9f, 0xa0, 0xa1, 0xba, 0xbb, 0xbf, 0xc0, 0xf4,
        0xf6, 0xf7, 0xf8, 0xf9, 0xfa, 0xfb, 0xff, 0x7e, 0x7c,
    ]

    /// Every entry point on one input; only "returns or throws" is asserted (a trap crashes).
    static func decodeEverywhere(_ bytes: [UInt8]) {
        let data = Data(bytes)
        let d = CBORDecoder()
        _ = try? CBORValue.parse(bytes)
        _ = try? d.decode(JSONValue.self, from: data)
        _ = (try? d.decode(JSONValue.self, from: data))?.intValue
        _ = try? d.decode(Data.self, from: data)
        _ = try? d.decode([UInt8].self, from: data)
        _ = try? d.decode(Int8.self, from: data)
        _ = try? d.decode(UInt8.self, from: data)
        _ = try? d.decode(Int.self, from: data)
        _ = try? d.decode(UInt64.self, from: data)
        _ = try? d.decode([String: Int].self, from: data)
        _ = try? d.decode(ClientMsg.self, from: data)
        _ = try? d.decode(HostMsg.self, from: data)
        _ = try? d.decode(GuestGrant.self, from: data)
        _ = try? d.decode(GuestGrantTerms.self, from: data)
        _ = FeedEvent.decode(cast(bytes))
    }

    @Test func randomBytesReturnOrThrow() {
        var rng = SplitMix64(state: 0x5EED_CB0E_2026_1113)
        var cases = 0
        for _ in 0..<4000 {
            let length = Int(rng.next() % 49)
            var bytes: [UInt8] = []
            bytes.reserveCapacity(length)
            for _ in 0..<length {
                if rng.next() % 3 == 0 {
                    bytes.append(Self.interestingBytes[Int(rng.next() % UInt64(Self.interestingBytes.count))])
                } else {
                    bytes.append(UInt8(truncatingIfNeeded: rng.next()))
                }
            }
            Self.decodeEverywhere(bytes)
            cases += 1
        }
        #expect(cases == 4000)
    }

    @Test func mutatedValidMessagesReturnOrThrow() throws {
        let seeds: [[UInt8]] = [
            Array(try CBOREncoder().encode(Self.clientFrame)),
            Array(try #require(Self.feedEvent.encodedCastPayload())),
            Array(try CBOREncoder().encode(Self.grant)),
            Array(try CBOREncoder(options: .dataAsByteString).encode(Self.grant)),
            Array(try CBOREncoder().encode(Self.sampleJSON)),
        ]
        var rng = SplitMix64(state: 0x0DDB_A11C_B0E5_0001)
        var cases = 0
        for _ in 0..<3000 {
            var bytes = seeds[Int(rng.next() % UInt64(seeds.count))]
            let edits = 1 + Int(rng.next() % 4)
            for _ in 0..<edits where !bytes.isEmpty {
                let at = Int(rng.next() % UInt64(bytes.count))
                switch rng.next() % 5 {
                case 0: bytes[at] = UInt8(truncatingIfNeeded: rng.next())
                case 1: bytes[at] = Self.interestingBytes[Int(rng.next() % UInt64(Self.interestingBytes.count))]
                case 2: bytes.removeSubrange(at...)
                case 3: bytes.insert(Self.interestingBytes[Int(rng.next() % UInt64(Self.interestingBytes.count))], at: at)
                default: bytes[at] ^= UInt8(1) << UInt8(rng.next() % 8)
                }
            }
            Self.decodeEverywhere(bytes)
            cases += 1
        }
        #expect(cases == 3000)
    }

    // MARK: Well-formed values are unchanged

    static let sampleJSON: JSONValue = .object([
        "a": .array([.number(1), .number(-2.5), .string("x"), .null, .bool(true)]),
        "n": .object(["deep": .array([.array([.number(3)])])]),
        "big": .number(1e300),
    ])

    @Test func wellFormedValuesRoundTrip() throws {
        let e = CBOREncoder()
        let d = CBORDecoder()
        #expect(try d.decode(ClientMsg.self, from: e.encode(Self.clientFrame)) == Self.clientFrame)
        #expect(try d.decode(GuestGrant.self, from: e.encode(Self.grant)) == Self.grant)
        #expect(
            try d.decode(GuestGrant.self, from: CBOREncoder(options: .dataAsByteString).encode(Self.grant))
                == Self.grant)
        let payload = try #require(Self.feedEvent.encodedCastPayload())
        #expect(FeedEvent.decode(Self.cast(Array(payload))) == Self.feedEvent)
        #expect(try d.decode(JSONValue.self, from: e.encode(Self.sampleJSON)) == Self.sampleJSON)
        let bytes = Data((0...255).map(UInt8.init))
        #expect(try d.decode(Data.self, from: e.encode(bytes)) == bytes)
        #expect(try d.decode(Data.self, from: CBOREncoder(options: .dataAsByteString).encode(bytes)) == bytes)
        let extremes: [Int64] = [.min, -1, 0, 23, 24, 255, 256, 65_536, .max]
        #expect(try d.decode([Int64].self, from: e.encode(extremes)) == extremes)
        #expect(try d.decode([UInt64].self, from: e.encode([UInt64.max])) == [UInt64.max])
        // The encoding itself is untouched.
        #expect(Array(try e.encode([1, 2, 3])) == Self.h("83 01 02 03"))
        #expect(Array(try e.encode(["k": "v"])) == Self.h("a1 61 6b 61 76"))
    }

    @Test func collectionsLargerThanTheCapacityHintDecodeInFull() throws {
        // 5000 zeros: an array header of 5000 then one byte per element, exactly enough input.
        let array = Self.h("99 1388") + [UInt8](repeating: 0, count: 5000)
        guard case .array(let items) = try CBORValue.parse(array) else {
            Issue.record("expected an array")
            return
        }
        #expect(items.count == 5000)
        #expect(try CBORDecoder().decode([Int].self, from: Data(array)) == [Int](repeating: 0, count: 5000))
        let map = Dictionary(uniqueKeysWithValues: (0..<3000).map { ("k\($0)", $0) })
        #expect(try CBORDecoder().decode([String: Int].self, from: CBOREncoder().encode(map)) == map)
        let blob = Data((0..<100_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        #expect(try CBORDecoder().decode(Data.self, from: CBOREncoder().encode(blob)) == blob)
    }

    @Test func moderatelyNestedFreeFormContentStillDecodes() throws {
        var value: JSONValue = .string("leaf")
        for level in 0..<32 {
            value = level.isMultiple(of: 2) ? .array([value]) : .object(["k": value])
        }
        #expect(try CBORDecoder().decode(JSONValue.self, from: CBOREncoder().encode(value)) == value)
    }

    // MARK: The nesting limit on both sides, and on a small stack

    enum Shape: CaseIterable { case arrays, objects, mixed }

    /// `levels` arrays and/or maps around a string leaf: CBOR nesting depth `levels`, the leaf one below.
    static func nested(_ levels: Int, _ shape: Shape) -> JSONValue {
        var value: JSONValue = .string("leaf")
        for level in 0..<levels {
            switch shape {
            case .arrays: value = .array([value])
            case .objects: value = .object(["k": value])
            case .mixed: value = level.isMultiple(of: 2) ? .array([value]) : .object(["k": value])
            }
        }
        return value
    }

    /// The same value's bytes written by hand (the encoder refuses past the limit): one-element arrays `0x81` and
    /// one-pair maps `0xa1 "k"`, then the text leaf.
    static func nestedBytes(_ levels: Int, _ shape: Shape) -> [UInt8] {
        var out: [UInt8] = []
        for level in 0..<levels {
            let array: Bool
            switch shape {
            case .arrays: array = true
            case .objects: array = false
            case .mixed: array = (levels - 1 - level).isMultiple(of: 2)
            }
            out += array ? [0x81] : [0xa1, 0x61, 0x6b]
        }
        return out + [0x64] + Array("leaf".utf8)
    }

    @Test func theEncoderRefusesWhatTheDecoderRefuses() throws {
        let limit = CBORValue.maximumNestingDepth
        for shape in Shape.allCases {
            // At the limit: encodes to exactly the hand-written bytes and round-trips.
            let atLimit = Self.nested(limit, shape)
            let bytes = try CBOREncoder().encode(atLimit)
            #expect(Array(bytes) == Self.nestedBytes(limit, shape), "\(shape)")
            #expect(try CBORDecoder().decode(JSONValue.self, from: bytes) == atLimit, "\(shape)")
            // One past: the sender sees an `EncodingError`, where the receiver would have dropped the frame.
            #expect(throws: EncodingError.self, "\(shape)") { try CBOREncoder().encode(Self.nested(limit + 1, shape)) }
            #expect(throws: EncodingError.self, "\(shape)") {
                try CBOREncoder(options: .dataAsByteString).encode(Self.nested(limit + 1, shape))
            }
            // Far past: refused without recursing through the whole value. (Kept to a few hundred levels: releasing a
            // much deeper `JSONValue` recurses per level on the test's own thread.)
            #expect(throws: EncodingError.self, "\(shape)") { try CBOREncoder().encode(Self.nested(300, shape)) }
            // And the decoder agrees on the boundary.
            #expect(throws: CBORParseError.nestingTooDeep, "\(shape)") {
                try CBORDecoder().decode(JSONValue.self, from: Data(Self.nestedBytes(limit + 1, shape)))
            }
        }
        // Inside a typed message, the typed levels count too.
        struct Wrapper: Codable, Equatable { let payload: JSONValue }
        let fits = Wrapper(payload: Self.nested(limit - 1, .objects))
        #expect(try CBORDecoder().decode(Wrapper.self, from: CBOREncoder().encode(fits)) == fits)
        #expect(throws: EncodingError.self) { try CBOREncoder().encode(Wrapper(payload: Self.nested(limit, .objects))) }
    }

    /// Containers made with `nestedUnkeyedContainer`/`nestedContainer` (no `encode` call per level) are held to the
    /// same rule: only arrays and maps count, and a leaf one level below the deepest allowed one is fine.
    @Test func nestedContainersAreHeldToTheSameLimit() throws {
        struct Chain: Encodable {
            let levels: Int
            let keyed: Bool
            func encode(to encoder: Encoder) throws {
                if keyed {
                    enum K: String, CodingKey { case k }
                    var container = encoder.container(keyedBy: K.self)
                    for _ in 1..<levels { container = container.nestedContainer(keyedBy: K.self, forKey: .k) }
                    try container.encode(7, forKey: .k)
                } else {
                    var container = encoder.unkeyedContainer()
                    for _ in 1..<levels { container = container.nestedUnkeyedContainer() }
                    try container.encode(7)
                }
            }
        }
        let limit = CBORValue.maximumNestingDepth
        for keyed in [false, true] {
            let bytes = try CBOREncoder().encode(Chain(levels: limit, keyed: keyed))
            #expect(throws: Never.self) { try CBORValue.parse(Array(bytes)) }
            #expect(throws: EncodingError.self, "keyed \(keyed)") {
                try CBOREncoder().encode(Chain(levels: limit + 1, keyed: keyed))
            }
        }
    }

    final class Outcome: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<JSONValue, any Error>?
        func set(_ result: Result<JSONValue, any Error>) { lock.withLock { value = result } }
        func get() -> Result<JSONValue, any Error>? { lock.withLock { value } }
    }

    /// Decodes on a fresh thread with `stackKiB` of stack, the size of a Darwin secondary or cooperative-pool thread
    /// (512 KiB). The nested `JSONValue` decode is the deepest recursion of a message: a stack overflow here crashes the
    /// test process, which is the failure this test exists to catch.
    static func decodeOnSmallStack(_ bytes: [UInt8], stackKiB: Int = 512) -> Result<JSONValue, any Error>? {
        let outcome = Outcome()
        let done = DispatchSemaphore(value: 0)
        let data = Data(bytes)
        let thread = Thread {
            outcome.set(Result { try CBORDecoder().decode(JSONValue.self, from: data) })
            done.signal()
        }
        thread.stackSize = stackKiB * 1024
        thread.start()
        done.wait()
        return outcome.get()
    }

    @Test func decodingAtTheLimitFitsA512KiBStack() throws {
        let limit = CBORValue.maximumNestingDepth
        for shape in Shape.allCases {
            let atLimit = Self.decodeOnSmallStack(Self.nestedBytes(limit, shape))
            guard case .success(let value) = atLimit else {
                Issue.record("\(shape) at the limit did not decode: \(String(describing: atLimit))"); continue
            }
            #expect(value == Self.nested(limit, shape), "\(shape)")

            let pastLimit = Self.decodeOnSmallStack(Self.nestedBytes(limit + 1, shape))
            guard case .failure(let error) = pastLimit else {
                Issue.record("\(shape) one past the limit decoded"); continue
            }
            #expect(error as? CBORParseError == .nestingTooDeep, "\(shape): \(error)")
        }
    }

    /// A decoding error names the kind of item it could not use and its length, never the item: `JSONValue` probes
    /// three or four types per level with `try?`, and interpolating the item printed its whole subtree at every level.
    @Test func decodingErrorsDescribeTheItemsShapeNotItsContents() throws {
        let blob = Data(repeating: 0x41, count: 10_000)
        let cases: [(Data, String)] = [
            (try CBOREncoder().encode([String](repeating: "secret-ish", count: 1_000)), "array(1000)"),
            (try CBOREncoder().encode(["k": "secret-ish"]), "map(1)"),
            (try CBOREncoder(options: .dataAsByteString).encode(blob), "byte string(10000)"),
            (try CBOREncoder().encode(String(repeating: "x", count: 5_000)), "text string(5000)"),
        ]
        for (bytes, shape) in cases {
            do {
                _ = try CBORDecoder().decode(Bool.self, from: bytes)
                Issue.record("decoded a Bool from \(shape)")
            } catch let DecodingError.typeMismatch(_, context) {
                #expect(context.debugDescription.hasSuffix(shape), "\(context.debugDescription)")
                #expect(context.debugDescription.count < 100, "\(context.debugDescription.count)")
                #expect(!context.debugDescription.contains("secret-ish"))
            }
        }
        // The unkeyed-container mismatch (a map read as an array) too.
        do {
            _ = try CBORDecoder().decode([Int].self, from: CBOREncoder().encode(["k": "secret-ish"]))
            Issue.record("decoded an array from a map")
        } catch let DecodingError.typeMismatch(_, context) {
            #expect(context.debugDescription == "Expected unkeyed container, got map(1)")
        }
    }
}
