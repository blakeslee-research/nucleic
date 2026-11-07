import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// The ledger's per-project fold cache (keyed by the chain head's manifest id): a pure append
/// folds only the new tail, an unchanged head reads nothing, and a chain that does not extend the
/// cached head refolds from scratch. Every case is judged against a fresh ledger over the same
/// store, whose cache is empty and so is by construction the uncached fold.
@Suite("Hydrangea lock ledger fold cache", .serialized)
struct HydrangeaLockLedgerFoldCacheTests {
    private let projectUUID = UUID(uuidString: "5C1D0E2F-3A4B-4C5D-8E6F-0A1B2C3D4E5F")!
    private let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0 &+ 11) }))
    private var project: HydrangeaManifest.ProjectRef { .init(uuid: projectUUID) }

    private func makeLedger(
        root: URL, name: String = "store"
    ) -> (store: HydrangeaShardStore, ledger: HydrangeaLockLedger) {
        let store = HydrangeaShardStore(
            root: root.appendingPathComponent(name, isDirectory: true), keyProvider: { [key] _ in key })
        return (store, HydrangeaLockLedger(store: store, keyProvider: { [key] _ in key }))
    }

    private func tempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-lock-fold-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The uncached fold: a new ledger over the same store has no cache.
    private func uncachedFold(_ store: HydrangeaShardStore, project uuid: UUID? = nil) async throws
        -> HydrangeaLockFold
    {
        let fresh = HydrangeaLockLedger(store: store, keyProvider: { [key] _ in key })
        return try await fresh.fold(projectUUID: uuid ?? projectUUID)
    }

    private func acquire(_ session: String, _ path: String) -> HydrangeaLockEvent {
        .init(kind: .acquired, domainRef: "dev", sessionID: session, deviceID: "h", paths: [path])
    }

    /// Append a manifest the ledger's own `append` would refuse to build — an arbitrary parent —
    /// so a head that does not extend the cached one can be published.
    @discardableResult
    private func appendRaw(
        _ event: HydrangeaLockEvent, to store: HydrangeaShardStore, parent: String?,
        generation: UInt64, seq: UInt64
    ) async throws -> HydrangeaHead {
        let crypto = HydrangeaCrypto(projectKey: key)
        var stamped = event
        stamped.ledgerSeq = seq
        let payload = try CBOREncoder().encode(stamped)
        let shards = try await HydrangeaPayload.shard(
            payload, projectUUID: projectUUID, crypto: crypto, store: store)
        let manifest = HydrangeaManifest(
            project: project, stream: .lock, sessionID: nil, branch: stamped.domainRef,
            ownerDeviceID: "h", ownerGeneration: generation, snapshotSeq: seq,
            parentManifest: parent, payloadKind: .lockEvent, shards: shards,
            createdAtMs: UInt64(Date().timeIntervalSince1970 * 1000))
        let sealed = try manifest.sealed(with: crypto)
        try await store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: projectUUID)
        let head = manifest.head(manifestID: sealed.id)
        try await store.advanceHead(head)
        return head
    }

    // MARK: - Pure fold continuation

    @Test func continuingTheFoldEqualsFoldingTheWhole() {
        let entries: [HydrangeaLockLedgerEntry] = [
            .init(generation: 1, event: .init(
                kind: .acquired, domainRef: "dev", sessionID: "A", deviceID: "h", paths: ["x"], ledgerSeq: 1)),
            .init(generation: 1, event: .init(
                kind: .queued, domainRef: "dev", sessionID: "B", deviceID: "h", paths: ["x"], ledgerSeq: 2)),
            .init(generation: 2, event: .init(kind: .authorityChanged, deviceID: "h2", ledgerSeq: 1)),
            .init(generation: 2, event: .init(
                kind: .released, domainRef: "dev", sessionID: "A", deviceID: "h", paths: ["x"], ledgerSeq: 2)),
        ]
        let whole = HydrangeaLockLedger.fold(entries)
        for split in 0...entries.count {
            let head = HydrangeaLockLedger.fold(Array(entries[..<split]))
            let continued = HydrangeaLockLedger.fold(Array(entries[split...]), from: head)
            #expect(continued == whole, "split at \(split)")
        }
    }

    // MARK: - Store-backed cache

    /// Append-only growth — including a generation bump and a compaction snapshot — folds to
    /// exactly the uncached result after every append, decoding exactly one new manifest each time.
    @Test func appendOnlyTailFoldsEqualAFullFold() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, ledger) = makeLedger(root: root)

        let steps: [(HydrangeaLockEvent, generation: UInt64, compact: Bool)] = [
            (acquire("A", "x"), 1, false),
            (acquire("B", "y"), 1, false),
            (.init(kind: .queued, domainRef: "dev", sessionID: "C", deviceID: "h", paths: ["x"]), 1, false),
            (.init(kind: .authorityChanged, deviceID: "h2"), 2, false),  // generation bump
            (acquire("D", "z"), 2, false),
            (acquire("E", "w"), 2, true),  // followed by a compaction snapshot
            (.init(kind: .released, domainRef: "dev", sessionID: "D", deviceID: "h", paths: ["z"]), 2, false),
        ]
        var reads = 0
        for (index, step) in steps.enumerated() {
            _ = try await ledger.append(
                step.0, project: project, ownerDeviceID: "h", generation: step.generation)
            var cached = try await ledger.fold(projectUUID: projectUUID)
            reads += 1
            #expect(await ledger.foldManifestReads == reads, "append \(index): tail only")
            #expect(cached == (try await uncachedFold(store)), "append \(index)")

            if step.compact {
                _ = try await ledger.compact(
                    project: project, ownerDeviceID: "h", generation: step.generation)
                cached = try await ledger.fold(projectUUID: projectUUID)
                reads += 1  // compact's own fold is a cache hit; the snapshot is one new manifest
                #expect(await ledger.foldManifestReads == reads, "snapshot: tail only")
                #expect(cached == (try await uncachedFold(store)), "snapshot")
            }
        }
    }

    @Test func unchangedHeadReadsNothing() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, ledger) = makeLedger(root: root)
        for session in ["A", "B", "C"] {
            _ = try await ledger.append(
                acquire(session, session), project: project, ownerDeviceID: "h", generation: 1)
        }
        let first = try await ledger.fold(projectUUID: projectUUID)
        let readsAfterFirst = await ledger.foldManifestReads
        #expect(readsAfterFirst == 3)
        for _ in 0..<10 {
            #expect(try await ledger.fold(projectUUID: projectUUID) == first)
        }
        #expect(await ledger.foldManifestReads == readsAfterFirst)
    }

    /// A head whose parent is an *ancestor* of the cached head — the cached chain was cut back
    /// and regrown — never meets the cached id, so it refolds from scratch.
    @Test func truncatedAndRegrownChainRefolds() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, ledger) = makeLedger(root: root)
        let first = try await ledger.append(
            acquire("A", "x"), project: project, ownerDeviceID: "h", generation: 1)
        for session in ["B", "C"] {
            _ = try await ledger.append(
                acquire(session, session), project: project, ownerDeviceID: "h", generation: 1)
        }
        let before = try await ledger.fold(projectUUID: projectUUID)
        #expect(before.domains["dev"]?.held.keys.sorted() == ["B", "C", "x"])
        let readsBefore = await ledger.foldManifestReads

        // Generation 2 re-parented onto the first manifest: B and C are no longer in the chain.
        try await appendRaw(
            acquire("Z", "z"), to: store, parent: first.manifestID, generation: 2, seq: 1)
        let after = try await ledger.fold(projectUUID: projectUUID)
        #expect(after == (try await uncachedFold(store)))
        #expect(after.domains["dev"]?.held.keys.sorted() == ["x", "z"])
        #expect(await ledger.foldManifestReads - readsBefore == 2)  // new head + first, from scratch
    }

    @Test func replacedChainRefolds() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, ledger) = makeLedger(root: root)
        for session in ["A", "B"] {
            _ = try await ledger.append(
                acquire(session, session), project: project, ownerDeviceID: "h", generation: 1)
        }
        _ = try await ledger.fold(projectUUID: projectUUID)
        let readsBefore = await ledger.foldManifestReads

        try await appendRaw(acquire("Q", "q"), to: store, parent: nil, generation: 2, seq: 1)
        let after = try await ledger.fold(projectUUID: projectUUID)
        #expect(after == (try await uncachedFold(store)))
        #expect(after.domains["dev"]?.held.keys.sorted() == ["q"])
        #expect(await ledger.foldManifestReads - readsBefore == 1)
    }

    @Test func projectsDoNotShareACachedFold() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, ledger) = makeLedger(root: root)
        let other = UUID(uuidString: "6D2E1F30-4B5C-4D6E-9F70-1B2C3D4E5F60")!
        _ = try await ledger.append(
            acquire("A", "x"), project: project, ownerDeviceID: "h", generation: 1)
        _ = try await ledger.append(
            acquire("B", "y"), project: .init(uuid: other), ownerDeviceID: "h", generation: 1)
        _ = try await ledger.append(
            acquire("C", "w"), project: .init(uuid: other), ownerDeviceID: "h", generation: 1)

        let mine = try await ledger.fold(projectUUID: projectUUID)
        let theirs = try await ledger.fold(projectUUID: other)
        #expect(mine.domains["dev"]?.held.keys.sorted() == ["x"])
        #expect(theirs.domains["dev"]?.held.keys.sorted() == ["w", "y"])
        #expect(mine == (try await uncachedFold(store)))
        #expect(theirs == (try await uncachedFold(store, project: other)))
        // Both now cached: refolding either reads nothing.
        let reads = await ledger.foldManifestReads
        _ = try await ledger.fold(projectUUID: projectUUID)
        _ = try await ledger.fold(projectUUID: other)
        #expect(await ledger.foldManifestReads == reads)
    }
}
