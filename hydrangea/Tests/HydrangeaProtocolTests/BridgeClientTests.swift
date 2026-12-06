import Foundation
import Testing

@testable import HydrangeaProtocol

/// The client half of bridged direct (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3.3): the stream table a
/// client opens streams through, the bridged channel it attaches, the ordered outbox, and offer
/// replies.
struct BridgeClientTests {
    /// Records what a table sends, in order.
    actor Sent {
        private(set) var messages: [ClientMsg] = []
        func append(_ msg: ClientMsg) { messages.append(msg) }

        func wait(count: Int, timeout: Duration = .seconds(3)) async -> [ClientMsg] {
            let clock = ContinuousClock()
            let deadline = clock.now + timeout
            while clock.now < deadline, messages.count < count {
                try? await clock.sleep(for: .milliseconds(5))
            }
            return messages
        }
    }

    private let token = Data(repeating: 9, count: BridgeLimits.tokenLength)

    @Test func anOpenIsAnsweredByOpenedAndBytesFlowBothWays() async throws {
        let sent = Sent()
        let table = BridgeStreamTable(bridgeDeviceID: "mac-a") { await sent.append($0) }
        async let opened = table.open(targetDeviceID: "mac-b", token: token, originDeviceID: "phone")
        // The open goes out first; answer it.
        let first = await sent.wait(count: 1)
        guard case .bridgeOpen(let open)? = first.first else {
            Issue.record("expected bridgeOpen, got \(first)")
            return
        }
        #expect(open.targetDeviceID == "mac-b" && open.token == token && open.originDeviceID == "phone")
        // Bytes that arrive before the caller attaches are buffered in the channel.
        await table.handle(.opened(BridgeOpened(streamID: open.streamID)))
        await table.handle(.data(BridgeData(streamID: open.streamID, bytes: Data([1, 2]))))
        let channel = try #require(await opened)
        #expect(channel.transport == .direct)
        #expect(channel.bridgeDeviceID == "mac-a")
        var inbound = channel.frames().makeAsyncIterator()
        #expect(await inbound.next() == Data([1, 2]))

        channel.send(Data([3]))
        channel.send(Data([4]))
        let all = await sent.wait(count: 3)
        let payloads = all.compactMap { msg -> Data? in
            if case .bridgeData(let d) = msg, d.streamID == open.streamID { return d.bytes }
            return nil
        }
        #expect(payloads == [Data([3]), Data([4])])
        #expect(await table.openStreamCount == 1)
    }

    @Test func aClosedOrUnansweredOpenReturnsNil() async {
        let sent = Sent()
        let table = BridgeStreamTable(bridgeDeviceID: "mac-a") { await sent.append($0) }
        async let refused = table.open(targetDeviceID: "mac-b", token: token)
        let first = await sent.wait(count: 1)
        if case .bridgeOpen(let open)? = first.first {
            await table.handle(.closed(BridgeClose(streamID: open.streamID, reason: .unreachable)))
        }
        #expect(await refused == nil)

        let silent = await table.open(targetDeviceID: "mac-b", token: token, timeout: .milliseconds(50))
        #expect(silent == nil)
        #expect(await table.openStreamCount == 0)
    }

    @Test func closingTheChannelTellsTheBridgeAndTheConnectionEndingFinishesStreams() async throws {
        let sent = Sent()
        let table = BridgeStreamTable(bridgeDeviceID: "mac-a") { await sent.append($0) }
        func openOne() async throws -> BridgedFrameChannel {
            let before = await sent.messages.count
            async let channel = table.open(targetDeviceID: "mac-b", token: token)
            let msgs = await sent.wait(count: before + 1)
            guard case .bridgeOpen(let open)? = msgs.last else { throw CancellationError() }
            await table.handle(.opened(BridgeOpened(streamID: open.streamID)))
            return try #require(await channel)
        }
        let first = try await openOne()
        first.close()
        let afterClose = await sent.wait(count: 2)
        #expect(afterClose.contains {
            if case .bridgeClose(let c) = $0 { return c.streamID == first.streamID && c.reason == .complete }
            return false
        })

        let second = try await openOne()
        await table.connectionEnded()
        var frames = second.frames().makeAsyncIterator()
        #expect(await frames.next() == nil)  // finished
        #expect(second.isClosed)
        #expect(await table.openStreamCount == 0)
    }

    @Test func theOutboxKeepsOrderAndCountsWhatIsQueued() async {
        let sent = Sent()
        let gate = AsyncStream<Void>.makeStream()
        let outbox = BridgeOutbox { chunk in
            for await _ in gate.stream { break }  // hold the first send until released
            await sent.append(.bridgeData(BridgeData(streamID: 1, bytes: chunk)))
        }
        outbox.enqueue(Data(repeating: 1, count: 10))
        outbox.enqueue(Data(repeating: 2, count: 20))
        try? await Task.sleep(for: .milliseconds(20))
        #expect(outbox.queuedBytes == 30)
        gate.continuation.yield()
        gate.continuation.finish()
        let all = await sent.wait(count: 2)
        #expect(all.count == 2)
        if case .bridgeData(let a) = all.first, case .bridgeData(let b) = all.last {
            #expect(a.bytes.count == 10 && b.bytes.count == 20)
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while outbox.queuedBytes != 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(outbox.queuedBytes == 0)
    }

    @Test func offerRepliesAreMatchedByToken() async {
        let box = BridgeOfferReplyBox()
        let other = Data(repeating: 1, count: 16)
        async let reply = box.wait(token: token, timeout: .seconds(2))
        try? await Task.sleep(for: .milliseconds(20))
        box.deliver(BridgeOfferReply(token: other, accepted: true))  // not ours
        box.deliver(BridgeOfferReply(token: token, accepted: false, reason: "busy"))
        let got = await reply
        #expect(got?.accepted == false && got?.reason == "busy")
        #expect(await box.wait(token: token, timeout: .milliseconds(30)) == nil)
    }
}
