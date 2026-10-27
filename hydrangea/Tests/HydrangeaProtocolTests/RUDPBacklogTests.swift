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

    private func loopbackPair() throws -> (a: RUDPFrameChannel, b: RUDPFrameChannel) {
        let socketA = try UDPSocket(port: 0, ipv6: false)
        let socketB = try UDPSocket(port: 0, ipv6: false)
        let remoteA = UDPEndpoint.v4(ip: "127.0.0.1", port: socketB.localPort)
        let remoteB = UDPEndpoint.v4(ip: "127.0.0.1", port: socketA.localPort)
        let a = RUDPFrameChannel(socket: socketA, remote: remoteA, sendToken: tokenB, recvToken: tokenA)
        let b = RUDPFrameChannel(socket: socketB, remote: remoteB, sendToken: tokenA, recvToken: tokenB)
        return (a, b)
    }

    /// A channel whose peer never answers: nothing it sends is ever acked.
    private func silentSender() throws -> (channel: RUDPFrameChannel, peer: UDPSocket) {
        let socket = try UDPSocket(port: 0, ipv6: false)
        let peer = try UDPSocket(port: 0, ipv6: false)
        let remote = UDPEndpoint.v4(ip: "127.0.0.1", port: peer.localPort)
        return (RUDPFrameChannel(socket: socket, remote: remote, sendToken: tokenB, recvToken: tokenA), peer)
    }

    private func waitUntil(_ timeout: Duration = .seconds(30), _ condition: () -> Bool) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if condition() { return true }
            try? await clock.sleep(for: .milliseconds(10))
        }
        return condition()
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

    @Test func bindingMovesPendingBytesOntoTheAccount() throws {
        let budget = OutboundByteBudget(processLimit: .max, peerLimit: .max)
        let anonymous = budget.anonymousAccount()
        let named = budget.account(peer: "peer-b")
        let (channel, peer) = try silentSender()
        defer {
            channel.close()
            withExtendedLifetime(peer) {}
        }
        channel.bindOutboundAccount(anonymous)

        let framed = WireFraming.frame(Data(repeating: 1, count: 5_000)).count
        channel.send(Data(repeating: 1, count: 5_000))
        #expect(anonymous.charged == framed)

        channel.bindOutboundAccount(named)
        #expect(anonymous.charged == 0)
        #expect(named.charged == framed)
    }

    @Test func ackedBytesReleaseAndTheBacklogDrainsToZero() async throws {
        let budget = OutboundByteBudget(processLimit: .max, peerLimit: .max)
        let account = budget.account(peer: "peer-c")
        let (a, b) = try loopbackPair()
        defer {
            a.close()
            b.close()
        }
        a.bindOutboundAccount(account)

        let sink = FrameSink()
        let drain = Task { for await f in b.frames() { await sink.add(f) } }
        defer { drain.cancel() }

        // Bigger than the 256-datagram window, so most of it waits in outBuffer at first.
        let frame = Data(repeating: 0x5A, count: 2 * 1024 * 1024)
        let framed = WireFraming.frame(frame).count
        a.send(frame)
        #expect((a.outboundBacklogBytes ?? 0) <= framed)
        #expect((a.outboundBacklogBytes ?? 0) > 0)
        #expect(account.charged == a.outboundBacklogBytes)

        let received = await sink.wait(count: 1, timeout: .seconds(60))
        #expect(received.first == frame)

        // The final cumulative ack follows the last datagram; wait for it.
        #expect(await waitUntil { a.outboundBacklogBytes == 0 })
        #expect(account.charged == 0)
    }

    /// 64 MiB through one channel in linear time. `Data.removeFirst(1100)` on a multi-megabyte
    /// buffer shifts the whole tail per datagram (~O(n²): minutes at this size); the read offset
    /// plus compaction keeps every byte moving a bounded number of times.
    @Test func sixtyFourMebibyteSendCompletesInLinearTime() async throws {
        let (a, b) = try loopbackPair()
        defer {
            a.close()
            b.close()
        }
        let sink = FrameSink()
        let drain = Task { for await f in b.frames() { await sink.add(f) } }
        defer { drain.cancel() }

        // Queue everything up front: the whole 64 MiB sits in outBuffer and is chunked as acks
        // open the window.
        let frameBytes = 8 * 1024 * 1024
        let frames = 8
        var expected = Data()
        let clock = ContinuousClock()
        let started = clock.now
        for i in 0..<frames {
            let frame = Data(repeating: UInt8(i + 1), count: frameBytes)
            expected.append(frame)
            a.send(frame)
        }
        let queued = clock.now - started
        #expect((a.outboundBacklogBytes ?? 0) > 60 * 1024 * 1024)

        let received = await sink.wait(count: frames, timeout: .seconds(240))
        let elapsed = clock.now - started
        #expect(received.count == frames)
        var joined = Data()
        for f in received { joined.append(f) }
        #expect(joined == expected)
        #expect(await waitUntil { a.outboundBacklogBytes == 0 })
        // Printed for the record: queueing cost and total transfer time.
        print("RUDPBacklogTests 64 MiB: queued in \(queued), delivered+acked in \(elapsed)")
    }
}
