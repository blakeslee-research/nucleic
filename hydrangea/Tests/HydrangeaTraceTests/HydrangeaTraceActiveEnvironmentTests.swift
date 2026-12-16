import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaTrace

/// OPT-0.2 (owner's ruling X-8, "only what the step used"): a step's coverage is the intersection
/// over the environments ACTIVE in its slice, not over every environment ever attached to the
/// session. Active means (i) it produced a non-agent event in the slice, (ii) the place the step's
/// tool call ran, as the producer stated it, or (iii) it is a session container live at the
/// window's end.
///
/// The summary decides whether a step's side effects were observed, which later decides whether
/// the step may be redone on its own: an environment dropped from the set that the step acted in
/// would turn an unobserved effect into `notObserved`. The tests marked "guard" pin answers that
/// must stay conservative; the rest fail on the code before the change.
///
/// **Event order.** The adapters announce a tool call (`toolCallStarted`) BEFORE the hook or item
/// that starts its step (`stepStarted`), so the announcement lands in the previous step; the tool
/// call's step is known only through the call id. `Scenario.step` therefore emits the production
/// order by default (`Style.production`), and the tests that need the other order, or a trace
/// recorded before targets were stated, say so (`.reversed`, `.legacy`).
@Suite struct HydrangeaTraceActiveEnvironmentTests {
    typealias Ref = HydrangeaTraceEnvironmentRef
    typealias Coverage = HydrangeaTraceCoverage

    static let main = Ref(.container, id: "ctr-1")
    static let scratch = Ref(.container, id: "scratch-1")
    static let host = Ref(.host, id: "host")
    static let vm = Ref(.macVM, id: "vm-1")
    /// What the node attributes an agent event to by default: the observing host's own device ref.
    static let producer = Ref(.host, id: "host-a")

    /// A gate-active container with the shell and credential rules: every facet B7 reads.
    static let full = Coverage.containerWithShell.adding(.credentialReads)
    static let kernelOnly = Coverage([.processExec, .fileWrites, .network, .credentialReads])

    /// A session built the way a producer would, one environment at a time.
    struct Scenario {
        var t = TraceTestEvents()
        var at: UInt64 = 0
        /// The step started and not yet completed (the adapters complete step N-1 when N starts).
        var openStep: Int?

        /// How a step's events are emitted.
        enum Style {
            /// What the Claude and Codex adapters emit: the call is announced first (landing in the
            /// step still open), then the previous step completes, then the step starts. Both the
            /// call and the step start carry the target (the node stamps the start with the target
            /// of the same call id). The first step of a turn is emitted `.reversed`: a call
            /// announced before any step marker opens a step of the tool-call clock, which is a
            /// different (and older) question than the one these tests ask.
            case production
            /// The step starts first and the call is announced inside it (so it maps to the step
            /// by the call id at once). The start has nothing to be stamped with.
            case reversed
            /// A trace recorded before targets were stated: production order, placeholders only.
            case legacy
        }

        mutating func tick() -> UInt64 {
            at += 100
            return at
        }

        /// An agent signal, attributed to `environment` (the producer's own ref when nil).
        mutating func signal(
            _ signal: HydrangeaTraceAgentSignal, to environment: Ref? = nil,
            coverage: Coverage = .unknown
        ) {
            let saved = (t.environment, t.coverage)
            t.environment = environment ?? HydrangeaTraceActiveEnvironmentTests.producer
            t.coverage = coverage
            t.agent(signal, at: tick())
            (t.environment, t.coverage) = saved
        }

        /// An `environment` event: `environment` declares `coverage`. `agentMarked` says whether the
        /// declaration carries the agent's pid (the mark of the container that runs THIS session's
        /// agent, `feedHydrangeaTrace(agentExec:)`); by default only `main`, the session container,
        /// does. A scratch box never has one.
        mutating func declare(_ environment: Ref, _ coverage: Coverage, agentMarked: Bool? = nil) {
            t.environment = environment
            guard agentMarked ?? (environment == HydrangeaTraceActiveEnvironmentTests.main) else {
                t.attach(coverage, at: tick())
                return
            }
            t.coverage = coverage
            lastMarked = (environment, coverage)
            t.observe(
                .environment(HydrangeaTraceEnvironment(
                    environment: environment, coverage: coverage, gate: "active", agentPid: 4242)),
                at: tick(), source: .ingest)
        }

        /// The container the agent's exec feed last marked, and the coverage it declared then: each
        /// run's exec feed marks it again, right after that run's `turnStarted` (the sentinel pid
        /// first; the real pid only follows a matching exec record, which these tests do not model).
        var lastMarked: (environment: Ref, coverage: Coverage)?

        /// A kernel or shell event of `environment`, recorded at `coverage` (what that environment
        /// declared when the event was recorded).
        mutating func emit(
            _ body: HydrangeaTraceBody, in environment: Ref, coverage: Coverage,
            source: HydrangeaTraceAttribution.Source = .kernel
        ) {
            t.environment = environment
            t.coverage = coverage
            t.observe(body, at: tick(), source: source)
        }

        /// A run starts: `turnStarted`, then (when an earlier run marked a container and `remark` is
        /// true) that run's exec feed marks the container again, as the app does per launch, with
        /// the sentinel pid. `remark: false` models a turn whose agent did not start in the container
        /// (a run that moved to the host).
        mutating func turn(_ index: Int, remark: Bool = true) {
            signal(.turnStarted(turnIndex: index))
            guard remark, let marked = lastMarked else { return }
            t.environment = marked.environment
            t.coverage = marked.coverage
            t.observe(
                .environment(HydrangeaTraceEnvironment(
                    environment: marked.environment, coverage: marked.coverage, gate: "active",
                    agentPid: UInt32.max)),
                at: tick(), source: .ingest)
        }

        /// The call's start marker, the way the adapters build it.
        static func marker(_ index: Int, _ name: String) -> StepStarted {
            StepStarted(stepIndex: index, toolCallID: "c\(index)", toolName: name)
        }

        mutating func complete(_ index: Int, _ name: String = "Bash") {
            signal(.stepCompleted(StepCompleted(
                stepIndex: index, toolCallID: "c\(index)", toolName: name,
                durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: nil))))
        }

        mutating func closeOpenStep() {
            guard let open = openStep else { return }
            complete(open)
            openStep = nil
        }

        /// One tool call that is also one step. `environment` is where it ran (nil: the agent's
        /// own environment); `startStated: false` leaves the step start without the target, and
        /// `startCallID` gives the step start another call id than the announcement's (a start
        /// nothing can tie to its call).
        mutating func step(
            _ index: Int, attributedTo environment: Ref? = nil, name: String = "Bash",
            style: Style = .production, startStated: Bool = true, startCallID: String? = nil,
            _ body: (inout Scenario) -> Void = { _ in }
        ) {
            let stated = environment ?? Ref.ownToolTarget
            let call = HydrangeaTraceAgentSignal.toolCallStarted(toolCallID: "c\(index)", toolName: name)
            let start = HydrangeaTraceAgentSignal.stepStarted(
                StepStarted(stepIndex: index, toolCallID: startCallID ?? "c\(index)", toolName: name))
            switch (style, openStep == nil) {
            case (.production, false):
                signal(call, to: stated)
                closeOpenStep()
                signal(start, to: startStated ? stated : nil)
            case (.production, true), (.reversed, _):
                closeOpenStep()
                signal(start)
                signal(call, to: stated)
            case (.legacy, _):
                signal(call)
                closeOpenStep()
                signal(start)
            }
            openStep = index
            body(&self)
        }

        mutating func endTurn() {
            closeOpenStep()
            signal(.turnCompleted)
        }

        func summary(turn: Int, step: Int) -> HydrangeaTraceStepSummary {
            HydrangeaTraceSummarizer().summary(
                t.events, turn: turn, step: step, completeness: .sealedThrough(t.events.last!.cursor))
        }

        /// The step the event of call `callID` (the announcement) was placed in.
        func announcedIn(_ callID: String) -> Int? {
            for event in t.events {
                if case .agentStep(let agent) = event.body, agent.phase == .toolCall,
                    agent.toolCallID == callID
                {
                    return event.attribution.step.index
                }
            }
            return nil
        }
    }

    private static func write(_ scope: HydrangeaTraceFileWrite.Scope = .worktree) -> HydrangeaTraceBody {
        TraceTestEvents.write("/wt/a", scope)
    }

    private func facetMissing(_ id: String) -> HydrangeaTraceUnknownReason {
        .facetMissing(environment: id)
    }

    // MARK: The four named cases

    /// The bug: a `host_exec` in turn 0 left the host environment attached for the rest of the
    /// session, so every later step read as shell-only.
    @Test func aHostExecInTurnZeroDoesNotTaintAContainerOnlyStepInTurnOne() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.host, .shellOnly)
        s.step(0) { $0.emit(Self.write(.host), in: Self.host, coverage: .shellOnly, source: .shell) }
        s.endTurn()
        s.turn(1)
        s.step(0) { $0.emit(Self.write(), in: Self.main, coverage: Self.full) }
        s.endTurn()

        let summary = s.summary(turn: 1, step: 0)
        #expect(summary.networkReach == .notObserved)
        #expect(summary.outsideWorktreeWrite == .notObserved)
        #expect(summary.gitDirWrite == .notObserved)
        #expect(summary.credentialRead == .notObserved)
        #expect(summary.coverage == Self.full)
        #expect(HydrangeaTraceRedoPolicy().recommend(summary) == .rerun)
    }

    /// Guard: the step that ran the host command itself is still tainted by the host's coverage.
    @Test func aHostExecInTheSameStepStillCounts() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.host, .shellOnly)
        s.step(0) { $0.emit(Self.write(), in: Self.host, coverage: .shellOnly, source: .shell) }
        s.endTurn()

        let summary = s.summary(turn: 0, step: 0)
        #expect(summary.networkReach == .unknown([facetMissing("host")]))
        #expect(summary.outsideWorktreeWrite == .unknown([facetMissing("host")]))
        #expect(summary.coverage == .shellOnly)
        #expect(HydrangeaTraceRedoPolicy().recommend(summary) != .rerun)
    }

    /// Guard: an environment attached long before still counts in the step it emits in.
    @Test func anEnvironmentThatEmitsInTheStepCountsEvenIfAttachedEarlier() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.vm, .macGuestShell)
        s.step(0) { $0.emit(Self.write(), in: Self.main, coverage: Self.full) }
        s.endTurn()
        s.turn(1)
        s.step(0) {
            $0.emit(Self.write(), in: Self.main, coverage: Self.full)
            $0.emit(Self.write(), in: Self.vm, coverage: .macGuestShell, source: .shell)
        }
        s.endTurn()

        #expect(s.summary(turn: 0, step: 0).networkReach == .notObserved)
        let summary = s.summary(turn: 1, step: 0)
        #expect(summary.networkReach == .unknown([facetMissing("vm-1")]))
        #expect(summary.credentialRead == .unknown([facetMissing("vm-1")]))
    }

    /// Guard: a step with no events of its own still answers for the session's container.
    @Test func theMainContainerCountsWithNoEventsInTheStep() {
        var degraded = Scenario()
        degraded.turn(0)
        degraded.declare(Self.main, .shellOnly)
        degraded.step(0)
        degraded.endTurn()
        let unknown = degraded.summary(turn: 0, step: 0)
        #expect(unknown.networkReach == .unknown([facetMissing("ctr-1")]))
        #expect(unknown.outsideWorktreeWrite == .unknown([facetMissing("ctr-1")]))
        #expect(HydrangeaTraceRedoPolicy().recommend(unknown) != .rerun)

        var covered = Scenario()
        covered.turn(0)
        covered.declare(Self.main, Self.full)
        covered.step(0)
        covered.endTurn()
        let clean = covered.summary(turn: 0, step: 0)
        #expect(clean.networkReach == .notObserved)
        #expect(clean.coverage == Self.full)
    }

    // MARK: Ways an environment can be active without being named by the ruling

    /// (ii): a tool call whose target is an environment nothing ever declared. Its coverage is
    /// unknown, so the step is `unknown`; before, the environment was dropped and the container's
    /// full coverage answered `notObserved`.
    @Test func aToolCallRunInAnUndeclaredEnvironmentIsUnknown() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.step(0, attributedTo: Self.vm)
        s.endTurn()

        let summary = s.summary(turn: 0, step: 0)
        #expect(summary.networkReach == .unknown([facetMissing("vm-1")]))
        #expect(summary.coverage == .unknown)
    }

    /// (ii): a target that was declared counts at that declared coverage, whatever the event
    /// itself carries (the node records agent events with unknown coverage).
    @Test func aToolCallRunInADeclaredEnvironmentCountsAtItsDeclaredCoverage() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.vm, .macGuestShell)
        s.step(0, attributedTo: Self.vm)
        s.endTurn()

        let summary = s.summary(turn: 0, step: 0)
        #expect(summary.networkReach == .unknown([facetMissing("vm-1")]))
        #expect(summary.coverage == .macGuestShell)
    }

    /// "Own": a tool call in the agent's own environment adds nothing to the session's container,
    /// which is declared. (It used to be the placeholder; since targets are stated, the placeholder
    /// means an older trace, see `anOldTrace...` below.)
    @Test func aToolCallInTheAgentsOwnEnvironmentAddsNothingWhenTheContainerIsDeclared() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.step(0)
        s.endTurn()

        let summary = s.summary(turn: 0, step: 0)
        #expect(summary.networkReach == .notObserved)
        #expect(summary.coverage == Self.full)
    }

    /// Guard: the producer's own host ref does count once something declared it an environment.
    @Test func theProducersHostRefCountsWhenItWasDeclaredAnEnvironment() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.producer, .shellOnly)
        s.step(0)
        s.endTurn()

        let summary = s.summary(turn: 0, step: 0)
        #expect(summary.networkReach == .unknown([facetMissing("host-a")]))
    }

    /// Guard: an environment whose `environment` event arrives after the window's end, but which
    /// emitted in the slice, counts at the coverage its own events carried.
    @Test func anEnvironmentDeclaredAfterTheWindowEndCountsAtItsEventsCoverage() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.step(0) { $0.emit(Self.write(), in: Self.vm, coverage: .macGuestShell, source: .shell) }
        s.endTurn()
        s.at += 60_000  // well past the late grace: placed outside the step
        s.declare(Self.vm, .macGuestShell)

        let summary = s.summary(turn: 0, step: 0)
        #expect(summary.networkReach == .unknown([facetMissing("vm-1")]))
        #expect(summary.coverage == .macGuestShell)
    }

    /// A downgrade declared after the window's end does not reach back into the step; the step
    /// reads the coverage in force at its end.
    @Test func aCoverageDeclaredAfterTheWindowEndDoesNotChangeTheStep() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.step(0)
        s.endTurn()
        s.at += 60_000  // well past the late grace: placed outside the step
        s.declare(Self.main, .shellOnly)

        #expect(s.summary(turn: 0, step: 0).networkReach == .notObserved)
    }

    /// Guard: an environment attached during the step (its `environment` event placed in the
    /// slice) counts, though it emitted nothing else.
    @Test func anEnvironmentAttachedInsideTheStepCounts() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.step(0) { $0.declare(Self.vm, .macGuestShell) }
        s.endTurn()

        let summary = s.summary(turn: 0, step: 0)
        #expect(summary.networkReach == .unknown([facetMissing("vm-1")]))
    }

    /// Guard: an environment nothing declared still counts at the coverage its event carried.
    @Test func anUndeclaredEnvironmentThatEmitsCountsAtItsEventsCoverage() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.step(0) { $0.emit(Self.write(), in: Self.vm, coverage: .unknown) }
        s.endTurn()

        let summary = s.summary(turn: 0, step: 0)
        #expect(summary.networkReach == .unknown([facetMissing("vm-1")]))
        #expect(summary.coverage == .unknown)
    }

    /// A step with no events at all (an index nothing started), in a trace that states places,
    /// answers for the container only.
    @Test func aStepWithNoEventsInANewTraceReportsOnlyTheContainer() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, .shellOnly)
        s.declare(Self.host, .shellOnly)
        s.step(0)
        s.endTurn()

        let summary = s.summary(turn: 0, step: 7)
        #expect(summary.networkReach == .unknown([facetMissing("ctr-1"), .openTail, .basisNotA4]))
        #expect(summary.coverage == .shellOnly)
    }

    // MARK: Containers

    /// Guard: a container a newer one shadowed is still live, so the step may have acted in it:
    /// the older container's partial coverage still counts. Dropping it (counting only the newest
    /// container) would read this step as `notObserved`.
    @Test func aLiveContainerShadowedByANewerOneStillCounts() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, .shellOnly)
        s.declare(Self.scratch, Self.kernelOnly)
        s.step(0)
        s.endTurn()

        let summary = s.summary(turn: 0, step: 0)
        #expect(summary.networkReach == .unknown([facetMissing("ctr-1")]))
        #expect(summary.coverage == .shellOnly.intersection(Self.kernelOnly))
    }

    /// A container that was stopped (its newest declared coverage is `none`) and replaced no
    /// longer taints later steps; before, its `none` coverage downgraded every step for good.
    @Test func aStoppedContainerThatWasReplacedDoesNotTaintLaterSteps() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.main, .none)
        // The replacement runs the agent now: its declaration carries the mark.
        s.declare(Self.scratch, Self.full, agentMarked: true)
        s.step(0)
        s.endTurn()

        let summary = s.summary(turn: 0, step: 0)
        #expect(summary.networkReach == .notObserved)
        #expect(summary.coverage == Self.full)
    }

    /// Guard: the newest container counts even when it is the stopped one (nothing replaced it).
    /// An "own" step also counts the host then: the agent's container is not live.
    @Test func theNewestContainerCountsEvenWhenItIsStopped() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.main, .none)
        s.step(0)
        s.endTurn()

        let summary = s.summary(turn: 0, step: 0)
        #expect(summary.networkReach == .unknown([facetMissing("ctr-1"), facetMissing("host")]))
    }

    // MARK: P2-B: "own" is decided by the container that runs THIS session's agent

    /// A host-run session that called `linux_container` once: the scratch box is declared (fully
    /// covered, no agent mark) and the built-in `Write` on the host is stamped "own". The scratch
    /// box is not where the agent runs, so the step counts the host and reads `unknown`. Before,
    /// any declared container covered an "own" step.
    @Test func aScratchContainerDoesNotCoverAnOwnStep() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.scratch, Self.full)
        s.step(0, name: "Read")
        s.step(1, name: "Write")
        s.endTurn()

        let write = s.summary(turn: 0, step: 1)
        #expect(write.outsideWorktreeWrite == .unknown([facetMissing("host")]))
        #expect(write.networkReach == .unknown([facetMissing("host")]))
        #expect(HydrangeaTraceRedoPolicy().recommend(write) != .rerun)
    }

    /// The session's own container, declared with the agent's mark, answers for an "own" step
    /// even while a scratch box is declared too (the box counts only through the live-container
    /// rule, here fully covered).
    @Test func aContainerWithTheAgentMarkCoversAnOwnStep() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.scratch, Self.full)
        s.step(0, name: "Read")
        s.step(1, name: "Write")
        s.endTurn()

        #expect(s.summary(turn: 0, step: 1).outsideWorktreeWrite == .notObserved)
    }

    /// What production writes today: the session container declared WITHOUT the mark, because
    /// nothing calls `feedHydrangeaTrace(agentExec:)`. Every "own" step reads `unknown` (the host
    /// counts), the safe direction.
    @Test func aContainerDeclaredWithoutTheAgentMarkDoesNotCoverAnOwnStep() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full, agentMarked: false)
        s.step(0, name: "Read")
        s.step(1, name: "Write")
        s.endTurn()

        #expect(s.summary(turn: 0, step: 1).outsideWorktreeWrite == .unknown([facetMissing("host")]))
    }

    /// The mark can arrive after the first steps (the exec is fed once the process has started):
    /// the early steps read `unknown`, the later ones as before. The mark is the same
    /// declaration again, now with the pid.
    @Test func aMarkThatArrivesLaterCoversOnlyTheLaterSteps() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full, agentMarked: false)
        s.step(0, name: "Read")
        s.step(1, name: "Write")
        s.step(2, name: "Write") { $0.declare(Self.main, Self.full, agentMarked: true) }
        s.endTurn()

        #expect(s.summary(turn: 0, step: 1).outsideWorktreeWrite == .unknown([facetMissing("host")]))
        #expect(s.summary(turn: 0, step: 2).outsideWorktreeWrite == .notObserved)
    }

    /// A marked container that was stopped is no longer where the agent runs.
    @Test func aStoppedMarkedContainerDoesNotCoverAnOwnStep() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.step(0, name: "Read")
        s.declare(Self.main, .none, agentMarked: false)
        s.step(1, name: "Write")
        s.endTurn()

        #expect(s.summary(turn: 0, step: 1).outsideWorktreeWrite
            == .unknown([facetMissing("ctr-1"), facetMissing("host")]))
    }

    /// Old traces are untouched: no stamp, no "own" reading, so the mark never matters.
    @Test func anOldTraceIsReadAsBeforeWhateverTheMark() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full, agentMarked: false)
        s.step(0, name: "Read", style: .legacy)
        s.step(1, name: "Write", style: .legacy)
        s.endTurn()

        #expect(s.summary(turn: 0, step: 1).outsideWorktreeWrite == .notObserved)
    }

    // MARK: Accepted risk of X-8

    /// ACCEPTED BY THE OWNER'S RULING (X-8), pinned so a change of the ruling shows here: the wire
    /// has no detach or process-exit event, so a background process an earlier step left running
    /// in the host environment is not seen by a later step that only uses the container. Before,
    /// the host environment stayed attached and this step read `unknown`.
    @Test func aBackgroundProcessLeftInAHostEnvironmentIsNotSeenByALaterStep() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.host, .shellOnly)
        s.step(0) {
            $0.emit(
                .processExec(HydrangeaTraceProcessExec(path: "/bin/sleep", comm: "sleep", pid: 4242)),
                in: Self.host, coverage: .shellOnly, source: .shell)
        }
        s.endTurn()
        s.turn(1)
        s.step(0)
        s.endTurn()

        #expect(s.summary(turn: 0, step: 0).networkReach == .unknown([facetMissing("host")]))
        #expect(s.summary(turn: 1, step: 0).networkReach == .notObserved)
    }

    // MARK: P2-1: the call's target lands in the step that made the call

    /// Four steps, step 2 a computer-use click in a VM that left no captured event. In the order
    /// the adapters emit, the announcement of call 2 lands in step 1 (still open); the step start
    /// of step 2 carries the target of the same call id. Step 2 is `unknown(vm)`; steps 1 and 3 are
    /// not touched by it. Before the fix the target counted in step 1 and step 2 read
    /// `notObserved`: the unsafe answer.
    @Test func aVMClickReadsUnknownInItsOwnStepNotInThePreviousOne() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.vm, .macGuestShell)
        s.step(0, name: "Read")
        s.step(1, name: "Read")
        s.step(2, attributedTo: Self.vm, name: "mac_vm_computer")
        s.step(3, name: "Read")
        s.endTurn()

        #expect(s.announcedIn("c2") == 1, "the premise: the announcement lands in the previous step")
        let click = s.summary(turn: 0, step: 2)
        #expect(click.networkReach == .unknown([facetMissing("vm-1")]))
        #expect(click.coverage == .macGuestShell)
        #expect(HydrangeaTraceRedoPolicy().recommend(click) != .rerun)
        #expect(s.summary(turn: 0, step: 1).networkReach == .notObserved)
        #expect(s.summary(turn: 0, step: 3).networkReach == .notObserved)
    }

    /// The same answers when the step starts first and the call is announced inside it: the call id
    /// ties the call to its step, not the order of the two events.
    @Test func theSameAnswersWhenTheStepStartsBeforeTheCall() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.vm, .macGuestShell)
        s.step(0, name: "Read", style: .reversed)
        s.step(1, name: "Read", style: .reversed)
        s.step(2, attributedTo: Self.vm, name: "mac_vm_computer", style: .reversed)
        s.step(3, name: "Read", style: .reversed)
        s.endTurn()

        #expect(s.announcedIn("c2") == 2)
        #expect(s.summary(turn: 0, step: 2).networkReach == .unknown([facetMissing("vm-1")]))
        #expect(s.summary(turn: 0, step: 1).networkReach == .notObserved)
        #expect(s.summary(turn: 0, step: 3).networkReach == .notObserved)
    }

    /// When the node's tie is missing (the step start carries no target: the node had nothing
    /// pending for the call), the summary ties the start to the stamped announcement of the same
    /// call id earlier in the trace, so the target counts in the step that ran the call AND where
    /// the call was announced: both neighbours read `unknown`. A prompt too many, never one too
    /// few. (This one has a declared VM as the target, which even the older rule counted: it
    /// could not see the defect the host version below pins.)
    @Test func aCallWithNoTieToItsStepCountsForBothNeighbours() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.vm, .macGuestShell)
        s.step(0, name: "Read")
        s.step(1, name: "Read")
        s.step(2, attributedTo: Self.vm, name: "mac_vm_computer", startStated: false)
        s.step(3, name: "Read")
        s.endTurn()

        #expect(s.summary(turn: 0, step: 1).networkReach == .unknown([facetMissing("vm-1")]))
        #expect(s.summary(turn: 0, step: 2).networkReach == .unknown([facetMissing("vm-1")]))
        #expect(s.summary(turn: 0, step: 3).networkReach == .notObserved)
    }

    /// P2-A (a): the same with the HOST as the target. The host never declares, so the older rule
    /// (which counts only environments that declared themselves) read step 2 as `notObserved`
    /// while a host command ran in it. The start is tied through the trace to the stamped
    /// announcement, and the host counts in its own step.
    @Test func aStartTiedOnlyThroughTheTraceCountsAHostCallInItsOwnStep() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.step(0, name: "Read")
        s.step(1, name: "Read")
        s.step(2, attributedTo: Self.host, name: "mcp__nucleic__host_exec", startStated: false)
        s.step(3, name: "Read")
        s.endTurn()

        let call = s.summary(turn: 0, step: 2)
        #expect(call.networkReach == .unknown([facetMissing("host")]))
        #expect(call.outsideWorktreeWrite == .unknown([facetMissing("host")]))
        #expect(HydrangeaTraceRedoPolicy().recommend(call) != .rerun)
        #expect(s.summary(turn: 0, step: 3).networkReach == .notObserved)
    }

    /// The tie reaches across turns: a paused turn is continued in the next one, where the step
    /// starts with the call id announced before the pause.
    @Test func aStartInALaterTurnIsTiedToTheAnnouncementOfTheTurnBefore() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.step(0, name: "Read")
        s.signal(
            .toolCallStarted(toolCallID: "held", toolName: "mcp__nucleic__nucleic_send_message"),
            to: Self.host)
        s.endTurn()
        s.turn(1)
        s.signal(.stepStarted(StepStarted(
            stepIndex: 0, toolCallID: "held", toolName: "mcp__nucleic__nucleic_send_message")))
        s.complete(0, "mcp__nucleic__nucleic_send_message")
        s.endTurn()

        #expect(s.summary(turn: 1, step: 0).networkReach == .unknown([facetMissing("host")]))
    }

    /// The start whose call was announced AFTER it (the step starts first), still unstamped by the
    /// node: the announcement in the same step ties it, the host counts.
    @Test func aStartTiedToALaterAnnouncementInItsOwnStepCountsIt() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.step(0, name: "Read", style: .reversed)
        s.step(1, attributedTo: Self.host, name: "mcp__nucleic__host_exec", style: .reversed)
        s.endTurn()

        #expect(s.summary(turn: 0, step: 1).networkReach == .unknown([facetMissing("host")]))
    }

    /// P2-A (b): a step start nothing can tie (another call id than any announcement), in a trace
    /// that states places, adds the unresolved environment: the call may have acted anywhere. The
    /// announcement counts where it was placed (step 1), as before.
    @Test func anUntiedStartInANewTraceIsUnresolved() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.step(0, name: "Read")
        s.step(1, name: "Read")
        s.step(
            2, attributedTo: Self.host, name: "mcp__nucleic__host_exec", startStated: false,
            startCallID: "another-call")
        s.step(3, name: "Read")
        s.endTurn()

        let call = s.summary(turn: 0, step: 2)
        #expect(call.networkReach == .unknown([facetMissing("unresolved")]))
        #expect(HydrangeaTraceRedoPolicy().recommend(call) != .rerun)
        #expect(s.summary(turn: 0, step: 1).networkReach == .unknown([facetMissing("host")]))
        #expect(s.summary(turn: 0, step: 3).networkReach == .notObserved)
    }

    /// The same with a declared VM as the target (the case the older rule happened to count).
    @Test func anUntiedStartInANewTraceIsUnresolvedForAVMToo() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.vm, .macGuestEndpointSecurity)
        s.step(0, name: "Read")
        s.step(
            1, attributedTo: Self.vm, name: "mac_vm_computer", startStated: false,
            startCallID: "another-call")
        s.endTurn()

        #expect(s.summary(turn: 0, step: 1).networkReach == .unknown([facetMissing("unresolved")]))
    }

    /// A step start with no call id at all cannot be tied either.
    @Test func aStartWithNoCallIDInANewTraceIsUnresolved() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.step(0, name: "Read")
        s.closeOpenStep()
        s.signal(.stepStarted(StepStarted(stepIndex: 1, toolCallID: nil, toolName: "Edit")))
        s.complete(1, "Edit")
        s.endTurn()

        #expect(s.summary(turn: 0, step: 1).networkReach == .unknown([facetMissing("unresolved")]))
    }

    /// A trace of the older build (no stamp anywhere): an untied start is read by the older rule,
    /// as before, so the container alone answers. The owner's decision: keep the old rule for old
    /// traces.
    @Test func anUntiedStartInAnOldTraceKeepsTheOlderRule() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.step(0, name: "Read", style: .legacy)
        s.step(1, name: "Edit", style: .legacy)
        s.endTurn()

        #expect(s.summary(turn: 0, step: 1).networkReach == .notObserved)
    }

    /// The exact event sequence of Claude Code with two tool calls announced in one message: the
    /// stream announces calls 1 and 2 while step 0 is open, then each hook closes the step before
    /// it and starts its own (ClaudeStepBoundary.Tracker.preToolUse: stepCompleted(N-1), then
    /// stepStarted(N); ClaudeStreamDecoder emits the announcement at `content_block_start`).
    @Test func theClaudeSequenceWithParallelCalls() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.vm, .macGuestShell)
        let own = Ref.ownToolTarget
        s.signal(.toolCallStarted(toolCallID: "c0", toolName: "Read"), to: own)
        s.signal(.stepStarted(StepStarted(stepIndex: 0, toolCallID: "c0", toolName: "Read")), to: own)
        s.signal(.toolResult(toolCallID: "c0", isError: false))
        // The next message announces both calls before either hook fires.
        s.signal(.toolCallStarted(toolCallID: "c1", toolName: "mcp__nucleic__mac_vm_computer"), to: Self.vm)
        s.signal(.toolCallStarted(toolCallID: "c2", toolName: "Read"), to: own)
        s.complete(0, "Read")
        s.signal(
            .stepStarted(StepStarted(stepIndex: 1, toolCallID: "c1", toolName: "mcp__nucleic__mac_vm_computer")),
            to: Self.vm)
        s.signal(.toolResult(toolCallID: "c1", isError: false))
        s.complete(1, "mcp__nucleic__mac_vm_computer")
        s.signal(.stepStarted(StepStarted(stepIndex: 2, toolCallID: "c2", toolName: "Read")), to: own)
        s.signal(.toolResult(toolCallID: "c2", isError: false))
        s.complete(2, "Read")
        s.signal(.turnCompleted)

        #expect(s.announcedIn("c1") == 0 && s.announcedIn("c2") == 0)
        #expect(s.summary(turn: 0, step: 1).networkReach == .unknown([facetMissing("vm-1")]))
        #expect(s.summary(turn: 0, step: 2).networkReach == .notObserved)
        // Step 0 is the first of the turn: its first call came before any step marker, so the
        // step is read under the tool-call clock (a different, older caveat); the VM is not in it.
        #expect(s.summary(turn: 0, step: 0).networkReach == .unknown([.basisNotA4]))
    }

    /// The exact event sequence of Codex: per `item/started` the decoder's announcement comes
    /// first, then the step tracker's start (CodexAppServerBackend: decoded events, then
    /// `stepTracker.notification`); the rollout record closes the step. Call 1 is announced after
    /// step 0 closed, so it lands in step 0 as a late event. A `fileChange` item has no
    /// announcement at all: its step start can be tied to nothing and, in a trace that states
    /// places, counts the unresolved environment (not the older rule, which would count the VM).
    @Test func theCodexSequenceWithALateAnnouncementAndAFileChange() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.vm, .macGuestShell)
        let own = Ref.ownToolTarget
        s.signal(.toolCallStarted(toolCallID: "c0", toolName: "Bash"), to: own)
        s.signal(.stepStarted(StepStarted(stepIndex: 0, toolCallID: "c0", toolName: "commandExecution")), to: own)
        s.signal(.toolResult(toolCallID: "c0", isError: false))
        s.complete(0, "commandExecution")
        s.signal(.toolCallStarted(toolCallID: "c1", toolName: "mcp__nucleic__mac_vm_computer"), to: Self.vm)
        s.signal(.stepStarted(StepStarted(stepIndex: 1, toolCallID: "c1", toolName: "mac_vm_computer")), to: Self.vm)
        s.signal(.toolResult(toolCallID: "c1", isError: false))
        s.complete(1, "mac_vm_computer")
        s.signal(.stepStarted(StepStarted(stepIndex: 2, toolCallID: "f2", toolName: "fileChange")))
        s.complete(2, "fileChange")
        s.signal(.turnCompleted)

        #expect(s.announcedIn("c1") == 0, "the premise: the announcement is a late event of step 0")
        #expect(s.summary(turn: 0, step: 1).networkReach == .unknown([facetMissing("vm-1")]))
        // The edit step can be tied to nothing: the unresolved environment counts.
        #expect(s.summary(turn: 0, step: 2).networkReach == .unknown([facetMissing("unresolved")]))
    }

    /// P2-A / P2-E: the same Codex `fileChange` in a session that runs on the host and has a
    /// scratch container declared (fully covered). The older rule counted only the scratch
    /// container and read the patch, written on the host, as `notObserved`.
    @Test func aCodexPatchInAHostRunSessionWithAScratchContainerIsUnknown() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.scratch, Self.full)
        let own = Ref.ownToolTarget
        s.signal(.toolCallStarted(toolCallID: "c0", toolName: "Bash"), to: own)
        s.signal(.stepStarted(StepStarted(stepIndex: 0, toolCallID: "c0", toolName: "commandExecution")), to: own)
        s.complete(0, "commandExecution")
        s.signal(.stepStarted(StepStarted(stepIndex: 1, toolCallID: "f1", toolName: "fileChange")))
        s.complete(1, "fileChange")
        s.signal(.turnCompleted)

        let patch = s.summary(turn: 0, step: 1)
        #expect(patch.outsideWorktreeWrite == .unknown([facetMissing("unresolved")]))
        #expect(patch.networkReach == .unknown([facetMissing("unresolved")]))
        #expect(HydrangeaTraceRedoPolicy().recommend(patch) != .rerun)
    }

    // MARK: P2-2: an unresolved call can never read as "nothing unobserved"

    /// Three steps around an unresolved call (the monitor, a scratch container, a third-party MCP
    /// server). Whatever is declared, the call's step is `unknown`; the steps around it are not.
    private func unresolvedRun(declaring: (inout Scenario) -> Void) -> Scenario {
        var s = Scenario()
        s.turn(0)
        declaring(&s)
        s.step(0, name: "Read")
        s.step(1, name: "Read")
        s.step(2, attributedTo: Ref.unresolvedToolTarget, name: "mcp__fs__write_file")
        s.step(3, name: "Read")
        s.endTurn()
        return s
    }

    @Test func anUnresolvedCallWithNothingDeclaredIsUnknown() {
        let s = unresolvedRun { _ in }
        #expect(s.summary(turn: 0, step: 2).networkReach == .unknown([facetMissing("unresolved")]))
    }

    /// The case the review found: only the session's container is declared, fully covered, and the
    /// call acted in a place nothing declared. Before, the step read `notObserved`.
    @Test func anUnresolvedCallWithAFullyCoveredContainerOnlyIsUnknown() {
        let s = unresolvedRun { $0.declare(Self.main, Self.full) }
        let call = s.summary(turn: 0, step: 2)
        #expect(call.networkReach == .unknown([facetMissing("unresolved")]))
        #expect(call.outsideWorktreeWrite == .unknown([facetMissing("unresolved")]))
        #expect(HydrangeaTraceRedoPolicy().recommend(call) != .rerun)
        #expect(s.summary(turn: 0, step: 1).networkReach == .notObserved)
        #expect(s.summary(turn: 0, step: 3).networkReach == .notObserved)
    }

    @Test func anUnresolvedCallWithAVMDeclaredIsUnknown() {
        let s = unresolvedRun {
            $0.declare(Self.main, Self.full)
            $0.declare(Self.vm, .macGuestShell)
        }
        let call = s.summary(turn: 0, step: 2)
        #expect(call.networkReach == .unknown([facetMissing("unresolved")]))
        #expect(HydrangeaTraceRedoPolicy().recommend(call) != .rerun)
        #expect(s.summary(turn: 0, step: 3).networkReach == .notObserved)
    }

    // MARK: P2-3: places are stated; a trace from before is read by the older rule

    /// One VM click and one container-only step, recorded in `style`, the VM declared earlier.
    private func vmSession(_ style: Scenario.Style, declaring: Bool = true) -> Scenario {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        if declaring { s.declare(Self.vm, .macGuestShell) }
        s.step(0, name: "Read", style: style)
        s.step(1, attributedTo: Self.vm, name: "mac_vm_computer", style: style)
        s.step(2, name: "Read", style: style)
        s.endTurn()
        return s
    }

    /// An old trace reads exactly as it did before targets and the "only what the step used" rule:
    /// every environment attached by the slice's end counts. The VM click is `unknown(vm)` (the
    /// VM was attached), and so is a container-only step after it (the permanent taint of the old
    /// rule: the safe direction, kept for what cannot be re-recorded).
    @Test func anOldTraceReadsAsBeforeForAVMClickAndForALaterContainerOnlyStep() {
        let s = vmSession(.legacy)
        let click = s.summary(turn: 0, step: 1)
        #expect(click.networkReach == .unknown([facetMissing("vm-1")]))
        #expect(click.coverage == .macGuestShell)
        #expect(s.summary(turn: 0, step: 2).networkReach == .unknown([facetMissing("vm-1")]))
    }

    /// An old trace with only the container declared reads `notObserved` for a step with no event,
    /// as before.
    @Test func anOldTraceWithOnlyAContainerReadsAsBefore() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.step(0, name: "Read", style: .legacy)
        s.step(1, name: "Read", style: .legacy)
        s.endTurn()

        let summary = s.summary(turn: 0, step: 1)
        #expect(summary.networkReach == .notObserved)
        #expect(summary.coverage == Self.full)
    }

    /// The same session recorded by this build: the click is `unknown(vm)`, the steps around it
    /// are not tainted by the VM.
    @Test func aNewTraceReadsTheClickAsUnknownAndTheOtherStepsAsObserved() {
        let s = vmSession(.production)
        #expect(s.summary(turn: 0, step: 1).networkReach == .unknown([facetMissing("vm-1")]))
        #expect(s.summary(turn: 0, step: 2).networkReach == .notObserved)
    }

    /// A trace of two turns, the first recorded before the upgrade and the second after: each
    /// step is read by the rule of the build that recorded it.
    @Test func aTraceThatSpansTheUpgradeIsReadStepByStepAcrossTurns() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.vm, .macGuestShell)
        s.step(0, name: "Read", style: .legacy)
        s.step(1, name: "Read", style: .legacy)
        s.endTurn()
        s.turn(1)
        s.step(0, name: "Read")
        s.step(1, name: "Read")
        s.endTurn()

        #expect(s.summary(turn: 0, step: 1).networkReach == .unknown([facetMissing("vm-1")]))
        #expect(s.summary(turn: 1, step: 1).networkReach == .notObserved)
    }

    /// A turn that was running when the app was upgraded: steps 0 and 1 recorded by the old build,
    /// steps 2 and 3 by the new one. The decision is per step, not per trace.
    @Test func aTurnThatSpansTheUpgradeIsReadStepByStep() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.vm, .macGuestShell)
        s.step(0, name: "Read", style: .legacy)
        s.step(1, name: "Read", style: .legacy)
        s.step(2, attributedTo: Self.vm, name: "mac_vm_computer")
        s.step(3, name: "Read")
        s.endTurn()

        #expect(s.summary(turn: 0, step: 1).networkReach == .unknown([facetMissing("vm-1")]))
        #expect(s.summary(turn: 0, step: 2).networkReach == .unknown([facetMissing("vm-1")]))
        #expect(s.summary(turn: 0, step: 3).networkReach == .notObserved)
    }

    /// A step nothing started (no tool call, so no stamp to read): in an old trace it is read by
    /// the older rule; in a trace that already stated places before it, as a new one.
    @Test func aStepWithNoToolCallIsOldOnlyWhenNoStampPrecedesIt() {
        let old = vmSession(.legacy)
        #expect(old.summary(turn: 0, step: 9).networkReach
            == .unknown([facetMissing("vm-1"), .openTail, .basisNotA4]))
        let new = vmSession(.production)
        #expect(new.summary(turn: 0, step: 9).networkReach == .unknown([.openTail, .basisNotA4]))
    }

    /// The four cases for a tool-call event side by side, the VM declared with its shell only: a
    /// step that states nothing (step 1, recorded by an older build, inside a trace that states
    /// places: its start can be tied to nothing) counts the unresolved environment, not the older
    /// rule, which would have left the host out; a reference counts that environment; "own" adds
    /// nothing; unresolved can never be covered.
    @Test func theFourCasesOfAToolCallEvent() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.vm, .macGuestShell)
        s.step(0, name: "Read")
        s.step(1, name: "Read", style: .legacy)  // states nothing
        s.step(2, attributedTo: Self.vm, name: "mac_vm_computer")  // a reference
        s.step(3, name: "Read")  // own
        s.step(4, attributedTo: Ref.unresolvedToolTarget, name: "x")  // unresolved
        s.endTurn()

        #expect(s.summary(turn: 0, step: 1).networkReach == .unknown([facetMissing("unresolved")]))
        #expect(s.summary(turn: 0, step: 2).networkReach == .unknown([facetMissing("vm-1")]))
        #expect(s.summary(turn: 0, step: 3).networkReach == .notObserved)
        #expect(s.summary(turn: 0, step: 4).networkReach == .unknown([facetMissing("unresolved")]))
    }

    /// Guard (the owner's decision, kept for old traces): an old trace with NO container declared
    /// (a macOS VM with Endpoint Security is the only environment) reads exactly as before: the
    /// older rule counts the VM only, so the step reads `notObserved`.
    @Test func anOldTraceWithNoContainerDeclaredReadsAsBefore() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.vm, .macGuestEndpointSecurity)
        s.step(0, name: "Bash", style: .legacy)
        s.step(1, name: "Bash", style: .legacy) {
            $0.emit(Self.write(), in: Self.vm, coverage: .macGuestEndpointSecurity)
        }
        s.endTurn()

        #expect(s.summary(turn: 0, step: 1).outsideWorktreeWrite == .notObserved)
    }

    /// P2-A (c): a step with a placeholder tool-call event inside a trace that states places
    /// elsewhere (an older peer appended it) is read by the older rule, which counts the host as
    /// well, even though a container is declared.
    @Test func aPlaceholderCallInATraceThatStatesPlacesCountsTheHost() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.step(0, name: "Read")
        s.step(1, name: "Bash") {
            $0.signal(.toolCallStarted(toolCallID: "older", toolName: "mcp__nucleic__host_exec"))
        }
        s.endTurn()

        #expect(s.summary(turn: 0, step: 1).networkReach == .unknown([facetMissing("host")]))
    }

    /// Guard: the same placeholder call in a trace that never stated a place (an old trace) is
    /// read as before: the container alone answers.
    @Test func aPlaceholderCallInAnOldTraceKeepsItsOldAnswer() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.step(0, name: "Read", style: .legacy)
        s.step(1, name: "Bash", style: .legacy) {
            $0.signal(.toolCallStarted(toolCallID: "older", toolName: "mcp__nucleic__host_exec"))
        }
        s.endTurn()

        #expect(s.summary(turn: 0, step: 1).networkReach == .notObserved)
    }

    /// A host command stated as the host (`host_exec`) leaves no captured event when capture is
    /// off, but the host is never declared: the step is `unknown`. In an old trace the same step
    /// read `notObserved` (the host never posts an `environment` event): unchanged, older
    /// exposure, which stating the target closes for traces recorded from now on.
    @Test func aHostCommandStatedAsTheHostIsUnknownButAnOldTraceKeepsItsOldAnswer() {
        var new = Scenario()
        new.turn(0)
        new.declare(Self.main, Self.full)
        new.step(0, name: "Read")
        new.step(1, attributedTo: Self.host, name: "mcp__nucleic__host_exec")
        new.endTurn()
        #expect(new.summary(turn: 0, step: 1).networkReach == .unknown([facetMissing("host")]))

        var old = Scenario()
        old.turn(0)
        old.declare(Self.main, Self.full)
        old.step(0, name: "Read", style: .legacy)
        old.step(1, name: "mcp__nucleic__host_exec", style: .legacy)
        old.endTurn()
        #expect(old.summary(turn: 0, step: 1).networkReach == .notObserved)
    }

    // MARK: P2-6: an agent that is not in a container may be on the host

    /// A host-run session declares no container. A built-in tool then acts on the host, which
    /// nothing observes: the step is `unknown` even when another environment in the step (here a
    /// VM with Endpoint Security) covers the facet. Before, the host's unobserved action dropped
    /// out and the step read `notObserved`.
    @Test func aBuiltInToolWithNoContainerDeclaredMayHaveActedOnTheHost() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.vm, .macGuestEndpointSecurity)
        s.step(0, name: "Read")
        s.step(1, name: "Bash") {
            $0.emit(Self.write(), in: Self.vm, coverage: .macGuestEndpointSecurity)
        }
        s.endTurn()

        let summary = s.summary(turn: 0, step: 1)
        #expect(summary.outsideWorktreeWrite == .unknown([facetMissing("host")]))
        #expect(HydrangeaTraceRedoPolicy().recommend(summary) != .rerun)
    }

    /// The same step with the container declared: nothing extra, the container answers.
    @Test func theSameStepWithTheContainerDeclaredIsObserved() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.vm, .macGuestEndpointSecurity)
        s.step(0, name: "Read")
        s.step(1, name: "Bash") {
            $0.emit(Self.write(), in: Self.vm, coverage: .macGuestEndpointSecurity)
        }
        s.endTurn()

        #expect(s.summary(turn: 0, step: 1).outsideWorktreeWrite == .notObserved)
    }

    /// No environment declared at all: a built-in tool reads `unknown` through the host (it used
    /// to read `unknown(noEnvironment)`).
    @Test func aStepWithNoEnvironmentAtAllIsUnknown() {
        var s = Scenario()
        s.turn(0)
        s.step(0)
        s.endTurn()

        #expect(s.summary(turn: 0, step: 0).networkReach == .unknown([facetMissing("host")]))
        #expect(s.summary(turn: 0, step: 0).coverage == .unknown)
    }

    // MARK: R3-1: a call id may be reused

    /// Turn 0 announces X and starts it at the VM (both stamped); turn 1 holds a start for X that
    /// no announcement accompanies (a `fileChange` item of another call that reuses the id). The
    /// announcement of turn 0 already belonged to turn 0's own start: this start is not tied to it
    /// and reads `unresolved`, not the VM. The same for the older placeholder and for the "untied"
    /// stamp of this build.
    @Test(arguments: [nil, Ref.untiedToolTarget])
    func aReusedCallIDIsNotTiedToAnAnnouncementItsOwnStepAlreadyUsed(stamp: Ref?) {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.vm, .macGuestShell)
        s.step(0, name: "Read")
        s.step(1, attributedTo: Self.vm, name: "mac_vm_computer")
        s.endTurn()
        s.turn(1)
        s.signal(
            .stepStarted(StepStarted(stepIndex: 0, toolCallID: "c1", toolName: "fileChange")),
            to: stamp)
        s.signal(.stepCompleted(StepCompleted(
            stepIndex: 0, toolCallID: "c1", toolName: "fileChange",
            durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: nil))))
        s.endTurn()

        #expect(s.summary(turn: 0, step: 1).networkReach == .unknown([facetMissing("vm-1")]))
        let reused = s.summary(turn: 1, step: 0)
        #expect(reused.networkReach == .unknown([facetMissing("unresolved")]))
        #expect(reused.outsideWorktreeWrite == .unknown([facetMissing("unresolved")]))
        #expect(HydrangeaTraceRedoPolicy().recommend(reused) != .rerun)
    }

    /// The reversed order (the step starts, the call is announced inside it): the announcement in
    /// this step wins over an older one of the same id, which belonged to another call.
    @Test func anAnnouncementInTheStepWinsOverAnOlderOneOfTheSameID() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.vm, .macGuestShell)
        s.step(0, name: "Read")
        s.step(1, attributedTo: Self.vm, name: "mac_vm_computer")
        s.endTurn()
        s.turn(1)
        s.signal(.stepStarted(StepStarted(stepIndex: 0, toolCallID: "c1", toolName: "host_exec")))
        s.signal(.toolCallStarted(toolCallID: "c1", toolName: "host_exec"), to: Self.host)
        s.signal(.stepCompleted(StepCompleted(
            stepIndex: 0, toolCallID: "c1", toolName: "host_exec",
            durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: nil))))
        s.endTurn()

        #expect(s.summary(turn: 1, step: 0).networkReach == .unknown([facetMissing("host")]))
    }

    /// Two announcements of one id that disagree, neither followed by a start: it cannot be told
    /// which is the start's, so the start reads `unresolved`.
    @Test func twoAnnouncementsOfOneIDThatDisagreeLeaveTheStartUnresolved() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.declare(Self.vm, .macGuestShell)
        s.step(0, name: "Read")
        s.signal(.toolCallStarted(toolCallID: "held", toolName: "mac_vm_computer"), to: Self.vm)
        s.signal(.toolCallStarted(toolCallID: "held", toolName: "host_exec"), to: Self.host)
        s.endTurn()
        s.turn(1)
        s.signal(.stepStarted(StepStarted(stepIndex: 0, toolCallID: "held", toolName: "host_exec")))
        s.endTurn()

        #expect(s.summary(turn: 1, step: 0).networkReach == .unknown([facetMissing("unresolved")]))
    }

    /// Guard: two announcements of one id that AGREE tie the start as before (the host).
    @Test func twoAnnouncementsOfOneIDThatAgreeStillTieTheStart() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.step(0, name: "Read")
        s.signal(.toolCallStarted(toolCallID: "held", toolName: "host_exec"), to: Self.host)
        s.signal(.toolCallStarted(toolCallID: "held", toolName: "host_exec"), to: Self.host)
        s.endTurn()
        s.turn(1)
        s.signal(.stepStarted(StepStarted(stepIndex: 0, toolCallID: "held", toolName: "host_exec")))
        s.endTurn()

        #expect(s.summary(turn: 1, step: 0).networkReach == .unknown([facetMissing("host")]))
    }

    /// Guard: the paused-and-continued tie, with the untied stamp of this build on the start.
    @Test func anUntiedStampedStartIsStillTiedThroughTheTrace() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.full)
        s.step(0, name: "Read")
        s.signal(.toolCallStarted(toolCallID: "held", toolName: "host_exec"), to: Self.host)
        s.endTurn()
        s.turn(1)
        s.signal(
            .stepStarted(StepStarted(stepIndex: 0, toolCallID: "held", toolName: "host_exec")),
            to: Ref.untiedToolTarget)
        s.endTurn()

        #expect(s.summary(turn: 1, step: 0).networkReach == .unknown([facetMissing("host")]))
    }

    /// Review 6 F2: step 0 is a `fileChange` with id X that nothing announced (stamped untied);
    /// the NEXT item reuses X and is announced at the VM before its own step starts, so that
    /// announcement is placed in step 0's slice, after step 0's start; step 1's start of X is
    /// stamped with the VM. The announcement belongs to step 1's start, which follows it: step 0
    /// is not tied to it and reads `unresolved`, not the VM alone (which, covering file writes,
    /// would read the host write as `notObserved`).
    @Test func anAnnouncementThatALaterStartOfItsIDFollowsIsNotTiedToAnEarlierStart() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.vm, .macGuestEndpointSecurity)
        s.signal(
            .stepStarted(StepStarted(stepIndex: 0, toolCallID: "x", toolName: "fileChange")),
            to: Ref.untiedToolTarget)
        s.signal(.toolCallStarted(toolCallID: "x", toolName: "fileChange"), to: Self.vm)
        s.signal(.stepCompleted(StepCompleted(
            stepIndex: 0, toolCallID: "x", toolName: "fileChange",
            durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: nil))))
        s.signal(
            .stepStarted(StepStarted(stepIndex: 1, toolCallID: "x", toolName: "fileChange")),
            to: Self.vm)
        s.signal(.stepCompleted(StepCompleted(
            stepIndex: 1, toolCallID: "x", toolName: "fileChange",
            durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: nil))))
        s.endTurn()

        let first = s.summary(turn: 0, step: 0)
        #expect(first.outsideWorktreeWrite == .unknown([facetMissing("unresolved")]))
        #expect(HydrangeaTraceRedoPolicy().recommend(first) != .rerun)
        // Guard: step 1, stamped by the node, still counts the VM.
        #expect(s.summary(turn: 0, step: 1).networkReach == .unknown([facetMissing("vm-1")]))
    }

    // MARK: R3-2: an untied start of a new trace, before anything is stamped

    /// The first tool item of a trace is a Codex `fileChange` (never announced): its start is the
    /// first agent event, with a scratch container declared before it. A start this build could not
    /// tie says so, and is read as unresolved, not by the older rule (which would count the scratch
    /// container alone and read `notObserved`).
    @Test func anUntiedStartBeforeAnyStampedEventIsUnresolved() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.scratch, Self.full)
        s.signal(
            .stepStarted(StepStarted(stepIndex: 0, toolCallID: "f1", toolName: "fileChange")),
            to: Ref.untiedToolTarget)
        s.complete(0, "fileChange")
        s.endTurn()

        let patch = s.summary(turn: 0, step: 0)
        #expect(patch.outsideWorktreeWrite == .unknown([facetMissing("unresolved")]))
        #expect(patch.networkReach == .unknown([facetMissing("unresolved")]))
        #expect(HydrangeaTraceRedoPolicy().recommend(patch) != .rerun)
    }

    /// Guard (the owner's decision): the same events with the older placeholder (an older build
    /// stamped nothing) are read by the older rule, exactly as before.
    @Test func thePlaceholderBeforeAnyStampedEventKeepsTheOlderRule() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.scratch, Self.full)
        s.signal(.stepStarted(StepStarted(stepIndex: 0, toolCallID: "f1", toolName: "fileChange")))
        s.complete(0, "fileChange")
        s.endTurn()

        let patch = s.summary(turn: 0, step: 0)
        #expect(patch.outsideWorktreeWrite == .notObserved)
        #expect(patch.networkReach == .notObserved)
    }

    // MARK: Old readers and the wire

    /// The two stated values are open kinds (a new VALUE in an existing field), recognised by
    /// kind, and survive decode and re-encode byte for byte, as a reader that does not know the
    /// kind would keep them.
    @Test func theStatedValuesSurviveAnOldReadersRoundTrip() throws {
        for (value, name) in [
            (Ref.unresolvedToolTarget, "unresolved"), (Ref.ownToolTarget, "own"),
            (Ref.untiedToolTarget, "untied"),
        ] {
            #expect(value.kind.known == nil)
            #expect(value.id == name)
            #expect(value.isUnresolvedToolTarget == (name == "unresolved"))
            #expect(value.isOwnToolTarget == (name == "own"))
            #expect(value.isUntiedToolTarget == (name == "untied"))
            #expect(!Ref(.host, id: name).isUnresolvedToolTarget)
            #expect(!Ref(.host, id: name).isOwnToolTarget)
            #expect(!Ref(.host, id: name).isUntiedToolTarget)

            var t = TraceTestEvents()
            t.environment = value
            t.agent(.toolCallStarted(toolCallID: "c0", toolName: "x"), at: 1)
            let event = try #require(t.events.last)
            #expect(event.attribution.environment == value)

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let first = try encoder.encode(event)
            let decoded = try JSONDecoder().decode(HydrangeaTraceEvent.self, from: first)
            #expect(decoded.attribution.environment == value)
            #expect(try encoder.encode(decoded) == first)
        }
    }
}
