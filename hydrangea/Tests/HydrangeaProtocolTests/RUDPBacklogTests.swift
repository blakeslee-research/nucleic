import Foundation
import Testing

@testable import HydrangeaProtocol

/// `RUDPFrameChannel`'s write-queue accounting: the backlog is `outBuffer` plus the window's
/// payload bytes — charged on `send`, released as cumulative acks retire datagrams, and entirely
/// on `close` — and chunking a large backlog stays linear (a read offset with periodic
/// compaction instead of `Data.removeFirst` on the whole tail).
@Suite struct RUDPBacklogTests {
    private let tokenA = Data(repeating: 0xA1, count: 16)
    private let tokenB = Data(repeating: 0xB2, count: 16)

    /// A channel whose peer never answers: nothing it sends is ever acked.
    private func silentSender() throws -> (channel: RUDPFrameChannel, peer: UDPSocket) {
        let socket = try UDPSocket(port: 0, ipv6: false)
        let peer = try UDPSocket(port: 0, ipv6: false)
        let remote = UDPEndpoint.v4(ip: "127.0.0.1", port: peer.localPort)
        return (RUDPFrameChannel(socket: socket, remote: remote, sendToken: tokenB, recvToken: tokenA), peer)
    }

    @Test func unackedBytesStayChargedUntilClose() async throws {
        let budget = OutboundByteBudget(processLimit: .max, peerLimit: .max)
        let account = budget.account(peer: "peer-a")
        let (channel, peer) = try silentSender()
        defer { withExtendedLifetime(peer) {} }
        channel.bindOutboundAccount(account)

        let frame = Data(repeating: 0x42, count: 10_000)
        let framed = WireFraming.frame(frame).count
        for _ in 0..<3 { channel.send(frame) }

        // Nothing is acked, so every framed byte — in the window or still in outBuffer — counts.
        #expect(channel.outboundBacklogBytes == 3 * framed)
        #expect(account.inFlightBytes == 3 * framed)

        // A second look later: still unacked, still charged (retransmits don't double-count).
        try await Task.sleep(for: .milliseconds(450))
        #expect(channel.outboundBacklogBytes == 3 * framed)
        #expect(account.charged == 3 * framed)

        channel.close()
        #expect(channel.outboundBacklogBytes == 0)
        #expect(account.charged == 0)

        // A late send on a closed channel charges nothing.
        channel.send(frame)
        #expect(channel.outboundBacklogBytes == 0)
        #expect(account.charged == 0)
    }

}
