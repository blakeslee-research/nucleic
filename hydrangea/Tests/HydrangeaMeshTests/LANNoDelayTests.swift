import Foundation
import Testing

#if canImport(Network)
import Network

@testable import HydrangeaMesh

/// The Network.framework LAN paths turn Nagle off (OPT-0.1a), as the NIO paths already do
/// (`.tcp_nodelay` in `NIOLANTransport` / `NIOClientFrameChannel`): a small frame written behind
/// an unacknowledged bulk write must not wait for the peer's delayed ACK. The parameters are read
/// back from the same functions the listener and the dialer use to open their sockets.
@Suite struct LANNoDelayTests {
    private func tcpOptions(_ parameters: NWParameters) -> NWProtocolTCP.Options? {
        parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options
    }

    @Test func listenerAndDialerSetNoDelay() throws {
        let listener = try #require(tcpOptions(LANListener.listenerParameters()))
        let dialer = try #require(tcpOptions(LANDialChannel.dialParameters()))
        #expect(listener.noDelay, "accepted LAN connections keep Nagle on")
        #expect(dialer.noDelay, "dialed LAN connections keep Nagle on")
    }

    @Test func keepaliveSettingsAreUnchanged() throws {
        for parameters in [LANListener.listenerParameters(), LANDialChannel.dialParameters()] {
            let tcp = try #require(tcpOptions(parameters))
            #expect(tcp.enableKeepalive)
            #expect(tcp.keepaliveIdle == 15)
            #expect(tcp.keepaliveInterval == 15)
            #expect(tcp.keepaliveCount == 3)
            #expect(parameters.includePeerToPeer)
        }
    }
}
#endif
