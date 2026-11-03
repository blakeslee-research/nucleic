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
}
