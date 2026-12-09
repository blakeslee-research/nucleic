import Foundation
import Testing

@testable import HydrangeaProtocol

#if !os(Windows)
/// `UDPSocket.receive` waits on socket readiness (a Dispatch read source) instead of sleeping in
/// 50 ms slices (OPT-0.1a). Loopback only; every socket is closed by the test that opened it.
@Suite struct UDPSocketReadinessTests {
    private func loopbackPair() throws -> (receiver: UDPSocket, sender: UDPSocket, target: UDPEndpoint) {
        let receiver = try UDPSocket(port: 0, bindAddress: "127.0.0.1")
        let sender = try UDPSocket(port: 0, bindAddress: "127.0.0.1")
        return (receiver, sender, .v4(ip: "127.0.0.1", port: receiver.localPort))
    }

    /// The loop `receive` used before OPT-0.1a, kept here as the control: poll in 50 ms slices.
    private func pollingReceive(
        _ socket: UDPSocket, deadline: ContinuousClock.Instant
    ) async throws -> ContinuousClock.Instant? {
        let clock = ContinuousClock()
        while true {
            try Task.checkCancellation()
            if socket.tryReceive() != nil { return clock.now }
            let now = clock.now
            guard now < deadline else { return nil }
            try await clock.sleep(for: min(Duration.milliseconds(50), deadline - now))
        }
    }

    @Test func datagramWakesTheReceiverWithoutPolling() async throws {
        let (receiver, sender, target) = try loopbackPair()
        let (control, controlSender, controlTarget) = try loopbackPair()
        defer {
            receiver.closeSocket(); sender.closeSocket()
            control.closeSocket(); controlSender.closeSocket()
        }
        let clock = ContinuousClock()

        // Per trial the same instant sends one datagram to the readiness receiver and to a control
        // socket drained by the old 50 ms polling loop, 5 ms after both started waiting. The
        // polling loop sleeps out its slice (it returns ≈45 ms late); the readiness wait returns as
        // soon as the datagram lands. Comparing the two in the same trial keeps the test valid when
        // the machine is loaded: absolute latencies inflate for both.
        var readinessFirst = 0
        let trials = 15
        for trial in 0..<trials {
            let reader = Task { () -> ContinuousClock.Instant? in
                let packet = try await receiver.receive(deadline: clock.now + .seconds(10))
                #expect(packet?.data == Data("ping-\(trial)".utf8))
                return clock.now
            }
            let polled = Task { try await self.pollingReceive(control, deadline: clock.now + .seconds(10)) }
            try await clock.sleep(for: .milliseconds(5))
            try sender.send(Data("ping-\(trial)".utf8), to: target)
            try controlSender.send(Data("ping-\(trial)".utf8), to: controlTarget)
            let (readyAt, polledAt) = try await (reader.value, polled.value)
            if let readyAt, let polledAt, readyAt < polledAt { readinessFirst += 1 }
        }
        #expect(readinessFirst >= 12, "readiness beat the 50 ms polling loop in only \(readinessFirst) of \(trials) trials")
    }

    @Test func cancellationEndsTheWaitPromptly() async throws {
        let (receiver, sender, _) = try loopbackPair()
        defer { receiver.closeSocket(); sender.closeSocket() }
        let clock = ContinuousClock()

        let reader = Task { try await receiver.receive(deadline: clock.now + .seconds(30)) }
        try await clock.sleep(for: .milliseconds(50))
        let cancelledAt = clock.now
        reader.cancel()
        do {
            _ = try await reader.value
            Issue.record("receive returned instead of throwing on cancellation")
        } catch is CancellationError {
            #expect(clock.now - cancelledAt < .seconds(5))
        }
    }

    @Test func deadlineEndsTheWaitWithNil() async throws {
        let (receiver, sender, _) = try loopbackPair()
        defer { receiver.closeSocket(); sender.closeSocket() }
        let clock = ContinuousClock()

        let start = clock.now
        let packet = try await receiver.receive(deadline: start + .milliseconds(120))
        let elapsed = clock.now - start
        #expect(packet == nil)
        // Lower bound: not before the deadline. Upper bound is only "does not hang": the whole
        // module runs in parallel and the cooperative pool can be busy (2.8 s was seen).
        #expect(elapsed >= .milliseconds(115) && elapsed < .seconds(10), "returned after \(elapsed)")
    }

    @Test func closingTheSocketEndsTheWait() async throws {
        let (receiver, sender, _) = try loopbackPair()
        defer { sender.closeSocket() }
        let clock = ContinuousClock()

        let reader = Task { try await receiver.receive(deadline: clock.now + .seconds(30)) }
        try await clock.sleep(for: .milliseconds(50))
        let closedAt = clock.now
        receiver.closeSocket()
        do {
            _ = try await reader.value
            Issue.record("receive returned instead of throwing on a closed socket")
        } catch let error as UDPSocket.SocketError {
            #expect(error == .closed)
            // Woken by `closeSocket()` itself: the receiver waits up to 30 s, so a bound far below that shows the wake (loose, for a loaded machine).
            #expect(clock.now - closedAt < .seconds(5))
        }
    }

    @Test func noDatagramIsMissedWhileSendsRaceTheWait() async throws {
        let (receiver, sender, target) = try loopbackPair()
        defer { receiver.closeSocket(); sender.closeSocket() }
        let clock = ContinuousClock()
        let total = 300

        let collector = Task { () -> Int in
            var seen = 0
            let deadline = clock.now + .seconds(10)
            while seen < total, let _ = try await receiver.receive(deadline: deadline) { seen += 1 }
            return seen
        }
        // Small bursts with sub-millisecond gaps land on both sides of the receiver's
        // `tryReceive` → wait transition.
        for i in 0..<total {
            try sender.send(Data("d\(i)".utf8), to: target)
            if i % 7 == 0 { try await clock.sleep(for: .microseconds(300)) }
        }
        #expect(try await collector.value == total)
    }
}
#endif
