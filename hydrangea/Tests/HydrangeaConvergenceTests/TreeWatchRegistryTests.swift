import Foundation
import Testing
@testable import HydrangeaConvergence
import HydrangeaCore
import HydrangeaProtocol

/// A platform backend the test drives: it records every watch it was asked for, delivers what the
/// test emits on the registry's queue, and counts stats.
final class FakeTreeWatchBackend: HydrangeaTreeWatchBackend, @unchecked Sendable {
    private struct Watch {
        let root: String
        let queue: DispatchQueue
        let deliver: @Sendable ([HydrangeaTreeWatchEvent]) -> Void
        var cancelled = false
    }

    private final class Handle: HydrangeaTreeWatchHandle, @unchecked Sendable {
        let cancelImpl: @Sendable () -> Void
        init(_ cancel: @escaping @Sendable () -> Void) { cancelImpl = cancel }
        func cancel() { cancelImpl() }
    }

    private let lock = NSLock()
    private var watches: [Int: Watch] = [:]
    private var stats: [String] = []
    var existing: Set<String> = []

    func watch(
        root: String, on queue: DispatchQueue,
        deliver: @escaping @Sendable ([HydrangeaTreeWatchEvent]) -> Void
    ) -> any HydrangeaTreeWatchHandle {
        let id = lock.withLock {
            let id = watches.count
            watches[id] = Watch(root: root, queue: queue, deliver: deliver)
            return id
        }
        return Handle { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.watches[id]?.cancelled = true }
        }
    }

    func itemExists(atPath absolutePath: String) -> Bool {
        lock.withLock {
            stats.append(absolutePath)
            return existing.contains(absolutePath)
        }
    }

    /// Roots with a live watch, sorted (one entry per watch).
    var activeRoots: [String] {
        lock.withLock { watches.values.filter { !$0.cancelled }.map(\.root).sorted() }
    }

    /// Every watch ever opened.
    var openedCount: Int { lock.withLock { watches.count } }

    var statCount: Int { lock.withLock { stats.count } }

    /// Delivers `events` from the newest live watch of `root`, as the platform would.
    func emit(_ events: [HydrangeaTreeWatchEvent], from root: String) {
        let target = lock.withLock {
            watches.sorted { $0.key > $1.key }.first { $0.value.root == root && !$0.value.cancelled }?
                .value
        }
        guard let target else {
            Issue.record("no live watch of \(root)")
            return
        }
        target.queue.async { target.deliver(events) }
    }
}

/// Windows and retire graces run when the test says.
final class ManualTreeWatchScheduler: @unchecked Sendable {
    private let lock = NSLock()
    private var work: [@Sendable () -> Void] = []

    var schedule: HydrangeaTreeWatchRegistry.Scheduler {
        { [self] _, item in lock.withLock { work.append(item) } }
    }

    var pending: Int { lock.withLock { work.count } }

    /// Runs everything scheduled so far on `registry`'s queue.
    func fire(_ registry: HydrangeaTreeWatchRegistry) {
        let items = lock.withLock {
            defer { work.removeAll() }
            return work
        }
        for item in items { registry.queue.sync(execute: item) }
    }
}

/// The shared watcher registry (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §12) over a fake
/// backend: one stream per distinct root with nested roots served by prefix, routing, coalescing
/// with an overflow burst, no stat before the window, and nothing left after unsubscribing.
@Suite(.serialized) struct TreeWatchRegistryTests {
    private struct Harness {
        let backend = FakeTreeWatchBackend()
        let scheduler = ManualTreeWatchScheduler()
        let registry: HydrangeaTreeWatchRegistry

        init(maxBufferedPaths: Int = 64) {
            var configuration = HydrangeaTreeWatchRegistry.Configuration()
            configuration.maxBufferedPaths = maxBufferedPaths
            registry = HydrangeaTreeWatchRegistry(
                backend: backend, configuration: configuration,
                queue: DispatchQueue(label: "test.treewatch"), scheduler: scheduler.schedule)
        }

        /// Waits until the registry's queue has run everything handed to it so far.
        func drain() { registry.queue.sync {} }

        func emit(_ paths: [String], from root: String, hint: HydrangeaTreeWatchEvent.Hint = .kind(.modified)) {
            backend.emit(paths.map { HydrangeaTreeWatchEvent(path: $0, hint: hint) }, from: root)
            drain()
        }

        /// Ends the window: every pending subscriber gets its batch.
        func flush() {
            drain()
            scheduler.fire(registry)
        }
    }

    /// A subscriber's batches as they arrive.
    private final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var batches: [[HydrangeaTreeChange]] = []
        private var task: Task<Void, Never>?

        init(_ stream: AsyncStream<[HydrangeaTreeChange]>) {
            task = Task { [self] in
                for await batch in stream { lock.withLock { batches.append(batch) } }
            }
        }

        var all: [[HydrangeaTreeChange]] { lock.withLock { batches } }
        var paths: [String] { all.flatMap { $0.map(\.path) } }

        func waitForBatches(_ count: Int) async throws {
            for _ in 0..<300 where all.count < count {
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func cancel() async {
            task?.cancel()
            await task?.value
        }
    }

    @Test func eventsRouteByPrefixAndNestedWatchesCanBeLeftOut() async throws {
        let h = Harness()
        let all = Inbox(h.registry.changes(under: "/p"))
        let outer = Inbox(h.registry.changes(
            under: "/p", options: HydrangeaTreeWatchOptions(excludesNestedWatches: true)))
        let excluded = Inbox(h.registry.changes(
            under: "/p", options: HydrangeaTreeWatchOptions(excludedPrefixes: ["build"])))
        let inner = Inbox(h.registry.changes(under: "/p/wt"))
        h.drain()
        h.emit(["src/a.swift", "wt/b.swift", "wt", "build/out.o", ".git/index", "wt/.git"], from: "/p")
        h.flush()
        try await all.waitForBatches(1)
        try await outer.waitForBatches(1)
        try await excluded.waitForBatches(1)
        try await inner.waitForBatches(1)
        #expect(all.paths == ["src/a.swift", "wt/b.swift", "wt", "build/out.o"])
        // The nested root's own entry stays; what is inside it does not.
        #expect(outer.paths == ["src/a.swift", "wt", "build/out.o"])
        #expect(excluded.paths == ["src/a.swift", "wt/b.swift", "wt"])
        #expect(inner.paths == ["b.swift"])

        // Once the nested watch is gone, the outer subscriber sees its tree again.
        await inner.cancel()
        h.drain()
        h.emit(["wt/c.swift"], from: "/p")
        h.flush()
        try await outer.waitForBatches(2)
        #expect(outer.all.last == [HydrangeaTreeChange(path: "wt/c.swift", kind: .modified)])
        for inbox in [all, outer, excluded] { await inbox.cancel() }
    }

    @Test func aWindowCoalescesToOneEntryPerPathAndStatsOnlyAfterIt() async throws {
        let h = Harness()
        h.backend.existing = ["/p/kept.txt", "/p/made.txt"]
        let inbox = Inbox(h.registry.changes(under: "/p"))
        h.drain()
        for _ in 0..<500 {
            h.backend.emit(
                [HydrangeaTreeWatchEvent(path: "kept.txt", hint: .flags(.modified)),
                 HydrangeaTreeWatchEvent(path: "made.txt", hint: .flags(.created)),
                 HydrangeaTreeWatchEvent(path: "gone.txt", hint: .flags(.created))],
                from: "/p")
        }
        h.emit(["gone.txt"], from: "/p", hint: .flags(.removed))
        // 1,501 events routed, nothing stat'ed yet.
        #expect(h.backend.statCount == 0)
        #expect(h.registry.diagnostics.events == 1501)
        #expect(h.registry.diagnostics.bufferedPaths == 3)
        h.flush()
        // One stat per distinct path, after the window.
        #expect(h.backend.statCount == 3)
        try await inbox.waitForBatches(1)
        #expect(inbox.all == [[
            HydrangeaTreeChange(path: "kept.txt", kind: .modified),
            HydrangeaTreeChange(path: "made.txt", kind: .created),
            HydrangeaTreeChange(path: "gone.txt", kind: .removed),
        ]])
        await inbox.cancel()
    }

    // MARK: - check-ignore batching

    @Test func checkIgnoreOverStdinAnswersForOddPaths() async throws {
        let root = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("check-ignore-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let git = GitRunner()
        try await git.checked(["init", "-q"], in: root)
        try "*.log\nbuild/\n".write(
            toFile: (root as NSString).appendingPathComponent(".gitignore"), atomically: true,
            encoding: .utf8)
        let paths = ["a.log", "src/main.swift", "build/x.o", "with space.log", "line\nbreak.log",
                     "ünï.txt"]
        let input = HydrangeaCheckIgnoreBatches.stdin(for: paths)
        let result = try await git.runStreamingInput(
            HydrangeaCheckIgnoreBatches.arguments, in: root, timeout: 30,
            produce: { try await $0.write(input) })
        #expect(result.status == 0)
        #expect(HydrangeaCheckIgnoreBatches.ignored(fromOutput: result.stdout)
            == ["a.log", "build/x.o", "with space.log", "line\nbreak.log"])
    }

}
