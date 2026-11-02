import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Canary 1027: when the bulk gate released, every parked lane stream woke at once and each sent
/// a ~5 MB bundle, so the backlog passed its soft limit by their sum. A release now wakes one
/// stream, and each later backlog sample (the woken stream's own send takes one) wakes the next
/// only while the backlog is under the high-water mark, so the 8 MiB / 4 MiB hysteresis holds. A
/// woken stream that never sends takes no sample: the backlog watch keeps running while streams
/// are parked, and a tick with nothing woken since the last one wakes the next.
@Suite struct ConnectionHandlerCapacityWaiterTests {
    /// A channel whose reported write backlog the test sets.
    private final class BackloggedChannel: FrameChannel, @unchecked Sendable {
        private let inner: MemoryChannel
        private let lock = NSLock()
        private var backlog = 0

        init(_ inner: MemoryChannel) { self.inner = inner }

        var peerDescription: String { inner.peerDescription }
        var transport: SyncTransportHint? { .lan }
        var outboundBacklogBytes: Int? { lock.withLock { backlog } }
        func setBacklog(_ bytes: Int) { lock.withLock { backlog = bytes } }
        func frames() -> AsyncStream<Data> { inner.frames() }
        func send(_ frame: Data) { inner.send(frame) }
        func close() { inner.close() }
    }

    private actor Resumed {
        private(set) var results: [Int: Bool] = [:]
        /// The streams in the order they were let go.
        private(set) var order: [Int] = []
        func note(_ index: Int, _ value: Bool) {
            results[index] = value
            order.append(index)
        }
        var count: Int { results.count }
    }

    private static let highWater = 64 * 1024
    private static let lowWater = highWater / 2

    private func makeHandler() async -> (ConnectionHandler, BackloggedChannel, SyncHost) {
        let (_, serverCh) = MemoryChannel.pair(transport: .lan)
        let channel = BackloggedChannel(serverCh)
        let bridge = FakeSyncBridge(sessions: [])
        let store = InMemoryPairedDeviceStore()
        let identity = DeviceIdentity()
        let host = SyncHost(identity: identity, bridge: bridge, store: store)
        let handler = ConnectionHandler(
            connection: channel, bridge: bridge, identity: identity, store: store, host: host,
            bulkHighWater: Self.highWater)
        return (handler, channel, host)
    }

    /// Polls until `condition` holds (or `polls` samples, 5 ms apart, passed).
    private func eventually(polls: Int = 200, _ condition: () async -> Bool) async -> Bool {
        for _ in 0..<polls {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    /// Parks `count` streams behind a backlog over the high-water mark. `onWake` runs in a stream
    /// let go with true before it is noted: what it then sends.
    private func park(
        _ count: Int, on handler: ConnectionHandler, channel: BackloggedChannel, into resumed: Resumed,
        onWake: @escaping @Sendable (Int) async -> Void = { _ in }
    ) async -> [Task<Void, Never>] {
        channel.setBacklog(Self.highWater + 1)
        // The first call samples the backlog, which engages the pause; it parks like the rest.
        var tasks: [Task<Void, Never>] = []
        for index in 0..<count {
            tasks.append(Task {
                let value = await handler.waitForOutboundCapacity()
                if value { await onWake(index) }
                await resumed.note(index, value)
            })
            // In order: the wake order is the park order.
            try? await Task.sleep(for: .milliseconds(10))
        }
        return tasks
    }

    @Test func aReleaseWakesOneStreamAndEachTickTheNextWhileNoneSends() async throws {
        let (handler, channel, _) = await makeHandler()
        let resumed = Resumed()
        let tasks = await park(5, on: handler, channel: channel, into: resumed)
        #expect(await handler.backlogDiagnostics().bulkPaused)
        #expect(await resumed.count == 0)

        // The transport drains to the floor: the pause releases and the longest parked stream
        // wakes, alone (the watch's next tick is an interval away).
        channel.setBacklog(0)
        #expect(await eventually { await resumed.count >= 1 })
        #expect(await resumed.order == [0])
        #expect(await handler.backlogDiagnostics().bulkPaused == false)

        // It sends nothing (its page was cancelled), so no sample wakes the next: the watch's
        // next tick does, not never, and one per tick after it, in park order.
        #expect(await eventually { await resumed.count >= 2 })
        let firstTwo = Array(await resumed.order.prefix(2))
        #expect(firstTwo == [0, 1])
        #expect(await eventually(polls: 600) { await resumed.count == 5 })
        #expect(await resumed.order == [0, 1, 2, 3, 4])
        let results = await resumed.results
        #expect(results.values.allSatisfy { $0 })
        #expect(await handler.backlogDiagnostics().bulkPaused == false)

        await handler.close()
        for task in tasks { await task.value }
    }

    @Test func eachLaterSampleWakesTheNextOnlyWhileTheBacklogAllows() async throws {
        let (handler, channel, _) = await makeHandler()
        let resumed = Resumed()
        // What each woken stream sends: the second a small frame that leaves the backlog under
        // the high-water mark (its send samples it), the others a bundle that takes it over.
        let tasks = await park(4, on: handler, channel: channel, into: resumed) { index in
            if index == 1 {
                channel.setBacklog(Self.lowWater + 1024)
                _ = await handler.waitForOutboundCapacity()
            } else {
                channel.setBacklog(Self.highWater + 1)
            }
        }

        // The release wakes the first; the watch's next sample finds its bundle over the
        // high-water mark, the pause engages again, and no further stream wakes.
        channel.setBacklog(0)
        #expect(await eventually { await resumed.count == 1 })
        try await Task.sleep(for: .milliseconds(400))
        #expect(await handler.backlogDiagnostics().bulkPaused)
        #expect(await resumed.count == 1)

        // Between the marks it stays paused (the 8 / 4 MiB hysteresis, scaled).
        channel.setBacklog(Self.lowWater + 1)
        try await Task.sleep(for: .milliseconds(400))
        #expect(await handler.backlogDiagnostics().bulkPaused)
        #expect(await resumed.count == 1)

        // Back at the low-water mark: the release wakes the second. Its small frame's sample
        // finds the backlog under the high-water mark and wakes the third without another
        // release; the third's bundle engages the pause, and the fourth stays parked.
        channel.setBacklog(Self.lowWater)
        #expect(await eventually { await resumed.count == 3 })
        try await Task.sleep(for: .milliseconds(400))
        #expect(await resumed.order == [0, 1, 2])
        #expect(await handler.backlogDiagnostics().bulkPaused)
        #expect(await resumed.count == 3)

        await handler.close()
        for task in tasks { await task.value }
        // Closing lets the last go, as ever, with false.
        #expect(await resumed.results[3] == false)
    }

    @Test func aShedConnectionStillLetsEveryStreamGo() async throws {
        let (handler, channel, _) = await makeHandler()
        let resumed = Resumed()
        let tasks = await park(3, on: handler, channel: channel, into: resumed)
        #expect(await resumed.count == 0)
        await handler.close()
        for task in tasks { await task.value }
        let results = await resumed.results
        #expect(results.count == 3)
        #expect(results.values.allSatisfy { $0 == false })
    }
}
