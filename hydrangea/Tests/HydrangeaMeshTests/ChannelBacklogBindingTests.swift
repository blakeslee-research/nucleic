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

    /// A loopback listener whose accepted socket is the far end.
    private static func tcpListener() -> (port: UInt16, accept: @Sendable () -> Peer) {
        let listener = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        listen(listener, 1)
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
        }
        let port = UInt16(bigEndian: bound.sin_port)
        return (port, {
            let fd = Glibc.accept(listener, nil, nil)
            _ = close(listener)
            return Peer(fd: fd)
        })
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

    /// Closing with bytes still pending releases them at once, and a late send charges nothing.
    private func assertCloseReleases(
        _ channel: any FrameChannel, peer: Peer, budget: OutboundByteBudget
    ) async {
        let account = budget.account(peer: "device-b")
        channel.bindOutboundAccount(account)
        let frame = Data(repeating: 0xCD, count: Self.frameSize)
        for _ in 0..<Self.frameCount { channel.send(frame) }
        #expect(await waitUntil { account.inFlightBytes > 0 })

        channel.close()
        #expect(account.inFlightBytes == 0)
        #expect(channel.outboundBacklogBytes == 0)
        channel.send(frame)
        #expect(account.inFlightBytes == 0)
        #expect(budget.snapshot().processCharged == 0)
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

    @Test("FDFrameChannel: close releases pending bytes")
    func fdClose() async {
        let budget = OutboundByteBudget()
        let (fd, peer) = Self.socketPair()
        await assertCloseReleases(
            FDFrameChannel(fd: fd, peerDescription: "pair"), peer: peer, budget: budget)
    }

    // MARK: NIOLANChannel

    @Test("NIOLANChannel: pending bytes are charged and return on completion")
    func nioLANCompletion() async throws {
        let budget = OutboundByteBudget()
        let listener = Self.tcpListener()
        let channel = try await NIOLANChannel.dial(host: "127.0.0.1", port: listener.port)
        await assertCompletionReleases(channel, peer: listener.accept(), budget: budget)
    }

    @Test("NIOLANChannel: close releases pending bytes")
    func nioLANClose() async throws {
        let budget = OutboundByteBudget()
        let listener = Self.tcpListener()
        let channel = try await NIOLANChannel.dial(host: "127.0.0.1", port: listener.port)
        await assertCloseReleases(channel, peer: listener.accept(), budget: budget)
    }

    // MARK: NIOClientFrameChannel

    @Test("NIOClientFrameChannel: pending bytes are charged and return on completion")
    func nioClientCompletion() async throws {
        let budget = OutboundByteBudget()
        let listener = Self.tcpListener()
        let channel = try await NIOClientFrameChannel.connect(host: "127.0.0.1", port: Int(listener.port))
        await assertCompletionReleases(channel, peer: listener.accept(), budget: budget)
    }

    @Test("NIOClientFrameChannel: close releases pending bytes")
    func nioClientClose() async throws {
        let budget = OutboundByteBudget()
        let listener = Self.tcpListener()
        let channel = try await NIOClientFrameChannel.connect(host: "127.0.0.1", port: Int(listener.port))
        await assertCloseReleases(channel, peer: listener.accept(), budget: budget)
    }
}
#endif
