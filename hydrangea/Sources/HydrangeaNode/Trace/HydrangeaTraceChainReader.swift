import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTrace

/// Reads a session's sealed trace chain for the query surface (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md
/// §4.1): the manifests from the head back to the chain's root, each decoded once.
///
/// **Caching.** A manifest and the segment it carries are immutable, so decoded segments are kept
/// in an LRU keyed by manifest ID, and the merged, cursor-ordered chain is kept per session keyed by
/// its head manifest ID (a new seal changes the key; nothing is ever invalidated by hand). A seal
/// therefore costs one segment decode on the next read, not a re-read of the chain.
///
/// **What a reader holds.** Decoding needs the project key: a host without it throws
/// ``ReadError/keyMissing(_:)``, which the query surface reports as `keyMissing`. A replica reads
/// the segments replication fetched into its own trace root. The walk stops at a manifest this host
/// does not hold; a segment written by a newer `traceFormat` is replaced by a `gap(newerFormat)`
/// event (generation = the manifest's owner generation, `seq` 0, one per segment), so the viewer
/// sees that something is there.
final class HydrangeaTraceChainReader: @unchecked Sendable {
    enum ReadError: Error, Equatable {
        case keyMissing(UUID)
    }

    struct Chain: Sendable {
        /// Cursor order; the newer-format placeholders sort first within their generation.
        var events: [HydrangeaTraceEvent]
        var headManifestID: String?
        /// The newest event sealed in the chain.
        var lastSealed: HydrangeaTraceCursor?
        /// Segments this build could not decode (newer format).
        var unreadableSegments: Int
    }

    private let store: HydrangeaTraceStore
    private let keyProvider: HydrangeaShardStore.KeyProvider
    private let segmentCapacity: Int
    private let chainCapacity: Int
    private let lock = NSLock()
    private var segments: [String: [HydrangeaTraceEvent]] = [:]
    private var segmentOrder: [String] = []
    private var chains: [SessionID: (head: String, chain: Chain)] = [:]
    private var chainOrder: [SessionID] = []

    init(
        store: HydrangeaTraceStore, keyProvider: @escaping HydrangeaShardStore.KeyProvider,
        segmentCapacity: Int = 128, chainCapacity: Int = 4
    ) {
        self.store = store
        self.keyProvider = keyProvider
        self.segmentCapacity = segmentCapacity
        self.chainCapacity = chainCapacity
    }

    func read(sessionID: SessionID, projectUUID: UUID) async throws -> Chain {
        guard let head = await store.head(projectUUID: projectUUID, sessionID: sessionID) else {
            return Chain(events: [], headManifestID: nil, lastSealed: nil, unreadableSegments: 0)
        }
        if let cached = lock.withLock({ chains[sessionID] }), cached.head == head.manifestID {
            touchChain(sessionID)
            return cached.chain
        }
        guard let key = keyProvider(projectUUID) else { throw ReadError.keyMissing(projectUUID) }
        let crypto = HydrangeaCrypto(projectKey: key)
        var parts: [[HydrangeaTraceEvent]] = []
        var cursor: String? = head.manifestID
        while let id = cursor,
            let manifest = try await store.shards.manifest(id: id, projectUUID: projectUUID)
        {
            if let cached = lock.withLock({ segments[id] }) {
                touchSegment(id)
                parts.append(cached)
            } else {
                let events: [HydrangeaTraceEvent]
                do {
                    let payload = try await HydrangeaSegmentSealing.payload(
                        of: manifest, crypto: crypto, store: store.shards)
                    events = try HydrangeaTraceSegment.decode(payload).events
                } catch HydrangeaTraceFormatError.newerFormat {
                    events = [Self.newerFormatGap(sessionID: sessionID, manifest: manifest)]
                }
                remember(segment: events, id: id)
                parts.append(events)
            }
            cursor = manifest.parentManifest
        }
        let ordered = HydrangeaTraceQueryEngine.ordered(parts.reversed().flatMap { $0 })
        let chain = Chain(
            events: ordered, headManifestID: head.manifestID,
            lastSealed: ordered.last(where: { $0.seq != 0 })?.cursor,
            unreadableSegments: ordered.filter { $0.seq == 0 }.count)
        remember(chain: chain, sessionID: sessionID, head: head.manifestID)
        return chain
    }

    private static func newerFormatGap(
        sessionID: SessionID, manifest: HydrangeaManifest
    ) -> HydrangeaTraceEvent {
        HydrangeaTraceEvent(
            seq: 0, generation: manifest.ownerGeneration, atMs: manifest.createdAtMs,
            sessionID: sessionID,
            attribution: HydrangeaTraceAttribution(
                turn: nil,
                step: HydrangeaTraceStepRef(
                    index: nil, phase: .known(.unknown), basis: .known(.none)),
                host: "", environment: HydrangeaTraceEnvironmentRef(.host, id: ""),
                source: .known(.ingest), coverage: .unknown),
            body: .gap(HydrangeaTraceGap(
                source: .known(.ingest), reason: .known(.newerFormat), count: nil)))
    }

    // MARK: LRU

    private func remember(segment: [HydrangeaTraceEvent], id: String) {
        lock.withLock {
            segments[id] = segment
            segmentOrder.removeAll { $0 == id }
            segmentOrder.append(id)
            while segmentOrder.count > segmentCapacity {
                segments[segmentOrder.removeFirst()] = nil
            }
        }
    }

    private func touchSegment(_ id: String) {
        lock.withLock {
            segmentOrder.removeAll { $0 == id }
            segmentOrder.append(id)
        }
    }

    private func remember(chain: Chain, sessionID: SessionID, head: String) {
        lock.withLock {
            chains[sessionID] = (head, chain)
            chainOrder.removeAll { $0 == sessionID }
            chainOrder.append(sessionID)
            while chainOrder.count > chainCapacity {
                chains[chainOrder.removeFirst()] = nil
            }
        }
    }

    private func touchChain(_ sessionID: SessionID) {
        lock.withLock {
            chainOrder.removeAll { $0 == sessionID }
            chainOrder.append(sessionID)
        }
    }
}
