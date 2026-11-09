import Foundation
import Testing
@testable import HydrangeaConvergence
import HydrangeaProtocol

/// The registry drops build and VCS directories' events before any subscriber buffers them, and a
/// storm of events is coalesced and reported once (Canary 1036: 140k events in 12 minutes from a
/// build inside a watched worktree). Synthetic paths over a fake backend; no FSEvents.
@Suite(.serialized) struct HydrangeaTreeWatchCoalescingTests {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var nanos: UInt64 = 1_000_000_000
        var value: UInt64 { lock.withLock { nanos } }
        func advance(seconds: Double) { lock.withLock { nanos += UInt64(seconds * 1_000_000_000) } }
    }

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ line: String) { lock.withLock { items.append(line) } }
        var all: [String] { lock.withLock { items } }
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var batches: [[HydrangeaTreeChange]] = []
        private var task: Task<Void, Never>?

        init(_ stream: AsyncStream<[HydrangeaTreeChange]>) {
            task = Task { [self] in
                for await batch in stream { lock.withLock { batches.append(batch) } }
            }
        }

        var all: [[HydrangeaTreeChange]] { lock.withLock { batches } }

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

    private struct Harness {
        let backend = FakeTreeWatchBackend()
        let scheduler = ManualTreeWatchScheduler()
        let clock = Clock()
        let lines = Lines()
        let registry: HydrangeaTreeWatchRegistry

        init(stormThreshold: Int = 2000) {
            var configuration = HydrangeaTreeWatchRegistry.Configuration()
            configuration.stormThreshold = stormThreshold
            let clock = clock
            let lines = lines
            registry = HydrangeaTreeWatchRegistry(
                backend: backend, configuration: configuration,
                queue: DispatchQueue(label: "test.treewatch.coalescing"),
                scheduler: scheduler.schedule, now: { clock.value },
                stormLog: { lines.add($0) })
        }

        func drain() { registry.queue.sync {} }

        func emit(_ paths: [String], from root: String) {
            backend.emit(
                paths.map { HydrangeaTreeWatchEvent(path: $0, hint: .kind(.modified)) }, from: root)
            drain()
        }

        func fire() {
            drain()
            scheduler.fire(registry)
        }
    }

    @Test func eventsInsideBuildAndVCSDirectoriesNeverReachASubscriber() async throws {
        let h = Harness()
        let inbox = Collector(h.registry.changes(under: "/p"))
        h.drain()
        let churn = (0..<500).map { "hydrangea/.build/w5/debug/\($0).o" }
            + (0..<500).map { "web/node_modules/pkg/\($0).js" }
        h.emit(churn + ["src/a.swift", ".swiftpm/xcode/x", "DerivedData/Logs/y"], from: "/p")
        h.fire()
        try await inbox.waitForBatches(1)
        #expect(inbox.all == [[HydrangeaTreeChange(path: "src/a.swift", kind: .modified)]])
        // Every event was counted; none overflowed the subscriber's buffer into a rescan.
        let diagnostics = h.registry.diagnostics
        #expect(diagnostics.events == 1003)
        #expect(diagnostics.droppedBursts == 0)
        #expect(diagnostics.batches == 1)
        await inbox.cancel()
    }

    @Test func onlyBuildOutputMeansNoBatchAndNoWindow() async throws {
        let h = Harness()
        let inbox = Collector(h.registry.changes(under: "/p"))
        h.drain()
        h.emit((0..<200).map { ".build/x/\($0)" }, from: "/p")
        #expect(h.scheduler.pending == 0)  // Nothing buffered, so no flush was armed.
        h.fire()
        try await Task.sleep(for: .milliseconds(30))
        #expect(inbox.all.isEmpty)
        await inbox.cancel()
    }

    @Test func aSubscriberRootedInsideAnExcludedDirectoryStillSeesItsOwnTree() async throws {
        let h = Harness()
        let inbox = Collector(h.registry.changes(under: "/p/.build/scratch"))
        h.drain()
        h.emit(["a.o", "nested/b.o", "node_modules/skip.js"], from: "/p/.build/scratch")
        h.fire()
        try await inbox.waitForBatches(1)
        #expect(Set(inbox.all.flatMap { $0.map(\.path) }) == ["a.o", "nested/b.o"])
        await inbox.cancel()
    }

    @Test func aBurstOfEventsForTheSamePathsIsOneBatch() async throws {
        let h = Harness()
        let inbox = Collector(h.registry.changes(under: "/p"))
        h.drain()
        for _ in 0..<100 { h.emit((0..<10).map { "src/f\($0).swift" }, from: "/p") }
        h.fire()
        try await inbox.waitForBatches(1)
        #expect(inbox.all.count == 1)
        #expect(inbox.all[0].count == 10)
        #expect(h.registry.diagnostics.events == 1000)
        #expect(h.registry.diagnostics.batches == 1)
        await inbox.cancel()
    }

    @Test func aStormIsReportedOnceWhenItEndsWithTheRootsItCollapsedTo() async throws {
        let h = Harness(stormThreshold: 100)
        let inbox = Collector(h.registry.changes(under: "/p"))
        h.drain()
        h.emit((0..<80).map { "hydrangea/.build/x/\($0).o" }, from: "/p")
        h.emit((0..<60).map { "web/node_modules/pkg/\($0).js" }, from: "/p")
        h.emit((0..<20).map { "src/f\($0).swift" }, from: "/p")
        // The storm is still on (no quiet gap yet): nothing reported.
        h.fire()
        #expect(h.lines.all.isEmpty)
        h.clock.advance(seconds: 3)
        h.fire()
        #expect(
            h.lines.all
                == ["treewatch: storm 160 events in 0.0 s, coalesced to 3 roots"])
        // A later trickle is not a storm and reports nothing more.
        h.emit(["src/g.swift"], from: "/p")
        h.clock.advance(seconds: 3)
        h.fire()
        #expect(h.lines.all.count == 1)
        await inbox.cancel()
    }

    @Test func aTrickleBelowTheThresholdIsNeverAStorm() async throws {
        let h = Harness(stormThreshold: 100)
        let inbox = Collector(h.registry.changes(under: "/p"))
        h.drain()
        for _ in 0..<5 {
            h.emit((0..<30).map { "src/f\($0).swift" }, from: "/p")
            h.clock.advance(seconds: 3)
            h.fire()
        }
        #expect(h.lines.all.isEmpty)
        await inbox.cancel()
    }

    @Test func keepsEveryTreewatchCounterName() {
        let text = HydrangeaTreeWatchRegistry.Diagnostics().description
        for name in [
            "watchers=", "retiring=", "subscribers=", "buffered=", "bursts=", "coalesced=",
            "events=", "batches=", "stats=", "busy=", "maxCall=",
        ] {
            #expect(text.contains(name), "\(name)")
        }
    }

    // MARK: - Self-writes (canary 1037: atlas's replica reset read as an external storm)

    @Test func announcedSelfWritesAreNeitherCountedNorAStorm() async throws {
        let h = Harness(stormThreshold: 100)
        let inbox = Collector(h.registry.changes(under: "/p"))
        h.drain()
        let written = (0..<300).map { "tree/dir\($0 % 10)/f\($0).swift" }
        h.registry.expectSelfWrites(root: "/p", paths: written, for: 60)
        h.emit(written, from: "/p")
        // The directories above a written path are the writer's too.
        h.emit((0..<10).map { "tree/dir\($0)" } + ["tree"], from: "/p")
        h.fire()
        h.clock.advance(seconds: 3)
        h.fire()
        #expect(h.registry.diagnostics.events == 0)
        #expect(h.registry.selfWritesDroppedCount == 311)
        #expect(h.lines.all.isEmpty)
        #expect(h.scheduler.pending == 0)
        try await Task.sleep(for: .milliseconds(30))
        #expect(inbox.all.isEmpty)
        await inbox.cancel()
    }

    @Test func anExternalWriteDuringTheWindowStillCountsAndAStormStillReports() async throws {
        let h = Harness(stormThreshold: 100)
        let inbox = Collector(h.registry.changes(under: "/p"))
        h.drain()
        h.registry.expectSelfWrites(root: "/p", paths: ["tree/mine.swift"], for: 60)
        h.emit(["tree/mine.swift", "tree/theirs.swift"], from: "/p")
        #expect(h.registry.diagnostics.events == 1)
        // A real storm inside the window is still one storm line.
        h.emit((0..<150).map { "other/f\($0).swift" }, from: "/p")
        h.clock.advance(seconds: 3)
        h.fire()
        #expect(h.lines.all == ["treewatch: storm 151 events in 0.0 s, coalesced to 2 roots"])
        h.fire()
        try await inbox.waitForBatches(1)
        #expect(Set(inbox.all.flatMap { $0.map(\.path) }).contains("tree/theirs.swift"))
        #expect(!Set(inbox.all.flatMap { $0.map(\.path) }).contains("tree/mine.swift"))
        await inbox.cancel()
    }

    @Test func aSelfWriteAnnouncementLapsesWhenItsWindowDoes() async throws {
        let h = Harness()
        let inbox = Collector(h.registry.changes(under: "/p"))
        h.drain()
        h.registry.expectSelfWrites(root: "/p", paths: ["a.swift"], for: 5)
        h.emit(["a.swift"], from: "/p")
        #expect(h.registry.diagnostics.events == 0)
        h.clock.advance(seconds: 6)
        h.emit(["a.swift"], from: "/p")
        #expect(h.registry.diagnostics.events == 1)
        await inbox.cancel()
    }
}
