import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTailnet

@testable import HydrangeaMesh

// Linux only: the Network.framework channels (LANChannel, LANDialChannel) need a Mac run.
#if !canImport(Network) && canImport(NIOCore) && canImport(NIOPosix) && canImport(Glibc)
import Glibc

/// Each channel that keeps an `OutboundBacklog` charges its pending bytes to the bound account,
/// returns them when the transport finishes the write, and returns them on `close()`.
@Suite("Channel backlog account binding", .serialized)
struct ChannelBacklogBindingTests {
    private static let frameSize = 4 * 1024 * 1024
    private static let frameCount = 16
    private static var totalWire: Int { frameCount * (frameSize + 4) }

    /// A raw fd for the far end that does not read until told to.
    private final class Peer: @unchecked Sendable {
        let fd: Int32
        init(fd: Int32) { self.fd = fd }

        /// Reads `count` bytes (blocking) off the cooperative pool.
        func drain(_ count: Int) -> Task<Int, Never> {
            let fd = fd
            return Task.detached {
                var total = 0
                var scratch = [UInt8](repeating: 0, count: 1 << 20)
                while total < count {
                    let n = scratch.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                    if n <= 0 { break }
                    total += n
                }
                return total
            }
        }

        func shutdown() { _ = close(fd) }
    }

    private static func socketPair() -> (Int32, Peer) {
        var fds: [Int32] = [0, 0]
        let rc = socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &fds)
        precondition(rc == 0)
        return (fds[0], Peer(fd: fds[1]))
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    /// Pending bytes land on the account (including ones queued before the bind), mirror the
    /// channel's own backlog, and return to zero once the peer reads everything.
    private func assertCompletionReleases(
        _ channel: any FrameChannel, peer: Peer, budget: OutboundByteBudget
    ) async {
        let account = budget.account(peer: "device-a")
        let frame = Data(repeating: 0xAB, count: Self.frameSize)
        channel.send(frame)
        channel.bindOutboundAccount(account)
        for _ in 1..<Self.frameCount { channel.send(frame) }

        #expect(await waitUntil { account.inFlightBytes > 0 })
        #expect(account.inFlightBytes == channel.outboundBacklogBytes)
        #expect(account.charged == account.inFlightBytes)

        let received = await peer.drain(Self.totalWire).value
        #expect(received == Self.totalWire)
        #expect(await waitUntil { account.inFlightBytes == 0 })
        #expect(channel.outboundBacklogBytes == 0)
        #expect(budget.snapshot().processCharged == 0)
        channel.close()
        peer.shutdown()
    }

    // MARK: FDFrameChannel

    @Test("FDFrameChannel: pending bytes are charged and return on completion")
    func fdCompletion() async {
        let budget = OutboundByteBudget()
        let (fd, peer) = Self.socketPair()
        await assertCompletionReleases(
            FDFrameChannel(fd: fd, peerDescription: "pair"), peer: peer, budget: budget)
    }

    // MARK: NIOLANChannel

    // MARK: NIOClientFrameChannel

}
#endif
