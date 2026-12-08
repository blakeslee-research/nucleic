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

    // MARK: - Release against acquire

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

    // MARK: - Failure and retry

    // MARK: - Replacement and shared paths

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
