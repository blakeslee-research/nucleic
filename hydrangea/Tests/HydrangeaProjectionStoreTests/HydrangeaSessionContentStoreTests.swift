import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaProjectionStore

@Suite("Session content store")
struct HydrangeaSessionContentStoreTests {
    private let key = HydrangeaSessionContentKey(
        hostID: "host-1", sessionID: SessionID(rawValue: "s1"))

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

}
