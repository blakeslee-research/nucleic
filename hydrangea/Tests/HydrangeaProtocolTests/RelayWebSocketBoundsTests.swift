import Foundation
import Testing

// The Linux NIO relay socket only (the Darwin class rides URLSession, which has its own cap and
// liveness rule).
#if !canImport(Darwin)
import NIOCore
import NIOEmbedded
import NIOWebSocket

@testable import HydrangeaProtocol

/// OPT-0.1c: the Linux `RelayWebSocket` bounds the message it reassembles and notices a peer that
/// has gone silent, as the Darwin class does (`maximumMessageSize`; "neither a pong nor any other
/// inbound message" for one ping interval).
@Suite struct RelayWebSocketBoundsTests {
    private static func frame(
        _ opcode: WebSocketOpcode, fin: Bool, bytes: Int, channel: NIOAsyncTestingChannel
    ) -> WebSocketFrame {
        WebSocketFrame(
            fin: fin, opcode: opcode, data: channel.allocator.buffer(repeating: 0x41, count: bytes))
    }

    private static func rig(maxMessageBytes: Int) async throws -> (
        channel: NIOAsyncTestingChannel, messages: AsyncStream<RelayWebSocket.Message>
    ) {
        let (messages, continuation) = AsyncStream<RelayWebSocket.Message>.makeStream()
        let channel = NIOAsyncTestingChannel()
        try await channel.pipeline.addHandler(RelayWebSocketFrameHandler(
            continuation: continuation, maxMessageBytes: maxMessageBytes))
        try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1))
        return (channel, messages)
    }

    private static func waitUntil(
        _ timeout: Duration = .seconds(5), _ condition: @Sendable () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if condition() { return true }
            try? await clock.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test func oversizedContinuationClosesTheSocket() async throws {
        let (channel, messages) = try await Self.rig(maxMessageBytes: 1024)
        try await channel.writeInbound(Self.frame(.binary, fin: false, bytes: 600, channel: channel))
        #expect(channel.isActive)
        // 600 + 600 > 1024: the partial is dropped and the channel closed with 1009.
        try await channel.writeInbound(
            Self.frame(.continuation, fin: false, bytes: 600, channel: channel))
        #expect(await Self.waitUntil { !channel.isActive }, "the socket must be closed on overflow")

        var sawTooBig = false
        while let out = try await channel.readOutbound(as: WebSocketFrame.self) {
            if out.opcode == .connectionClose {
                var body = out.data
                sawTooBig = body.readInteger(as: UInt16.self) == 1009
            }
        }
        #expect(sawTooBig, "the close frame says 1009 (message too big)")

        // Nothing was delivered: the oversize partial never became a message. (Closing first
        // ends the stream, so a handler that did not close cannot hang the drain below.)
        try? await channel.close()
        var delivered = 0
        for await _ in messages { delivered += 1 }
        #expect(delivered == 0)
    }

    @Test func anOversizedFirstFragmentClosesTheSocket() async throws {
        let (channel, _) = try await Self.rig(maxMessageBytes: 1024)
        try await channel.writeInbound(Self.frame(.text, fin: false, bytes: 2000, channel: channel))
        #expect(await Self.waitUntil { !channel.isActive })
    }

    @Test func aFragmentedMessageUnderTheCapIsStillReassembled() async throws {
        let (channel, messages) = try await Self.rig(maxMessageBytes: 1024)
        try await channel.writeInbound(Self.frame(.binary, fin: false, bytes: 600, channel: channel))
        try await channel.writeInbound(Self.frame(.continuation, fin: true, bytes: 400, channel: channel))
        #expect(channel.isActive)
        var iterator = messages.makeAsyncIterator()
        guard case .binary(let data)? = await iterator.next() else {
            Issue.record("no reassembled message")
            return
        }
        #expect(data.count == 1000)
        try await channel.close()
    }

    @Test func silentPeerIsClosedAfterOnePingInterval() async throws {
        let (messages, continuation) = AsyncStream<RelayWebSocket.Message>.makeStream()
        let channel = NIOAsyncTestingChannel()
        let liveness = RelayLiveness()
        try await channel.pipeline.addHandler(RelayWebSocketFrameHandler(
            continuation: continuation, liveness: liveness))
        try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1))
        // Nothing ever arrives: no pong, no message.
        let socket = RelayWebSocket(
            channel: channel, inbound: messages, continuation: continuation, liveness: liveness,
            pingInterval: .milliseconds(100))
        #expect(
            await Self.waitUntil { !channel.isActive },
            "a socket silent for a full ping interval must be closed")
        var pings = 0
        while let out = try await channel.readOutbound(as: WebSocketFrame.self) {
            if out.opcode == .ping { pings += 1 }
        }
        #expect(pings >= 1)
        _ = socket
    }

    @Test func aPongOrAnyMessageKeepsTheSocketAlive() async throws {
        let (messages, continuation) = AsyncStream<RelayWebSocket.Message>.makeStream()
        let channel = NIOAsyncTestingChannel()
        let liveness = RelayLiveness()
        try await channel.pipeline.addHandler(RelayWebSocketFrameHandler(
            continuation: continuation, liveness: liveness))
        try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1))
        let socket = RelayWebSocket(
            channel: channel, inbound: messages, continuation: continuation, liveness: liveness,
            pingInterval: .seconds(1))  // OPT-0.1c fix round 1 (1c-3): a stall of a few hundred ms on a loaded machine must not close the socket (6 rounds, about 6 s)
        // Answer six pings: alternately with a pong and with an ordinary message.
        for round in 0..<6 {
            var ping: WebSocketFrame?
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(5)
            while ping == nil, clock.now < deadline {
                if let out = try await channel.readOutbound(as: WebSocketFrame.self),
                   out.opcode == .ping
                {
                    ping = out
                } else {
                    try? await clock.sleep(for: .milliseconds(10))
                }
            }
            #expect(ping != nil, "round \(round): the ping loop must keep pinging")
            let reply = round % 2 == 0
                ? WebSocketFrame(fin: true, opcode: .pong, data: channel.allocator.buffer(capacity: 0))
                : Self.frame(.binary, fin: true, bytes: 8, channel: channel)
            try await channel.writeInbound(reply)
        }
        #expect(channel.isActive)
        socket.close()
    }
}
#endif
