import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// A4 step markers on a real host connection: a client that advertised `canReceiveStepEvents`
/// gets `stepStarted`/`stepCompleted` as sent; any other client gets them downconverted to `raw`
/// at the same seq, on every path that carries transcript events.
@Suite struct StepEventGateSyncTests {
    private static let sid = SessionID(rawValue: "step-session")
    private static let at = Date(timeIntervalSince1970: 1)

    private static func event(_ seq: UInt64, _ kind: AgentEvent.Kind) -> AgentEvent {
        AgentEvent(
            sessionID: sid, seq: seq, at: at, backend: .claudeCode, nativeType: "PreToolUse",
            kind: kind)
    }

    /// seq 9..12: text, step started, step completed, text — contiguous on purpose.
    private static let events: [AgentEvent] = [
        event(9, .assistantText(TextChunk(messageID: "m", text: "working", isPartial: false))),
        event(10, .stepStarted(StepStarted(stepIndex: 0, toolCallID: "toolu_1", toolName: "Read"))),
        event(11, .stepCompleted(StepCompleted(
            stepIndex: 0, toolCallID: "toolu_1", toolName: "Read",
            durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: 512)))),
        event(12, .assistantText(TextChunk(messageID: "m2", text: "done", isPartial: false))),
    ]

    private static let summary = WireSessionSummary(
        sessionID: sid, projectID: "p1", projectName: "ProjA", backend: .claudeCode,
        status: .running, title: "a4", branch: "nucleic/a4", lastSeq: 12,
        diffStat: DiffStat(filesChanged: 0, added: 0, removed: 0),
        updatedAt: Date(timeIntervalSince1970: 1_700_000_000))

    private static func assertDownconverted(_ received: [AgentEvent]) {
        #expect(received.map(\.seq) == events.map(\.seq))
        #expect(!received.contains { $0.kind.isStepBoundary })
        #expect(received.map(\.kind.tag) == ["assistantText", "raw", "raw", "assistantText"])
        #expect(received == events.map { $0.downconvertingStepBoundary() })
    }

    @Test func stepEventsReachOnlyCapableClientsAndAreDownconvertedForTheRest() async throws {
        let bridge = FakeSyncBridge(
            sessions: [Self.summary],
            snapshots: [Self.sid: SessionSnapshot(
                summary: Self.summary, recentEvents: Self.events, pendingApprovals: [],
                cursor: 12)])
        let host = SyncHost(identity: DeviceIdentity(), bridge: bridge)
        let listener = ManualListener()
        try await host.start(listener: listener)

        func connect(_ deviceID: String, caps: WireClientCapabilities) async
            -> (SyncClient, EventRecorder)
        {
            let (channel, server) = MemoryChannel.pair()
            listener.push(server)
            let pairing = await host.beginPairing()
            let client = SyncClient(
                channel: channel, identity: DeviceIdentity(),
                hostStaticKey: pairing.hostStaticKey, mode: .pair(secret: pairing.pairingSecret),
                deviceID: deviceID, deviceLabel: deviceID, clientCaps: caps)
            let recorder = EventRecorder()
            await recorder.consume(client.start())
            _ = await recorder.waitFor { if case .ready = $0 { return true } else { return false } }
            return (client, recorder)
        }
        let (legacy, legacyRecorder) = await connect(
            "legacy", caps: WireClientCapabilities(mesh: 1))
        let (capable, capableRecorder) = await connect(
            "capable", caps: WireClientCapabilities(mesh: 1, canReceiveStepEvents: true))

        // Subscribe: the snapshot's recentEvents.
        for client in [legacy, capable] {
            await client.send(.subscribe(Subscribe(
                sessionID: Self.sid, sinceSeq: nil, verbosity: .full)))
        }
        let legacySnapshot = await legacyRecorder.waitFor {
            if case .snapshot = $0 { return true } else { return false }
        }
        let capableSnapshot = await capableRecorder.waitFor {
            if case .snapshot = $0 { return true } else { return false }
        }
        guard case .snapshot(let legacyState) = legacySnapshot,
              case .snapshot(let capableState) = capableSnapshot
        else {
            Issue.record("expected both snapshots")
            return
        }
        Self.assertDownconverted(legacyState.recentEvents)
        #expect(legacyState.cursor == 12)
        #expect(capableState.recentEvents == Self.events)

        // Live fan-out: an `events` batch.
        await bridge.push(.events(Self.sid, Self.events))
        let legacyLive = await legacyRecorder.waitFor {
            if case .events = $0 { return true } else { return false }
        }
        let capableLive = await capableRecorder.waitFor {
            if case .events = $0 { return true } else { return false }
        }
        guard case .events(let legacyBatch) = legacyLive,
              case .events(let capableBatch) = capableLive
        else {
            Issue.record("expected both live batches")
            return
        }
        Self.assertDownconverted(legacyBatch.events)
        #expect(capableBatch.events == Self.events)
        await host.stop()
    }

    /// The mirror-fetch path. `FakeSyncBridge` holds no transcripts, so this drives the gate the
    /// connection applies to every outbound frame directly.
    @Test func transcriptChunkIsDownconvertedAndStaysSeqContiguous() {
        let chunk = TranscriptChunk(
            requestID: "r1", sessionID: Self.sid, batchIndex: 3, events: Self.events)
        guard case .transcriptChunk(let gated) =
            ConnectionHandler.downconvertingStepEvents(in: .transcriptChunk(chunk))
        else {
            Issue.record("expected a transcriptChunk")
            return
        }
        #expect(gated.requestID == "r1")
        #expect(gated.batchIndex == 3)
        Self.assertDownconverted(gated.events)
        // Contiguous from the first seq, as `TranscriptMirrorStore.append` requires.
        #expect(zip(gated.events, gated.events.dropFirst()).allSatisfy { $1.seq == $0.seq + 1 })
    }

    @Test func framesWithoutStepEventsPassThroughUntouched() {
        let plain = [Self.events[0], Self.events[3]]
        let batch = HostMsg.events(EventBatch(sessionID: Self.sid, events: plain))
        guard case .events(let gated) = ConnectionHandler.downconvertingStepEvents(in: batch) else {
            Issue.record("expected events")
            return
        }
        #expect(gated.events == plain)
        guard case .pong = ConnectionHandler.downconvertingStepEvents(in: .pong) else {
            Issue.record("non-transcript frames must pass through")
            return
        }
    }
}
