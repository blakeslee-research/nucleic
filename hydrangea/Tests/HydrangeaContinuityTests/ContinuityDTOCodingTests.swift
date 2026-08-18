import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaContinuity

@Suite("HydrangeaContinuity DTO coding")
struct ContinuityDTOCodingTests {
    private let instant = Date(timeIntervalSince1970: 1_704_067_200)

    @Test func persistedDispatchAndCastTipHavePinnedStableJSON() throws {
        let record = MeshDispatchRecord(
            id: "dispatch-1",
            projectID: ProjectID(rawValue: "project-1"),
            message: "run",
            model: "gpt-5",
            effort: "high",
            auto: true,
            createdAt: instant)
        try expectCoding(
            record,
            pinned: #"{"auto":true,"createdAt":"2024-01-01T00:00:00Z","effort":"high","id":"dispatch-1","message":"run","model":"gpt-5","projectID":"project-1"}"#)
        #expect(try encoded(record) == encoded(MeshDispatchStoredRecord(record)))

        try expectCoding(
            CastTip(
                originHostID: "host-1",
                channel: "activity",
                mode: .stream,
                tipSeq: 9,
                floorSeq: 3),
            pinned: #"{"channel":"activity","floorSeq":3,"mode":"stream","originHostID":"host-1","tipSeq":9}"#)
    }

    @Test func meshGraphAndPointHavePinnedStableJSON() throws {
        let graph = MeshGraph(
            nodes: [MeshGraph.Node(
                id: "self",
                label: "Studio",
                kind: .mac,
                isSelf: true,
                online: true,
                inbound: false)],
            edges: [MeshGraph.Edge(
                from: "self",
                to: "peer",
                kind: .dialed,
                online: true,
                transport: .lan)])
        try expectCoding(
            graph,
            pinned: #"{"edges":[{"from":"self","kind":"dialed","online":true,"to":"peer","transport":"lan"}],"nodes":[{"acceptsMeshDispatch":false,"activeSessionCount":0,"canCreateProjects":false,"canReceiveSessionTransfer":false,"hasPresenceCard":false,"id":"self","inbound":false,"isIndirect":false,"isSelf":true,"kind":"mac","label":"Studio","online":true,"projectCount":0}]}"#)
        try expectCoding(
            MeshGraphPoint(x: 0.25, y: -0.5),
            pinned: #"{"x":0.25,"y":-0.5}"#)
    }

    @Test func diagnosticRowsAndFilterRawValuesHavePinnedStableJSON() throws {
        try expectCoding(
            MeshDiagnosticsEvent(
                seq: 7,
                at: instant,
                category: .dispatch,
                level: .warning,
                message: "parked",
                detail: "peer-1"),
            pinned: #"{"at":"2024-01-01T00:00:00Z","category":"dispatch","detail":"peer-1","level":"warning","message":"parked","seq":7}"#)
        try expectCoding(MeshDiagnosticsEvent.Category.rebalance, pinned: #""rebalance""#)
        try expectCoding(MeshDiagnosticsEvent.Level.error, pinned: #""error""#)

        try expectCoding(
            HydrangeaSessionDiagnostic(
                sessionID: SessionID(rawValue: "session-1"),
                title: "Inspect mesh",
                projectName: "Nucleic",
                originDeviceID: "phone-1",
                status: .awaitingInput,
                isRebalancing: true,
                lastRebalanceAttempt: instant,
                cooldownRemaining: 12.5),
            pinned: #"{"cooldownRemaining":12.5,"isRebalancing":true,"lastRebalanceAttempt":"2024-01-01T00:00:00Z","originDeviceID":"phone-1","projectName":"Nucleic","sessionID":"session-1","status":"awaitingInput","title":"Inspect mesh"}"#)
    }

    private func expectCoding<Value: Codable & Equatable>(
        _ value: Value,
        pinned: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let data = try encoded(value)
        let encoded = try #require(String(data: data, encoding: .utf8))
        #expect(encoded == pinned, sourceLocation: sourceLocation)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode(Value.self, from: data) == value, sourceLocation: sourceLocation)
        #expect(
            try decoder.decode(Value.self, from: Data(pinned.utf8)) == value,
            sourceLocation: sourceLocation)
    }

    private func encoded<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}
