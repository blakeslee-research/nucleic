import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
@testable import HydrangeaNode

// Tenancy T4, part V-B (plan §7.2.5): follows and transcripts. The runtime double scripts one live stream per
// (device, session) (`scriptRemoteSessions`), so a test plays the host: it yields the subscription's snapshot, events,
// `.reverted` and `.disconnected`, and reads what the double recorded (opens, per-key closes, close-alls, fetches).
// Fixtures come from HydrangeaNodeViewTests.swift. Every wait is bounded.

private let host = "host-a"
private let reader = HydrangeaNodeViewHolder("control/c-reader-1")
private let otherReader = HydrangeaNodeViewHolder("gateway/connector-2")

private func session(_ id: String) -> SessionID { SessionID(rawValue: id) }

private func snapshot(_ id: String, events: [AgentEvent], cursor: UInt64) -> SessionSnapshot {
    SessionSnapshot(
        summary: viewTestSummary(id, project: "pa", lastSeq: cursor), recentEvents: events, pendingApprovals: [],
        cursor: cursor)
}

private func events(_ id: String, _ seqs: ClosedRange<UInt64>, text: String = "x") -> [AgentEvent] {
    seqs.map { viewTestEvent(id, seq: $0, text: text) }
}

private struct FollowHarness {
    let harness: ViewTestHarness
    let view: HydrangeaNodeView
    var client: NodeTestPeerClientRuntime { harness.client }

    static func make(
        sessions: [String] = ["s-1"], transcripts: Bool = true, limits: HydrangeaNodeViewLimits = .standard
    ) async -> FollowHarness {
        let harness = await ViewTestHarness.make()
        harness.client.scriptRemoteSessions()
        await harness.publish([
            viewTestPresence(
                host, transcripts: transcripts, sessions: sessions.map { viewTestSummary($0, project: "pa") },
                projects: [viewTestProject("pa", repoKey: "repo:a")]),
        ])
        return FollowHarness(harness: harness, view: HydrangeaNodeView(node: harness.node, limits: limits))
    }

    func publish(sessions: [String], connected: Bool = true, transcripts: Bool = true) async {
        await harness.publish([
            viewTestPresence(
                host, connected: connected, transcripts: transcripts,
                sessions: sessions.map { viewTestSummary($0, project: "pa") },
                projects: [viewTestProject("pa", repoKey: "repo:a")]),
        ])
    }

    /// A first read that opens the follow: the host answers the subscription with `snapshotEvents` at `cursor`.
    func open(
        _ id: String, holder: HydrangeaNodeViewHolder = reader, snapshotEvents: [AgentEvent] = [], cursor: UInt64 = 0,
        after: UInt64? = nil, limit: Int = 100, maxBytes: Int = 1 << 20,
        scope: HydrangeaNodeViewScope = .everything
    ) async throws -> HydrangeaNodeViewTranscriptPage {
        let view = self.view
        let task = Task {
            try await view.transcript(
                session(id), on: host, after: after, limit: limit, maxBytes: maxBytes, wait: nil, holder: holder,
                scope: scope)
        }
        let opened = await viewTestEventually { client.remoteSessionIsOpen(session(id), on: host) }
        #expect(opened, "no subscription opened for \(id)")
        client.yieldRemoteSession(.snapshot(snapshot(id, events: snapshotEvents, cursor: cursor)), session: session(id), on: host)
        return try await task.value
    }

    func read(
        _ id: String, holder: HydrangeaNodeViewHolder = reader, after: UInt64?, limit: Int = 100,
        maxBytes: Int = 1 << 20, wait: Duration? = nil, scope: HydrangeaNodeViewScope = .everything
    ) async throws -> HydrangeaNodeViewTranscriptPage {
        try await view.transcript(
            session(id), on: host, after: after, limit: limit, maxBytes: maxBytes, wait: wait, holder: holder,
            scope: scope)
    }

    /// Reads until the follow's buffer reaches `seq` (the pump delivers off the test's task).
    func waitForHead(_ id: String, _ seq: UInt64) async -> Bool {
        await viewTestEventually {
            let page = try? await read(id, after: nil, limit: 1)
            return page?.next == seq
        }
    }

    /// Waits until `count` readers are parked on the follow of `id` (a bounded condition, not a fixed sleep).
    func waitParked(_ id: String, _ count: Int = 1) async -> Bool {
        let view = self.view
        return await viewTestEventually { await view.parkedReaderCount(session(id), on: host) == count }
    }

    /// One long-poll read at the follow's head that parks briefly and returns empty: from then on `holder` counts toward
    /// its cap on this follow until it goes idle or is released.
    func becomeFollower(_ id: String, holder: HydrangeaNodeViewHolder, at head: UInt64) async throws {
        let page = try await read(id, holder: holder, after: head, wait: .milliseconds(20))
        #expect(page.events.isEmpty)
    }

    func stop() async {
        await view.stop()
        await harness.node.stop()
    }
}

@Suite("HydrangeaNode view layer: follows and transcripts")
struct HydrangeaNodeViewFollowTests {
    @Test("limit and maxBytes cut a page and next resumes it exactly")
    func pageCutsResumeExactly() async throws {
        let follow = await FollowHarness.make()
        _ = try await follow.open("s-1", snapshotEvents: events("s-1", 1...6), cursor: 6)
        var after: UInt64 = 0
        var seen: [UInt64] = []
        for _ in 0..<10 where after < 6 {
            let page = try await follow.read("s-1", after: after, limit: 2)
            #expect(page.events.count <= 2)
            seen += page.events.map(\.seq)
            after = page.next
        }
        #expect(seen == [1, 2, 3, 4, 5, 6])

        let one = (try? JSONEncoder().encode(viewTestEvent("s-1", seq: 1)).count) ?? 1
        after = 0
        seen = []
        for _ in 0..<20 where after < 6 {
            let page = try await follow.read("s-1", after: after, limit: 100, maxBytes: one)
            #expect(page.events.count == 1)
            seen += page.events.map(\.seq)
            after = page.next
        }
        #expect(seen == [1, 2, 3, 4, 5, 6])

        // The tail is the newest `limit`, oldest first.
        let tail = try await follow.read("s-1", after: nil, limit: 2)
        #expect(tail.events.map(\.seq) == [5, 6])
        #expect(tail.next == 6)
        await follow.stop()
    }

    @Test("scope is checked on every read: a reader whose scope does not cover the session is refused on a shared follow")
    func scopeCheckedPerRead() async throws {
        let follow = await FollowHarness.make()
        _ = try await follow.open("s-1", snapshotEvents: events("s-1", 1...2), cursor: 2)
        let narrow = HydrangeaNodeViewScope(projectKeys: ["repo:other"])
        let error = await viewTestError { try await follow.read("s-1", holder: otherReader, after: nil, scope: narrow) }
        expectEqual(error, .outOfScope)
        let hostsScope = HydrangeaNodeViewScope(hosts: ["host-b"])
        let hostError = await viewTestError {
            try await follow.read("s-1", holder: otherReader, after: nil, scope: hostsScope)
        }
        expectEqual(hostError, .outOfScope)
        let mine = try await follow.read("s-1", after: nil)
        #expect(mine.events.map(\.seq) == [1, 2])
        await follow.stop()
    }

    @Test("a holder that parked counts: the 9th follow of one holder is busy while another holder still opens one; the 33rd on the node is busy")
    func followCaps() async throws {
        let ids = (1...40).map { String(format: "s-%02d", $0) }
        let follow = await FollowHarness.make(sessions: ids)
        for id in ids.prefix(8) {
            _ = try await follow.open(id, holder: reader)
            try await follow.becomeFollower(id, holder: reader, at: 0)
        }
        #expect(await follow.view.countedFollows(of: reader) == 8)
        let ninth = await viewTestError { try await follow.read(ids[8], holder: reader, after: nil) }
        expectEqual(ninth, .busy)
        _ = try await follow.open(ids[8], holder: otherReader)
        try await follow.becomeFollower(ids[8], holder: otherReader, at: 0)
        // Joining a follow it already counts on never counts twice.
        _ = try await follow.read(ids[0], holder: reader, after: nil)
        #expect(await follow.view.countedFollows(of: reader) == 8)

        // Fill the node to 32 with three more holders (8 + 1 + 8 + 8 + 7), each a follower of what it opened.
        var opened = 9
        var holderIndex = 0
        while opened < 32 {
            let holder = HydrangeaNodeViewHolder("control/c-fill-\(holderIndex)")
            for _ in 0..<8 where opened < 32 {
                _ = try await follow.open(ids[opened], holder: holder)
                try await follow.becomeFollower(ids[opened], holder: holder, at: 0)
                opened += 1
            }
            holderIndex += 1
        }
        #expect(follow.client.remoteSessionOpens.count == 32)
        // Every follow has a holder counting on it, so none is closed to make room.
        let thirtyThird = await viewTestError {
            try await follow.read(ids[32], holder: HydrangeaNodeViewHolder("control/c-new"), after: nil)
        }
        expectEqual(thirtyThird, .busy)
        #expect(follow.client.remoteSessionOpens.count == 32)
        #expect(follow.client.remoteSessionCloses.isEmpty)
        await follow.stop()
    }

}
