import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// Canary 1037, host: GC on project 39E59D6F completed at 01:45 (90 s), 02:45 (93 s) and 04:45
/// (99 s, 530 MB footprint delta, `refs=389k graphBytes=92MB decoded=1`) — 519 s of GC in four
/// hours freeing under 300 KB, each pass rebuilding the whole reference graph although the memo
/// had avoided decoding a single manifest. A pass now starts by comparing what it reads (the
/// manifest and object fan-outs, heads.json, the retention ledger, the key, the mode and the age
/// floors) with what this process's last completed pass saw; when nothing differs, and nothing the
/// last pass found too young has come of age, it finishes `skippedUnchanged` at `abortedAt=entry`.
@Suite("Hydrangea shard store GC: unchanged since the last completed pass")
struct HydrangeaGCUnchangedSkipTests {

    /// Dates every directory under the project (and, when `files` is given, every file) in the
    /// past, so the settle rule that keeps a just-touched project from recording a mark does not
    /// apply: the tests drive it with real file times, not a faked clock.
    private func backdate(
        _ f: ShardMetadataFixture, directoriesBy seconds: TimeInterval = 100,
        filesBy fileSeconds: TimeInterval? = nil
    ) throws {
        let manager = FileManager.default
        let enumerator = try #require(manager.enumerator(atPath: f.projectDir.path))
        for case let relative as String in enumerator {
            let path = f.projectDir.appendingPathComponent(relative).path
            var isDirectory: ObjCBool = false
            _ = manager.fileExists(atPath: path, isDirectory: &isDirectory)
            if isDirectory.boolValue {
                try manager.setAttributes(
                    [.modificationDate: Date().addingTimeInterval(-seconds)], ofItemAtPath: path)
            } else if let fileSeconds {
                try manager.setAttributes(
                    [.modificationDate: Date().addingTimeInterval(-fileSeconds)], ofItemAtPath: path)
            }
        }
        try manager.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-seconds)],
            ofItemAtPath: f.projectDir.path)
        for file in [f.headsURL, f.ledgerURL] where manager.fileExists(atPath: file.path) {
            try manager.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-seconds)], ofItemAtPath: file.path)
        }
    }

    /// A project with a head and one unreachable (young) manifest, quiet for 100 s.
    private func quietProject() async throws -> (f: ShardMetadataFixture, store: HydrangeaShardStore) {
        let f = try ShardMetadataFixture()
        let store = f.store()
        let a = try await f.put(store, stream: .worktreeSnapshot, sessionID: "s1", seq: 1)
        _ = try await f.put(store, stream: .worktreeSnapshot, sessionID: "s2", seq: 1)
        try await store.advanceHead(a)
        try backdate(f)
        return (f, store)
    }

    /// The first, full pass: it completes and leaves the mark the passes after it are judged by.
    private func completedPassThenSkip(
        _ store: HydrangeaShardStore, _ f: ShardMetadataFixture, mode: HydrangeaGCMode = .orphanOnly
    ) async throws {
        let first = await store.collectGarbage(project: f.project, mode: mode)
        #expect(first.outcome == (mode == .reportOnly ? .reportOnly : .completed))
        #expect(await store.garbageCollectionUnchangedMark(project: f.project) != nil)
    }

    @Test func aNewManifestReEnablesAFullPass() async throws {
        let (f, store) = try await quietProject()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await completedPassThenSkip(store, f)
        #expect(await store.collectGarbage(project: f.project, mode: .orphanOnly).outcome
            == .skippedUnchanged)

        _ = try await f.put(store, stream: .worktreeSnapshot, sessionID: "s3", seq: 1)
        let rerun = await store.collectGarbage(project: f.project, mode: .orphanOnly)
        #expect(rerun.outcome == .completed)
        let stats = try #require(await store.garbageCollectionPassStats(project: f.project))
        #expect(stats.manifests == 3)
        #expect(stats.abortedAt == nil)

        // The directories just changed, so this pass could not trust its own look: it records no
        // mark, and the next one runs in full too. Once the project is quiet again it settles.
        #expect(await store.garbageCollectionUnchangedMark(project: f.project) == nil)
        #expect(await store.collectGarbage(project: f.project, mode: .orphanOnly).outcome
            == .completed)
        try backdate(f)
        #expect(await store.collectGarbage(project: f.project, mode: .orphanOnly).outcome
            == .completed)
        #expect(await store.collectGarbage(project: f.project, mode: .orphanOnly).outcome
            == .skippedUnchanged)
    }

    @Test func aRetentionLedgerChangeReEnablesAFullPass() async throws {
        let f = try ShardMetadataFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = f.store()
        let a = try await f.put(store, stream: .worktreeSnapshot, sessionID: "s1", seq: 1)
        let b = try await f.put(
            store, stream: .worktreeSnapshot, sessionID: "s1", seq: 2, parent: a.manifestID)
        try await store.advanceHead(a)
        try await store.advanceHeadWithRetention(
            f.checkpoint(b, retaining: [f.retained(a, successor: b.manifestID)]))
        try backdate(f)
        try await completedPassThenSkip(store, f)
        #expect(await store.collectGarbage(project: f.project, mode: .orphanOnly).outcome
            == .skippedUnchanged)

        // The store writes the ledger by rename onto its path: a new inode with the same bytes
        // is enough to leave "unchanged".
        let bytes = try Data(contentsOf: f.ledgerURL)
        try bytes.write(to: f.ledgerURL, options: .atomic)
        let rerun = await store.collectGarbage(project: f.project, mode: .orphanOnly)
        #expect(rerun.outcome == .completed)
        #expect(await store.garbageCollectionPassStats(project: f.project)?.abortedAt == nil)
    }

}
