import Foundation
import Testing
@testable import HydrangeaProtocol

/// B5 §4.1–4.4: the lane messages' non-default shapes, which the frozen corpus pins only at their
/// minimal values.
@Suite struct LaneMessagesTests {
    private static let sid = SessionID(rawValue: "session-1")

    private func roundTrips<T: Codable & Equatable>(_ value: T) throws {
        for wireDialect in HydrangeaWireDialect.allCases {
            #expect(try ProtocolJSON.decode(
                T.self, from: ProtocolJSON.encode(value, wireDialect: wireDialect)) == value)
            #expect(try CBORDecoder().decode(
                T.self, from: CBOREncoder(wireDialect: wireDialect).encode(value)) == value)
        }
    }

    private func json<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try ProtocolJSON.encode(value), as: UTF8.self)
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

    @Test func requestsAndAcksRoundTripAndOmitTheirDefaults() throws {
        let attach = LaneFollowRequest(subject: .session(sessionID: Self.sid))
        try roundTrips(attach)
        let text = try json(attach)
        for key in ["ownerGeneration", "cursor", "transcript", "wantsCheckpoints", "stop"] {
            #expect(!text.contains(key), "\(key) in \(text)")
        }
        let standby = LaneFollowRequest(
            subject: .session(sessionID: Self.sid), role: .standby, ownerGeneration: 2,
            cursor: LaneCursor(epoch: 1, opSeq: 3),
            transcript: LaneTranscriptCursor(afterSeq: 9, revertEpoch: 1),
            wantsCheckpoints: true, stop: true)
        try roundTrips(standby)
        try roundTrips(ClientMsg.laneFollow(standby))

        let ack = LaneAck(subject: .session(sessionID: Self.sid), epoch: 1, frameSeq: 2,
                          appliedOpSeq: 3)
        #expect(!(try json(ack)).contains("missingChunks"))
        let missing = LaneAck(subject: .session(sessionID: Self.sid), epoch: 1, frameSeq: 2,
                              appliedOpSeq: 3, transcriptSeq: 8, checkpointStepIndex: 4,
                              missingChunks: ["c-1", "c-2"])
        try roundTrips(missing)
        try roundTrips(ClientMsg.laneAck(missing))
    }

    @Test func theTagsAreSpelledTheSameInBothDialects() throws {
        let frame = HostMsg.laneFrame(LaneFrame(
            subject: .session(sessionID: Self.sid), epoch: 1, frameSeq: 1))
        let follow = ClientMsg.laneFollow(LaneFollowRequest(subject: .session(sessionID: Self.sid)))
        for wireDialect in HydrangeaWireDialect.allCases {
            #expect(ProtocolJSON.tag(of: frame, wireDialect: wireDialect) == "laneFrame")
            #expect(ProtocolJSON.tag(of: follow, wireDialect: wireDialect) == "laneFollow")
        }
        #expect(try ProtocolJSON.encode(frame, wireDialect: .v1)
            == ProtocolJSON.encode(frame, wireDialect: .v2))
        #expect(try CBOREncoder(wireDialect: .v1).encode(follow)
            == CBOREncoder(wireDialect: .v2).encode(follow))
    }

    @Test func unknownRolesAndEndReasonsDecodeAsThemselves() throws {
        let request = try ProtocolJSON.decode(LaneFollowRequest.self, from: Data(#"""
            {"subject":{"kind":"session","sessionID":"session-1"},"role":"observer"}
            """#.utf8))
        #expect(request.role.rawValue == "observer")
        #expect(request.role.effective == .follower)
        let frame = try ProtocolJSON.decode(LaneFrame.self, from: Data(#"""
            {"subject":{"kind":"session","sessionID":"session-1"},"epoch":1,"frameSeq":2,
            "end":{"reason":"evicted"}}
            """#.utf8))
        #expect(frame.end?.reason.rawValue == "evicted")
        #expect(frame.end?.reason.effective == .stopped)
    }

    @Test func aMalformedCheckpointCostsOnlyThatField() throws {
        let frame = try ProtocolJSON.decode(LaneFrame.self, from: Data(#"""
            {"subject":{"kind":"session","sessionID":"session-1"},"epoch":1,"frameSeq":2,
            "sealedOps":"AQID","opSeqFirst":4,"opSeqLast":6,"checkpointLaneOpSeq":6,
            "checkpoint":{"version":99,"boundary":{"kind":"somethingNew"}},
            "nativeCut":{"backend":"someFutureBackend","backendSessionID":"b",
            "relativePath":"p","byteLength":1,"sha256":"00","stepIndex":1}}
            """#.utf8))
        #expect(frame.checkpoint == nil)
        #expect(frame.nativeCut == nil)
        #expect(frame.sealedOps == Data([1, 2, 3]))
        #expect(frame.opSeqRange == 4...6)
        #expect(frame.checkpointLaneOpSeq == 6)
    }

    @Test func aSummaryCarriesItsStandbyOnlyWhenSet() throws {
        let plain = SessionSummary(
            sessionID: Self.sid, projectID: "p", projectName: "P", backend: .codex,
            status: .running, title: "T", branch: "b", lastSeq: 1, diffStat: nil,
            updatedAt: Date(timeIntervalSince1970: 1234.5))
        #expect(!(try json(plain)).contains("standbyDeviceID"))
        let named = SessionSummary(
            sessionID: Self.sid, projectID: "p", projectName: "P", backend: .codex,
            status: .running, title: "T", branch: "b", lastSeq: 1, diffStat: nil,
            updatedAt: Date(timeIntervalSince1970: 1234.5), standbyDeviceID: "standby-mac")
        try roundTrips(named)
        #expect(named.withStatus(.idle).standbyDeviceID == "standby-mac")
    }

    @Test func theCapabilityIsOmittedUntilSet() throws {
        let off = WireCapabilities(canModifyToolInput: false, allowAlwaysScopes: [])
        #expect(!(try json(off)).contains("canFollowLanes"))
        let on = WireCapabilities(
            canModifyToolInput: false, allowAlwaysScopes: [], canFollowLanes: true)
        #expect(try ProtocolJSON.decode(WireCapabilities.self, from: ProtocolJSON.encode(on))
            .canFollowLanes)
        #expect(try !ProtocolJSON.decode(WireCapabilities.self, from: ProtocolJSON.encode(off))
            .canFollowLanes)
    }

    @Test func standbyCoveragePresenceRoundTrips() throws {
        let presence = RunnerPresence(
            hostName: "Standby", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, backends: [], projects: [],
            updatedAt: Date(timeIntervalSince1970: 1234.5),
            standbyCoverage: [HydrangeaStandbyCoverage(
                sessionID: Self.sid, ownerDeviceID: "owner", ownerGeneration: 2)])
        try roundTrips(presence)
    }

    /// C5 P1 (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §2.2 #4): the write-back subject. The
    /// corpus's `laneFollow`/`laneFrame` representatives stay `.session`, so these are its only pins.
    @Test func theLeaseSubjectRoundTripsInEveryMessage() throws {
        let leaseID = UUID(uuidString: "1EA5E000-0000-4000-8000-0000000000C5")!
        let subject = LaneSubject.lease(leaseID: leaseID)
        #expect(try json(subject)
            == #"{"kind":"lease","leaseID":"1EA5E000-0000-4000-8000-0000000000C5"}"#)
        try roundTrips(LaneFollowRequest(subject: subject, cursor: LaneCursor(epoch: 1, opSeq: 2)))
        try roundTrips(ClientMsg.laneFollow(LaneFollowRequest(subject: subject)))
        let frame = LaneFrame(
            subject: subject, epoch: 1, frameSeq: 3, ownerGeneration: 4,
            sealedOps: Data([1, 2]), keyGeneration: 1, opSeqRange: 5...6)
        try roundTrips(frame)
        try roundTrips(HostMsg.laneFrame(frame))
        try roundTrips(LaneAck(subject: subject, epoch: 1, frameSeq: 3, appliedOpSeq: 6))
        #expect(subject != .session(sessionID: Self.sid))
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
