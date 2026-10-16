import Foundation
import HydrangeaProtocol
import HydrangeaTrace

@testable import HydrangeaNode

/// A fake trace for B7's redo decision: a session's events built the way a producer places them
/// (the real step clock), read back through the real `HydrangeaTraceSummarizer`, at a completeness
/// the test chooses. `liveThrough` stands for a reader holding the dead owner's tail up to the
/// crash (the C3 `HydrangeaTraceTail` on the lane stream); `sealedThrough` for a replica holding
/// only sealed segments, on which an interrupted step is `unknown(openTail)`.
struct DrillRedoTrace: HydrangeaRedoTraceSource {
    static let container = HydrangeaTraceEnvironmentRef(.container, id: "drill-ctr")

    var sessionID: SessionID
    var events: [HydrangeaTraceEvent] = []
    var completeness: HydrangeaTraceCompleteness = .liveThrough(ms: .max / 2)
    private var clock = HydrangeaTraceStepClock()
    /// A gate-active container with the shell and credential rules: every facet B7 reads.
    private var coverage = HydrangeaTraceCoverage(
        [.shellCommands, .processExec, .fileWrites, .network, .credentialReads])

    init(sessionID: SessionID) { self.sessionID = sessionID }

    /// Turn `turn` with steps `1...completed` started and completed, each writing in the worktree,
    /// and step `completed + 1` started (with a worktree write) and never closed: the owner died
    /// in it. `interrupted` adds what that step also did.
    static func takeover(
        sessionID: SessionID, turn: Int, completed: Int, toolName: String = "apply_patch",
        interrupted: [HydrangeaTraceBody] = []
    ) -> DrillRedoTrace {
        var t = DrillRedoTrace(sessionID: sessionID)
        var at: UInt64 = 1_000
        t.agent(.turnStarted(turnIndex: turn), at: at)
        t.attach(at: at + 1)
        for step in 1...(completed + 1) {
            at += 1_000
            t.agent(.stepStarted(StepStarted(
                stepIndex: step, toolCallID: "call-\(step)", toolName: toolName)), at: at)
            t.observe(write("/drill/lane/steps/step-\(step).txt", .worktree), at: at + 10)
            if step <= completed {
                t.agent(.stepCompleted(StepCompleted(
                    stepIndex: step, toolCallID: "call-\(step)", toolName: toolName,
                    durability: StepDurabilityMarker(source: .codexRollout, byteOffset: nil))),
                    at: at + 500)
            } else {
                for (offset, body) in interrupted.enumerated() {
                    t.observe(body, at: at + 20 + UInt64(offset))
                }
            }
        }
        return t
    }

    static func write(_ path: String, _ scope: HydrangeaTraceFileWrite.Scope) -> HydrangeaTraceBody {
        .fileWrite(HydrangeaTraceFileWrite(path: path, op: .known(.create), scope: .known(scope)))
    }

    static func connect(_ scope: HydrangeaTraceNetworkConnect.Scope) -> HydrangeaTraceBody {
        .networkConnect(HydrangeaTraceNetworkConnect(
            family: .known(.tcp4), address: "93.184.216.34", port: 443, scope: .known(scope)))
    }

    mutating func agent(_ signal: HydrangeaTraceAgentSignal, at: UInt64) {
        let placed = clock.apply(signal, atMs: at)
        append(at: at, turn: placed.turn, step: placed.step, source: .agent,
               body: .agentStep(placed.body))
    }

    mutating func attach(at: UInt64) {
        let placed = clock.place(atMs: at)
        append(at: at, turn: placed.turn, step: placed.step, source: .ingest,
               body: .environment(HydrangeaTraceEnvironment(
                   environment: Self.container, coverage: coverage, gate: "active")))
    }

    mutating func observe(_ body: HydrangeaTraceBody, at: UInt64) {
        let placed = clock.place(atMs: at)
        append(at: at, turn: placed.turn, step: placed.step, source: .kernel, body: body)
    }

    private mutating func append(
        at: UInt64, turn: Int?, step: HydrangeaTraceStepRef,
        source: HydrangeaTraceAttribution.Source, body: HydrangeaTraceBody
    ) {
        events.append(HydrangeaTraceEvent(
            seq: UInt64(events.count + 1), generation: 1, atMs: at, sessionID: sessionID,
            attribution: HydrangeaTraceAttribution(
                turn: turn, step: step, host: "drill-owner", environment: Self.container,
                source: .known(source), coverage: coverage),
            body: body))
    }

    /// A replica's view: everything sealed, no live tail.
    func sealedOnly() -> DrillRedoTrace {
        var copy = self
        copy.completeness = .sealedThrough(events.last!.cursor)
        return copy
    }

    func steps(sessionID: SessionID, turn: Int?) async throws -> [HydrangeaTraceStepIndexEntry] {
        guard sessionID == self.sessionID else { return [] }
        return HydrangeaTraceSummarizer().stepIndex(events).filter { turn == nil || $0.turn == turn }
    }

    func stepSummary(
        sessionID: SessionID, turn: Int, step: Int
    ) async throws -> HydrangeaTraceStepSummary {
        HydrangeaTraceSummarizer().summary(
            sessionID == self.sessionID ? events : [], turn: turn, step: step,
            completeness: completeness)
    }
}
