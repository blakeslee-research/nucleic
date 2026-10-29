import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Listener supervision (atlas 2026-10-28): a listener that dies underneath the host (NWListener
/// `.failed` after ENOSPC, a NIO server channel that closes) used to end the accept loop silently
/// and leave the machine refusing every peer until relaunch. The host now logs why, rebinds after
/// a bounded backoff, accepts on the fresh stream and tells the owner to republish addresses.
@Suite("SyncHost listener supervision", .serialized)
struct SyncHostListenerSupervisionTests {
    // MARK: - Policy and bookkeeping (portable, scripted leaf)

    @Test("Backoff doubles from 1 s and caps at 30 s")
    func backoffDoublesAndCaps() {
        let policy = SyncListenerSupervisionPolicy()
        let waits = (1...8).map { policy.backoff(attempt: $0) }
        #expect(waits == [1, 2, 4, 8, 16, 30, 30, 30].map { Duration.seconds($0) })
        #expect(policy.backoff(attempt: 500) == .seconds(30))
    }

    @Test("A dead leaf is rebound after the backoff; failed rebinds double it, then hold the cap and log once a minute")
    func failedRebindsBackOffAndLogOncePerMinute() async throws {
        let clock = ManualSupervisionClock()
        let log = SupervisionLogRecorder()
        let leaf = ScriptedLeaf()
        let restarts = RestartRecorder()
        let host = await makeHost(clock: clock, log: log)
        await host.setListenerRestartHandler { await restarts.record($0) }
        try await host.start(listener: leaf)

        leaf.failNextStarts(14)
        leaf.terminate(.failed(domain: "posix", code: 28, errno: 28))

        let restart = try #require(await restarts.waitForCount(1).first)
        #expect(restart.attempt == 15)
        #expect(restart.reason == .failed(domain: "posix", code: 28, errno: 28))
        #expect(restart.port == 43_999)
        // 1, 2, 4, 8, 16, then the cap for every later attempt.
        let expected: [Duration] = [1, 2, 4, 8, 16].map { .seconds($0) }
            + Array(repeating: .seconds(30), count: 10)
        #expect(clock.sleeps == expected)
        #expect(leaf.startCount == 16)

        let lines = log.lines
        #expect(lines.filter { $0.contains("listener rebind failed") }.count == 9)
        // Failures 10, 12 and 14 fall a minute apart at the 30 s cap; 11 and 13 stay quiet.
        #expect(lines.filter { $0.contains("listener still down") }.count == 3)
        #expect(lines.contains {
            $0 == "notice: listener restarted port=43999 after=failed(domain=posix code=28 errno=28) attempt=15"
        })
        let diagnostics = await host.listenerSupervisionDiagnostics()
        #expect(diagnostics.restarts == 1)
        #expect(diagnostics.recovering == 0)
        #expect(diagnostics.consecutiveFailures == 0)
        await host.stop()
    }

    @Test("The termination reason and port are logged at error")
    func terminationReasonIsLogged() async throws {
        let clock = ManualSupervisionClock()
        let log = SupervisionLogRecorder()
        let leaf = ScriptedLeaf()
        let host = await makeHost(clock: clock, log: log)
        try await host.start(listener: leaf)

        leaf.terminate(.failed(domain: "posix", code: 28, errno: 28))
        let lines = await poll { log.lines.filter { $0.hasPrefix("error: listener terminated") } }
        #expect(lines == [
            "error: listener terminated port=43999 "
                + "reason=failed(domain=posix code=28 errno=28); rebinding",
        ])
        #expect(leaf.stopCount >= 1)  // the dead listener is torn down before the rebind
        await host.stop()
    }

    @Test("The streak resets once a rebound listener stays up 60 s")
    func streakResetsAfterStableUptime() async throws {
        let clock = ManualSupervisionClock()
        let leaf = ScriptedLeaf()
        let restarts = RestartRecorder()
        let host = await makeHost(clock: clock, log: SupervisionLogRecorder())
        await host.setListenerRestartHandler { await restarts.record($0) }
        try await host.start(listener: leaf)

        leaf.terminate(.cancelled)
        _ = await restarts.waitForCount(1)
        leaf.terminate(.cancelled)  // straight away: the streak continues
        _ = await restarts.waitForCount(2)
        clock.advance(.seconds(61))
        leaf.terminate(.cancelled)  // after a stable minute: back to the first step
        let all = await restarts.waitForCount(3)

        #expect(all.map(\.attempt) == [1, 2, 1])
        #expect(clock.sleeps == [.seconds(1), .seconds(2), .seconds(1)])
        #expect(await host.listenerSupervisionDiagnostics().restarts == 3)
        #expect(await host.listenerSupervisionDiagnostics().lastTermination == .cancelled)
        await host.stop()
    }

    @Test("stop() during the backoff cancels the rebind")
    func stopDuringBackoffCancelsIt() async throws {
        let sleeper = BlockingSleeper()
        let leaf = ScriptedLeaf()
        let host = SyncHost(identity: DeviceIdentity(), bridge: FakeSyncBridge(sessions: []))
        await host.setListenerSupervisionPolicy(SyncListenerSupervisionPolicy(
            sleep: { try await sleeper.sleep($0) }, log: { _, _ in }))
        try await host.start(listener: leaf)

        leaf.terminate(.cancelled)
        #expect(await poll { sleeper.started ? [true] : [] } == [true])
        #expect(await host.listenerSupervisionDiagnostics().recovering == 1)
        await host.stop()

        #expect(await poll { sleeper.cancelled ? [true] : [] } == [true])
        #expect(leaf.startCount == 1)
        let diagnostics = await host.listenerSupervisionDiagnostics()
        #expect(diagnostics.recovering == 0)
        #expect(diagnostics.restarts == 0)
        // A late report from the stopped lifecycle is ignored, not a fresh outage.
        leaf.terminateEvenIfStopped(.cancelled)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await host.listenerSupervisionDiagnostics().recovering == 0)
    }

    @Test("start() while a leaf waits out its backoff rebinds now instead of refusing")
    func startDuringBackoffRebindsNow() async throws {
        let sleeper = BlockingSleeper()
        let leaf = ScriptedLeaf()
        let restarts = RestartRecorder()
        let host = SyncHost(identity: DeviceIdentity(), bridge: FakeSyncBridge(sessions: []))
        await host.setListenerSupervisionPolicy(SyncListenerSupervisionPolicy(
            sleep: { try await sleeper.sleep($0) }, log: { _, _ in }))
        await host.setListenerRestartHandler { await restarts.record($0) }
        try await host.start(listener: leaf)

        leaf.terminate(.cancelled)
        #expect(await poll { sleeper.started ? [true] : [] } == [true])
        try await host.start(listener: leaf)

        let restart = try #require(await restarts.waitForCount(1).first)
        #expect(restart.attempt == 1)
        #expect(leaf.startCount == 2)
        await host.stop()
    }

    @Test("start() replaces a listener whose accept stream died with nothing to rebind")
    func startReplacesDeadUnsupervisedListener() async throws {
        let log = SupervisionLogRecorder()
        let host = await makeHost(clock: ManualSupervisionClock(), log: log)
        let dead = ManualListener()
        try await host.start(listener: dead)
        dead.stop()  // its accept stream ends underneath the host
        #expect(await poll {
            await host.listenerSupervisionDiagnostics().acceptStreamDead ? [true] : []
        } == [true])
        #expect(log.lines.contains { $0.hasPrefix("error: listener accept stream ended") })

        let replacement = ManualListener()
        try await host.start(listener: replacement)
        #expect(replacement.startCount == 1)
        #expect(await host.listenerSupervisionDiagnostics().acceptStreamDead == false)
        await host.stop()
    }

    @Test("A composite keeps accepting on its healthy child while its supervised leaf is rebound")
    func compositeForwardsSupervisedLeaves() async throws {
        let clock = ManualSupervisionClock()
        let leaf = ScriptedLeaf()
        let other = ManualListener()
        let restarts = RestartRecorder()
        let composite = CompositeSyncListener([other, leaf])
        #expect(composite.supervisedLeaves.count == 1)
        let host = await makeHost(clock: clock, log: SupervisionLogRecorder())
        await host.setListenerRestartHandler { await restarts.record($0) }
        try await host.start(listener: composite)

        leaf.terminate(.failed(domain: "posix", code: 24, errno: 24))
        _ = await restarts.waitForCount(1)
        #expect(leaf.startCount == 2)
        #expect(other.startCount == 1)  // the healthy child is never restarted
        #expect(await host.listenerSupervisionDiagnostics().acceptStreamDead == false)
        await host.stop()
        #expect(leaf.stopCount >= 2)  // the host's stop reaches the rebound leaf too
    }

    // MARK: - The real NIO listener (Linux)

    #if !canImport(Network) && canImport(NIOCore) && canImport(NIOPosix) && (canImport(Glibc) || canImport(Musl))
    @Test("A server channel closed underneath the host is rebound on the same port and a client connects again")
    func closedServerChannelIsRebound() async throws {
        let log = SupervisionLogRecorder()
        let restarts = RestartRecorder()
        let listener = NIOLANListener(preferredPorts: [0], bindHost: "127.0.0.1")
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: FakeSyncBridge(sessions: []),
            store: InMemoryPairedDeviceStore())
        await host.setListenerSupervisionPolicy(SyncListenerSupervisionPolicy(
            initialBackoff: .milliseconds(20), log: log.record))
        await host.setListenerRestartHandler { await restarts.record($0) }
        try await host.start(listener: listener)
        let port = try #require(listener.assignedPort)

        let first = try await pairOverTCP(host: host, port: port, deviceID: "mac-first")
        await first.disconnect()

        listener.closeServerChannelUnderneath()
        let restart = try #require(await restarts.waitForCount(1).first)
        #expect(restart.reason == .serverChannelClosed)
        #expect(restart.port == port)  // the port peers know is taken back first
        #expect(listener.assignedPort == port)
        #expect(log.lines.contains {
            $0 == "error: listener terminated port=\(port) reason=serverChannelClosed; rebinding"
        })
        #expect(log.lines.contains {
            $0 == "notice: listener restarted port=\(port) after=serverChannelClosed attempt=1"
        })

        let second = try await pairOverTCP(host: host, port: port, deviceID: "mac-second")
        #expect(await host.connectedDeviceIDs().contains("mac-second"))
        #expect(await host.listenerSupervisionDiagnostics().restarts == 1)
        await second.disconnect()
        await host.stop()
        // Stopped: the port is released and nothing rebinds it.
        await #expect(throws: (any Error).self) {
            _ = try await NIOLANChannel.dial(host: "127.0.0.1", port: port, timeout: .seconds(1))
        }
    }

    @Test("stop() closing the server channel is not reported as a termination")
    func stopIsNotATermination() async throws {
        let listener = NIOLANListener(preferredPorts: [0], bindHost: "127.0.0.1")
        let reported = LockedBox<[SyncListenerTermination]>([])
        listener.setTerminationHandler { reason in reported.mutate { $0.append(reason) } }
        let stream = try listener.start()
        listener.stop()
        for await _ in stream {}
        try await Task.sleep(for: .milliseconds(50))
        #expect(reported.value.isEmpty)
    }

    private func pairOverTCP(
        host: SyncHost, port: UInt16, deviceID: String
    ) async throws -> SyncClient {
        let channel = try await NIOLANChannel.dial(host: "127.0.0.1", port: port)
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: channel, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: deviceID, deviceLabel: deviceID)
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        let ready = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                _ = await recorder.waitFor { if case .ready = $0 { true } else { false } }
                return true
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(10))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        #expect(ready, "pairing over the rebound listener did not complete")
        return client
    }
    #endif

    // MARK: - Fixtures

    private func makeHost(
        clock: ManualSupervisionClock, log: SupervisionLogRecorder
    ) async -> SyncHost {
        let host = SyncHost(identity: DeviceIdentity(), bridge: FakeSyncBridge(sessions: []))
        await host.setListenerSupervisionPolicy(SyncListenerSupervisionPolicy(
            sleep: { try await clock.sleep($0) }, now: { clock.now }, log: log.record))
        return host
    }
}

/// A supervised leaf the test kills on demand and whose rebinds it can make fail.
private final class ScriptedLeaf: SupervisedSyncListener, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<any FrameChannel>.Continuation?
    private var handler: (@Sendable (SyncListenerTermination) -> Void)?
    private var running = false
    private var starts = 0
    private var stops = 0
    private var failuresQueued = 0

    var startCount: Int { lock.withLock { starts } }
    var stopCount: Int { lock.withLock { stops } }
    var assignedPort: UInt16? { lock.withLock { running ? 43_999 : nil } }
    var lastBoundPort: UInt16? { 43_999 }
    var supervisedLeaves: [SupervisedListenerRoute] {
        [SupervisedListenerRoute(leaf: self) { try self.start() }]
    }

    func start() throws -> AsyncStream<any FrameChannel> {
        try lock.withLock {
            starts += 1
            if failuresQueued > 0 {
                failuresQueued -= 1
                throw SyncTransportError.listenerFailed("scripted")
            }
            running = true
        }
        let (stream, continuation) = AsyncStream<any FrameChannel>.makeStream()
        lock.withLock { self.continuation = continuation }
        return stream
    }

    func stop() {
        let open = lock.withLock { () -> AsyncStream<any FrameChannel>.Continuation? in
            stops += 1
            running = false
            defer { continuation = nil }
            return continuation
        }
        open?.finish()
    }

    func setTerminationHandler(_ handler: (@Sendable (SyncListenerTermination) -> Void)?) {
        lock.withLock { self.handler = handler }
    }

    func failNextStarts(_ count: Int) { lock.withLock { failuresQueued = count } }

    /// Die the way a real leaf does: finish the stream, then report why (only while running).
    func terminate(_ reason: SyncListenerTermination) {
        let (open, handler) = lock.withLock {
            () -> (AsyncStream<any FrameChannel>.Continuation?, (@Sendable (SyncListenerTermination) -> Void)?) in
            guard running else { return (nil, nil) }
            running = false
            defer { continuation = nil }
            return (continuation, self.handler)
        }
        open?.finish()
        handler?(reason)
    }

    /// A misbehaving late report, to prove the host drops it.
    func terminateEvenIfStopped(_ reason: SyncListenerTermination) {
        lock.withLock { handler }?(reason)
    }
}

/// A clock whose sleeps return at once and move time forward by the slept amount.
private final class ManualSupervisionClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = ContinuousClock.now
    private var slept: [Duration] = []

    var now: ContinuousClock.Instant { lock.withLock { current } }
    var sleeps: [Duration] { lock.withLock { slept } }

    func advance(_ duration: Duration) { lock.withLock { current = current.advanced(by: duration) } }

    func sleep(_ duration: Duration) async throws {
        try Task.checkCancellation()
        lock.withLock {
            slept.append(duration)
            current = current.advanced(by: duration)
        }
        await Task.yield()
    }
}

/// A sleep that only ends when cancelled.
private final class BlockingSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private var didStart = false
    private var didCancel = false
    var started: Bool { lock.withLock { didStart } }
    var cancelled: Bool { lock.withLock { didCancel } }

    func sleep(_ duration: Duration) async throws {
        lock.withLock { didStart = true }
        do {
            try await Task.sleep(for: .seconds(3_600))
        } catch {
            lock.withLock { didCancel = true }
            throw error
        }
    }
}

private final class SupervisionLogRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var lines: [String] { lock.withLock { recorded } }

    var record: @Sendable (SyncListenerSupervisionLogLevel, String) -> Void {
        { [self] level, message in
            let prefix = switch level {
            case .notice: "notice"
            case .error: "error"
            }
            lock.withLock { recorded.append("\(prefix): \(message)") }
        }
    }
}

private actor RestartRecorder {
    private var restarts: [SyncListenerRestart] = []

    func record(_ restart: SyncListenerRestart) { restarts.append(restart) }

    func waitForCount(_ count: Int, timeout: Duration = .seconds(5)) async -> [SyncListenerRestart] {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while restarts.count < count, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return restarts
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func mutate(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}
