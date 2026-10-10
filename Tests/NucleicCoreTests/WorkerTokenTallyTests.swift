import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// The per-worker token tallies behind an Orchestra chat's header count. A supervisor delegates
/// the work, so its own turns are a small share of what the run spends; the header adds its
/// workers' spend to its own, and these pin the fold that produces the workers' half.
@MainActor
@Suite("Worker token tallies", .serialized, .isolatedContainerSettings)
struct WorkerTokenTallyTests {
    private let at = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeStore() -> AppStore {
        let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }
        let transcriptsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("worker-token-tallies-\(UUID().uuidString)")
        return AppStore(
            database: try! GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: now),
            transcriptsDir: transcriptsDir, now: now
        ) { _ in ScriptedBackend { _, _ in } }
    }

    private func event(_ seq: UInt64, _ kind: AgentEvent.Kind) -> AgentEvent {
        AgentEvent(
            sessionID: SessionID(rawValue: "w1"), seq: seq, at: at,
            backend: .claudeCode, nativeType: nil, kind: kind)
    }

    /// A completed turn. The cache fields are deliberately large: the header reports input +
    /// output only, so they must not show up in any assertion below.
    private func turn(_ seq: UInt64, input: Int, output: Int) -> AgentEvent {
        event(seq, .turnCompleted(TurnCompleted(
            stopReason: "end_turn",
            usage: Usage(
                inputTokens: input, cachedInputTokens: 9_999,
                cacheCreationInputTokens: 9_999, outputTokens: output))))
    }

    private func chatter(_ seq: UInt64) -> AgentEvent {
        event(seq, .assistantText(TextChunk(messageID: "m\(seq)", text: "…", isPartial: true)))
    }

    /// The header rule: input + output across completed turns. Cache reads/writes are excluded
    /// (that's `Usage.totalTokens`, what the dashboard reports), and only `turnCompleted` counts —
    /// a `usage` event carries a copy of the same numbers.
    @Test("The transcript fold counts input + output on completed turns only")
    func foldRule() {
        let events = [
            turn(1, input: 100, output: 20),
            chatter(2),
            event(3, .usage(Usage(inputTokens: 100, outputTokens: 20))),
            turn(4, input: 300, output: 80),
        ]
        #expect(AppStore.headerTokens(in: events) == 500)
    }

    @Test("A live batch extends a worker's tally")
    func liveBatchExtendsTally() {
        let store = makeStore()
        let worker = SessionID(rawValue: "w1")
        store.advanceWorkerTokens(worker, by: [turn(1, input: 100, output: 20)])
        #expect(store.workerTokenTallies[worker]?.tokens == 120)

        store.advanceWorkerTokens(worker, by: [chatter(2), turn(3, input: 10, output: 5)])
        #expect(store.workerTokenTallies[worker]?.tokens == 135)
        #expect(store.workerTokenTallies[worker]?.throughSeq == 3)
    }

    /// The seed a hydrated worker gets covers its history up to `throughSeq`; a batch that replays
    /// any of it must not be counted a second time.
    @Test("Events at or below the tally's watermark are not counted twice")
    func noDoubleCount() {
        let store = makeStore()
        let worker = SessionID(rawValue: "w1")
        let history = [turn(1, input: 100, output: 20), turn(2, input: 100, output: 20)]
        store.advanceWorkerTokens(worker, by: history)
        #expect(store.workerTokenTallies[worker]?.tokens == 240)

        store.advanceWorkerTokens(worker, by: history + [turn(3, input: 1, output: 1)])
        #expect(store.workerTokenTallies[worker]?.tokens == 242)
    }

    /// A streaming turn ingests many batches that carry no usage. None of them should write to
    /// the tally — every write wakes every observer of the store.
    @Test("A batch with no usage leaves the tally untouched")
    func quietBatchDoesNotWrite() {
        let store = makeStore()
        let worker = SessionID(rawValue: "w1")
        store.advanceWorkerTokens(worker, by: [chatter(1), chatter(2)])
        #expect(store.workerTokenTallies[worker] == nil)
    }
}
