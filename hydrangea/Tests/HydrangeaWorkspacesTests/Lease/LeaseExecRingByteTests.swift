import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// C5 §8.19: the exec ring, the assembler and the pump know bytes, never lines.
@Suite("C5 output ring: byte offsets end to end")
struct LeaseExecRingByteTests {
    typealias F = LeaseFixtures

    /// Bytes a line-based layer would have mangled: NULs, CRs, bare LFs, no final newline.
    private static let awkward = Data([
        0x61, 0x00, 0x62, 0x0D, 0x0A, 0x63, 0x0D, 0x0D, 0x0A, 0x0A, 0x00, 0x00, 0x64, 0xFF, 0xFE, 0x65,
    ])

    private func random(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) })
    }

    @Test("chunks are cut at any byte and their offsets count bytes, so the stream reassembles exactly")
    func offsetsAreBytes() {
        var ring = LeaseExecRing(capacity: 1_000)
        ring.append(Self.awkward, to: .stdout)
        var assembler = LeaseOutputAssembler()
        var out = Data()
        var next: UInt64 = 0
        while let chunk = ring.nextChunk(maxBytes: 3) {
            #expect(chunk.offset == next, "each chunk starts where the last ended")
            next += UInt64(chunk.bytes.count)
            if case .bytes(let fresh) = assembler.accept(chunk.stream, offset: chunk.offset, bytes: chunk.bytes) {
                out.append(fresh)
            }
        }
        #expect(out == Self.awkward)
        #expect(next == UInt64(Self.awkward.count))
        #expect(ring.written(.stdout) == UInt64(Self.awkward.count))
    }

    @Test("a resend that overlaps what the borrower has delivers only the new bytes")
    func overlappingResend() {
        var assembler = LeaseOutputAssembler()
        let data = Self.awkward
        #expect(assembler.accept(.stdout, offset: 0, bytes: Data(data.prefix(7))) == .bytes(Data(data.prefix(7))))
        // A resync re-sent from byte 4: bytes 4..<7 are a duplicate, 7... are new.
        #expect(assembler.accept(.stdout, offset: 4, bytes: Data(data.dropFirst(4)))
            == .bytes(Data(data.dropFirst(7))))
        #expect(assembler.received(.stdout) == UInt64(data.count))
        #expect(assembler.accept(.stdout, offset: 0, bytes: data) == .duplicate)
        #expect(assembler.accept(.stdout, offset: UInt64(data.count) + 5, bytes: Data([1])) == .gap(expected: UInt64(data.count)))
    }

    @Test("after a resync the pump resumes at the exact acknowledged byte offset, mid-line and mid-NUL-run")
    func resyncResumesAtTheAcknowledgedOffset() throws {
        let lease = F.id(1)
        let exec = F.id(2)
        var pump = LeaseOutputPump(ringCapacity: 1_000, maxFrameBytes: 4)
        pump.start(leaseID: lease, execID: exec)
        pump.append(Self.awkward, to: .stdout, leaseID: lease, execID: exec)
        var assembler = LeaseOutputAssembler()
        var out = Data()

        // Two frames go out and arrive; the third is lost with the mux's discard.
        for _ in 0..<2 {
            let next = pump.nextFrame()
            let frame = try #require(next)
            if case .bytes(let fresh) = assembler.accept(
                frame.header.stream, offset: frame.header.offset, bytes: frame.bytes) { out.append(fresh) }
        }
        _ = pump.nextFrame()
        #expect(assembler.received(.stdout) == 8)
        pump.acknowledge(LeaseChannelAck(outputs: [assembler.position(leaseID: lease, execID: exec)]))
        pump.resync()

        var first = true
        while let frame = pump.nextFrame() {
            if first {
                #expect(frame.mode == .replace, "a resync leads with a replace")
                #expect(frame.header.offset == 8, "and resumes at the acknowledged byte")
                first = false
            }
            if case .bytes(let fresh) = assembler.accept(
                frame.header.stream, offset: frame.header.offset, bytes: frame.bytes) { out.append(fresh) }
        }
        #expect(out == Self.awkward)
    }

    @Test("a stream of several megabytes crosses a small ring, byte for byte, with resyncs on the way")
    func multiMegabyteStream() {
        let payload = random(3 * 1024 * 1024 + 17)
        let lease = F.id(3)
        let exec = F.id(4)
        var pump = LeaseOutputPump(ringCapacity: 512 * 1024, maxFrameBytes: 100_000)
        pump.start(leaseID: lease, execID: exec)
        var assembler = LeaseOutputAssembler()
        var out = Data()
        var produced = 0
        var frames = 0
        var lost = false
        var rounds = 0
        // A producer that offers a chunk bigger than the ring's room (a 1.5 MiB write), keeps the
        // rest, and goes on once an acknowledgement frees space.
        var pending = Data()
        while out.count < payload.count {
            rounds += 1
            #expect(rounds < 100_000, "the stream makes progress")
            if rounds >= 100_000 { break }
            if pending.isEmpty, produced < payload.count {
                let size = min(1_572_864, payload.count - produced)
                pending = Data(payload[produced..<(produced + size)])
                produced += size
            }
            if !pending.isEmpty {
                let taken = pump.append(pending, to: .stdout, leaseID: lease, execID: exec)
                pending = pending.dropFirst(taken)
            }
            // The view sends what it has credit for: three frames, then the borrower acks.
            var sent = 0
            while sent < 3, let frame = pump.nextFrame() {
                sent += 1
                frames += 1
                // Every 20th frame is lost (the mux discards), and the batch ends in a resync.
                if frames % 20 == 0 {
                    lost = true
                    continue
                }
                if case .bytes(let fresh) = assembler.accept(
                    frame.header.stream, offset: frame.header.offset, bytes: frame.bytes) { out.append(fresh) }
            }
            pump.acknowledge(LeaseChannelAck(outputs: [assembler.position(leaseID: lease, execID: exec)]))
            if lost {
                pump.resync()
                lost = false
            }
        }
        #expect(out == payload)
        #expect(assembler.received(.stdout) == UInt64(payload.count))
        #expect(pump.ring(leaseID: lease, execID: exec)?.isFullyAcknowledged == true)
    }

    @Test("stdout and stderr keep their own byte offsets and their own order")
    func streamsAreIndependent() {
        var ring = LeaseExecRing(capacity: 100)
        ring.append(Data("out-1\n".utf8), to: .stdout)
        ring.append(Data("err\u{0}".utf8), to: .stderr)
        ring.append(Data("out-2".utf8), to: .stdout)
        var assembler = LeaseOutputAssembler()
        var streams: [LeaseExecStream: Data] = [:]
        while let chunk = ring.nextChunk(maxBytes: 100) {
            if case .bytes(let fresh) = assembler.accept(chunk.stream, offset: chunk.offset, bytes: chunk.bytes) {
                streams[chunk.stream, default: Data()].append(fresh)
            }
        }
        #expect(streams[.stdout] == Data("out-1\nout-2".utf8))
        #expect(streams[.stderr] == Data("err\u{0}".utf8))
        #expect(assembler.received(.stdout) == 11)
        #expect(assembler.received(.stderr) == 4)
    }
}
