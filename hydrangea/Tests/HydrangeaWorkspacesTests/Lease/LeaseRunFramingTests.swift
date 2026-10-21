import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@Suite struct LeaseRunFramingTests {
    @Test func arbitraryChunkBoundariesAndBinaryContent() throws {
        let frames = (0..<10).map { LeaseStreamControl(method: "event", value: .string("\($0)\u{0}\r\n")) }
        let bytes = try frames.reduce(into: Data()) { $0.append(try LeaseStreamFramer.encode($1)) }
        for chunkSize in [1, 7, 12, 37, 1024] {
            var parser = LeaseStreamFramer()
            var result: [LeaseStreamControl] = []
            for start in stride(from: 0, to: bytes.count, by: chunkSize) {
                result += try parser.append(bytes.subdata(in: start..<min(bytes.count, start + chunkSize)))
            }
            try parser.finish()
            #expect(result == frames)
        }
    }
    @Test func malformedTruncatedAndOversizedFramesFailClosed() throws {
        var parser = LeaseStreamFramer()
        #expect(throws: LeaseStreamError.invalidFrame) { try parser.append(Data(repeating: 0, count: 12)) }
        parser = LeaseStreamFramer()
        #expect(throws: LeaseStreamError.oversizedFrame) {
            try parser.append(LeaseStreamFramer.magic + Data([255, 255, 255, 255]))
        }
        parser = LeaseStreamFramer()
        _ = try parser.append(LeaseStreamFramer.encode(.init(method: "event")).dropLast())
        #expect(throws: LeaseStreamError.truncatedFrame) { try parser.finish() }
    }
}

@Suite struct LeaseRunAdmissionTests {
    @Test func oneBackendPerLeaseIncludingAtTheLaneBarrier() {
        typealias F = LeaseFixtures
        var (table, _) = F.grantorWithLease()
        let first = LeaseExecRequest(leaseID: F.id(1), execID: F.id(10), argv: [], workdir: "/work",
                                    laneOpSeq: 7, run: .init(backend: "claudeCode", specification: .null))
        #expect(table.admitExec(first, laneAppliedOpSeq: nil, now: F.t0) ==
                .waitForLane(opSeq: 7, deadline: F.t0.addingTimeInterval(table.configuration.execBarrier)))
        #expect(table.entry(F.id(1))?.runExecID == F.id(10))
        #expect(table.admitExec(first, laneAppliedOpSeq: nil, now: F.t0) == .duplicate)
        let other = LeaseExecRequest(leaseID: F.id(1), execID: F.id(11), argv: [], workdir: "/work",
                                    run: .init(backend: "codex", specification: .null))
        #expect(table.admitExec(other, laneAppliedOpSeq: 7, now: F.t0) == .runAlreadyStarted)
        #expect(table.laneApplied(through: 7, session: F.session, now: F.t0) == [first])
        #expect(table.admitExec(F.exec(F.id(1), F.id(12)), laneAppliedOpSeq: 7, now: F.t0) == .runAlreadyStarted)
    }
}
