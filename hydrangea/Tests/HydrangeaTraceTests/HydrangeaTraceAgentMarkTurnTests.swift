import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaTrace

/// OPT-TRACE-IDENTITY: the agent marker (the agent's pid on a container's `environment` event) says
/// where the agent's own tool calls run, and it says it for ONE RUN: a marked declaration counts for
/// a step only when it belongs to the step's turn and comes after the newest `turnStarted` of that
/// turn that precedes the step's window. The app emits `turnStarted` at the start of every backend
/// run, before the agent's process exists, and again (with the same turn index) when a run is
/// continued after a takeover, so a marker of an earlier run, or of an earlier process of a continued
/// turn, can never vouch for a later run that may have moved to the host.
///
/// Event order is the producers': `turnStarted`, the gate's declaration, the exec feed's marked
/// declaration, then the steps (`Scenario.step` emits the adapters' order).
@Suite struct HydrangeaTraceAgentMarkTurnTests {
    typealias Scenario = HydrangeaTraceActiveEnvironmentTests.Scenario
    typealias Ref = HydrangeaTraceEnvironmentRef
    private static let main = HydrangeaTraceActiveEnvironmentTests.main

    /// What the app declares for a gate-active session container: no network (the gate sees
    /// `connect` only).
    static let declared = HydrangeaTraceCoverage(
        [.shellCommands, .processExec, .fileWrites, .credentialReads])

    private func missing(_ evidence: HydrangeaTraceEvidence) -> [String] {
        guard case .unknown(let reasons) = evidence else { return [] }
        return reasons.compactMap {
            if case .facetMissing(let id) = $0 { return id }
            return nil
        }
    }

    /// A run on the container: the gate declares it, then the CLI starts and the marked declaration
    /// follows.
    private func run(_ s: inout Scenario, turn: Int) {
        s.turn(turn)
        s.declare(Self.main, Self.declared, agentMarked: false)
        s.declare(Self.main, Self.declared, agentMarked: true)
    }

    @Test func aMarkerOfThisRunVouchesForAnOwnStep() {
        var s = Scenario()
        run(&s, turn: 0)
        s.step(0)
        s.endTurn()
        let summary = s.summary(turn: 0, step: 0)
        // The container answers, and the host is not counted: only the network facet is missing.
        #expect(missing(summary.networkReach) == ["ctr-1"])
        #expect(summary.outsideWorktreeWrite == .notObserved)
        #expect(summary.gitDirWrite == .notObserved)
        #expect(summary.credentialRead == .notObserved)
        #expect(summary.coverage == Self.declared)
    }

    /// Run 1 on the container, run 2 (a later turn) host-run while the container idles, still
    /// declared and live: the marker of run 1 does not vouch for run 2.
    @Test func aMarkerOfAnEarlierRunDoesNotVouchForALaterRun() {
        var s = Scenario()
        run(&s, turn: 0)
        s.step(0)
        s.endTurn()
        s.turn(1, remark: false)
        s.step(0)
        s.endTurn()
        #expect(missing(s.summary(turn: 0, step: 0).networkReach) == ["ctr-1"])
        let later = s.summary(turn: 1, step: 0)
        #expect(missing(later.outsideWorktreeWrite) == ["host"])
        #expect(missing(later.credentialRead) == ["host"])
    }

    /// A run continued after a takeover starts the same turn index again, and the host it continues
    /// on runs the agent outside the container. The step that was running before the continuation
    /// keeps the vouching of its own process; the step after it does not.
    @Test func aContinuedTurnDoesNotInheritTheMarkerOfItsEarlierProcess() {
        var s = Scenario()
        run(&s, turn: 0)
        s.step(0)
        s.step(1)  // interrupted: the process died here, nothing completed it
        s.openStep = nil
        s.turn(0, remark: false)  // the continuation's `turnStarted`, same index
        s.step(2)
        s.endTurn()
        #expect(missing(s.summary(turn: 0, step: 1).outsideWorktreeWrite).isEmpty)
        #expect(missing(s.summary(turn: 0, step: 2).outsideWorktreeWrite) == ["host"])
    }

    /// The continuation that starts its own agent in the container declares the marker again, after
    /// its `turnStarted`: it counts.
    @Test func aContinuedTurnWhoseAgentStartsInTheContainerIsVouchedAgain() {
        var s = Scenario()
        run(&s, turn: 0)
        s.step(0)
        s.openStep = nil
        s.turn(0, remark: false)
        s.declare(Self.main, Self.declared, agentMarked: true)
        s.step(1)
        s.endTurn()
        #expect(missing(s.summary(turn: 0, step: 1).outsideWorktreeWrite).isEmpty)
    }

    /// A marked declaration that comes BEFORE its run's `turnStarted` (the app never emits that
    /// order: `turnStarted` is sent before the backend starts) is of no run: it does not count.
    @Test func aMarkDeclaredBeforeItsRunsTurnStartIsNotCounted() {
        var s = Scenario()
        s.turn(0)
        s.declare(Self.main, Self.declared, agentMarked: true)
        s.step(0)
        s.endTurn()
        s.declare(Self.main, Self.declared, agentMarked: true)  // after the run, before the next one
        s.turn(1, remark: false)
        s.step(0)
        s.endTurn()
        #expect(missing(s.summary(turn: 1, step: 0).outsideWorktreeWrite) == ["host"])
    }

    /// A declaration before any turn exists belongs to no turn.
    @Test func aMarkDeclaredBeforeAnyTurnIsNotCounted() {
        var s = Scenario()
        s.declare(Self.main, Self.declared, agentMarked: true)
        s.turn(0, remark: false)
        s.step(0)
        s.endTurn()
        #expect(missing(s.summary(turn: 0, step: 0).outsideWorktreeWrite) == ["host"])
    }

    /// The agent restarted in the middle of a turn (a new process, a new marked declaration after
    /// the same `turnStarted`): both halves of the turn are vouched.
    @Test func anAgentRestartedMidTurnIsVouchedBeforeAndAfter() {
        var s = Scenario()
        run(&s, turn: 0)
        s.step(0)
        s.declare(Self.main, Self.declared, agentMarked: true)  // the restart's marker
        s.step(1)
        s.endTurn()
        #expect(missing(s.summary(turn: 0, step: 0).outsideWorktreeWrite).isEmpty)
        #expect(missing(s.summary(turn: 0, step: 1).outsideWorktreeWrite).isEmpty)
    }

    /// A gate re-declaration in the middle of the run (a coverage change, carrying the live pid
    /// forward) is a marked declaration of the same run: it counts, and the container's NEWEST
    /// coverage is the one read.
    @Test func aGateChangeInTheMiddleOfTheRunCarriesTheMarkAndTheNewCoverage() {
        var s = Scenario()
        run(&s, turn: 0)
        s.step(0)
        s.declare(Self.main, .shellOnly, agentMarked: true)  // the gate degrades, mark carried
        s.step(1)
        s.endTurn()
        // The container's newest declared coverage before a window's end is the one read, so both
        // steps read the degraded one; neither counts the host, because the re-declaration carried
        // the mark.
        for step in 0...1 {
            #expect(missing(s.summary(turn: 0, step: step).outsideWorktreeWrite) == ["ctr-1"])
        }
    }

    /// A container the run's agent was in, stopped afterwards, vouches for nothing (the existing
    /// liveness rule still applies on top of the run rule).
    @Test func aStoppedContainerDoesNotVouch() {
        var s = Scenario()
        run(&s, turn: 0)
        s.step(0)
        s.declare(Self.main, HydrangeaTraceCoverage.none, agentMarked: false)
        s.step(1)
        s.endTurn()
        #expect(missing(s.summary(turn: 0, step: 1).outsideWorktreeWrite).contains("host"))
    }
}

// MARK: - Runs of one turn (review finding F1)

/// A marked declaration vouches for a step only if it belongs to the SAME RUN as the step: it is of
/// the step's turn, after the newest `turnStarted` of that turn before the step's window opens, and
/// before the window opens (a declaration at or after the next run's `turnStarted` never counts for
/// a step that began before it). Each order the producers can emit is one test, in their order: the
/// app emits `turnStarted`, then the gate's declaration, then (once the CLI has started) the marked
/// declaration, then the steps; a run continued after a takeover starts with the same
/// `turnStarted(index)` again.
extension HydrangeaTraceAgentMarkTurnTests {
    /// A run that continues turn 0 in the gate-active container: its `turnStarted`, the gate's
    /// declaration, then the exec feed's marked declaration.
    private func continuedRunInTheContainer(_ s: inout Scenario) {
        s.turn(0, remark: false)
        s.declare(Self.main, Self.declared, agentMarked: false)
        s.declare(Self.main, Self.declared, agentMarked: true)
    }

    /// THE REVIEWER'S SEQUENCE. Run 1 of turn 0 ran on the host and its step 0 completed; the run was
    /// taken over and continued in the container. Step 0's window runs to step 1's start, so it spans
    /// the continuation's `turnStarted` and its marked declaration: that declaration belongs to the
    /// next run and must not vouch for the host-run step.
    @Test func aMarkOfAContinuedRunDoesNotVouchForAnEarlierHostStepWhoseWindowSpansIt() {
        var s = Scenario()
        s.turn(0, remark: false)  // run 1, on the host: no container, no marker
        s.step(0)
        s.closeOpenStep()  // stepCompleted(0); then the takeover
        continuedRunInTheContainer(&s)
        s.step(1)
        s.endTurn()
        let host = s.summary(turn: 0, step: 0)
        #expect(missing(host.outsideWorktreeWrite) == ["host"])
        #expect(missing(host.gitDirWrite) == ["host"])
        #expect(missing(host.credentialRead) == ["host"])
        #expect(missing(host.networkReach).contains("host"))
        // The step that ran in the container is vouched by its own run's marker.
        let container = s.summary(turn: 0, step: 1)
        #expect(missing(container.outsideWorktreeWrite).isEmpty)
        #expect(missing(container.credentialRead).isEmpty)
    }

    /// The same, with the host step interrupted by the takeover (nothing completed it).
    @Test func anInterruptedHostStepIsNotVouchedByTheContinuedRunsMark() {
        var s = Scenario()
        s.turn(0, remark: false)
        s.step(0)
        s.openStep = nil  // the process died here
        continuedRunInTheContainer(&s)
        s.step(1)
        s.endTurn()
        let host = s.summary(turn: 0, step: 0)
        #expect(missing(host.outsideWorktreeWrite) == ["host"])
        #expect(missing(host.gitDirWrite) == ["host"])
        #expect(missing(host.credentialRead) == ["host"])
        #expect(missing(s.summary(turn: 0, step: 1).outsideWorktreeWrite).isEmpty)
    }

    /// Run 1 on the host, run 2 in the container, run 3 on the host again, each continuing turn 0:
    /// every step reads the place ITS run was in.
    @Test func eachStepOfThreeRunsOfOneTurnReadsItsOwnRun() {
        var s = Scenario()
        s.turn(0, remark: false)  // run 1: host
        s.step(0)
        s.closeOpenStep()
        continuedRunInTheContainer(&s)  // run 2: container
        s.step(1)
        s.closeOpenStep()
        s.turn(0, remark: false)  // run 3: back on the host, the container idles, declared and live
        s.step(2)
        s.endTurn()
        #expect(missing(s.summary(turn: 0, step: 0).outsideWorktreeWrite) == ["host"])
        #expect(missing(s.summary(turn: 0, step: 1).outsideWorktreeWrite).isEmpty)
        #expect(missing(s.summary(turn: 0, step: 2).outsideWorktreeWrite) == ["host"])
        #expect(missing(s.summary(turn: 0, step: 2).credentialRead) == ["host"])
    }

    /// Two continued runs that both start their agent in the container: the second run's step is
    /// vouched by the second run's mark, and the interrupted last step of the first run keeps the
    /// first run's vouching although its window spans the second run's start and mark.
    @Test func twoContinuedRunsInTheContainerAreEachVouchedByTheirOwnMark() {
        var s = Scenario()
        run(&s, turn: 0)  // run 1: container
        s.step(0)
        s.step(1)
        s.openStep = nil  // interrupted
        continuedRunInTheContainer(&s)  // run 2: container again, new process, new mark
        s.step(2)
        s.endTurn()
        for step in 0...2 {
            #expect(missing(s.summary(turn: 0, step: step).outsideWorktreeWrite).isEmpty, "step \(step)")
            #expect(missing(s.summary(turn: 0, step: step).credentialRead).isEmpty, "step \(step)")
        }
    }

    /// A step of the first container run whose window spans a SECOND run that moved to the host: the
    /// step keeps the vouching of its own process, the second run's step does not get it.
    @Test func aContainerStepSpanningAHostContinuationKeepsItsOwnVouching() {
        var s = Scenario()
        run(&s, turn: 0)
        s.step(0)
        s.openStep = nil
        s.turn(0, remark: false)  // continued on the host
        s.step(1)
        s.endTurn()
        #expect(missing(s.summary(turn: 0, step: 0).outsideWorktreeWrite).isEmpty)
        #expect(missing(s.summary(turn: 0, step: 1).outsideWorktreeWrite) == ["host"])
    }

    /// A marked declaration that is made while a step is already in progress, in the SAME run (no
    /// `turnStarted` between the step's start and the mark: the CLI's start reached the trace after
    /// the step began, or it restarted) is of the step's own run, and vouches for it. This is the
    /// reading the OPT-0.2 test `aMarkThatArrivesLaterCoversOnlyTheLaterSteps` pins; what the
    /// review's F1 closed is the mark of the NEXT run (a `turnStarted` in between), tested above.
    @Test func aMarkDeclaredWhileTheStepIsInProgressInTheSameRunVouchesForIt() {
        var s = Scenario()
        s.turn(0, remark: false)
        s.declare(Self.main, Self.declared, agentMarked: false)  // the gate's declaration
        s.step(0)
        s.declare(Self.main, Self.declared, agentMarked: true)  // the CLI's marker, late
        s.step(1)
        s.endTurn()
        #expect(missing(s.summary(turn: 0, step: 0).outsideWorktreeWrite).isEmpty)
        #expect(missing(s.summary(turn: 0, step: 1).outsideWorktreeWrite).isEmpty)
    }

    /// The same late mark, but a continued run starts (its `turnStarted`) before the step ends and
    /// the mark of THAT run comes after it: the step's own run never marked, the next run's mark
    /// does not reach back.
    @Test func aMarkAfterTheNextRunsStartDoesNotReachBackIntoAStepInProgress() {
        var s = Scenario()
        s.turn(0, remark: false)
        s.declare(Self.main, Self.declared, agentMarked: false)
        s.step(0)
        s.turn(0, remark: false)  // takeover: the next run begins while step 0 is still open
        s.declare(Self.main, Self.declared, agentMarked: true)
        s.step(1)
        s.endTurn()
        #expect(missing(s.summary(turn: 0, step: 0).outsideWorktreeWrite) == ["host"])
        #expect(missing(s.summary(turn: 0, step: 1).outsideWorktreeWrite).isEmpty)
    }

    /// The agent restarts in the middle of a step that an earlier marker of the same run already
    /// vouched: the restart's marker is a second declaration of the same run, the step stays
    /// vouched by the first.
    @Test func aRestartInsideAStepKeepsTheVouchingOfTheMarkBeforeIt() {
        var s = Scenario()
        run(&s, turn: 0)
        s.step(0) { $0.declare(Self.main, Self.declared, agentMarked: true) }
        s.step(1)
        s.endTurn()
        #expect(missing(s.summary(turn: 0, step: 0).outsideWorktreeWrite).isEmpty)
        #expect(missing(s.summary(turn: 0, step: 1).outsideWorktreeWrite).isEmpty)
    }

    /// The gate re-declares the container in the middle of a step (a coverage change, carrying the
    /// live mark): the earlier mark of the run still vouches, and the newest coverage is read.
    @Test func aGateChangeInsideAStepCarriesTheMarkOfTheRun() {
        var s = Scenario()
        run(&s, turn: 0)
        s.step(0) { $0.declare(Self.main, .shellOnly, agentMarked: true) }
        s.endTurn()
        let summary = s.summary(turn: 0, step: 0)
        #expect(missing(summary.outsideWorktreeWrite) == ["ctr-1"])
        #expect(!missing(summary.outsideWorktreeWrite).contains("host"))
    }

    /// A marked declaration of ANOTHER turn never counts, in either direction: turn 1's mark does
    /// not vouch for turn 0's interrupted host step, and turn 0's does not vouch for turn 1.
    @Test func aMarkOfAnotherTurnDoesNotVouch() {
        var s = Scenario()
        s.turn(0, remark: false)
        s.step(0)
        s.openStep = nil  // run 1 of turn 0, on the host, never finished
        s.turn(1, remark: false)
        s.declare(Self.main, Self.declared, agentMarked: false)
        s.declare(Self.main, Self.declared, agentMarked: true)
        s.step(0)
        s.endTurn()
        #expect(missing(s.summary(turn: 0, step: 0).outsideWorktreeWrite) == ["host"])
        #expect(missing(s.summary(turn: 1, step: 0).outsideWorktreeWrite).isEmpty)
    }
}
