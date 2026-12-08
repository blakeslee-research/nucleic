import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaTrace

/// §4.1: every query filter, paging, the gaps a page carries, and the coverage fold.
@Suite struct HydrangeaTraceQueryEngineTests {
    private let engine = HydrangeaTraceQueryEngine()

    private static func started(_ index: Int) -> HydrangeaTraceAgentSignal {
        .stepStarted(StepStarted(stepIndex: index, toolCallID: "c\(index)", toolName: "Bash"))
    }

    private static func completed(_ index: Int) -> HydrangeaTraceAgentSignal {
        .stepCompleted(StepCompleted(
            stepIndex: index, toolCallID: "c\(index)", toolName: "Bash",
            durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: nil)))
    }

    private static func gap(
        _ reason: HydrangeaTraceGap.Reason, fromMs: UInt64? = nil, toMs: UInt64? = nil
    ) -> HydrangeaTraceBody {
        .gap(HydrangeaTraceGap(
            source: .known(.kernel), reason: .known(reason), count: 3, fromMs: fromMs, toMs: toMs))
    }

    /// Turn 0: step 0 writes in the worktree and connects; step 1 (parallel with 2) writes outside;
    /// a refused write and a gap; turn 1: step 0 again.
    private func session() -> TraceTestEvents {
        var t = TraceTestEvents()
        t.agent(.runStarted, at: 100)
        t.attach(.containerWithShell, at: 101)
        t.agent(Self.started(0), at: 110)
        t.observe(TraceTestEvents.write("/wt/src/a.swift", .worktree), at: 111)
        t.observe(TraceTestEvents.connect(.internet), at: 112, role: .tool)
        t.observe(TraceTestEvents.connect(.loopback), at: 113, role: .agentRuntime)
        t.observe(
            .shellCommand(HydrangeaTraceShellCommand(
                argv: ["git", "status"], cwd: "/wt/src", exitCode: 0, shellID: "sh-1")),
            at: 114, source: .shell)
        t.agent(Self.completed(0), at: 120)
        t.agent(Self.started(1), at: 200)
        t.agent(Self.started(2), at: 201)
        t.observe(TraceTestEvents.write("/home/agent/.cache/x", .sharedMount), at: 202)
        t.observe(TraceTestEvents.write("/wt/ab/b", .worktree), at: 203, verdict: .wouldDeny)
        t.observe(Self.gap(.kernelRing, fromMs: 150, toMs: 210), at: 204, source: .ingest)
        t.agent(Self.completed(1), at: 210)
        t.agent(Self.completed(2), at: 211)
        t.agent(.turnCompleted, at: 220)
        t.agent(.runStarted, at: 300)
        t.agent(Self.started(0), at: 310)
        t.observe(
            .processExec(HydrangeaTraceProcessExec(path: "/usr/bin/curl", comm: "curl", pid: 9)),
            at: 311)
        return t
    }

    private func ids(_ page: HydrangeaTracePage) -> [String] { page.events.map(\.id) }

    private func query(
        turns: ClosedRange<Int>? = nil, step: HydrangeaTraceStepKey? = nil,
        kinds: Set<String>? = nil, verdicts: Set<String>? = nil, pathPrefix: String? = nil,
        fileScopes: Set<String>? = nil, networkScopes: Set<String>? = nil,
        environments: Set<String>? = nil, roles: Set<String>? = nil, text: String? = nil,
        fromMs: UInt64? = nil, toMs: UInt64? = nil, limit: Int = 1_000
    ) -> HydrangeaTraceQuery {
        HydrangeaTraceQuery(
            sessionID: TraceTestEvents.session, turns: turns, step: step, kinds: kinds,
            verdicts: verdicts, pathPrefix: pathPrefix, fileScopes: fileScopes,
            networkScopes: networkScopes, environments: environments, roles: roles, text: text,
            limit: limit, fromMs: fromMs, toMs: toMs)
    }

    private func page(_ t: TraceTestEvents, _ q: HydrangeaTraceQuery) -> HydrangeaTracePage {
        engine.page(t.events, query: q)
    }

    @Test func pagingIsStableAndCoversEverythingOnce() {
        let t = session()
        for order in [HydrangeaTraceQuery.Order.ascending, .descending] {
            var seen: [String] = []
            var after: HydrangeaTraceCursor?
            var pages = 0
            repeat {
                let q = HydrangeaTraceQuery(
                    sessionID: TraceTestEvents.session, after: after, limit: 4, order: order)
                let p = engine.page(t.events, query: q)
                #expect(p.events.count <= 4)
                seen += ids(p)
                after = p.nextCursor
                pages += 1
            } while after != nil
            let expected = t.events.map(\.id)
            #expect(seen == (order == .ascending ? expected : expected.reversed()))
            #expect(pages == (t.events.count + 3) / 4)
        }
    }

    @Test func aCursorSurvivesNewEventsAndAnUnsortedChain() throws {
        var t = session()
        let first = engine.page(t.events, query: HydrangeaTraceQuery(
            sessionID: TraceTestEvents.session, limit: 5))
        let cursor = try #require(first.nextCursor)
        // A late seal appends events and a legacy import lands after them in chain order.
        t.observe(TraceTestEvents.write("/wt/new", .worktree), at: 500)
        var chain = t.events
        let legacy = HydrangeaTraceEvent(
            seq: 7, generation: 0, atMs: 5, sessionID: TraceTestEvents.session,
            attribution: HydrangeaTraceAttribution(
                turn: nil, step: .legacy, host: "", environment: TraceTestEvents.container,
                source: .known(.legacy), coverage: .unknown),
            body: Self.gap(.producerCrash))
        chain.append(legacy)
        let next = engine.page(chain, query: HydrangeaTraceQuery(
            sessionID: TraceTestEvents.session, after: cursor, limit: 1_000))
        #expect(ids(next) == t.events.map(\.id).filter { !ids(first).contains($0) })
        // From the start, the legacy event sorts first.
        let all = engine.page(chain, query: HydrangeaTraceQuery(sessionID: TraceTestEvents.session))
        #expect(all.events.first?.id == "g0.7")
    }

}
