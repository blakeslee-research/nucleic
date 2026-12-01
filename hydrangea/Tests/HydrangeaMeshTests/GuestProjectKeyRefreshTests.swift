import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Tenancy T4, part V-A: a guest's project keys are read once per `guestProjectKeysInterval` by one `SyncHost` task shared
/// by every guest connection, never on the fan-out path, and a session that stops being visible reaches the guest as a
/// filtered `sessionList` (V9, V13). A real `SyncHost` and `ConnectionHandler`s over `MemoryChannel`, driven by real
/// `SyncClient`s (the harness of `GuestMeshFixture`). Every wait is bounded.
@Suite struct GuestProjectKeyRefreshTests {
    /// `GuestMeshFixture.make`, with the host's key interval set before it starts (an interval set afterwards would not
    /// shorten the wait the task is already in).
    private static func fixture(interval: Duration) async throws -> GuestMeshFixture {
        let hostIdentity = DeviceIdentity()
        let bridge = FakeSyncBridge(
            capabilities: GuestMeshFixture.hostCapabilities, sessions: GuestMeshFixture.sessions,
            snapshots: GuestMeshFixture.snapshots)
        await bridge.setGuestProjectKeys(GuestMeshFixture.projectKeys)
        await bridge.setDashboard(GuestMeshFixture.dashboard)
        let store = InMemoryPairedDeviceStore()
        let host = SyncHost(identity: hostIdentity, bridge: bridge, store: store)
        await host.setGuestProjectKeysInterval(interval)
        let listener = ManualListener()
        try await host.start(listener: listener)
        return GuestMeshFixture(
            hostIdentity: hostIdentity, bridge: bridge, store: store, host: host, listener: listener)
    }

    /// The keys with the granted project mapped to another repo identity: the guest's grant no longer covers it.
    private static let movedKeys = [
        GuestProjectKey(
            key: "project.granted-moved", projectID: GuestMeshFixture.grantedProject, name: "Granted"),
        GuestProjectKey(
            key: GuestMeshFixture.otherKey, projectID: GuestMeshFixture.otherProject, name: "Other"),
    ]

    /// The next buffered event that matches, or nil after `timeout`.
    private static func next(
        _ connection: GuestMeshFixture.Connection, timeout: Duration = .seconds(5),
        where predicate: @escaping @Sendable (SyncClient.Event) -> Bool
    ) async -> SyncClient.Event? {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if await connection.recorder.hasBuffered(predicate) {
                return await connection.recorder.waitFor(predicate)
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    private static func isSessionList(_ event: SyncClient.Event) -> Bool {
        if case .sessionList = event { return true } else { return false }
    }

    private static func isDashboard(_ event: SyncClient.Event) -> Bool {
        if case .dashboard = event { return true } else { return false }
    }

    private static func isEvents(_ event: SyncClient.Event) -> Bool {
        if case .events = event { return true } else { return false }
    }

    /// A `sessionList` that no longer holds `session`.
    private static func listWithout(_ session: SessionID) -> @Sendable (SyncClient.Event) -> Bool {
        { event in
            if case .sessionList(let list) = event { return !list.contains { $0.sessionID == session } }
            return false
        }
    }

    /// Asks for the list (which also primes this connection's key cache, as a guest's first request does) and waits for it.
    private static func listSessions(_ connection: GuestMeshFixture.Connection) async -> [SessionID] {
        await connection.client.send(.listSessions)
        guard case .sessionList(let list) = await next(connection, where: isSessionList) else { return [] }
        return list.map(\.sessionID)
    }

    private static func subscribe(
        _ connection: GuestMeshFixture.Connection, to session: SessionID
    ) async -> Bool {
        await connection.client.send(.subscribe(Subscribe(sessionID: session, sinceSeq: nil, verbosity: .full)))
        let snapshot = await next(connection) { if case .snapshot = $0 { return true } else { return false } }
        return snapshot != nil
    }

    /// Reads a counter until it has not moved for `quiet` (bounded), and returns it.
    private static func steadyCalls(_ bridge: FakeSyncBridge, quiet: Duration = .milliseconds(250)) async -> Int {
        var last = await bridge.guestProjectKeysCalls
        var stableSince = ContinuousClock.now
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
            let now = await bridge.guestProjectKeysCalls
            if now != last {
                last = now
                stableSince = ContinuousClock.now
            } else if ContinuousClock.now - stableSince >= quiet {
                break
            }
        }
        return last
    }

    private static func textEvent(_ session: SessionID, seq: UInt64) -> AgentEvent {
        AgentEvent(
            sessionID: session, seq: seq, at: Date(timeIntervalSince1970: Double(seq)),
            backend: .claudeCode, nativeType: nil,
            kind: .assistantText(TextChunk(messageID: "m\(seq)", text: "secret", isPartial: false)))
    }

    /// `keys` with unrelated projects added until there are `count` of them, so a V9 line's key counts are one test's own
    /// (the log is shared by every test running in parallel).
    private static func padded(_ keys: [GuestProjectKey], to count: Int) -> [GuestProjectKey] {
        var all = keys
        var index = 0
        while all.count < count {
            all.append(GuestProjectKey(
                key: "project.pad-\(index)", projectID: "project-pad-\(index)", name: "Pad \(index)"))
            index += 1
        }
        return all
    }

    /// What a stale guest must not be sent: everything that depends on the keys.
    private static func dependsOnKeys(_ event: SyncClient.Event) -> Bool {
        switch event {
        case .events, .sessionUpdated, .transcriptReverted, .sessionList, .dashboard: return true
        default: return false
        }
    }

    private static func dashboardWhere(
        _ predicate: @escaping @Sendable (DashboardSnapshot) -> Bool
    ) -> @Sendable (SyncClient.Event) -> Bool {
        { event in
            if case .dashboard(let snapshot) = event { return predicate(snapshot) }
            return false
        }
    }

    /// A dashboard in which the granted project carries the repo key `key`.
    private static func dashboardNaming(repoKey key: String) -> @Sendable (SyncClient.Event) -> Bool {
        dashboardWhere { snapshot in
            snapshot.projects.contains { $0.id.rawValue == GuestMeshFixture.grantedProject && $0.repoKey == key }
        }
    }

    /// Waits until the host's `n`th read of the keys is held at the fake bridge's gate (and no other is).
    private static func readHeldAtGate(_ bridge: FakeSyncBridge, call n: Int) async -> Bool {
        let held = await poll { () -> [Bool] in
            let calls = await bridge.guestProjectKeysCalls
            let waiting = await bridge.guestProjectKeysWaiting
            return calls == n && waiting == 1 ? [true] : []
        }
        return !held.isEmpty
    }

    /// An all-projects guest (`open`, never stale) and a project-scoped one (`scoped`), each with its key cache primed by a
    /// list and its baseline project set recorded by a first dashboard, which both have received.
    private struct TwoGuests {
        let fixture: GuestMeshFixture
        let open: GuestMeshFixture.Connection
        let scoped: GuestMeshFixture.Connection
        let scopedDeviceID: String
    }

    private static func twoGuests() async throws -> TwoGuests {
        let fixture = try await Self.fixture(interval: .seconds(3600))
        let openGuest = DeviceIdentity()
        let scopedGuest = DeviceIdentity()
        try await fixture.pinGuest(openGuest, grants: [.meshView], projects: [GuestGrant.allProjects])
        try await fixture.pinGuest(scopedGuest, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        let open = await fixture.connect(openGuest, kind: .headless)
        let scoped = await fixture.connect(scopedGuest, kind: .headless)
        _ = try #require(open.welcome)
        _ = try #require(scoped.welcome)
        #expect(await Self.listSessions(open).count == GuestMeshFixture.sessions.count)
        #expect(await Self.listSessions(scoped) == [GuestMeshFixture.grantedSession])
        await fixture.bridge.push(.dashboard(GuestMeshFixture.dashboard))
        #expect(await Self.next(open, where: Self.isDashboard) != nil)
        #expect(await Self.next(scoped, where: Self.isDashboard) != nil)
        return TwoGuests(
            fixture: fixture, open: open, scoped: scoped, scopedDeviceID: scopedGuest.hostID)
    }

    /// The fan-out delivers one broadcast to every connection before the next: once `open` has this update of a visible
    /// session, every earlier broadcast has been through both guests' handlers.
    private static func fanOutReached(_ guests: TwoGuests) async -> Bool {
        let sentinel = GuestMeshFixture.sessions[0]
        await guests.fixture.bridge.push(.sessionUpdated(sentinel))
        let received = await next(guests.open) {
            if case .sessionUpdated(let summary) = $0 { return summary.sessionID == sentinel.sessionID }
            return false
        }
        return received != nil
    }

    private static func disconnect(_ guests: TwoGuests) async {
        await guests.open.client.disconnect()
        await guests.scoped.client.disconnect()
        await guests.fixture.host.stop()
    }

    // MARK: The refresh itself

    /// The keys change so the granted project no longer maps to a granted key. Within the interval the host's task reads
    /// them, the guest's follow ends, V9 and V13 are logged, and the guest is sent a list without the session and then,
    /// from the code and not from a broadcast, a dashboard without the project (M1: a key change that is not a stale
    /// period still owes the dashboard). Padded to three keys so its V9 line is its own among the parallel tests.
    @Test func keysThatStopGrantingASessionEndItsFollowAndTellTheGuest() async throws {
        let fixture = try await Self.fixture(interval: .milliseconds(100))
        await fixture.bridge.setGuestProjectKeys(Self.padded(GuestMeshFixture.projectKeys, to: 3))
        let guest = DeviceIdentity()
        try await fixture.pinGuest(guest, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        let connection = await fixture.connect(guest, kind: .headless)
        _ = try #require(connection.welcome)
        #expect(await Self.listSessions(connection) == [GuestMeshFixture.grantedSession])
        #expect(await Self.subscribe(connection, to: GuestMeshFixture.grantedSession))
        let callsBefore = await fixture.bridge.guestProjectKeysCalls

        await fixture.bridge.setGuestProjectKeys(Self.padded(Self.movedKeys, to: 3))

        let list = await Self.next(connection, where: Self.listWithout(GuestMeshFixture.grantedSession))
        let filtered = try #require(list)
        guard case .sessionList(let sessions) = filtered else { return }
        #expect(sessions.isEmpty)
        // The host's task did the read (the connection had its keys already).
        #expect(await fixture.bridge.guestProjectKeysCalls > callsBefore)
        // The dashboard follows from the code (nothing pushed it): the project the grant lost is not in it, nor its todos.
        let dashboardEvent = await Self.next(connection, where: Self.isDashboard)
        guard case .dashboard(let dashboard) = try #require(dashboardEvent) else { return }
        #expect(dashboard.projects.isEmpty)
        #expect(dashboard.todos.isEmpty)

        let short = GuestMeshFixture.short(guest.hostID)
        let v9 = await poll {
            GuestMeshFixture.logLines(
                "mesh: project keys re-read for 1 guest connection(s): 3 to 3 key(s); 1 visible session(s) dropped")
        }
        #expect(v9.count == 1)
        let v13 = await poll {
            GuestMeshFixture.logLines("mesh: guest \(short) sent a filtered session list: 1 session(s) left its view")
        }
        #expect(v13.count == 1)

        // The subscription is gone: events for the session no longer reach the guest. A list pushed after them is the
        // barrier (the fan-out is in order), and is empty now.
        await fixture.bridge.push(.events(
            GuestMeshFixture.grantedSession, [Self.textEvent(GuestMeshFixture.grantedSession, seq: 2)]))
        await fixture.bridge.push(.sessionList(GuestMeshFixture.sessions))
        #expect(await Self.next(connection, where: Self.isSessionList) != nil)
        #expect(!(await connection.recorder.hasBuffered(Self.isEvents)))

        await connection.client.disconnect()
        await fixture.host.stop()
    }

    /// One read serves every guest connection, however many there are.
    @Test func oneHostReadServesEveryGuestConnection() async throws {
        let fixture = try await Self.fixture(interval: .seconds(3600))
        let first = DeviceIdentity()
        let second = DeviceIdentity()
        try await fixture.pinGuest(first, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        try await fixture.pinGuest(second, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        let one = await fixture.connect(first, kind: .headless)
        let two = await fixture.connect(second, kind: .headless)
        _ = try #require(one.welcome)
        _ = try #require(two.welcome)
        #expect(await Self.listSessions(one) == [GuestMeshFixture.grantedSession])
        #expect(await Self.listSessions(two) == [GuestMeshFixture.grantedSession])
        let before = await Self.steadyCalls(fixture.bridge)

        await fixture.bridge.setGuestProjectKeys(Self.movedKeys)
        await fixture.host.requestGuestProjectKeysRefresh()

        // Both guests are told, from one read.
        #expect(await Self.next(one, where: Self.listWithout(GuestMeshFixture.grantedSession)) != nil)
        #expect(await Self.next(two, where: Self.listWithout(GuestMeshFixture.grantedSession)) != nil)
        #expect(await Self.steadyCalls(fixture.bridge) == before + 1)

        await one.client.disconnect()
        await two.client.disconnect()
        await fixture.host.stop()
    }

    /// With no guest connected the host reads nothing, however many intervals pass; a member does not count.
    @Test func withNoGuestConnectedTheHostReadsNothing() async throws {
        let fixture = try await Self.fixture(interval: .milliseconds(50))
        try await Task.sleep(for: .milliseconds(400))
        #expect(await fixture.bridge.guestProjectKeysCalls == 0)

        let member = DeviceIdentity()
        await fixture.pinMember(member)
        let connection = await fixture.connect(member)
        _ = try #require(connection.welcome)
        #expect(await Self.listSessions(connection).count == GuestMeshFixture.sessions.count)
        try await Task.sleep(for: .milliseconds(400))
        #expect(await fixture.bridge.guestProjectKeysCalls == 0)
        await connection.client.disconnect()

        // A guest makes it read again: its own first request, then the host's task every interval.
        let guest = DeviceIdentity()
        try await fixture.pinGuest(guest, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        let guestConnection = await fixture.connect(guest, kind: .headless)
        _ = try #require(guestConnection.welcome)
        #expect(await Self.listSessions(guestConnection) == [GuestMeshFixture.grantedSession])
        let reads = await poll { () -> [Int] in
            let calls = await fixture.bridge.guestProjectKeysCalls
            return calls >= 3 ? [calls] : []
        }
        #expect(!reads.isEmpty)
        await guestConnection.client.disconnect()
        await fixture.host.stop()
    }

    // MARK: Never on the fan-out path

    /// The bridge is not asked for keys by a broadcast: a hundred `sessionUpdated` fan-outs (visible and unknown sessions)
    /// leave the counter where it was.
    @Test func noBroadcastReadsTheKeys() async throws {
        let fixture = try await Self.fixture(interval: .seconds(3600))
        let guest = DeviceIdentity()
        try await fixture.pinGuest(guest, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        let connection = await fixture.connect(guest, kind: .headless)
        _ = try #require(connection.welcome)
        #expect(await Self.listSessions(connection) == [GuestMeshFixture.grantedSession])
        let before = await Self.steadyCalls(fixture.bridge)

        let visible = GuestMeshFixture.sessions[0]
        let unkeyed = GuestMeshFixture.sessions[2]
        for _ in 0..<100 { await fixture.bridge.push(.sessionUpdated(visible)) }
        for _ in 0..<20 { await fixture.bridge.push(.sessionUpdated(unkeyed)) }
        await fixture.bridge.push(.dashboard(.empty))
        // The dashboard is the last broadcast, so everything before it has been fanned out.
        #expect(await Self.next(connection, where: Self.isDashboard) != nil)
        #expect(await connection.recorder.hasBuffered {
            if case .sessionUpdated = $0 { return true } else { return false }
        })
        #expect(await fixture.bridge.guestProjectKeysCalls == before)

        await connection.client.disconnect()
        await fixture.host.stop()
    }

    /// A dashboard whose project set changed asks the host's task for a re-read (never reads inline); the new keys are
    /// applied once it lands.
    @Test func aChangedProjectSetAsksTheHostTaskForOneRead() async throws {
        let fixture = try await Self.fixture(interval: .seconds(3600))
        let guest = DeviceIdentity()
        try await fixture.pinGuest(guest, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        let connection = await fixture.connect(guest, kind: .headless)
        _ = try #require(connection.welcome)
        #expect(await Self.listSessions(connection) == [GuestMeshFixture.grantedSession])
        // A first dashboard sets the baseline project set; it asks for nothing.
        await fixture.bridge.push(.dashboard(GuestMeshFixture.dashboard))
        #expect(await Self.next(connection, where: Self.isDashboard) != nil)
        let before = await Self.steadyCalls(fixture.bridge)

        await fixture.bridge.setGuestProjectKeys(Self.movedKeys)
        await fixture.bridge.push(.dashboard(.empty))
        #expect(await Self.next(connection, where: Self.isDashboard) != nil)

        // The re-read happens in the host's task and drops the session from the guest's view.
        #expect(await Self.next(connection, where: Self.listWithout(GuestMeshFixture.grantedSession)) != nil)
        #expect(await Self.steadyCalls(fixture.bridge) == before + 1)

        await connection.client.disconnect()
        await fixture.host.stop()
    }

    // MARK: A session leaving the view brings a list

    /// A session moved to another device leaves the guest's view through the `.sessionUpdated` arm; the guest is sent a
    /// list without it (it used to be told nothing).
    @Test func aSessionMovedToAnotherDeviceBringsAFilteredList() async throws {
        let fixture = try await Self.fixture(interval: .seconds(3600))
        let guest = DeviceIdentity()
        try await fixture.pinGuest(guest, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        let connection = await fixture.connect(guest, kind: .headless)
        _ = try #require(connection.welcome)
        #expect(await Self.listSessions(connection) == [GuestMeshFixture.grantedSession])
        #expect(await Self.subscribe(connection, to: GuestMeshFixture.grantedSession))

        let original = GuestMeshFixture.sessions[0]
        let moved = WireSessionSummary(
            sessionID: original.sessionID, projectID: original.projectID, projectName: original.projectName,
            backend: .claudeCode, status: .running, title: original.title, branch: original.branch,
            lastSeq: original.lastSeq, diffStat: nil, updatedAt: original.updatedAt,
            movedTo: MovedDestination(deviceID: "other-mac", deviceName: "Other Mac"))
        // The host's own list now carries the move, as a real host's does.
        await fixture.bridge.setSessions(
            [moved] + GuestMeshFixture.sessions.filter { $0.sessionID != original.sessionID })
        await fixture.bridge.push(.sessionUpdated(moved))

        let list = try #require(await Self.next(
            connection, where: Self.listWithout(GuestMeshFixture.grantedSession)))
        guard case .sessionList(let sessions) = list else { return }
        #expect(sessions.isEmpty)
        let short = GuestMeshFixture.short(guest.hostID)
        let v13 = await poll {
            GuestMeshFixture.logLines("mesh: guest \(short) sent a filtered session list: 1 session(s) left its view")
        }
        #expect(v13.count == 1)
        // The moved session is not announced to the guest as an update.
        #expect(!(await connection.recorder.hasBuffered {
            if case .sessionUpdated(let summary) = $0 { return summary.movedTo != nil }
            return false
        }))

        await connection.client.disconnect()
        await fixture.host.stop()
    }

    // MARK: M1: a key change owes the dashboard whether or not a stale period ended

    /// A guest holds project P (no session of it is visible to the guest, so nothing is dropped from its list); P's key
    /// changes to one its grant does not cover; the host's read (not a project-set change, so the connection is not stale)
    /// finds it. The guest is sent a dashboard without P and without P's todos: before, nothing followed.
    @Test func aKeyChangeWithNoVisibleSessionStillSendsTheGuestADashboardWithoutTheProject() async throws {
        let fixture = try await Self.fixture(interval: .seconds(3600))
        // No session of the granted project is in the host's list, so the guest sees none.
        await fixture.bridge.setSessions(
            GuestMeshFixture.sessions.filter { $0.projectID != GuestMeshFixture.grantedProject })
        let guest = DeviceIdentity()
        try await fixture.pinGuest(guest, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        let connection = await fixture.connect(guest, kind: .headless)
        _ = try #require(connection.welcome)
        #expect(await Self.listSessions(connection).isEmpty)
        // Its dashboard holds the granted project, its todo, and the repo key it is granted by.
        await fixture.bridge.push(.dashboard(GuestMeshFixture.dashboard))
        let first = try #require(await Self.next(connection, where: Self.isDashboard))
        guard case .dashboard(let before) = first else { return }
        #expect(before.projects.map(\.id.rawValue) == [GuestMeshFixture.grantedProject])
        #expect(before.projects.first?.repoKey == GuestMeshFixture.grantedKey)
        #expect(before.todos.map(\.id.rawValue) == ["todo-granted"])

        await fixture.bridge.setGuestProjectKeys(Self.movedKeys)
        await fixture.host.requestGuestProjectKeysRefresh()

        let afterEvent = try #require(await Self.next(connection, where: Self.isDashboard))
        guard case .dashboard(let after) = afterEvent else { return }
        #expect(after.projects.isEmpty)
        #expect(after.todos.isEmpty)
        // The list is re-sent too (it is the one path that rebuilds what the guest may see).
        #expect(await Self.next(connection, where: Self.isSessionList) != nil)

        await connection.client.disconnect()
        await fixture.host.stop()
    }

    // MARK: M2, M3: the generation fence

    /// Two guest connections. The host's read began before a project-set change and ends after it: the project-scoped guest
    /// stays stale (nothing key-dependent is sent to it) through that read and through the pass's next read, held at the gate,
    /// and is caught up only when a read that started after the change is applied. The all-projects guest is never held.
    @Test func aReadThatStartedBeforeAProjectSetChangeNeverEndsTheStaleMark() async throws {
        let guests = try await Self.twoGuests()
        let fixture = guests.fixture
        // Reads answer the keys served when they were called: the one held below is a read that predates the change.
        await fixture.bridge.setGuestProjectKeysAnswerAtCall(true)
        await fixture.bridge.holdGuestProjectKeys()
        let calls = await fixture.bridge.guestProjectKeysCalls
        await fixture.host.requestGuestProjectKeysRefresh()
        #expect(await Self.readHeldAtGate(fixture.bridge, call: calls + 1))

        // After that read began, the keys change and so does the project set.
        await fixture.bridge.setGuestProjectKeys(Self.movedKeys)
        await fixture.bridge.push(.dashboard(.empty))
        #expect(await Self.fanOutReached(guests))
        let short = GuestMeshFixture.short(guests.scopedDeviceID)
        let held = await poll {
            GuestMeshFixture.logLines("mesh: guest \(short) view held until its project keys are re-read")
        }
        #expect(held.count == 1)

        // The old read ends and is handed to both guests. The pass runs again at once (a request came in after that read
        // began) and the next read waits at the gate.
        await fixture.bridge.releaseOneGuestProjectKeys()
        #expect(await Self.readHeldAtGate(fixture.bridge, call: calls + 2))
        // The scoped guest was not released by keys read before its project set changed.
        try await Task.sleep(for: .milliseconds(300))
        #expect(!(await guests.scoped.recorder.hasBuffered(Self.dependsOnKeys)),
                "keys read before the project set changed ended the stale mark")

        // The read that started after the change lands: now the guest is caught up with exactly its grant.
        await fixture.bridge.releaseGuestProjectKeys()
        let list = try #require(await Self.next(
            guests.scoped, where: Self.listWithout(GuestMeshFixture.grantedSession)))
        guard case .sessionList(let sessions) = list else { return }
        #expect(sessions.isEmpty)
        #expect(await Self.next(guests.scoped, where: Self.dashboardWhere { $0.projects.isEmpty }) != nil)
        // The other guest took both reads and is told what changed for it: the key its project now carries.
        #expect(await Self.next(guests.open, where: Self.dashboardNaming(repoKey: "project.granted-moved")) != nil)

        await Self.disconnect(guests)
    }

    /// Project-set changes that arrive faster than reads complete neither discard a read nor hold a guest beyond the first
    /// read that starts after the last change. While the read that started after the last change is still held, the
    /// all-projects guest has already been brought up to date by the earlier one, and the scoped guest has not been shown
    /// anything. Two reads in all.
    @Test func projectSetChangesThatKeepComingDoNotDiscardReadsOrStarveGuests() async throws {
        let guests = try await Self.twoGuests()
        let fixture = guests.fixture
        await fixture.bridge.holdGuestProjectKeys()
        let calls = await fixture.bridge.guestProjectKeysCalls
        await fixture.host.requestGuestProjectKeysRefresh()
        #expect(await Self.readHeldAtGate(fixture.bridge, call: calls + 1))

        // Four project-set changes while that read is in flight, the keys changed too.
        await fixture.bridge.setGuestProjectKeys(Self.movedKeys)
        for index in 0..<4 {
            await fixture.bridge.push(.dashboard(index.isMultiple(of: 2) ? .empty : GuestMeshFixture.dashboard))
        }
        #expect(await Self.fanOutReached(guests))

        // The first read ends (it started before the changes: it does not release the scoped guest). Before, the whole pass
        // was thrown away here for every guest.
        await fixture.bridge.releaseOneGuestProjectKeys()
        #expect(await Self.readHeldAtGate(fixture.bridge, call: calls + 2))
        // The all-projects guest got the periodic update from the first read although requests kept coming.
        #expect(await Self.next(guests.open, where: Self.dashboardNaming(repoKey: "project.granted-moved")) != nil)
        try await Task.sleep(for: .milliseconds(300))
        #expect(!(await guests.scoped.recorder.hasBuffered(Self.dependsOnKeys)))

        // The second read started after the last change: it catches the scoped guest up.
        await fixture.bridge.releaseGuestProjectKeys()
        let list = try #require(await Self.next(
            guests.scoped, where: Self.listWithout(GuestMeshFixture.grantedSession)))
        guard case .sessionList(let sessions) = list else { return }
        #expect(sessions.isEmpty)
        #expect(await Self.next(guests.scoped, where: Self.dashboardWhere { $0.projects.isEmpty }) != nil)
        // No third read was needed.
        #expect(await Self.steadyCalls(fixture.bridge) == calls + 2)

        await Self.disconnect(guests)
    }

    // MARK: M5: V9

    /// One V9 line per pass, naming the guest connections it reached and the sessions dropped from all of them.
    @Test func oneV9LinePerPassNamesTheGuestConnectionsItReached() async throws {
        let fixture = try await Self.fixture(interval: .seconds(3600))
        await fixture.bridge.setGuestProjectKeys(Self.padded(GuestMeshFixture.projectKeys, to: 4))
        let first = DeviceIdentity()
        let second = DeviceIdentity()
        try await fixture.pinGuest(first, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        try await fixture.pinGuest(second, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        let one = await fixture.connect(first, kind: .headless)
        let two = await fixture.connect(second, kind: .headless)
        _ = try #require(one.welcome)
        _ = try #require(two.welcome)
        #expect(await Self.listSessions(one) == [GuestMeshFixture.grantedSession])
        #expect(await Self.listSessions(two) == [GuestMeshFixture.grantedSession])

        await fixture.bridge.setGuestProjectKeys(Self.padded(Self.movedKeys, to: 4))
        await fixture.host.requestGuestProjectKeysRefresh()
        #expect(await Self.next(one, where: Self.listWithout(GuestMeshFixture.grantedSession)) != nil)
        #expect(await Self.next(two, where: Self.listWithout(GuestMeshFixture.grantedSession)) != nil)

        let line = await poll {
            GuestMeshFixture.logLines(
                "mesh: project keys re-read for 2 guest connection(s): 4 to 4 key(s); 2 visible session(s) dropped")
        }
        #expect(line.count == 1)
        // Not one per connection.
        #expect(GuestMeshFixture.logLines("for 1 guest connection(s): 4 to 4 key(s)").isEmpty)

        await one.client.disconnect()
        await two.client.disconnect()
        await fixture.host.stop()
    }

    /// A rename alone is not a change: the pass logs no V9, sends the guest nothing and keeps its hidden set (a mirrored
    /// session looked up once is not looked up again). A later real change still logs its one line.
    @Test func aRenameAloneLogsNothingAndKeepsTheHiddenSet() async throws {
        let fixture = try await Self.fixture(interval: .seconds(3600))
        let keys = Self.padded(GuestMeshFixture.projectKeys, to: 5)
        await fixture.bridge.setGuestProjectKeys(keys)
        let guest = DeviceIdentity()
        try await fixture.pinGuest(guest, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        let connection = await fixture.connect(guest, kind: .headless)
        _ = try #require(connection.welcome)
        #expect(await Self.listSessions(connection) == [GuestMeshFixture.grantedSession])

        // A mirrored session (granted project, not in the host's own list): one lookup, then it is hidden.
        let mirrored = GuestMeshFixture.summary(
            SessionID(rawValue: "session-mirrored"), project: GuestMeshFixture.grantedProject)
        let summariesBefore = await fixture.bridge.sessionSummariesCalls
        await fixture.bridge.push(.sessionUpdated(mirrored))
        let looked = await poll {
            await fixture.bridge.sessionSummariesCalls > summariesBefore ? [true] : []
        }
        #expect(!looked.isEmpty)
        let summariesAfterLookup = await Self.steadySummaries(fixture.bridge)

        // The same keys under other names.
        let renamed = keys.map { GuestProjectKey(key: $0.key, projectID: $0.projectID, name: "\($0.name) (renamed)") }
        await fixture.bridge.setGuestProjectKeys(renamed)
        let readsBefore = await fixture.bridge.guestProjectKeysCalls
        await fixture.host.requestGuestProjectKeysRefresh()
        let read = await poll { await fixture.bridge.guestProjectKeysCalls > readsBefore ? [true] : [] }
        #expect(!read.isEmpty)
        _ = await Self.steadyCalls(fixture.bridge)
        // A broadcast after the pass: it reaches the guest, so the pass has been through its handler; the hidden session is
        // not looked up again, and nothing else was sent (no list, no dashboard).
        let visible = GuestMeshFixture.sessions[0]
        await fixture.bridge.push(.sessionUpdated(mirrored))
        await fixture.bridge.push(.sessionUpdated(visible))
        let reached = await Self.next(connection) {
            if case .sessionUpdated(let summary) = $0 { return summary.sessionID == visible.sessionID }
            return false
        }
        #expect(reached != nil)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await fixture.bridge.sessionSummariesCalls == summariesAfterLookup)
        #expect(!(await connection.recorder.hasBuffered(Self.isDashboard)))
        #expect(!(await connection.recorder.hasBuffered(Self.isSessionList)))
        #expect(GuestMeshFixture.logLines(
            "mesh: project keys re-read for 1 guest connection(s): 5 to 5 key(s); 0 visible session(s) dropped").isEmpty)

        // A real change logs once.
        await fixture.bridge.setGuestProjectKeys(Self.padded(Self.movedKeys, to: 5))
        await fixture.host.requestGuestProjectKeysRefresh()
        #expect(await Self.next(connection, where: Self.listWithout(GuestMeshFixture.grantedSession)) != nil)
        let line = await poll {
            GuestMeshFixture.logLines(
                "mesh: project keys re-read for 1 guest connection(s): 5 to 5 key(s); 1 visible session(s) dropped")
        }
        #expect(line.count == 1)

        await connection.client.disconnect()
        await fixture.host.stop()
    }

    /// Reads the bridge's `sessionSummaries()` counter until it has not moved for 250 ms (bounded), and returns it.
    private static func steadySummaries(_ bridge: FakeSyncBridge) async -> Int {
        var last = await bridge.sessionSummariesCalls
        var stableSince = ContinuousClock.now
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
            let now = await bridge.sessionSummariesCalls
            if now != last {
                last = now
                stableSince = ContinuousClock.now
            } else if ContinuousClock.now - stableSince >= .milliseconds(250) {
                break
            }
        }
        return last
    }
}
