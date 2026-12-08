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

    /// An all-projects guest (`open`, never stale) and a project-scoped one (`scoped`), each with its key cache primed by a
    /// list and its baseline project set recorded by a first dashboard, which both have received.
    private struct TwoGuests {
        let fixture: GuestMeshFixture
        let open: GuestMeshFixture.Connection
        let scoped: GuestMeshFixture.Connection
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

    // MARK: Never on the fan-out path

    // MARK: A session leaving the view brings a list

    // MARK: M1: a key change owes the dashboard whether or not a stale period ended

    // MARK: M2, M3: the generation fence

    // MARK: M5: V9

}
