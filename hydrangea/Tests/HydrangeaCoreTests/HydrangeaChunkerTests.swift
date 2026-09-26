import Foundation
import Testing

@testable import HydrangeaCore

/// Content-defined shard boundaries (``HydrangeaChunker``). The cut points are part of the store's
/// dedup identity — a payload cut differently from last time shares nothing with it — so they are
/// pinned by golden vectors, and the two producer paths must agree on them byte for byte.
@Suite("Hydrangea chunker")
struct HydrangeaChunkerTests {
    private let projectUUID = UUID(uuidString: "6C0F7E1A-2B3D-4E5F-8091-A2B3C4D5E6F7")!
    private let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0) }))
    private var crypto: HydrangeaCrypto { HydrangeaCrypto(projectKey: key) }

    /// SplitMix64 output, little-endian: incompressible and identical on every platform.
    private static func splitmixBytes(_ count: Int, seed: UInt64) -> Data {
        var state = seed
        var out = Data(capacity: count + 8)
        while out.count < count {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z ^= z >> 31
            withUnsafeBytes(of: z.littleEndian) { out.append(contentsOf: $0) }
        }
        return Data(out.prefix(count))
    }

    private static func lengths(_ payload: Data) -> [Int] {
        HydrangeaChunker.chunks(of: payload).map(\.count)
    }

    /// Frozen: a different table or cut rule would silently stop new shards deduplicating
    /// against every shard already stored, here and on every mirror.
    @Test func boundariesMatchTheGoldenVectors() {
        #expect(HydrangeaChunker.gear[0] == 0xF10B_2936_CDB2_61E6)
        #expect(HydrangeaChunker.gear[255] == 0x369E_3BDF_D589_D6C1)
        #expect(
            Self.lengths(Self.splitmixBytes(12 << 20, seed: 42)) == [
                1_336_286, 1_214_255, 1_447_923, 1_175_416, 1_298_202, 1_123_724, 1_187_446,
                1_379_754, 1_915_483, 504_423,
            ])
    }

    @Test func chunksCoverThePayloadWithinTheSizeBounds() {
        let payload = Self.splitmixBytes(9 << 20 + 12_345, seed: 7)
        let ranges = HydrangeaChunker.chunks(of: payload)
        #expect(ranges.first?.lowerBound == payload.startIndex)
        #expect(ranges.last?.upperBound == payload.endIndex)
        for (previous, next) in zip(ranges, ranges.dropFirst()) {
            #expect(previous.upperBound == next.lowerBound)
        }
        for range in ranges.dropLast() {
            #expect(range.count >= HydrangeaChunker.minBytes)
            #expect(range.count <= HydrangeaChunker.maxBytes)
        }
        #expect(Self.lengths(Data()) == [])
        #expect(Self.lengths(Data(count: 1000)) == [1000])
    }

    /// Data with no cut point (a run of one byte never zeroes the fingerprint's top bits) falls
    /// back to maximum-size shards rather than one unbounded one.
    @Test func featurelessDataCutsAtTheShardLimit() {
        let max = HydrangeaChunker.maxBytes
        #expect(Self.lengths(Data(count: 2 * max + 5)) == [max, max, 5])
    }

    /// The property the chunker exists for: bytes shared by two payloads shard identically even
    /// when they sit at different offsets. A fixed-size slicer shares nothing here.
    @Test func sharedBytesAtAnotherOffsetShardIdentically() {
        let body = Self.splitmixBytes(12 << 20, seed: 42)
        var shifted = Self.splitmixBytes(12_345, seed: 99)
        shifted.append(body)
        let original = Set(HydrangeaChunker.chunks(of: body).map { body[$0] })
        let moved = HydrangeaChunker.chunks(of: shifted).map { shifted[$0] }
        let shared = moved.filter { original.contains($0) }.count
        #expect(shared >= original.count - 2, "only the chunks at the edit should differ")
    }

    /// The streaming producer finds exactly the boundaries the in-memory one does, including a
    /// tail shorter than the minimum and a file that is an exact multiple of the window.
    @Test func fileAndInMemoryShardingAgree() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-chunker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaShardStore(
            root: root.appendingPathComponent("store"), keyProvider: { [key] _ in key })
        for (index, size) in [0, 100, 5 << 20 + 17, 4 << 20].enumerated() {
            let payload = Self.splitmixBytes(size, seed: UInt64(index) + 1)
            let file = root.appendingPathComponent("payload-\(index).bin")
            try payload.write(to: file)
            let fromMemory = try await HydrangeaPayload.shard(
                payload, projectUUID: projectUUID, crypto: crypto, store: store)
            let fromFile = try await HydrangeaPayload.shard(
                fileURL: file, projectUUID: projectUUID, crypto: crypto, store: store)
            #expect(fromFile == fromMemory, "size \(size)")
            #expect(try HydrangeaPayload.plannedShards(payload, crypto: crypto) == fromMemory)
            let assembled = try await HydrangeaPayload.assemble(
                fromFile, projectUUID: projectUUID, crypto: crypto, store: store)
            #expect(assembled == payload)
        }
    }
}
