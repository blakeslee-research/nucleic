import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Tenancy T4, part V-A: what the node view layer needs of `PeerClient`: unsubscribing one remote session, a correlated
/// diff fetch, the two presence marks (`dashboardReceived`, `canSyncTranscripts`). A real `PeerClient` dials a real
/// `SyncHost` over in-memory pipes; every wait is bounded (`poll`, or a timeout the call itself carries).
@Suite struct PeerClientViewTests {
    // MARK: Rig

    /// Counts the frames this side sends, so a test can tell one `.unsubscribe` from none or two.
    private final class CountingChannel: FrameChannel, @unchecked Sendable {
        private let inner: any FrameChannel
        private let lock = NSLock()
        private var count = 0

        init(_ inner: any FrameChannel) { self.inner = inner }

        var sentFrames: Int { lock.withLock { count } }
        var peerDescription: String { inner.peerDescription }
        var transport: SyncTransportHint? { inner.transport }
        func frames() -> AsyncStream<Data> { inner.frames() }
        func close() { inner.close() }
        func send(_ frame: Data) {
            lock.withLock { count += 1 }
            inner.send(frame)
        }
    }

    private final class CountingDialer: PeerDialer, @unchecked Sendable {
        let inner = LoopbackPeerDialer()
        private let lock = NSLock()
        private var latest: CountingChannel?

        func route(host: String, to listener: ManualListener) { inner.route(host: host, to: listener) }

        /// Frames sent on the newest dialed connection.
        var sentFrames: Int { lock.withLock { latest?.sentFrames ?? 0 } }

        func dial(_ endpoint: PeerEndpoint) async throws -> any FrameChannel {
            let channel = CountingChannel(try await inner.dial(endpoint))
            lock.withLock { latest = channel }
            return channel
        }
    }

    private struct Rig {
        let client: PeerClient
        let host: SyncHost
        let bridge: FakeSyncBridge
        let dialer: CountingDialer
        let hostID: String

        func stop() async {
            await client.stop()
            await host.stop()
        }
    }

    /// A node (`me`) that dials one host. `guestProjects` nil pins `me` there as a member; a list pins it as a guest
    /// holding `mesh.view` for those repo keys. The host serves `GuestMeshFixture`'s three sessions, its dashboard and its
    /// project keys.
    private static func rig(
        capabilities: WireCapabilities = GuestMeshFixture.hostCapabilities,
        guestProjects: [String]? = nil,
        prepare: (FakeSyncBridge) async -> Void = { _ in }
    ) async throws -> Rig {
        let bridge = FakeSyncBridge(
            capabilities: capabilities, sessions: GuestMeshFixture.sessions,
            snapshots: GuestMeshFixture.snapshots)
        await bridge.setGuestProjectKeys(GuestMeshFixture.projectKeys)
        await bridge.setDashboard(GuestMeshFixture.dashboard)
        await prepare(bridge)
        let hostIdentity = DeviceIdentity()
        let store = InMemoryPairedDeviceStore()
        let listener = ManualListener()
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: store)
        try await host.start(listener: listener)

        let me = DeviceIdentity()
        var trust: DeviceTrust?
        var grant: GuestGrant?
        var scope = DeviceScope.control
        if let guestProjects {
            let issued = try GuestGrant.issue(
                to: me.hostID, terms: GuestGrantTerms(grants: [.meshView], projects: guestProjects),
                revision: 1, grantedAtMilliseconds: 1_001, by: hostIdentity)
            trust = .guest
            grant = issued
            scope = issued.scopeFloor
        }
        await store.upsert(PairedDevice(
            deviceID: me.hostID, label: "Viewer", staticPublicKey: me.staticPublicKey,
            signingPublicKey: me.signingPublicKey, scope: scope,
            pairedAt: Date(timeIntervalSince1970: 1_000), kind: .mac,
            capabilities: .hostAndAgents, trust: trust, grant: grant))

        let dialer = CountingDialer()
        dialer.route(host: "mac-a.local", to: listener)
        let myStore = InMemoryPairedDeviceStore(seed: [PairedDevice(
            deviceID: hostIdentity.hostID, label: "Host", staticPublicKey: hostIdentity.staticPublicKey,
            signingPublicKey: hostIdentity.signingPublicKey, scope: .control,
            pairedAt: Date(timeIntervalSince1970: 1_000), kind: .mac, capabilities: .hostAndAgents,
            addresses: PeerAddresses(lanHint: "mac-a.local:41000"))])
        let client = PeerClient(
            identity: me, store: myStore, dialer: dialer,
            config: PeerClient.Config(
                deviceID: me.hostID, deviceLabel: "Viewer",
                maxReconnectDelay: .milliseconds(50), idleRecheckDelay: .milliseconds(50),
                directEnabled: false))
        _ = await client.start()
        return Rig(
            client: client, host: host, bridge: bridge, dialer: dialer, hostID: hostIdentity.hostID)
    }

    private static func presence(_ rig: Rig) async -> PeerClient.PeerPresence? {
        await rig.client.presences().first { $0.deviceID == rig.hostID }
    }

    /// Waits until the host's session list and dashboard have both arrived on the current connection.
    private static func waitUntilViewed(_ rig: Rig) async {
        _ = await poll { () -> [Bool] in
            guard let p = await presence(rig), p.connected, p.sessionListReceived, p.dashboardReceived
            else { return [] }
            return [true]
        }
    }

    /// Waits until the connection has been quiet for `quiet`, so a frame count taken next starts from rest.
    private static func settle(_ rig: Rig, quiet: Duration = .milliseconds(150)) async {
        var last = rig.dialer.sentFrames
        var stableSince = ContinuousClock.now
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
            let now = rig.dialer.sentFrames
            if now != last {
                last = now
                stableSince = ContinuousClock.now
            } else if ContinuousClock.now - stableSince >= quiet {
                return
            }
        }
    }

    private static func diff(for session: SessionID) -> WireSessionDiff {
        WireSessionDiff(
            sessionID: session, stat: DiffStat(filesChanged: 1, added: 2, removed: 1),
            files: [WireFileDiff(path: "a.txt", oldPath: nil, status: "modified", added: 2, removed: 1)],
            patch: "--- a/a.txt\n+++ b/a.txt\n@@ -1 +1,2 @@\n-old\n+new\n+newer\n", truncated: false)
    }

    private static func textEvent(_ session: SessionID, seq: UInt64) -> AgentEvent {
        AgentEvent(
            sessionID: session, seq: seq, at: Date(timeIntervalSince1970: Double(seq)),
            backend: .claudeCode, nativeType: nil,
            kind: .assistantText(TextChunk(messageID: "m\(seq)", text: "text \(seq)", isPartial: false)))
    }

    /// What one remote-session stream delivered.
    private actor UpdateLog {
        private(set) var snapshots = 0
        private(set) var eventBatches = 0
        private(set) var finished = false

        func note(_ update: PeerClient.RemoteSessionUpdate) {
            switch update {
            case .snapshot: snapshots += 1
            case .events: eventBatches += 1
            default: break
            }
        }
        func finish() { finished = true }
    }

    private static func drain(
        _ stream: AsyncStream<PeerClient.RemoteSessionUpdate>
    ) -> UpdateLog {
        let log = UpdateLog()
        Task {
            for await update in stream { await log.note(update) }
            await log.finish()
        }
        return log
    }

    // MARK: closeRemoteSession(_:on:)

    @Test func closingOneRemoteSessionLeavesTheOtherStreamingAndSendsOneUnsubscribe() async throws {
        let rig = try await Self.rig()
        await Self.waitUntilViewed(rig)
        let a = GuestMeshFixture.grantedSession
        let b = GuestMeshFixture.otherSession
        let logA = Self.drain(await rig.client.openRemoteSession(a, on: rig.hostID))
        let logB = Self.drain(await rig.client.openRemoteSession(b, on: rig.hostID))
        let served = await poll { () -> [Bool] in
            let snapshotsA = await logA.snapshots
            let snapshotsB = await logB.snapshots
            return snapshotsA == 1 && snapshotsB == 1 ? [true] : []
        }
        #expect(served == [true])

        await Self.settle(rig)
        let before = rig.dialer.sentFrames
        await rig.client.closeRemoteSession(a, on: rig.hostID)
        let finished = await poll { () -> [Bool] in await logA.finished ? [true] : [] }
        #expect(finished == [true])
        // Exactly one frame went out for it: the `.unsubscribe`.
        let sent = await poll { () -> [Int] in
            rig.dialer.sentFrames > before ? [rig.dialer.sentFrames - before] : []
        }
        #expect(sent == [1])
        await Self.settle(rig)
        #expect(rig.dialer.sentFrames - before == 1)

        // B keeps streaming; A's stream is over.
        await rig.bridge.push(.events(b, [Self.textEvent(b, seq: 2)]))
        let streaming = await poll { () -> [Bool] in await logB.eventBatches == 1 ? [true] : [] }
        #expect(streaming == [true])
        #expect(await !logB.finished)
        #expect(await logA.eventBatches == 0)

        // A key with no open subscription sends nothing.
        await Self.settle(rig)
        let quiet = rig.dialer.sentFrames
        await rig.client.closeRemoteSession(a, on: rig.hostID)
        await rig.client.closeRemoteSession(GuestMeshFixture.unkeyedSession, on: rig.hostID)
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.dialer.sentFrames == quiet)

        // `closeRemoteSession()` still ends what is left.
        await rig.client.closeRemoteSession()
        let allDone = await poll { () -> [Bool] in await logB.finished ? [true] : [] }
        #expect(allDone == [true])
        await rig.stop()
    }

    // MARK: fetchDiff

    @Test func fetchDiffReturnsTheHostsDiff() async throws {
        let session = GuestMeshFixture.grantedSession
        let diff = Self.diff(for: session)
        let rig = try await Self.rig { await $0.setSessionDiffToServe(diff) }
        await Self.waitUntilViewed(rig)

        #expect(await rig.client.fetchDiff(session, on: rig.hostID) == .diff(diff))
        await rig.stop()
    }

    @Test func aMemberAskingForASessionWithNoDiffIsRefusedWithTheDiffMessage() async throws {
        let rig = try await Self.rig()
        await Self.waitUntilViewed(rig)

        let result = await rig.client.fetchDiff(GuestMeshFixture.otherSession, on: rig.hostID)
        guard case .refused(let wire) = result else {
            Issue.record("expected a refusal, got \(result)"); await rig.stop(); return
        }
        #expect(wire.code == .unknownSession)
        #expect(wire.message == ConnectionHandler.noDiffMessage)
        #expect(wire.sessionID == GuestMeshFixture.otherSession)
        await rig.stop()
    }

    @Test func twoConcurrentCallsForOneKeyShareOneRequest() async throws {
        let session = GuestMeshFixture.grantedSession
        let diff = Self.diff(for: session)
        let rig = try await Self.rig {
            await $0.setSessionDiffToServe(diff)
            await $0.setSessionDiffDelay(.milliseconds(300))
        }
        await Self.waitUntilViewed(rig)

        async let first = rig.client.fetchDiff(session, on: rig.hostID)
        async let second = rig.client.fetchDiff(session, on: rig.hostID)
        let results = await [first, second]
        #expect(results == [.diff(diff), .diff(diff)])
        // One `fetchDiff` reached the host, not two.
        #expect(await rig.bridge.diffReads == [session])
        await rig.stop()
    }

    @Test func aGuestWhoseGrantDoesNotCoverTheSessionIsRefusedAsIfItDidNotExist() async throws {
        let diff = Self.diff(for: GuestMeshFixture.grantedSession)
        let rig = try await Self.rig(guestProjects: [GuestMeshFixture.grantedKey]) {
            await $0.setSessionDiffToServe(diff)
        }
        await Self.waitUntilViewed(rig)

        // Its granted session is served.
        #expect(await rig.client.fetchDiff(GuestMeshFixture.grantedSession, on: rig.hostID) == .diff(diff))
        // Another project's session, and one with no repo identity: `.unknownSession`, existence not disclosed.
        for hidden in [GuestMeshFixture.otherSession, GuestMeshFixture.unkeyedSession] {
            let result = await rig.client.fetchDiff(hidden, on: rig.hostID)
            guard case .refused(let wire) = result else {
                Issue.record("expected a refusal for \(hidden), got \(result)"); continue
            }
            #expect(wire.code == .unknownSession)
            #expect(wire.message == ConnectionHandler.noDiffMessage)
            #expect(wire.sessionID == hidden)
        }
        // The host's bridge was asked only about the session the guest may see.
        #expect(await rig.bridge.diffReads == [GuestMeshFixture.grantedSession])
        await rig.stop()
    }

    /// A refused `.subscribe` is the same code and session with the message "no such session": it must leave a waiting
    /// diff to its own reply (`PeerClient.consume`'s `.wireError` arm matches the diff's message only).
    @Test func aRefusedSubscribeDoesNotSettleAPendingDiff() async throws {
        let ghost = SessionID(rawValue: "session-ghost")
        let rig = try await Self.rig { await $0.setSessionDiffDelay(.milliseconds(400)) }
        await Self.waitUntilViewed(rig)

        // The subscribe goes first, so the host refuses it while the diff request behind it waits on the bridge.
        #expect(await rig.client.sendCommand(
            .subscribe(Subscribe(sessionID: ghost, sinceSeq: nil, verbosity: .full)),
            to: rig.hostID) == .sent)
        let result = await rig.client.fetchDiff(ghost, on: rig.hostID, timeout: .seconds(10))
        guard case .refused(let wire) = result else {
            Issue.record("expected the diff's refusal, got \(result)"); await rig.stop(); return
        }
        // The diff's own refusal settled it, not the subscribe's.
        #expect(wire.message == ConnectionHandler.noDiffMessage)
        await rig.stop()
    }

    @Test func aHostThatNeverAnswersGivesTimedOut() async throws {
        let session = GuestMeshFixture.grantedSession
        let rig = try await Self.rig {
            await $0.setSessionDiffToServe(Self.diff(for: session))
            await $0.setSessionDiffDelay(.seconds(30))
        }
        await Self.waitUntilViewed(rig)

        let started = ContinuousClock.now
        #expect(await rig.client.fetchDiff(session, on: rig.hostID, timeout: .milliseconds(200)) == .timedOut)
        #expect(ContinuousClock.now - started < .seconds(5))
        await rig.stop()
    }

    @Test func anOfflineHostGivesNotConnected() async throws {
        let rig = try await Self.rig()
        await Self.waitUntilViewed(rig)
        #expect(await rig.client.fetchDiff(GuestMeshFixture.grantedSession, on: "nobody") == .notConnected)
        await rig.stop()
        #expect(await rig.client.fetchDiff(GuestMeshFixture.grantedSession, on: rig.hostID) == .notConnected)
    }

    @Test func aDiffWaitingWhenTheConnectionDropsGivesNotConnected() async throws {
        let session = GuestMeshFixture.grantedSession
        let rig = try await Self.rig {
            await $0.setSessionDiffToServe(Self.diff(for: session))
            await $0.setSessionDiffDelay(.seconds(30))
        }
        await Self.waitUntilViewed(rig)

        async let pending = rig.client.fetchDiff(session, on: rig.hostID, timeout: .seconds(20))
        // The host has the request (its bridge is waiting on it); now the host goes away.
        let asked = await poll { () -> [Bool] in await rig.bridge.diffReads.isEmpty ? [] : [true] }
        #expect(asked == [true])
        await rig.host.stop()
        #expect(await pending == .notConnected)
        await rig.client.stop()
    }

    /// M4: a request the connection did not take is answered `.notConnected` at once, not after the timeout. The host is
    /// stopped just before the call, so the connection is gone or going: however far the client has got in noticing
    /// (no live connection, the send answering `.noSession`, the close event), the caller must not wait the 10 s out.
    @Test func aHostDroppedJustBeforeFetchDiffGivesNotConnectedWellBeforeTheTimeout() async throws {
        let session = GuestMeshFixture.grantedSession
        let rig = try await Self.rig { await $0.setSessionDiffToServe(Self.diff(for: session)) }
        await Self.waitUntilViewed(rig)

        await rig.host.stop()
        let started = ContinuousClock.now
        let result = await rig.client.fetchDiff(session, on: rig.hostID, timeout: .seconds(10))
        #expect(result == .notConnected)
        #expect(ContinuousClock.now - started < .seconds(3))
        await rig.client.stop()
    }

    /// M4: a second caller that joined the same key before the request failed gets the same answer, at once.
    @Test func aSecondCallerJoinedOnTheSameKeyGetsTheSameNotConnected() async throws {
        let session = GuestMeshFixture.grantedSession
        let rig = try await Self.rig { await $0.setSessionDiffToServe(Self.diff(for: session)) }
        await Self.waitUntilViewed(rig)

        await rig.host.stop()
        let started = ContinuousClock.now
        async let first = rig.client.fetchDiff(session, on: rig.hostID, timeout: .seconds(10))
        async let second = rig.client.fetchDiff(session, on: rig.hostID, timeout: .seconds(10))
        let results = await [first, second]
        #expect(results == [.notConnected, .notConnected])
        #expect(ContinuousClock.now - started < .seconds(3))
        await rig.client.stop()
    }

    /// A reply that arrives after its waiter settled (here by timing out) is dropped: it settles nothing, and the next call
    /// for the same key sends its own request and gets its own answer. The refused call for another session is the
    /// barrier: the host answers in order, so once it has returned the late reply has been through the client.
    @Test func aLateReplyAfterTheWaiterSettledIsIgnored() async throws {
        let session = GuestMeshFixture.grantedSession
        let diff = Self.diff(for: session)
        let rig = try await Self.rig {
            await $0.setSessionDiffToServe(diff)
            await $0.setSessionDiffDelay(.milliseconds(300))
        }
        await Self.waitUntilViewed(rig)

        #expect(await rig.client.fetchDiff(session, on: rig.hostID, timeout: .milliseconds(50)) == .timedOut)
        let barrier = await rig.client.fetchDiff(
            GuestMeshFixture.otherSession, on: rig.hostID, timeout: .seconds(10))
        guard case .refused(let wire) = barrier else {
            Issue.record("expected the refusal of the other session, got \(barrier)"); await rig.stop(); return
        }
        #expect(wire.sessionID == GuestMeshFixture.otherSession)

        await rig.bridge.setSessionDiffDelay(nil)
        #expect(await rig.client.fetchDiff(session, on: rig.hostID) == .diff(diff))
        // Three requests reached the host: the late reply did not stand in for any of them.
        #expect(await rig.bridge.diffReads == [session, GuestMeshFixture.otherSession, session])
        await rig.stop()
    }

    // MARK: Presence marks

    /// The list is requested before the dashboard, so for a moment `sessionListReceived` is true while the dashboard is
    /// not there yet; after a reconnect it is the previous connection's dashboard that is still held.
    @Test func dashboardReceivedLagsTheSessionListAndIsFalseAgainAfterAReconnect() async throws {
        let rig = try await Self.rig { await $0.setDashboardDelay(.milliseconds(700)) }

        // First connection: the list lands, the dashboard has not.
        let listFirst = await poll { () -> [Bool] in
            guard let p = await Self.presence(rig), p.connected, p.sessionListReceived else { return [] }
            return [p.dashboardReceived]
        }
        #expect(listFirst == [false])
        #expect(await Self.presence(rig)?.dashboard == nil)
        await Self.waitUntilViewed(rig)
        let first = await Self.presence(rig)
        #expect(first?.dashboard != nil)

        // Drop the connection: both marks fall, and the rows are held over (marked disconnected).
        rig.dialer.inner.lastChannel?.close()
        let dropped = await poll { () -> [Bool] in
            guard let p = await Self.presence(rig), !p.connected else { return [] }
            return [p.sessionListReceived || p.dashboardReceived]
        }
        #expect(dropped == [false])
        #expect(await Self.presence(rig)?.dashboard != nil)

        // Second connection: the list lands while the dashboard shown is still the previous connection's.
        let heldOver = await poll { () -> [Bool] in
            guard let p = await Self.presence(rig), p.connected, p.sessionListReceived else { return [] }
            return [p.dashboardReceived]
        }
        #expect(heldOver == [false])
        #expect(await Self.presence(rig)?.dashboard != nil)
        // And it becomes true once this connection's dashboard arrives.
        await Self.waitUntilViewed(rig)
        #expect(await Self.presence(rig)?.dashboardReceived == true)
        await rig.stop()
    }

    @Test func canSyncTranscriptsFollowsTheWelcome() async throws {
        let serving = try await Self.rig(capabilities: GuestMeshFixture.hostCapabilities)
        await Self.waitUntilViewed(serving)
        #expect(await Self.presence(serving)?.canSyncTranscripts == true)
        await serving.stop()

        let without = try await Self.rig(
            capabilities: WireCapabilities(canModifyToolInput: true, allowAlwaysScopes: []))
        await Self.waitUntilViewed(without)
        #expect(await Self.presence(without)?.canSyncTranscripts == false)
        await without.stop()
    }
}
