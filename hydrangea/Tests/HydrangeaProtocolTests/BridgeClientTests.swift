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

}
