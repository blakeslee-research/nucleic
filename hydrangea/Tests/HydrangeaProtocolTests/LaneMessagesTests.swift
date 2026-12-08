import Foundation
import Testing
@testable import HydrangeaProtocol

/// B5 §4.1–4.4: the lane messages' non-default shapes, which the frozen corpus pins only at their
/// minimal values.
@Suite struct LaneMessagesTests {

    private func roundTrips<T: Codable & Equatable>(_ value: T) throws {
        for wireDialect in HydrangeaWireDialect.allCases {
            #expect(try ProtocolJSON.decode(
                T.self, from: ProtocolJSON.encode(value, wireDialect: wireDialect)) == value)
            #expect(try CBORDecoder().decode(
                T.self, from: CBOREncoder(wireDialect: wireDialect).encode(value)) == value)
        }
    }

    @Test func aFrameWithEveryFieldRoundTripsInBothDialects() throws {
        let frame = LaneFrame(
            subject: .projectRoot(projectUUID: UUID(), writerDeviceID: "writer"),
            epoch: 4, frameSeq: 9, ownerGeneration: 3, sealedOps: Data([0xde, 0xad]),
            keyGeneration: 2, opSeqRange: 10...12,
            revert: LaneTranscriptRevert(throughSeq: 40, revertEpoch: 2),
            nativeCut: NativeCut(
                backend: .claudeCode, backendSessionID: "backend-1",
                relativePath: "projects/x/backend-1.jsonl", byteLength: 4096,
                sha256: String(repeating: "a", count: 64), stepIndex: 5, lastToolCallID: "call-5"),
            checkpointLaneOpSeq: 12, checkpointTranscriptSeq: 41,
            reset: LaneReset(manifestID: "m-1", writerDeviceID: "writer", opSeq: 10, base: "abc"),
            end: LaneEnd(reason: .ownerChanged))
        try roundTrips(frame)
        try roundTrips(HostMsg.laneFrame(frame))
    }

    @Test func aLeaseSubjectWithoutItsIDIsRefused() throws {
        #expect(throws: DecodingError.self) {
            try ProtocolJSON.decode(LaneSubject.self, fromString: #"{"kind":"lease"}"#)
        }
        #expect(throws: DecodingError.self) {
            try ProtocolJSON.decode(LaneSubject.self, fromString: #"{"kind":"leased","leaseID":"x"}"#)
        }
    }
}
