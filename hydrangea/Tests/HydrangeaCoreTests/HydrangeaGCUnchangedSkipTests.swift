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
    private actor Latch {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func open() {
            opened = true
            waiters.forEach { $0.resume() }
            waiters.removeAll()
        }
        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiters.append($0) }
        }
    }

    private final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func increment() { lock.withLock { count += 1 } }
    }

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

    @Test func anUnchangedProjectSkipsInNoTimeAfterOneCompletedPass() async throws {
        let (f, store) = try await quietProject()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let warmed = Count()
        await store.setGarbageCollectionWarmHook(every: 1) { _, _ in warmed.increment() }
        let reliefs = Count()
        await store.setGarbageCollectionPressureRelief { _ in reliefs.increment() }
        // A constant footprint, so "no footprint delta" is exact rather than noise-free by luck.
        await store.setGarbageCollectionFootprintReader { 1_000 }

        try await completedPassThenSkip(store, f)
        let full = try #require(await store.garbageCollectionPassStats(project: f.project))
        #expect(full.manifests == 2)
        let warmedByFull = warmed.value
        try await Task.sleep(for: .milliseconds(100))
        let reliefsByFull = reliefs.value
        let decodesBefore = await store.manifestDecodeCount

        for _ in 0..<3 {
            let skipped = await store.collectGarbage(project: f.project, mode: .orphanOnly)
            #expect(skipped.outcome == .skippedUnchanged)
            #expect(skipped.manifestFilesRemoved + skipped.shardFilesRemoved == 0)
            let stats = try #require(await store.garbageCollectionPassStats(project: f.project))
            #expect(stats.outcome == .skippedUnchanged)
            #expect(stats.abortedAt == "entry")
            #expect(stats.manifestsDecoded == 0)
            #expect(stats.elapsedSeconds < 0.25)
            #expect(stats.peakFootprintDeltaBytes ?? 0 == 0)
            #expect(stats.bytesFreed == 0)
            // The completing pass's figures ride along on the line, as the soak will read it.
            #expect(stats.manifests == 2)
            let line = stats.line
            #expect(line.contains(" outcome=skippedUnchanged "))
            #expect(line.contains(" abortedAt=entry"))
            #expect(line.contains(" decoded=0 "))
            #expect(!line.contains("busy="))
        }
        #expect(await store.manifestDecodeCount == decodesBefore)
        // Nothing was listed or warmed, so nothing was allocated to hand back.
        #expect(warmed.value == warmedByFull)
        try await Task.sleep(for: .milliseconds(100))
        #expect(reliefs.value == reliefsByFull)
        #expect(await store.garbageCollectionUnchangedSkips() == 3)
    }

    @Test func aReportOnlyPassHonoursTheSameCheck() async throws {
        let (f, store) = try await quietProject()
        defer { try? FileManager.default.removeItem(at: f.root) }

        try await completedPassThenSkip(store, f, mode: .reportOnly)
        #expect(await store.collectGarbage(project: f.project, mode: .reportOnly).outcome
            == .skippedUnchanged)

        // A report-only mark is no licence to skip a pass that would delete.
        let deleting = await store.collectGarbage(project: f.project, mode: .orphanOnly)
        #expect(deleting.outcome == .completed)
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

    @Test func aNewShardReEnablesAFullPass() async throws {
        let (f, store) = try await quietProject()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await completedPassThenSkip(store, f)

        let blob = Data("an orphan shard".utf8)
        try await store.putShard(
            ciphertext: blob, expectedID: HydrangeaCrypto.blobID(blob), projectUUID: f.project)
        #expect(await store.collectGarbage(project: f.project, mode: .orphanOnly).outcome
            == .completed)
    }

    @Test func aHeadAdvanceReEnablesAFullPass() async throws {
        let f = try ShardMetadataFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = f.store()
        let a = try await f.put(store, stream: .worktreeSnapshot, sessionID: "s1", seq: 1)
        let b = try await f.put(
            store, stream: .worktreeSnapshot, sessionID: "s1", seq: 2, parent: a.manifestID)
        try await store.advanceHead(a)
        try backdate(f)
        try await completedPassThenSkip(store, f)
        #expect(await store.collectGarbage(project: f.project, mode: .orphanOnly).outcome
            == .skippedUnchanged)

        try await store.advanceHead(b)
        let rerun = await store.collectGarbage(project: f.project, mode: .orphanOnly)
        #expect(rerun.outcome == .completed)
        #expect(await store.garbageCollectionPassStats(project: f.project)?.abortedAt == nil)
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

    @Test func aBlobComingOfAgeExpiresTheMarkWithoutAnyFilesystemChange() async throws {
        let (f, store) = try await quietProject()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await completedPassThenSkip(store, f)
        let mark = try #require(await store.garbageCollectionUnchangedMark(project: f.project))
        // The unreachable young manifest sets the mark's expiry about 48 h out.
        let expiry = try #require(mark.validUntil)
        #expect(expiry.timeIntervalSinceNow > 47 * 3600)

        // Same store, same files — later: before the expiry it skips, after it the manifest is
        // past the sweep floor and a full pass deletes it.
        let before = Date().addingTimeInterval(24 * 3600)
        #expect(await store.collectGarbage(project: f.project, mode: .orphanOnly, now: before)
            .outcome == .skippedUnchanged)
        let after = expiry.addingTimeInterval(60)
        let aged = await store.collectGarbage(project: f.project, mode: .orphanOnly, now: after)
        #expect(aged.outcome == .completed)
        #expect(aged.manifestFilesRemoved == 1)
    }

    @Test func aPassThatFreedSomethingLeavesNoMark() async throws {
        let f = try ShardMetadataFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = f.store()
        let a = try await f.put(store, stream: .worktreeSnapshot, sessionID: "s1", seq: 1)
        _ = try await f.put(store, stream: .worktreeSnapshot, sessionID: "orphan", seq: 1)
        try await store.advanceHead(a)
        // Files long past the 48 h floor, directories quiet.
        try backdate(f, filesBy: 100 * 3600)

        let freeing = await store.collectGarbage(project: f.project, mode: .orphanOnly)
        #expect(freeing.outcome == .completed)
        #expect(freeing.manifestFilesRemoved == 1)
        #expect(await store.garbageCollectionUnchangedMark(project: f.project) == nil)

        // Removing a file changed its directory: even once quiet, the next pass looks again
        // (and, finding nothing, is the one that records the mark).
        try backdate(f)
        #expect(await store.collectGarbage(project: f.project, mode: .orphanOnly).outcome
            == .completed)
        #expect(await store.garbageCollectionUnchangedMark(project: f.project) != nil)
        #expect(await store.collectGarbage(project: f.project, mode: .orphanOnly).outcome
            == .skippedUnchanged)
    }

    @Test func aProjectTouchedWithinTheSettleWindowRecordsNoMark() async throws {
        let f = try ShardMetadataFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let store = f.store()
        let a = try await f.put(store, stream: .worktreeSnapshot, sessionID: "s1", seq: 1)
        try await store.advanceHead(a)

        // Everything above happened moments ago: a change inside the same timestamp tick could
        // not be told apart from no change, so the pass completes without a mark. The window is
        // widened for this half so a loaded runner that takes over 2 s between the writes and the
        // second pass cannot age the fixture out of it and record a mark.
        await store.setGarbageCollectionUnchangedSettle(seconds: 3_600)
        #expect(await store.collectGarbage(project: f.project, mode: .orphanOnly).outcome
            == .completed)
        #expect(await store.garbageCollectionUnchangedMark(project: f.project) == nil)
        #expect(await store.collectGarbage(project: f.project, mode: .orphanOnly).outcome
            == .completed)

        // The settle window is a seam, not a different rule.
        await store.setGarbageCollectionUnchangedSettle(seconds: 0)
        #expect(await store.collectGarbage(project: f.project, mode: .orphanOnly).outcome
            == .completed)
        #expect(await store.collectGarbage(project: f.project, mode: .orphanOnly).outcome
            == .skippedUnchanged)
    }

    @Test func aDifferentAgeFloorOrModeIsNeverTreatedAsUnchanged() async throws {
        let (f, store) = try await quietProject()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await completedPassThenSkip(store, f)

        // Same files, but a floor of zero makes the young orphan eligible: a different answer.
        let eager = await store.collectGarbage(
            project: f.project, policy: HydrangeaRetention(sweepMinAge: 0), mode: .orphanOnly)
        #expect(eager.outcome == .completed)
        #expect(eager.manifestFilesRemoved == 1)
    }

    @Test func theSkipDoesNotTouchTheLease() async throws {
        let (f, store) = try await quietProject()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await completedPassThenSkip(store, f)

        let acquired = Latch()
        let release = Latch()
        let project = f.project
        let lease = Task {
            await store.withProjectActivity(project: project) {
                await acquired.open()
                await release.wait()
            }
        }
        await acquired.wait()
        let holderBefore = try #require(await store.oldestActivityLease(project: project))

        // Unchanged, so there is nothing a lease could be holding up: no window, no busy.
        let skipped = await store.collectGarbage(project: project, mode: .orphanOnly)
        #expect(skipped.outcome == .skippedUnchanged)
        let stats = try #require(await store.garbageCollectionPassStats(project: project))
        #expect(stats.busy == nil)
        #expect(stats.leaseHolder == nil)
        #expect(stats.leaseAgeMs == nil)
        #expect(stats.abortedBusy == false)
        #expect(await store.gcWanted(project: project) == false)
        // The lease is exactly as it was: still open, same holder.
        let holderAfter = try #require(await store.oldestActivityLease(project: project))
        #expect(holderAfter.holder == holderBefore.holder)
        #expect(holderAfter.ageMs >= holderBefore.ageMs)

        await release.open()
        await lease.value
        #expect(await store.oldestActivityLease(project: project) == nil)
    }

    @Test func aChangedProjectUnderALeaseIsStillTurnedAwayAsBusy() async throws {
        let (f, store) = try await quietProject()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await completedPassThenSkip(store, f)
        _ = try await f.put(store, stream: .worktreeSnapshot, sessionID: "s9", seq: 1)

        let acquired = Latch()
        let release = Latch()
        let project = f.project
        let lease = Task {
            await store.withProjectActivity(project: project) {
                await acquired.open()
                await release.wait()
            }
        }
        await acquired.wait()
        let skipped = await store.collectGarbage(project: project, mode: .orphanOnly)
        #expect(skipped.outcome == .skippedBusy)
        #expect(await store.garbageCollectionPassStats(project: project)?.busy == .activityLease)
        await release.open()
        await lease.value
    }
}
