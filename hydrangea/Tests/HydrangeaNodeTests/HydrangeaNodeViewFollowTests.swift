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
    @Test("two readers of one session share one subscription and its events")
    func twoReadersOneSubscription() async throws {
        let follow = await FollowHarness.make()
        let first = try await follow.open("s-1", snapshotEvents: events("s-1", 1...3), cursor: 3)
        #expect(first.events.map(\.seq) == [1, 2, 3])
        #expect(first.next == 3)
        #expect(first.ended == nil)

        let second = try await follow.read("s-1", holder: otherReader, after: nil)
        #expect(second.events.map(\.seq) == [1, 2, 3])
        #expect(follow.client.remoteSessionOpens.count == 1)

        // Both parked on the same follow; one batch from the host reaches both.
        let a = Task { try await follow.read("s-1", holder: reader, after: 3, wait: .seconds(10)) }
        let b = Task { try await follow.read("s-1", holder: otherReader, after: 3, wait: .seconds(10)) }
        #expect(await follow.waitParked("s-1", 2))
        follow.client.yieldRemoteSession(.events(events("s-1", 4...5)), session: session("s-1"), on: host)
        let (pageA, elapsedA) = await viewTestTimed { try? await a.value }
        let pageB = try await b.value
        #expect(elapsedA < .seconds(9))
        expectEqual(pageA?.events.map(\.seq), [4, 5])
        #expect(pageB.events.map(\.seq) == [4, 5])
        #expect(follow.client.remoteSessionOpens.count == 1)
        #expect(follow.client.closeAllRemoteSessionsCalls == 0)
        await follow.stop()
    }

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

    @Test("a reader older than the buffer's start is filled by one fetchTranscript")
    func gapFilledByOneFetch() async throws {
        let follow = await FollowHarness.make(limits: HydrangeaNodeViewLimits(followBufferEvents: 3))
        follow.client.scriptTranscriptFetch { id, afterSeq, _ in
            let chunk = TranscriptChunk(
                requestID: "r", sessionID: id, batchIndex: 0,
                events: ((afterSeq + 1)...8).map { viewTestEvent(id.rawValue, seq: $0) })
            return [.chunk(chunk), .complete(TranscriptFetchComplete(requestID: "r", sessionID: id, throughSeq: 8))]
        }
        _ = try await follow.open("s-1", snapshotEvents: events("s-1", 1...3), cursor: 3)
        follow.client.yieldRemoteSession(.events(events("s-1", 4...8)), session: session("s-1"), on: host)
        #expect(await follow.waitForHead("s-1", 8))

        let page = try await follow.read("s-1", after: 2, limit: 3)
        #expect(page.events.map(\.seq) == [3, 4, 5])
        #expect(page.next == 5)
        #expect(!page.missed)
        #expect(follow.client.transcriptFetches.count == 1)
        expectEqual(follow.client.transcriptFetches.first?.afterSeq, 2)
        // Inside the buffer again: no second fetch.
        let rest = try await follow.read("s-1", after: 5, limit: 10)
        #expect(rest.events.map(\.seq) == [6, 7, 8])
        #expect(follow.client.transcriptFetches.count == 1)
        await follow.stop()
    }

    @Test("a slow reader past the byte budget is told what it missed when the host holds nothing older")
    func slowReaderHitsBufferLimits() async throws {
        let one = (try? JSONEncoder().encode(viewTestEvent("s-1", seq: 1)).count) ?? 100
        let follow = await FollowHarness.make(limits: HydrangeaNodeViewLimits(followBufferBytes: one * 2))
        follow.client.scriptTranscriptFetch { id, _, _ in
            [.unavailable(TranscriptUnavailable(requestID: "r", sessionID: id, reason: .notHeld))]
        }
        _ = try await follow.open("s-1", snapshotEvents: events("s-1", 1...2), cursor: 2)
        follow.client.yieldRemoteSession(.events(events("s-1", 3...10)), session: session("s-1"), on: host)
        #expect(await follow.waitForHead("s-1", 10))
        let page = try await follow.read("s-1", after: 1, limit: 10)
        #expect(page.missed)
        #expect(page.events.first.map(\.seq) ?? 0 >= 9)
        #expect(page.next == 10)
        await follow.stop()
    }

    @Test("a host without canSyncTranscripts answers unsupported for a gap")
    func gapWithoutTranscriptSupport() async throws {
        let follow = await FollowHarness.make(transcripts: false, limits: HydrangeaNodeViewLimits(followBufferEvents: 2))
        _ = try await follow.open("s-1", snapshotEvents: events("s-1", 1...2), cursor: 2)
        follow.client.yieldRemoteSession(.events(events("s-1", 3...6)), session: session("s-1"), on: host)
        #expect(await follow.waitForHead("s-1", 6))
        let error = await viewTestError { try await follow.read("s-1", after: 1) }
        expectEqual(error, .unsupported(host))
        #expect(follow.client.transcriptFetches.isEmpty)
        let hosts = await follow.view.hosts(scope: .everything, maxBytes: nil)
        expectEqual(hosts.hosts.first?.servesTranscripts, false)
        await follow.stop()
    }

    @Test("the stream's disconnected ends the follow for a parked reader; later reads answer hostNotConnected")
    func disconnectMidFollow() async throws {
        let follow = await FollowHarness.make()
        _ = try await follow.open("s-1", snapshotEvents: events("s-1", 1...3), cursor: 3)
        let parked = Task { try await follow.read("s-1", after: 3, wait: .seconds(10)) }
        #expect(await follow.waitParked("s-1"))
        follow.client.disconnectRemoteSessions(on: host)
        let (page, elapsed) = await viewTestTimed { try? await parked.value }
        #expect(elapsed < .seconds(9))
        expectEqual(page?.ended, .disconnected)
        expectEqual(page?.events.isEmpty, true)

        await follow.publish(sessions: ["s-1"], connected: false)
        let error = await viewTestError { try await follow.read("s-1", after: 3) }
        expectEqual(error, .hostNotConnected(host))
        // The sessions it held leave the view at once.
        let answer = await follow.view.sessions(scope: .everything, project: nil, after: nil, wait: nil, page: .init())
        #expect(answer.hosts.flatMap(\.sessions).isEmpty)
        #expect(follow.client.closeAllRemoteSessionsCalls == 0)
        await follow.stop()
    }

    @Test("a revert ends the follow with reverted and unsubscribes that key")
    func revertEndsFollow() async throws {
        let follow = await FollowHarness.make()
        _ = try await follow.open("s-1", snapshotEvents: events("s-1", 1...3), cursor: 3)
        let parked = Task { try await follow.read("s-1", after: 3, wait: .seconds(10)) }
        #expect(await follow.waitParked("s-1"))
        follow.client.yieldRemoteSession(.reverted(throughSeq: 1), session: session("s-1"), on: host)
        let page = try await parked.value
        #expect(page.ended == .reverted)
        #expect(await viewTestEventually {
            follow.client.remoteSessionCloses == [.init(deviceID: host, sessionID: session("s-1"))]
        })
        #expect(follow.client.closeAllRemoteSessionsCalls == 0)
        await follow.stop()
    }

    @Test("a grant narrowed while a follow is open: the list without the session ends it refused")
    func narrowedListEndsFollowRefused() async throws {
        let follow = await FollowHarness.make(sessions: ["s-1", "s-2"])
        _ = try await follow.open("s-1", snapshotEvents: events("s-1", 1...3), cursor: 3)
        _ = try await follow.open("s-2", snapshotEvents: events("s-2", 1...1), cursor: 1)
        let parked = Task { try await follow.read("s-1", after: 3, wait: .seconds(10)) }
        #expect(await follow.waitParked("s-1"))
        // The Mac's filtered list resend: s-1 left this node's view.
        await follow.publish(sessions: ["s-2"])
        let page = try await parked.value
        #expect(page.ended == .refused)
        #expect(page.events.isEmpty)
        #expect(await viewTestEventually {
            follow.client.remoteSessionCloses == [.init(deviceID: host, sessionID: session("s-1"))]
        })
        let error = await viewTestError { try await follow.read("s-1", after: nil) }
        expectEqual(error, .outOfScope)
        // The other follow is untouched.
        let other = try await follow.read("s-2", after: nil)
        #expect(other.ended == nil)
        #expect(other.events.map(\.seq) == [1])
        #expect(follow.client.closeAllRemoteSessionsCalls == 0)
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

    @Test("a session not in the host's list answers outOfScope and opens nothing")
    func notListedOpensNothing() async {
        let follow = await FollowHarness.make()
        let error = await viewTestError { try await follow.read("not-listed", after: nil) }
        expectEqual(error, .outOfScope)
        #expect(follow.client.remoteSessionOpens.isEmpty)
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

    @Test("nine one-shot reads in a row all succeed; a read that returned no longer counts toward its holder's cap")
    func oneShotReadsDoNotHoldSlots() async throws {
        let ids = (1...9).map { String(format: "s-%02d", $0) }
        let follow = await FollowHarness.make(sessions: ids)
        for id in ids {
            let page = try await follow.open(id, holder: reader, snapshotEvents: events(id, 1...1), cursor: 1)
            #expect(page.events.map(\.seq) == [1])
        }
        #expect(await follow.view.countedFollows(of: reader) == 0)
        // The follows live on until idle, so the next read of each is served from its buffer without a new open.
        let again = try await follow.read(ids[0], holder: reader, after: nil)
        #expect(again.events.map(\.seq) == [1])
        #expect(follow.client.remoteSessionOpens.count == 9)
        await follow.stop()
    }

    @Test("at the node cap, a follow no holder counts on is closed to make room")
    func nodeCapClosesAnUncountedFollow() async throws {
        let ids = (1...3).map { String(format: "s-%02d", $0) }
        let follow = await FollowHarness.make(sessions: ids, limits: HydrangeaNodeViewLimits(maxFollows: 2))
        _ = try await follow.open(ids[0], holder: reader)
        _ = try await follow.open(ids[1], holder: otherReader)
        try await follow.becomeFollower(ids[1], holder: otherReader, at: 0)
        // s-01 was read once and returned: nobody counts on it, so the third follow takes its slot.
        _ = try await follow.open(ids[2], holder: reader)
        #expect(follow.client.remoteSessionCloses == [.init(deviceID: host, sessionID: session(ids[0]))])
        #expect(follow.client.remoteSessionOpens.count == 3)
        #expect(follow.client.closeAllRemoteSessionsCalls == 0)
        await follow.stop()
    }

    @Test("releaseHolder frees the holder's cap share at once, ends its parked read as disconnected, and closes follows left without a reader")
    func releaseHolderFreesSlots() async throws {
        let follow = await FollowHarness.make(
            sessions: ["s-1", "s-2", "s-3"], limits: HydrangeaNodeViewLimits(maxFollowsPerHolder: 2))
        _ = try await follow.open("s-1", snapshotEvents: events("s-1", 1...1), cursor: 1)
        _ = try await follow.open("s-2", snapshotEvents: events("s-2", 1...1), cursor: 1)
        try await follow.becomeFollower("s-2", holder: reader, at: 1)
        let parked = Task { try await follow.read("s-1", after: 1, wait: .seconds(30)) }
        #expect(await follow.waitParked("s-1"))
        // A parked reader counts, and so does one that parked before.
        #expect(await follow.view.countedFollows(of: reader) == 2)
        let busy = await viewTestError { try await follow.read("s-3", after: nil) }
        expectEqual(busy, .busy)

        let (page, elapsed) = await viewTestTimed { () -> HydrangeaNodeViewTranscriptPage? in
            await follow.view.releaseHolder(reader)
            return try? await parked.value
        }
        #expect(elapsed < .seconds(10))
        expectEqual(page?.ended, .disconnected)
        expectEqual(page?.events.isEmpty, true)
        #expect(await follow.view.countedFollows(of: reader) == 0)
        #expect(await viewTestEventually {
            Set(follow.client.remoteSessionCloses.map(\.sessionID.rawValue)) == ["s-1", "s-2"]
        })
        #expect(follow.client.closeAllRemoteSessionsCalls == 0)

        // Its share is free: the same holder opens a follow at once.
        let third = try await follow.open("s-3", snapshotEvents: events("s-3", 1...2), cursor: 2)
        #expect(third.events.map(\.seq) == [1, 2])
        await follow.stop()
    }

    @Test("a hole in a kept subscription is filled by one fetch for a reader before it; never a page with a silent hole")
    func holeFilledByOneFetch() async throws {
        let follow = await FollowHarness.make()
        follow.client.scriptTranscriptFetch { id, afterSeq, _ in
            let chunk = TranscriptChunk(
                requestID: "r", sessionID: id, batchIndex: 0,
                events: ((afterSeq + 1)...7).map { viewTestEvent(id.rawValue, seq: $0) })
            return [.chunk(chunk), .complete(TranscriptFetchComplete(requestID: "r", sessionID: id, throughSeq: 7))]
        }
        _ = try await follow.open("s-1", snapshotEvents: events("s-1", 1...3), cursor: 3)
        let parked = Task { try await follow.read("s-1", after: 3, wait: .seconds(10)) }
        #expect(await follow.waitParked("s-1"))
        // The Mac withheld 4 and 5 (stale project keys), kept the subscription, and sends 6 and 7.
        #expect(follow.client.yieldRemoteSessionEvents(events("s-1", 6...7), session: session("s-1"), on: host))
        let page = try await parked.value
        #expect(page.events.map(\.seq) == [4, 5, 6, 7])
        #expect(!page.missed)
        #expect(page.next == 7)
        #expect(follow.client.transcriptFetches.count == 1)
        expectEqual(follow.client.transcriptFetches.first?.afterSeq, 3)

        // A reader positioned at the head keeps reading live events contiguously after the hole.
        follow.client.yieldRemoteSessionEvents(events("s-1", 8...8), session: session("s-1"), on: host)
        #expect(await follow.waitForHead("s-1", 8))
        let next = try await follow.read("s-1", after: 7)
        #expect(next.events.map(\.seq) == [8])
        #expect(!next.missed)
        #expect(follow.client.transcriptFetches.count == 1)
        await follow.stop()
    }

    @Test("a hole the host cannot fill is reported as missed, never served as a contiguous page")
    func holeNotFillableIsMissed() async throws {
        let follow = await FollowHarness.make()
        follow.client.scriptTranscriptFetch { id, _, _ in
            [.unavailable(TranscriptUnavailable(requestID: "r", sessionID: id, reason: .notHeld))]
        }
        _ = try await follow.open("s-1", snapshotEvents: events("s-1", 1...3), cursor: 3)
        follow.client.yieldRemoteSessionEvents(events("s-1", 6...7), session: session("s-1"), on: host)
        #expect(await follow.waitForHead("s-1", 7))
        let page = try await follow.read("s-1", after: 3)
        #expect(page.missed)
        #expect(page.events.map(\.seq) == [6, 7])
        #expect(page.next == 7)
        await follow.stop()
    }

    @Test("a reader arriving while an idle follow closes gets a new working follow: one close and one new open on the host")
    func readerDuringIdleCloseGetsNewFollow() async throws {
        let follow = await FollowHarness.make(limits: HydrangeaNodeViewLimits(followIdle: .milliseconds(500)))
        _ = try await follow.open("s-1", snapshotEvents: events("s-1", 1...2), cursor: 2)
        follow.client.holdRemoteSessionCloses()
        #expect(await viewTestEventually(timeout: .seconds(10)) { follow.client.remoteSessionCloses.count == 1 })

        let view = follow.view
        let late = Task { try await follow.read("s-1", after: nil) }
        #expect(await viewTestEventually { await view.waitingForClose == 1 })
        #expect(follow.client.remoteSessionOpens.count == 1)
        follow.client.releaseRemoteSessionCloses()

        #expect(await viewTestEventually {
            follow.client.remoteSessionOpens.count == 2 && follow.client.remoteSessionIsOpen(session("s-1"), on: host)
        })
        follow.client.yieldRemoteSession(
            .snapshot(snapshot("s-1", events: events("s-1", 1...3), cursor: 3)), session: session("s-1"), on: host)
        let page = try await late.value
        #expect(page.ended == nil)
        #expect(page.events.map(\.seq) == [1, 2, 3])
        #expect(follow.client.remoteSessionCloses == [.init(deviceID: host, sessionID: session("s-1"))])
        #expect(follow.client.remoteSessionOpens.count == 2)
        #expect(follow.client.closeAllRemoteSessionsCalls == 0)
        await follow.stop()
    }

    @Test("a follow whose host never sends its snapshot answers timedOut, not a cursor of 0")
    func unprimedFollowTimesOut() async {
        let follow = await FollowHarness.make()
        let (error, elapsed) = await viewTestTimed {
            await viewTestError { try await follow.read("s-1", after: nil) }
        }
        expectEqual(error, .timedOut)
        #expect(elapsed < .seconds(9))
        #expect(follow.client.remoteSessionOpens.count == 1)
        #expect(follow.client.transcriptFetches.isEmpty)
        await follow.stop()
    }

    @Test("a snapshot larger than the buffer limits is cut to them")
    func snapshotCutToBufferLimits() async throws {
        let follow = await FollowHarness.make(limits: HydrangeaNodeViewLimits(followBufferEvents: 5))
        _ = try await follow.open("s-1", snapshotEvents: events("s-1", 1...20), cursor: 20)
        let tail = try await follow.read("s-1", after: nil, limit: 100)
        #expect(tail.events.map(\.seq) == Array(16...20))
        #expect(tail.next == 20)

        let one = (try? JSONEncoder().encode(viewTestEvent("s-2", seq: 1)).count) ?? 100
        let bytes = await FollowHarness.make(
            sessions: ["s-2"], limits: HydrangeaNodeViewLimits(followBufferBytes: one * 3))
        _ = try await bytes.open("s-2", snapshotEvents: events("s-2", 1...9), cursor: 9)
        let byteTail = try await bytes.read("s-2", after: nil, limit: 100)
        #expect(byteTail.events.map(\.seq) == [7, 8, 9])
        await bytes.stop()
        await follow.stop()
    }

    @Test("a gap fill is limited in bytes; the next page of the gap is fetched from where it stopped")
    func gapFillByteLimited() async throws {
        let one = (try? JSONEncoder().encode(viewTestEvent("s-1", seq: 1)).count) ?? 100
        let follow = await FollowHarness.make(
            limits: HydrangeaNodeViewLimits(followBufferEvents: 2, followBufferBytes: one * 4))
        follow.client.scriptTranscriptFetch { id, afterSeq, _ in
            let chunk = TranscriptChunk(
                requestID: "r", sessionID: id, batchIndex: 0,
                events: ((afterSeq + 1)...40).map { viewTestEvent(id.rawValue, seq: $0) })
            return [.chunk(chunk), .complete(TranscriptFetchComplete(requestID: "r", sessionID: id, throughSeq: 40))]
        }
        _ = try await follow.open("s-1", snapshotEvents: events("s-1", 1...2), cursor: 2)
        follow.client.yieldRemoteSession(.events(events("s-1", 3...40)), session: session("s-1"), on: host)
        #expect(await follow.waitForHead("s-1", 40))
        // Events 3 to 9 each count `one` bytes, so the fill keeps 3...6 and stops.
        let page = try await follow.read("s-1", after: 2, limit: 100)
        #expect(page.events.map(\.seq) == [3, 4, 5, 6])
        #expect(!page.missed)
        #expect(follow.client.transcriptFetches.count == 1)
        let next = try await follow.read("s-1", after: 6, limit: 100)
        #expect(next.events.first?.seq == 7)
        #expect(!next.missed)
        #expect(follow.client.transcriptFetches.count == 2)
        expectEqual(follow.client.transcriptFetches.last?.afterSeq, 6)
        await follow.stop()
    }

    @Test("two readers needing the same gap cause one fetch")
    func sharedGapFill() async throws {
        let follow = await FollowHarness.make(limits: HydrangeaNodeViewLimits(followBufferEvents: 3))
        follow.client.scriptTranscriptFetch { id, afterSeq, _ in
            let chunk = TranscriptChunk(
                requestID: "r", sessionID: id, batchIndex: 0,
                events: ((afterSeq + 1)...8).map { viewTestEvent(id.rawValue, seq: $0) })
            return [.chunk(chunk), .complete(TranscriptFetchComplete(requestID: "r", sessionID: id, throughSeq: 8))]
        }
        _ = try await follow.open("s-1", snapshotEvents: events("s-1", 1...3), cursor: 3)
        follow.client.yieldRemoteSession(.events(events("s-1", 4...8)), session: session("s-1"), on: host)
        #expect(await follow.waitForHead("s-1", 8))

        follow.client.holdTranscriptFetches()
        let view = follow.view
        let a = Task { try await follow.read("s-1", holder: reader, after: 2, limit: 3) }
        #expect(await viewTestEventually { follow.client.transcriptFetches.count == 1 })
        let b = Task { try await follow.read("s-1", holder: otherReader, after: 2, limit: 3) }
        #expect(await viewTestEventually { await view.gapFillJoins == 1 })
        follow.client.releaseTranscriptFetches()
        let pageA = try await a.value
        let pageB = try await b.value
        #expect(pageA.events.map(\.seq) == [3, 4, 5])
        #expect(pageB.events.map(\.seq) == [3, 4, 5])
        #expect(follow.client.transcriptFetches.count == 1)

        // The kept fill also serves the next page of the gap without asking the host again.
        let c = try await follow.read("s-1", holder: reader, after: 4, limit: 3)
        #expect(c.events.map(\.seq) == [5, 6, 7])
        #expect(follow.client.transcriptFetches.count == 1)
        await follow.stop()
    }

    @Test("an idle follow closes after followIdle with one closeRemoteSession(_:on:), never closeRemoteSession()")
    func idleFollowCloses() async throws {
        let follow = await FollowHarness.make(limits: HydrangeaNodeViewLimits(followIdle: .milliseconds(300)))
        _ = try await follow.open("s-1", snapshotEvents: events("s-1", 1...2), cursor: 2)
        let closed = await viewTestEventually(timeout: .seconds(5)) {
            follow.client.remoteSessionCloses.count == 1
        }
        #expect(closed)
        #expect(follow.client.remoteSessionCloses == [.init(deviceID: host, sessionID: session("s-1"))])
        #expect(follow.client.closeAllRemoteSessionsCalls == 0)
        // The next read opens a fresh subscription.
        _ = try await follow.open("s-1", snapshotEvents: events("s-1", 1...2), cursor: 2)
        #expect(follow.client.remoteSessionOpens.count == 2)
        await follow.stop()
    }

    @Test("stop() ends every follow, wakes parked readers and unsubscribes each key alone")
    func stopEndsFollows() async throws {
        let follow = await FollowHarness.make(sessions: ["s-1", "s-2"])
        _ = try await follow.open("s-1", snapshotEvents: events("s-1", 1...1), cursor: 1)
        _ = try await follow.open("s-2", snapshotEvents: events("s-2", 1...1), cursor: 1)
        let parked = Task { try await follow.read("s-1", after: 1, wait: .seconds(30)) }
        #expect(await follow.waitParked("s-1"))
        await follow.view.stop()
        let (page, elapsed) = await viewTestTimed { try? await parked.value }
        #expect(elapsed < .seconds(10))
        let ended = page?.ended != nil
        #expect(ended)
        #expect(Set(follow.client.remoteSessionCloses.map(\.sessionID.rawValue)) == ["s-1", "s-2"])
        #expect(follow.client.closeAllRemoteSessionsCalls == 0)
        await follow.harness.node.stop()
    }
}
