import Foundation
import Testing

@testable import HydrangeaProtocol

/// Pins for the two additive optional fields on `TransferOffer` (`evacuation`, `stepCheckpoint`).
/// Both are encoded only when non-nil, so the frozen `protocol-abi` `transferOffer` vector is
/// unchanged; these tests pin the carrying shape and the omission rule.
@Suite struct TransferOfferEvacuationFieldsTests {
    private static let date = Date(timeIntervalSinceReferenceDate: 1234.5)
    private static let sid = SessionID(rawValue: "session-1")

    private static let context = HydrangeaEvacuationContext(
        evacuationID: HydrangeaEvacuationID(rawValue: "evac-1"),
        reason: HydrangeaDepartureReason(rawValue: "userRequested"),
        sourceHostName: "Laptop", interruptedTurn: true, continuation: true)

    private static let checkpoint = AgentStepCheckpoint(
        sessionID: sid, backend: .claudeCode,
        turn: .init(turnIndex: 3, nativeTurnID: nil), stepIndex: 1,
        native: .init(
            backendSessionID: "native-1", relativePath: nil, byteLength: nil, sha256: nil,
            boundary: .claudeDeferMarker(toolUseID: "toolu_1")),
        pendingToolCall: nil, pendingApprovals: [],
        worktree: .init(path: "/work", branch: "nucleic/abi", headCommit: nil, uncommittedDigest: nil),
        resume: .init(model: nil, effort: nil, autoApprove: false, sandbox: nil),
        createdAt: date)

    private static func offer(
        evacuation: HydrangeaEvacuationContext? = nil, stepCheckpoint: AgentStepCheckpoint? = nil
    ) -> TransferOffer {
        TransferOffer(
            transferID: "transfer-1",
            record: SessionTransferRecord(
                sessionID: sid, backend: .claudeCode, backendSessionID: "native-1",
                title: "ABI session", branch: "nucleic/abi", baseSHA: "abc123",
                model: nil, effort: nil, lastSeq: 7, createdAt: date),
            project: ProjectDescriptor(
                projectID: ProjectID(rawValue: "project-1"), name: "Project",
                rootCommitSHA: "abc123", normalizedRemote: nil, defaultBranch: "main"),
            transcriptHeaderVersion: 1, availableBaseSHAs: ["abc123"], knownItems: [],
            evacuation: evacuation, stepCheckpoint: stepCheckpoint)
    }

    @Test(arguments: HydrangeaWireDialect.allCases)
    func nilFieldsStayOffTheWire(wireDialect: HydrangeaWireDialect) throws {
        let plain = Self.offer()
        let json = String(
            decoding: try ProtocolJSON.encode(plain, wireDialect: wireDialect), as: UTF8.self)
        #expect(!json.contains("evacuation"))
        #expect(!json.contains("stepCheckpoint"))
        let cbor = try CBOREncoder(wireDialect: wireDialect).encode(plain)
        #expect(!String(decoding: cbor, as: UTF8.self).contains("evacuation"))
        #expect(!String(decoding: cbor, as: UTF8.self).contains("stepCheckpoint"))
        let decoded = try ProtocolJSON.decode(TransferOffer.self, from: Data(json.utf8))
        #expect(decoded.evacuation == nil)
        #expect(decoded.stepCheckpoint == nil)
        #expect(decoded == plain)
    }

    @Test(arguments: HydrangeaWireDialect.allCases)
    func bothFieldsRoundTripInBothEncodings(wireDialect: HydrangeaWireDialect) throws {
        let offer = Self.offer(evacuation: Self.context, stepCheckpoint: Self.checkpoint)
        let jsonData = try ProtocolJSON.encode(offer, wireDialect: wireDialect)
        let json = String(decoding: jsonData, as: UTF8.self)
        #expect(json.contains(
            #""evacuation":{"continuation":true,"evacuationID":"evac-1","interruptedTurn":true,"reason":"userRequested","sourceHostName":"Laptop"}"#))
        #expect(json.contains(#""stepCheckpoint":{"#))
        #expect(try ProtocolJSON.decode(TransferOffer.self, from: jsonData) == offer)
        let cbor = try CBOREncoder(wireDialect: wireDialect).encode(offer)
        #expect(try CBORDecoder().decode(TransferOffer.self, from: cbor) == offer)
        // Deterministic: the same offer encodes to the same bytes.
        #expect(try CBOREncoder(wireDialect: wireDialect).encode(offer) == cbor)
    }

    @Test func eachFieldCarriesAloneAndAContextDefaultsItsFlags() throws {
        let onlyContext = Self.offer(evacuation: Self.context)
        #expect(try ProtocolJSON.decode(
            TransferOffer.self, from: ProtocolJSON.encode(onlyContext)) == onlyContext)
        let onlyCheckpoint = Self.offer(stepCheckpoint: Self.checkpoint)
        #expect(try ProtocolJSON.decode(
            TransferOffer.self, from: ProtocolJSON.encode(onlyCheckpoint)) == onlyCheckpoint)

        let quiescent = try ProtocolJSON.decode(HydrangeaEvacuationContext.self, from: Data(
            #"{"evacuationID":"e","reason":"userRequested","sourceHostName":"Laptop"}"#.utf8))
        #expect(!quiescent.interruptedTurn)
        #expect(!quiescent.continuation)
    }

    @Test func malformedFieldsDropOnlyThemselves() throws {
        var object = try #require(JSONSerialization.jsonObject(
            with: ProtocolJSON.encode(Self.offer(
                evacuation: Self.context, stepCheckpoint: Self.checkpoint))) as? [String: Any])
        object["evacuation"] = ["evacuationID": 7]
        object["stepCheckpoint"] = "not-a-checkpoint"
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoded = try ProtocolJSON.decode(TransferOffer.self, from: data)
        #expect(decoded.evacuation == nil)
        #expect(decoded.stepCheckpoint == nil)
        #expect(decoded.transferID == "transfer-1")
        #expect(decoded.record.title == "ABI session")

        // A checkpoint from a newer schema generation is refused, and costs only itself.
        object["evacuation"] = try JSONSerialization.jsonObject(
            with: ProtocolJSON.encode(Self.context))
        var newer = try #require(JSONSerialization.jsonObject(
            with: ProtocolJSON.encode(Self.checkpoint)) as? [String: Any])
        newer["version"] = AgentStepCheckpoint.currentVersion + 1
        object["stepCheckpoint"] = newer
        let partial = try ProtocolJSON.decode(
            TransferOffer.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(partial.evacuation == Self.context)
        #expect(partial.stepCheckpoint == nil)
    }
}
