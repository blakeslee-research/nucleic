import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif

/// The keys one live lane (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §3.2) is cut and sealed
/// under, all derived from one generation of the project key.
///
/// - **Chunk IDs** are HMAC-SHA256 of the plaintext chunk under a lane subkey, so a frame never
///   confirms content to anyone without the key. They are not shard IDs: lane chunks never enter
///   the shard store, its manifests or GC.
/// - **A batch** is sealed in the sealed-v2 envelope, so only a host that can open this key
///   generation (and `canOpenSealedV2`) can follow the lane.
public struct HydrangeaLaneKey: Sendable {
    public let generation: UInt64
    private let crypto: HydrangeaCrypto
    private let chunkKey: SymmetricKey

    public init(projectKey: HydrangeaCrypto.ProjectKey, generation: UInt64 = 1) {
        self.generation = generation
        crypto = HydrangeaCrypto(projectKey: projectKey)
        // A subkey of its own: a chunk ID must never equal a nonce or a blob the store derives.
        chunkKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: projectKey.bytes),
            info: Data("hydrangea.lane.chunk.v1".utf8), outputByteCount: 32)
    }

    /// The keyed identity of one plaintext chunk: lowercase hex.
    public func chunkID(_ bytes: Data) -> String {
        Self.hex(HMAC<SHA256>.authenticationCode(for: bytes, using: chunkKey))
    }

    public func seal(_ plaintext: Data) throws -> Data {
        try crypto.seal(plaintext, version: .v2).ciphertext
    }

    public func open(_ sealed: Data) throws -> Data {
        try crypto.open(sealed)
    }

    /// Unkeyed SHA-256, lowercase hex: a file's content digest, compared only between holders of
    /// the key (it travels inside the seal).
    public static func digest(_ bytes: Data) -> String {
        hex(SHA256.hash(data: bytes))
    }

    /// `digest(_:)` fed in pieces: the same hex for the same bytes however they are cut, so a
    /// file too large to hold is hashed without loading it whole.
    public struct StreamingDigest {
        private var hasher = SHA256()

        public init() {}

        public mutating func update(_ bytes: Data) {
            hasher.update(data: bytes)
        }

        public func finalize() -> String {
            HydrangeaLaneKey.hex(hasher.finalize())
        }
    }

    private static func hex<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
