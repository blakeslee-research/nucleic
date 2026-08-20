import Foundation

public struct HydrangeaImportMarker: Codable, Sendable, Equatable {
    public var source: String
    public var version: Int
    public var fingerprint: String
    public var recordCount: Int
    public var completedAt: Date
    public var destinationFingerprint: String? = nil
    public var byteCount: Int? = nil

    public init(
        source: String, version: Int = 1, fingerprint: String, recordCount: Int,
        completedAt: Date
    ) {
        self.source = source
        self.version = version
        self.fingerprint = fingerprint
        self.recordCount = recordCount
        self.completedAt = completedAt
    }

    public init(
        source: String, version: Int = 1, fingerprint: String, recordCount: Int,
        completedAt: Date, destinationFingerprint: String?, byteCount: Int?
    ) {
        self.source = source
        self.version = version
        self.fingerprint = fingerprint
        self.recordCount = recordCount
        self.completedAt = completedAt
        self.destinationFingerprint = destinationFingerprint
        self.byteCount = byteCount
    }

    private enum CodingKeys: String, CodingKey {
        case source, version, fingerprint, recordCount, completedAt
        case destinationFingerprint, byteCount
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.source = try container.decode(String.self, forKey: .source)
        self.version = try container.decode(Int.self, forKey: .version)
        self.fingerprint = try container.decode(String.self, forKey: .fingerprint)
        self.recordCount = try container.decode(Int.self, forKey: .recordCount)
        self.completedAt = try container.decode(Date.self, forKey: .completedAt)
        self.destinationFingerprint = try container.decodeIfPresent(
            String.self, forKey: .destinationFingerprint)
        self.byteCount = try container.decodeIfPresent(Int.self, forKey: .byteCount)
    }
}

/// Versioned completion markers live beside the other node settings, separately from queue data.
/// A corrupt marker file never grants completion: reads return no marker until the next verified
/// import atomically replaces the unreadable envelope.
public actor HydrangeaImportMarkerStore {
    private struct Envelope: Codable {
        var version: Int
        var markers: [String: HydrangeaImportMarker]
    }

    private let url: URL
    private var markers: [String: HydrangeaImportMarker]
    private var loadFailure: FileMeshDispatchStoreError?

    public init(directory: URL) {
        self.init(url: directory.appendingPathComponent("import-markers.json"))
    }

    public init(url: URL) {
        self.url = url
        guard FileManager.default.fileExists(atPath: url.path) else {
            markers = [:]
            loadFailure = nil
            return
        }
        do {
            let envelope = try JSONDecoder().decode(
                Envelope.self, from: Data(contentsOf: url))
            guard envelope.version == 1 else {
                markers = [:]
                loadFailure = .unsupportedVersion(envelope.version)
                return
            }
            markers = envelope.markers
            loadFailure = nil
        } catch {
            markers = [:]
            loadFailure = .unreadableStore(String(describing: error))
        }
    }

    public func marker(for source: String) async -> HydrangeaImportMarker? {
        guard loadFailure == nil else { return nil }
        return markers[source]
    }

    public func write(_ marker: HydrangeaImportMarker) async throws {
        var next = loadFailure == nil ? markers : [:]
        next[marker.source] = marker
        try persist(next)
        markers = next
        loadFailure = nil
    }

    /// Removes all supplied source markers with one atomic envelope replacement.
    public func remove(sourceIDs: Set<String>) async throws {
        guard !sourceIDs.isEmpty else { return }
        var next = loadFailure == nil ? markers : [:]
        for sourceID in sourceIDs {
            next[sourceID] = nil
        }
        try persist(next)
        markers = next
        loadFailure = nil
    }

    private func persist(_ markers: [String: HydrangeaImportMarker]) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(Envelope(version: 1, markers: markers))
            .write(to: url, options: .atomic)
    }
}

/// Small self-contained SHA-256 so Continuity keeps its Foundation + protocol-only dependency
/// boundary on every platform.
enum HydrangeaPersistenceFingerprint {
    private static let initial: [UInt32] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ]

    private static let constants: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5,
        0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
        0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc,
        0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
        0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3,
        0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5,
        0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
        0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    static func sha256Hex(_ data: Data) -> String {
        var bytes = Array(data)
        let bitCount = UInt64(bytes.count) * 8
        bytes.append(0x80)
        while bytes.count % 64 != 56 { bytes.append(0) }
        var bigEndianBitCount = bitCount.bigEndian
        withUnsafeBytes(of: &bigEndianBitCount) { bytes.append(contentsOf: $0) }

        var hash = initial
        for offset in stride(from: 0, to: bytes.count, by: 64) {
            var words = [UInt32](repeating: 0, count: 64)
            for index in 0..<16 {
                let base = offset + index * 4
                words[index] =
                    UInt32(bytes[base]) << 24
                    | UInt32(bytes[base + 1]) << 16
                    | UInt32(bytes[base + 2]) << 8
                    | UInt32(bytes[base + 3])
            }
            for index in 16..<64 {
                let s0 = rotateRight(words[index - 15], by: 7)
                    ^ rotateRight(words[index - 15], by: 18)
                    ^ (words[index - 15] >> 3)
                let s1 = rotateRight(words[index - 2], by: 17)
                    ^ rotateRight(words[index - 2], by: 19)
                    ^ (words[index - 2] >> 10)
                words[index] = words[index - 16] &+ s0 &+ words[index - 7] &+ s1
            }

            var a = hash[0], b = hash[1], c = hash[2], d = hash[3]
            var e = hash[4], f = hash[5], g = hash[6], h = hash[7]
            for index in 0..<64 {
                let s1 = rotateRight(e, by: 6) ^ rotateRight(e, by: 11) ^ rotateRight(e, by: 25)
                let choose = (e & f) ^ ((~e) & g)
                let temp1 = h &+ s1 &+ choose &+ constants[index] &+ words[index]
                let s0 = rotateRight(a, by: 2) ^ rotateRight(a, by: 13) ^ rotateRight(a, by: 22)
                let majority = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ majority
                h = g; g = f; f = e; e = d &+ temp1
                d = c; c = b; b = a; a = temp1 &+ temp2
            }
            hash[0] &+= a; hash[1] &+= b; hash[2] &+= c; hash[3] &+= d
            hash[4] &+= e; hash[5] &+= f; hash[6] &+= g; hash[7] &+= h
        }
        return hash.map { String(format: "%08x", $0) }.joined()
    }

    private static func rotateRight(_ value: UInt32, by count: UInt32) -> UInt32 {
        (value >> count) | (value << (32 - count))
    }
}

/// Stage 7 keeps the Phase-6 importer source unchanged while the common persistence coordinator
/// adopts the generalized helper name.
typealias HydrangeaDispatchFingerprint = HydrangeaPersistenceFingerprint
