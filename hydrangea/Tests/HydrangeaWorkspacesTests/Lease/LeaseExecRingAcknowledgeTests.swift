import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// OPT-0.7.2: acknowledging output moves a head index (the storage compacts only once the dead
/// prefix outweighs what is live), and the pump mutates its rings in place, so neither an ack nor
/// an append copies the whole ring. The cost tests compare a large ring against a small control
/// measured in the same test, never against a fixed time.
@Suite("C5 output ring: acknowledging and appending do not copy the ring (OPT-0.7.2)", .serialized)
struct LeaseExecRingAcknowledgeTests {
    private func pattern(_ count: Int, seed: Int = 0) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: ($0 &+ seed) &* 31 &+ ($0 >> 9)) })
    }

    /// The fastest of three runs of `body` on a fresh `setup()` value, in seconds; only `body` is
    /// timed.
    private func fastest<T>(_ setup: () -> T, _ body: (inout T) -> Void) -> Double {
        var best = Double.infinity
        for _ in 0..<3 {
            var value = setup()
            let start = ContinuousClock.now
            body(&value)
            let elapsed = ContinuousClock.now - start
            best = min(best, Double(elapsed.components.seconds)
                + Double(elapsed.components.attoseconds) / 1e18)
        }
        return best
    }

    /// Whether a large case stays within a small multiple of its small control: an O(1) step
    /// does (about 1x); an O(ring) step is about `ratio` times slower.
    /// (Measured on Linux, debug: in place, both about 2 ms; copy-out with 8 MiB buffered about
    /// 90 ms. The 20 ms floor keeps a loaded machine's noise from failing the in-place case.)
    private func flat(large: Double, small: Double) -> Bool {
        large <= max(small * 8, 0.02)
    }

    // MARK: - Cost

    @Test("Acknowledging a byte at a time costs the same on a 4 MiB ring as on a 64 KiB one")
    func acknowledgeIsConstantTime() {
        let acks = 1_000
        func run(ringBytes: Int) -> Double {
            let elapsed = fastest({
                var ring = LeaseExecRing(capacity: 8 * 1024 * 1024)
                ring.append(Data(repeating: 0x41, count: ringBytes), to: .stdout)
                return ring
            }, { ring in
                for offset in 1...acks { ring.acknowledge(.stdout, through: UInt64(offset)) }
            })
            return elapsed
        }
        let small = run(ringBytes: 64 * 1024)
        let large = run(ringBytes: 4 * 1024 * 1024)
        print("OPT-0.7 measure: ring 1000 one-byte acks: 64 KiB \(small) s, 4 MiB \(large) s")
        #expect(flat(large: large, small: small), "large \(large) s vs small \(small) s")
    }

    @Test("The pump's appends and acks cost the same with 8 MiB buffered as with 64 KiB")
    func pumpAppendAndAckAreInPlace() {
        let leaseID = UUID()
        let execID = UUID()
        let steps = 400
        let acks = (1...steps).map { step in
            LeaseChannelAck(outputs: [LeaseOutputPosition(
                leaseID: leaseID, execID: execID, stdout: UInt64(step), stderr: 0)])
        }
        let one = Data([0x41])
        func run(buffered: Int) -> Double {
            fastest({
                var pump = LeaseOutputPump(ringCapacity: 16 * 1024 * 1024)
                pump.start(leaseID: leaseID, execID: execID)
                pump.append(
                    Data(repeating: 0x41, count: buffered), to: .stdout, leaseID: leaseID,
                    execID: execID)
                return pump
            }, { pump in
                for ack in acks {
                    pump.append(one, to: .stdout, leaseID: leaseID, execID: execID)
                    pump.acknowledge(ack)
                }
            })
        }
        let small = run(buffered: 64 * 1024)
        let large = run(buffered: 8 * 1024 * 1024)
        print("OPT-0.7 measure: pump 400 appends + 400 acks: 64 KiB \(small) s, 8 MiB \(large) s")
        #expect(flat(large: large, small: small), "large \(large) s vs small \(small) s")
    }

    // MARK: - Behaviour unchanged

    @Test("Bytes, offsets, back-pressure and late acks behave as before across compactions")
    func behaviourAcrossCompaction() {
        let payload = pattern(300_000, seed: 7)
        var ring = LeaseExecRing(capacity: 200_000)
        // Back-pressure: only what fits is taken.
        #expect(ring.append(payload, to: .stdout) == 200_000)
        #expect(ring.isFull)
        var received = Data()
        var taken = 200_000
        var acked: UInt64 = 0
        while received.count < payload.count {
            guard let chunk = ring.nextChunk(maxBytes: 7_001) else {
                // Everything sent: acknowledge a part (crossing the compaction floor often), take more.
                acked = min(acked + 50_003, ring.written(.stdout))
                ring.acknowledge(.stdout, through: acked)
                ring.acknowledge(.stdout, through: acked / 2)          // a late, lower ack: ignored
                #expect(ring.acknowledged(.stdout) == acked)
                #expect(ring.bufferedBytes == Int(ring.written(.stdout) - acked))
                if taken < payload.count {
                    taken += ring.append(Data(payload[taken...]), to: .stdout)
                }
                continue
            }
            #expect(chunk.offset == UInt64(received.count), "offsets stay byte offsets")
            #expect(!chunk.isResend)
            received.append(chunk.bytes)
        }
        #expect(received == payload)

        // A resync re-sends from the acknowledgement, byte-exact, after the storage compacted.
        ring.rewind()
        let again = ring.nextChunk(maxBytes: 1 << 30)
        #expect(again?.offset == acked)
        #expect(again?.bytes == Data(payload[Int(acked)...]))
        #expect(again?.isResend == true)

        // An ack past what was written is clamped; the ring is then empty and fully acknowledged.
        ring.acknowledge(.stdout, through: .max)
        #expect(ring.isFullyAcknowledged)
        #expect(ring.written(.stdout) == UInt64(payload.count))
        #expect(ring.nextChunk(maxBytes: 10) == nil)
    }

    @Test("Two rings with the same stream state are equal, wherever their storage compacted")
    func equalityIsLogical() {
        let payload = pattern(200_000)
        var compacted = LeaseExecRing(capacity: 1 << 20)
        compacted.append(payload, to: .stdout)
        _ = compacted.nextChunk(maxBytes: 1 << 30)
        compacted.acknowledge(.stdout, through: 150_000)     // compacts (dead >= live, >= 64 KiB)
        var lazy = LeaseExecRing(capacity: 1 << 20)
        lazy.append(payload, to: .stdout)
        _ = lazy.nextChunk(maxBytes: 1 << 30)
        for offset in stride(from: 10_000, through: 150_000, by: 10_000) {
            lazy.acknowledge(.stdout, through: UInt64(offset))
        }
        #expect(compacted == lazy)
        lazy.acknowledge(.stdout, through: 150_001)
        #expect(compacted != lazy)
    }

    @Test("The pump delivers the same frames and back-pressure with in-place mutation")
    func pumpBehaviourIsUnchanged() {
        let leaseID = UUID()
        let execID = UUID()
        var pump = LeaseOutputPump(ringCapacity: 100_000, maxFrameBytes: 30_000)
        pump.start(leaseID: leaseID, execID: execID)
        let payload = pattern(150_000, seed: 3)
        #expect(pump.append(payload, to: .stdout, leaseID: leaseID, execID: execID) == 100_000)
        #expect(!pump.canRead(leaseID: leaseID, execID: execID))
        #expect(pump.append(payload, to: .stdout, leaseID: UUID(), execID: execID) == 0)
        var received = Data()
        while let frame = pump.nextFrame() {
            #expect(frame.header.offset == UInt64(received.count))
            #expect(frame.mode == .append)
            received.append(frame.bytes)
        }
        #expect(received == Data(payload.prefix(100_000)))
        let ack = { (through: UInt64) in
            LeaseChannelAck(outputs: [LeaseOutputPosition(
                leaseID: leaseID, execID: execID, stdout: through, stderr: 0)])
        }
        pump.acknowledge(ack(80_000))
        pump.acknowledge(ack(10_000))                          // late: ignored
        #expect(pump.ring(leaseID: leaseID, execID: execID)?.acknowledged(.stdout) == 80_000)
        #expect(pump.canRead(leaseID: leaseID, execID: execID))
        #expect(pump.append(Data(payload[100_000...]), to: .stdout, leaseID: leaseID, execID: execID) == 50_000)
        pump.resync()
        let first = pump.nextFrame()
        #expect(first?.mode == .replace)
        #expect(first?.header.offset == 80_000)
        pump.acknowledge(ack(150_000))
        #expect(pump.isDrained(leaseID: leaseID, execID: execID))
    }
}
