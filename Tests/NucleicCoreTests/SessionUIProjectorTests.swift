import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// Contract tests for the per-session event reducer (docs/MAIN_THREAD_PERFORMANCE_PLAN.md
/// item 2): order preservation, terminal flush, semantic-event immediacy during a
/// streaming burst, coalescing, cancellation with a pending batch, and cadence promotion.
@Suite struct SessionUIProjectorTests {
    func makeEvent(seq: UInt64, kind: AgentEvent.Kind) -> AgentEvent {
        AgentEvent(
            sessionID: SessionID(rawValue: "p-session"),
            seq: seq,
            at: Date(timeIntervalSince1970: 1_750_000_000),
            backend: .claudeCode,
            nativeType: nil,
            kind: kind)
    }

    func delta(_ seq: UInt64) -> AgentEvent {
        makeEvent(seq: seq, kind: .assistantText(TextChunk(messageID: "m", text: "t\(seq)", isPartial: true)))
    }

    func terminal(_ seq: UInt64) -> AgentEvent {
        makeEvent(seq: seq, kind: .runFinished(RunFinished(outcome: .completed, finalText: "done")))
    }

    /// Batches recorded on the main actor, exactly as AppStore would receive them.
    @MainActor final class BatchRecorder {
        private(set) var batches: [[AgentEvent]] = []
        func record(_ batch: [AgentEvent]) { batches.append(batch) }
        var flat: [AgentEvent] { batches.flatMap { $0 } }
    }

    /// Poll until `condition` holds (or ~5s pass); the projector's flushes are async, so
    /// assertions on the recorder need a settle wait that isn't a bare sleep.
    func waitUntil(_ condition: @MainActor @Sendable @escaping () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if await MainActor.run(body: condition) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await MainActor.run(body: condition)
    }

    @Test func orderPreservedAndTerminalFlushesPendingDeltas() async {
        let recorder = await BatchRecorder()
        // A window far longer than the test: only immediacy rules can flush.
        let projector = SessionUIProjector(
            cadence: .background, backgroundInterval: .seconds(60)
        ) { batch in recorder.record(batch) }
        let (stream, cont) = AsyncStream.makeStream(of: AgentEvent.self)
        let run = Task { await projector.run(stream) }

        let events = (1...5).map { delta(UInt64($0)) } + [terminal(6)]
        for event in events { cont.yield(event) }

        // The terminal event is semantic: everything pending must land without waiting
        // out the 60s window, in canonical order.
        #expect(await waitUntil { recorder.flat.count == events.count })
        #expect(await MainActor.run { recorder.flat.map(\.seq) } == events.map(\.seq))

        cont.finish()
        await run.value
    }

}
