import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaProjectionStore

@Suite("Session content store")
struct HydrangeaSessionContentStoreTests {
    private let key = HydrangeaSessionContentKey(
        hostID: "host-1", sessionID: SessionID(rawValue: "s1"))

    @Test("A snapshot opens the key and installs authoritative history")
    func snapshotOpensTheKey() async throws {
        let store = HydrangeaSessionContentStore()
        let connection = HydrangeaProjectionConnectionID()

        #expect(await store.content(for: key) == nil)
        await store.applySnapshot(
            Fixture.snapshot(
                "s1",
                events: [Fixture.event("s1", seq: 1), Fixture.event("s1", seq: 2)],
                cursor: 2,
                toolSummaries: [ToolSummaryLine(toolCallID: "call-1", line: "ran the tests")],
                revertEpoch: 3),
            for: key, connection: connection)

        let content = try #require(await store.content(for: key))
        #expect(content.events.map(\.seq) == [1, 2])
        #expect(content.cursor == 2)
        #expect(content.revertEpoch == 3)
        #expect(content.toolSummaries["call-1"] == "ran the tests")
        #expect(content.historyReady)
        #expect(content.version == 1)
        #expect(await store.openKeys() == [key])
    }

    @Test("Incremental appends fold to the same content as one wholesale snapshot, at every prefix")
    func incrementalFoldMatchesSnapshotFold() async throws {
        let all = (1...40).map { Fixture.event("s1", seq: UInt64($0)) }

        for prefix in 0...all.count {
            let batch = Array(all.prefix(prefix))
            let connection = HydrangeaProjectionConnectionID()

            let wholesale = HydrangeaSessionContentStore()
            await wholesale.applySnapshot(
                Fixture.snapshot("s1", events: batch, cursor: UInt64(prefix)),
                for: key, connection: connection)

            let incremental = HydrangeaSessionContentStore()
            await incremental.applySnapshot(
                Fixture.snapshot("s1"), for: key, connection: connection)
            for event in batch {
                await incremental.appendEvents([event], for: key, connection: connection)
            }

            let left = try #require(await wholesale.content(for: key))
            let right = try #require(await incremental.content(for: key))
            #expect(left.events == right.events)
            #expect(left.cursor == right.cursor)
        }
    }

    @Test("Out-of-order and duplicate deliveries land in seq order exactly once")
    func outOfOrderAndDuplicatesConverge() async throws {
        let store = HydrangeaSessionContentStore()
        let connection = HydrangeaProjectionConnectionID()
        await store.applySnapshot(Fixture.snapshot("s1"), for: key, connection: connection)

        await store.appendEvents(
            [Fixture.event("s1", seq: 3), Fixture.event("s1", seq: 1)],
            for: key, connection: connection)
        await store.appendEvents(
            [Fixture.event("s1", seq: 2), Fixture.event("s1", seq: 3)],
            for: key, connection: connection)

        let content = try #require(await store.content(for: key))
        #expect(content.events.map(\.seq) == [1, 2, 3])
        #expect(content.cursor == 3)
    }

    @Test("A redelivered batch changes nothing and issues no new version")
    func redeliveryIsANoOp() async throws {
        let store = HydrangeaSessionContentStore()
        let connection = HydrangeaProjectionConnectionID()
        await store.applySnapshot(
            Fixture.snapshot("s1", events: [Fixture.event("s1", seq: 1)], cursor: 1),
            for: key, connection: connection)
        let version = try #require(await store.content(for: key)).version

        await store.appendEvents(
            [Fixture.event("s1", seq: 1)], for: key, connection: connection)
        #expect(try #require(await store.content(for: key)).version == version)
    }

    @Test("Residency is bounded to opened keys")
    func residencyIsBounded() async throws {
        let store = HydrangeaSessionContentStore()
        let connection = HydrangeaProjectionConnectionID()
        let unopened = HydrangeaSessionContentKey(
            hostID: "host-1", sessionID: SessionID(rawValue: "never-opened"))

        await store.appendEvents(
            [Fixture.event("never-opened", seq: 1)], for: unopened, connection: connection)
        await store.applyToolSummaries(["c": "l"], for: unopened, connection: connection)
        await store.applyRevert(toEpoch: 1, cursor: 0, for: unopened, connection: connection)
        #expect(await store.content(for: unopened) == nil)
        #expect(await store.openKeys().isEmpty)

        await store.applySnapshot(Fixture.snapshot("s1"), for: key, connection: connection)
        #expect(await store.openKeys() == [key])

        await store.close(key)
        #expect(await store.content(for: key) == nil)
        #expect(await store.openKeys().isEmpty)
    }

    @Test("Retiring a connection clears that host's keys and refuses its late work")
    func retiringAConnectionClearsAndRefuses() async throws {
        let store = HydrangeaSessionContentStore()
        let first = HydrangeaProjectionConnectionID()
        let otherHostKey = HydrangeaSessionContentKey(
            hostID: "host-2", sessionID: SessionID(rawValue: "s1"))
        let otherConnection = HydrangeaProjectionConnectionID()

        await store.applySnapshot(
            Fixture.snapshot("s1", events: [Fixture.event("s1", seq: 1)], cursor: 1),
            for: key, connection: first)
        await store.applySnapshot(
            Fixture.snapshot("s1", events: [Fixture.event("s1", seq: 1)], cursor: 1),
            for: otherHostKey, connection: otherConnection)

        await store.disconnect(hostID: "host-1", connection: first)
        #expect(await store.content(for: key) == nil)
        // Another host's pane is untouched.
        #expect(await store.content(for: otherHostKey) != nil)

        // Late work from the dead generation cannot resurrect the transcript.
        await store.applySnapshot(
            Fixture.snapshot("s1", events: [Fixture.event("s1", seq: 2)], cursor: 2),
            for: key, connection: first)
        #expect(await store.content(for: key) == nil)

        // A fresh generation may reopen it.
        let second = HydrangeaProjectionConnectionID()
        await store.applySnapshot(
            Fixture.snapshot("s1", events: [Fixture.event("s1", seq: 2)], cursor: 2),
            for: key, connection: second)
        #expect(try #require(await store.content(for: key)).events.map(\.seq) == [2])
    }

    @Test("A superseding generation clears the previous one's content")
    func supersedingGenerationClears() async throws {
        let store = HydrangeaSessionContentStore()
        let first = HydrangeaProjectionConnectionID()
        await store.applySnapshot(
            Fixture.snapshot("s1", events: [Fixture.event("s1", seq: 9)], cursor: 9),
            for: key, connection: first)

        let second = HydrangeaProjectionConnectionID()
        await store.applySnapshot(Fixture.snapshot("s1"), for: key, connection: second)
        #expect(try #require(await store.content(for: key)).events.isEmpty)

        // The superseded generation is retired by the act of superseding it.
        await store.appendEvents([Fixture.event("s1", seq: 9)], for: key, connection: first)
        #expect(try #require(await store.content(for: key)).events.isEmpty)

        await store.appendEvents([Fixture.event("s1", seq: 1)], for: key, connection: second)
        #expect(try #require(await store.content(for: key)).events.map(\.seq) == [1])
    }

    @Test("A revert truncates to the new tip and records the epoch")
    func revertTruncates() async throws {
        let store = HydrangeaSessionContentStore()
        let connection = HydrangeaProjectionConnectionID()
        await store.applySnapshot(
            Fixture.snapshot(
                "s1", events: (1...10).map { Fixture.event("s1", seq: UInt64($0)) }, cursor: 10),
            for: key, connection: connection)

        await store.applyRevert(toEpoch: 4, cursor: 6, for: key, connection: connection)

        let content = try #require(await store.content(for: key))
        #expect(content.events.map(\.seq) == [1, 2, 3, 4, 5, 6])
        #expect(content.cursor == 6)
        #expect(content.revertEpoch == 4)

        // Reused seqs under the new epoch are not deduplicated away.
        await store.appendEvents([Fixture.event("s1", seq: 7)], for: key, connection: connection)
        #expect(try #require(await store.content(for: key)).events.map(\.seq).last == 7)
    }

    @Test("Appending onto a 20,000-event transcript costs the batch, not the transcript")
    func appendCostIsProportionalToTheBatch() async throws {
        let store = HydrangeaSessionContentStore()
        let connection = HydrangeaProjectionConnectionID()
        let seeded = (1...20_000).map { Fixture.event("s1", seq: UInt64($0)) }
        await store.applySnapshot(
            Fixture.snapshot("s1", events: seeded, cursor: 20_000),
            for: key, connection: connection)

        let baseline = await store.metrics()
        let batch = (20_001...20_500).map { Fixture.event("s1", seq: UInt64($0)) }
        await store.appendEvents(batch, for: key, connection: connection)
        let afterFirst = await store.metrics()

        // One tail comparison per streamed event: 500 in, 500 examined, zero fallbacks.
        #expect(afterFirst.heldEventsExamined - baseline.heldEventsExamined == 500)
        #expect(afterFirst.eventsInserted - baseline.eventsInserted == 500)
        #expect(afterFirst.outOfOrderMerges == baseline.outOfOrderMerges)

        // A second identical-size batch onto a longer transcript costs exactly the same.
        let next = (20_501...21_000).map { Fixture.event("s1", seq: UInt64($0)) }
        await store.appendEvents(next, for: key, connection: connection)
        let afterSecond = await store.metrics()
        #expect(
            afterSecond.heldEventsExamined - afterFirst.heldEventsExamined
                == afterFirst.heldEventsExamined - baseline.heldEventsExamined)

        let content = try #require(await store.content(for: key))
        #expect(content.events.count == 21_000)
        #expect(content.cursor == 21_000)
    }

    @Test("A row-only change does no transcript work at all")
    func rowChangeDoesNoTranscriptWork() async throws {
        let rows = HydrangeaProjectionStore()
        let content = HydrangeaSessionContentStore()
        let connection = await rows.connect(
            hostID: "host-1",
            hostLabel: "Studio",
            capabilities: Fixture.capabilities(unifiedProjection: true),
            connectivity: .connected(transport: .lan))
        await content.applySnapshot(
            Fixture.snapshot(
                "s1", events: (1...50).map { Fixture.event("s1", seq: UInt64($0)) }, cursor: 50),
            for: key, connection: connection)
        let before = await content.metrics()
        let version = try #require(await content.content(for: key)).version

        // A wholesale row replacement that drops and re-adds every row.
        await rows.replaceSessions(
            [Fixture.session("s1"), Fixture.session("s2", createdAt: 1)],
            for: "host-1", connection: connection)
        await rows.replaceSessions([Fixture.session("s1")], for: "host-1", connection: connection)

        #expect(await content.metrics() == before)
        #expect(try #require(await content.content(for: key)).version == version)
        #expect(try #require(await content.content(for: key)).events.count == 50)
    }

    @Test("Content is origin-neutral: seeded and streamed rows are indistinguishable")
    func contentIsOriginNeutral() async throws {
        let events = (1...6).map { Fixture.event("s1", seq: UInt64($0)) }
        let connection = HydrangeaProjectionConnectionID()

        let seeded = HydrangeaSessionContentStore()
        await seeded.applySnapshot(
            Fixture.snapshot("s1", events: events, cursor: 6), for: key, connection: connection)

        let streamed = HydrangeaSessionContentStore()
        await streamed.applySnapshot(Fixture.snapshot("s1"), for: key, connection: connection)
        await streamed.appendEvents(events, for: key, connection: connection)

        let left = try #require(await seeded.content(for: key))
        let right = try #require(await streamed.content(for: key))
        #expect(left.events == right.events)
        #expect(left.cursor == right.cursor)
        #expect(left.historyReady == right.historyReady)
    }

    @Test("Each subscriber gets its own stream rather than competing for one")
    func contentChangesFanOutPerSubscriber() async throws {
        let store = HydrangeaSessionContentStore()
        let connection = HydrangeaProjectionConnectionID()
        var first = store.changes().makeAsyncIterator()
        var second = store.changes().makeAsyncIterator()

        await store.applySnapshot(
            Fixture.snapshot("s1", events: [Fixture.event("s1", seq: 1)], cursor: 1),
            for: key, connection: connection)

        // A single shared stream would have handed this element to exactly one of them.
        let left = try #require(await first.next())
        let right = try #require(await second.next())
        #expect(left == right)
        #expect(left.sequence == 1)
        guard case .updated(let updated, _) = left.change else {
            Issue.record("expected an update")
            return
        }
        #expect(updated == key)
    }

    @Test("A bounded buffer drops elements, the sequence exposes the gap, and snapshot reconciles")
    func changeSequenceExposesGapsAndSnapshotReconciles() async throws {
        let store = HydrangeaSessionContentStore()
        let connection = HydrangeaProjectionConnectionID()
        // Two deep, nine published: this subscriber cannot possibly have seen them all.
        var behind = store.changes(bufferDepth: 2).makeAsyncIterator()

        await store.applySnapshot(Fixture.snapshot("s1"), for: key, connection: connection)
        for seq in 1...8 {
            await store.appendEvents(
                [Fixture.event("s1", seq: UInt64(seq))], for: key, connection: connection)
        }

        // The first element ever published carries sequence 1, so anything higher is a gap the
        // consumer can see without the store telling it.
        let first = try #require(await behind.next())
        #expect(first.sequence > 1)
        let second = try #require(await behind.next())
        #expect(second.sequence == first.sequence + 1)

        // Reconciling recovers the current truth the dropped elements described.
        let reconciled = try #require(await store.snapshot()[key])
        #expect(reconciled.events.map(\.seq) == (1...8).map(UInt64.init))

        // Including a clear the consumer never saw: a cleared key is simply absent.
        await store.close(key)
        #expect(await store.snapshot()[key] == nil)
        #expect(await store.openKeys().isEmpty)
    }

    @Test("A flapping link does not grow the retired-generation history without bound")
    func flappingLinkDoesNotGrowRetiredGenerations() async throws {
        let store = HydrangeaSessionContentStore()
        var last: HydrangeaProjectionConnectionID?

        for _ in 0..<200 {
            let connection = HydrangeaProjectionConnectionID()
            await store.applySnapshot(
                Fixture.snapshot("s1", events: [Fixture.event("s1", seq: 1)], cursor: 1),
                for: key, connection: connection)
            await store.disconnect(hostID: "host-1", connection: connection)
            last = connection
        }

        #expect(
            await store.retiredGenerationCount()
                <= HydrangeaSessionContentStore.retiredConnectionMemory)

        // Bounding it does not cost what the history is for: late work from a generation that just
        // died is still refused rather than resurrecting the transcript.
        let dead = try #require(last)
        await store.applySnapshot(
            Fixture.snapshot("s1", events: [Fixture.event("s1", seq: 1)], cursor: 1),
            for: key, connection: dead)
        #expect(await store.content(for: key) == nil)
    }
}
