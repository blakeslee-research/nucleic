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

    @Test func noFilterReturnsEverythingInOrder() {
        let t = session()
        let p = page(t, query())
        #expect(p.events == t.events)
        #expect(p.nextCursor == nil)
        #expect(p.traceFormat == HydrangeaTraceFormat.current)
    }

    @Test func turnsAndStepFilters() {
        let t = session()
        #expect(page(t, query(turns: 1...1)).events.allSatisfy { $0.attribution.turn == 1 })
        #expect(page(t, query(turns: 1...1)).events.count == 3)
        let step0 = page(t, query(step: .init(turn: 0, index: 0))).events
        #expect(step0.contains { $0.body.kind == .networkConnect })
        #expect(!step0.contains { $0.attribution.turn == 1 })
        // Step 2 overlaps step 1, so the parallel writes are charged to both.
        let step1 = page(t, query(step: .init(turn: 0, index: 1))).events
        let step2 = page(t, query(step: .init(turn: 0, index: 2))).events
        #expect(step1.filter { $0.body.kind == .fileWrite }.count == 2)
        #expect(step2.filter { $0.body.kind == .fileWrite }.count == 2)
    }

    @Test func timeWindowIsInclusive() {
        let t = session()
        let p = page(t, query(fromMs: 111, toMs: 113))
        #expect(p.events.map(\.atMs) == [111, 112, 113])
        #expect(page(t, query(fromMs: 311)).events.map(\.atMs) == [311])
        #expect(page(t, query(toMs: 100)).events.count == 1)
    }

    @Test func kindsVerdictsEnvironmentsAndRoles() {
        let t = session()
        #expect(page(t, query(kinds: ["networkConnect"])).events.count == 2)
        #expect(page(t, query(kinds: ["gap", "processExec"])).events.map(\.body.type)
            == ["gap", "processExec"])
        #expect(page(t, query(verdicts: ["wouldDeny", "denied"])).events.count == 1)
        #expect(page(t, query(environments: ["ctr-1"])).events.count == t.events.count)
        #expect(page(t, query(environments: ["elsewhere"])).events.isEmpty)
        // No process at all reads as `unknown`, so hiding the runtime keeps those events.
        let visible = page(t, query(roles: ["tool", "unknown"])).events
        #expect(visible.count == t.events.count - 1)
        #expect(!visible.contains { $0.attribution.process?.role == .agentRuntime })
        #expect(page(t, query(roles: ["agentRuntime"])).events.count == 1)
    }

    @Test func pathPrefixIsComponentwise() {
        let t = session()
        let wt = page(t, query(pathPrefix: "/wt")).events
        #expect(wt.count == 3)  // two writes and the command's cwd; the exec is under /usr
        let a = page(t, query(pathPrefix: "/wt/ab")).events
        #expect(a.count == 1)
        // `/wt/a` must not match `/wt/ab/b`, and a trailing slash is the same prefix.
        #expect(page(t, query(pathPrefix: "/wt/a")).events.isEmpty)
        #expect(page(t, query(pathPrefix: "/wt/src/")).events.count == 2)
        #expect(page(t, query(pathPrefix: "/usr/bin/curl")).events.count == 1)
        // Events with no path never match a path filter.
        #expect(!page(t, query(pathPrefix: "/")).events.contains { $0.body.kind == .networkConnect })
    }

    @Test func scopeFiltersSelectTheirOwnKind() {
        let t = session()
        let outside = page(t, query(fileScopes: ["sharedMount", "host", "unknown"])).events
        #expect(outside.map(\.body.type) == ["fileWrite"])
        let net = page(t, query(networkScopes: ["internet"])).events
        #expect(net.count == 1)
        let both = page(t, query(fileScopes: ["worktree"], networkScopes: ["loopback"])).events
        #expect(both.map(\.body.type).sorted() == ["fileWrite", "fileWrite", "networkConnect"])
        // Combined with `kinds`, the kinds filter still narrows.
        #expect(page(t, query(kinds: ["networkConnect"], fileScopes: ["worktree"])).events.isEmpty)
    }

    @Test func textMatchesArgvPathHostnameAndAddress() {
        var t = session()
        t.observe(
            .networkConnect(HydrangeaTraceNetworkConnect(
                family: .known(.tcp4), address: "1.2.3.4", port: 443, hostname: "Example.COM",
                hostnameBasis: .known(.exactAnswer), scope: .known(.internet))),
            at: 400)
        #expect(page(t, query(text: "git stat")).events.count == 1)
        #expect(page(t, query(text: "A.SWIFT")).events.count == 1)
        #expect(page(t, query(text: "example.com")).events.count == 1)
        #expect(page(t, query(text: "1.2.3.4")).events.count == 1)
        #expect(page(t, query(text: "no-such-thing")).events.isEmpty)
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

    @Test func limitIsClamped() {
        #expect(query(limit: 0).limit == 1)
        #expect(query(limit: 5_000).limit == HydrangeaTraceQuery.maxLimit)
    }

    @Test func aPageCarriesTheGapsInItsRangeWhetherOrNotTheFilterMatchedThem() {
        let t = session()
        // The writes at 202/203 bracket the gap event at 204's cursor? They do not: use a filter
        // whose matches span it.
        let p = page(t, query(kinds: ["fileWrite"], fromMs: 111))
        #expect(p.events.allSatisfy { $0.body.kind == .fileWrite })
        #expect(p.gaps.map(\.body.type) == ["gap"])
        // A page that does not reach the gap (cursor span and time span) does not carry it.
        let early = page(t, query(kinds: ["networkConnect"], toMs: 113))
        #expect(early.events.count == 2)
        // The gap states 150...210, which overlaps the early page's 112...113? No: it begins 150.
        #expect(early.gaps.isEmpty)
        // An empty page carries none.
        #expect(page(t, query(text: "nothing")).gaps.isEmpty)
    }

    @Test func coverageReportsEachEnvironmentsNewestDeclarationAndWhenItChanged() {
        var t = TraceTestEvents()
        t.agent(.runStarted, at: 10)
        t.attach(.containerWithShell, at: 20)
        t.attach(.containerWithShell, at: 30)  // unchanged: keeps its original time
        t.attach(.shellOnly, at: 40)  // the gate went away
        t.environment = HydrangeaTraceEnvironmentRef(.linuxVM, id: "vm-1")
        t.attach(.shellOnly, at: 50)
        let report = engine.coverage(t.events)
        #expect(report.map(\.environment.id) == ["ctr-1", "vm-1"])
        #expect(report[0].coverage == .shellOnly && report[0].sinceMs == 40)
        #expect(report[1].sinceMs == 50)
        #expect(engine.coverage([]).isEmpty)
    }
}
