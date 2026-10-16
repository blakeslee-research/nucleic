import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@Suite("C5 output ring, assembler and pump")
struct LeaseExecRingTests {
    typealias F = LeaseFixtures

    private func bytes(_ count: Int, from start: Int = 0) -> Data {
        Data((start..<(start + count)).map { UInt8(truncatingIfNeeded: $0) })
    }

    @Test("a full ring takes only what fits, which back-pressures the pipe")
    func backPressure() {
        var ring = LeaseExecRing(capacity: 10)
        #expect(ring.append(bytes(6), to: .stdout) == 6)
        #expect(ring.append(bytes(6), to: .stderr) == 4)
        #expect(ring.isFull)
        #expect(ring.append(bytes(1), to: .stdout) == 0)
        // Sending frees nothing; only an acknowledgement does.
        while ring.nextChunk(maxBytes: 4) != nil {}
        #expect(ring.isFull)
        ring.acknowledge(.stdout, through: 4)
        #expect(ring.freeBytes == 4)
        #expect(ring.written(.stdout) == 6)
        #expect(ring.written(.stderr) == 4)
        #expect(ring.acknowledged(.stdout) == 4)
    }

    @Test("chunks interleave the streams in write order and respect the frame size")
    func chunks() {
        var ring = LeaseExecRing(capacity: 100)
        ring.append(bytes(5), to: .stdout)
        ring.append(bytes(3, from: 50), to: .stderr)
        let first = ring.nextChunk(maxBytes: 4)
        #expect(first == .init(stream: .stdout, offset: 0, bytes: bytes(4), isResend: false))
        #expect(ring.nextChunk(maxBytes: 4)
            == .init(stream: .stderr, offset: 0, bytes: bytes(3, from: 50), isResend: false))
        #expect(ring.nextChunk(maxBytes: 4)
            == .init(stream: .stdout, offset: 4, bytes: bytes(1, from: 4), isResend: false))
        #expect(ring.nextChunk(maxBytes: 4) == nil)
        #expect(!ring.hasUnsent)
    }

    @Test("a rewind re-sends from the acknowledged offset, flagged as a re-send")
    func rewind() {
        var ring = LeaseExecRing(capacity: 100)
        ring.append(bytes(10), to: .stdout)
        _ = ring.nextChunk(maxBytes: 100)
        ring.acknowledge(.stdout, through: 6)
        ring.rewind()
        #expect(ring.nextChunk(maxBytes: 100)
            == .init(stream: .stdout, offset: 6, bytes: bytes(4, from: 6), isResend: true))
        ring.append(bytes(2, from: 10), to: .stdout)
        #expect(ring.nextChunk(maxBytes: 100)
            == .init(stream: .stdout, offset: 10, bytes: bytes(2, from: 10), isResend: false))
        ring.acknowledge(LeaseOutputPosition(leaseID: F.id(1), execID: F.id(2), stdout: 99, stderr: 0))
        #expect(ring.isFullyAcknowledged)
    }

    @Test("the assembler delivers each byte once, in order, and refuses a gap")
    func assembler() {
        var assembler = LeaseOutputAssembler()
        #expect(assembler.accept(.stdout, offset: 0, bytes: bytes(4)) == .bytes(bytes(4)))
        #expect(assembler.accept(.stdout, offset: 2, bytes: bytes(4, from: 2)) == .bytes(bytes(2, from: 4)))
        #expect(assembler.accept(.stdout, offset: 0, bytes: bytes(6)) == .duplicate)
        #expect(assembler.accept(.stdout, offset: 9, bytes: bytes(1)) == .gap(expected: 6))
        #expect(assembler.accept(.stderr, offset: 0, bytes: Data()) == .duplicate)
        #expect(assembler.position(leaseID: F.id(1), execID: F.id(2))
            == LeaseOutputPosition(leaseID: F.id(1), execID: F.id(2), stdout: 6, stderr: 0))
    }

    @Test("after a resync the pump leads with a replace, even with nothing buffered")
    func pumpReplace() {
        var pump = LeaseOutputPump(ringCapacity: 64, maxFrameBytes: 8)
        pump.start(leaseID: F.id(1), execID: F.id(10))
        pump.append(bytes(12), to: .stdout, leaseID: F.id(1), execID: F.id(10))
        #expect(pump.nextFrame()?.mode == .append)
        #expect(pump.nextFrame()?.mode == .append)
        #expect(pump.nextFrame() == nil)
        pump.acknowledge(LeaseChannelAck(outputs: [
            LeaseOutputPosition(leaseID: F.id(1), execID: F.id(10), stdout: 8, stderr: 0),
        ]))
        pump.resync()
        let replay = pump.nextFrame()
        #expect(replay?.mode == .replace)
        #expect(replay?.header.offset == 8)
        #expect(replay?.bytes == bytes(4, from: 8))
        pump.acknowledge(LeaseChannelAck(outputs: [
            LeaseOutputPosition(leaseID: F.id(1), execID: F.id(10), stdout: 12, stderr: 0),
        ]))
        #expect(pump.isDrained(leaseID: F.id(1), execID: F.id(10)))
        pump.resync()
        #expect(pump.nextFrame() == .init(
            header: LeaseExecOutputHeader(
                leaseID: F.id(1), execID: F.id(10), stream: .stdout, offset: 12),
            mode: .replace, bytes: Data()))
        #expect(pump.nextFrame() == nil)
        pump.finish(leaseID: F.id(1))
        #expect(pump.ring(leaseID: F.id(1), execID: F.id(10)) == nil)
        #expect(pump.append(bytes(1), to: .stdout, leaseID: F.id(1), execID: F.id(10)) == 0)
    }
}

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

    @Test("a ring at capacity stalls the producer until the borrower acknowledges")
    func backPressureAcrossTheChannel() throws {
        var harness = Harness(
            channel: WorkspaceLeaseLoopback(epoch: F.epoch, window: 2),
            pump: LeaseOutputPump(ringCapacity: 4096, maxFrameBytes: 1024))
        harness.pump.start(leaseID: F.id(1), execID: F.id(10))
        let all = payload(20_000, seed: 7)
        var offset = 0
        var stalls = 0
        while offset < all.count || !harness.pump.isDrained(leaseID: F.id(1), execID: F.id(10)) {
            if offset < all.count, harness.pump.canRead(leaseID: F.id(1), execID: F.id(10)) {
                // One pipe read; a short take means the ring filled and reading stops until the
                // borrower's acknowledgement frees space.
                let read = all.subdata(in: offset..<min(offset + 3000, all.count))
                let taken = harness.pump.append(
                    read, to: .stdout, leaseID: F.id(1), execID: F.id(10))
                offset += taken
                if taken < read.count {
                    stalls += 1
                    #expect(!harness.pump.canRead(leaseID: F.id(1), execID: F.id(10)))
                }
            }
            try harness.round()
        }
        #expect(stalls > 0)
        #expect(harness.received[F.id(10)]?[.stdout] == all)
        #expect(harness.gaps == 0)
    }

    @Test("a reopen on a new epoch is visible to the borrower table as a restart")
    func reopenOnNewEpoch() throws {
        var channel = WorkspaceLeaseLoopback(epoch: F.epoch)
        let (_, grant) = F.grantorWithLease()
        try channel.emit(.grant(grant))
        var borrower = WorkspaceLeaseBorrowerTable(borrowerDeviceID: F.borrower)
        borrower.offered(F.offer(F.id(1)), to: F.grantor, now: F.t0)
        for frame in channel.deliver() {
            _ = borrower.channelEpoch(frame.epoch, from: F.grantor, now: F.t0)
            _ = borrower.receive(try WorkspaceLeaseEvent(body: frame.body), from: F.grantor, now: F.t0)
        }
        #expect(borrower.leases(from: F.grantor).count == 1)
        channel.reopen(epoch: "boot-2")
        try channel.emit(.heartbeat(LeaseHeartbeat(grantorEpoch: "boot-2", leaseIDs: [])))
        let frame = try #require(channel.deliver().first)
        let effects = borrower.channelEpoch(frame.epoch, from: F.grantor, now: F.at(1))
        #expect(effects.count == 1)
        #expect(borrower.leases(from: F.grantor).isEmpty)
    }

    @Test("event frames survive an overflow; appends wait for the next replace")
    func eventsAreNeverDropped() throws {
        var channel = WorkspaceLeaseLoopback(epoch: F.epoch, window: 8)
        let header = LeaseExecOutputHeader(leaseID: F.id(1), execID: F.id(10), stream: .stdout, offset: 0)
        try channel.emit(.output(header), blob: Data([1]))
        try channel.emit(.revoked(WorkspaceLeaseEnd(leaseID: F.id(1), reason: .departing)))
        channel.forceOverflow()
        #expect(try channel.emit(.output(header), blob: Data([1])) == nil)
        let owesResync = channel.takeResync()
        #expect(owesResync)
        #expect(try channel.emit(.output(header), mode: .replace, blob: Data([1])) != nil)
        let modes = channel.deliver().map(\.mode)
        #expect(modes == [.event, .replace])
    }
}
