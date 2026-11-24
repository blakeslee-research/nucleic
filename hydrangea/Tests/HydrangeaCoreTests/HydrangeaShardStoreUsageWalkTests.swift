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

    /// A scheduled pass of `store` never waits for the process-wide launch window: suites running
    /// in parallel keep `HydrangeaActiveTasks.shared` busy (`gc project=`, `durability-pass` in
    /// the young test process), and a pass held there keeps its `usage-walk` task registered for
    /// up to the 300 s quiet cap. For tests of the scheduling, not of the gate.
    private func pinQuiet(_ store: HydrangeaShardStore) async {
        await store.setUsageVerificationQuietGate { true }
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

    /// Canary 1029: one directory holding hundreds of thousands of entries, which a whole-directory
    /// listing materialised in one array. Streamed in 2,048-entry batches, the totals must still be
    /// the old walk's — 50,000 manifests flat under `manifests/`, with hidden files, a flat
    /// `quarantine/`, and subdirectories met part-way through the batches.
    @Test func aFlatDirectoryOfFiftyThousandManifestsMeasuresLikeThePreChangeWalk() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        let manifests = projectDir.appendingPathComponent("manifests", isDirectory: true)
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: manifests, withIntermediateDirectories: true)
        let flatCount = 50_000
        for index in 0..<flatCount {
            let path = manifests.appendingPathComponent("m\(index)").path
            #expect(fileManager.createFile(atPath: path, contents: Data(repeating: 0x5A, count: 1 + index % 9)))
            // Subdirectories surface between batches, not only at the ends.
            if index % 12_500 == 0 {
                try write(3 + index / 12_500, to: "manifests/sub\(index)/nested", in: projectDir)
            }
        }
        for index in 0..<10 {
            #expect(fileManager.createFile(
                atPath: manifests.appendingPathComponent(".hidden\(index)").path,
                contents: Data(repeating: 0x5A, count: 20)))
        }
        for index in 0..<3_000 {
            try write(2, to: "manifests/quarantine/q\(index)", in: projectDir)
        }
        try write(5, to: "objects/aa/shard", in: projectDir)
        try write(7, to: "heads.json", in: projectDir)

        let expected = try referenceAccount(projectDir)
        #expect(expected.manifestCount >= flatCount)
        #expect(expected.quarantinedCount == 3_000)

        let store = makeStore(root: root)
        let usage = await store.usage(project: project)
        #expect(usage.manifestCount == expected.manifestCount)
        #expect(usage.shardCount == expected.shardCount)
        #expect(usage.quarantinedCount == expected.quarantinedCount)
        #expect(usage.bytes == expected.blobBytes)
        let total = try await store.strictTotalUsage()
        #expect(total.bytesTotal == expected.totalBytes)
        #expect(await store.usageMeasurementCount == 1)
    }

    @Test func aMissingProjectDirectoryMeasuresEmptyWithoutAWalk() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore(root: root)
        #expect(await store.usage(project: project).isEmpty)
    }

    @Test func anUnsupportedEntryStillFailsTheWholeMeasurement() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        try write(10, to: "objects/aa/shard", in: projectDir)
        try FileManager.default.createSymbolicLink(
            at: projectDir.appendingPathComponent("objects/aa/link"),
            withDestinationURL: projectDir.appendingPathComponent("objects/aa/shard"))
        let store = makeStore(root: root)
        await #expect(throws: HydrangeaStoreError.self) { try await store.strictTotalUsage() }
    }

    // MARK: - Visibility

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [[String]] = []
        func note(_ snapshot: [String]) { lock.withLock { names.append(snapshot) } }
        var all: [[String]] { lock.withLock { names } }
    }

    /// The footprint reader runs inside the walk, so it sees the registry as the walk leaves it.
    @Test func theWalkRegistersAsAnActiveTaskForItsDurationOnly() async throws {
        // A project of its own: the registry is process-wide, and the suite's other tests walk
        // the shared `project` in parallel, under the very task name asserted gone below.
        let project = UUID()
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        try populateSyntheticStore(projectDir)
        let store = makeStore(root: root)
        let seen = Seen()
        await store.setGarbageCollectionFootprintReader {
            seen.note(HydrangeaActiveTasks.shared.names)
            return nil
        }
        _ = await store.usage(project: project)

        let expectedName = "usage-walk project=\(project.uuidString.prefix(8))"
        #expect(!seen.all.isEmpty)
        #expect(seen.all.allSatisfy { $0.contains(expectedName) })
        #expect(!HydrangeaActiveTasks.shared.names.contains(expectedName))
    }

    @Test func aFailedWalkStillClearsItsActiveTask() async throws {
        // A project of its own, as above: the suite walks the shared `project` in parallel.
        let project = UUID()
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        try write(10, to: "objects/aa/shard", in: projectDir)
        try FileManager.default.createSymbolicLink(
            at: projectDir.appendingPathComponent("objects/aa/link"),
            withDestinationURL: projectDir.appendingPathComponent("objects/aa/shard"))
        let store = makeStore(root: root)
        _ = try? await store.strictTotalUsage()
        #expect(!HydrangeaActiveTasks.shared.names.contains(
            "usage-walk project=\(project.uuidString.prefix(8))"))
    }

    @Test func theUsageWalkLineNamesTheProjectAndItsFigures() {
        #expect(
            HydrangeaShardStore.usageWalkLine(
                project: project, files: 12, directories: 5, bytes: 3456, elapsedMs: 78,
                peakFootprintDeltaBytes: 9000)
                == "usage walk: project=6F2A91C4 files=12 dirs=5 bytes=3456 elapsedMs=78"
                + " peakFootprintDeltaBytes=9000")
        #expect(
            HydrangeaShardStore.usageWalkLine(
                project: project, files: 0, directories: 0, bytes: 0, elapsedMs: 0,
                peakFootprintDeltaBytes: nil)
                .hasSuffix(" peakFootprintDeltaBytes=n/a"))
    }

    // MARK: - Retention

    /// Walks a fresh store over `root` and returns the footprint it cost, nil where it cannot be
    /// read. The walk's own samples are the peak.
    private func walkFootprintDelta(root: URL) async throws -> (delta: UInt64?, total: UInt64) {
        let store = makeStore(root: root)
        let before = HydrangeaProcessMemory.current()?.physFootprintBytes
        let total = try await store.strictTotalUsage().bytesTotal
        let after = HydrangeaProcessMemory.current()?.physFootprintBytes
        let delta = before.flatMap { start in after.map { $0 > start ? $0 - start : 0 } }
        return (delta, total)
    }

    /// A walk that kept its per-file objects would cost the second run as much as the first, and
    /// each in proportion to the store. The footprint is only readable on Darwin, and is
    /// process-wide, so the comparison is asserted only for the serial verification run
    /// (`HYDRANGEA_MEMORY_BUDGETS=1`); the figures are always printed.
    @Test func aSecondWalkOfALargeStoreCostsNoMoreThanTheFirst() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        let fileManager = FileManager.default
        let payload = Data(repeating: 0x5A, count: 16)
        for fanout in 0..<256 {
            let hex = String(format: "%02x", fanout)
            for kind in ["objects", "manifests"] {
                let directory = projectDir.appendingPathComponent("\(kind)/\(hex)", isDirectory: true)
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                for index in 0..<40 {
                    try payload.write(to: directory.appendingPathComponent("\(hex)-\(index)"))
                }
            }
        }
        // 256 fan-outs of 40 files under each of two directories.
        let files = 256 * 40 * 2
        #expect(files == 20_480)

        let first = try await walkFootprintDelta(root: root)
        let second = try await walkFootprintDelta(root: root)
        #expect(first.total == UInt64(files * payload.count))
        #expect(second.total == first.total)
        print(
            "usage walk budget: files=\(files) firstDeltaBytes=\(first.delta.map(String.init) ?? "n/a") "
                + "secondDeltaBytes=\(second.delta.map(String.init) ?? "n/a")")
        #if canImport(Darwin)
        if ProcessInfo.processInfo.environment["HYDRANGEA_MEMORY_BUDGETS"] == "1" {
            let firstDelta = try #require(first.delta)
            let secondDelta = try #require(second.delta)
            // The second walk reuses what the first left free, so it must not need more. A
            // megabyte of slack covers sampling noise.
            #expect(
                secondDelta <= firstDelta + 1024 * 1024,
                "second walk \(secondDelta) B against the first's \(firstDelta) B")
        }
        #else
        #expect(first.delta == nil && second.delta == nil)
        #endif
    }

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

    @Test func theAccountFileIsNotPartOfTheFiguresItRecords() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        try populateSyntheticStore(projectDir)
        let store = makeStore(root: root)
        _ = await store.usage(project: project)
        // A second full measure, with the account file now in the project directory, agrees.
        let again = makeStore(root: root)
        await again.setUsageVerificationDelay(.seconds(3600))
        let reference = try referenceTotals(projectDir)
        #expect(try await again.strictTotalUsage().bytesTotal == reference.bytes)
        // (Restoring spent the file already; a store that finds none walks.)
        try? FileManager.default.removeItem(at: accountFile(projectDir))
        let fresh = makeStore(root: root)
        #expect(try await fresh.strictTotalUsage().bytesTotal == reference.bytes)
        #expect(await fresh.usageMeasurementCount == 1)
    }

    @Test func aChangedTopLevelModificationTimeInvalidatesTheAccount() async throws {
        let (root, projectDir) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = try referenceTotals(projectDir)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -12_345)],
            ofItemAtPath: projectDir.appendingPathComponent("objects").path)

        let store = await restoringStore(root: root)
        #expect(try await store.strictTotalUsage().bytesTotal == expected.bytes)
        #expect(await store.usageRestoreCount == 0)
        #expect(await store.usageMeasurementCount == 1)
        let line = try #require(await store.usageRestoreOutcomes[project])
        #expect(line == "usage account: project=6F2A91C4 not restored reason=fingerprint mismatch (objects mtime)")
        #expect(await store.projectsAwaitingStrictUsage().isEmpty)
    }

    @Test func anEntryAddedToTheProjectDirectoryInvalidatesTheAccount() async throws {
        let (root, projectDir) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(9, to: "stray-file", in: projectDir)
        let expected = try referenceTotals(projectDir)
        let store = await restoringStore(root: root)
        #expect(try await store.strictTotalUsage().bytesTotal == expected.bytes)
        #expect(await store.usageRestoreCount == 0)
        #expect(await store.usageRestoreOutcomes[project]?.contains("project entries") == true)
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

    @Test func theDeferredStrictMeasureReplacesTheRestoredTotals() async throws {
        let (root, projectDir) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let restoredTotal = try readPersisted(projectDir).totalBytes
        // Behind the store's back, inside an existing fan-out directory: the fingerprint, which
        // reads only the top-level directories, still matches.
        try write(777, to: "objects/00/added-behind-the-back", in: projectDir)
        let expected = try referenceTotals(projectDir)
        #expect(expected.bytes == restoredTotal + 777)

        let store = await restoringStore(root: root)
        // Until the walk lands, every reader is served the restored account.
        #expect(try await store.strictTotalUsage().bytesTotal == restoredTotal)
        #expect(await store.usageMeasurementCount == 0)

        let settled = await store.verifyRestoredUsage()
        #expect(settled == [project])
        #expect(await store.usageMeasurementCount == 1)
        #expect(try await store.strictTotalUsage().bytesTotal == expected.bytes)
        #expect(await store.projectsAwaitingStrictUsage().isEmpty)
        // And the file now describes the measured account, which the next launch trusts.
        #expect(try readPersisted(projectDir).totalBytes == expected.bytes)
        #expect(try readPersisted(projectDir).files == expected.files)
        let next = await restoringStore(root: root)
        #expect(try await next.strictTotalUsage().bytesTotal == expected.bytes)
        #expect(await next.usageRestoreCount == 1)
        // A measured account ages out like any other: it is not marked restored again.
        #expect(await store.verifyRestoredUsage().isEmpty)
    }

    @Test func theScheduledStrictMeasureRunsAfterTheDelayAndCallsTheHandler() async throws {
        let (root, projectDir) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(321, to: "objects/00/added-behind-the-back", in: projectDir)
        let expected = try referenceTotals(projectDir)

        let store = makeStore(root: root)
        await store.setUsageVerificationDelay(.milliseconds(300))
        await pinQuiet(store)
        let landed = Counter()
        await store.setUsageVerificationHandler { landed.bump() }
        _ = try await store.strictTotalUsage()
        // Restored, not walked, and nothing has run yet.
        #expect(await store.usageRestoreCount == 1)
        #expect(await store.usageMeasurementCount == 0)
        #expect(landed.count == 0)

        for _ in 0..<200 where landed.count == 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(landed.count == 1)
        #expect(await store.usageMeasurementCount == 1)
        #expect(try await store.strictTotalUsage().bytesTotal == expected.bytes)
    }

    @Test func theServiceBudgetIsEvaluatedFromTheRestoredAccountThenAgainWhenTheMeasureLands() async throws {
        let (root, projectDir) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        try write(111, to: "objects/00/added-behind-the-back", in: projectDir)
        let evaluations = Counter()
        let service = await MainActor.run {
            HydrangeaService.unsafeUnlatchedForTesting(
                root: root, ownerDeviceID: { "host-A" },
                volumeFreeProvider: { evaluations.bump(); return 1 << 40 })
        }
        let store = await service.store
        // Held off for an hour: the scheduled pass cannot run, so the count below is exact and
        // the pass is driven by hand.
        await store.setUsageVerificationDelay(.seconds(3600))

        await service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .optimize, capBytes: 1 << 30, snapshotSeconds: 60, revision: 1))
        // The install evaluated once, off the restored account, without a walk.
        #expect(evaluations.count == 1)
        #expect(await store.usageRestoreCount == 1)
        #expect(await store.usageMeasurementCount == 0)

        #expect(await store.verifyRestoredUsage() == [project])
        // The walk itself evaluates nothing; the handler the service bound does, once.
        #expect(evaluations.count == 1)
        await store.notifyUsageVerification()
        #expect(evaluations.count == 2)
        await store.notifyUsageVerification()
        #expect(evaluations.count == 2, "a project is reported once")
        #expect(await store.usageMeasurementCount == 1)
        #expect(await store.projectsAwaitingStrictUsage().isEmpty)
    }

    @Test func theTraceStoreBindsTheSameBudgetHandlerAndTheServiceFlushesBoth() async throws {
        let root = try tempRoot()
        let traceRoot = try tempRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: traceRoot)
        }
        let traceProjectDir = traceRoot.appendingPathComponent(project.uuidString, isDirectory: true)
        try populateSyntheticStore(traceProjectDir)
        let first = makeStore(root: traceRoot)
        _ = await first.usage(project: project)

        let evaluations = Counter()
        let service = await MainActor.run {
            HydrangeaService.unsafeUnlatchedForTesting(
                root: root, ownerDeviceID: { "host-A" },
                volumeFreeProvider: { evaluations.bump(); return 1 << 40 })
        }
        let trace = await restoringStore(root: traceRoot)
        await service.bindAuxiliaryUsageVerification(of: trace)
        await service.updatePolicy(HydrangeaServiceStoragePolicy(
            role: .optimize, capBytes: 1 << 30, snapshotSeconds: 60, revision: 1))
        let before = evaluations.count
        _ = await trace.usage(project: project)
        #expect(await trace.usageRestoreCount == 1)
        #expect(await trace.verifyRestoredUsage() == [project])
        await trace.notifyUsageVerification()
        #expect(evaluations.count == before + 1)

        // The service flush reaches the sibling's accounts too.
        await trace.setUsagePersistenceIntervals(debounce: .seconds(3600), maxDelay: .seconds(3600))
        let persistedBefore = try readPersisted(traceProjectDir).totalBytes
        let data = Data("a late trace shard".utf8)
        try await trace.putShard(
            ciphertext: data, expectedID: HydrangeaCrypto.blobID(data), projectUUID: project)
        #expect(try readPersisted(traceProjectDir).totalBytes == persistedBefore)
        await service.flushUsageAccounts()
        #expect(try readPersisted(traceProjectDir).totalBytes == persistedBefore + UInt64(data.count))
    }

    /// The deferred walk lists a directory, then yields the store actor. A call from outside
    /// has to be served while the walk is still in flight, not queued behind all of it.
    @Test func theDeferredWalkYieldsSoAConcurrentStoreCallIsServedMidWalk() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        for fanout in 0..<256 {
            let hex = String(format: "%02x", fanout)
            try write(3, to: "objects/\(hex)/s", in: projectDir)
            try write(3, to: "manifests/\(hex)/m", in: projectDir)
        }
        let first = makeStore(root: root)
        _ = await first.usage(project: project)
        let store = await restoringStore(root: root)
        _ = await store.usage(project: project)
        #expect(await store.projectsAwaitingStrictUsage() == [project])

        let verify = Task { await store.verifyRestoredUsage() }
        var servedMidWalk = false
        for _ in 0..<100_000 {
            if await store.usageWalkInFlight {
                servedMidWalk = true
                break
            }
            await Task.yield()
        }
        let settled = await verify.value
        #expect(servedMidWalk, "no store call ran between the walk's directories")
        #expect(settled == [project])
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

    /// A fan-out directory created after its parent was listed is one no listing will reach, so
    /// the write into it must be replayed onto the result exactly once.
    @Test func aDirectoryCreatedAfterItsParentWasListedIsCountedOnce() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        for fanout in 0..<16 {
            try write(5, to: "objects/0\(String(fanout, radix: 16))/s", in: projectDir)
        }
        _ = await makeStore(root: root).usage(project: project)
        let store = await restoringStore(root: root)
        _ = await store.usage(project: project)

        // A fan-out directory that does not exist yet: the id's first character is not `0`.
        var data = Data()
        repeat { data = Data("late-\(UUID().uuidString)".utf8) } while
            HydrangeaCrypto.blobID(data).hasPrefix("0")
        let late = data
        await store.setUsageWalkStepHook { [store] _, listed in
            guard listed == "objects" else { return }
            try? await store.putShard(
                ciphertext: late, expectedID: HydrangeaCrypto.blobID(late), projectUUID: project)
        }
        #expect(await store.verifyRestoredUsage() == [project])
        #expect(await store.usageReplayedMutationCount == 1)
        let expected = try referenceTotals(projectDir)
        #expect(try await store.strictTotalUsage().bytesTotal == expected.bytes)
        #expect(await store.usage(project: project).shardCount == 17)
    }

    /// A shard whose id starts with `prefix`, for a fan-out directory chosen in advance.
    private func shardID(prefix: String) -> String {
        while true {
            let id = HydrangeaCrypto.blobID(Data("ghost-\(UUID().uuidString)".utf8))
            if id.hasPrefix(prefix) { return id }
        }
    }

    /// Quarantine moves (a corrupt shard read: the source removed, a file appearing in a
    /// quarantine directory the walk never listed) happen while the walk is between directories:
    /// those on directories already listed are replayed, those on queued ones are left to the
    /// walk, and the figures end up what a fresh walk finds.
    @Test func removalsAndQuarantineMovesDuringTheWalkAreCountedOnce() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        for fanout in 0..<16 {
            try write(5, to: "objects/0\(String(fanout, radix: 16))/s", in: projectDir)
        }
        // Corrupt shards (a file whose bytes are not its id) in four directories: two read as
        // soon as their directory has been listed, two read while every directory is still queued.
        var whenListed: [String: String] = [:]
        var whileQueued: [String] = []
        for (index, prefix) in ["00", "01", "0e", "0f"].enumerated() {
            let id = shardID(prefix: prefix)
            try write(40 + index, to: "objects/\(prefix)/\(id)", in: projectDir)
            if index < 2 { whenListed["objects/\(prefix)"] = id } else { whileQueued.append(id) }
        }
        _ = await makeStore(root: root).usage(project: project)
        let store = await restoringStore(root: root)
        _ = await store.usage(project: project)

        let reads = Counter()
        let listedReads = whenListed
        let queuedReads = whileQueued
        await store.setUsageWalkStepHook { [store] _, listed in
            if listed == "objects" {
                for id in queuedReads {
                    _ = await store.shard(id: id, projectUUID: project)
                    reads.bump()
                }
            } else if let id = listedReads[listed] {
                _ = await store.shard(id: id, projectUUID: project)
                reads.bump()
            }
        }
        #expect(await store.verifyRestoredUsage() == [project])
        // The last directory the walk lists gets no hook call, so one of the two may be missed.
        #expect(reads.count >= 3)
        let expected = try referenceAccount(projectDir)
        #expect(expected.quarantinedCount >= 3)
        let usage = await store.usage(project: project)
        #expect(usage.shardCount == expected.shardCount)
        #expect(usage.quarantinedCount == expected.quarantinedCount)
        #expect(usage.bytes == expected.blobBytes)
        // (The reference walk counts the account file the persisted measure leaves out.)
        #expect(try await store.strictTotalUsage().bytesTotal == (try referenceTotals(projectDir)).bytes)
        #expect(await store.usageReplayedMutationCount > 0)
    }

    /// Mutations that cannot be fitted to what the walk saw spoil it. Three in a row leave the
    /// restored account serving — not tallied, not forgotten, not measured on the caller's time —
    /// and another deferred pass is scheduled after a backoff, not run at once.
    @Test func aDeferredWalkSpoiledThreeTimesKeepsTheRestoredAccountAndReschedules() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        for fanout in 0..<16 {
            try write(3, to: "objects/0\(String(fanout, radix: 16))/s", in: projectDir)
        }
        // Counted by the persisted account, gone by the time it is restored: the restored account
        // can absorb removals the measured one cannot.
        try write(50_000, to: "objects/aa/big", in: projectDir)
        _ = await makeStore(root: root).usage(project: project)
        try FileManager.default.removeItem(at: projectDir.appendingPathComponent("objects/aa/big"))

        let store = makeStore(root: root)
        await store.setUsageVerificationDelay(.milliseconds(10))
        await store.setUsageVerificationBackoffBase(.seconds(3600))
        await pinQuiet(store)
        let landed = Counter()
        await store.setUsageVerificationHandler { landed.bump() }

        // A corrupt shard appears behind the store's back in a directory the walk has already
        // listed, and is then read: the store quarantines it, a removal the measured figures
        // (which never counted it) cannot absorb. Larger each time, so that the quarantine the
        // earlier walks left behind cannot absorb it either.
        // At the first fan-out directory each walk lists (the last one listed gets no hook call).
        let walks = Counter()
        let spoiled = Counter()
        await store.setUsageWalkStepHook { [store] _, listed in
            if listed.isEmpty {
                walks.bump()
                // Start every walk without the quarantine the earlier ones left. Where a
                // directory enumerates is up to the filesystem (hashed on APFS, so `quarantine`
                // may still be queued when the spoil lands), and a queued quarantine counts the
                // spoiling file itself, which would absorb the removal. Without it the spoil
                // makes a new directory under `objects`, already listed: the move is replayed,
                // after a removal the measured figures cannot take, whatever the order.
                try? FileManager.default.removeItem(
                    at: projectDir.appendingPathComponent("objects/quarantine"))
            }
            guard listed.hasPrefix("objects/"), listed != "objects/quarantine",
                  spoiled.count < walks.count
            else { return }
            spoiled.bump()
            let fanout = String(listed.suffix(2))
            let id = shardID(prefix: fanout)
            try? Data(repeating: 0x5A, count: [100, 1_000, 10_000][min(walks.count, 3) - 1])
                .write(to: projectDir.appendingPathComponent("objects/\(fanout)/\(id)"))
            _ = await store.shard(id: id, projectUUID: project)
        }
        // The first read restores and schedules the pass, which the hook above is already set for.
        let restoredTotal = try await store.strictTotalUsage().bytesTotal
        #expect(await store.usageRestoreCount == 1)
        for _ in 0..<400 where await store.usageVerificationFailedRounds == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(await store.usageVerificationFailedRounds == 1)
        #expect(await store.usageMeasurementCount == 3)
        #expect(walks.count == 3)
        #expect(await store.projectsAwaitingStrictUsage() == [project])
        #expect(await store.usageVerificationScheduled, "no further pass was scheduled")
        // The restored account still serves, without a synchronous measure.
        #expect(try await store.strictTotalUsage().bytesTotal == restoredTotal)
        #expect(await store.usageMeasurementCount == 3)
        #expect(landed.count == 0, "the project never left the restored state")
        let line = try #require(await store.usageRestoreOutcomes[project])
        #expect(line == "usage account: project=6F2A91C4 verification deferred"
            + " reason=3 walks spoiled by concurrent mutations retryInSeconds=3600", "\(line)")
    }

    /// A walk that fails (here an entry of a type the measure refuses) is no longer a failure
    /// the reader sees, nor a tally of the blob directories on the store's actor: the restored
    /// account keeps serving and the pass comes round again after a backoff.
    @Test func aFailedDeferredWalkKeepsTheRestoredAccountAndReschedules() async throws {
        let (root, projectDir) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let restoredTotal = try readPersisted(projectDir).totalBytes
        try FileManager.default.createSymbolicLink(
            at: projectDir.appendingPathComponent("objects/00/link"),
            withDestinationURL: projectDir.appendingPathComponent("heads.json"))

        let store = makeStore(root: root)
        await store.setUsageVerificationDelay(.milliseconds(10))
        await store.setUsageVerificationBackoffBase(.seconds(3600))
        await pinQuiet(store)
        let landed = Counter()
        await store.setUsageVerificationHandler { landed.bump() }
        #expect(try await store.strictTotalUsage().bytesTotal == restoredTotal)
        for _ in 0..<400 where await store.usageVerificationFailedRounds == 0 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(await store.usageVerificationFailedRounds == 1)
        #expect(await store.projectsAwaitingStrictUsage() == [project])
        #expect(await store.usageVerificationScheduled)
        #expect(try await store.strictTotalUsage().bytesTotal == restoredTotal)
        #expect(await store.usageMeasurementCount == 1)
        #expect(landed.count == 0)
        let line = try #require(await store.usageRestoreOutcomes[project])
        #expect(line.hasPrefix("usage account: project=6F2A91C4 verification deferred reason="))
        #expect(line.hasSuffix("retryInSeconds=3600"), "\(line)")
    }

    /// An account dropped while its walk runs settles nothing, but it has left the restored
    /// state, so the budget has to hear about it.
    @Test func anAccountDroppedMidWalkStillCallsTheHandler() async throws {
        let (root, _) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await restoringStore(root: root)
        let landed = Counter()
        await store.setUsageVerificationHandler { landed.bump() }
        _ = await store.usage(project: project)
        await store.setUsageWalkStepHook { [store] _, listed in
            if listed.isEmpty { try? await store.evict(project: project) }
        }
        #expect(await store.verifyRestoredUsage().isEmpty)
        #expect(await store.projectsAwaitingStrictUsage().isEmpty)
        #expect(landed.count == 0)
        await store.notifyUsageVerification()
        #expect(landed.count == 1)
        await store.notifyUsageVerification()
        #expect(landed.count == 1)
    }

    @Test func deltasAreWrittenBackAfterTheDebounce() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        try populateSyntheticStore(projectDir)
        let store = makeStore(root: root)
        await store.setUsagePersistenceIntervals(debounce: .milliseconds(100), maxDelay: .seconds(5))
        _ = await store.usage(project: project)
        let before = try readPersisted(projectDir).totalBytes

        let data = Data("a late shard".utf8)
        try await store.putShard(
            ciphertext: data, expectedID: HydrangeaCrypto.blobID(data), projectUUID: project)
        // Not written synchronously with the delta.
        #expect(try readPersisted(projectDir).totalBytes == before)
        for _ in 0..<200 where (try? readPersisted(projectDir).totalBytes) == before {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(try readPersisted(projectDir).totalBytes == before + UInt64(data.count))
        #expect(try readPersisted(projectDir).totalBytes == (try await store.strictTotalUsage().bytesTotal))
    }

    @Test func aRestoredAccountIsNeverWrittenBackAsMeasured() async throws {
        let (root, projectDir) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await restoringStore(root: root)
        _ = await store.usage(project: project)
        // Restoring leaves the file (1041); the first mutation removes it, and a restored
        // account moved by deltas does not bring it back.
        #expect(FileManager.default.fileExists(atPath: accountFile(projectDir).path))
        let data = Data("a shard written after the restore".utf8)
        try await store.putShard(
            ciphertext: data, expectedID: HydrangeaCrypto.blobID(data), projectUUID: project)
        await store.flushUsageAccounts(atQuit: false)  // the debounced flush (1043: only a clean quit writes a restored account)
        #expect(!FileManager.default.fileExists(atPath: accountFile(projectDir).path))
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

    @Test func negativeFiguresInThePersistedAccountAreNotRestored() async throws {
        let (root, projectDir) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        var forged = try readPersisted(projectDir)
        // Passes the sum check (-4 + 2 + 2 <= files), which is why it needs its own.
        forged.shardCount = -4
        forged.manifestCount = 2
        forged.quarantinedCount = 2
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(forged).write(to: accountFile(projectDir))
        let store = await restoringStore(root: root)
        _ = try await store.strictTotalUsage()
        #expect(await store.usageRestoreCount == 0)
        #expect(await store.usageRestoreOutcomes[project]?.contains("reason=negative figures") == true)
    }

    @Test func aDroppedAccountTakesItsPersistedFileWithIt() async throws {
        let (root, projectDir) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await restoringStore(root: root)
        _ = await store.usage(project: project)
        // Whole-directory removals forget the account, and its file with it.
        try await store.evict(project: project)
        #expect(!FileManager.default.fileExists(atPath: accountFile(projectDir).path))
    }

    @Test func theUsageAccountLinesNameTheProjectAndItsFigures() {
        #expect(
            HydrangeaShardStore.usageAccountRestoredLine(
                project: project, files: 12, bytes: 3456,
                measuredAt: Date(timeIntervalSince1970: 0))
                == "usage account: project=6F2A91C4 restored files=12 bytes=3456"
                + " measuredAt=1970-01-01T00:00:00Z")
        #expect(
            HydrangeaShardStore.usageAccountNotRestoredLine(project: project, reason: "missing")
                == "usage account: project=6F2A91C4 not restored reason=missing")
        #expect(
            HydrangeaShardStore.usageAccountVerificationRetryLine(
                project: project, reason: "boom", retryInSeconds: 60)
                == "usage account: project=6F2A91C4 verification deferred reason=boom retryInSeconds=60")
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

    /// The streaming GC changes what the account measures, so the account must follow: the
    /// restored account keeps serving across the pass, now at the post-GC figures, with no walk
    /// and no second restore; the strict measure that settles it agrees; and the account the
    /// next launch finds describes the project as the pass left it.
    @Test func aGCPassOverARestoredProjectKeepsItsAccountAtThePostGCFigures() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let removable = try await populateGCProject(root: root)
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        let measuring = makeKeyedStore(root: root)
        let measured = await measuring.usage(project: project)
        #expect(FileManager.default.fileExists(atPath: accountFile(projectDir).path))

        let store = makeKeyedStore(root: root)
        await store.setUsageVerificationDelay(.seconds(3600))
        let restored = await store.usage(project: project)
        #expect(restored.shardCount == measured.shardCount)
        #expect(restored.bytes == measured.bytes)
        #expect(await store.usageRestoreCount == 1)
        let restoredLine = try #require(await store.usageRestoreOutcomes[project])
        #expect(restoredLine.hasPrefix("usage account: project=6F2A91C4 restored files="))

        let report = await store.collectGarbage(
            project: project, policy: HydrangeaRetention(sweepMinAge: 3600, quarantineMinAge: 3600),
            mode: .orphanOnly, now: Date())
        #expect(report.outcome == .completed)
        #expect(report.manifestFilesRemoved + report.shardFilesRemoved == removable)

        // Still served from the account, moved by what the pass removed: no walk, no second
        // look at the file, and the outcome still says restored.
        let reference = try referenceAccount(projectDir)
        let after = await store.usage(project: project)
        #expect(after.shardCount == reference.shardCount)
        #expect(after.manifestCount == reference.manifestCount)
        #expect(after.bytes == reference.blobBytes)
        #expect(after.shardCount < restored.shardCount)
        #expect(await store.usageMeasurementCount == 0)
        #expect(await store.usageRestoreCount == 1)
        #expect(await store.usageRestoreOutcomes[project] == restoredLine)

        // The strict measure that settles the restored account sees the post-GC project.
        #expect(await store.verifyRestoredUsage() == [project])
        let totals = try referenceTotals(projectDir)
        let settled = try await store.strictTotalUsage()
        #expect(settled.bytesTotal == totals.bytes)
        await store.flushUsageAccounts()
        let persisted = try readPersisted(projectDir)
        #expect(persisted.totalBytes == totals.bytes)
        #expect(persisted.files == totals.files)
        #expect(persisted.shardCount == reference.shardCount)
        #expect(persisted.manifestCount == reference.manifestCount)

        // And the next launch restores that, not a walk.
        let next = makeKeyedStore(root: root)
        await next.setUsageVerificationDelay(.seconds(3600))
        let relaunched = await next.usage(project: project)
        #expect(relaunched.shardCount == reference.shardCount)
        #expect(relaunched.bytes == reference.blobBytes)
        #expect(await next.usageRestoreCount == 1)
        #expect(await next.usageMeasurementCount == 0)
    }

    /// A store that holds nothing of a project — the trace root's, which the producer asks about
    /// every project right after the main store's pass over it — has no account to restore. It
    /// answers empty, without walking and without a `not restored` outcome or line (1032 read
    /// four of those as the main account being lost to the pass).
    @Test func aStoreHoldingNothingOfTheProjectDoesNotReportAMissedRestore() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeKeyedStore(root: root)
        let usage = await store.usage(project: project)
        #expect(usage.isEmpty)
        #expect(await store.usageRestoreCount == 0)
        #expect(await store.usageRestoreOutcomes[project] == nil)
    }

    // MARK: - Launch-window quiet and handle bound (canary 1032)

    /// The launch window as a test drives it: busy until told otherwise.
    private final class QuietGate: @unchecked Sendable {
        private let lock = NSLock()
        private var quiet: Bool
        init(quiet: Bool = false) { self.quiet = quiet }
        var isQuiet: Bool { lock.withLock { quiet } }
        func set(quiet value: Bool) { lock.withLock { quiet = value } }
    }

    /// A store whose restored account is awaiting a scheduled strict measure, gated by `gate`.
    private func gatedStore(root: URL, gate: QuietGate) async -> HydrangeaShardStore {
        let store = makeStore(root: root)
        await store.setUsageVerificationDelay(.milliseconds(20))
        await store.setUsageVerificationQuietPoll(.milliseconds(20))
        await store.setUsageVerificationQuietGate { gate.isQuiet }
        return store
    }

    @Test func theScheduledStrictMeasureDoesNotStartWhileTheLaunchWindowIsBusy() async throws {
        let (root, _) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = QuietGate()
        let store = await gatedStore(root: root, gate: gate)
        let landed = Counter()
        await store.setUsageVerificationHandler { landed.bump() }
        _ = try await store.strictTotalUsage()
        #expect(await store.usageRestoreCount == 1)

        // Far past the delay: with the window busy the pass is waiting, not walking.
        try await Task.sleep(for: .milliseconds(500))
        #expect(await store.usageMeasurementCount == 0, "a walk began while the window was busy")
        #expect(await store.usageWalkInFlight == false)
        #expect(await store.usageVerificationScheduled)
        #expect(landed.count == 0)

        gate.set(quiet: true)
        for _ in 0..<200 where landed.count == 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(landed.count == 1)
        #expect(await store.usageMeasurementCount == 1)
    }

    @Test func aScheduledPassWalksAfterTheQuietCapEvenIfTheWindowNeverGoesQuiet() async throws {
        let (root, _) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(HydrangeaShardStore.defaultUsageVerificationQuietCap == .seconds(300))
        let store = await gatedStore(root: root, gate: QuietGate())
        await store.setUsageVerificationQuietCap(.milliseconds(200))
        let landed = Counter()
        await store.setUsageVerificationHandler { landed.bump() }
        _ = try await store.strictTotalUsage()

        for _ in 0..<200 where landed.count == 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(landed.count == 1, "a window that never went quiet kept the account unverified")
        #expect(await store.usageMeasurementCount == 1)
    }

    @Test func aHeavyTaskThatStartsMidWalkPausesTheScheduledWalk() async throws {
        let (root, _) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = QuietGate(quiet: true)
        let store = await gatedStore(root: root, gate: gate)
        let listed = Counter()
        await store.setUsageWalkStepHook { _, _ in
            listed.bump()
            // The durability pass starts after the first directory.
            if listed.count == 1 { gate.set(quiet: false) }
        }
        let landed = Counter()
        await store.setUsageVerificationHandler { landed.bump() }
        _ = try await store.strictTotalUsage()

        for _ in 0..<200 where listed.count == 0 { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(300))
        let pausedAt = listed.count
        try await Task.sleep(for: .milliseconds(300))
        #expect(pausedAt == 1)
        #expect(listed.count == pausedAt, "the walk kept listing directories through the busy window")
        #expect(landed.count == 0)

        gate.set(quiet: true)
        for _ in 0..<200 where landed.count == 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(landed.count == 1)
        #expect(listed.count > pausedAt)
    }

    /// The quiet is the scheduled pass's alone: an explicit call measures at once.
    @Test func aDirectStrictMeasureIsNeverHeldBackByTheGate() async throws {
        let (root, _) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await gatedStore(root: root, gate: QuietGate())
        await store.setUsageVerificationDelay(.seconds(3600))
        _ = try await store.strictTotalUsage()
        #expect(await store.projectsAwaitingStrictUsage() == [project])
        #expect(await store.verifyRestoredUsage() == [project])
        #expect(await store.usageMeasurementCount == 1)
    }

    @Test func theLaunchWindowIsQuietExactlyWhenNoLaunchTaskIsRunning() {
        let tasks = HydrangeaActiveTasks()
        #expect(tasks.isLaunchWindowQuiet)
        // The walk is not part of the window it waits out.
        let walk = tasks.begin("usage-walk project=6F2A91C4")
        let hydration = tasks.begin("hydration chats=17")
        #expect(tasks.isLaunchWindowQuiet)
        for name in [
            "durability-install", "node-start", "durability-gc", "transcript-fetch session=CAAF084B",
            "lane-seed session:CAAF084B", "gc project=39E59D6F", "settled-backfill session=3D04C537",
            "render-index session=3D04C537", "sidebar-index",
        ] {
            let busy = tasks.begin(name)
            #expect(!tasks.isLaunchWindowQuiet, "\(name) did not hold the window busy")
            tasks.end(busy)
            #expect(tasks.isLaunchWindowQuiet)
        }
        // The launch is young (the registry was just created): the producer turn holds the window
        // (1036, the host's walk started inside the first pass). Past the 5-minute mark it does
        // not — it comes due every ~10 s and gated the walk for most of its cap (canary 1033);
        // the clock-injected test covers the mark itself.
        let pass = tasks.begin("durability-pass")
        #expect(tasks.isWithinLaunchPassWindow)
        #expect(!tasks.isLaunchWindowQuiet, "a durability-pass in the young launch did not hold the window")
        tasks.end(pass)
        #expect(tasks.isLaunchWindowQuiet)
        tasks.end(walk)
        tasks.end(hydration)
        #expect(!tasks.hasActive(prefixes: ["durability-pass"]))
    }

    /// A registry token a walk step hook sets and the test reads back.
    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    /// A store gated by `tasks` itself — the registry the real gate reads — rather than by a
    /// hand-driven latch.
    private func storeGated(by tasks: HydrangeaActiveTasks, root: URL) async -> HydrangeaShardStore {
        let store = await gatedStore(root: root, gate: QuietGate(quiet: true))
        await store.setUsageVerificationQuietGate { tasks.isLaunchWindowQuiet }
        return store
    }

    /// Canary 1033, host: the walk of the nucleic project took 61 s with a 540 MB footprint delta
    /// because it paused for every 10 s `durability-pass`. One that comes due mid-walk, once the
    /// launch is past its first five minutes, no longer pauses it.
    @Test func aDurabilityPassRegisteredMidWalkDoesNotPauseTheScheduledWalk() async throws {
        let (root, _) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let launch = Date(timeIntervalSince1970: 1_700_000_000)
        let now = Box<Date>(launch)
        let tasks = HydrangeaActiveTasks(clock: { now.value })
        now.value = launch.addingTimeInterval(HydrangeaActiveTasks.launchPassWindow + 1)
        let store = await storeGated(by: tasks, root: root)
        let listed = Counter()
        let pass = Box<HydrangeaActiveTasks.Token?>(nil)
        await store.setUsageWalkStepHook { _, _ in
            listed.bump()
            // The periodic pass starts after the first directory, and stays for the whole walk.
            if listed.count == 1 { pass.value = tasks.begin("durability-pass") }
        }
        let landed = Counter()
        await store.setUsageVerificationHandler { landed.bump() }
        _ = try await store.strictTotalUsage()

        for _ in 0..<200 where landed.count == 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(landed.count == 1, "the walk was held back by a durability-pass")
        #expect(listed.count > 1)
        #expect(await store.usageMeasurementCount == 1)
        #expect(tasks.hasActive(prefixes: ["durability-pass"]), "the pass was meant to span the walk")
        if let token = pass.value { tasks.end(token) }
    }

    /// 1036, host: the walk started at T+27 s inside the first durability pass and took 68.7 s. A
    /// pass holds the window for the first five minutes after launch, not after; and a pass that
    /// holds it all the while still lets the scheduled walk run once the quiet cap is spent.
    @Test func aDurabilityPassHoldsTheLaunchWindowOnlyForTheFirstFiveMinutes() async throws {
        let launch = Date(timeIntervalSince1970: 1_700_000_000)
        let now = Box<Date>(launch)
        let tasks = HydrangeaActiveTasks(clock: { now.value })
        let pass = tasks.begin("durability-pass")
        for offset in [0.0, 27, 299] {
            now.value = launch.addingTimeInterval(offset)
            #expect(!tasks.isLaunchWindowQuiet, "the pass did not hold the window at T+\(offset) s")
            #expect(tasks.launchWindowBusySummary == "durability-pass")
        }
        for offset in [300.0, 301, 3600] {
            now.value = launch.addingTimeInterval(offset)
            #expect(tasks.isLaunchWindowQuiet, "the pass held the window at T+\(offset) s")
            #expect(tasks.launchWindowBusySummary == "none")
        }
        // Heavy work inside the pass is held at any age.
        let gc = tasks.begin("durability-gc")
        #expect(!tasks.isLaunchWindowQuiet)
        #expect(tasks.launchWindowBusySummary == "durability-gc")
        tasks.end(gc)
        tasks.end(pass)

        // A young launch with a pass that never ends: the walk waits out the cap, then runs.
        let (root, _) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        now.value = launch
        let young = HydrangeaActiveTasks(clock: { now.value })
        let endless = young.begin("durability-pass")
        let store = await storeGated(by: young, root: root)
        await store.setUsageVerificationQuietCap(.milliseconds(200))
        let landed = Counter()
        await store.setUsageVerificationHandler { landed.bump() }
        _ = try await store.strictTotalUsage()
        for _ in 0..<200 where landed.count == 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(landed.count == 1, "a launch pass that never ended kept the account unverified")
        young.end(endless)
    }

    /// The rest of the launch window still pauses the walk, and still lets it go on its end.
    @Test func aTranscriptFetchRegisteredMidWalkStillPausesTheScheduledWalk() async throws {
        let (root, _) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let tasks = HydrangeaActiveTasks()
        let store = await storeGated(by: tasks, root: root)
        let listed = Counter()
        let fetch = Box<HydrangeaActiveTasks.Token?>(nil)
        await store.setUsageWalkStepHook { _, _ in
            listed.bump()
            if listed.count == 1 { fetch.value = tasks.begin("transcript-fetch session=CAAF084B") }
        }
        let landed = Counter()
        await store.setUsageVerificationHandler { landed.bump() }
        _ = try await store.strictTotalUsage()

        for _ in 0..<200 where listed.count == 0 { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(300))
        let pausedAt = listed.count
        try await Task.sleep(for: .milliseconds(300))
        #expect(pausedAt == 1)
        #expect(listed.count == pausedAt, "the walk kept listing through a transcript fetch")
        #expect(landed.count == 0)

        if let token = fetch.value { tasks.end(token) }
        for _ in 0..<200 where landed.count == 0 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(landed.count == 1)
        #expect(listed.count > pausedAt)
    }

    /// A walk lists one directory at a time, so it holds one enumerator, hence one descriptor,
    /// however many directories the project has.
    @Test func aDeferredWalkNeverHoldsMoreThanOneDirectoryHandle() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        for fanout in 0..<64 {
            let hex = String(format: "%02x", fanout)
            try write(3, to: "objects/\(hex)/nested/deeper/s", in: projectDir)
            try write(3, to: "manifests/\(hex)/m", in: projectDir)
        }
        let first = makeStore(root: root)
        _ = await first.usage(project: project)
        let store = await restoringStore(root: root)
        _ = await store.usage(project: project)
        #expect(await store.usageWalkOpenHandlePeak == 0)

        #expect(await store.verifyRestoredUsage() == [project])
        #expect(await store.usageWalkOpenHandlePeak == 1)
    }

    // MARK: - Size-aware deferral, chunks and pauses (canary 1037)

    /// One `key=<n>` figure of a `usage walk` line.
    private func lineValue(_ line: String, _ key: String) -> Int? {
        line.split(separator: " ").first { $0.hasPrefix("\(key)=") }
            .flatMap { Int($0.dropFirst(key.count + 1)) }
    }

    private func waitUntil(_ condition: @Sendable () -> Bool) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(25)) }
    }

    /// 1037, host: the 572k-file project's launch walk began at T+45 s beside lane catch-up and the
    /// durability pass. Its account says it is large, so the scheduled walk waits for T+10 min and
    /// for no lane apply, on a launch clock the test drives.
    @Test func aLargeProjectsWalkWaitsForTenMinutesAndNoLaneApply() async throws {
        let (root, _) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await gatedStore(root: root, gate: QuietGate(quiet: true))
        // The fixture has 46 files: "large" for this test is anything past ten.
        await store.setUsageLargeProjectThresholds(files: 10, walkMs: 20_000)
        let age = Box<Duration>(.seconds(45))
        let lane = Box<Bool>(false)
        await store.setUsageVerificationLaunchAge { age.value }
        await store.setUsageLaneApplyActive { lane.value }
        let landed = Counter()
        await store.setUsageVerificationHandler { landed.bump() }
        _ = try await store.strictTotalUsage()
        #expect(await store.usageRestoreCount == 1)

        // T+45 s, the window quiet: a small project would be walking by now.
        try await Task.sleep(for: .milliseconds(400))
        #expect(await store.usageMeasurementCount == 0, "a large project walked at T+45 s")
        #expect(await store.usageVerificationScheduled)
        age.value = .seconds(599)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await store.usageMeasurementCount == 0, "a large project walked before T+10 min")

        // T+10 min, but a lane apply is running.
        age.value = .seconds(600)
        lane.value = true
        try await Task.sleep(for: .milliseconds(300))
        #expect(await store.usageMeasurementCount == 0, "a large project walked beside a lane apply")
        #expect(landed.count == 0)

        lane.value = false
        try await waitUntil { landed.count > 0 }
        #expect(landed.count == 1)
        #expect(await store.usageMeasurementCount == 1)
        let line = try #require(await store.usageWalkCompletedLines[project])
        #expect(try #require(lineValue(line, "deferredMs")) >= 500, "\(line)")
        #expect(lineValue(line, "pausedMs") == 0, "\(line)")
        #expect(try #require(lineValue(line, "chunks")) >= 1, "\(line)")
    }

    /// The hard cap: a launch window that never goes quiet, and a lane apply that never ends, keep a
    /// large project's walk off only until T+30 min.
    @Test func aLargeProjectsWalkRunsByTheThirtyMinuteCap() async throws {
        let (root, _) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await gatedStore(root: root, gate: QuietGate())
        await store.setUsageVerificationQuietCap(.milliseconds(100))
        await store.setUsageLargeProjectThresholds(files: 10, walkMs: 20_000)
        let age = Box<Duration>(.seconds(700))
        await store.setUsageVerificationLaunchAge { age.value }
        await store.setUsageLaneApplyActive { true }
        let landed = Counter()
        await store.setUsageVerificationHandler { landed.bump() }
        _ = try await store.strictTotalUsage()

        try await Task.sleep(for: .milliseconds(400))
        #expect(await store.usageMeasurementCount == 0)
        age.value = .seconds(1799)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await store.usageMeasurementCount == 0, "the walk ran before the cap")
        age.value = .seconds(1800)
        try await waitUntil { landed.count > 0 }
        #expect(landed.count == 1, "the cap did not release the walk")
        #expect(await store.usageMeasurementCount == 1)
    }

    /// A project below both thresholds keeps today's rule: only the launch window's quiet.
    @Test func aSmallProjectsWalkRunsAsBeforeWithoutWaitingForTenMinutes() async throws {
        let (root, _) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await gatedStore(root: root, gate: QuietGate(quiet: true))
        await store.setUsageVerificationLaunchAge { .seconds(30) }
        await store.setUsageLaneApplyActive { true }
        let landed = Counter()
        await store.setUsageVerificationHandler { landed.bump() }
        _ = try await store.strictTotalUsage()

        try await waitUntil { landed.count > 0 }
        #expect(landed.count == 1, "a small project waited for the large-project window")
        let line = try #require(await store.usageWalkCompletedLines[project])
        #expect(try #require(lineValue(line, "deferredMs")) < 500, "\(line)")
        #expect(lineValue(line, "pausedMs") == 0, "\(line)")
    }

    /// A durability pass or lane apply that starts mid-walk holds it between chunks, and the walk
    /// goes on when it ends; the paused time is on the line.
    @Test func theWalkPausesWhileADurabilityPassOrLaneApplyIsActiveAndResumes() async throws {
        let (root, _) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await gatedStore(root: root, gate: QuietGate(quiet: true))
        let busy = Box<Bool>(false)
        await store.setUsageWalkPauseClear { !busy.value }
        let listed = Counter()
        await store.setUsageWalkStepHook { _, _ in
            listed.bump()
            if listed.count == 1 { busy.value = true }
        }
        let landed = Counter()
        await store.setUsageVerificationHandler { landed.bump() }
        _ = try await store.strictTotalUsage()

        try await waitUntil { listed.count > 0 }
        try await Task.sleep(for: .milliseconds(300))
        let pausedAt = listed.count
        try await Task.sleep(for: .milliseconds(300))
        #expect(pausedAt == 1)
        #expect(listed.count == pausedAt, "the walk kept listing through a pass")
        #expect(landed.count == 0)

        busy.value = false
        try await waitUntil { landed.count > 0 }
        #expect(landed.count == 1)
        #expect(listed.count > pausedAt)
        let line = try #require(await store.usageWalkCompletedLines[project])
        #expect(try #require(lineValue(line, "pausedMs")) >= 200, "\(line)")
    }

    /// The pause is bounded: a pass that never ends holds the walk for the pause cap, not for good.
    @Test func theWalksPauseIsBounded() async throws {
        let (root, _) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await gatedStore(root: root, gate: QuietGate(quiet: true))
        await store.setUsageWalkPauseClear { false }
        await store.setUsageWalkPauseCap(.milliseconds(100))
        let landed = Counter()
        await store.setUsageVerificationHandler { landed.bump() }
        _ = try await store.strictTotalUsage()

        try await waitUntil { landed.count > 0 }
        #expect(landed.count == 1, "a pass that never ended kept the walk paused for good")
        let line = try #require(await store.usageWalkCompletedLines[project])
        let paused = try #require(lineValue(line, "pausedMs"))
        #expect(paused >= 100 && paused < 5_000, "\(line)")
    }

    /// A directory with more entries than a chunk is read in several, with the same figures as an
    /// unchunked walk and a checkpoint (the step hook) between them.
    @Test func aLargeDirectoryIsWalkedInChunksWithTheSameFigures() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        for index in 0..<20 { try write(index + 1, to: "objects/aa/f\(index)", in: projectDir) }
        _ = await makeStore(root: root).usage(project: project)
        let store = await restoringStore(root: root)
        _ = await store.usage(project: project)
        await store.setUsageWalkChunkEntries(3)
        let inLargeDirectory = Counter()
        await store.setUsageWalkStepHook { _, listed in
            if listed == "objects/aa" { inLargeDirectory.bump() }
        }

        #expect(await store.verifyRestoredUsage() == [project])
        // 20 entries in chunks of 3: a checkpoint after each of the first six, none after the end.
        #expect(inLargeDirectory.count >= 6, "the directory was read in one go")
        #expect(await store.usageWalkOpenHandlePeak == 1)
        let line = try #require(await store.usageWalkCompletedLines[project])
        #expect(try #require(lineValue(line, "chunks")) >= 8, "\(line)")
        let expected = try referenceTotals(projectDir)
        #expect(lineValue(line, "files") == expected.files, "\(line)")
        #expect(try await store.strictTotalUsage().bytesTotal == expected.bytes)
        #expect(await store.usage(project: project).shardCount == 20)
    }

    /// A write into a directory left open between chunks cannot be placed against what the walk has
    /// read, so the walk is spoiled and taken again — never counted twice or missed.
    @Test func aWriteIntoADirectoryHeldOpenBetweenChunksSpoilsTheWalkAndItIsRetaken() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        for index in 0..<20 { try write(index + 1, to: "objects/aa/f\(index)", in: projectDir) }
        _ = await makeStore(root: root).usage(project: project)
        let store = await restoringStore(root: root)
        _ = await store.usage(project: project)
        await store.setUsageWalkChunkEntries(3)
        let writes = Counter()
        // A shard that lands in the very directory the walk holds open: its id starts with `aa`.
        var data = Data()
        repeat { data = Data("late-\(UUID().uuidString)".utf8) } while
            !HydrangeaCrypto.blobID(data).hasPrefix("aa")
        let late = data
        await store.setUsageWalkStepHook { [store] _, listed in
            guard listed == "objects/aa", writes.count == 0 else { return }
            writes.bump()
            try? await store.putShard(
                ciphertext: late, expectedID: HydrangeaCrypto.blobID(late), projectUUID: project)
        }

        #expect(await store.verifyRestoredUsage() == [project])
        #expect(writes.count == 1)
        #expect(await store.usageMeasurementCount == 2, "the spoiled walk was not taken again")
        let expected = try referenceTotals(projectDir)
        #expect(try await store.strictTotalUsage().bytesTotal == expected.bytes)
        #expect(await store.usage(project: project).shardCount == 21)
    }

    @Test func theUsageWalkLineCarriesTheSchedulingCounters() {
        let line = HydrangeaShardStore.usageWalkLine(
            project: project, files: 572_730, directories: 515, bytes: 1, elapsedMs: 61_426,
            peakFootprintDeltaBytes: 9000, deferredMs: 540_000, pausedMs: 1_200, chunks: 17)
        #expect(line.hasPrefix("usage walk: project=6F2A91C4 files=572730 "))
        #expect(line.hasSuffix(
            " elapsedMs=61426 peakFootprintDeltaBytes=9000 deferredMs=540000 pausedMs=1200 chunks=17"))
        // The helper the scheduling reads: a pass is a pause, as is a lane apply.
        let tasks = HydrangeaActiveTasks()
        #expect(!tasks.isLaneApplyActive && !tasks.isUsageWalkPauseBusy)
        let pass = tasks.begin("durability-pass")
        #expect(tasks.isUsageWalkPauseBusy && !tasks.isLaneApplyActive)
        tasks.end(pass)
        let apply = tasks.begin("lane-apply session:CAAF084B")
        #expect(tasks.isLaneApplyActive && tasks.isUsageWalkPauseBusy)
        tasks.end(apply)
        #expect(!tasks.isUsageWalkPauseBusy)
    }

    // MARK: - Bulk directory listing (canary 1039)

    /// The synthetic store plus nested directories, an empty directory and a 3,000-entry one, for
    /// the readdir/fstatat listing to be held against the per-entry reference.
    private func populateBulkFixture(_ projectDir: URL) throws {
        try populateSyntheticStore(projectDir)
        try FileManager.default.createDirectory(
            at: projectDir.appendingPathComponent("objects/empty", isDirectory: true),
            withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: projectDir.appendingPathComponent("manifests/zz/empty-nested/deeper", isDirectory: true),
            withIntermediateDirectories: true)
        for index in 0..<3_000 {
            try write(1 + index % 11, to: "objects/big/s\(index)", in: projectDir)
        }
        for index in 0..<20 { try write(index + 2, to: "objects/big/.t\(index)", in: projectDir) }
    }

    @Test func theBulkListingMeasuresLikeAPerEntryWalkOverNestedEmptyAndLargeDirectories() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        try populateBulkFixture(projectDir)
        let expected = try referenceAccount(projectDir)
        #expect(expected.shardCount > 3_000 && expected.quarantinedCount > 0)

        // Launch measure: one synchronous job.
        let store = makeStore(root: root)
        let usage = await store.usage(project: project)
        #expect(usage.shardCount == expected.shardCount)
        #expect(usage.manifestCount == expected.manifestCount)
        #expect(usage.quarantinedCount == expected.quarantinedCount)
        #expect(usage.bytes == expected.blobBytes)
        #expect(try await store.strictTotalUsage().bytesTotal == expected.totalBytes)

        // Deferred walk, the large directory in chunks: the same figures, one handle at a time.
        let restored = await restoringStore(root: root)
        _ = await restored.usage(project: project)
        await restored.setUsageWalkChunkEntries(500)
        #expect(await restored.verifyRestoredUsage() == [project])
        #expect(try await restored.strictTotalUsage().bytesTotal == expected.totalBytes)
        #expect(await restored.usageWalkOpenHandlePeak == 1)
        let line = try #require(await restored.usageWalkCompletedLines[project])
        #expect(lineValue(line, "files") == (try referenceTotals(projectDir)).files, "\(line)")
    }

    @Test func aSymlinkStillFailsTheBulkListing() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        try write(10, to: "objects/aa/shard", in: projectDir)
        try FileManager.default.createSymbolicLink(
            at: projectDir.appendingPathComponent("objects/aa/dirlink"),
            withDestinationURL: projectDir.appendingPathComponent("objects"))
        let store = makeStore(root: root)
        await #expect(throws: HydrangeaStoreError.self) { try await store.strictTotalUsage() }
    }

    /// A directory the walk queued and the store (or anything) removed before the walk got there is
    /// an empty directory, not a failed walk — the figures are those of what remains.
    @Test func aDirectoryThatDisappearsMidWalkIsAnEmptyOneAsBefore() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        try populateBulkFixture(projectDir)
        try write(9, to: "scratch/gone/file", in: projectDir)
        _ = await makeStore(root: root).usage(project: project)
        let store = await restoringStore(root: root)
        _ = await store.usage(project: project)
        let removed = Counter()
        // The project directory is listed first, queueing `scratch`; it is gone before it is listed.
        await store.setUsageWalkStepHook { _, _ in
            guard removed.count == 0 else { return }
            removed.bump()
            try? FileManager.default.removeItem(at: projectDir.appendingPathComponent("scratch"))
        }

        #expect(await store.verifyRestoredUsage() == [project])
        #expect(removed.count == 1)
        // `referenceTotals`, not `referenceAccount`: the stores above persisted
        // `usage-account.json` in the project directory, which the walk leaves out and
        // `referenceAccount` (a fixture walk meant for a store that has not run yet) would count.
        let expected = try referenceTotals(projectDir)
        #expect(try await store.strictTotalUsage().bytesTotal == expected.bytes)
        let line = try #require(await store.usageWalkCompletedLines[project])
        #expect(lineValue(line, "files") == expected.files, "\(line)")
    }

    // MARK: - The kept account file and the deferred measure (canary 1041)
    //
    // 1041 on atlas: a launch restored five accounts and quit 90 s later with one verified; the
    // restore had deleted `usage-account.json` and the unverified accounts may not be written, so
    // the next launch found none and walked a 546k-file project (27.8 s) inside install. The file
    // now survives a restore and goes at the first change; a store in deferred mode never walks
    // inline — it schedules the chunked walk and answers "not measured yet".

    private let secondProject = UUID(uuidString: "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D")!

    /// A store as production runs it: it never measures inline. The scheduled pass is held off for
    /// an hour so a test drives the walk by hand.
    private func deferredStore(root: URL) async -> HydrangeaShardStore {
        let store = makeStore(root: root)
        store.setUsageMeasurementDeferred(true)
        await store.setUsageVerificationDelay(.seconds(3600))
        return store
    }

    private func fileBytes(_ url: URL) -> Data? { try? Data(contentsOf: url) }

    @Test func restoreNoChangeRelaunchRestoresAgain() async throws {
        let (root, projectDir) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try #require(fileBytes(accountFile(projectDir)))

        // A process that restores, reads, flushes and exits without changing anything...
        do {
            let session = await restoringStore(root: root)
            _ = try await session.strictTotalUsage()
            #expect(await session.usageRestoreCount == 1)
            await session.flushUsageAccounts()
        }
        // ...leaves the file exactly as it found it,
        #expect(fileBytes(accountFile(projectDir)) == original)
        // so the next launch restores again, and the one after it.
        for _ in 0..<2 {
            let next = await restoringStore(root: root)
            _ = try await next.strictTotalUsage()
            #expect(await next.usageRestoreCount == 1)
            #expect(await next.usageMeasurementCount == 0)
            let line = try #require(await next.usageRestoreOutcomes[project])
            #expect(line.hasPrefix("usage account: project=6F2A91C4 restored files="), "\(line)")
            #expect(fileBytes(accountFile(projectDir)) == original)
        }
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

    @Test func aFileTheRestoreRefusedIsRemovedNotLeftForTheNextLaunch() async throws {
        let (root, projectDir) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("{ not json".utf8).write(to: accountFile(projectDir))
        let store = await deferredStore(root: root)
        do {
            _ = try await store.strictTotalUsage()
            Issue.record("an unmeasured project was reported as measured")
        } catch is HydrangeaUsageNotYetMeasured {}
        #expect(!FileManager.default.fileExists(atPath: accountFile(projectDir).path))
        #expect(await store.usageRestoreOutcomes[project]
            == "usage account: project=6F2A91C4 not restored reason=corrupt; walk deferred")
    }

    @Test func missingAccountDoesNotWalkInsideInstall() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        let secondDir = root.appendingPathComponent(secondProject.uuidString, isDirectory: true)
        try populateSyntheticStore(projectDir)
        try populateSyntheticStore(secondDir)
        let expected = try referenceTotals(projectDir)

        let store = await deferredStore(root: root)
        let landed = Counter()
        await store.setUsageVerificationHandler { landed.bump() }
        // What the install asks: the strict total. It answers at once — unknown — and walks nothing.
        do {
            _ = try await store.strictTotalUsage()
            Issue.record("the install was answered with a measure nobody had made")
        } catch let error as HydrangeaUsageNotYetMeasured {
            #expect("\(error)".hasPrefix("usage not yet measured: project="))
        }
        // The seam that counts walks: none inline, none at all; the chunked pass is what is
        // scheduled, for both projects (the second was asked too, not left for a later query).
        #expect(await store.usageInlineMeasureCount == 0)
        #expect(await store.usageMeasurementCount == 0)
        #expect(await store.usageDeferredMeasureCount == 2)
        #expect(await store.usageVerificationScheduled)
        #expect(await store.projectsAwaitingStrictUsage().sorted { $0.uuidString < $1.uuidString }
            == [secondProject, project].sorted { $0.uuidString < $1.uuidString })
        #expect(await store.usageRestoreOutcomes[project]
            == "usage account: project=6F2A91C4 not restored reason=missing; walk deferred")
        #expect(HydrangeaShardStore.usageAccountNotRestoredLine(
            project: project, reason: "missing", walkDeferred: true)
            == "usage account: project=6F2A91C4 not restored reason=missing; walk deferred")
        // The display read (`usage(project:)`) shows the placeholder as empty and walks nothing;
        // it is never what a decision reads.
        #expect(await store.usage(project: project).isEmpty)
        #expect(await store.usageMeasurementCount == 0)
        // Asking again changes nothing: the project stays unknown until the walk lands.
        do { _ = try await store.strictTotalUsage() } catch is HydrangeaUsageNotYetMeasured {}
        #expect(await store.usageDeferredMeasureCount == 2)

        // The chunked pass lands it, with `chunks=` meaningful, the account written, the handler told.
        await store.setUsageWalkChunkEntries(3)
        #expect(await store.verifyRestoredUsage().count == 2)
        let line = try #require(await store.usageWalkCompletedLines[project])
        #expect(try #require(lineValue(line, "chunks")) >= 1, "\(line)")
        #expect(lineValue(line, "files") == expected.files, "\(line)")
        #expect(await store.usageInlineMeasureCount == 0)
        await store.notifyUsageVerification()
        #expect(landed.count == 1)
        let total = try await store.strictTotalUsage()
        #expect(total.bytesByProject[project] == expected.bytes)
        #expect(total.bytesByProject[secondProject] == expected.bytes)
        #expect(try readPersisted(projectDir).totalBytes == expected.bytes)
        let next = await restoringStore(root: root)
        _ = try await next.strictTotalUsage()
        #expect(await next.usageRestoreCount == 2)
    }

    /// A mutation made while the project is unmeasured — before its walk starts, or in the middle
    /// of it — is neither lost nor counted twice, though the placeholder holds no figures to move.
    @Test func mutationsWhileAProjectIsUnmeasuredAreNotLostOrCountedTwice() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        try populateSyntheticStore(projectDir)
        let store = await deferredStore(root: root)
        do { _ = try await store.strictTotalUsage() } catch is HydrangeaUsageNotYetMeasured {}

        let before = Data("written while unmeasured, before the walk".utf8)
        try await store.putShard(
            ciphertext: before, expectedID: HydrangeaCrypto.blobID(before), projectUUID: project)
        let during = Data("written in the middle of the walk".utf8)
        let wrote = Counter()
        await store.setUsageWalkChunkEntries(2)
        await store.setUsageWalkStepHook { [store, project] _, _ in
            guard wrote.count == 0 else { return }
            wrote.bump()
            try? await store.putShard(
                ciphertext: during, expectedID: HydrangeaCrypto.blobID(during), projectUUID: project)
        }
        #expect(await store.verifyRestoredUsage() == [project])
        #expect(wrote.count == 1)
        let expected = try referenceTotals(projectDir)
        #expect(try await store.strictTotalUsage().bytesTotal == expected.bytes)
        #expect(await store.projectsAwaitingStrictUsage().isEmpty)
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

    @Test func sixHourlyReconcileUsesTheChunkedWalk() async throws {
        let (root, projectDir) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = await deferredStore(root: root)
        _ = try await store.strictTotalUsage()
        #expect(await store.usageRestoreCount == 1)
        #expect(await store.verifyRestoredUsage() == [project])
        let measured = try await store.strictTotalUsage().bytesTotal
        let walksBefore = await store.usageMeasurementCount

        // Six hours and a minute later, with a file added behind the store's back: the account
        // that was there keeps serving — it is not walked, and not read as zero — while the same
        // chunked walk reconciles it.
        try write(555, to: "objects/00/added-behind-the-back", in: projectDir)
        let later = Date().addingTimeInterval(HydrangeaShardStore.usageReconcileInterval + 60)
        #expect(try await store.strictTotalUsage(now: later).bytesTotal == measured)
        #expect(await store.usageInlineMeasureCount == 0)
        #expect(await store.usageMeasurementCount == walksBefore)
        #expect(await store.usageVerificationScheduled)
        #expect(await store.projectsAwaitingStrictUsage() == [project])
        let line = try #require(await store.usageRestoreOutcomes[project])
        #expect(line.hasPrefix("usage account: project=6F2A91C4 reconcile due reason=age"), "\(line)")
        #expect(line.hasSuffix("; walk deferred"), "\(line)")

        await store.setUsageWalkChunkEntries(4)
        #expect(await store.verifyRestoredUsage() == [project])
        let expected = try referenceTotals(projectDir)
        #expect(expected.bytes == measured + 555)
        #expect(try await store.strictTotalUsage().bytesTotal == expected.bytes)
        let walk = try #require(await store.usageWalkCompletedLines[project])
        #expect(try #require(lineValue(walk, "chunks")) >= 1, "\(walk)")
        #expect(await store.usageInlineMeasureCount == 0)
        #expect(try readPersisted(projectDir).totalBytes == expected.bytes)
    }

    /// The default mode — tools, benchmarks, and the existing tests — measures inline, as before.
    @Test func aStoreInTheDefaultModeStillMeasuresInline() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        try populateSyntheticStore(projectDir)
        let store = makeStore(root: root)
        #expect(!store.usageMeasurementDeferred)
        let expected = try referenceTotals(projectDir)
        #expect(try await store.strictTotalUsage().bytesTotal == expected.bytes)
        #expect(await store.usageInlineMeasureCount == 1)
        #expect(await store.usageDeferredMeasureCount == 0)
    }

    /// A verified account still persists after a mutation and is restored, unchanged, by the next
    /// launch — in deferred mode too.
    @Test func aVerifiedAccountStillPersistsAndRestoresAsBefore() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        try populateSyntheticStore(projectDir)
        let store = await deferredStore(root: root)
        do { _ = try await store.strictTotalUsage() } catch is HydrangeaUsageNotYetMeasured {}
        #expect(await store.verifyRestoredUsage() == [project])
        let measured = try referenceTotals(projectDir)
        #expect(try readPersisted(projectDir).totalBytes == measured.bytes)

        await store.setUsagePersistenceIntervals(debounce: .seconds(3600), maxDelay: .seconds(3600))
        let data = Data("a shard after the account was verified".utf8)
        try await store.putShard(
            ciphertext: data, expectedID: HydrangeaCrypto.blobID(data), projectUUID: project)
        // The verified account follows the delta and is written at the flush, as always: the
        // file is not removed by a mutation once the account is no longer only restored.
        #expect(try readPersisted(projectDir).totalBytes == measured.bytes)
        await store.flushUsageAccounts()
        let expected = try referenceTotals(projectDir)
        #expect(try readPersisted(projectDir).totalBytes == expected.bytes)

        let next = await restoringStore(root: root)
        #expect(try await next.strictTotalUsage().bytesTotal == expected.bytes)
        #expect(await next.usageRestoreCount == 1)
        #expect(await next.usageMeasurementCount == 0)
    }

    // MARK: - 1043: what a clean quit keeps, and the order of the paced walk

    private func putBlob(_ text: String, into store: HydrangeaShardStore) async throws {
        let data = Data(text.utf8)
        try await store.putShard(
            ciphertext: data, expectedID: HydrangeaCrypto.blobID(data), projectUUID: project)
    }

    /// 1042: octopus restored nine accounts and had two files ten minutes later, because every
    /// mutation removes the restored file and only a landed walk wrote it back. A restored account
    /// that the session kept exact by tracked deltas is now written by the clean-quit flush, one
    /// unverified generation deeper, and the next launch restores it with the right totals.
    @Test func aRestoredAccountMovedByDeltasIsCarriedOverAByCleanQuit() async throws {
        let (root, projectDir) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let session = await restoringStore(root: root)
            _ = await session.usage(project: project)
            #expect(await session.usageRestoreCount == 1)
            try await putBlob("first change after the restore", into: session)
            #expect(!FileManager.default.fileExists(atPath: accountFile(projectDir).path),
                    "the first mutation still removes the file before it happens")
            try await putBlob("second change after the restore", into: session)
            // The debounced flush leaves a restored account alone; only the quit writes it.
            await session.flushUsageAccounts(atQuit: false)
            #expect(!FileManager.default.fileExists(atPath: accountFile(projectDir).path))
            await session.flushUsageAccounts()
            let persisted = try readPersisted(projectDir)
            #expect(persisted.unverifiedGenerations == 1)
            let expected = try referenceTotals(projectDir)
            #expect(persisted.totalBytes == expected.bytes)
            #expect(persisted.files == expected.files)
            let lines = await session.usageLoggedLines
            #expect(lines.filter { $0 == "usage account: project=6F2A91C4 restored file removed before first mutation" }.count == 1,
                    "once per project per launch: \(lines)")
            #expect(lines.last == "usage flush: wrote 0 verified, 1 unverified (generation 1), skipped 0",
                    "\(lines)")
        }
        let expected = try referenceTotals(projectDir)
        let next = await restoringStore(root: root)
        #expect(try await next.strictTotalUsage().bytesTotal == expected.bytes)
        #expect(await next.usageRestoreCount == 1)
        #expect(await next.usageMeasurementCount == 0, "the next launch restored, it did not walk")
    }

    /// The chain is bounded, and no launch is made to try a file it will decline. Each launch below
    /// changes the project and quits before the walk lands:
    ///
    /// 1. (`persistedProject`) measures, and writes a verified file;
    /// 2. restores it, and the quit writes generation 1;
    /// 3. restores generation 1, and the quit writes *nothing* (the file went at the first change,
    ///    and a generation 2 would only be declined);
    /// 4. finds no file, and walks the project without a restored figure to wait on.
    @Test func anAccountCrossesOnlyAsManyRelaunchesAsTheGenerationLimitAllowsWithoutAWalk() async throws {
        let (root, projectDir) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }

        // Launch 2.
        do {
            let session = await restoringStore(root: root)
            _ = await session.usage(project: project)
            #expect(await session.usageRestoreCount == 1, "launch 2 restored the verified file")
            try await putBlob("a change in launch 2", into: session)
            await session.flushUsageAccounts()
            #expect(try readPersisted(projectDir).unverifiedGenerations == 1)
        }
        // Launch 3.
        do {
            let session = await restoringStore(root: root)
            _ = await session.usage(project: project)
            #expect(await session.usageRestoreCount == 1, "launch 3 restored generation 1")
            try await putBlob("a change in launch 3", into: session)
            #expect(!FileManager.default.fileExists(atPath: accountFile(projectDir).path))
            await session.flushUsageAccounts()
            #expect(!FileManager.default.fileExists(atPath: accountFile(projectDir).path),
                    "a generation-1 account that changed is not written: the next launch would decline it")
            let lines = await session.usageLoggedLines
            #expect(lines.last == "usage flush: wrote 0 verified, 0 unverified, skipped 1", "\(lines)")
        }
        // Launch 4.
        let expected = try referenceTotals(projectDir)
        let fourth = await restoringStore(root: root)
        #expect(try await fourth.strictTotalUsage().bytesTotal == expected.bytes)
        #expect(await fourth.usageRestoreCount == 0)
        #expect(await fourth.usageMeasurementCount == 1, "no file: walked, at once")
        let line = try #require(await fourth.usageRestoreOutcomes[project])
        #expect(line.contains("reason=missing"), "\(line)")
        #expect(try readPersisted(projectDir).unverifiedGenerations == nil,
                "the walk wrote a verified file")
    }

    /// A generation-1 account that changed nothing keeps the file it restored from: the quit has
    /// nothing to write for it, and the next launch restores it again.
    @Test func aGenerationOneAccountThatChangedNothingKeepsItsFile() async throws {
        let (root, projectDir) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let session = await restoringStore(root: root)
            _ = await session.usage(project: project)
            try await putBlob("a change in launch 2", into: session)
            await session.flushUsageAccounts()
            #expect(try readPersisted(projectDir).unverifiedGenerations == 1)
        }
        do {
            let session = await restoringStore(root: root)
            _ = await session.usage(project: project)
            #expect(await session.usageRestoreCount == 1)
            await session.flushUsageAccounts()
            #expect(try readPersisted(projectDir).unverifiedGenerations == 1)
        }
        let again = await restoringStore(root: root)
        _ = try await again.strictTotalUsage()
        #expect(await again.usageRestoreCount == 1)
        #expect(await again.usageMeasurementCount == 0)
    }

    /// A file at the generation limit — which this build never writes, but another build or a
    /// hand-edit may — is declined, and the project walked.
    @Test func aFileAtGenerationTwoIsDeclinedOnRestore() async throws {
        let (root, projectDir) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try Data(contentsOf: accountFile(projectDir))
        var object = try #require(
            try JSONSerialization.jsonObject(with: original) as? [String: Any])
        object["unverifiedGenerations"] = 2
        try JSONSerialization.data(withJSONObject: object).write(to: accountFile(projectDir))
        let expected = try referenceTotals(projectDir)
        let store = await restoringStore(root: root)
        #expect(try await store.strictTotalUsage().bytesTotal == expected.bytes)
        #expect(await store.usageRestoreCount == 0)
        #expect(await store.usageMeasurementCount == 1, "a file at the limit is declined, and walked")
        let line = try #require(await store.usageRestoreOutcomes[project])
        #expect(line.contains("reason=unverified chain"), "\(line)")
        #expect(try readPersisted(projectDir).unverifiedGenerations == nil)
    }

    /// A walk that lands is a measure: the file it writes is a verified one, so the chain starts again.
    @Test func aLandedWalkResetsTheUnverifiedGeneration() async throws {
        let (root, projectDir) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let session = await restoringStore(root: root)
            _ = await session.usage(project: project)
            try await putBlob("a change before the quit", into: session)
            await session.flushUsageAccounts()
            #expect(try readPersisted(projectDir).unverifiedGenerations == 1)
        }
        let next = await restoringStore(root: root)
        _ = await next.usage(project: project)
        #expect(await next.usageRestoreCount == 1)
        #expect(await next.verifyRestoredUsage() == [project])
        let persisted = try readPersisted(projectDir)
        #expect((persisted.unverifiedGenerations ?? 0) == 0)
        let expected = try referenceTotals(projectDir)
        #expect(persisted.totalBytes == expected.bytes)
        // And it is a verified account again: a later change under it is written at the quit as such.
        try await putBlob("a change after the walk landed", into: next)
        await next.flushUsageAccounts()
        #expect((try readPersisted(projectDir).unverifiedGenerations ?? 0) == 0)
        #expect(await next.usageLoggedLines.last
            == "usage flush: wrote 1 verified, 0 unverified, skipped 0",
            "the generation is printed only when an unverified file was written")
    }

    /// The file a clean quit wrote is as stale as a restored one the moment anything moves again:
    /// the usage fingerprint does not cover the fan-out subdirectories, so a crash after a change
    /// that follows the quit flush must not leave it for the next launch to accept. Verified or not,
    /// the next change under the project removes it first. (The debounced flush does not re-arm
    /// this: it is followed by more work, not by the process's exit.)
    @Test func aChangeAfterTheQuitFlushRemovesTheFileItWrote() async throws {
        // A verified account: a walk landed, then the quit wrote it.
        do {
            let (root, projectDir) = try await persistedProject()
            defer { try? FileManager.default.removeItem(at: root) }
            let session = await restoringStore(root: root)
            _ = await session.usage(project: project)
            #expect(await session.verifyRestoredUsage() == [project])
            try await putBlob("a change after the walk landed", into: session)
            await session.flushUsageAccounts()
            #expect(try readPersisted(projectDir).unverifiedGenerations == nil,
                    "the quit wrote a verified file")
            try await putBlob("a change between the quit flush and the process exit", into: session)
            #expect(!FileManager.default.fileExists(atPath: accountFile(projectDir).path),
                    "a crash here must not leave a file that describes a disk it no longer matches")
            let expected = try referenceTotals(projectDir)
            let next = await restoringStore(root: root)
            #expect(try await next.strictTotalUsage().bytesTotal == expected.bytes)
            #expect(await next.usageRestoreCount == 0)
        }
        // The debounced flush leaves the file in place for a later change (the decision above).
        do {
            let (root, projectDir) = try await persistedProject()
            defer { try? FileManager.default.removeItem(at: root) }
            let session = await restoringStore(root: root)
            _ = await session.usage(project: project)
            #expect(await session.verifyRestoredUsage() == [project])
            try await putBlob("a change after the walk landed", into: session)
            await session.flushUsageAccounts(atQuit: false)
            #expect(FileManager.default.fileExists(atPath: accountFile(projectDir).path))
            try await putBlob("a change after the debounced flush", into: session)
            #expect(FileManager.default.fileExists(atPath: accountFile(projectDir).path))
        }
    }

    /// 1042: an unmeasured placeholder with a large hint (the file count of a declined file) was
    /// held for the large-project window, so its project's usage — and, for a replica, the whole
    /// node's budget — stayed unknown for ten minutes. The hint orders the queue; it holds nothing.
    /// A restored account with a figure, which is what the hold is for, is still held.
    @Test func anUnmeasuredProjectWithALargeHintIsWalkedWithoutWaitingForTheWindow() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let hinted = UUID(uuidString: "00000000-0000-0000-0000-0000000000C1")!
        let restored = UUID(uuidString: "00000000-0000-0000-0000-0000000000C2")!
        func dir(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
        try populateSyntheticStore(dir(hinted))
        try populateSyntheticStore(dir(restored))
        let first = makeStore(root: root)
        for id in [hinted, restored] { _ = await first.usage(project: id) }
        // Something added behind the store's back: its file is declined, and it is a placeholder.
        try write(1, to: "objects/zz/added", in: dir(hinted))

        let store = makeStore(root: root)
        store.setUsageMeasurementDeferred(true)
        await store.setUsageVerificationDelay(.milliseconds(20))
        await store.setUsageVerificationQuietPoll(.milliseconds(20))
        await store.setUsageVerificationQuietGate { true }
        await store.setUsageLargeProjectThresholds(files: 20, walkMs: 20_000)
        // The launch is 45 s old: the large-project window (10 minutes) is closed.
        let age = Box<Duration>(.seconds(45))
        await store.setUsageVerificationLaunchAge { age.value }
        let landed = Counter()
        await store.setUsageVerificationHandler { landed.bump() }
        await #expect(throws: HydrangeaUsageNotYetMeasured.self) {
            _ = try await store.strictTotalUsage()
        }
        #expect(await store.usageRestoreCount == 1, "only the unchanged project restored")
        let outcome = try #require(await store.usageRestoreOutcomes[hinted])
        #expect(outcome.contains("reason=fingerprint mismatch"), "\(outcome)")

        // The placeholder walks at once, window closed; the restored large account waits for it.
        try await waitUntil { landed.count >= 1 }
        #expect(landed.count == 1, "the placeholder landed without waiting for the window")
        #expect(await store.usageMeasurementCount == 1)
        #expect(await store.usageWalkCompletedLines[hinted] != nil)
        #expect(await store.projectsAwaitingStrictUsage() == [restored])
        let restoredFiles = try referenceTotals(dir(restored)).files
        let heldLine = "usage walk: project=\(restored.uuidString.prefix(8)) large files=\(restoredFiles)"
            + " held for large-project-window"
        let lines = await store.usageLoggedLines
        #expect(lines.filter { $0.contains("held for") } == [heldLine],
                "only the account with a figure is held: \(lines)")

        // Its window opens: it walks too.
        age.value = .seconds(600)
        try await waitUntil { landed.count >= 2 }
        #expect(await store.usageMeasurementCount == 2)
        #expect(await store.projectsAwaitingStrictUsage().isEmpty)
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

    /// A file without the field — every file a build before this one wrote — restores as a verified
    /// one, and a file with a key this build does not know is read as well, so an older build can
    /// read what this one writes (unknown keys ignored) and the reverse.
    @Test func aFileWithoutTheFieldRestoresAndOneWithUnknownKeysToo() async throws {
        let (root, projectDir) = try await persistedProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try Data(contentsOf: accountFile(projectDir))
        let text = try #require(String(data: original, encoding: .utf8))
        #expect(!text.contains("unverifiedGenerations"), "a measured account writes no generation")
        let plain = await restoringStore(root: root)
        _ = try await plain.strictTotalUsage()
        #expect(await plain.usageRestoreCount == 1)
        #expect(await plain.usageMeasurementCount == 0)

        var object = try #require(
            try JSONSerialization.jsonObject(with: original) as? [String: Any])
        object["aKeyFromTheFuture"] = "ignored"
        object["unverifiedGenerations"] = 1
        try JSONSerialization.data(withJSONObject: object).write(to: accountFile(projectDir))
        let carried = await restoringStore(root: root)
        _ = try await carried.strictTotalUsage()
        #expect(await carried.usageRestoreCount == 1, "a generation-1 file restores")
    }

    /// The order the paced pass walks in: projects not known to be large first (by file count), then
    /// those of unknown size, then the large ones — and a declined file's count still says "large".
    @Test func theVerificationQueueIsSmallFirstThenUnknownThenLarge() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // UUID order is the reverse of the order wanted.
        let large = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let unknown = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let small = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
        let smaller = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!
        func dir(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
        try populateSyntheticStore(dir(large))
        for index in 0..<8 { try write(10, to: "objects/00/s\(index)", in: dir(small)) }
        for index in 0..<3 { try write(10, to: "objects/00/t\(index)", in: dir(smaller)) }
        try write(10, to: "objects/00/u0", in: dir(unknown))
        let first = makeStore(root: root)
        for id in [large, small, smaller] { _ = await first.usage(project: id) }
        // The large project's file no longer matches its directories (something was added behind
        // the store's back): declined, so it is a placeholder — whose size the file still says.
        try write(1, to: "objects/zz/added", in: dir(large))

        let store = await deferredStore(root: root)
        await store.setUsageLargeProjectThresholds(files: 20, walkMs: 20_000)
        await #expect(throws: HydrangeaUsageNotYetMeasured.self) {
            _ = try await store.strictTotalUsage()
        }
        let line = try #require(await store.usageRestoreOutcomes[large])
        #expect(line.contains("reason=fingerprint mismatch"), "\(line)")
        #expect(await store.usageRestoreOutcomes[unknown]?.contains("reason=missing") == true)
        #expect(await store.projectsAwaitingStrictUsage() == [smaller, small, unknown, large])
    }

    /// 1042: a large project held for the ten-minute window kept every project queued behind it
    /// waiting (six on octopus). It now yields its turn: the small ones are walked while it is
    /// held, the hold's start is logged, and it walks when its window opens.
    @Test func aHeldLargeProjectDoesNotBlockTheSmallProjectsBehindIt() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let large = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
        let smallA = UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!
        let smallB = UUID(uuidString: "00000000-0000-0000-0000-0000000000B2")!
        func dir(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }
        try populateSyntheticStore(dir(large))
        for index in 0..<3 { try write(10, to: "objects/00/a\(index)", in: dir(smallA)) }
        for index in 0..<5 { try write(10, to: "objects/00/b\(index)", in: dir(smallB)) }
        let first = makeStore(root: root)
        for id in [large, smallA, smallB] { _ = await first.usage(project: id) }

        let store = await gatedStore(root: root, gate: QuietGate(quiet: true))
        await store.setUsageLargeProjectThresholds(files: 20, walkMs: 20_000)
        let age = Box<Duration>(.seconds(45))
        await store.setUsageVerificationLaunchAge { age.value }
        let landed = Counter()
        await store.setUsageVerificationHandler { landed.bump() }
        _ = try await store.strictTotalUsage()
        #expect(await store.usageRestoreCount == 3)

        // Each small project lands, and the handler hears of it, while the large one is held.
        try await waitUntil { landed.count >= 2 }
        #expect(landed.count == 2, "the budget heard of the small ones without waiting for the pass")
        #expect(await store.usageMeasurementCount == 2, "the small projects walked behind a held one")
        #expect(await store.projectsAwaitingStrictUsage() == [large])
        #expect(await store.usageVerificationScheduled, "the pass is still waiting for the large one")
        let largeFiles = try referenceTotals(dir(large)).files
        let held = "usage walk: project=00000000 large files=\(largeFiles) held for large-project-window"
        let heldLines = await store.usageLoggedLines
        #expect(heldLines.filter { $0 == held }.count == 1, "\(heldLines)")

        try await Task.sleep(for: .milliseconds(300))
        age.value = .seconds(600)
        try await waitUntil { landed.count >= 3 }
        #expect(await store.usageMeasurementCount == 3)
        #expect(await store.projectsAwaitingStrictUsage().isEmpty)
        let walk = try #require(await store.usageWalkCompletedLines[large])
        #expect(try #require(lineValue(walk, "deferredMs")) >= 250, "\(walk)")
        let afterLines = await store.usageLoggedLines
        #expect(afterLines.filter { $0 == held }.count == 1, "logged once: \(afterLines)")
    }
}
