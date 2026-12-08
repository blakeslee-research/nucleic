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

    #endif

}
#endif
