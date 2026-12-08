import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// The lossless-output contract over the fake transport: a producer that only emits while the
/// view has credit, a forced mux overflow mid-stream, and a borrower that acknowledges what it
/// holds. Every byte arrives exactly once (C5 plan §2.1, the P9 overflow drill's core).
@Suite("C5 lease channel over the loopback transport")
struct WorkspaceLeaseLoopbackTests {
    typealias F = LeaseFixtures

    /// Drives one round: emit while uncongested, deliver, assemble, ack every frame, send the
    /// borrower's position input, apply it.
    private struct Harness {
        var channel: WorkspaceLeaseLoopback
        var pump: LeaseOutputPump
        var assemblers: [UUID: LeaseOutputAssembler] = [:]
        var received: [UUID: [LeaseExecStream: Data]] = [:]
        var gaps = 0

        mutating func round(overflowAfterEmits: Int? = nil) throws {
            if channel.takeResync() { pump.resync() }
            var emitted = 0
            while !channel.isCongested, let frame = pump.nextFrame() {
                try channel.emit(.output(frame.header), mode: frame.mode, blob: frame.bytes)
                emitted += 1
                if emitted == overflowAfterEmits { channel.forceOverflow() }
            }
            if channel.takeResync() { pump.resync() }
            let frames = channel.deliver()
            var positions: [LeaseOutputPosition] = []
            for frame in frames {
                guard case .output(let header) = try WorkspaceLeaseEvent(body: frame.body) else {
                    continue
                }
                var assembler = assemblers[header.execID] ?? LeaseOutputAssembler()
                switch assembler.accept(header.stream, offset: header.offset, bytes: frame.blob ?? Data()) {
                case .bytes(let new):
                    received[header.execID, default: [:]][header.stream, default: Data()].append(new)
                case .duplicate: break
                case .gap: gaps += 1
                }
                assemblers[header.execID] = assembler
                positions.append(assembler.position(leaseID: header.leaseID, execID: header.execID))
                channel.acknowledge(throughSeq: frame.seq)
            }
            try channel.send(.ack(LeaseChannelAck(outputs: positions)))
            for input in channel.takeInputs() {
                if case .ack(let ack) = try WorkspaceLeaseInput(body: input.body) {
                    pump.acknowledge(ack)
                }
            }
        }
    }

    private func payload(_ count: Int, seed: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ seed) })
    }

    @Test("a forced overflow loses no byte and duplicates none, across two commands")
    func overflowIsLossless() throws {
        var harness = Harness(
            channel: WorkspaceLeaseLoopback(epoch: F.epoch, window: 3, appendCapBytes: 4096),
            pump: LeaseOutputPump(ringCapacity: 64 * 1024, maxFrameBytes: 1000))
        let commands = [F.id(10), F.id(11)]
        var expected: [UUID: [LeaseExecStream: Data]] = [:]
        for (index, execID) in commands.enumerated() {
            harness.pump.start(leaseID: F.id(1), execID: execID)
            for stream in [LeaseExecStream.stdout, .stderr] {
                let data = payload(9_000 + index * 777, seed: index * 2 + (stream == .stderr ? 1 : 0))
                #expect(harness.pump.append(data, to: stream, leaseID: F.id(1), execID: execID)
                    == data.count)
                expected[execID, default: [:]][stream] = data
            }
        }
        try harness.round(overflowAfterEmits: 2)
        #expect(harness.channel.discardedFrames > 0)
        var rounds = 0
        while commands.contains(where: { !harness.pump.isDrained(leaseID: F.id(1), execID: $0) }) {
            try harness.round(overflowAfterEmits: rounds == 3 ? 1 : nil)
            rounds += 1
            #expect(rounds < 500)
            if rounds >= 500 { break }
        }
        #expect(harness.received == expected)
    }

}
