import Foundation
import Testing

@testable import HydrangeaProtocol

/// The A4 step markers on the wire: the two new `AgentEvent` kinds, why they are gated, the
/// `canReceiveStepEvents` capability, and the `raw` downconversion a non-advertising peer gets.
@Suite struct StepEventWireTests {
    private static let sid = SessionID(rawValue: "s-a4")
    private static let at = Date(timeIntervalSinceReferenceDate: 813_000_000)

    private static func event(_ kind: AgentEvent.Kind, seq: UInt64 = 7) -> AgentEvent {
        AgentEvent(
            sessionID: sid, seq: seq, at: at, backend: .claudeCode, nativeType: "PreToolUse",
            kind: kind)
    }

    static let started = AgentEvent.Kind.stepStarted(
        StepStarted(stepIndex: 2, toolCallID: "toolu_1", toolName: "Write"))
    static let completed = AgentEvent.Kind.stepCompleted(
        StepCompleted(
            stepIndex: 2, toolCallID: "toolu_1", toolName: "Write",
            durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: 18_342)))

    /// Every tag a pre-A4 build's `Kind.init(from:)` knew. Pinned so a later kind cannot slip
    /// into this set, and so the downconversion test can prove its output is decodable by one.
    static let preA4Tags: Set<String> = [
        "sessionStarted", "userText", "assistantText", "thinking", "toolCallStarted",
        "toolCallInputDelta", "toolCallCompleted", "toolResult", "fileChange",
        "approvalRequested", "approvalResolved", "usage", "rateLimit", "codexUsage",
        "turnCompleted", "runFinished", "error", "note", "raw",
    ]

    @Test func stepKindsHaveStableTagsAndExactWireShape() throws {
        #expect(Self.started.tag == "stepStarted")
        #expect(Self.completed.tag == "stepCompleted")
        #expect(!Self.preA4Tags.contains(Self.started.tag))
        #expect(!Self.preA4Tags.contains(Self.completed.tag))
        #expect(
            try ProtocolJSON.encodeToString(Self.started)
                == #"{"stepIndex":2,"toolCallID":"toolu_1","toolName":"Write","type":"stepStarted"}"#)
        #expect(
            try ProtocolJSON.encodeToString(Self.completed)
                == #"{"durability":{"byteOffset":18342,"source":"claudeJSONL"},"stepIndex":2,"toolCallID":"toolu_1","toolName":"Write","type":"stepCompleted"}"#)
    }

    @Test func stepEventsRoundTripThroughJSONAndCBOR() throws {
        let codexCompleted = AgentEvent.Kind.stepCompleted(
            StepCompleted(
                stepIndex: 0, toolCallID: nil, toolName: nil,
                durability: StepDurabilityMarker(source: .codexRollout, byteOffset: nil)))
        for kind in [Self.started, Self.completed, codexCompleted] {
            let event = Self.event(kind)
            let json = try ProtocolJSON.encode(event)
            #expect(try ProtocolJSON.decode(AgentEvent.self, from: json) == event)
            let cbor = try CBOREncoder().encode(event)
            #expect(try CBORDecoder().decode(AgentEvent.self, from: cbor) == event)
            #expect(kind.isStepBoundary)
        }
        #expect(!AgentEvent.Kind.raw(Raw(native: .null)).isStepBoundary)
    }

    /// What an older peer does with a tag it does not know, shown with a tag *this* build does not
    /// know: the strict decoder throws, and the throw fails the whole batch the event rides in.
    /// That is the reason the step kinds are capability-gated rather than sent to everyone.
    @Test func anUnknownKindFailsTheWholeBatchForAnOlderDecoder() throws {
        let known = #"{"sessionID":"s","seq":1,"at":0,"backend":"claudeCode","kind":{"type":"assistantText","messageID":"m","text":"hi","isPartial":false}}"#
        let future = #"{"sessionID":"s","seq":2,"at":0,"backend":"claudeCode","kind":{"type":"stepFromTheFuture","stepIndex":0}}"#
        #expect(
            try ProtocolJSON.decode(EventBatch.self, fromString: #"{"sessionID":"s","events":[\#(known)]}"#)
                .events.count == 1)
        let unknown = #"{"sessionID":"s","events":[\#(known),\#(future)]}"#
        #expect(throws: DecodingError.self) {
            try ProtocolJSON.decode(EventBatch.self, fromString: unknown)
        }
    }

    @Test func downconversionKeepsSeqAndYieldsAPreA4Kind() throws {
        for kind in [Self.started, Self.completed] {
            let original = Self.event(kind, seq: 42)
            let down = original.downconvertingStepBoundary()
            #expect(down.seq == 42)
            #expect(down.nativeType == original.nativeType)
            #expect(down.sessionID == original.sessionID)
            #expect(Self.preA4Tags.contains(down.kind.tag))
            guard case .raw(let raw) = down.kind else {
                Issue.record("expected raw, got \(down.kind.tag)")
                continue
            }
            // The raw payload is the marker's own JSON, so an upgraded reader can recover it.
            let recovered = try JSONValueDecoder().decode(AgentEvent.Kind.self, from: raw.native)
            #expect(recovered == kind)
        }
        let text = Self.event(.assistantText(TextChunk(messageID: "m", text: "x", isPartial: false)))
        #expect(text.downconvertingStepBoundary() == text)
    }

    @Test func capabilityIsOmittedWhenFalseAndRoundTripsWhenTrue() throws {
        for dialect in HydrangeaWireDialect.allCases {
            let off = WireClientCapabilities(mesh: 1)
            #expect(!off.canReceiveStepEvents)
            let offJSON = try ProtocolJSON.encodeToString(off)
            #expect(!offJSON.contains("canReceiveStepEvents"))
            let offCBOR = try CBOREncoder(wireDialect: dialect).encode(off)
            #expect(try CBORDecoder().decode(WireClientCapabilities.self, from: offCBOR) == off)

            let on = WireClientCapabilities(mesh: 1, canReceiveStepEvents: true)
            let onJSON = try ProtocolJSON.encode(on, wireDialect: dialect)
            #expect(String(decoding: onJSON, as: UTF8.self).contains(#""canReceiveStepEvents":true"#))
            #expect(try ProtocolJSON.decode(WireClientCapabilities.self, from: onJSON) == on)
            let onCBOR = try CBOREncoder(wireDialect: dialect).encode(on)
            #expect(try CBORDecoder().decode(WireClientCapabilities.self, from: onCBOR) == on)
        }
        // A Hello from a build that predates the key decodes as "not capable".
        let legacy = #"{"mesh":1,"canHost":true,"canRunAgents":true}"#
        #expect(
            try ProtocolJSON.decode(WireClientCapabilities.self, fromString: legacy)
                .canReceiveStepEvents == false)
    }
}
