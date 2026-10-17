import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaTrace

/// §4.3: slices, tri-state evidence (notObserved only under all three conditions), and the
/// recommended B7 mapping.
@Suite struct HydrangeaTraceSummarizerTests {
    private static func started(_ index: Int) -> HydrangeaTraceAgentSignal {
        .stepStarted(StepStarted(stepIndex: index, toolCallID: "c\(index)", toolName: "Bash"))
    }

    private static func completed(_ index: Int) -> HydrangeaTraceAgentSignal {
        .stepCompleted(StepCompleted(
            stepIndex: index, toolCallID: "c\(index)", toolName: "Bash",
            durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: nil)))
    }

    /// Turn 0: step 0 (clean worktree write), then step 1 (open, or closed by step 2 at 20 s).
    private func a4Session(
        coverage: HydrangeaTraceCoverage = .containerWithShell.adding(.credentialReads),
        closeStep1: Bool = true
    ) -> TraceTestEvents {
        var t = TraceTestEvents()
        t.agent(.runStarted, at: 0)
        t.attach(coverage, at: 1)
        t.agent(Self.started(0), at: 10)
        t.observe(TraceTestEvents.write("/wt/a", .worktree), at: 11)
        t.agent(Self.completed(0), at: 20)
        t.agent(Self.started(1), at: 10_000)
        if closeStep1 {
            t.agent(Self.completed(1), at: 11_000)
            t.agent(Self.started(2), at: 20_000)
        }
        return t
    }

    private func sealedThroughAll(_ t: TraceTestEvents) -> HydrangeaTraceCompleteness {
        .sealedThrough(t.events.last!.cursor)
    }

    @Test func aCleanCoveredClosedA4StepIsNotObservedEverywhere() {
        let t = a4Session()
        let s = HydrangeaTraceSummarizer().summary(
            t.events, turn: 0, step: 0, completeness: sealedThroughAll(t))
        #expect(s.networkReach == .notObserved)
        #expect(s.outsideWorktreeWrite == .notObserved)
        #expect(s.gitDirWrite == .notObserved)
        #expect(s.credentialRead == .notObserved)
        #expect(s.toolNames == ["Bash"])
        #expect(HydrangeaTraceRedoPolicy().recommend(s) == .rerun)
    }

    @Test func observedEvidenceListsEventIDsAndAsks() {
        var t = a4Session(closeStep1: false)
        let hit = t.observe(TraceTestEvents.connect(.internet), at: 10_001)
        let write = t.observe(TraceTestEvents.write("/home/agent/x", .sharedMount), at: 10_002)
        let git = t.observe(TraceTestEvents.write("/repo/.git/refs/heads/x", .gitDir), at: 10_003)
        let s = HydrangeaTraceSummarizer().summary(
            t.events, turn: 0, step: 1, completeness: .liveThrough(ms: 10_004))
        #expect(s.networkReach == .observed([hit.id]))
        #expect(s.outsideWorktreeWrite == .observed([write.id]))
        #expect(s.gitDirWrite == .observed([git.id]))
        guard case .ask(let reasons) = HydrangeaTraceRedoPolicy().recommend(s) else {
            Issue.record("expected ask")
            return
        }
        #expect(reasons.contains(.observed(.networkReach)))
    }

    @Test func theAgentRuntimeOwnTrafficAndLocalScopesAreNotNetworkReach() {
        var t = a4Session(closeStep1: false)
        t.observe(TraceTestEvents.connect(.internet), at: 10_001, role: .agentRuntime)
        t.observe(TraceTestEvents.connect(.hostService), at: 10_002)
        t.observe(TraceTestEvents.connect(.loopback), at: 10_003)
        t.observe(TraceTestEvents.write("/tmp/x", .containerLocal), at: 10_004)
        t.observe(TraceTestEvents.write("/home/agent/x", .sharedMount), at: 10_005, verdict: .denied)
        let s = HydrangeaTraceSummarizer().summary(
            t.events, turn: 0, step: 1, completeness: .liveThrough(ms: 20_000))
        #expect(s.networkReach == .notObserved)
        #expect(s.outsideWorktreeWrite == .notObserved)
        #expect(s.refusals == 1)
    }

    @Test func aMissingFacetIsUnknownNeverClean() {
        let t = a4Session(coverage: .shellOnly)
        let s = HydrangeaTraceSummarizer().summary(
            t.events, turn: 0, step: 0, completeness: sealedThroughAll(t))
        #expect(s.networkReach == .unknown([.facetMissing(environment: "ctr-1")]))
        #expect(s.outsideWorktreeWrite == .unknown([.facetMissing(environment: "ctr-1")]))
        #expect(s.coverage.level == .shellOnly)
        // Shell redirects are still positive evidence.
        var u = a4Session(coverage: .shellOnly, closeStep1: false)
        let redirect = u.observe(
            .fileWrite(HydrangeaTraceFileWrite(
                path: "/home/agent/out", op: .known(.redirect), scope: .known(.sharedMount))),
            at: 10_001, source: .shell)
        let observed = HydrangeaTraceSummarizer().summary(
            u.events, turn: 0, step: 1, completeness: .liveThrough(ms: 20_000))
        #expect(observed.outsideWorktreeWrite == .observed([redirect.id]))
    }

    @Test func aGapInTheWindowIsUnknown() {
        var t = a4Session()
        // A loss placed outside any step, but sequenced inside step 0's window.
        t.events.insert(
            HydrangeaTraceEvent(
                seq: 4, generation: 1, atMs: 12, sessionID: TraceTestEvents.session,
                attribution: HydrangeaTraceAttribution(
                    turn: 0, step: HydrangeaTraceStepRef(
                        index: nil, phase: .known(.outsideTurn), basis: .known(.none)),
                    host: "host-a", environment: TraceTestEvents.container, source: .known(.ingest),
                    coverage: .containerWithShell),
                body: .gap(HydrangeaTraceGap(source: .known(.kernel), reason: .known(.kernelRing), count: 3))),
            at: 4)
        let resequenced = t.events.enumerated().map { $0.element.sequenced(seq: UInt64($0.offset + 1), generation: 1) }
        let s = HydrangeaTraceSummarizer().summary(
            resequenced, turn: 0, step: 0, completeness: .sealedThrough(resequenced.last!.cursor))
        #expect(s.networkReach == .unknown([.gap]))
    }

    @Test func aSharedSubjectMarkIsUnknown() {
        var t = a4Session(closeStep1: false)
        t.observe(.gap(HydrangeaTraceGap(source: .known(.kernel), reason: .known(.sharedSubject))), at: 10_001)
        let s = HydrangeaTraceSummarizer().summary(
            t.events, turn: 0, step: 1, completeness: .liveThrough(ms: 20_000))
        #expect(s.networkReach == .unknown([.sharedSubject]))
    }

    @Test func completenessMustCoverTheSlice() {
        let t = a4Session()
        let summarizer = HydrangeaTraceSummarizer()
        // Sealed only through step 0's start: step 0's boundary (step 1's start) is not covered.
        let early = summarizer.summary(
            t.events, turn: 0, step: 0, completeness: .sealedThrough(t.events[2].cursor))
        #expect(early.networkReach == .unknown([.openTail]))
        let tail = summarizer.summary(t.events, turn: 0, step: 0, completeness: .openTail(lastMs: 20_000))
        #expect(tail.networkReach == .unknown([.openTail]))
        // A live tail past the boundary plus the grace covers a closed slice.
        let live = summarizer.summary(t.events, turn: 0, step: 0, completeness: .liveThrough(ms: 11_500))
        #expect(live.networkReach == .notObserved)
        // An interrupted step is covered only by a live tail, never by a seal.
        let open = a4Session(closeStep1: false)
        let sealed = summarizer.summary(
            open.events, turn: 0, step: 1, completeness: .sealedThrough(open.events.last!.cursor))
        #expect(sealed.networkReach == .unknown([.openTail]))
    }

    @Test func aToolCallClockIsUnknownForB7() {
        var t = TraceTestEvents()
        t.agent(.runStarted, at: 0)
        t.attach(.containerWithShell, at: 1)
        t.agent(.toolCallStarted(toolCallID: "a", toolName: "Bash"), at: 10)
        t.agent(.toolResult(toolCallID: "a", isError: false), at: 20)
        t.agent(.toolCallStarted(toolCallID: "b", toolName: "Read"), at: 5_000)
        let s = HydrangeaTraceSummarizer().summary(
            t.events, turn: 0, step: 0, completeness: .sealedThrough(t.events.last!.cursor))
        #expect(s.networkReach == .unknown([.basisNotA4]))
        #expect(HydrangeaTraceRedoPolicy().recommend(s) != .rerun)
        // The same unknown for a step whose only tool is on the pure list re-runs.
        let read = HydrangeaTraceSummarizer().summary(
            t.events, turn: 0, step: 1, completeness: .liveThrough(ms: 6_000))
        #expect(read.toolNames == ["Read"])
        #expect(HydrangeaTraceRedoPolicy().recommend(read) == .rerun)
    }

    @Test func sliceTakesOverlapsLateAndBetweenStepsUpToTheNextStart() {
        var t = TraceTestEvents()
        t.agent(.runStarted, at: 0)
        t.agent(.toolCallStarted(toolCallID: "a", toolName: "Bash"), at: 10)
        t.agent(.toolCallStarted(toolCallID: "b", toolName: "Bash"), at: 11)
        let overlap = t.observe(TraceTestEvents.write("/wt/o", .worktree), at: 12)
        t.agent(.toolResult(toolCallID: "a", isError: false), at: 20)
        t.agent(.toolResult(toolCallID: "b", isError: false), at: 21)
        let late = t.observe(TraceTestEvents.write("/wt/l", .worktree), at: 1_000)
        let between = t.observe(TraceTestEvents.write("/wt/b", .worktree), at: 3_000)
        t.agent(.toolCallStarted(toolCallID: "c", toolName: "Bash"), at: 4_000)
        let inC = t.observe(TraceTestEvents.write("/wt/c", .worktree), at: 4_001)
        let summarizer = HydrangeaTraceSummarizer()
        let slice0 = summarizer.slice(t.events, turn: 0, step: 0)
        #expect(slice0.events.contains(overlap) && slice0.events.contains(late))
        #expect(!slice0.events.contains(between))  // after step 1, not step 0
        let slice1 = summarizer.slice(t.events, turn: 0, step: 1)
        #expect(slice1.events.contains(overlap) && slice1.events.contains(late))
        #expect(slice1.events.contains(between) && !slice1.events.contains(inC))
        #expect(slice1.closed)
        let index = summarizer.stepIndex(t.events)
        #expect(index.map(\.index) == [0, 1, 2])
        #expect(index[2].end == nil)
    }

    @Test func theAgentRuntimeOwnWritesAndCredentialReadsRaiseNoEvidenceOrFlag() {
        var t = a4Session(closeStep1: false)
        t.observe(TraceTestEvents.write("/home/agent/transcript", .sharedMount), at: 10_001, role: .agentRuntime)
        t.observe(
            .credentialRead(HydrangeaTraceCredentialRead(
                path: "/home/agent/.credentials.json", via: .known(.kernel))),
            at: 10_002, role: .agentRuntime)
        let summarizer = HydrangeaTraceSummarizer()
        let s = summarizer.summary(t.events, turn: 0, step: 1, completeness: .liveThrough(ms: 20_000))
        #expect(s.outsideWorktreeWrite == .notObserved)
        #expect(s.credentialRead == .notObserved)
        let flags = summarizer.stepIndex(t.events).first { $0.index == 1 }?.flags
        #expect(flags?.outsideWorktreeWrite == false && flags?.credentialRead == false)

        // The same events from a tool process are evidence.
        var u = a4Session(closeStep1: false)
        let write = u.observe(TraceTestEvents.write("/home/agent/x", .sharedMount), at: 10_001, role: .tool)
        let read = u.observe(
            .credentialRead(HydrangeaTraceCredentialRead(
                path: "/home/agent/.netrc", via: .known(.kernel))),
            at: 10_002, role: .tool)
        let v = summarizer.summary(u.events, turn: 0, step: 1, completeness: .liveThrough(ms: 20_000))
        #expect(v.outsideWorktreeWrite == .observed([write.id]))
        #expect(v.credentialRead == .observed([read.id]))
        let toolFlags = summarizer.stepIndex(u.events).first { $0.index == 1 }?.flags
        #expect(toolFlags?.outsideWorktreeWrite == true && toolFlags?.credentialRead == true)
    }

    @Test func theRecommendationTable() {
        func summary(_ network: HydrangeaTraceEvidence, tools: [String]) -> HydrangeaTraceStepSummary {
            HydrangeaTraceStepSummary(
                turn: 0, step: 0, toolNames: tools, networkReach: network,
                outsideWorktreeWrite: .notObserved, gitDirWrite: .notObserved,
                credentialRead: .notObserved, refusals: 0, coverage: .containerWithShell,
                completeness: .liveThrough(ms: 0))
        }
        let policy = HydrangeaTraceRedoPolicy()
        #expect(policy.recommend(summary(.observed(["g1.1"]), tools: ["Read"])) == .ask([.observed(.networkReach)]))
        #expect(policy.recommend(summary(.unknown([.gap]), tools: ["Bash"])) == .ask([.unknown(.networkReach, [.gap])]))
        #expect(policy.recommend(summary(.unknown([.gap]), tools: ["Read"])) == .rerun)
        #expect(policy.recommend(summary(.notObserved, tools: ["Bash"])) == .rerun)
        #expect(policy.recommend(summary(.notObserved, tools: ["WebFetch"])) == .ask([.inProcessTool("WebFetch")]))
    }
}

extension HydrangeaTraceCoverage {
    func adding(_ facet: Facet) -> HydrangeaTraceCoverage {
        HydrangeaTraceCoverage(facets: (facets ?? []) + [.known(facet)])
    }
}
