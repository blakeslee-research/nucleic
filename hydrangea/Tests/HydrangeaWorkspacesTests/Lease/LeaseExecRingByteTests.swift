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

}
