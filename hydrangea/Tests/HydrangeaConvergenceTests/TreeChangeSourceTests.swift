import Foundation
import Testing
@testable import HydrangeaHostSensing
import HydrangeaProtocol

/// B5 S1: the platform watchers report create, modify, delete and rename in a nested tree within
/// 200 ms (well within, here: the bound below allows for a loaded CI host), never report `.git/`,
/// and keep watching a directory created after the watch began.
@Suite(.serialized) struct TreeChangeSourceTests {
    private func makeSource() -> (any HydrangeaTreeChangeSource)? {
        #if os(macOS)
        return DarwinFSEventsTreeChangeSource()
        #elseif os(Linux)
        return LinuxInotifyTreeChangeSource()
        #else
        return nil
        #endif
    }

    /// Collects every change a watch delivers.
    private actor Collector {
        private(set) var changes: [HydrangeaTreeChange] = []
        func add(_ batch: [HydrangeaTreeChange]) { changes.append(contentsOf: batch) }
        func paths(_ kind: HydrangeaTreeChange.Kind? = nil) -> Set<String> {
            Set(changes.filter { kind == nil || $0.kind == kind }.map(\.path))
        }
    }

    private func waitFor(
        _ collector: Collector, within seconds: Double = 2,
        _ condition: @escaping @Sendable (Collector) async -> Bool
    ) async throws -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if await condition(collector) { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return await condition(collector)
    }

    private func write(_ text: String, to path: String) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: false, encoding: .utf8)
    }

    @Test func reportsChangesInANestedTreeAndNeverGit() async throws {
        guard let source = makeSource() else { return }
        let root = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("tree-watch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        let file = { (root as NSString).appendingPathComponent($0) }
        try write("seed\n", to: file("src/deep/existing.txt"))
        try write("ref: refs/heads/main\n", to: file(".git/HEAD"))

        let collector = Collector()
        let stream = source.changes(under: root)
        let task = Task { for await batch in stream { await collector.add(batch) } }
        defer { task.cancel() }
        // Let the watch arm before the first write (FSEvents starts on its own queue).
        try await Task.sleep(for: .milliseconds(300))

        let started = Date()
        try write("edit\n", to: file("src/deep/existing.txt"))
        try write("new\n", to: file("src/deep/created.txt"))
        try write("index\n", to: file(".git/index"))
        #expect(try await waitFor(collector) {
            await $0.paths().isSuperset(of: ["src/deep/existing.txt", "src/deep/created.txt"])
        })
        #expect(Date().timeIntervalSince(started) < 1.5)

        try FileManager.default.moveItem(
            atPath: file("src/deep/created.txt"), toPath: file("src/deep/renamed.txt"))
        try FileManager.default.removeItem(atPath: file("src/deep/existing.txt"))
        #expect(try await waitFor(collector) {
            let all = await $0.paths()
            return all.contains("src/deep/renamed.txt") && all.contains("src/deep/created.txt")
        })
        #expect(try await waitFor(collector) {
            await $0.changes.contains {
                $0.path == "src/deep/existing.txt" && ($0.kind == .removed || $0.kind == .renamed)
            }
        })

        // A directory made after the watch began is watched too.
        try write("later\n", to: file("later/inner/file.txt"))
        #expect(try await waitFor(collector) {
            await $0.paths().contains("later/inner/file.txt")
        })
        try write("again\n", to: file("later/inner/file.txt"))
        try await Task.sleep(for: .milliseconds(200))
        #expect(await collector.paths().allSatisfy { !HydrangeaTreeChange.isGitInternal($0) })
    }

    @Test func cancellingTheStreamStopsTheWatch() async throws {
        guard let source = makeSource() else { return }
        let root = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("tree-watch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let collector = Collector()
        let task = Task {
            for await batch in source.changes(under: root) { await collector.add(batch) }
        }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        await task.value
        try write("after\n", to: (root as NSString).appendingPathComponent("after.txt"))
        try await Task.sleep(for: .milliseconds(300))
        #expect(await collector.changes.isEmpty)
    }

    #if os(Linux)
    /// An overflowed kernel queue is a rescan: the source cannot say what changed. The kernel
    /// coalesces repeats and the reader drains continuously, so a real overflow cannot be forced
    /// reliably; the overflow record (wd -1, `IN_Q_OVERFLOW`) is fed to the parser as read.
    @Test func aQueueOverflowYieldsARescan() {
        let (_, continuation) = AsyncStream<[HydrangeaTreeChange]>.makeStream()
        let watch = LinuxInotifyTreeWatch(root: "/nonexistent", continuation: continuation)
        var record = [UInt8](repeating: 0, count: 16)
        withUnsafeBytes(of: Int32(-1)) { record.replaceSubrange(0..<4, with: $0) }
        withUnsafeBytes(of: UInt32(0x4000)) { record.replaceSubrange(4..<8, with: $0) }
        #expect(watch.parse(record, count: record.count) == [.rescan])
    }
    #endif
}
