import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaNode

/// AGENT_EVACUATION R19.4 / AGENT_RESUSCITATION §12: the presence probe's timeout and the
/// address stamp read the node's injected clock, so a drill's virtual time drives them.
@Suite struct HydrangeaOneClockTests {
    private final class HangingRoomSocket: RelayRoomSocket, @unchecked Sendable {
        func messages() -> AsyncStream<RelayWebSocket.Message> { AsyncStream { _ in } }
        func send(_ data: Data) {}
        func close() {}
    }

    @Test func presenceProbeTimeoutFollowsTheInjectedClock() async throws {
        let virtual = HydrangeaDrillVirtualClock(start: Date(timeIntervalSince1970: 1_704_164_645))
        let probe = HydrangeaRelayPresenceProbe(
            timeout: .seconds(10), clock: virtual.nodeClock,
            connect: { _, _ in HangingRoomSocket() })
        let result = Task {
            await probe.probe(base: URL(string: "https://relay.example")!, membershipToken: "t")
        }
        while virtual.pendingSleepers == 0 { await Task.yield() }
        // Real time passing changes nothing: only the virtual clock fires the timeout.
        virtual.advance(by: .seconds(9))
        #expect(virtual.pendingSleepers == 1)
        virtual.advance(by: .seconds(1))
        guard case .unreachable = await result.value else {
            Issue.record("a silent room must read unreachable once virtual time passes the timeout")
            return
        }
    }

    @Test func peerAddressStampFollowsTheNodeClock() async throws {
        let virtual = HydrangeaDrillVirtualClock(start: Date(timeIntervalSince1970: 1_704_164_645))
        let runtime = NodeTestRuntime(now: { virtual.now() })
        let node = runtime.makeNode(enabled: [.tailnet])
        await node.start()
        let generation = try #require(runtime.snapshot().committedGenerationIDs.last)

        let first = try #require(await node.localAddresses(generationID: generation))
        #expect(first.updatedAt == Date(timeIntervalSince1970: 1_704_164_645))
        virtual.advance(by: .seconds(3600))
        let second = try #require(await node.localAddresses(generationID: generation))
        #expect(second.updatedAt == Date(timeIntervalSince1970: 1_704_164_645 + 3600))

        await node.stop()
    }
}
