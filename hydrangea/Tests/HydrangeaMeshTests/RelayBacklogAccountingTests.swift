import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaMesh

/// A relay room socket whose writes complete only when the test says so, standing in for a slow
/// or dead WebSocket: every `send(_:onWritten:)` parks its completion until `completeNext()` /
/// `completeAll()`.
private final class ManualRoomSocket: RelayRoomSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var parked: [(data: Data, onWritten: (@Sendable () -> Void)?)] = []
    private var sentMessages: [Data] = []
    private let stream: AsyncStream<RelayWebSocket.Message>
    private let continuation: AsyncStream<RelayWebSocket.Message>.Continuation

    init() {
        let pair = AsyncStream<RelayWebSocket.Message>.makeStream()
        stream = pair.stream
        continuation = pair.continuation
    }

    func messages() -> AsyncStream<RelayWebSocket.Message> { stream }

    func send(_ data: Data) { send(data, onWritten: nil) }

    func send(_ data: Data, onWritten: (@Sendable () -> Void)?) {
        lock.withLock {
            sentMessages.append(data)
            parked.append((data, onWritten))
        }
    }

    func close() { continuation.finish() }

    var sent: [Data] { lock.withLock { sentMessages } }
    var pendingCompletions: Int { lock.withLock { parked.count } }

    /// Completes the oldest parked write, in send order.
    func completeNext() {
        let next: (data: Data, onWritten: (@Sendable () -> Void)?)? = lock.withLock {
            parked.isEmpty ? nil : parked.removeFirst()
        }
        next?.onWritten?()
    }

    func completeAll() { while pendingCompletions > 0 { completeNext() } }

    func push(_ message: RelayWebSocket.Message) { continuation.yield(message) }
    func drop() { continuation.finish() }
}

/// A socket that only implements `send(_:)`, so `send(_:onWritten:)` is the protocol default.
private final class PlainRoomSocket: RelayRoomSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private let stream = AsyncStream<RelayWebSocket.Message>.makeStream()

    func messages() -> AsyncStream<RelayWebSocket.Message> { stream.stream }
    func send(_ data: Data) { lock.withLock { count += 1 } }
    func close() {}
    var sendCount: Int { lock.withLock { count } }
}

private final class ChannelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var channels: [any FrameChannel] = []
    func add(_ channel: any FrameChannel) { lock.withLock { channels.append(channel) } }
    var count: Int { lock.withLock { channels.count } }
    func get(_ index: Int) -> any FrameChannel { lock.withLock { channels[index] } }
}

/// Relay channels report and charge the bytes the room socket still holds: each `RelayRoomChannel`
/// owns an `OutboundBacklog`, bound to the peer's account, released by the socket's per-write
/// completion, and emptied when the channel closes or the room socket dies.
@Suite struct RelayBacklogAccountingTests {
    private func inbound(_ payload: Data, from deviceID: String) -> RelayWebSocket.Message {
        .binary(RelayEnvelope.wrap(WireFraming.frame(payload), tag: RelayEnvelope.tag(forDeviceID: deviceID)))
    }

    /// A started listener over `socket` plus a consumer that records every accepted channel.
    /// Redials fail (and back off for a minute) so a dropped socket stays dropped.
    private func startListener(
        _ socket: ManualRoomSocket
    ) async throws -> (listener: RelayListener, box: ChannelBox, consumer: Task<Void, Never>) {
        let first = DialOnce(socket)
        let listener = RelayListener(
            dial: { try first.take() }, retryDelay: { _ in .seconds(60) })
        try await listener.connect()
        let accepted = try listener.start()
        let box = ChannelBox()
        let consumer = Task { for await channel in accepted { box.add(channel) } }
        return (listener, box, consumer)
    }

    private final class DialOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var socket: ManualRoomSocket?
        init(_ socket: ManualRoomSocket) { self.socket = socket }
        func take() throws -> ManualRoomSocket {
            try lock.withLock {
                guard let socket else { throw RelayAPI.Error.socketClosed }
                self.socket = nil
                return socket
            }
        }
    }

    private func waitUntil(_ condition: @Sendable () -> Bool) async -> Bool {
        for _ in 0..<300 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private func open(
        _ socket: ManualRoomSocket, _ box: ChannelBox, device: String, expecting index: Int
    ) async -> (any FrameChannel)? {
        socket.push(inbound(Data([UInt8(index)]), from: device))
        guard await waitUntil({ box.count > index }) else { return nil }
        return box.get(index)
    }

    private func framedSize(_ payload: Data) -> Int { WireFraming.frame(payload).count }

    @Test func protocolDefaultCompletesAfterSend() {
        let socket = PlainRoomSocket()
        let completed = LockedCounter()
        socket.send(Data([1, 2, 3]), onWritten: { completed.increment() })
        socket.send(Data([4]), onWritten: nil)
        #expect(socket.sendCount == 2)
        #expect(completed.value == 1)
    }

    @Test func eachChannelReportsItsOwnBacklog() async throws {
        let socket = ManualRoomSocket()
        let (listener, box, consumer) = try await startListener(socket)
        defer { consumer.cancel(); listener.stop() }

        let a = try #require(await open(socket, box, device: "phone-A", expecting: 0))
        let b = try #require(await open(socket, box, device: "phone-B", expecting: 1))
        #expect(a.outboundBacklogBytes == 0)
        #expect(b.outboundBacklogBytes == 0)

        let small = Data(repeating: 1, count: 10)
        let large = Data(repeating: 2, count: 1_000)
        a.send(small)
        a.send(large)
        b.send(small)
        #expect(a.outboundBacklogBytes == framedSize(small) + framedSize(large))
        #expect(b.outboundBacklogBytes == framedSize(small))
        #expect(socket.sent.count == 3)

        // Completions run in send order: A's small frame, then A's large, then B's.
        socket.completeNext()
        #expect(a.outboundBacklogBytes == framedSize(large))
        #expect(b.outboundBacklogBytes == framedSize(small))
        socket.completeAll()
        #expect(a.outboundBacklogBytes == 0)
        #expect(b.outboundBacklogBytes == 0)
    }

    @Test func accountIsChargedUntilTheSocketCompletesTheWrite() async throws {
        let socket = ManualRoomSocket()
        let (listener, box, consumer) = try await startListener(socket)
        defer { consumer.cancel(); listener.stop() }
        let channel = try #require(await open(socket, box, device: "phone-A", expecting: 0))

        let budget = OutboundByteBudget()
        let account = budget.account(peer: "phone-A")
        channel.bindOutboundAccount(account)

        let frame = Data(repeating: 7, count: 4_096)
        channel.send(frame)
        channel.send(frame)
        #expect(account.inFlightBytes == 2 * framedSize(frame))
        #expect(budget.snapshot().processInFlight == 2 * framedSize(frame))

        socket.completeNext()
        #expect(account.inFlightBytes == framedSize(frame))
        socket.completeNext()
        #expect(account.inFlightBytes == 0)
        #expect(budget.snapshot().processCharged == 0)
    }

    @Test func bindingMovesAlreadyPendingBytesOntoTheAccount() async throws {
        let socket = ManualRoomSocket()
        let (listener, box, consumer) = try await startListener(socket)
        defer { consumer.cancel(); listener.stop() }
        let channel = try #require(await open(socket, box, device: "phone-A", expecting: 0))

        let frame = Data(repeating: 3, count: 512)
        channel.send(frame)
        let budget = OutboundByteBudget()
        let account = budget.account(peer: "phone-A")
        #expect(account.inFlightBytes == 0)
        channel.bindOutboundAccount(account)
        #expect(account.inFlightBytes == framedSize(frame))

        socket.completeAll()
        #expect(account.inFlightBytes == 0)
    }

    @Test func closingTheChannelReleasesWhatTheSocketStillHolds() async throws {
        let socket = ManualRoomSocket()
        let (listener, box, consumer) = try await startListener(socket)
        defer { consumer.cancel(); listener.stop() }
        let channel = try #require(await open(socket, box, device: "phone-A", expecting: 0))

        let budget = OutboundByteBudget()
        let account = budget.account(peer: "phone-A")
        channel.bindOutboundAccount(account)
        channel.send(Data(repeating: 9, count: 2_048))
        #expect(account.inFlightBytes > 0)

        channel.close()
        #expect(account.inFlightBytes == 0)
        #expect(channel.outboundBacklogBytes == 0)

        // A late completion for the already-released bytes must not drive anything negative, and a
        // send after close charges nothing.
        socket.completeAll()
        channel.send(Data(repeating: 9, count: 100))
        #expect(account.inFlightBytes == 0)
        #expect(channel.outboundBacklogBytes == 0)
    }

    @Test func roomSocketDeathReleasesEveryChannelsBytes() async throws {
        let socket = ManualRoomSocket()
        let (listener, box, consumer) = try await startListener(socket)
        defer { consumer.cancel(); listener.stop() }
        let a = try #require(await open(socket, box, device: "phone-A", expecting: 0))
        let b = try #require(await open(socket, box, device: "phone-B", expecting: 1))

        let budget = OutboundByteBudget()
        let accountA = budget.account(peer: "phone-A")
        let accountB = budget.account(peer: "phone-B")
        a.bindOutboundAccount(accountA)
        b.bindOutboundAccount(accountB)
        a.send(Data(repeating: 1, count: 3_000))
        b.send(Data(repeating: 2, count: 5_000))
        #expect(budget.snapshot().processInFlight > 0)

        // The socket dies with both writes parked: its completions never run.
        socket.drop()
        #expect(await waitUntil({ budget.snapshot().processCharged == 0 }))
        #expect(accountA.inFlightBytes == 0)
        #expect(accountB.inFlightBytes == 0)
        #expect(a.outboundBacklogBytes == 0)
        #expect(b.outboundBacklogBytes == 0)
    }

    @Test func aChannelOnADeadRoomSocketLeavesTheAccountAtZero() async throws {
        let socket = ManualRoomSocket()
        let (listener, box, consumer) = try await startListener(socket)
        defer { consumer.cancel(); listener.stop() }
        let channel = try #require(await open(socket, box, device: "phone-A", expecting: 0))

        let budget = OutboundByteBudget()
        let account = budget.account(peer: "phone-A")
        channel.bindOutboundAccount(account)

        socket.drop()
        #expect(await waitUntil({ !listener.isConnected }))

        // Nothing is left to write to: sends neither stick on the account nor on the channel.
        for _ in 0..<8 { channel.send(Data(repeating: 5, count: 64 * 1024)) }
        #expect(account.inFlightBytes == 0)
        #expect(budget.snapshot().processCharged == 0)
        #expect(channel.outboundBacklogBytes == 0)
        #expect(socket.pendingCompletions == 0)
    }

    @Test func listenerWithoutASocketCompletesAWriteImmediately() async throws {
        // A channel whose listener lost the socket but is not yet finished (the window between the
        // socket nil-ing and the channel's finish) must not leave the bytes pending.
        let socket = ManualRoomSocket()
        let (listener, box, consumer) = try await startListener(socket)
        defer { consumer.cancel(); listener.stop() }
        let channel = try #require(await open(socket, box, device: "phone-A", expecting: 0))
        let budget = OutboundByteBudget()
        let account = budget.account(peer: "phone-A")
        channel.bindOutboundAccount(account)

        listener.stop()
        channel.send(Data(repeating: 4, count: 1_000))
        #expect(account.inFlightBytes == 0)
        #expect(channel.outboundBacklogBytes == 0)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
