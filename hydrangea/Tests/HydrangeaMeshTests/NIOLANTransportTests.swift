import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

#if !canImport(Network) && canImport(NIOCore) && canImport(NIOPosix) && (canImport(Glibc) || canImport(Musl))
#if canImport(Glibc)
import Glibc
#endif

@Suite("NIO LAN transport", .serialized)
struct NIOLANTransportTests {
    @Test("Listener and dialer carry framed bytes both ways, in order, over real TCP")
    func framesRoundTrip() async throws {
        let listener = NIOLANListener(preferredPorts: [0], bindHost: "127.0.0.1")
        let accepted = try listener.start()
        defer { listener.stop() }
        let port = try #require(listener.assignedPort)
        #expect(port != 0)

        let client = try await NIOLANChannel.dial(host: "127.0.0.1", port: port)
        defer { client.close() }
        var acceptedIterator = accepted.makeAsyncIterator()
        let server = try #require(await acceptedIterator.next())
        #expect(server.transport == .lan)
        #expect(server.peerDescription.hasPrefix("127.0.0.1:"))
        #expect(client.transport == nil)

        // A frame larger than one TCP read, so the accumulator reassembles across reads.
        let large = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let outbound = [Data("hello".utf8), Data(), large, Data([0xFF])]
        for frame in outbound { client.send(frame) }
        var serverFrames = server.frames().makeAsyncIterator()
        for expected in outbound {
            #expect(await serverFrames.next() == expected)
        }

        server.send(Data("welcome".utf8))
        var clientFrames = client.frames().makeAsyncIterator()
        #expect(await clientFrames.next() == Data("welcome".utf8))

        // Closing one end finishes the other end's frame stream.
        client.close()
        #expect(await serverFrames.next() == nil)
    }

    #if canImport(Glibc)
    @Test("An oversize length prefix drops the connection")
    func oversizeFrameCloses() async throws {
        let listener = NIOLANListener(preferredPorts: [0], bindHost: "127.0.0.1")
        let accepted = try listener.start()
        defer { listener.stop() }
        let port = try #require(listener.assignedPort)

        // A raw socket, because `send` would frame honestly: a header claiming more than
        // WireFraming.maxFrameSize.
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #expect(fd >= 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(connected == 0)
        var acceptedIterator = accepted.makeAsyncIterator()
        let server = try #require(await acceptedIterator.next())

        var length = UInt32(WireFraming.maxFrameSize + 1).bigEndian
        #expect(withUnsafeBytes(of: &length) { write(fd, $0.baseAddress, 4) } == 4)
        var serverFrames = server.frames().makeAsyncIterator()
        #expect(await serverFrames.next() == nil)
    }

    @Test("The outbound backlog counts bytes a non-reading peer has not taken, then drains")
    func outboundBacklogTracksUnwrittenBytes() async throws {
        let listener = NIOLANListener(preferredPorts: [0], bindHost: "127.0.0.1")
        let accepted = try listener.start()
        defer { listener.stop() }
        let port = try #require(listener.assignedPort)

        // A raw socket that reads nothing until the test drains it.
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #expect(fd >= 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(connected == 0)
        var acceptedIterator = accepted.makeAsyncIterator()
        let server = try #require(await acceptedIterator.next())
        #expect(server.outboundBacklogBytes == 0)

        // 32 MiB, far more than loopback socket buffers hold, so most of it stays queued.
        let frame = Data(count: 4 * 1024 * 1024)
        let frames = 8
        for _ in 0..<frames { server.send(frame) }
        try await Task.sleep(for: .milliseconds(200))
        #expect((server.outboundBacklogBytes ?? 0) > 8 * 1024 * 1024)

        var remaining = frames * (frame.count + 4)
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while remaining > 0 {
            let count = read(fd, &buffer, buffer.count)
            guard count > 0 else { break }
            remaining -= count
        }
        #expect(remaining == 0)
        let drained = await poll { server.outboundBacklogBytes == 0 ? [true] : [] }
        #expect(drained.first == true)
        server.close()
    }
    #endif

    @Test("A strict configured port that is busy fails instead of moving")
    func strictPortFailsWhenBusy() throws {
        let first = NIOLANListener(preferredPorts: [0], bindHost: "127.0.0.1")
        _ = try first.start()
        defer { first.stop() }
        let busy = try #require(first.assignedPort)

        let strict = NIOLANListener(
            preferredPorts: [busy], bindHost: "127.0.0.1", allowsEphemeralFallback: false)
        #expect(throws: SyncTransportError.self) { _ = try strict.start() }
        #expect(strict.assignedPort == nil)

        let ladder = NIOLANListener(preferredPorts: [busy], bindHost: "127.0.0.1")
        _ = try ladder.start()
        defer { ladder.stop() }
        let moved = try #require(ladder.assignedPort)
        #expect(moved != busy)
    }

    @Test("Stop finishes the accepted-connection stream")
    func stopFinishesStream() async throws {
        let listener = NIOLANListener(preferredPorts: [0], bindHost: "127.0.0.1")
        let accepted = try listener.start()
        listener.stop()
        var iterator = accepted.makeAsyncIterator()
        #expect(await iterator.next() == nil)
        #expect(listener.assignedPort == nil)
    }

    @Test("Dialing a closed port is unreachable, through the production dialer too")
    func dialClosedPort() async throws {
        let listener = NIOLANListener(preferredPorts: [0], bindHost: "127.0.0.1")
        _ = try listener.start()
        let port = try #require(listener.assignedPort)
        listener.stop()
        try await Task.sleep(for: .milliseconds(50))

        await #expect(throws: PeerDialError.self) {
            _ = try await NIOLANChannel.dial(host: "127.0.0.1", port: port)
        }
        await #expect(throws: PeerDialError.self) {
            _ = try await MacPeerDialer().dial(.lan(host: "127.0.0.1", port: port))
        }
        // Bonjour stays Darwin-only.
        await #expect(throws: PeerDialError.self) {
            _ = try await MacPeerDialer().dial(.bonjour(serviceName: "x", domain: "local."))
        }
    }
}
#endif
