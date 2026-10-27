import Foundation
import Testing

@testable import HydrangeaPluginClaude

/// The token-proxy ownership state machine (A1 of docs/INCIDENT_2026-10-23_CANARY_JETSAM.md) over a
/// scripted listener. Every suspension a race could hide in is held open by a gate, so each test
/// sees one exact interleaving; the fake file table records the socket each listener bound and
/// unlinks only that one, and counts a bind over a live socket as a conflict.
struct TokenProxyLifecycleTests {
    fileprivate typealias Lifecycle = TokenProxyLifecycle<FakeListener, String, String>

    // MARK: - Joining one start

    @Test func simultaneousFirstAcquisitionsJoinOneStart() async throws {
        let files = FakeSocketFiles()
        let gate = Gate()
        let listener = FakeListener(files: files, startGate: gate)
        let factory = ListenerFactory([listener])
        let lifecycle = Lifecycle(canonicalize: { $0 })

        let acquisitions = (0..<3).map { index in
            Task {
                await lifecycle.acquire(
                    container: "box", path: "/run/box.sock", route: "anthropic",
                    session: "s\(index)", makeListener: factory.make, onLease: { _ in })
            }
        }
        await gate.waitForArrivals(1)
        try await eventually { await lifecycle.snapshot(for: "box")?.pendingAcquisitions == 3 }
        #expect(await lifecycle.snapshot(for: "box")?.phase == .starting)
        #expect(listener.startCount == 1)
        await gate.open()

        var generations: Set<UInt64> = []
        for task in acquisitions {
            guard case .leased(let generation) = await task.value else {
                Issue.record("an acquisition joined the start but was not leased")
                continue
            }
            generations.insert(generation)
        }
        #expect(generations.count == 1)
        #expect(listener.startCount == 1)
        #expect(factory.made == 1)
        let snapshot = try #require(await lifecycle.snapshot(for: "box"))
        #expect(snapshot.phase == .listening)
        #expect(snapshot.leases == 3)
        #expect(snapshot.pendingAcquisitions == 0)
        #expect(files.conflicts == 0)
    }

    // MARK: - Release against acquire

    @Test func acquisitionDuringTheLastReleaseWaitsForTheStop() async throws {
        let files = FakeSocketFiles()
        let stopGate = Gate()
        let listener = FakeListener(files: files, stopGate: stopGate)
        let lifecycle = Lifecycle(canonicalize: { $0 })
        let factory = ListenerFactory([listener])

        guard case .leased(let first) = await lifecycle.acquire(
            container: "box", path: "/run/box.sock", route: "anthropic", session: "a",
            makeListener: factory.make, onLease: { _ in })
        else { Issue.record("first lease refused"); return }

        let release = Task {
            await lifecycle.release(container: "box", route: "anthropic", session: "a", onRelease: { _ in })
        }
        await stopGate.waitForArrivals(1)
        #expect(await lifecycle.snapshot(for: "box")?.phase == .stopping)

        let acquisition = Task {
            await lifecycle.acquire(
                container: "box", path: "/run/box.sock", route: "anthropic", session: "b",
                makeListener: factory.make, onLease: { _ in })
        }
        try await eventually { await lifecycle.snapshot(for: "box")?.pendingAcquisitions == 1 }
        // The stop (and its unlink) is still running: nothing may bind the path yet.
        #expect(listener.startCount == 1)
        await stopGate.open()
        await release.value

        guard case .leased(let second) = await acquisition.value else {
            Issue.record("the acquisition after the stop was refused"); return
        }
        #expect(second > first)
        #expect(listener.events == ["start", "stop", "start"])
        #expect(files.conflicts == 0)
        #expect(files.identity(at: "/run/box.sock") == listener.boundIdentity)
        #expect(await lifecycle.snapshot(for: "box")?.leases == 1)
    }

    // MARK: - Teardown and stop-all during a bind

    @Test func teardownDuringBindInvalidatesTheAcquisitionAndStopsTheLateListener() async throws {
        let files = FakeSocketFiles()
        let gate = Gate()
        let listener = FakeListener(files: files, startGate: gate)
        let lifecycle = Lifecycle(canonicalize: { $0 })
        let factory = ListenerFactory([listener])

        let acquisition = Task {
            await lifecycle.acquire(
                container: "box", path: "/run/box.sock", route: "anthropic", session: "a",
                makeListener: factory.make, onLease: { _ in Issue.record("a torn-down lease was counted") })
        }
        await gate.waitForArrivals(1)
        let teardown = Task { await lifecycle.teardown(container: "box") }
        try await eventually { await lifecycle.isDraining(path: "/run/box.sock") }
        #expect(await lifecycle.snapshot(for: "box") == nil)

        await gate.open()
        await teardown.value
        #expect(await acquisition.value == .invalidated)
        // The bind completed after the teardown; the drain stopped it and nothing re-created the slot.
        #expect(await lifecycle.snapshot(for: "box") == nil)
        #expect(await lifecycle.listener(for: "box") == nil)
        #expect(listener.events == ["start", "stop"])
        #expect(files.identity(at: "/run/box.sock") == nil)
        #expect(!(await lifecycle.isDraining(path: "/run/box.sock")))
    }

    @Test func stopAllDuringBindInvalidatesEveryPendingAcquisition() async throws {
        let files = FakeSocketFiles()
        let gate = Gate()
        let first = FakeListener(files: files, startGate: gate)
        let second = FakeListener(files: files, startGate: gate)
        let lifecycle = Lifecycle(canonicalize: { $0 })
        let firstFactory = ListenerFactory([first])
        let secondFactory = ListenerFactory([second])

        let a = Task {
            await lifecycle.acquire(
                container: "a", path: "/run/a.sock", route: "anthropic", session: nil,
                makeListener: firstFactory.make, onLease: { _ in })
        }
        let b = Task {
            await lifecycle.acquire(
                container: "b", path: "/run/b.sock", route: "anthropic", session: nil,
                makeListener: secondFactory.make, onLease: { _ in })
        }
        await gate.waitForArrivals(2)
        let stopAll = Task { await lifecycle.stopAll() }
        try await eventually {
            let a = await lifecycle.isDraining(path: "/run/a.sock")
            let b = await lifecycle.isDraining(path: "/run/b.sock")
            return a && b
        }
        await gate.open()
        await stopAll.value

        #expect(await a.value == .invalidated)
        #expect(await b.value == .invalidated)
        #expect(await lifecycle.snapshot(for: "a") == nil)
        #expect(await lifecycle.snapshot(for: "b") == nil)
        #expect(first.events == ["start", "stop"])
        #expect(second.events == ["start", "stop"])
        #expect(files.identity(at: "/run/a.sock") == nil)
        #expect(files.identity(at: "/run/b.sock") == nil)

        // A new acquisition after stop-all is not invalidated by it.
        let fresh = FakeListener(files: files)
        #expect(await lifecycle.acquire(
            container: "a", path: "/run/a.sock", route: "anthropic", session: nil,
            makeListener: ListenerFactory([fresh]).make, onLease: { _ in }
        ).isLeased)
    }

    // MARK: - Failure and retry

    @Test func failedStartIsSharedByItsJoinersThenRetriedWithANewGeneration() async throws {
        let files = FakeSocketFiles()
        let gate = Gate()
        let failing = FakeListener(files: files, startGate: gate, script: [.fail])
        let healthy = FakeListener(files: files)
        let factory = ListenerFactory([failing, healthy])
        let lifecycle = Lifecycle(canonicalize: { $0 })

        let joiners = (0..<2).map { index in
            Task {
                await lifecycle.acquire(
                    container: "box", path: "/run/box.sock", route: "anthropic",
                    session: "s\(index)", makeListener: factory.make, onLease: { _ in })
            }
        }
        await gate.waitForArrivals(1)
        try await eventually { await lifecycle.snapshot(for: "box")?.pendingAcquisitions == 2 }
        await gate.open()
        for joiner in joiners {
            guard case .failed = await joiner.value else {
                Issue.record("a joiner of a failed start was not told it failed"); continue
            }
        }
        #expect(failing.startCount == 1)
        // No lease survived the failure, so the slot is gone rather than left failed.
        try await eventually { await lifecycle.snapshot(for: "box") == nil }

        guard case .leased(let generation) = await lifecycle.acquire(
            container: "box", path: "/run/box.sock", route: "anthropic", session: "s0",
            makeListener: factory.make, onLease: { _ in })
        else { Issue.record("the retry was refused"); return }
        #expect(generation > 1)
        #expect(healthy.startCount == 1)
        #expect(await lifecycle.snapshot(for: "box")?.leases == 1)
    }

    // MARK: - Replacement and shared paths

    @Test func replacementWaitsForThePreviousOwnersCleanup() async throws {
        let files = FakeSocketFiles()
        let stopGate = Gate()
        let old = FakeListener(files: files, stopGate: stopGate)
        let replacement = FakeListener(files: files)
        let lifecycle = Lifecycle(canonicalize: { $0 })

        #expect(await lifecycle.acquire(
            container: "old", path: "/run/shared.sock", route: "anthropic", session: nil,
            makeListener: ListenerFactory([old]).make, onLease: { _ in }
        ).isLeased)
        let oldSocket = old.boundIdentity

        let teardown = Task { await lifecycle.teardown(container: "old") }
        await stopGate.waitForArrivals(1)
        let acquisition = Task {
            await lifecycle.acquire(
                container: "new", path: "/run/shared.sock", route: "anthropic", session: nil,
                makeListener: ListenerFactory([replacement]).make, onLease: { _ in })
        }
        // Give the acquisition every chance to bind early; it must still be waiting on the drain.
        for _ in 0..<50 { await Task.yield() }
        #expect(replacement.startCount == 0)
        #expect(files.identity(at: "/run/shared.sock") == oldSocket)

        await stopGate.open()
        await teardown.value
        #expect(await acquisition.value.isLeased)
        #expect(files.conflicts == 0)
        // The old owner's cleanup ran first and so cannot have unlinked the replacement's socket.
        #expect(files.identity(at: "/run/shared.sock") == replacement.boundIdentity)
        #expect(replacement.boundIdentity != oldSocket)
    }

    @Test func twoContainersCannotShareOnePathAndAContainerCannotAliasTwo() async throws {
        let files = FakeSocketFiles()
        let events = EventLog()
        let lifecycle = Lifecycle(canonicalize: TokenProxyLifecycleDefaults.canonicalSocketPath) {
            events.append($0)
        }
        let owner = FakeListener(files: files)
        #expect(await lifecycle.acquire(
            container: "a", path: "/run/x/shared.sock", route: "anthropic", session: nil,
            makeListener: ListenerFactory([owner]).make, onLease: { _ in }
        ).isLeased)

        // Another spelling of the same physical path is the same slot.
        #expect(await lifecycle.acquire(
            container: "a", path: "/run/x/../x/shared.sock", route: "anthropic", session: nil,
            makeListener: ListenerFactory([]).make, onLease: { _ in }
        ).isLeased)
        #expect(await lifecycle.snapshot(for: "a")?.leases == 2)

        guard case .aliasConflict = await lifecycle.acquire(
            container: "b", path: "/run/x/shared.sock", route: "anthropic", session: nil,
            makeListener: ListenerFactory([]).make, onLease: { _ in })
        else { Issue.record("a second container took a path another owns"); return }
        guard case .aliasConflict = await lifecycle.acquire(
            container: "a", path: "/run/x/other.sock", route: "anthropic", session: nil,
            makeListener: ListenerFactory([]).make, onLease: { _ in })
        else { Issue.record("a container bound a second path"); return }
        #expect(owner.startCount == 1)
        #expect(events.count { if case .aliasRejected = $0 { true } else { false } } == 2)
    }

    @Test func canonicalPathResolvesASymlinkedDirectory() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("tpl-\(UUID().uuidString.prefix(8))")
        let real = base.appendingPathComponent("real")
        let link = base.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let viaLink = TokenProxyLifecycleDefaults.canonicalSocketPath(link.path + "/p.sock")
        let direct = TokenProxyLifecycleDefaults.canonicalSocketPath(real.path + "/p.sock")
        #expect(viaLink == direct)
    }

    // MARK: - Leases are not liveness

    @Test func deadChannelWithLiveLeasesIsReportedAndRepaired() async throws {
        let files = FakeSocketFiles()
        let listener = FakeListener(files: files)
        let lifecycle = Lifecycle(canonicalize: { $0 })
        let factory = ListenerFactory([listener])
        var leased: [String] = []
        for session in ["a", "b"] {
            if await lifecycle.acquire(
                container: "box", path: "/run/box.sock", route: "anthropic", session: session,
                makeListener: factory.make, onLease: { _ in }
            ).isLeased { leased.append(session) }
        }
        #expect(leased == ["a", "b"])
        #expect(await lifecycle.isActive(container: "box", route: "anthropic"))

        listener.killChannel()
        // Holding a lease is not liveness.
        #expect(!(await lifecycle.isActive(container: "box", route: "anthropic")))
        var snapshot = try #require(await lifecycle.snapshot(for: "box"))
        #expect(snapshot.leases == 2)
        #expect(snapshot.unacknowledgedLeases == 1)

        // The holder that was told "no" acquires again: the listener is repaired in place and its
        // lease is reused.
        #expect(await lifecycle.acquire(
            container: "box", path: "/run/box.sock", route: "anthropic", session: "a",
            makeListener: factory.make, onLease: { _ in Issue.record("a retry added a lease") }
        ).isLeased)
        snapshot = try #require(await lifecycle.snapshot(for: "box"))
        #expect(snapshot.leases == 2)
        #expect(snapshot.unacknowledgedLeases == 0)
        #expect(snapshot.phase == .listening)
        #expect(listener.events == ["start", "stop", "start"])
        #expect(await lifecycle.isActive(container: "box", route: "anthropic"))
        #expect(factory.made == 1)
    }

    @Test func repairAfterTheSocketWasReplacedKeepsLeasesAndNeverInflatesThem() async throws {
        let files = FakeSocketFiles()
        let listener = FakeListener(files: files, script: [.succeed, .fail, .succeed])
        let lifecycle = Lifecycle(canonicalize: { $0 })
        let factory = ListenerFactory([listener])
        for session in ["a", "b"] {
            _ = await lifecycle.acquire(
                container: "box", path: "/run/box.sock", route: "anthropic", session: session,
                makeListener: factory.make, onLease: { _ in })
        }
        // Something else now sits at the path: the channel is open but no longer reachable there.
        files.replace("/run/box.sock")
        let replaced = files.identity(at: "/run/box.sock")
        #expect(!(await lifecycle.isActive(container: "box", route: "anthropic")))
        #expect(!(await lifecycle.isActive(container: "box", route: "anthropic")))
        #expect(await lifecycle.snapshot(for: "box")?.unacknowledgedLeases == 2)

        // The first repair fails: the leases are kept and the holder stays owed.
        guard case .failed = await lifecycle.acquire(
            container: "box", path: "/run/box.sock", route: "anthropic", session: "a",
            makeListener: factory.make, onLease: { _ in })
        else { Issue.record("the failed repair reported a lease"); return }
        var snapshot = try #require(await lifecycle.snapshot(for: "box"))
        #expect(snapshot.phase == .failed)
        #expect(snapshot.leases == 2)
        #expect(snapshot.unacknowledgedLeases == 2)
        // The stop that preceded the repair proved the path was no longer its socket and left the
        // replacement alone.
        #expect(files.identity(at: "/run/box.sock") == replaced)

        for session in ["a", "b"] {
            #expect(await lifecycle.acquire(
                container: "box", path: "/run/box.sock", route: "anthropic", session: session,
                makeListener: factory.make, onLease: { _ in Issue.record("a retry added a lease") }
            ).isLeased)
        }
        snapshot = try #require(await lifecycle.snapshot(for: "box"))
        #expect(snapshot.leases == 2)
        #expect(snapshot.unacknowledgedLeases == 0)
        #expect(files.identity(at: "/run/box.sock") == listener.boundIdentity)

        for session in ["a", "b"] {
            await lifecycle.release(
                container: "box", route: "anthropic", session: session, onRelease: { _ in })
        }
        #expect(await lifecycle.snapshot(for: "box") == nil)
        #expect(files.identity(at: "/run/box.sock") == nil)
    }

    @Test func aNewSessionsLeaseIsNotMistakenForARetry() async throws {
        let files = FakeSocketFiles()
        let listener = FakeListener(files: files)
        let lifecycle = Lifecycle(canonicalize: { $0 })
        let factory = ListenerFactory([listener])
        _ = await lifecycle.acquire(
            container: "box", path: "/run/box.sock", route: "anthropic", session: "a",
            makeListener: factory.make, onLease: { _ in })
        listener.killChannel()
        #expect(!(await lifecycle.isActive(container: "box", route: "anthropic")))
        // A different session leasing while "a" is owed is a new lease, not "a"'s retry.
        #expect(await lifecycle.acquire(
            container: "box", path: "/run/box.sock", route: "anthropic", session: "c",
            makeListener: factory.make, onLease: { _ in }
        ).isLeased)
        let snapshot = try #require(await lifecycle.snapshot(for: "box"))
        #expect(snapshot.leases == 2)
        #expect(snapshot.unacknowledgedLeases == 1)
    }

    @Test func releasesAndRoutesFollowTheRecordedLeases() async throws {
        let files = FakeSocketFiles()
        let events = EventLog()
        let lifecycle = Lifecycle(canonicalize: { $0 }) { events.append($0) }
        let listener = FakeListener(files: files)
        let factory = ListenerFactory([listener])
        for route in ["openai", "xai"] {
            _ = await lifecycle.acquire(
                container: "box", path: "/run/box.sock", route: route, session: nil,
                makeListener: factory.make, onLease: { _ in })
        }
        #expect(await lifecycle.leasedRoutes(for: "box") == ["openai", "xai"])
        await lifecycle.release(container: "box", route: "missing", session: nil, onRelease: { _ in })
        await lifecycle.release(container: "box", route: "openai", session: nil, onRelease: { _ in })
        #expect(await lifecycle.leasedRoutes(for: "box") == ["xai"])
        await lifecycle.release(container: "box", route: "xai", session: nil, onRelease: { _ in })
        #expect(await lifecycle.leasedRoutes(for: "box").isEmpty)
        #expect(listener.events == ["start", "stop"])
        #expect(events.count { if case .releaseUnmatched = $0 { true } else { false } } == 1)
        #expect(events.count { if case .listenerClose(_, _, _, .lastLease, _, _, _) = $0 { true } else { false } } == 1)
    }
}

// MARK: - Doubles

/// A one-shot barrier: callers of `pass()` are counted and held until `open()`.
private actor Gate {
    private var isOpen = false
    private var arrivals = 0
    private var held: [CheckedContinuation<Void, Never>] = []
    private var watchers: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func pass() async {
        arrivals += 1
        let ready = watchers.filter { $0.count <= arrivals }
        watchers.removeAll { $0.count <= arrivals }
        for watcher in ready { watcher.continuation.resume() }
        guard !isOpen else { return }
        await withCheckedContinuation { held.append($0) }
    }

    func open() {
        isOpen = true
        let waiting = held
        held.removeAll()
        for continuation in waiting { continuation.resume() }
    }

    func waitForArrivals(_ count: Int) async {
        guard arrivals < count else { return }
        await withCheckedContinuation { watchers.append((count, $0)) }
    }
}

/// The socket files at each path, by identity. Binding over a file still owned by a live listener
/// is a conflict; unlinking requires the caller's identity to match.
private final class FakeSocketFiles: @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: TokenProxySocketIdentity] = [:]
    private var live: Set<TokenProxySocketIdentity> = []
    private var nextInode: UInt64 = 100
    private var conflictCount = 0

    var conflicts: Int { lock.withLock { conflictCount } }

    func identity(at path: String) -> TokenProxySocketIdentity? { lock.withLock { files[path] } }

    func bind(_ path: String) -> TokenProxySocketIdentity {
        lock.withLock {
            if let existing = files[path], live.contains(existing) { conflictCount += 1 }
            nextInode += 1
            let identity = TokenProxySocketIdentity(device: 1, inode: nextInode)
            files[path] = identity
            live.insert(identity)
            return identity
        }
    }

    func close(_ identity: TokenProxySocketIdentity) {
        _ = lock.withLock { live.remove(identity) }
    }

    /// Unlink `path` only if it still holds `identity`.
    func unlink(_ path: String, ifIdentity identity: TokenProxySocketIdentity) {
        lock.withLock { if files[path] == identity { files.removeValue(forKey: path) } }
    }

    /// Someone else unlinked the path and bound their own socket there.
    func replace(_ path: String) {
        lock.withLock {
            nextInode += 1
            files[path] = TokenProxySocketIdentity(device: 1, inode: nextInode)
        }
    }
}

private final class FakeListener: TokenProxyLifecycleListener, @unchecked Sendable {
    enum Step { case succeed, fail }
    struct StartFailed: Error {}

    private let files: FakeSocketFiles
    private let startGate: Gate?
    private let stopGate: Gate?
    private let lock = NSLock()
    private var script: [Step]
    private var log: [String] = []
    private var bound: (path: String, identity: TokenProxySocketIdentity)?
    private var active = false

    init(files: FakeSocketFiles, startGate: Gate? = nil, stopGate: Gate? = nil, script: [Step] = []) {
        self.files = files
        self.startGate = startGate
        self.stopGate = stopGate
        self.script = script
    }

    var events: [String] { lock.withLock { log } }
    var startCount: Int { events.filter { $0 == "start" }.count }
    var boundIdentity: TokenProxySocketIdentity? { lock.withLock { bound?.identity } }

    func startListening(at path: String) async throws -> TokenProxySocketIdentity {
        record("start")
        if let startGate { await startGate.pass() }
        guard nextStep() == .succeed else { throw StartFailed() }
        let identity = files.bind(path)
        lock.withLock {
            bound = (path, identity)
            active = true
        }
        return identity
    }

    func stopListening() async {
        record("stop")
        if let stopGate { await stopGate.pass() }
        let previous = lock.withLock { () -> (path: String, identity: TokenProxySocketIdentity)? in
            defer {
                bound = nil
                active = false
            }
            return bound
        }
        if let previous {
            files.close(previous.identity)
            files.unlink(previous.path, ifIdentity: previous.identity)
        }
    }

    func probeListener() async -> TokenProxyListenerProbe { probe() }

    func killChannel() { lock.withLock { active = false } }

    private func probe() -> TokenProxyListenerProbe {
        let state = lock.withLock { (active, bound) }
        return TokenProxyListenerProbe(
            channelActive: state.0, boundIdentity: state.1?.identity,
            pathIdentity: state.1.flatMap { files.identity(at: $0.path) })
    }

    private func record(_ event: String) { lock.withLock { log.append(event) } }

    private func nextStep() -> Step {
        lock.withLock { script.isEmpty ? .succeed : script.removeFirst() }
    }
}

/// Hands out prepared listeners in order and counts how many the lifecycle asked for.
private final class ListenerFactory: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [FakeListener]
    private var count = 0

    init(_ listeners: [FakeListener]) { queue = listeners }

    var made: Int { lock.withLock { count } }

    var make: @Sendable () -> FakeListener {
        { [self] in
            lock.withLock {
                count += 1
                return queue.isEmpty ? FakeListener(files: FakeSocketFiles()) : queue.removeFirst()
            }
        }
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [TokenProxyLifecycleEvent<String>] = []

    func append(_ event: TokenProxyLifecycleEvent<String>) { lock.withLock { events.append(event) } }

    func count(where match: (TokenProxyLifecycleEvent<String>) -> Bool) -> Int {
        lock.withLock { events.filter(match).count }
    }
}

/// Polls `condition` (each poll yields) until it holds, failing after a generous bound.
private func eventually(
    _ condition: @Sendable () async -> Bool, sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    for _ in 0..<2000 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(1))
    }
    Issue.record("condition never held", sourceLocation: sourceLocation)
}
