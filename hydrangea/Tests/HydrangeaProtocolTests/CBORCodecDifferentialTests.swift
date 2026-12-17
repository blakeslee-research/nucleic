import Foundation
import Testing

@testable import HydrangeaProtocol

/// The proof that OPT-1.1's encoder and decoder (`CBOREncoder`, `CBORDecoder`: one buffer, a slice
/// of the input) changed nothing the wire can see. Every check runs the new codec and the
/// REFERENCE (`CBORReferenceCodec.swift`: the encoder, the decoder and the CBOR tree exactly as they
/// were before, renamed) on the same input and compares:
///
/// - encoding: the bytes, byte for byte, or, when the value cannot be encoded, the error;
/// - decoding: the value (compared through its canonical re-encoding, so `NaN` and dictionary order
///   are no problem) or the error, with its coding path and message;
/// - the inputs the decoder is hostile-tested with: accepted by both or refused by both, with the
///   same `CBORParseError`, in bounded time and memory.
///
/// Sizes: `CBOR_DIFFERENTIAL_CASES` sets the number of generated values in the big generated test
/// (default 100,000: the quick mode); `CBOR_DIFFERENTIAL_FULL=1` raises it to 2,000,000 and the
/// mutated-input count to 400,000. Seeds are fixed, so a failure reproduces; every disagreement
/// names its seed and shard.
@Suite struct CBORCodecDifferentialTests {
    // MARK: Plumbing

    struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func below(_ n: Int) -> Int { n <= 1 ? 0 : Int(next() % UInt64(n)) }
        mutating func chance(_ percent: Int) -> Bool { below(100) < percent }
        mutating func pick<T>(_ items: [T]) -> T { items[below(items.count)] }
    }

    static let full = ProcessInfo.processInfo.environment["CBOR_DIFFERENTIAL_FULL"] == "1"

    static var generatedCases: Int {
        if let s = ProcessInfo.processInfo.environment["CBOR_DIFFERENTIAL_CASES"], let n = Int(s) { return n }
        return full ? 2_000_000 : 100_000
    }

    /// `CBOR_DIFFERENTIAL_MUTATED` sets the number of mutated inputs per mutated test (default 20,000;
    /// 400,000 with `CBOR_DIFFERENTIAL_FULL=1`).
    static var mutatedCases: Int {
        if let s = ProcessInfo.processInfo.environment["CBOR_DIFFERENTIAL_MUTATED"], let n = Int(s) { return n }
        return full ? 400_000 : 20_000
    }

    /// `CBOR_DIFFERENTIAL_SEED` is mixed into every generator's seed: another number, another run.
    static let seedMix: UInt64 = ProcessInfo.processInfo.environment["CBOR_DIFFERENTIAL_SEED"]
        .flatMap { UInt64($0) } ?? 0

    static func seeded(_ base: UInt64) -> UInt64 { base ^ (seedMix &* 0x9E37_79B9_7F4A_7C15) }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    /// An error as text: its kind, its path, its message; never a value (a value can be a megabyte).
    static func describe(_ error: Error) -> String {
        // The reference's messages name its renamed types ("RefCBORDecoder refuses").
        describeRaw(error).replacingOccurrences(of: "RefCBOR", with: "CBOR")
    }

    private static func describeRaw(_ error: Error) -> String {
        switch error {
        case let e as EncodingError:
            if case .invalidValue(_, let c) = e {
                return "EncodingError.invalidValue path=\(c.codingPath.map(\.stringValue)) \(c.debugDescription)"
            }
            return "\(e)"
        default:
            return "\(error)"
        }
    }

    typealias RefOptions = RefCBOREncoder.Options

    static func newEncode<T: Encodable>(
        _ value: T, _ dialect: HydrangeaWireDialect, _ byteStrings: Bool
    ) -> String {
        do {
            let encoder = CBOREncoder(wireDialect: dialect, options: byteStrings ? [.dataAsByteString] : [])
            return "ok " + hex(try encoder.encode(value))
        } catch { return "err " + describe(error) }
    }

    static func refEncode<T: Encodable>(
        _ value: T, _ dialect: HydrangeaWireDialect, _ byteStrings: Bool
    ) -> String {
        do {
            let encoder = RefCBOREncoder(wireDialect: dialect, options: byteStrings ? [.dataAsByteString] : [])
            return "ok " + hex(try encoder.encode(value))
        } catch { return "err " + describe(error) }
    }

    /// What a decode came out as: the value's canonical bytes, or the error.
    static func signature<T: Encodable>(_ body: () throws -> T) -> String {
        do {
            let value = try body()
            if let bytes = try? RefCBOREncoder().encode(value) { return "ok " + hex(bytes) }
            return "ok (not encodable) \(value)"
        } catch { return "err " + describe(error) }
    }

    struct DecodeTarget: Sendable {
        let name: String
        /// Decodes a `Dictionary`, whose bad values are visited in hash order in the reference: two
        /// refusals count as agreeing (acceptance and values are still compared).
        var refusalsAreOrderDependent = false
        let new: @Sendable (Data) -> String
        let ref: @Sendable (Data) -> String
    }

    static func target<T: Codable>(_ type: T.Type, orderDependentRefusals: Bool = false) -> DecodeTarget {
        DecodeTarget(
            name: "\(type)", refusalsAreOrderDependent: orderDependentRefusals,
            new: { d in signature { try CBORDecoder().decode(T.self, from: d) } },
            ref: { d in signature { try RefCBORDecoder().decode(T.self, from: d) } })
    }

    static let looseTargets: [DecodeTarget] = [
        target(JSONValue.self), target(Data.self), target([UInt8].self), target([JSONValue].self),
        target([String: JSONValue].self), target(JSONValue?.self), target(Int8.self), target(UInt64.self),
        target(Int64.self), target(Double.self), target(Float.self), target(String.self), target(Bool.self),
        target([Int].self), target([String: Int].self, orderDependentRefusals: true), target([[UInt8]].self), target([Data?].self),
        target(Wide.self), target(Payload.self), target(Inner.self), target(IntKeyed.self, orderDependentRefusals: true), target([Int?].self),
        target([[String?]].self), target(DecodeProbe.self),
    ]


    /// New against reference on one input. A map decoded into a `Dictionary` visits its keys in hash
    /// order, so when SEVERAL values are bad, which error comes first changes from call to call in the
    /// reference itself: two refused outcomes that differ are asked again (the reference up to twelve
    /// times) before they count as a disagreement.
    static func agree(_ target: DecodeTarget, _ bytes: Data) -> (agree: Bool, new: String, ref: String) {
        let a = target.new(bytes)
        var b = target.ref(bytes)
        if a == b { return (true, a, b) }
        if a.hasPrefix("err"), b.hasPrefix("err") {
            if target.refusalsAreOrderDependent { return (true, a, b) }
            for _ in 0..<12 {
                b = target.ref(bytes)
                if a == b { return (true, a, b) }
            }
        }
        return (false, a, b)
    }

    /// Runs `work(0)` ... `work(shards - 1)` on threads of their own and returns when all are done.
    /// Not on the concurrency pool: a long CPU-bound task there starves every other test of the
    /// process (their timers and awaits stop making progress), as the first version of this suite did.
    static func parallel(_ shards: Int, _ work: @escaping @Sendable (Int) -> Void) async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var remaining: Int
            init(_ n: Int) { remaining = n }
            func finishOne() -> Bool { lock.withLock { remaining -= 1; return remaining == 0 } }
        }
        // At most three threads, whatever the number of shards: the rest of the process has timing
        // tests of its own and a few cores.
        let threads = min(shards, 3)
        let counter = Counter(threads)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            for t in 0..<threads {
                let thread = Thread {
                    for shard in stride(from: t, to: shards, by: threads) { work(shard) }
                    if counter.finishOne() { continuation.resume() }
                }
                thread.qualityOfService = .utility
                thread.stackSize = 8 << 20
                thread.start()
            }
        }
    }

    /// Collects disagreements from concurrent shards.
    final class Findings: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        private(set) var checks = 0
        func add(_ text: String) { lock.withLock { if items.count < 30 { items.append(text) } } }
        func count(_ n: Int = 1) { lock.withLock { checks += n } }
        var all: [String] { lock.withLock { items } }
    }

    // MARK: Synthetic types: every field type the messages use

    struct Inner: Codable {
        var a: Int
        var b: String?
        var c: [Double]
    }

    enum Kind: String, Codable, CaseIterable { case alpha, beta, gamma, a_much_longer_case_name_over_24_bytes }

    enum Payload: Codable {
        case none
        case text(String)
        case pair(Int, Bool)
        case nested(Inner)
        case blob(Data)
        case many([Payload])
    }

    struct Wide: Codable {
        var i8: Int8; var i16: Int16; var i32: Int32; var i64: Int64; var i: Int
        var u8: UInt8; var u16: UInt16; var u32: UInt32; var u64: UInt64; var u: UInt
        var f: Float; var d: Double; var b: Bool
        var s: String; var os: String?; var oi: Int?; var ooi: Int??
        var data: Data; var odata: Data?; var bytes: [UInt8]; var wrapped: CBORByteString
        var ints: [Int]; var strs: [String]; var dict: [String: Int]
        var dictJSON: [String: JSONValue]; var json: JSONValue; var ojson: JSONValue?
        var inner: Inner; var inners: [Inner?]; var kind: Kind; var payloads: [Payload]
        var date: Date; var uuid: UUID; var url: URL
        var datas: [Data]; var byName: [String: Data]
    }

    static let texts: [String] = [
        "", "a", "hello", "héllo", "日本語", "🙂🙃", "e\u{301}", "\u{212A}", "K", "a\0b",
        String(repeating: "x", count: 23), String(repeating: "x", count: 24), String(repeating: "y", count: 25),
        String(repeating: "z", count: 255), String(repeating: "z", count: 256), String(repeating: "é", count: 300),
        "line\nbreak\ttab \"quoted\" \\ slash", "\u{FEFF}bom", "\u{10FFFF}", "\u{FFFD}",
    ]

    static func text(_ rng: inout SplitMix64) -> String {
        if rng.chance(70) { return rng.pick(texts) }
        let n = rng.below(40)
        var s = ""
        for _ in 0..<n {
            switch rng.below(4) {
            case 0: s.unicodeScalars.append(Unicode.Scalar(UInt8(0x20 + rng.below(0x5f))))
            case 1: s.unicodeScalars.append(Unicode.Scalar(UInt32(0xa0 + rng.below(0x700)))!)
            case 2: s.unicodeScalars.append(Unicode.Scalar(UInt32(0x3000 + rng.below(0x3000)))!)
            default: s.unicodeScalars.append(Unicode.Scalar(UInt32(0x1F300 + rng.below(0x300)))!)
            }
        }
        return s
    }

    static func int64(_ rng: inout SplitMix64) -> Int64 {
        switch rng.below(6) {
        case 0: return Int64(rng.below(30)) - 3
        case 1: return rng.pick([0, 23, 24, 255, 256, 65535, 65536, 4_294_967_295, 4_294_967_296, Int64.max, Int64.min, -1, -24, -25, -256, -257, -65536, -65537, -4_294_967_296, -4_294_967_297])
        default: return Int64(bitPattern: rng.next()) >> UInt64(rng.below(60))
        }
    }

    static func double(_ rng: inout SplitMix64) -> Double {
        switch rng.below(5) {
        case 0: return rng.pick([0, -0.0, 1, -1, 1.5, .nan, .infinity, -.infinity, 1e300, -1e300, 5e-324, 2.0e15, 9.99e14, 1e15, 4_503_599_627_370_496])
        case 1: return Double(int64(&rng))
        default: return Double(bitPattern: rng.next())
        }
    }

    static func json(_ rng: inout SplitMix64, depth: Int = 0) -> JSONValue {
        let leaf = depth >= 3 || rng.chance(45)
        if leaf {
            switch rng.below(5) {
            case 0: return .null
            case 1: return .bool(rng.chance(50))
            case 2: return .number(double(&rng))
            case 3: return .number(Double(int64(&rng) % 100_000))
            default: return .string(text(&rng))
            }
        }
        let width = depth == 0 ? 8 : 4
        if rng.chance(50) { return .array((0..<rng.below(width)).map { _ in json(&rng, depth: depth + 1) }) }
        var o: [String: JSONValue] = [:]
        for _ in 0..<rng.below(width) { o[text(&rng)] = json(&rng, depth: depth + 1) }
        return .object(o)
    }

    static func data(_ rng: inout SplitMix64) -> Data {
        let n = rng.pick([0, 0, 1, 2, 5, 23, 24, 25, 100, 255, 256, 300, 2000])
        return Data((0..<n).map { _ in UInt8(truncatingIfNeeded: rng.next()) })
    }

    static func payload(_ rng: inout SplitMix64, depth: Int = 0) -> Payload {
        switch rng.below(depth >= 2 ? 5 : 6) {
        case 0: return .none
        case 1: return .text(text(&rng))
        case 2: return .pair(Int(int64(&rng)), rng.chance(50))
        case 3: return .nested(inner(&rng))
        case 4: return .blob(data(&rng))
        default: return .many((0..<rng.below(5)).map { _ in payload(&rng, depth: depth + 1) })
        }
    }

    static func inner(_ rng: inout SplitMix64) -> Inner {
        Inner(
            a: Int(int64(&rng)), b: rng.chance(50) ? text(&rng) : nil,
            c: (0..<rng.below(5)).map { _ in double(&rng) })
    }

    static func wide(_ rng: inout SplitMix64) -> Wide {
        var dict: [String: Int] = [:]
        for _ in 0..<rng.pick([0, 1, 2, 5, 12, 30, 80]) { dict[text(&rng)] = Int(int64(&rng)) }
        var dictJSON: [String: JSONValue] = [:]
        for _ in 0..<rng.below(6) { dictJSON[text(&rng)] = json(&rng) }
        var byName: [String: Data] = [:]
        for _ in 0..<rng.below(4) { byName[text(&rng)] = data(&rng) }
        let intCount = rng.pick([0, 1, 5, 23, 24, 25, 255, 256, 257, 1000])
        return Wide(
            i8: Int8(truncatingIfNeeded: int64(&rng)), i16: Int16(truncatingIfNeeded: int64(&rng)),
            i32: Int32(truncatingIfNeeded: int64(&rng)), i64: int64(&rng), i: Int(int64(&rng)),
            u8: UInt8(truncatingIfNeeded: rng.next()), u16: UInt16(truncatingIfNeeded: rng.next()),
            u32: UInt32(truncatingIfNeeded: rng.next()), u64: rng.chance(50) ? rng.next() : UInt64(rng.below(300)),
            u: UInt(truncatingIfNeeded: rng.next() >> UInt64(rng.below(60))),
            f: Float(bitPattern: UInt32(truncatingIfNeeded: rng.next())), d: double(&rng), b: rng.chance(50),
            s: text(&rng), os: rng.chance(50) ? text(&rng) : nil, oi: rng.chance(50) ? Int(int64(&rng)) : nil,
            ooi: rng.below(3) == 0 ? .some(nil) : (rng.chance(50) ? .some(.some(Int(int64(&rng)))) : nil),
            data: data(&rng), odata: rng.chance(50) ? data(&rng) : nil,
            bytes: Array(data(&rng)), wrapped: CBORByteString(data(&rng)),
            ints: (0..<intCount).map { _ in Int(int64(&rng)) }, strs: (0..<rng.below(8)).map { _ in text(&rng) },
            dict: dict, dictJSON: dictJSON, json: json(&rng), ojson: rng.chance(50) ? json(&rng) : nil,
            inner: inner(&rng), inners: (0..<rng.below(5)).map { _ in rng.chance(70) ? inner(&rng) : nil },
            kind: rng.pick(Kind.allCases), payloads: (0..<rng.below(5)).map { _ in payload(&rng) },
            date: Date(timeIntervalSinceReferenceDate: double(&rng)), uuid: UUID(),
            url: URL(string: "https://example.com/\(rng.below(1000))?q=\(text(&rng).count)")!,
            datas: (0..<rng.below(4)).map { _ in data(&rng) }, byName: byName)
    }

    // MARK: Values whose containers are used in every order a Codable may

    struct K: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(_ s: String) { stringValue = s }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    /// A value whose `encode(to:)` is any closure: the tests write the odd ones inline.
    struct Custom: Encodable {
        let body: (Encoder) throws -> Void
        func encode(to encoder: Encoder) throws { try body(encoder) }
    }

    final class Box: @unchecked Sendable {
        var keyed: KeyedEncodingContainer<K>?
        var unkeyed: UnkeyedEncodingContainer?
    }

    static func customValues() -> [(String, Custom)] {
        var out: [(String, Custom)] = []
        func add(_ name: String, _ body: @escaping (Encoder) throws -> Void) {
            out.append((name, Custom(body: body)))
        }
        add("empty") { _ in }
        add("null leaf") { e in var c = e.singleValueContainer(); try c.encodeNil() }
        add("single value, twice (last wins)") { e in
            var c = e.singleValueContainer(); try c.encode(1); try c.encode("two")
        }
        add("single value, then a keyed container") { e in
            var s = e.singleValueContainer(); try s.encode(1)
            var c = e.container(keyedBy: K.self); try c.encode(2, forKey: K("k"))
        }
        add("keyed, then unkeyed (replaces)") { e in
            var c = e.container(keyedBy: K.self); try c.encode(2, forKey: K("k"))
            var u = e.unkeyedContainer(); try u.encode(5)
        }
        add("keyed twice, same map") { e in
            var a = e.container(keyedBy: K.self); try a.encode(1, forKey: K("a"))
            var b = e.container(keyedBy: K.self); try b.encode(2, forKey: K("b"))
            try a.encode(3, forKey: K("c"))
        }
        add("unkeyed twice, same array") { e in
            var a = e.unkeyedContainer(); try a.encode(1)
            var b = e.unkeyedContainer(); try b.encode(2); try a.encode(3)
        }
        add("keys out of order, with a duplicate (last wins)") { e in
            var c = e.container(keyedBy: K.self)
            try c.encode("z", forKey: K("zz")); try c.encode(1, forKey: K("a")); try c.encode(2, forKey: K("zz"))
            try c.encode([1, 2, 3], forKey: K("a")); try c.encode(true, forKey: K("mm"))
        }
        add("keys of every length class") { e in
            var c = e.container(keyedBy: K.self)
            for n in [300, 24, 23, 1, 0, 255, 256, 25, 2, 70] {
                try c.encode(n, forKey: K(String(repeating: "k", count: n)))
            }
        }
        add("non-ASCII keys, unsorted") { e in
            var c = e.container(keyedBy: K.self)
            for k in ["é", "z", "日本", "a", "ä", "é2", "😀", "b"] { try c.encode(k, forKey: K(k)) }
        }
        add("canonically equivalent keys (one key by String equality)") { e in
            var c = e.container(keyedBy: K.self)
            try c.encode(1, forKey: K("\u{e9}")); try c.encode(2, forKey: K("e\u{301}")); try c.encode(3, forKey: K("x"))
        }
        add("Kelvin sign and K") { e in
            var c = e.container(keyedBy: K.self)
            try c.encode("kelvin", forKey: K("\u{212A}")); try c.encode("K", forKey: K("K")); try c.encode(0, forKey: K("a"))
        }
        add("300 keys (map head of two bytes), reverse order") { e in
            var c = e.container(keyedBy: K.self)
            for i in (0..<300).reversed() { try c.encode(i, forKey: K("key\(i)")) }
        }
        add("array of 65,600 integers (head of five bytes)") { e in
            var u = e.unkeyedContainer()
            for i in 0..<65_600 { try u.encode(i % 300) }
        }
        add("nested containers, filled in order") { e in
            var c = e.container(keyedBy: K.self)
            var a = c.nestedContainer(keyedBy: K.self, forKey: K("a"))
            try a.encode(1, forKey: K("y")); try a.encode(2, forKey: K("x"))
            var l = c.nestedUnkeyedContainer(forKey: K("list"))
            try l.encode("one"); var inner = l.nestedContainer(keyedBy: K.self); try inner.encode(true, forKey: K("t"))
            try l.encode(3)
            try c.encode("after", forKey: K("b"))
        }
        add("nested container left empty") { e in
            var c = e.container(keyedBy: K.self)
            _ = c.nestedContainer(keyedBy: K.self, forKey: K("p"))
            try c.encode(1, forKey: K("q"))
        }
        add("interleaved nested containers (fallback)") { e in
            var c = e.container(keyedBy: K.self)
            var a = c.nestedContainer(keyedBy: K.self, forKey: K("a"))
            try c.encode(1, forKey: K("z"))
            try a.encode(2, forKey: K("x"))
        }
        add("two nested containers, filled after both exist (fallback)") { e in
            var c = e.container(keyedBy: K.self)
            var a = c.nestedContainer(keyedBy: K.self, forKey: K("a"))
            var b = c.nestedUnkeyedContainer(forKey: K("b"))
            try b.encode(1); try a.encode(2, forKey: K("x")); try b.encode(3)
        }
        add("nested container replaced by a value under its key") { e in
            var c = e.container(keyedBy: K.self)
            var a = c.nestedContainer(keyedBy: K.self, forKey: K("a"))
            try a.encode(1, forKey: K("x"))
            try c.encode("replaced", forKey: K("a"))
        }
        add("superEncoder (dropped)") { e in
            var c = e.container(keyedBy: K.self)
            try c.encode(1, forKey: K("a"))
            let s = c.superEncoder(forKey: K("sup"))
            var sc = s.singleValueContainer(); try sc.encode("lost")
            try c.encode(2, forKey: K("b"))
        }
        add("unkeyed superEncoder") { e in
            var u = e.unkeyedContainer(); try u.encode(1)
            let s = u.superEncoder(); var sc = s.singleValueContainer(); try sc.encode("x")
            try u.encode(2)
        }
        add("a child that swallows its failure with try?") { e in
            var c = e.container(keyedBy: K.self)
            try c.encode(1, forKey: K("a"))
            _ = try? c.encode(Custom { enc in
                var inner = enc.container(keyedBy: K.self); try inner.encode(1, forKey: K("half"))
                throw CocoaError(.fileNoSuchFile)
            }, forKey: K("failing"))
            try c.encode(2, forKey: K("b"))
        }
        add("a failure that propagates") { e in
            var c = e.container(keyedBy: K.self)
            try c.encode(1, forKey: K("a"))
            throw CocoaError(.fileNoSuchFile)
        }
        add("a container kept after its encoder returned (fallback)") { e in
            let box = Box()
            var u = e.unkeyedContainer()
            try u.encode(Custom { enc in box.keyed = enc.container(keyedBy: K.self) })
            try box.keyed!.encode("late", forKey: K("late"))
            try u.encode(9)
        }
        add("super-class style: a subclass container, then the base on the same encoder") { e in
            var c = e.container(keyedBy: K.self)
            try c.encode("sub", forKey: K("sub"))
            var base = e.container(keyedBy: K.self)
            try base.encode("base", forKey: K("base"))
        }
        add("codingPath and userInfo reads do not change the bytes") { e in
            var c = e.container(keyedBy: K.self)
            try c.encode(e.codingPath.count, forKey: K("path"))
            try c.encode(e.userInfo[.hydrangeaWireDialect] != nil, forKey: K("info"))
            try c.encode(Custom { child in
                var cc = child.singleValueContainer()
                try cc.encode(child.codingPath.map(\.stringValue).joined(separator: "/"))
            }, forKey: K("nested"))
        }
        add("Data in every spelling") { e in
            var c = e.container(keyedBy: K.self)
            try c.encode(Data([1, 2, 3, 24, 255]), forKey: K("generic"))
            try Data([4, 5]).encode(to: c.superEncoder(forKey: K("forwarded")))
            try c.encode(CBORByteString(Data([6])), forKey: K("wrapped"))
            try c.encode([UInt8]([7, 30]), forKey: K("array"))
            try c.encode(Optional(Data([8, 100])), forKey: K("optional"))
        }
        add("a leaf nested 66 deep (past the limit, but a leaf)") { e in
            var u = e.unkeyedContainer()
            for _ in 0..<64 { u = u.nestedUnkeyedContainer() }
            try u.encode(Optional(5))
            try u.encode("leaf")
        }
        return out
    }

    // MARK: Decodable paths that go around the fast paths

    /// `[Int: String]` (an array of alternating keys and values on the wire), as a sorted list so that two
    /// decodes of one input compare equal whatever the dictionaries' iteration order.
    struct IntKeyed: Codable {
        var pairs: [[String]]
        init(from decoder: Decoder) throws {
            let d = try [Int: String](from: decoder)
            pairs = d.sorted { $0.key < $1.key }.map { ["\($0.key)", $0.value] }
        }
        func encode(to encoder: Encoder) throws { try pairs.encode(to: encoder) }
    }

    /// A `Decodable` that touches every container API in every way (custom `init(from:)`, a single value,
    /// nested keyed and unkeyed containers, `superDecoder`, `decodeIfPresent`/`decodeNil`/`contains` on
    /// missing and null keys, `allKeys`, failures swallowed with `try?` and the container carried on) and
    /// writes down what it saw, errors included. Two decoders that agree on this agree on the API.
    struct DecodeProbe: Codable {
        var log: [String]

        func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            try c.encode(log)
        }

        static func note<T>(_ label: String, _ body: () throws -> T) -> String {
            do { return "\(label)=\(try body())" } catch { return "\(label)!\(CBORCodecDifferentialTests.describe(error))" }
        }

        static let names = ["a", "b", "c", "n", "list", "map", "opt", "missing", "dup", "é", "e\u{301}", "K", "\u{212A}", ""]

        static func walkUnkeyed(_ u: inout UnkeyedDecodingContainer, _ log: inout [String], depth: Int) {
            log.append("unkeyed count=\(u.count as Any) path=\(u.codingPath.map(\.stringValue))")
            var steps = 0
            while !u.isAtEnd, steps < 40 {
                steps += 1
                switch steps % 6 {
                case 0: log.append(note("nil") { try u.decodeNil() })
                case 1: log.append(note("int") { try u.decode(Int.self) })
                case 2: log.append(note("str") { try u.decode(String.self) })
                case 3:
                    log.append(note("json") { try u.decode(JSONValue.self).canonicalString() })
                case 4:
                    if depth < 2 {
                        do {
                            var nested = try u.nestedUnkeyedContainer()
                            walkUnkeyed(&nested, &log, depth: depth + 1)
                        } catch { log.append("nestedUnkeyed!\(CBORCodecDifferentialTests.describe(error))") }
                    } else { log.append(note("u8") { try u.decode(UInt8.self) }) }
                default:
                    if depth < 2 {
                        do {
                            let nested = try u.nestedContainer(keyedBy: K.self)
                            log.append("nestedKeyed all=\(nested.allKeys.map(\.stringValue).sorted())")
                        } catch { log.append("nestedKeyed!\(CBORCodecDifferentialTests.describe(error))") }
                    } else { log.append(note("dbl") { try u.decode(Double.self) }) }
                }
            }
            log.append("unkeyed end index=\(u.currentIndex) atEnd=\(u.isAtEnd)")
            log.append(note("past end") { try u.decode(Int.self) })
            log.append(note("nil at end") { try u.decodeNil() })
        }

        init(from decoder: Decoder) throws {
            var log: [String] = []
            log.append("path=\(decoder.codingPath.map(\.stringValue)) info=\(decoder.userInfo.count)")
            if let keyed = try? decoder.container(keyedBy: K.self) {
                log.append("keyed all=\(keyed.allKeys.map(\.stringValue).sorted()) path=\(keyed.codingPath.map(\.stringValue))")
                for name in Self.names {
                    let k = K(name)
                    log.append("[\(name)] contains=\(keyed.contains(k))")
                    log.append(Self.note("[\(name)] decodeNil") { try keyed.decodeNil(forKey: k) })
                    log.append(Self.note("[\(name)] json") { try keyed.decode(JSONValue.self, forKey: k).canonicalString() })
                    log.append(Self.note("[\(name)] ifPresent int") { try keyed.decodeIfPresent(Int.self, forKey: k) as Any })
                    log.append(Self.note("[\(name)] ifPresent str") { try keyed.decodeIfPresent(String.self, forKey: k) as Any })
                    log.append(Self.note("[\(name)] ifPresent json") { try keyed.decodeIfPresent(JSONValue.self, forKey: k)?.canonicalString() as Any })
                    log.append(Self.note("[\(name)] bool") { try keyed.decode(Bool.self, forKey: k) })
                    log.append(Self.note("[\(name)] u8") { try keyed.decode(UInt8.self, forKey: k) })
                    log.append(Self.note("[\(name)] i64") { try keyed.decode(Int64.self, forKey: k) })
                    log.append(Self.note("[\(name)] float") { try keyed.decode(Float.self, forKey: k) })
                    log.append(Self.note("[\(name)] data") { try keyed.decode(Data.self, forKey: k).count })
                    log.append(Self.note("[\(name)] bytes") { try keyed.decode([UInt8].self, forKey: k).count })
                    do {
                        let nested = try keyed.nestedContainer(keyedBy: K.self, forKey: k)
                        log.append("[\(name)] nestedKeyed all=\(nested.allKeys.map(\.stringValue).sorted()) path=\(nested.codingPath.map(\.stringValue))")
                        log.append(Self.note("[\(name)] nested a") { try nested.decode(Int.self, forKey: K("a")) })
                    } catch { log.append("[\(name)] nestedKeyed!\(CBORCodecDifferentialTests.describe(error))") }
                    do {
                        var nested = try keyed.nestedUnkeyedContainer(forKey: k)
                        Self.walkUnkeyed(&nested, &log, depth: 1)
                    } catch { log.append("[\(name)] nestedUnkeyed!\(CBORCodecDifferentialTests.describe(error))") }
                    log.append(Self.note("[\(name)] superDecoder(forKey)") { try JSONValue(from: try keyed.superDecoder(forKey: k)).canonicalString() })
                }
                log.append(Self.note("superDecoder") { try JSONValue(from: try keyed.superDecoder()).canonicalString() })
            } else if var u = try? decoder.unkeyedContainer() {
                Self.walkUnkeyed(&u, &log, depth: 0)
                log.append(Self.note("superDecoder") { try (try? decoder.unkeyedContainer())?.count as Any })
            } else if let s = try? decoder.singleValueContainer() {
                log.append("single nil=\(s.decodeNil()) path=\(s.codingPath.map(\.stringValue))")
                log.append(Self.note("bool") { try s.decode(Bool.self) })
                log.append(Self.note("str") { try s.decode(String.self) })
                log.append(Self.note("int") { try s.decode(Int.self) })
                log.append(Self.note("i8") { try s.decode(Int8.self) })
                log.append(Self.note("u64") { try s.decode(UInt64.self) })
                log.append(Self.note("dbl") { try s.decode(Double.self) })
                log.append(Self.note("flt") { try s.decode(Float.self) })
                log.append(Self.note("data") { try s.decode(Data.self).count })
                log.append(Self.note("bytes") { try s.decode([UInt8].self).count })
                log.append(Self.note("json") { try s.decode(JSONValue.self).canonicalString() })
                log.append(Self.note("opt") { try s.decode(Int?.self) as Any })
            } else {
                log.append("no container")
            }
            self.log = log
        }
    }

    /// JSON trees whose maps carry the keys the probe asks for, in every type it asks for them.
    static func probeInput(_ rng: inout SplitMix64, depth: Int = 0) -> JSONValue {
        func leaf() -> JSONValue {
            switch rng.below(8) {
            case 0: return .null
            case 1: return .bool(rng.chance(50))
            case 2: return .number(Double(rng.below(300)) - 20)
            case 3: return .number(rng.pick([1.5, 1e300, -0.0, 4_294_967_296, 256]))
            case 4: return .string(rng.pick(["x", "", "héllo"]))
            case 5: return .array((0..<rng.below(5)).map { _ in .number(Double(rng.below(300))) })
            default: return .number(Double(rng.below(20)))
            }
        }
        if depth >= 2 || rng.chance(30) { return leaf() }
        if rng.chance(35) { return .array((0..<rng.below(8)).map { _ in probeInput(&rng, depth: depth + 1) }) }
        var o: [String: JSONValue] = [:]
        for name in DecodeProbe.names where rng.chance(55) { o[name] = probeInput(&rng, depth: depth + 1) }
        return .object(o)
    }

    @Test func everyDecodableApiReadsTheSame() async {
        let findings = Findings()
        await Self.parallel(4) { shard in
                    var rng = SplitMix64(state: Self.seeded(0xA11_0001 &+ UInt64(shard) &* 6_700_417))
                    let probe = Self.target(DecodeProbe.self)
                    for _ in 0..<max(Self.mutatedCases / 100, 100) {
                        let input = Self.probeInput(&rng)
                        guard var bytes = try? RefCBOREncoder().encode(input) else { continue }
                        for round in 0..<6 {
                            if round > 0 { bytes = Data(Self.mutate(Array(bytes), &rng)) }
                            let r = Self.agree(probe, bytes)
                            findings.count()
                            if !r.agree {
                                findings.add("probe shard \(shard) round \(round): \(r.new.prefix(300)) vs \(r.ref.prefix(300)) input \(Self.hex(bytes).prefix(160))")
                            }
                        }
                    }
        }
        #expect(findings.all.isEmpty, "\(findings.all)")
        #expect(findings.checks > 500)
    }

    // MARK: Encoding tests

    /// The shapes only the tree encoder can write: containers used out of order, kept past their
    /// encoder, or `superEncoder`. Everything else must take the one-pass route.
    static let treeOnly: Set<String> = [
        "interleaved nested containers (fallback)", "two nested containers, filled after both exist (fallback)",
        "superEncoder (dropped)", "unkeyed superEncoder", "a container kept after its encoder returned (fallback)",
        "Data in every spelling", "single value, twice (last wins)", "single value, then a keyed container",
        "keyed, then unkeyed (replaces)",
    ]

    @Test func theCustomShapesTakeTheRouteTheyShould() {
        var routes = 0
        for (name, value) in Self.customValues() {
            let onePass: Bool
            do { onePass = try CBOREncoder().encodeStreaming(value) != nil } catch { continue }
            routes += 1
            #expect(onePass == !Self.treeOnly.contains(name), "\(name): took the \(onePass ? "one pass" : "tree") route")
        }
        #expect(routes >= 25)
    }

    @Test func theCustomShapesEncodeAsTheyDid() {
        for (name, value) in Self.customValues() {
            for dialect in HydrangeaWireDialect.allCases {
                for byteStrings in [false, true] {
                    let new = Self.newEncode(value, dialect, byteStrings)
                    let ref = Self.refEncode(value, dialect, byteStrings)
                    #expect(new == ref, "\(name) v\(dialect.rawValue) byteStrings=\(byteStrings): new \(new.prefix(200)) ref \(ref.prefix(200))")
                }
            }
        }
    }

    @Test func nestingAtAndPastTheLimitIsTheSame() {
        func arrays(_ levels: Int) -> Custom {
            Custom { e in
                var u = e.unkeyedContainer()
                for _ in 1..<levels { u = u.nestedUnkeyedContainer() }
            }
        }
        func maps(_ levels: Int) -> Custom {
            Custom { e in
                var c = e.container(keyedBy: K.self)
                for _ in 1..<levels { c = c.nestedContainer(keyedBy: K.self, forKey: K("k")) }
            }
        }
        func generic(_ levels: Int) -> Custom {
            Custom { e in
                if levels <= 1 { var s = e.singleValueContainer(); try s.encode("leaf"); return }
                var c = e.container(keyedBy: K.self)
                try c.encode(generic(levels - 1), forKey: K("c"))
            }
        }
        func genericArray(_ levels: Int, _ leaf: Bool) -> Custom {
            Custom { e in
                if levels <= 1 { var s = e.singleValueContainer(); try leaf ? s.encode(Optional(7)) : s.encodeNil(); return }
                var u = e.unkeyedContainer()
                try u.encode(genericArray(levels - 1, leaf))
            }
        }
        for levels in [1, 2, 63, 64, 65, 66, 67, 100] {
            for value in [arrays(levels), maps(levels), generic(levels), genericArray(levels, true), genericArray(levels, false)] {
                for byteStrings in [false, true] {
                    #expect(
                        Self.newEncode(value, .v1, byteStrings) == Self.refEncode(value, .v1, byteStrings),
                        "levels \(levels)")
                }
            }
        }
        for depth in [1, 30, 47, 48, 49, 62, 63, 64, 65, 66, 100] {
            var json: JSONValue = .string("leaf")
            var mixed: JSONValue = .string("leaf")
            for level in 0..<depth {
                json = .array([json])
                mixed = level.isMultiple(of: 2) ? .array([mixed, .number(1)]) : .object(["k": mixed, "a": .null])
            }
            #expect(Self.newEncode(json, .v1, false) == Self.refEncode(json, .v1, false), "json arrays \(depth)")
            #expect(Self.newEncode(mixed, .v2, true) == Self.refEncode(mixed, .v2, true), "json mixed \(depth)")
            let wrapped = Custom { e in
                var u = e.unkeyedContainer()
                for _ in 0..<depth { u = u.nestedUnkeyedContainer() }
                try u.encode(Data([1, 2, 3]))
                try u.encode([UInt8]([4]))
                try u.encode(mixed)
            }
            #expect(Self.newEncode(wrapped, .v1, false) == Self.refEncode(wrapped, .v1, false), "data below \(depth)")
        }
    }

    @Test func everyGeneratedWideValueEncodesTheSame() async {
        let findings = Findings()
        let cases = max(Self.generatedCases / 50, 200)
        let shards = 8
        await Self.parallel(shards) { shard in
                    var rng = SplitMix64(state: Self.seeded(0xC0DEC_0001 &+ UInt64(shard) &* 7919))
                    for n in 0..<(cases / shards) {
                        let value = Self.wide(&rng)
                        let dialect: HydrangeaWireDialect = n % 3 == 0 ? .v2 : .v1
                        let byteStrings = n % 2 == 0
                        let new = Self.newEncode(value, dialect, byteStrings)
                        let ref = Self.refEncode(value, dialect, byteStrings)
                        findings.count()
                        if new != ref { findings.add("wide encode shard \(shard) case \(n): \(new.prefix(120)) vs \(ref.prefix(120))"); continue }
                        // And the bytes read back to the same value through both decoders.
                        let bytes = Data(diffHex: String(new.dropFirst(3)))
                        let r = Self.agree(Self.target(Wide.self), bytes)
                        findings.count()
                        if !r.agree { findings.add("wide decode shard \(shard) case \(n): \(r.new.prefix(120)) vs \(r.ref.prefix(120))") }
                    }
        }
        #expect(findings.all.isEmpty, "\(findings.all)")
        #expect(findings.checks >= 2 * cases / 2)
    }

    // MARK: Large entries in maps that need sorting

    struct BigMiddle: Codable { var z: Int; var payload: Data; var a: Int; var mid: String }
    struct BigFirst: Codable { var payload: Data; var z: Int; var a: String }
    struct BigLast: Codable { var z: Int; var a: Int; var payload: Data }
    struct BigTwo: Codable { var s1: String; var k: Int; var s2: String; var bytes: [UInt8]; var a: Int }
    struct BigNested: Codable { var tail: Int; var inner: BigMiddle; var head: String; var list: [BigFirst] }

    /// A payload makes one entry of a map most of its bytes. The encoder moves such an entry once, in
    /// place; the maps here put it first, in the middle and last in the order it is written, so that it
    /// has to move left, right and not at all, with small entries before and after it.
    @Test func aLargeEntryInAMapThatNeedsSortingIsPlacedAsBefore() {
        var rng = SplitMix64(state: Self.seeded(0xB16_0001))
        for size in [4095, 4096, 4097, 9000, 70_000] {
            func payload() -> Data { Data((0..<size).map { _ in UInt8(truncatingIfNeeded: rng.next()) }) }
            let middle = BigMiddle(z: 1, payload: payload(), a: 2, mid: "middle")
            let values: [(String, any Encodable)] = [
                ("middle", middle),
                ("first", BigFirst(payload: payload(), z: 7, a: "tail")),
                ("last", BigLast(z: 7, a: 8, payload: payload())),
                ("two", BigTwo(s1: String(repeating: "é", count: size), k: 5, s2: String(repeating: "y", count: size), bytes: Array(payload()), a: 1)),
                ("nested", BigNested(tail: 3, inner: middle, head: "h", list: [BigFirst(payload: payload(), z: 1, a: "x"), BigFirst(payload: payload(), z: 2, a: "y")])),
            ]
            for (name, value) in values {
                for dialect in HydrangeaWireDialect.allCases {
                    for byteStrings in [false, true] {
                        func encodeBoth<T: Encodable>(_ v: T) -> (String, String) {
                            (Self.newEncode(v, dialect, byteStrings), Self.refEncode(v, dialect, byteStrings))
                        }
                        let (a, b) = encodeBoth(value)
                        #expect(a == b, "\(name) \(size) v\(dialect.rawValue) byteStrings=\(byteStrings)")
                    }
                }
            }
        }
    }

    // MARK: Decoding tests

    /// Bytes the decoder is tried on: the encodings of generated values in both forms.
    static func seeds(_ rng: inout SplitMix64, count: Int) -> [Data] {
        var out: [Data] = []
        for i in 0..<count {
            let w = wide(&rng)
            if let d = try? RefCBOREncoder(options: i % 2 == 0 ? [.dataAsByteString] : []).encode(w) { out.append(d) }
            if let d = try? RefCBOREncoder().encode(json(&rng)) { out.append(d) }
        }
        return out
    }

    @Test func generatedValuesDecodeTheSame() async {
        let findings = Findings()
        await Self.parallel(4) { shard in
                    var rng = SplitMix64(state: Self.seeded(0xDEC0DE_0001 &+ UInt64(shard) &* 104_729))
                    for bytes in Self.seeds(&rng, count: max(Self.generatedCases / 400, 50)) {
                        for t in Self.looseTargets {
                            let r = Self.agree(t, bytes)
                            findings.count()
                            if !r.agree { findings.add("decode \(t.name) shard \(shard): \(r.new.prefix(160)) vs \(r.ref.prefix(160)) input \(Self.hex(bytes).prefix(120))") }
                        }
                    }
        }
        #expect(findings.all.isEmpty, "\(findings.all)")
    }

    // MARK: Maps with repeated, odd and canonically equivalent keys

    /// Maps written by hand: the same key twice (the later pair wins), a key spelled two ways that
    /// `String` equality calls one, keys that are not text (ignored), an empty key, and maps with
    /// more entries than `ContainerNode.scanLimit` (a table instead of a scan), with the repeat late.
    static func oddMaps() -> [Data] {
        func text(_ s: String) -> [UInt8] {
            let u = Array(s.utf8)
            return (u.count < 24 ? [0x60 | UInt8(u.count)] : [0x78, UInt8(u.count)]) + u
        }
        func map(_ pairs: [[UInt8]]) -> [UInt8] {
            (pairs.count < 24 ? [0xa0 | UInt8(pairs.count)] : [0xb8, UInt8(pairs.count)]) + Array(pairs.joined())
        }
        var out: [[UInt8]] = [
            map([text("a") + [1], text("a") + [2]]),
            map([text("a") + [1], text("b") + [2], text("a") + [3]]),
            map([[0x01, 0x01], text("a") + [2]]),
            map([[0xf6, 0x01], text("a") + [2], [0x41, 0x61, 0x03]]),
            map([text("\u{e9}") + [1], text("e\u{301}") + [2]]),
            map([text("e\u{301}") + [1], text("\u{e9}") + [2], text("a") + [9]]),
            map([text("K") + [1], text("\u{212A}") + [2]]),
            map([text("\u{212A}") + [1], text("K") + [2]]),
            map([text("") + [1], text("") + [2]]),
            map([text("a") + [0xf6], text("a") + [0xf7], text("b") + [0xf6]]),
            map([text("a") + text("x"), text("a") + [0x80], text("a") + [0xa0]]),
            map([text("a") + map([text("a") + [1], text("a") + [2]]), text("a") + map([text("b") + [3]])]),
        ]
        // 18 and 40 entries, a key repeated at the end, and a canonically equivalent pair among them.
        for n in [18, 40] {
            var pairs = (0..<n).map { text("k\($0)") + [UInt8($0)] }
            pairs.append(text("k3") + [0x18, 99])
            pairs.append(text("\u{e9}") + [1])
            pairs.append(text("e\u{301}") + [2])
            out.append(map(pairs))
            out.append(map(pairs.reversed()))
        }
        // The probe's own key names, all of them, twice, in two orders.
        let names = DecodeProbe.names
        out.append(map(names.map { text($0) + [1] } + names.reversed().map { text($0) + [2] }))
        return out.map { Data($0) }
    }

    @Test func repeatedAndOddKeysDecodeAlike() {
        let targets = Self.looseTargets + [Self.target(KeyedPair.self)]
        var checked = 0
        for bytes in Self.oddMaps() {
            for t in targets {
                let r = Self.agree(t, bytes)
                checked += 1
                #expect(r.agree, "\(t.name): \(r.new.prefix(200)) vs \(r.ref.prefix(200)) input \(Self.hex(bytes).prefix(120))")
            }
        }
        #expect(checked > 200)
    }

    /// Two fields read by key, one optional, the order a synthesized `init(from:)` reads them.
    struct KeyedPair: Codable {
        var a: Int?
        var b: String?
        var k3: Int?
        var `é`: Int?
        var K: Int?
        enum CodingKeys: String, CodingKey { case a, b, k3, `é`, K }
    }

    // MARK: Mutated inputs

    static let interesting: [UInt8] = [
        0x00, 0x17, 0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x1f, 0x20, 0x37, 0x38, 0x3b, 0x40, 0x41, 0x57, 0x58, 0x5a, 0x5b, 0x5f,
        0x60, 0x61, 0x78, 0x7a, 0x7b, 0x7f, 0x80, 0x81, 0x82, 0x97, 0x98, 0x9a, 0x9b, 0x9f, 0xa0, 0xa1, 0xb8, 0xba, 0xbb, 0xbf,
        0xc0, 0xc1, 0xd8, 0xe0, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8, 0xf9, 0xfa, 0xfb, 0xfc, 0xff, 0x7e, 0x7c, 0x80, 0xc3, 0xa9, 0xed,
    ]

    static func mutate(_ seed: [UInt8], _ rng: inout SplitMix64) -> [UInt8] {
        var bytes = seed
        for _ in 0..<(1 + rng.below(4)) {
            if bytes.isEmpty { bytes.append(rng.pick(interesting)); continue }
            let at = rng.below(bytes.count)
            switch rng.below(11) {
            case 0: bytes[at] ^= UInt8(1) << UInt8(rng.below(8))
            case 1: bytes[at] = UInt8(truncatingIfNeeded: rng.next())
            case 2: bytes[at] = rng.pick(interesting)
            case 3: bytes.removeSubrange(at...)
            case 4: bytes.insert(rng.pick(interesting), at: at)
            case 5: bytes.remove(at: at)
            case 6:
                // A length field edit: a head of a random major type with a 1, 2, 4 or 8 byte length.
                let major = UInt8(2 + rng.below(4)) << 5
                let info = UInt8(24 + rng.below(4))
                var head: [UInt8] = [major | info]
                for _ in 0..<(1 << Int(info - 24)) { head.append(rng.chance(50) ? 0xff : UInt8(truncatingIfNeeded: rng.next())) }
                bytes.replaceSubrange(at..<min(at + 1, bytes.count), with: head)
            case 7:
                // Deep nesting in front of the item or at it.
                let n = rng.pick([1, 10, 62, 63, 64, 65, 66, 100, 1000])
                let opener = rng.pick([[UInt8(0x81)], [0xa1, 0x61, 0x6b], [0x9f], [0xc0]])
                var wrap: [UInt8] = []
                for _ in 0..<n { wrap += opener }
                bytes.insert(contentsOf: wrap, at: rng.chance(50) ? 0 : at)
            case 8:
                // A huge declared count or length at an item.
                let head: [UInt8] = rng.pick([
                    [0x5b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff], [0x9b, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff],
                    [0xbb, 0x40, 0, 0, 0, 0, 0, 0, 0], [0x7a, 0xff, 0xff, 0xff, 0xff], [0x9a, 0x80, 0, 0, 0],
                    [0x5b, 0x40, 0, 0, 0, 0, 0, 0, 0], [0x9b, 0, 0, 1, 0, 0, 0, 0, 0],
                ])
                bytes.replaceSubrange(at..<min(at + 1, bytes.count), with: head)
            case 9:
                let n = min(bytes.count - at, 1 + rng.below(40))
                bytes.insert(contentsOf: bytes[at..<(at + n)], at: at)
            default:
                bytes.append(contentsOf: [rng.pick(interesting)])
            }
        }
        return bytes
    }

    /// Resident set high-water mark in bytes.
    static func peakResident() -> Int {
        var usage = rusage()
        #if os(Linux)
        getrusage(RUSAGE_SELF.rawValue, &usage)
        #else
        getrusage(RUSAGE_SELF, &usage)
        #endif
        #if canImport(Darwin)
        return usage.ru_maxrss
        #else
        return usage.ru_maxrss * 1024
        #endif
    }

    final class Worst: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var seconds = 0.0
        private(set) var input = ""
        func note(_ s: Double, _ input: String) { lock.withLock { if s > seconds { seconds = s; self.input = input } } }
    }

    static func mutatedAgreement(seeds: [[UInt8]], targets: [DecodeTarget], cases: Int, name: String) async {
        let findings = Findings()
        let worst = Worst()
        let before = peakResident()
        let shards = 6
        await Self.parallel(shards) { shard in
                    var rng = SplitMix64(state: Self.seeded(0xFEED_0001 &+ UInt64(shard) &* 15_485_863))
                    for _ in 0..<(cases / shards) {
                        let bytes = Data(Self.mutate(rng.pick(seeds), &rng))
                        let t = rng.pick(targets)
                        let start = Date()
                        let r = Self.agree(t, bytes)
                        let spent = Date().timeIntervalSince(start)
                        worst.note(spent, "\(t.name) \(Self.hex(bytes).prefix(80))")
                        findings.count()
                        if !r.agree {
                            findings.add("\(name) \(t.name) shard \(shard): new \(r.new.prefix(200)) ref \(r.ref.prefix(200)) input \(Self.hex(bytes).prefix(160))")
                        }
                    }
        }
        #expect(findings.all.isEmpty, "\(findings.all)")
        #expect(findings.checks >= cases - shards)
        // The ceilings: no single decode takes seconds, and the whole run does not balloon memory
        // (the reference allocates in proportion to the input too; this is a runaway bound).
        #expect(worst.seconds < 10, "slowest decode \(worst.seconds) s: \(worst.input)")
        #expect(peakResident() - before < 1_500_000_000, "peak resident grew by \(peakResident() - before) bytes")
    }

    @Test func mutatedGeneratedBytesAreAcceptedAndRefusedAlike() async {
        var rng = SplitMix64(state: Self.seeded(0x5EED_0001))
        let seeds = Self.seeds(&rng, count: 30).filter { $0.count < 6000 }.map { Array($0) }
        await Self.mutatedAgreement(seeds: seeds, targets: Self.looseTargets, cases: Self.mutatedCases, name: "mutated")
    }

    /// Items that no decoder may accept as anything, and whose refusal is the same error in both.
    static let hostile: [[UInt8]] = [
        [], [0x18], [0x19, 0x01], [0x1a, 0, 0], [0x1b, 0, 0, 0, 0, 0, 0, 0], [0x38], [0x58], [0x42, 0x00], [0x63, 0x61, 0x62],
        [0x82, 0x00], [0xa1, 0x61, 0x6b], [0xb8], [0xc1], [0xf9, 0x00], [0xfa, 0, 0], [0xfb, 0, 0, 0, 0, 0, 0, 0],
        [0x5f, 0x41, 0, 0xff], [0x7f, 0x61, 0x61, 0xff], [0x9f, 0, 0xff], [0xbf, 0x61, 0x61, 0, 0xff], [0x1f], [0x3f], [0xff],
        [0x1c], [0x5d], [0x9e], [0xf8, 0x20], [0xe0], [0xc0, 0x61, 0x61], [0x62, 0xc3, 0x28], [0x61, 0x80],
        [0x00, 0x00], [0x80, 0x00], [0xf6, 0xf6], [0xa0, 0xff], [0x41, 0, 0x5b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff],
        [0x5b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff], [0x5b, 0x80, 0, 0, 0, 0, 0, 0, 0], [0x5b, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0],
        [0x7b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff], [0x7b, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x61],
        [0x9b, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff], [0x9b, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0],
        [0xbb, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff], [0xbb, 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0, 0],
        [0x5a, 0xff, 0xff, 0xff, 0xff, 0], [0x79, 0xff, 0xff, 0x61, 0x62], [0x9a, 0x80, 0, 0, 0], [0x9a, 0xff, 0xff, 0xff, 0xff, 0],
        [0x9a, 0, 1, 0, 0, 0, 0], [0x98, 0xff, 0], [0xba, 0x80, 0, 0, 0, 0, 0], [0xb8, 2, 0, 0, 0], [0xa1, 0],
        [0x9b, 0, 0, 1, 0, 0, 0, 0, 0, 0x9b, 0, 0, 1, 0, 0, 0, 0, 0, 0],
        [UInt8](repeating: 0x81, count: 100_000) + [0], [UInt8](repeating: 0x81, count: 65) + [0], [UInt8](repeating: 0x81, count: 64) + [0],
        [UInt8](repeating: 0x81, count: 63) + [0], Array([[UInt8]](repeating: [0xa1, 0x00], count: 50_000).joined()) + [0],
        Array([[UInt8]](repeating: [0x81, 0xa1, 0x61, 0x6b], count: 20_000).joined()) + [0xf6],
        Array([[UInt8]](repeating: [0x9a, 0x7f, 0xff, 0xff, 0xff], count: 10_000).joined()), [UInt8](repeating: 0xc0, count: 100_000) + [0],
        [UInt8](repeating: 0x81, count: 64) + [0x82, 0, 0], [UInt8](repeating: 0x81, count: 64) + [0x80],
        [UInt8](repeating: 0x81, count: 65) + [0x80],
    ]

    @Test func hostileInputsAreRefusedAlike() async {
        let findings = Findings()
        let before = Self.peakResident()
        var worst = 0.0
        for input in Self.hostile {
            let bytes = Data(input)
            for t in Self.looseTargets {
                let start = Date()
                let r = Self.agree(t, bytes)
                worst = max(worst, Date().timeIntervalSince(start))
                findings.count()
                if !r.agree { findings.add("\(t.name): \(r.new.prefix(160)) vs \(r.ref.prefix(160)) input \(Self.hex(bytes).prefix(80))") }
            }
        }
        #expect(findings.all.isEmpty, "\(findings.all)")
        #expect(worst < 5, "slowest hostile decode took \(worst) s")
        #expect(Self.peakResident() - before < 800_000_000, "peak resident grew by \(Self.peakResident() - before)")
    }

    /// A declared length of 2^62 reserves nothing: refused at once, in bounded memory.
    @Test func aHugeDeclaredLengthReservesNothing() {
        let before = Self.peakResident()
        for head: [UInt8] in [[0x5b, 0x40, 0, 0, 0, 0, 0, 0, 0], [0x9b, 0x40, 0, 0, 0, 0, 0, 0, 0], [0xbb, 0x40, 0, 0, 0, 0, 0, 0, 0], [0x7b, 0x40, 0, 0, 0, 0, 0, 0, 0]] {
            #expect(throws: CBORParseError.truncated) { try CBORDecoder().decode(JSONValue.self, from: Data(head + [0, 0, 0])) }
            #expect(throws: CBORParseError.truncated) { try CBORDecoder().decode(Data.self, from: Data(head)) }
        }
        #expect(Self.peakResident() - before < 512_000_000, "a declared length reserved memory")
    }

    // MARK: Text

    /// UTF-8 validity as `String(bytes:encoding: .utf8)` decides it, over every shape of 1 to 4 bytes
    /// and a few thousand random strings.
    @Test func textIsValidExactlyWhenTheOldDecoderSaidSo() {
        var cases: [[UInt8]] = []
        for a in 0...255 { cases.append([UInt8(a)]) }
        for a in 0...255 { for b in 0...255 { cases.append([UInt8(a), UInt8(b)]) } }
        let edges: [UInt8] = [0x00, 0x7f, 0x80, 0x8f, 0x90, 0x9f, 0xa0, 0xbf, 0xc0, 0xc2, 0xdf, 0xe0, 0xed, 0xef, 0xf0, 0xf4, 0xf5, 0xff]
        for a in 0xc0...0xff { for b in edges { for c in edges { cases.append([UInt8(a), b, c]) } } }
        for a in 0xf0...0xf7 { for b in edges { for c in edges { for d in edges { cases.append([UInt8(a), b, c, d]) } } } }
        cases += [[0xef, 0xbb, 0xbf], [0xef, 0xbb, 0xbf, 0x41], [0xef, 0xbb], [0x41, 0xef, 0xbb, 0xbf], [0xef, 0xbb, 0xbf, 0xef, 0xbb, 0xbf]]
        cases += [Array("héllo wörld, ünïcode, 日本語, 🙂 and a-long-ascii-run-to-cross-the-word-loop-0123456789".utf8)]
        var rng = SplitMix64(state: Self.seeded(0x7E57))
        for _ in 0..<8_000 {
            var s: [UInt8] = []
            for _ in 0..<rng.below(30) {
                switch rng.below(5) {
                case 0: s.append(UInt8(truncatingIfNeeded: rng.next()))
                case 1: s += Array(String(Unicode.Scalar(UInt32(0x80 + rng.below(0x700)))!).utf8)
                case 2: s += Array(String(Unicode.Scalar(UInt32(0x800 + rng.below(0xd000)))!).utf8)
                case 3: s += Array(String(Unicode.Scalar(UInt32(0x10000 + rng.below(0xf0000)))!).utf8)
                default: s.append(UInt8(0x20 + rng.below(0x5f)))
                }
            }
            if rng.chance(20), !s.isEmpty { s[rng.below(s.count)] = UInt8(truncatingIfNeeded: rng.next()) }
            cases.append(s)
        }
        var disagreements: [String] = []
        for bytes in cases {
            var item: [UInt8] = []
            if bytes.count < 24 { item = [0x60 | UInt8(bytes.count)] } else { item = [0x78, UInt8(bytes.count)] }
            let data = Data(item + bytes)
            for target in [Self.target(String.self), Self.target(JSONValue.self)] {
                let r = Self.agree(target, data)
                if !r.agree { disagreements.append("\(target.name) \(Self.hex(data)): \(r.new.prefix(80)) vs \(r.ref.prefix(80))") }
            }
            // As a map key as well.
            let map = Data([0xa1] + item + bytes + [0x01])
            let a = Self.target(JSONValue.self).new(map), b = Self.target(JSONValue.self).ref(map)
            if a != b { disagreements.append("key \(Self.hex(map)): \(a.prefix(80)) vs \(b.prefix(80))") }
            if disagreements.count > 20 { break }
        }
        #expect(disagreements.isEmpty, "\(disagreements.prefix(20))")
    }

    // MARK: Decoding objects kept past `decode` (the review's F2) and a late write behind a translated error (F1)

    /// Whether the keeper has already read through its containers while `decode` ran (so that the
    /// key tables and caches exist when the input goes away) or has only been handed them.
    protocol KeeperMode { static var warm: Bool { get } }
    enum Cold: KeeperMode { static let warm = false }
    enum Warm: KeeperMode { static let warm = true }

    /// A `Decodable` that keeps every decoding object it is handed and uses them after `decode`
    /// returned. Legal Swift: the old codec's containers owned copies and stayed valid for ever.
    struct Keeper<Mode: KeeperMode>: Decodable {
        var decoder: Decoder?
        var superDecoder: Decoder?
        var keyed: KeyedDecodingContainer<K>?
        var nestedKeyed: KeyedDecodingContainer<K>?
        var nestedUnkeyed: UnkeyedDecodingContainer?
        var unkeyed: UnkeyedDecodingContainer?
        var single: SingleValueDecodingContainer?

        init(from decoder: Decoder) throws {
            self.decoder = decoder
            if let c = try? decoder.container(keyedBy: K.self) {
                keyed = c
                if Mode.warm {
                    _ = c.allKeys
                    _ = c.contains(K("a"))
                    _ = try? c.decode(Int.self, forKey: K("a"))
                    _ = try? c.decode(String.self, forKey: K("m"))
                }
                nestedKeyed = try? c.nestedContainer(keyedBy: K.self, forKey: K("c"))
                nestedUnkeyed = try? c.nestedUnkeyedContainer(forKey: K("b"))
                superDecoder = try? c.superDecoder(forKey: K("a"))
            } else if var u = try? decoder.unkeyedContainer() {
                unkeyed = u
                if Mode.warm { _ = try? u.decode(Int.self) }
                nestedUnkeyed = try? u.nestedUnkeyedContainer()
                nestedKeyed = try? u.nestedContainer(keyedBy: K.self)
                superDecoder = try? u.superDecoder()
            } else if let s = try? decoder.singleValueContainer() {
                single = s
                if Mode.warm { _ = try? s.decode(String.self) }
            }
        }
    }

    /// Whether `body` throws, and nothing else: a crash or a wrong answer is not a throw.
    private static func throwsError(_ body: () throws -> Any?) -> Bool {
        do { _ = try body(); return false } catch { return true }
    }

    /// What a kept object answers when the input is gone; each line is a way it must not behave.
    private static func keptObjectsFail(_ k: Keeper<some KeeperMode>) -> [String] {
        var bad: [String] = []
        func expectThrows(_ what: String, _ body: () throws -> Any?) {
            if !throwsError(body) { bad.append("\(what) did not throw") }
        }
        if let c = k.keyed {
            if c.contains(K("a")) || c.contains(K("m")) { bad.append("keyed contains") }
            if !c.allKeys.isEmpty { bad.append("keyed allKeys \(c.allKeys.count)") }
            expectThrows("keyed decode Int") { try c.decode(Int.self, forKey: K("a")) }
            expectThrows("keyed decode String") { try c.decode(String.self, forKey: K("m")) }
            expectThrows("keyed decode Data") { try c.decode(Data.self, forKey: K("b")) }
            expectThrows("keyed decode JSONValue") { try c.decode(JSONValue.self, forKey: K("a")) }
            expectThrows("keyed decodeNil") { try c.decodeNil(forKey: K("a")) }
            expectThrows("keyed decodeIfPresent Int") { try c.decodeIfPresent(Int.self, forKey: K("a")) }
            expectThrows("keyed decodeIfPresent JSONValue") { try c.decodeIfPresent(JSONValue.self, forKey: K("a")) }
            expectThrows("keyed nestedContainer") { try c.nestedContainer(keyedBy: K.self, forKey: K("c")) }
            expectThrows("keyed nestedUnkeyedContainer") { try c.nestedUnkeyedContainer(forKey: K("b")) }
            expectThrows("keyed superDecoder(forKey:)") { try c.superDecoder(forKey: K("a")) }
            expectThrows("keyed superDecoder()") { try c.superDecoder().container(keyedBy: K.self) }
            _ = c.codingPath
        }
        if var u = k.unkeyed {
            _ = u.count; _ = u.isAtEnd; _ = u.currentIndex; _ = u.codingPath
            expectThrows("unkeyed decode Int") { try u.decode(Int.self) }
            expectThrows("unkeyed decode String") { try u.decode(String.self) }
            expectThrows("unkeyed decode JSONValue") { try u.decode(JSONValue.self) }
            expectThrows("unkeyed decodeNil") { try u.decodeNil() }
            expectThrows("unkeyed nestedContainer") { try u.nestedContainer(keyedBy: K.self) }
            expectThrows("unkeyed nestedUnkeyedContainer") { try u.nestedUnkeyedContainer() }
            expectThrows("unkeyed superDecoder") { try u.superDecoder().unkeyedContainer() }
        }
        if var u = k.nestedUnkeyed {
            _ = u.count; _ = u.isAtEnd; _ = u.codingPath
            expectThrows("nested unkeyed decode Int") { try u.decode(Int.self) }
            expectThrows("nested unkeyed decode Data") { try u.decode(Data.self) }
            expectThrows("nested unkeyed decodeNil") { try u.decodeNil() }
        }
        if let c = k.nestedKeyed {
            if c.contains(K("x")) || c.contains(K("a")) { bad.append("nested keyed contains") }
            if !c.allKeys.isEmpty { bad.append("nested keyed allKeys \(c.allKeys.count)") }
            expectThrows("nested keyed decode Int") { try c.decode(Int.self, forKey: K("x")) }
            expectThrows("nested keyed decodeNil") { try c.decodeNil(forKey: K("x")) }
        }
        if let s = k.single {
            _ = s.codingPath
            _ = s.decodeNil()
            expectThrows("single decode Int") { try s.decode(Int.self) }
            expectThrows("single decode String") { try s.decode(String.self) }
            expectThrows("single decode Double") { try s.decode(Double.self) }
            expectThrows("single decode Data") { try s.decode(Data.self) }
            expectThrows("single decode JSONValue") { try s.decode(JSONValue.self) }
        }
        for (name, d) in [("decoder", k.decoder), ("superDecoder", k.superDecoder)] {
            guard let d else { continue }
            _ = d.codingPath; _ = d.userInfo
            expectThrows("\(name) keyed container") { try d.container(keyedBy: K.self) }
            expectThrows("\(name) unkeyed container") { try d.unkeyedContainer() }
            expectThrows("\(name) single value") { try d.singleValueContainer().decode(Int.self) }
            expectThrows("\(name) JSONValue") { try JSONValue(from: d) }
            expectThrows("\(name) Data") { try Data(from: d) }
        }
        return bad
    }

    /// Decodes `bytes` into a `Keeper`, then lets the input go and fills the freed memory with other
    /// data, so that a read of it sees something else (or a sanitizer reports it).
    private static func keep<M: KeeperMode>(_ mode: M.Type, _ tree: JSONValue) throws -> Keeper<M> {
        func decodeAndRelease() throws -> Keeper<M> {
            let data = Data(try RefCBOREncoder().encode(tree))
            return try CBORDecoder().decode(Keeper<M>.self, from: data)
        }
        let keeper = try decodeAndRelease()
        var junk: [Data] = []
        for n in [64, 96, 128, 200, 400, 1_000] { junk.append(Data(repeating: 0xFF, count: n)) }
        withExtendedLifetime(junk) {}
        return keeper
    }

    @Test func decodingObjectsKeptPastTheDecodeNeverReadTheInput() throws {
        let nested: JSONValue = .object(["x": .number(5), "a": .number(6)])
        let long = String(repeating: "k", count: 64)
        var big: [String: JSONValue] = ["a": .number(1), "b": .array([.number(1)]), "c": nested, "m": .string("text")]
        for i in 0..<40 { big["key\(i)"] = .number(Double(i)) }
        let inputs: [(String, JSONValue)] = [
            ("a map", .object(["a": .number(1), "b": .array([.number(1), .number(2)]), "c": nested, "m": .string("text"), long: .number(9)])),
            ("a map with a key that is not ASCII", .object(["é": .number(1), "a": .number(1), "b": .array([.number(1)]), "c": nested, "m": .string("héllo")])),
            ("a map of 44 entries", .object(big)),
            ("an array", .array([.number(1), .array([.number(2), .number(3)]), nested, .string("text")])),
            ("a number", .number(7)),
            ("a string", .string("a string of some length, long enough to be on the heap")),
            ("a byte string as an array", .array((0..<200).map { .number(Double($0)) })),
        ]
        var checked = 0
        for (name, tree) in inputs {
            let cold = try Self.keep(Cold.self, tree)
            #expect(Self.keptObjectsFail(cold).isEmpty, "\(name), kept cold: \(Self.keptObjectsFail(cold))")
            let warm = try Self.keep(Warm.self, tree)
            #expect(Self.keptObjectsFail(warm).isEmpty, "\(name), kept after reading: \(Self.keptObjectsFail(warm))")
            // Something was kept: the check above is not about an empty keeper.
            #expect(cold.decoder != nil && warm.decoder != nil)
            checked += 1
        }
        #expect(checked == inputs.count)
    }

    /// An `encode(to:)` that translates the codec's own error into its own: out-of-order use of two
    /// containers, the late write inside `do { } catch { throw ... }`.
    private struct Translated: Error {}

    @Test func aLateWriteWhoseErrorIsTranslatedStillTakesTheTreeRoute() {
        let shapes: [(String, Custom)] = [
            ("late write to a nested keyed container", Custom { e in
                var c = e.container(keyedBy: K.self)
                var n = c.nestedContainer(keyedBy: K.self, forKey: K("n"))
                try c.encode(1, forKey: K("b"))
                do { try n.encode(2, forKey: K("x")) } catch { throw Translated() }
            }),
            ("late write to a nested unkeyed container", Custom { e in
                var c = e.container(keyedBy: K.self)
                var n = c.nestedUnkeyedContainer(forKey: K("n"))
                try c.encode(1, forKey: K("b"))
                do { try n.encode(2) } catch { throw Translated() }
            }),
            ("late write, the error swallowed", Custom { e in
                var c = e.container(keyedBy: K.self)
                var n = c.nestedContainer(keyedBy: K.self, forKey: K("n"))
                try c.encode(1, forKey: K("b"))
                do { try n.encode(2, forKey: K("x")) } catch {}
            }),
        ]
        for (name, value) in shapes {
            for byteStrings in [false, true] {
                let new = Self.newEncode(value, .v1, byteStrings)
                let ref = Self.refEncode(value, .v1, byteStrings)
                #expect(new == ref, "\(name): new \(new.prefix(200)) ref \(ref.prefix(200))")
                #expect(new.hasPrefix("ok "), "\(name): \(new.prefix(200))")
            }
            // The one pass could not write it; the tree encoder did.
            do {
                let onePass = try CBOREncoder().encodeStreaming(value) != nil
                #expect(!onePass, "\(name): took the one-pass route")
            } catch {
                Issue.record("\(name): the codec's fallback was missed: \(error)")
            }
        }
        // The same value without the translation: unchanged behaviour.
        let plain = Custom { e in
            var c = e.container(keyedBy: K.self)
            var n = c.nestedContainer(keyedBy: K.self, forKey: K("n"))
            try c.encode(1, forKey: K("b"))
            try n.encode(2, forKey: K("x"))
        }
        #expect(Self.newEncode(plain, .v1, false) == Self.refEncode(plain, .v1, false))
        // A genuine error of the value's own, with no violation behind it, still reaches the caller.
        let genuine = Custom { e in
            var c = e.container(keyedBy: K.self)
            try c.encode(1, forKey: K("a"))
            throw Translated()
        }
        #expect(Self.newEncode(genuine, .v1, false).hasPrefix("err "))
        #expect(Self.newEncode(genuine, .v1, false) == Self.refEncode(genuine, .v1, false))
    }

    // MARK: The same, on the wire messages

    #if !CODEC_MINI
    private static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    struct Fixture {
        let corpus: String
        let name: String
        let bytes: Data
    }

    static func fixtures(dialect: HydrangeaWireDialect, direction: String) throws -> [Fixture] {
        let directory = packageRoot.appendingPathComponent("fixtures/protocol-abi/v\(dialect.rawValue)/\(direction)")
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".cbor.hex") }.sorted()
        return try names.map { file in
            let text = try String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return Fixture(
                corpus: "v\(dialect.rawValue)/\(direction)", name: String(file.dropLast(".cbor.hex".count)),
                bytes: Data(diffHex: text))
        }
    }

    static func checkFixtures<T: Codable & Equatable>(
        _ type: T.Type, dialect: HydrangeaWireDialect, direction: String
    ) throws -> Int {
        var checked = 0
        for f in try fixtures(dialect: dialect, direction: direction) {
            let newMessage = try CBORDecoder().decode(T.self, from: f.bytes)
            let refMessage = try RefCBORDecoder().decode(T.self, from: f.bytes)
            #expect(newMessage == refMessage, "decode \(f.corpus)/\(f.name)")
            #expect(newEncode(refMessage, dialect, false) == "ok " + hex(f.bytes), "encode \(f.corpus)/\(f.name) == fixture")
            #expect(try CBOREncoder(wireDialect: dialect).encodeStreaming(refMessage) != nil, "one pass \(f.corpus)/\(f.name)")
            #expect(newEncode(newMessage, dialect, false) == refEncode(refMessage, dialect, false), "\(f.corpus)/\(f.name)")
            #expect(newEncode(refMessage, dialect, true) == refEncode(refMessage, dialect, true), "byte strings \(f.corpus)/\(f.name)")
            checked += 1
        }
        return checked
    }

    @Test(arguments: HydrangeaWireDialect.allCases)
    func everyFixtureEncodesAndDecodesAsTheReferenceDoes(dialect: HydrangeaWireDialect) throws {
        let checked = try Self.checkFixtures(ClientMsg.self, dialect: dialect, direction: "client")
            + Self.checkFixtures(HostMsg.self, dialect: dialect, direction: "host")
        #expect(checked > 100)
    }

    @Test func theByteStringCorpusReadsAndWritesTheSame() throws {
        let directory = Self.packageRoot.appendingPathComponent("fixtures/cbor-bytestring/v1")
        var checked = 0
        for file in try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() where file.hasSuffix(".hex") || file.hasSuffix(".cbor.hex") {
            let text = try String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let bytes = Data(diffHex: text)
            for t in Self.looseTargets {
                let r = Self.agree(t, bytes)
                #expect(r.agree, "\(file) as \(t.name): \(r.new.prefix(120)) vs \(r.ref.prefix(120))")
            }
            // The tree of the file, re-encoded through JSONValue in both spellings.
            if let value = try? CBORDecoder().decode(JSONValue.self, from: bytes) {
                for byteStrings in [false, true] {
                    #expect(Self.newEncode(value, .v1, byteStrings) == Self.refEncode(value, .v1, byteStrings), "\(file)")
                }
            }
            checked += 1
        }
        #expect(checked > 0)
    }

    // MARK: Generated messages: fixture trees changed in every way a field can change

    static func randomBytes(_ rng: inout SplitMix64) -> [UInt8] {
        let n = rng.pick([0, 1, 5, 23, 24, 100, 300])
        return (0..<n).map { _ in UInt8(truncatingIfNeeded: rng.next()) }
    }

    /// The tree changed in ways that keep a field its type, and a few that do not.
    static func mutateTree(_ v: RefCBORValue, _ rng: inout SplitMix64) -> RefCBORValue {
        switch v {
        case .unsigned(let n):
            if rng.chance(15) {
                let pool: [UInt64] = [0, 23, 24, 255, 256, 65535, 65536, 0xffff_ffff, 0x1_0000_0000, UInt64(Int64.max), UInt64.max, n &+ 1, n &- 1, UInt64(rng.below(1000)), rng.next()]
                return .unsigned(rng.pick(pool))
            }
            if rng.chance(2) { return .negative(rng.next() >> UInt64(rng.below(64))) }
            if rng.chance(2) { return .float(Double(n)) }
            return v
        case .negative(let n):
            if rng.chance(15) { return .negative(rng.pick([0, 23, 24, 255, 256, 65535, 65536, UInt64(Int64.max), UInt64.max, n &+ 1, rng.next() >> UInt64(rng.below(64))])) }
            return v
        case .bytes(let b):
            if rng.chance(30) {
                let new = randomBytes(&rng)
                return rng.chance(35) ? .array(new.map { .unsigned(UInt64($0)) }) : .bytes(new)
            }
            return rng.chance(15) ? .array(b.map { .unsigned(UInt64($0)) }) : v
        case .text(let s):
            if rng.chance(25) { return .text(texts[rng.below(texts.count)]) }
            return rng.chance(5) ? .text(s + s) : v
        case .array(let items):
            if items.allSatisfy({ if case .unsigned(let n) = $0 { return n < 256 } else { return false } }), !items.isEmpty, rng.chance(25) {
                let new = randomBytes(&rng)
                return rng.chance(50) ? .array(new.map { .unsigned(UInt64($0)) }) : .bytes(new)
            }
            var out = items.map { rng.chance(85) ? mutateTree($0, &rng) : $0 }
            if !out.isEmpty, rng.chance(10) { out.remove(at: rng.below(out.count)) }
            if !out.isEmpty, rng.chance(15) { out.insert(out[rng.below(out.count)], at: rng.below(out.count + 1)) }
            if rng.chance(3) { out = [] }
            if !out.isEmpty, rng.chance(2) { out = (0..<rng.pick([24, 100, 300])).map { _ in out[rng.below(out.count)] } }
            return .array(out)
        case .map(let pairs):
            var out: [(RefCBORValue, RefCBORValue)] = pairs.map { ($0.0, rng.chance(85) ? mutateTree($0.1, &rng) : $0.1) }
            if !out.isEmpty, rng.chance(12) { out.remove(at: rng.below(out.count)) }
            if rng.chance(4) { out.append((.text("unknownField\(rng.below(5))"), .array([.unsigned(1), .text("x")]))) }
            if rng.chance(2) { out.append((.unsigned(UInt64(rng.below(5))), .null)) }
            if !out.isEmpty, rng.chance(2) { out.append((out[rng.below(out.count)].0, .text("dup"))) }
            return .map(out)
        case .bool(let b): return rng.chance(10) ? .bool(!b) : v
        case .null: return rng.chance(4) ? .undefined : v
        case .undefined: return v
        case .float(let d):
            if rng.chance(15) { return .float(double(&rng)) }
            _ = d
            return v
        }
    }

    @Test func generatedMessagesEncodeAndDecodeTheSame() async throws {
        var seeds: [(kind: Int, dialect: HydrangeaWireDialect, tree: RefCBORValue)] = []
        for dialect in HydrangeaWireDialect.allCases {
            for (kind, direction) in ["client", "host"].enumerated() {
                for f in try Self.fixtures(dialect: dialect, direction: direction) {
                    seeds.append((kind, dialect, try RefCBORValue.parse(Array(f.bytes))))
                }
            }
        }
        let seedList = seeds
        let findings = Findings()
        let valid = Valid()
        let target = Self.generatedCases
        let shards = 8
        await Self.parallel(shards) { shard in
                    var rng = SplitMix64(state: Self.seeded(0x6E57_0001 &+ UInt64(shard) &* 32_452_843))
                    var attempts = 0
                    var done = 0
                    while done < target / shards, attempts < 6 * target / shards {
                        attempts += 1
                        let seed = rng.pick(seedList)
                        var tree = seed.tree
                        if rng.chance(95) { tree = Self.mutateTree(tree, &rng) }
                        let bytes = Data(tree.serialized())
                        let dialect = seed.dialect
                        let byteStrings = rng.chance(50)
                        func check<T: Codable & Equatable>(_ type: T.Type) -> Bool {
                            guard let message = try? RefCBORDecoder().decode(T.self, from: bytes) else { return false }
                            do {
                                if try CBOREncoder(wireDialect: dialect).encodeStreaming(message) == nil {
                                    findings.add("\(T.self) took the tree route: \(Self.hex(bytes).prefix(100))")
                                }
                            } catch {}
                            let new = Self.newEncode(message, dialect, byteStrings)
                            let ref = Self.refEncode(message, dialect, byteStrings)
                            findings.count()
                            if new != ref {
                                findings.add("\(T.self) encode shard \(shard) attempt \(attempts): \(new.prefix(100)) vs \(ref.prefix(100)) from \(Self.hex(bytes).prefix(120))")
                            }
                            // Decode: the new decoder reads the same bytes into the same value.
                            findings.count()
                            if let viaNew = try? CBORDecoder().decode(T.self, from: bytes) {
                                // `==` is false for a `NaN` against itself: then the canonical bytes decide.
                                if viaNew != message,
                                   Self.refEncode(viaNew, dialect, false) != Self.refEncode(message, dialect, false)
                                {
                                    findings.add("\(T.self) decode shard \(shard): values differ, input \(Self.hex(bytes).prefix(100))")
                                }
                            } else {
                                findings.add("\(T.self) decode shard \(shard): refused what the reference accepted, input \(Self.hex(bytes).prefix(100))")
                            }
                            return true
                        }
                        let ok = seed.kind == 0 ? check(ClientMsg.self) : check(HostMsg.self)
                        if ok { done += 1; valid.add() }
                    }
        }
        #expect(findings.all.isEmpty, "\(findings.all)")
        #expect(valid.count >= target * 9 / 10, "only \(valid.count) of \(target) generated messages were valid values")
    }

    final class Valid: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var count = 0
        func add() { lock.withLock { count += 1 } }
    }

    /// Mutated message bytes against the typed decoders.
    @Test func mutatedMessageBytesAreAcceptedAndRefusedAlike() async throws {
        var seeds: [[UInt8]] = []
        for dialect in HydrangeaWireDialect.allCases {
            for direction in ["client", "host"] {
                for f in try Self.fixtures(dialect: dialect, direction: direction) where f.bytes.count < 4000 {
                    seeds.append(Array(f.bytes))
                }
            }
        }
        await Self.mutatedAgreement(
            seeds: seeds, targets: [Self.target(ClientMsg.self), Self.target(HostMsg.self), Self.target(JSONValue.self), Self.target(Data.self)],
            cases: Self.mutatedCases, name: "message")
    }
    #endif
}

extension Data {
    fileprivate init(diffHex: String) {
        var bytes: [UInt8] = []
        var high: UInt8?
        for c in diffHex.utf8 {
            let v: UInt8
            switch c {
            case 48...57: v = c - 48
            case 97...102: v = c - 87
            case 65...70: v = c - 55
            default: continue
            }
            if let h = high { bytes.append(h << 4 | v); high = nil } else { high = v }
        }
        self.init(bytes)
    }
}
