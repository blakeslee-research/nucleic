import Foundation
import Testing

@testable import HydrangeaCore

/// The launch-time usage walk (canary 1028): one synchronous job over every file of every project
/// (300,000 to 600,000 on the largest), which held every URL and array Foundation returned until it
/// finished and registered nothing for a footprint peak to name. These pin what the cheaper walk
/// must not change — the measured figures — and what it adds: the `usage-walk` active task, the
/// `usage walk` line, and no growth in what one walk costs the next.
@Suite("Hydrangea shard store usage walk")
struct HydrangeaShardStoreUsageWalkTests {
    private let project = UUID(uuidString: "6F2A91C4-0B1C-4D3E-8F50-A5B6C7D8E9F0")!

    private func tempRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-usage-walk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeStore(root: URL) -> HydrangeaShardStore {
        HydrangeaShardStore(root: root, keyProvider: { _ in nil })
    }

    private func write(_ size: Int, to relative: String, in projectDir: URL) throws {
        let url = projectDir.appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: size).write(to: url)
    }

    /// The pre-change walk, verbatim in what it computes: a relative path array per entry and
    /// ``HydrangeaUsageAccount/Kind/init(relativePath:)`` on it.
    private func referenceAccount(_ projectDir: URL) throws -> HydrangeaUsageAccount {
        var account = HydrangeaUsageAccount(measuredAt: Date(timeIntervalSince1970: 0))
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]
        func walk(_ directory: URL, relative: [String]) throws {
            let entries = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: keys, options: [])
            for entry in entries {
                let values = try entry.resourceValues(forKeys: Set(keys))
                let path = relative + [entry.lastPathComponent]
                if values.isDirectory == true {
                    try walk(entry, relative: path)
                } else if values.isRegularFile == true, let size = values.fileSize {
                    let added = account.add(UInt64(size), kind: .init(relativePath: path))
                    #expect(added)
                } else {
                    Issue.record("unexpected entry \(entry.path)")
                }
            }
        }
        try walk(projectDir, relative: [])
        return account
    }

    /// Manifests, shards and quarantined files in nested fan-out directories, plus every shape
    /// that decides a file's kind: hidden files and directories, files directly under `objects/`,
    /// a `quarantine` that is not the parent, bookkeeping in the project directory, and a
    /// top-level directory that is neither `objects` nor `manifests`.
    private func populateSyntheticStore(_ projectDir: URL) throws {
        var size = 1
        func put(_ relative: String) throws {
            try write(size, to: relative, in: projectDir)
            size += 7
        }
        for fanout in ["00", "3f", "a9", "ff"] {
            for index in 0..<5 {
                try put("objects/\(fanout)/\(fanout)shard\(index)")
                try put("manifests/\(fanout)/\(fanout)manifest\(index)")
            }
            try put("objects/\(fanout)/.tmp-\(fanout)")
            try put("manifests/\(fanout)/.hidden")
        }
        for index in 0..<4 {
            try put("objects/quarantine/q\(index)")
            try put("manifests/quarantine/q\(index)")
        }
        try put("objects/quarantine/.tmp-q")
        try put("objects/loose-shard")
        try put("manifests/loose-manifest")
        try put("objects/ab/cd/ef/deeply-nested-shard")
        try put("manifests/ab/quarantine/nested-quarantine")
        try put("objects/quarantine/inner/not-the-parent")
        try put("objects/.stash/hidden-ancestor")
        try put("objects/.stash/quarantine/hidden-quarantine")
        try put("heads.json")
        try put("holding-ledger.json")
        try put(".project-secret")
        try put("scratch/quarantine/other-top-level")
        try put("scratch/file")
        try put(".staging/objects/ab/looks-like-a-shard")
    }

    @Test func measuredTotalsMatchThePreChangeWalkOnAFanoutStore() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        try populateSyntheticStore(projectDir)
        let expected = try referenceAccount(projectDir)
        // The fixture has to exercise every kind, or the comparison proves little.
        #expect(expected.shardCount > 0 && expected.manifestCount > 0 && expected.quarantinedCount > 0)
        #expect(expected.totalBytes > expected.blobBytes)

        let store = makeStore(root: root)
        let usage = await store.usage(project: project)
        #expect(usage.shardCount == expected.shardCount)
        #expect(usage.manifestCount == expected.manifestCount)
        #expect(usage.quarantinedCount == expected.quarantinedCount)
        #expect(usage.bytes == expected.blobBytes)
        let total = try await store.strictTotalUsage()
        #expect(total.bytesTotal == expected.totalBytes)
        #expect(total.bytesByProject == [project: expected.totalBytes])
        #expect(await store.usageMeasurementCount == 1)
    }

    // MARK: - Visibility

    // MARK: - Retention

    // MARK: - Persisted usage account (canary 1030: the walk ran before the node started)

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func bump() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    /// The walk's own count of the project, without the account file the walk leaves out.
    private func referenceTotals(_ projectDir: URL) throws -> (bytes: UInt64, files: Int) {
        var bytes: UInt64 = 0
        var files = 0
        let walker = try #require(FileManager.default.enumerator(
            at: projectDir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]))
        for case let url as URL in walker {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else { continue }
            if url.deletingLastPathComponent().standardizedFileURL == projectDir.standardizedFileURL,
               url.lastPathComponent == HydrangeaShardStore.usageAccountFileName
            { continue }
            bytes += UInt64(values.fileSize ?? 0)
            files += 1
        }
        return (bytes, files)
    }

    private func accountFile(_ projectDir: URL) -> URL {
        projectDir.appendingPathComponent(HydrangeaShardStore.usageAccountFileName)
    }

    private func readPersisted(_ projectDir: URL) throws -> HydrangeaPersistedUsageAccount {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(
            HydrangeaPersistedUsageAccount.self, from: Data(contentsOf: accountFile(projectDir)))
    }

    /// A synthetic project, measured once by a store that is then dropped, leaving its account on
    /// disk. The deferred re-measure of whatever restores it is held off for an hour.
    private func persistedProject() async throws -> (root: URL, projectDir: URL) {
        let root = try tempRoot()
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        try populateSyntheticStore(projectDir)
        let first = makeStore(root: root)
        _ = await first.usage(project: project)
        #expect(FileManager.default.fileExists(atPath: accountFile(projectDir).path))
        return (root, projectDir)
    }

    private func restoringStore(root: URL) async -> HydrangeaShardStore {
        let store = makeStore(root: root)
        await store.setUsageVerificationDelay(.seconds(3600))
        return store
    }

    @Test func aMatchingPersistedAccountIsRestoredWithoutWalking() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        try populateSyntheticStore(projectDir)
        let expected = try referenceAccount(projectDir)
        let first = makeStore(root: root)
        let measured = await first.usage(project: project)
        #expect(measured.bytes == expected.blobBytes)

        let persisted = try readPersisted(projectDir)
        #expect(persisted.version == HydrangeaShardStore.usageAccountFormatVersion)
        #expect(persisted.project == project)
        #expect(persisted.totalBytes == expected.totalBytes)
        #expect(persisted.blobBytes == expected.blobBytes)
        #expect(persisted.shardCount == expected.shardCount)
        #expect(persisted.manifestCount == expected.manifestCount)
        #expect(persisted.quarantinedCount == expected.quarantinedCount)
        #expect(persisted.fingerprint.directories.map(\.name).contains("objects"))

        let second = await restoringStore(root: root)
        let usage = await second.usage(project: project)
        #expect(usage.shardCount == expected.shardCount)
        #expect(usage.manifestCount == expected.manifestCount)
        #expect(usage.quarantinedCount == expected.quarantinedCount)
        #expect(usage.bytes == expected.blobBytes)
        let total = try await second.strictTotalUsage()
        #expect(total.bytesTotal == expected.totalBytes)
        // No walk: the seam that counts them, and the log line.
        #expect(await second.usageMeasurementCount == 0)
        #expect(await second.usageRestoreCount == 1)
        let line = try #require(await second.usageRestoreOutcomes[project])
        #expect(line.hasPrefix(
            "usage account: project=6F2A91C4 restored files=\(persisted.files)"
            + " bytes=\(expected.totalBytes) measuredAt="))
        #expect(await second.projectsAwaitingStrictUsage() == [project])
    }

    @Test func aMissingCorruptOrForeignAccountFallsBackToTheWalk() async throws {
        let (root, projectDir) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = try referenceTotals(projectDir)
        let url = accountFile(projectDir)

        func attempt(reason: String) async throws {
            let store = await restoringStore(root: root)
            #expect(try await store.strictTotalUsage().bytesTotal == expected.bytes)
            #expect(await store.usageRestoreCount == 0)
            #expect(await store.usageMeasurementCount == 1)
            let line = try #require(await store.usageRestoreOutcomes[project])
            #expect(line.contains("not restored reason=\(reason)"), "\(line)")
            // The fallback measure wrote a good file again.
            #expect((try? readPersisted(projectDir).totalBytes) == expected.bytes)
        }

        try Data("{ not json".utf8).write(to: url)
        try await attempt(reason: "corrupt")

        var foreign = try readPersisted(projectDir)
        foreign.version = HydrangeaShardStore.usageAccountFormatVersion + 1
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(foreign).write(to: url)
        try await attempt(reason: "format version \(foreign.version)")

        try FileManager.default.removeItem(at: url)
        try await attempt(reason: "missing")
    }

    /// Writes made while the deferred walk is between directories must land in the measured
    /// account exactly once, whichever side of the walk's position they fall on.
    @Test func writesDuringTheDeferredWalkAreNotLostOrCountedTwice() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        for fanout in 0..<256 {
            let hex = String(format: "%02x", fanout)
            try write(5, to: "objects/\(hex)/s", in: projectDir)
        }
        let first = makeStore(root: root)
        _ = await first.usage(project: project)
        let store = await restoringStore(root: root)
        _ = await store.usage(project: project)

        // One write between every two directories the walk lists, so every write demonstrably
        // landed while the walk was in flight, early (its directory still queued) and late (its
        // directory already listed).
        let writes = Counter()
        let inFlight = Counter()
        await store.setUsageWalkStepHook { [store] _, _ in
            let data = Data("blob-\(writes.count)-\(UUID().uuidString)".utf8)
            if await store.usageWalkInFlight { inFlight.bump() }
            try? await store.putShard(
                ciphertext: data, expectedID: HydrangeaCrypto.blobID(data), projectUUID: project)
            writes.bump()
        }
        #expect(await store.verifyRestoredUsage() == [project])
        #expect(writes.count > 100)
        #expect(inFlight.count == writes.count, "a write landed outside the walk")
        // Both branches ran: writes the walk would see were left to it, the others replayed.
        #expect(await store.usageObservedMutationCount > 0)
        #expect(await store.usageReplayedMutationCount > 0)
        let expected = try referenceTotals(projectDir)
        #expect(try await store.strictTotalUsage().bytesTotal == expected.bytes)
        #expect(await store.usage(project: project).shardCount == 256 + writes.count)
    }

    /// A restored account is trusted by the next launch only while nothing has changed. A session
    /// that changes the project before its strict measure lands (a crash loop, a quick quit)
    /// leaves nothing for the next launch to trust — the first mutation removed the file — since
    /// the deltas of that session would otherwise be missing from a file nothing rewrote. (Since
    /// 1041 the restore itself no longer consumes the file: see
    /// ``aRestoreThatChangesNothingLeavesTheFileForTheNextLaunch``.)
    @Test func aRestoredAccountIsNotTrustedAfterTheSessionChangedTheProject() async throws {
        let (root, projectDir) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let session = await restoringStore(root: root)
            _ = await session.usage(project: project)
            #expect(await session.usageRestoreCount == 1)
            #expect(FileManager.default.fileExists(atPath: accountFile(projectDir).path))
            // A delta of this session, then the store goes away before verifying.
            let data = Data("written by the session that never verified".utf8)
            try await session.putShard(
                ciphertext: data, expectedID: HydrangeaCrypto.blobID(data), projectUUID: project)
            await session.flushUsageAccounts(atQuit: false)  // the debounced flush, then the process dies: no clean quit
        }
        let expected = try referenceTotals(projectDir)
        let next = await restoringStore(root: root)
        #expect(try await next.strictTotalUsage().bytesTotal == expected.bytes)
        #expect(await next.usageRestoreCount == 0)
        #expect(await next.usageMeasurementCount == 1, "the next launch walked")
        #expect(await next.usageRestoreOutcomes[project]?.contains("reason=missing") == true)
    }

    // MARK: - A GC pass and the persisted account (canary 1032)

    private let gcKey = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0) }))

    private func makeKeyedStore(root: URL) -> HydrangeaShardStore {
        let held = gcKey
        return HydrangeaShardStore(root: root, keyProvider: { _ in held })
    }

    /// A project holding one headed history manifest with its shard, and an orphan manifest with
    /// two orphan shards between them, every blob old enough for an orphan pass to take. Returns
    /// how many files the orphans are.
    private func populateGCProject(root: URL) async throws -> Int {
        let crypto = HydrangeaCrypto(projectKey: gcKey)
        let store = makeKeyedStore(root: root)
        let project = project
        func shard(_ payload: String) async throws -> HydrangeaManifest.ShardRef {
            let sealed = try crypto.seal(Data(payload.utf8))
            try await store.putShard(
                ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: project)
            return .init(id: sealed.id, byteCount: UInt64(sealed.ciphertext.count))
        }
        func manifest(
            sessionID: String, seq: UInt64, shards: [HydrangeaManifest.ShardRef]
        ) async throws -> (id: String, manifest: HydrangeaManifest) {
            let manifest = HydrangeaManifest(
                project: .init(uuid: project), stream: .history, sessionID: sessionID,
                ownerDeviceID: "host-A", ownerGeneration: 1, snapshotSeq: seq,
                parentManifest: nil, payloadKind: .gitPack, shards: shards,
                createdAtMs: 1_752_000_000_000 + seq)
            let sealed = try manifest.sealed(with: crypto)
            try await store.putManifest(
                ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: project)
            return (sealed.id, manifest)
        }
        let kept = try await shard("kept shard")
        let headed = try await manifest(sessionID: "headed", seq: 1, shards: [kept])
        try await store.advanceHead(headed.manifest.head(manifestID: headed.id))
        let orphanShardA = try await shard("orphan shard a")
        let orphanShardB = try await shard("orphan shard b")
        _ = try await manifest(sessionID: "orphan", seq: 1, shards: [orphanShardA, orphanShardB])

        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        let old = Date(timeIntervalSinceNow: -7 * 24 * 3600)
        let walker = try #require(FileManager.default.enumerator(
            at: projectDir, includingPropertiesForKeys: [.isRegularFileKey]))
        while let url = walker.nextObject() as? URL {
            guard (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true,
                  url.pathExtension != "json"
            else { continue }
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }
        return 3
    }

    // MARK: - Launch-window quiet and handle bound (canary 1032)

    // MARK: - Size-aware deferral, chunks and pauses (canary 1037)

    // MARK: - Bulk directory listing (canary 1039)

    // MARK: - The kept account file and the deferred measure (canary 1041)
    //
    // 1041 on atlas: a launch restored five accounts and quit 90 s later with one verified; the
    // restore had deleted `usage-account.json` and the unverified accounts may not be written, so
    // the next launch found none and walked a 546k-file project (27.8 s) inside install. The file
    // now survives a restore and goes at the first change; a store in deferred mode never walks
    // inline — it schedules the chunked walk and answers "not measured yet".

    /// A store as production runs it: it never measures inline. The scheduled pass is held off for
    /// an hour so a test drives the walk by hand.
    private func deferredStore(root: URL) async -> HydrangeaShardStore {
        let store = makeStore(root: root)
        store.setUsageMeasurementDeferred(true)
        await store.setUsageVerificationDelay(.seconds(3600))
        return store
    }

    /// The crash-safety rule: the file goes *before* the first mutation it no longer describes.
    /// The removal seam of a collector pass runs inside the mutation's accounting, ahead of the
    /// removal itself, so stopping there is stopping between invalidation and mutation.
    @Test func firstMutationAfterRestoreInvalidatesThePersistedAccountBeforeTheMutationIsVisible()
        async throws
    {
        struct Stopped: Error {}
        final class Probe: @unchecked Sendable {
            private let lock = NSLock()
            private var seen: [Bool] = []
            func note(_ present: Bool) { lock.withLock { seen.append(present) } }
            var observations: [Bool] { lock.withLock { seen } }
        }

        // (1) Stop between the invalidation and the mutation: the file is already gone when the
        // first removal is attempted, and nothing was removed, so the next launch has nothing
        // stale to restore — it measures what is really there.
        do {
            let root = try tempRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let removable = try await populateGCProject(root: root)
            #expect(removable > 0)
            let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
            _ = await makeKeyedStore(root: root).usage(project: project)
            let account = accountFile(projectDir)
            #expect(FileManager.default.fileExists(atPath: account.path))

            let probe = Probe()
            let held = gcKey
            let store = HydrangeaShardStore(
                root: root, keyProvider: { _ in held },
                removeItem: { _ in
                    probe.note(FileManager.default.fileExists(atPath: account.path))
                    throw Stopped()
                })
            await store.setUsageVerificationDelay(.seconds(3600))
            _ = await store.usage(project: project)
            #expect(await store.usageRestoreCount == 1)
            #expect(FileManager.default.fileExists(atPath: account.path), "restoring keeps it")

            _ = await store.collectGarbage(
                project: project,
                policy: HydrangeaRetention(sweepMinAge: 3600, quarantineMinAge: 3600),
                mode: .orphanOnly, now: Date())
            let seen = probe.observations
            #expect(!seen.isEmpty, "the pass reached its first removal")
            #expect(seen.allSatisfy { !$0 }, "the file was gone before the first removal ran")
            #expect(!FileManager.default.fileExists(atPath: account.path))

            let next = await restoringStore(root: root)
            let expected = try referenceTotals(projectDir)
            #expect(try await next.strictTotalUsage().bytesTotal == expected.bytes)
            #expect(await next.usageRestoreCount == 0)
            #expect(await next.usageRestoreOutcomes[project]?.contains("reason=missing") == true)
        }

        // (2) Stop between the mutation and the next persist: the mutation is on disk, the
        // restored account was never written back, and the file is gone, so a later launch cannot
        // restore the account the mutation made stale.
        do {
            let (root, projectDir) = try await persistedProject()
            defer { try? FileManager.default.removeItem(at: root) }
            let session = await restoringStore(root: root)
            _ = await session.usage(project: project)
            #expect(FileManager.default.fileExists(atPath: accountFile(projectDir).path))
            let data = Data("written, then the process dies before any persist".utf8)
            try await session.putShard(
                ciphertext: data, expectedID: HydrangeaCrypto.blobID(data), projectUUID: project)
            #expect(!FileManager.default.fileExists(atPath: accountFile(projectDir).path))
            // (no flush: the process is killed here)
            let expected = try referenceTotals(projectDir)
            let next = await restoringStore(root: root)
            #expect(try await next.strictTotalUsage().bytesTotal == expected.bytes)
            #expect(await next.usageRestoreCount == 0)
        }
    }

    /// Every reader of the store's usage, and what it does while the project is unmeasured: none
    /// reads unknown as zero where a decision hangs on it.
    @Test func consumersTreatAnUnmeasuredProjectAsUnknownNotZero() async throws {
        // The strict total (budget, trace admission, replication): throws.
        let plain = try tempRoot()
        defer { try? FileManager.default.removeItem(at: plain) }
        try populateSyntheticStore(
            plain.appendingPathComponent(project.uuidString, isDirectory: true))
        let totals = await deferredStore(root: plain)
        await #expect(throws: HydrangeaUsageNotYetMeasured.self) {
            _ = try await totals.strictTotalUsage()
        }

        // Eviction preparation: refused as unreadable, with nothing retracted or journaled.
        let gcRoot = try tempRoot()
        defer { try? FileManager.default.removeItem(at: gcRoot) }
        _ = try await populateGCProject(root: gcRoot)
        let evicting = makeKeyedStore(root: gcRoot)
        evicting.setUsageMeasurementDeferred(true)
        await evicting.setUsageVerificationDelay(.seconds(3600))
        let digest = try await evicting.headsDigest(project: project)
        let headsBefore = await evicting.heads(projectUUID: project).count
        switch await evicting.prepareEviction(project: project, expectedHeadsDigest: digest) {
        case .unreadable(let message):
            #expect(message.contains("usage not yet measured"), "\(message)")
        default:
            Issue.record("an eviction was prepared against an unmeasured project")
        }
        #expect(await evicting.heads(projectUUID: project).count == headsBefore)
        #expect(!FileManager.default.fileExists(
            atPath: gcRoot.appendingPathComponent("eviction-history.json").path))

        // The service budget: unknown usage advertises nothing, accepts nothing, and flags no
        // pressure — then, when the walk lands and the handler runs, evaluates from the figures.
        let serviceRoot = try tempRoot()
        defer { try? FileManager.default.removeItem(at: serviceRoot) }
        try populateSyntheticStore(
            serviceRoot.appendingPathComponent(project.uuidString, isDirectory: true))
        let service = await MainActor.run {
            HydrangeaService.unsafeUnlatchedForTesting(
                root: serviceRoot, ownerDeviceID: { "host-A" },
                volumeFreeProvider: { 1 << 40 })
        }
        let store = await service.store
        store.setUsageMeasurementDeferred(true)
        await store.setUsageVerificationDelay(.seconds(3600))
        await service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .optimize, capBytes: 1 << 30, snapshotSeconds: 60, revision: 1))
        let unknown = try #require(await service.currentStorageAdvertisement())
        #expect(!unknown.acceptsNewPlacements)
        #expect(unknown.advertisedRemainingBytes == 0)
        #expect(await store.usageInlineMeasureCount == 0)
        #expect(await store.verifyRestoredUsage() == [project])
        await store.notifyUsageVerification()
        let known = try #require(await service.currentStorageAdvertisement())
        #expect(known.acceptsNewPlacements)
        #expect(known.advertisedRemainingBytes > 0)

        // The display read answers empty without walking; only diagnostics read it.
        #expect(await totals.usage(project: project).isEmpty)
        #expect(await totals.usageInlineMeasureCount == 0)
    }

    // MARK: - 1043: what a clean quit keeps, and the order of the paced walk

    private func putBlob(_ text: String, into store: HydrangeaShardStore) async throws {
        let data = Data(text.utf8)
        try await store.putShard(
            ciphertext: data, expectedID: HydrangeaCrypto.blobID(data), projectUUID: project)
    }

    /// The crash rule: the file is rewritten only by the quit flush or a landed walk, and a change
    /// after the quit flush removes it again before it happens, so a crash anywhere leaves no file.
    @Test func aCrashAfterAMutationLeavesNoFileEvenAfterAQuitFlush() async throws {
        // Mutation, then the process dies: no file (the first mutation removed it).
        do {
            let (root, projectDir) = try await persistedProject()
            defer { try? FileManager.default.removeItem(at: root) }
            let session = await restoringStore(root: root)
            _ = await session.usage(project: project)
            try await putBlob("written, then the process dies", into: session)
            #expect(!FileManager.default.fileExists(atPath: accountFile(projectDir).path))
            let next = await restoringStore(root: root)
            _ = try await next.strictTotalUsage()
            #expect(await next.usageRestoreCount == 0)
            #expect(await next.usageRestoreOutcomes[project]?.contains("reason=missing") == true)
        }
        // Quit flush, then another change lands before the process is gone, then it dies.
        do {
            let (root, projectDir) = try await persistedProject()
            defer { try? FileManager.default.removeItem(at: root) }
            let session = await restoringStore(root: root)
            _ = await session.usage(project: project)
            try await putBlob("before the quit flush", into: session)
            await session.flushUsageAccounts()
            #expect(FileManager.default.fileExists(atPath: accountFile(projectDir).path))
            try await putBlob("after the quit flush, before the process is gone", into: session)
            #expect(!FileManager.default.fileExists(atPath: accountFile(projectDir).path),
                    "the file a quit flush wrote is as stale as a restored one after the next change")
            let expected = try referenceTotals(projectDir)
            let next = await restoringStore(root: root)
            #expect(try await next.strictTotalUsage().bytesTotal == expected.bytes)
            #expect(await next.usageRestoreCount == 0)
        }
    }

}
