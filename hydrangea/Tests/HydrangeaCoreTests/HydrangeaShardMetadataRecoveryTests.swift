import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// Incident S4 / M5 phase 1, failure side: what a reader and the next writer find after a
/// publication stops at each durable boundary, after a batch commit fails part-way, after a
/// metadata file is torn, after another writer replaced a file between transactions, and when the
/// metadata still needs the legacy writer-lane migration.
///
/// Phase 1 keeps whole-file JSON, so the publication boundaries are the two renames: before the
/// first (nothing changed), between them (ledger new, heads old — additive order), and after the
/// second. Process death at each is modeled by stopping the transaction at that rename through
/// the heads-write seam and then opening a fresh store over the files left behind;
/// `HydrangeaDurableFileWriterTests` covers death *inside* one replacement.
@Suite("Hydrangea shard metadata recovery")
struct HydrangeaShardMetadataRecoveryTests {
    private struct Killed: Error {}

    /// Every root the store must keep reachable: current heads plus every marked ledger root.
    private func requiredRoots(_ semantics: ShardMetadataFixture.DurableSemantics) -> Set<String> {
        Set(semantics.heads.map(\.manifestID)).union(semantics.ledger?.markedRootManifestIDs ?? [])
    }

    private func checkpointChain(
        _ f: ShardMetadataFixture
    ) async throws -> (setup: [HydrangeaHeadPublication], batch: [HydrangeaHeadPublication]) {
        let store = f.store()
        var roots: [HydrangeaHead] = []
        for seq in 1...4 {
            roots.append(try await f.put(
                store, stream: .worktreeSnapshot, sessionID: nil, owner: "writer-A", seq: UInt64(seq)))
        }
        let t = try await f.put(store, stream: .nativeTranscript, sessionID: "s1", seq: 1)
        func link(_ index: Int) -> HydrangeaHead {
            f.checkpoint(roots[index], retaining: (0..<index).map {
                f.retained(roots[$0], successor: roots[$0 + 1].manifestID)
            })
        }
        return ([.checkpoint(link(0))], [.checkpoint(link(1)), .advance(t), .checkpoint(link(2)), .checkpoint(link(3))])
    }

    // MARK: - Kill at every publication boundary

    @Test func deathAtEveryPublicationBoundaryOnlyOverPinsAndRetryConverges() async throws {
        let template = try ShardMetadataFixture()
        let chain = try await checkpointChain(template)
        _ = await template.store().publishHeads(chain.setup)
        let initial = try template.durable()

        let uninterrupted = try template.copy()
        #expect(await uninterrupted.store().publishHeads(chain.batch).allSatisfy { $0.isPublished })
        let final = try uninterrupted.durable()

        // Boundary 1: the ledger landed, the heads rename never happened.
        let torn = try template.copy()
        let tearing = torn.store(writeHeads: { _, _ in throw Killed() })
        let results = await tearing.publishHeads(chain.batch)
        #expect(results.allSatisfy { if case .failed = $0 { true } else { false } })
        let midway = try torn.durable()
        #expect(midway.heads == initial.heads)
        #expect(midway.ledger == final.ledger)
        // Over-pin only: everything either side needs is still a root.
        #expect(requiredRoots(midway).isSuperset(of: requiredRoots(initial)))
        #expect(requiredRoots(midway).isSuperset(of: requiredRoots(final).subtracting(final.heads.map(\.manifestID))))

        // A fresh process reads it strictly and the same batch, retried, converges.
        let reopened = torn.store()
        _ = try await reopened.strictWriterHeads(projectUUID: torn.project)
        _ = try await reopened.readRetentionLedger(project: torn.project)
        #expect(await reopened.publishHeads(chain.batch).allSatisfy { $0.isPublished })
        #expect(try torn.durable() == final)

        // Boundaries 0 and 2 are the two whole states; retrying the batch on the finished state
        // refuses every publication as stale and writes nothing.
        let finished = try uninterrupted.metadataIdentity()
        let retry = await uninterrupted.store().publishHeads(chain.batch)
        #expect(retry.allSatisfy { if case .rejected(HydrangeaStoreError.staleHead) = $0 { true } else { false } })
        #expect(try uninterrupted.metadataIdentity() == finished)
    }

    // MARK: - Torn files

    // MARK: - Cross-writer interference

    @Test func anotherWritersReplacementBetweenTransactionsIsNeverLost() async throws {
        let f = try ShardMetadataFixture()
        let external = HydrangeaHead(
            key: .init(projectUUID: f.project, stream: .nativeTranscript, sessionID: "external"),
            manifestID: "external-1", ownerGeneration: 1, snapshotSeq: 1)
        let interferer = Interferer(headsURL: f.headsURL, inject: external)
        let store = f.store(writeHeads: { try interferer.write($0, to: $1) })
        func head(_ project: UUID, _ session: String) -> HydrangeaHead {
            HydrangeaHead(
                key: .init(projectUUID: project, stream: .nativeTranscript, sessionID: session),
                manifestID: "\(session)-1", ownerGeneration: 1, snapshotSeq: 1)
        }
        // Warm every cache and the strict-load memo first: none of them may authorize the next write.
        _ = await store.writerHeads(projectUUID: f.project)
        _ = try await store.strictWriterHeads(projectUUID: f.project)
        let results = await store.publishHeads([
            .advance(head(f.project, "a")),  // txn 1 — another process rewrites heads.json after it
            .advance(head(f.otherProject, "x")),  // txn 2
            .advance(head(f.project, "b")),  // txn 3 — must start from the replaced file
        ])
        #expect(results.allSatisfy { $0.isPublished })
        let durable = try f.durable()
        #expect(durable.heads == [head(f.project, "a"), external, head(f.project, "b")])
        // A second store instance (another process) advancing in between is likewise kept.
        let other = f.store()
        try await other.advanceHead(head(f.project, "c"))
        try await store.advanceHead(head(f.project, "d"))
        #expect(try f.durable().heads.count == 5)
    }

    // MARK: - Legacy writer-lane migration

}

/// Writes heads normally, then — once, right after the first write to `headsURL` — replaces the
/// file as another process would, adding `inject`.
private final class Interferer: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private let headsURL: URL
    private let inject: HydrangeaHead

    init(headsURL: URL, inject: HydrangeaHead) {
        self.headsURL = headsURL
        self.inject = inject
    }

    func write(_ data: Data, to url: URL) throws {
        try HydrangeaDurableFileWriter.write(data, to: url)
        lock.lock()
        let fire = !done && url.standardizedFileURL == headsURL.standardizedFileURL
        if fire { done = true }
        lock.unlock()
        guard fire else { return }
        var heads = try JSONDecoder().decode([HydrangeaHead].self, from: data)
        heads.append(inject)
        try JSONEncoder().encode(heads).write(to: url, options: .atomic)
    }
}
