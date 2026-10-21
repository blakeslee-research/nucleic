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

    private func settle() async throws { try await Task.sleep(for: .milliseconds(30)) }

    @Test func nestedRootsShareTheBroadestRootsStream() async throws {
        let h = Harness()
        let root = Inbox(h.registry.changes(under: "/p/"))
        let a = Inbox(h.registry.changes(under: "/p/.nucleic/worktrees/a"))
        let b = Inbox(h.registry.changes(under: "/p/.nucleic/worktrees/b"))
        let elsewhere = Inbox(h.registry.changes(under: "/q"))
        h.drain()
        #expect(h.backend.activeRoots == ["/p", "/q"])
        #expect(h.registry.diagnostics.streams == 2)
        #expect(h.registry.diagnostics.subscribers == 4)
        for inbox in [root, a, b, elsewhere] { await inbox.cancel() }
    }

    @Test func aBroaderRootAdoptsNestedStreamsAndANarrowerOneSplitsBack() async throws {
        let h = Harness()
        let a = Inbox(h.registry.changes(under: "/p/w/a"))
        let b = Inbox(h.registry.changes(under: "/p/w/b"))
        h.drain()
        #expect(h.backend.activeRoots == ["/p/w/a", "/p/w/b"])

        let root = Inbox(h.registry.changes(under: "/p"))
        h.drain()
        // The nested streams run on through the grace, so nothing is lost while /p arms.
        #expect(h.backend.activeRoots == ["/p", "/p/w/a", "/p/w/b"])
        #expect(h.registry.diagnostics.retiringStreams == 2)
        // An event the old stream and the new one both see reaches `a` once.
        h.emit(["w/a/x.txt"], from: "/p")
        h.emit(["x.txt"], from: "/p/w/a")
        h.flush()  // Ends the window and the grace together.
        try await a.waitForBatches(1)
        #expect(a.all == [[HydrangeaTreeChange(path: "x.txt", kind: .modified)]])
        #expect(h.backend.activeRoots == ["/p"])
        #expect(h.registry.diagnostics.retiringStreams == 0)

        // The broad subscriber leaves: once the re-plan delay passes, the nested ones get their
        // own streams back, and /p retires after its grace.
        await root.cancel()
        try await settle()
        h.drain()
        #expect(h.backend.activeRoots == ["/p"])
        h.flush()
        #expect(h.backend.activeRoots == ["/p", "/p/w/a", "/p/w/b"])
        h.flush()
        #expect(h.backend.activeRoots == ["/p/w/a", "/p/w/b"])
        await a.cancel()
        await b.cancel()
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

    @Test func anOverflowingWindowIsOneRescanWithNoStat() async throws {
        let h = Harness(maxBufferedPaths: 8)
        let inbox = Inbox(h.registry.changes(under: "/p"))
        let calm = Inbox(h.registry.changes(under: "/p/calm"))
        h.drain()
        h.emit((0..<20).map { "burst/\($0)" } + ["calm/one"], from: "/p", hint: .flags(.created))
        h.flush()
        try await inbox.waitForBatches(1)
        try await calm.waitForBatches(1)
        #expect(inbox.all == [[.rescan]])
        #expect(calm.all == [[HydrangeaTreeChange(path: "one", kind: .removed)]])
        #expect(h.backend.statCount == 1)
        #expect(h.registry.diagnostics.droppedBursts == 1)
        // The next window starts clean.
        h.emit(["after"], from: "/p")
        h.flush()
        try await inbox.waitForBatches(2)
        #expect(inbox.all.last == [HydrangeaTreeChange(path: "after", kind: .modified)])
        await inbox.cancel()
        await calm.cancel()
    }

    @Test func aPlatformRescanReachesEverySubscriberOfTheStream() async throws {
        let h = Harness()
        let outer = Inbox(h.registry.changes(under: "/p"))
        let inner = Inbox(h.registry.changes(under: "/p/wt"))
        h.drain()
        h.backend.emit([.rescan, HydrangeaTreeWatchEvent(path: "x", hint: .kind(.created))], from: "/p")
        h.flush()
        try await outer.waitForBatches(1)
        try await inner.waitForBatches(1)
        #expect(outer.all == [[.rescan]])
        #expect(inner.all == [[.rescan]])
        await outer.cancel()
        await inner.cancel()
    }

    @Test func aConsumerThatFallsBehindGetsOneMergedBatch() async throws {
        let h = Harness(maxBufferedPaths: 4)
        let stream = h.registry.changes(under: "/p")
        h.drain()
        // Nobody reads: three windows pile up in a one-batch buffer.
        h.emit(["a", "b"], from: "/p")
        h.flush()
        h.emit(["b", "c"], from: "/p")
        h.flush()
        #expect(h.registry.diagnostics.coalescedBatches == 1)
        var iterator = stream.makeAsyncIterator()
        let merged = await iterator.next()
        #expect(merged?.map(\.path) == ["a", "b", "c"])
        // Two batches that together pass the bound become one rescan.
        h.emit(["1", "2", "3"], from: "/p")
        h.flush()
        h.emit(["4", "5"], from: "/p")
        h.flush()
        #expect(await iterator.next() == [.rescan])
        #expect(h.registry.diagnostics.droppedBursts == 1)
    }

    @Test func unsubscribingLeavesNoStreamOrSubscriber() async throws {
        let h = Harness()
        var inboxes: [Inbox] = []
        for root in ["/p", "/p/a", "/p/b", "/q", "/q/x/y"] {
            inboxes.append(Inbox(h.registry.changes(under: root)))
        }
        h.drain()
        #expect(h.backend.activeRoots == ["/p", "/q"])
        h.emit(["a/pending"], from: "/p")
        for inbox in inboxes { await inbox.cancel() }
        try await settle()
        h.flush()
        #expect(h.backend.activeRoots.isEmpty)
        #expect(h.scheduler.pending == 0)
        let diagnostics = h.registry.diagnostics
        #expect(diagnostics.streams == 0)
        #expect(diagnostics.retiringStreams == 0)
        #expect(diagnostics.subscribers == 0)
        #expect(diagnostics.bufferedPaths == 0)
        // The teardown re-planned once, so /p and /q were never split into their nested roots.
        #expect(h.backend.openedCount == 2)
    }

    @Test func diagnosticsReportAtMostOncePerIntervalAndOnABurst() async throws {
        let backend = FakeTreeWatchBackend()
        let scheduler = ManualTreeWatchScheduler()
        let clock = TestNanos()
        let reports = Reports()
        var configuration = HydrangeaTreeWatchRegistry.Configuration()
        configuration.maxBufferedPaths = 2
        let registry = HydrangeaTreeWatchRegistry(
            backend: backend, configuration: configuration,
            queue: DispatchQueue(label: "test.treewatch.report"), scheduler: scheduler.schedule,
            report: { reports.add($0) }, now: { clock.value })
        let inbox = Inbox(registry.changes(under: "/p"))
        registry.queue.sync {}
        #expect(reports.count == 1)  // The first activity reports.
        let second = Inbox(registry.changes(under: "/q"))
        registry.queue.sync {}
        #expect(reports.count == 1)  // Shape changed, but within the minute.
        clock.advance(seconds: 6)
        backend.emit(["a", "b", "c"].map { HydrangeaTreeWatchEvent(path: $0, hint: .kind(.created)) }, from: "/p")
        registry.queue.sync {}
        scheduler.fire(registry)
        #expect(reports.count == 2)  // A new burst reports after 5 s.
        #expect(reports.last?.droppedBursts == 1)
        await second.cancel()
        try await settle()
        registry.queue.sync {}
        scheduler.fire(registry)
        #expect(reports.count == 2)  // Within the minute again.
        clock.advance(seconds: 61)
        backend.emit([HydrangeaTreeWatchEvent(path: "d", hint: .kind(.created))], from: "/p")
        registry.queue.sync {}
        #expect(reports.count == 3)
        #expect(reports.last?.subscribers == 1)
        #expect(reports.last.map { "\($0)" }?.hasPrefix("watchers=1 retiring=0 subscribers=1") == true)
        await inbox.cancel()
    }

    // MARK: - check-ignore batching

    @Test func checkIgnoreRunsOncePerWindowPerRoot() {
        var batches = HydrangeaCheckIgnoreBatches()
        // The first caller leads; callers during its check join the next one.
        #expect(batches.begin(["a", "b"], in: "/p") == ["a", "b"])
        #expect(batches.begin(["c"], in: "/p") == nil)
        #expect(batches.begin(["b", "d"], in: "/p") == nil)
        #expect(batches.begin(["z"], in: "/q") == ["z"])
        #expect(batches.next(in: "/p") == ["c", "b", "d"])
        #expect(batches.next(in: "/p") == nil)
        #expect(!batches.isRunning("/p"))
        #expect(batches.next(in: "/q") == nil)
        #expect(batches.checks == 3)
        // The loop ended: the next caller leads again.
        #expect(batches.begin(["e"], in: "/p") == ["e"])
        #expect(batches.next(in: "/p") == nil)
        #expect(batches.begin([], in: "/p") == nil)
        #expect(!batches.isRunning("/p"))
    }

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

    @Test func theByteWiseGitCheckAgreesWithIsGitInternal() {
        let corpus = [
            "", ".git", ".git/", ".git/index", "a/.git", "a/.git/x", "a/.gitx", "a/x.git",
            ".github/workflows", "a/.git/", "a//.git//b", ".gitignore", "git", "a/b/c", "/.git",
            ".git.", "x/.GIT/y", "üñ/.git/ï", "src/.gitkeep",
        ]
        for path in corpus {
            #expect(HydrangeaTreeWatchPath.isGitInternal(path) == HydrangeaTreeChange.isGitInternal(path),
                "\(path)")
        }
    }

    /// A burst over a root with 20 nested worktrees: every event is checked against every
    /// subscriber, so this is the routing cost the registry adds per event. Recorded, and bounded
    /// loosely enough for a loaded debug build.
    @Test func routingABurstPastTwentyOneSubscribersStaysCheap() async throws {
        let h = Harness(maxBufferedPaths: 50_000)
        let root = Inbox(h.registry.changes(
            under: "/p", options: HydrangeaTreeWatchOptions(excludesNestedWatches: true)))
        let worktrees = (0..<20).map { Inbox(h.registry.changes(under: "/p/.nucleic/worktrees/w\($0)")) }
        h.drain()
        let events = (0..<20_000).map { index in
            HydrangeaTreeWatchEvent(
                path: index % 10 == 0
                    ? "src/f\(index).txt" : ".nucleic/worktrees/w\((index / 10) % 20)/src/f\(index).txt",
                hint: .kind(.created))
        }
        for start in stride(from: 0, to: events.count, by: 500) {
            h.backend.emit(Array(events[start..<start + 500]), from: "/p")
        }
        h.flush()
        let diagnostics = h.registry.diagnostics
        print("TREEWATCH-ROUTE events=\(diagnostics.events) busy=\(diagnostics.busySeconds)s "
            + "max=\(diagnostics.maxBusySeconds)s")
        #expect(diagnostics.events == 20_000)
        #expect(diagnostics.busySeconds < 2)
        try await root.waitForBatches(1)
        #expect(root.paths.count == 2_000)
        for inbox in worktrees { try await inbox.waitForBatches(1) }
        #expect(worktrees.reduce(0) { $0 + $1.paths.count } == 18_000)
        await root.cancel()
        for inbox in worktrees { await inbox.cancel() }
    }

    @Test func relativePathIsByteWiseAndKeepsItsAnswers() {
        #expect(HydrangeaTreeChange.relativePath("/p/a/b", under: "/p") == "a/b")
        #expect(HydrangeaTreeChange.relativePath("/p/a/b", under: "/p/") == "a/b")
        #expect(HydrangeaTreeChange.relativePath("/p", under: "/p") == "")
        #expect(HydrangeaTreeChange.relativePath("/pq/a", under: "/p") == nil)
        #expect(HydrangeaTreeChange.relativePath("/a/b", under: "/") == "a/b")
        #expect(HydrangeaTreeChange.relativePath("/ü/ñ", under: "/ü") == "ñ")
        #expect(HydrangeaTreeWatchPath.isWithin("wt/a", "wt"))
        #expect(!HydrangeaTreeWatchPath.isWithin("wtx/a", "wt"))
        #expect(HydrangeaTreeWatchPath.strip("", from: "x") == "x")
    }
}

private final class TestNanos: @unchecked Sendable {
    private let lock = NSLock()
    private var nanos: UInt64 = 1_000_000_000
    var value: UInt64 { lock.withLock { nanos } }
    func advance(seconds: UInt64) { lock.withLock { nanos += seconds * 1_000_000_000 } }
}

private final class Reports: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [HydrangeaTreeWatchRegistry.Diagnostics] = []
    func add(_ diagnostics: HydrangeaTreeWatchRegistry.Diagnostics) { lock.withLock { all.append(diagnostics) } }
    var count: Int { lock.withLock { all.count } }
    var last: HydrangeaTreeWatchRegistry.Diagnostics? { lock.withLock { all.last } }
}
