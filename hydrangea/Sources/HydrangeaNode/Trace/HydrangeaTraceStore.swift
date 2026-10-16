import Foundation
import HydrangeaCore
import HydrangeaProtocol

/// The trace's own shard store (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.2): a second
/// `HydrangeaShardStore` rooted at `hydrangea-trace/`, a sibling of the main store root, with the
/// same `<projectUUID>/{objects,manifests,heads.json}` layout and only `trace` heads in it.
///
/// The separation is for downgrade safety. A build that predates the `trace` stream kind fails its
/// strict `heads.json` load on an unknown stream, and its orphan-only collector would delete trace
/// objects it cannot reach from the heads it knows. Neither can happen under a root it never opens.
/// Verification, quarantine, atomic writes, the `(generation, seq)` head rule and the reachability
/// collector are the shard store's own, unchanged.
public struct HydrangeaTraceStore: Sendable {
    public static let directoryName = "hydrangea-trace"

    public let root: URL
    public let shards: HydrangeaShardStore

    /// Opens the trace store beside the main store rooted at `shardStoreRoot`.
    public init(shardStoreRoot: URL, keyProvider: @escaping HydrangeaShardStore.KeyProvider) {
        self.init(
            root: HydrangeaSegmentSealing.siblingRoot(of: shardStoreRoot, named: Self.directoryName),
            keyProvider: keyProvider)
    }

    public init(root: URL, keyProvider: @escaping HydrangeaShardStore.KeyProvider) {
        self.root = root
        self.shards = HydrangeaShardStore(root: root, keyProvider: keyProvider)
    }

    public static func streamKey(projectUUID: UUID, sessionID: SessionID) -> HydrangeaStreamKey {
        HydrangeaStreamKey(projectUUID: projectUUID, stream: .trace, sessionID: sessionID.rawValue)
    }

    /// The session's trace head held here, if any.
    public func head(projectUUID: UUID, sessionID: SessionID) async -> HydrangeaHead? {
        await shards.heads(projectUUID: projectUUID)[
            Self.streamKey(projectUUID: projectUUID, sessionID: sessionID)]
    }
}
