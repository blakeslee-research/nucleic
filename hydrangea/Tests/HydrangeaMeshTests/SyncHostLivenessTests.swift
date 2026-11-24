import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// The host-side inbound liveness watchdog: a peer that goes silent (a suspended phone, a half-open
/// tunnel that never delivers EOF) is reaped so the host stops reporting it as connected — which is
/// what lets its approval wakes and the LAN-drop reconnect nudge fire instead of being suppressed by
/// a zombie handler. An actively-sending peer is never falsely dropped.
@Suite struct SyncHostLivenessTests {
    /// The host's liveness deadline in every test below. The watchdog runs from the accept, through
    /// the whole handshake, until the pairing pause starts (or, for a connection that never pauses,
    /// until it is reaped), so the deadline has to leave a slow machine room to finish the handshake:
    /// 200 ms did not (a loaded two-core container stalled for 0.89 s and the host reaped the
    /// connection before the `Welcome`: "closed before welcome"). A frame resets the clock and a
    /// tick fires every `deadline`, so a reap lands between 1× and 2× the deadline after the last
    /// frame (about 1.5 s to 3 s here): the reap assertions wait for it as a condition, bounded by
    /// `reapBound`, not as a fixed short time.
    private static let deadline: Duration = .milliseconds(1_500)

    /// How long a test waits for a client event (a `Welcome`, a sealed error): the handshake takes
    /// milliseconds when it works, and a pairing answer is held for up to `deadline * 3`; this is the
    /// "something is wrong, say so" bound, far above both.
    private static let eventBound: Duration = .seconds(30)

    /// How long a test waits for a reap (or for a registration) to show in the host's roster.
    private static let reapBound: Duration = .seconds(30)

    /// A wait that ran out; thrown, so the test fails with what it was waiting for.
    private struct WaitTimedOut: Error, CustomStringConvertible {
        let what: String
        let bound: Duration
        var description: String { "timed out after \(bound) waiting for \(what)" }
    }

    /// Carries the one result of an unbounded `EventRecorder.waitFor` out of the task running it.
    private final class WaitResult<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value?
        func set(_ newValue: Value) { lock.lock(); value = newValue; lock.unlock() }
        func get() -> Value? { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// `EventRecorder.waitFor` with a bound. The recorder's own wait has no timeout and parks on a
    /// continuation that cannot be cancelled, so the wait runs in a task of its own and this polls
    /// for its result; on timeout the abandoned task stays parked on the (discarded) recorder, which
    /// is harmless, and the caller gets a `WaitTimedOut` naming `what`.
    private func waitForEvent(
        _ recorder: EventRecorder, _ what: String, bound: Duration = SyncHostLivenessTests.eventBound,
        _ predicate: @escaping @Sendable (SyncClient.Event) -> Bool
    ) async throws -> SyncClient.Event {
        let result = WaitResult<SyncClient.Event>()
        Task { result.set(await recorder.waitFor(predicate)) }
        let found = await poll(timeout: bound) { () -> [SyncClient.Event] in
            if let event = result.get() { return [event] } else { return [] }
        }
        guard let event = found.first else { throw WaitTimedOut(what: what, bound: bound) }
        return event
    }

    /// Wait for `condition` to hold, bounded, and fail naming `what` when it does not.
    private func waitUntil(
        _ what: String, bound: Duration = SyncHostLivenessTests.reapBound,
        _ condition: @Sendable () async -> Bool
    ) async throws {
        let held = await poll(timeout: bound) { await condition() ? [true] : [] }
        guard held.first == true else { throw WaitTimedOut(what: what, bound: bound) }
    }

    /// Pair a real client over an in-memory LAN pipe and wait until it's welcomed (registered).
    private func connect(host: SyncHost, deviceID: String) async throws -> SyncClient {
        let (clientCh, serverCh) = MemoryChannel.pair(transport: .lan)
        try await host.start(listener: OneShotListener(serverCh))
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: deviceID, deviceLabel: "Phone")
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        do {
            _ = try await waitForEvent(recorder, "\(deviceID) to be welcomed (.ready)") {
                if case .ready = $0 { return true } else { return false }
            }
        } catch {
            await client.disconnect()
            await host.stop()
            throw error
        }
        return client
    }

    @Test func silentConnectionIsReaped() async throws {
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: FakeSyncBridge(sessions: []),
            store: InMemoryPairedDeviceStore(),
            connectionLivenessDeadline: Self.deadline)
        let client = try await connect(host: host, deviceID: "iphone-silent")
        // Connected right after the handshake…
        #expect(await host.connectedDeviceIDs() == ["iphone-silent"])
        // …but the client sends nothing further (its real keepalive ping is 20s away), so the host's
        // deadline lapses and the zombie is reaped. Waited for as a condition: if the host never
        // reaps, this times out and the test fails.
        do {
            try await waitUntil("the host to reap the silent iphone-silent connection") {
                await host.connectedDeviceIDs().isEmpty
            }
        } catch {
            await client.disconnect()
            await host.stop()
            throw error
        }
        await client.disconnect()
        await host.stop()
    }

    @Test func activelyPingingConnectionSurvivesThenReapedWhenSilent() async throws {
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: FakeSyncBridge(sessions: []),
            store: InMemoryPairedDeviceStore(),
            connectionLivenessDeadline: Self.deadline)
        let client = try await connect(host: host, deviceID: "iphone-live")
        // Keep the link fresh with pings well inside the deadline (a fifth of it) for three whole
        // deadlines, by the clock, so a stall cannot shorten the span: it must NOT be reaped.
        let started = ContinuousClock.now
        while started.duration(to: .now) < Self.deadline * 3 {
            await client.send(.ping)
            try await Task.sleep(for: Self.deadline / 5)
        }
        #expect(await host.connectedDeviceIDs() == ["iphone-live"])
        // Now go silent → the host reaps it once the deadline lapses.
        do {
            try await waitUntil("the host to reap iphone-live once it went silent") {
                await host.connectedDeviceIDs().isEmpty
            }
        } catch {
            await client.disconnect()
            await host.stop()
            throw error
        }
        await client.disconnect()
        await host.stop()
    }

    // MARK: T3-12: a joiner waiting on the pairing answer is not reaped

    /// A phone pairs with a host whose bridge answers the pairing ask only after `answerDelay`; the
    /// joiner sends nothing between its `Hello` and the `Welcome`. Returns the client and its outcome
    /// (the `Welcome` or the host's sealed error).
    private func pairWaitingOnTheAnswer(
        host: SyncHost, deviceID: String
    ) async throws -> (client: SyncClient, recorder: EventRecorder, outcome: SyncClient.Event) {
        let (clientCh, serverCh) = MemoryChannel.pair(transport: .lan)
        try await host.start(listener: OneShotListener(serverCh))
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: deviceID, deviceLabel: "Phone")
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        let outcome: SyncClient.Event
        do {
            outcome = try await waitForEvent(
                recorder, "\(deviceID) to be welcomed, or refused, after the pairing answer"
            ) {
                switch $0 {
                case .ready, .wireError, .failed, .closed: return true
                default: return false
                }
            }
        } catch {
            await client.disconnect()
            await host.stop()
            throw error
        }
        return (client, recorder, outcome)
    }

    /// Answered Member after three times the liveness deadline, the phone is welcomed and pinned:
    /// the watchdog did not reap it while the user decided. The answer is held for 4.5 s against a
    /// 1.5 s deadline, so a watchdog that kept counting through the pairing wait would reap the joiner
    /// at its first tick after the deadline and the test would see `.closed` instead of `.ready`.
    @Test func joinerAnsweredAfterTheDeadlineIsWelcomed() async throws {
        let bridge = FakeSyncBridge(sessions: [])
        await bridge.setPairingAnswerDelay(Self.deadline * 3)
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: store,
            connectionLivenessDeadline: Self.deadline)
        let (client, _, outcome) = try await pairWaitingOnTheAnswer(host: host, deviceID: "iphone-slow")
        guard case .ready = outcome else {
            Issue.record("the joiner was not welcomed: \(outcome)"); await host.stop(); return
        }
        #expect(await store.device("iphone-slow") != nil)
        #expect(await bridge.inboundPairingAsks.count == 1)
        await client.disconnect()
        await host.stop()
    }

    /// Declined after three times the deadline, the phone receives the sealed `unauthorized` error
    /// with the decline text, not a bare close, and nothing is pinned.
    @Test func joinerDeclinedAfterTheDeadlineGetsTheSealedError() async throws {
        let bridge = FakeSyncBridge(sessions: [])
        await bridge.setApproveMacPairing(false)
        await bridge.setPairingAnswerDelay(Self.deadline * 3)
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: store,
            connectionLivenessDeadline: Self.deadline)
        let (client, _, outcome) = try await pairWaitingOnTheAnswer(
            host: host, deviceID: "iphone-declined")
        guard case .wireError(let wire) = outcome else {
            Issue.record("expected the sealed decline, got \(outcome)"); await host.stop(); return
        }
        #expect(wire.code == .unauthorized)
        #expect(wire.message == MeshPairing.declinedMessage)
        #expect(await store.all().isEmpty)
        await client.disconnect()
        await host.stop()
    }

    /// After the Member answer the watchdog runs again, from the answer: a joiner that then goes
    /// silent is still reaped.
    @Test func silentJoinerIsReapedAfterTheAnswer() async throws {
        let bridge = FakeSyncBridge(sessions: [])
        await bridge.setPairingAnswerDelay(Self.deadline * 3)
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: InMemoryPairedDeviceStore(),
            connectionLivenessDeadline: Self.deadline)
        let (client, _, outcome) = try await pairWaitingOnTheAnswer(
            host: host, deviceID: "iphone-then-silent")
        guard case .ready = outcome else {
            Issue.record("the joiner was not welcomed"); await host.stop(); return
        }
        // Registered first (the welcome precedes the registration)…
        do {
            try await waitUntil("iphone-then-silent to register after the welcome") {
                await host.hasConnection(deviceID: "iphone-then-silent")
            }
            // …then reaped once the client has been silent past the deadline (the watchdog counts
            // from the answer; waited for as a condition, so a host that never reaps it fails here).
            try await waitUntil("the host to reap iphone-then-silent after the answer") {
                await !host.hasConnection(deviceID: "iphone-then-silent")
            }
        } catch {
            await client.disconnect()
            await host.stop()
            throw error
        }
        await client.disconnect()
        await host.stop()
    }

    // MARK: T3 finding 5: a joiner that left is not pinned; the wait is capped

    /// The joiner closes its socket while the user is still deciding; the answer (Member) comes after. Nothing is
    /// pinned and the pairing code is not consumed. While the watchdog is paused the close is visible only as the end
    /// of the inbound frames, which the check after the answer now reads.
    @Test func joinerThatLeavesDuringTheWaitIsNotPinnedAndTheCodeStands() async throws {
        let bridge = FakeSyncBridge(sessions: [])
        // Two deadlines of waiting: the pause is what spans them (the answer is still to come when
        // the joiner leaves). The wait after the leave is the delay plus a margin, since the bridge
        // gives no "answered" signal; a stall can only make that margin too short for the assertions
        // to be reached, never fail them falsely.
        let answerDelay = Self.deadline * 2
        await bridge.setPairingAnswerDelay(answerDelay)
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: store,
            connectionLivenessDeadline: Self.deadline)
        let (clientCh, serverCh) = MemoryChannel.pair(transport: .lan)
        try await host.start(listener: OneShotListener(serverCh))
        let payload = await host.beginPairing()
        let client = SyncClient(
            channel: clientCh, identity: DeviceIdentity(), hostStaticKey: payload.hostStaticKey,
            mode: .pair(secret: payload.pairingSecret), deviceID: "iphone-gone", deviceLabel: "Phone")
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        // The host is asking the user…
        do {
            try await waitUntil("the host to ask the bridge about iphone-gone", bound: Self.eventBound) {
                await bridge.inboundPairingAsks.count == 1
            }
        } catch {
            await client.disconnect()
            await host.stop()
            throw error
        }
        // …and the joiner goes away before the answer.
        clientCh.close()
        try await Task.sleep(for: answerDelay + .milliseconds(1_500))
        #expect(await store.all().isEmpty)
        #expect(await host.activePairingSecret() == payload.pairingSecret)
        #expect(await host.hasConnection(deviceID: "iphone-gone") == false)
        await client.disconnect()
        await host.stop()
    }

    /// A bridge that never answers in time: after the host's cap the ask reads as declined, the joiner gets the
    /// sealed decline rather than waiting for ever, and nothing is pinned.
    @Test func unansweredPairingAskIsDeclinedAtTheCap() async throws {
        let bridge = FakeSyncBridge(sessions: [])
        await bridge.setPairingAnswerDelay(.seconds(30))
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: bridge, store: store,
            connectionLivenessDeadline: Self.deadline)
        await host.setPairingAnswerCap(.milliseconds(400))
        let started = ContinuousClock.now
        let (client, _, outcome) = try await pairWaitingOnTheAnswer(
            host: host, deviceID: "iphone-unanswered")
        guard case .wireError(let wire) = outcome else {
            Issue.record("expected the decline at the cap, got \(outcome)"); await host.stop(); return
        }
        #expect(wire.code == .unauthorized)
        #expect(wire.message == MeshPairing.declinedMessage)
        // The cap is 400 ms; 10 s only separates "declined at the cap" from "waited out the bridge's
        // 30 s". The outcome wait is itself bounded (`eventBound`), so a cap that never fires fails
        // the test (a timeout, or a `.ready` after the bridge's 30 s answer) rather than hanging it.
        #expect(started.duration(to: .now) < .seconds(10))
        #expect(await store.all().isEmpty)
        #expect(await bridge.inboundPairingAsks.count == 1)
        await client.disconnect()
        await host.stop()
    }

    /// The default cap sits a little above the node's own 120 s deadline on the ask, so a node always answers first.
    @Test func defaultPairingAnswerCapIsAboveTheNodesDeadline() async {
        #expect(ConnectionHandler.defaultPairingAnswerCap > .seconds(120))
        #expect(ConnectionHandler.defaultPairingAnswerCap <= .seconds(150))
        let host = SyncHost(
            identity: DeviceIdentity(), bridge: FakeSyncBridge(sessions: []),
            store: InMemoryPairedDeviceStore())
        #expect(await host.pairingAnswerCap == ConnectionHandler.defaultPairingAnswerCap)
    }
}
