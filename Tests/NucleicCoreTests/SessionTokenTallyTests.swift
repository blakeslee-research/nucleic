import Foundation
import Testing

@testable import NucleicCore

/// What the chat header's `… tok` readout counts — and, for an Orchestra supervisor, that it
/// counts the workers' spend too. A supervisor mostly dispatches; the workers do the expensive
/// part in chats hidden from the sidebar, so a header that reported only the supervisor's own
/// turns understated a fan-out by most of what it cost.
@MainActor
@Suite("Session token tally", .serialized, .isolatedContainerSettings)
struct SessionTokenTallyTests {
    private let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }

    private func event(_ kind: AgentEvent.Kind, seq: UInt64) -> AgentEvent {
        AgentEvent(
            sessionID: SessionID(rawValue: "s"), seq: seq, at: now(),
            backend: .claudeCode, nativeType: nil, kind: kind)
    }

    /// The definition itself: input + output of each completed turn, and nothing else. Cache
    /// reads/writes and reasoning are deliberately excluded (that is `Usage.totalTokens`, which
    /// the home dashboard uses), and `runFinished` carries a copy of the same turn's numbers — so
    /// counting it too would double every turn.
    @Test func tallyCountsCompletedTurnsOnceAndIgnoresCopies() {
        let usage = Usage(
            inputTokens: 100, cachedInputTokens: 900, cacheCreationInputTokens: 50,
            outputTokens: 20, reasoningTokens: 7)
        let events = [
            event(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: usage)), seq: 1),
            event(.runFinished(RunFinished(outcome: .completed, totalUsage: usage)), seq: 2),
            event(.usage(usage), seq: 3),
            event(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)), seq: 4),
            event(.turnCompleted(TurnCompleted(
                stopReason: "end_turn", usage: Usage(inputTokens: 5, outputTokens: 1))), seq: 5),
        ]

        #expect(SessionTokenTally.total(in: events) == 126)  // (100 + 20) + (5 + 1)
        #expect(SessionTokenTally.contribution(of: events[1]) == nil)  // runFinished: a copy
        #expect(SessionTokenTally.contribution(of: events[2]) == nil)  // usage: a copy
        #expect(SessionTokenTally.contribution(of: events[3]) == 0)  // a turn that reported none
    }

    /// The header's arithmetic end to end: the supervisor's own turn is tallied on its session,
    /// its worker's turn on the worker's, and `subagentTokenTotal` rolls the workers up so the
    /// header can add the two together.
    @Test func supervisorRollsUpItsWorkersSpend() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let store = AppStore(
            database: try! GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(now: now),
            transcriptsDir: URL(fileURLWithPath: repo.container)
                .appendingPathComponent("transcripts"),
            now: now,
            backendFactory: { session in
                // Workers are the expensive half — the asymmetry is the point of the test.
                let usage = session.spawnedBySessionID == nil
                    ? Usage(inputTokens: 100, outputTokens: 10)
                    : Usage(inputTokens: 1_000, outputTokens: 100)
                return ScriptedBackend { emitter, _ in
                    emitter.emit(.sessionStarted(SessionStarted(
                        backendSessionID: "be-\(session.id.rawValue)", model: "m",
                        cwd: session.worktreePath ?? "", toolNames: [])))
                    emitter.emit(.turnCompleted(
                        TurnCompleted(stopReason: "end_turn", usage: usage)))
                    emitter.emit(.runFinished(RunFinished(outcome: .completed)))
                }
            })
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let supervisorID = try await store.createSession(
            in: project, title: "supervisor", prompt: "dispatch",
            effort: OrchestrationMode.effortSentinel)
        let supervisor = try #require(await store.liveSnapshot(supervisorID)).session

        let result = await store.spawnOrchestraSubagent(
            OrchestraSubagentRequest(task: "work", prompt: "do it"),
            parent: supervisor, project: project)
        guard case .spawned(let workerID, _, _) = result else {
            Issue.record("expected .spawned, got \(result)")
            return
        }
        await settle(store, until: { store.sessionTokenTotals[workerID] ?? 0 > 0 })

        #expect(store.sessionTokenTotals[supervisorID] == 110)
        #expect(store.sessionTokenTotals[workerID] == 1_100)
        // What the header adds to its own count — the workers only, so the two never overlap.
        let rollup = store.subagentTokenTotal(for: supervisorID)
        #expect(rollup.tokens == 1_100)
        #expect(rollup.sessions == 1)
        // A chat that spawned nothing contributes nothing, leaving an ordinary header unchanged.
        #expect(store.subagentTokenTotal(for: workerID) == (tokens: 0, sessions: 0))

        await store.teardownOrchestra(supervisor: supervisorID)
    }

    /// Deadline-bounded rather than a sleep, and it *returns* on expiry so the caller's real
    /// assertions report the mismatch instead of the suite hanging (see `awaitOpenSessionSettled`).
    private func settle(_ store: AppStore, until done: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !done(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}
