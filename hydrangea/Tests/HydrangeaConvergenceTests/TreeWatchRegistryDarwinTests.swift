#if os(macOS)
import Darwin
import Foundation
import Testing
@testable import HydrangeaConvergence
import HydrangeaHostSensing
import HydrangeaProtocol

/// The shared registry over real FSEvents (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §12): a
/// project root with 20 nested worktrees is one stream, a 10,000-file burst reaches every
/// subscriber with a bounded queue time, and the root repository's `.git/` never reaches the
/// callback. The same burst over one unshared stream per tree (the pre-registry shape) is measured
/// alongside, and both are printed for the record.
@Suite(.serialized) struct TreeWatchRegistryDarwinTests {
    private static let nested = 20
    private static let files = 10_000

    private final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var batches = 0
        private var paths = 0
        private var rescans = 0
        private var task: Task<Void, Never>?

        init(_ stream: AsyncStream<[HydrangeaTreeChange]>) {
            task = Task { [self] in
                for await batch in stream {
                    lock.withLock {
                        batches += 1
                        paths += batch.count
                        if batch.contains(where: { $0.kind == .rescan }) { rescans += 1 }
                    }
                }
            }
        }

        var counts: (batches: Int, paths: Int, rescans: Int) {
            lock.withLock { (batches, paths, rescans) }
        }

        func cancel() async {
            task?.cancel()
            await task?.value
        }
    }

    private static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    private static func makeTree() throws -> (root: String, worktrees: [String]) {
        let root = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("treewatch-darwin-\(UUID().uuidString)")
        let manager = FileManager.default
        try manager.createDirectory(
            atPath: root + "/.git/objects", withIntermediateDirectories: true)
        try manager.createDirectory(atPath: root + "/src", withIntermediateDirectories: true)
        var worktrees: [String] = []
        for index in 0..<nested {
            let worktree = root + "/.nucleic/worktrees/w\(index)"
            try manager.createDirectory(atPath: worktree + "/src", withIntermediateDirectories: true)
            try "gitdir: \(root)/.git/worktrees/w\(index)\n".write(
                toFile: worktree + "/.git", atomically: false, encoding: .utf8)
            worktrees.append(worktree)
        }
        return (root, worktrees)
    }

    /// Writes `files` files: nine in ten spread over the worktrees, the rest in the root.
    private static func burst(root: String, worktrees: [String], tag: String) {
        let data = Data("x\n".utf8)
        for index in 0..<files {
            let directory = index % 10 == 0
                ? root + "/src" : worktrees[(index / 10) % worktrees.count] + "/src"
            FileManager.default.createFile(
                atPath: "\(directory)/\(tag)-\(index).txt", contents: data)
        }
    }

    /// Waits until no inbox has received anything for `quiet`.
    private static func waitQuiet(_ inboxes: [Inbox], quiet: Duration = .milliseconds(600)) async throws {
        var last = -1
        var stableSince = ContinuousClock.now
        let deadline = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < deadline {
            let total = inboxes.reduce(0) { $0 + $1.counts.batches }
            if total != last {
                last = total
                stableSince = .now
            } else if ContinuousClock.now - stableSince >= quiet {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func nestedRootsAreOneStreamAndABurstStaysBounded() async throws {
        let (root, worktrees) = try Self.makeTree()
        defer { try? FileManager.default.removeItem(atPath: root) }

        // Baseline: the same burst with nothing watching, so the rest is the watchers' share.
        let baselineStart = Self.cpuSeconds()
        Self.burst(root: root, worktrees: worktrees, tag: "baseline")
        try await Task.sleep(for: .milliseconds(600))
        let baselineCPU = Self.cpuSeconds() - baselineStart

        // Before: one unshared stream per tree, as each caller opened its own.
        let backend = DarwinFSEventsTreeChangeSource()
        let unshared = [Inbox(backend.changes(under: root))]
            + worktrees.map { Inbox(backend.changes(under: $0)) }
        try await Task.sleep(for: .milliseconds(500))
        let beforeStart = Self.cpuSeconds()
        let beforeClock = ContinuousClock.now
        Self.burst(root: root, worktrees: worktrees, tag: "before")
        try await Self.waitQuiet(unshared)
        let beforeCPU = Self.cpuSeconds() - beforeStart
        let beforeWall = ContinuousClock.now - beforeClock
        let beforeBatches = unshared.reduce(0) { $0 + $1.counts.batches }
        for inbox in unshared { await inbox.cancel() }

        // After: the registry, the root excluding its nested watches as the node subscribes.
        let registry = HydrangeaTreeWatchRegistry(backend: backend)
        let rootInbox = Inbox(registry.changes(
            under: root, options: HydrangeaTreeWatchOptions(excludesNestedWatches: true)))
        let worktreeInboxes = worktrees.map { Inbox(registry.changes(under: $0)) }
        let shared = [rootInbox] + worktreeInboxes
        try await Task.sleep(for: .milliseconds(500))
        #expect(registry.diagnostics.streams == 1)
        #expect(registry.diagnostics.subscribers == Self.nested + 1)

        let afterStart = Self.cpuSeconds()
        let afterClock = ContinuousClock.now
        Self.burst(root: root, worktrees: worktrees, tag: "after")
        try await Self.waitQuiet(shared)
        let afterCPU = Self.cpuSeconds() - afterStart
        let afterWall = ContinuousClock.now - afterClock
        let diagnostics = registry.diagnostics

        // Every tree heard of its files (as paths, or as one rescan after an overflow).
        for inbox in shared {
            let counts = inbox.counts
            #expect(counts.batches > 0)
            #expect(counts.paths > 0 || counts.rescans > 0)
        }
        #expect(registry.diagnostics.streams == 1)
        // The delivery queue never held one call long, and stat'ed each path at most once a window.
        #expect(diagnostics.maxBusySeconds < 0.5)
        #expect(diagnostics.stats <= diagnostics.events)

        // The root repository's bookkeeping is excluded in the kernel.
        let eventsBeforeGit = registry.diagnostics.events
        let data = Data("pack\n".utf8)
        for index in 0..<2_000 {
            FileManager.default.createFile(atPath: "\(root)/.git/objects/o\(index)", contents: data)
        }
        try await Task.sleep(for: .milliseconds(800))
        let gitEvents = registry.diagnostics.events - eventsBeforeGit

        print("""
            TREEWATCH-DARWIN baseline (no watcher): cpu=\(String(format: "%.3f", baselineCPU))s
            TREEWATCH-DARWIN before: streams=\(Self.nested + 1) batches=\(beforeBatches) \
            cpu=\(String(format: "%.3f", beforeCPU))s wall=\(beforeWall)
            TREEWATCH-DARWIN after: streams=\(diagnostics.streams) \(diagnostics) \
            cpu=\(String(format: "%.3f", afterCPU))s wall=\(afterWall) gitEvents=\(gitEvents)
            """)
        #expect(gitEvents < 50)
        for inbox in shared { await inbox.cancel() }
        try await Task.sleep(for: .milliseconds(1_500))
        #expect(registry.diagnostics.streams == 0)
        #expect(registry.diagnostics.subscribers == 0)
    }
}
#endif
