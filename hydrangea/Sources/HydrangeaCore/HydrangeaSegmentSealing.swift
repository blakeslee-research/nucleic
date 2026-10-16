import Foundation
import HydrangeaProtocol

/// Sealing and reading whole-payload segments in any `HydrangeaShardStore`, for producers that live
/// outside this module and keep their chains in a store of their own (the C3 trace keeps its chains
/// in a second root, hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.2).
///
/// The same path the snapshotter takes: the payload is cut by `HydrangeaChunker`, each shard sealed
/// with the project's deterministic AEAD and stored verified, then the manifest is sealed and
/// stored. Advancing the head stays the caller's step, so it can record what it sealed first.
public enum HydrangeaSegmentSealing {
    /// A sibling root of `shardStoreRoot`, named `name` (`hydrangea-trace`).
    public static func siblingRoot(of shardStoreRoot: URL, named name: String) -> URL {
        shardStoreRoot.standardizedFileURL.deletingLastPathComponent()
            .appendingPathComponent(name, isDirectory: true)
    }

    /// Shards `payload` into `store` and returns the refs a manifest lists, in payload order.
    public static func storeShards(
        _ payload: Data, projectUUID: UUID, crypto: HydrangeaCrypto, store: HydrangeaShardStore
    ) async throws -> [HydrangeaManifest.ShardRef] {
        try await HydrangeaPayload.shard(
            payload, projectUUID: projectUUID, crypto: crypto, store: store)
    }

    /// Seals and stores `manifest`; returns its manifest ID. The head is not advanced.
    public static func storeManifest(
        _ manifest: HydrangeaManifest, crypto: HydrangeaCrypto, store: HydrangeaShardStore
    ) async throws -> String {
        let sealed = try manifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id,
            projectUUID: manifest.project.uuid)
        return sealed.id
    }

    /// The decrypted payload of a stored manifest. Throws `HydrangeaRestoreError.missingShard`
    /// for a shard the store does not hold.
    public static func payload(
        of manifest: HydrangeaManifest, crypto: HydrangeaCrypto, store: HydrangeaShardStore
    ) async throws -> Data {
        try await HydrangeaPayload.assemble(
            manifest.shards, projectUUID: manifest.project.uuid, crypto: crypto, store: store)
    }
}
