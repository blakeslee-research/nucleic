import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaNode

/// A room socket that replays scripted messages, then stays open (or closes) as told.
private final class ScriptedRoomSocket: RelayRoomSocket, @unchecked Sendable {
    private let stream: AsyncStream<RelayWebSocket.Message>
    private let continuation: AsyncStream<RelayWebSocket.Message>.Continuation
    private let lock = NSLock()
    private var closedFlag = false

    init(_ messages: [RelayWebSocket.Message], thenClose: Bool) {
        (stream, continuation) = AsyncStream.makeStream()
        for message in messages { continuation.yield(message) }
        if thenClose { continuation.finish() }
    }

    var closed: Bool { lock.withLock { closedFlag } }
    func messages() -> AsyncStream<RelayWebSocket.Message> { stream }
    func send(_ data: Data) {}
    func close() {
        lock.withLock { closedFlag = true }
        continuation.finish()
    }
}

@Suite struct HydrangeaRelayPresenceProbeTests {
    private let base = URL(string: "https://relay.example")!

    private func presence(_ roles: [String]) -> RelayWebSocket.Message {
        let peers = roles.enumerated()
            .map { #"{"deviceId":"d\#($0.offset)","role":"\#($0.element)"}"# }
            .joined(separator: ",")
        return .text(#"{"t":"presence","peers":[\#(peers)]}"#)
    }

    /// The timeout never fires unless the test wants it to.
    private static let neverTimesOut: @Sendable (Duration) async throws -> Void = { _ in
        try await Task.sleep(for: .seconds(3600))
    }

    @Test func emptyRoomMeansTheHostIsGone() async {
        let socket = ScriptedRoomSocket([presence(["client"])], thenClose: false)
        let probe = HydrangeaRelayPresenceProbe(sleep: Self.neverTimesOut) { _, _ in socket }
        #expect(await probe.probe(base: base, membershipToken: "t") == .hostAbsent)
        #expect(socket.closed)
    }

    @Test func aHostSocketMeansItIsAlive() async {
        let socket = ScriptedRoomSocket([presence(["client", "host"])], thenClose: false)
        let probe = HydrangeaRelayPresenceProbe(sleep: Self.neverTimesOut) { _, _ in socket }
        #expect(await probe.probe(base: base, membershipToken: "t") == .hostPresent)
    }

    @Test func framesBeforePresenceAreSkipped() async {
        let socket = ScriptedRoomSocket(
            [.binary(Data([1, 2])), .text("not presence"), presence([])], thenClose: false)
        let probe = HydrangeaRelayPresenceProbe(sleep: Self.neverTimesOut) { _, _ in socket }
        #expect(await probe.probe(base: base, membershipToken: "t") == .hostAbsent)
    }

    @Test func noAnswerIsUnreachableNeverAbsent() async {
        // Virtual time: the timeout elapses at once, and the room never reports presence.
        let socket = ScriptedRoomSocket([], thenClose: false)
        let probe = HydrangeaRelayPresenceProbe(sleep: { _ in }) { _, _ in socket }
        guard case .unreachable = await probe.probe(base: base, membershipToken: "t") else {
            Issue.record("a silent room must not read as an absent host")
            return
        }
        #expect(socket.closed)
    }

    @Test func aRoomThatClosesEarlyIsUnreachable() async {
        let socket = ScriptedRoomSocket([], thenClose: true)
        let probe = HydrangeaRelayPresenceProbe(sleep: Self.neverTimesOut) { _, _ in socket }
        guard case .unreachable = await probe.probe(base: base, membershipToken: "t") else {
            Issue.record("a closed room must not read as an absent host")
            return
        }
    }

    @Test func failingToJoinIsUnreachable() async {
        struct Refused: Error {}
        let probe = HydrangeaRelayPresenceProbe(sleep: Self.neverTimesOut) { _, _ in throw Refused() }
        guard case .unreachable = await probe.probe(base: base, membershipToken: "t") else {
            Issue.record("a refused join must not read as an absent host")
            return
        }
    }
}
