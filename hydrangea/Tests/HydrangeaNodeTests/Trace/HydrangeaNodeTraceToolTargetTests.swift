import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTrace
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

/// OPT-0.2b over a real node trace: the environment a tool call ran in, reported on the agent
/// observation, is filed on the agent event of the call AND on the event that starts the step of
/// the same call id, and the step summary counts it (rule (ii)). The VM's declaration is the one
/// the real mapper makes, so a target equal to its reference finds the coverage the VM declared.
///
/// The adapters announce a call (`toolCallStarted`) before the event that starts its step
/// (`stepStarted`), so the announcement lands in the step still open; every run here is emitted in
/// that production order unless the test says `.reversed`.
@Suite("Hydrangea node trace tool target", .serialized)
struct HydrangeaNodeTraceToolTargetTests {
    static let session = HydrangeaNodeTraceTests.session
    static let container = HydrangeaTraceEnvironmentRef(.container, id: "nucleic-ctr")
    static let host = HydrangeaTraceEnvironmentRef(.host, id: "host")
    static let unresolved = HydrangeaTraceEnvironmentRef(
        kind: .unknown("unresolved"), id: "unresolved")
    /// The explicit "own" value, as the app spells it through the public initialiser. A producer
    /// that passes nothing gets `unresolved`, never this.
    static let own = HydrangeaTraceEnvironmentRef(kind: .unknown("own"), id: "own")
    /// What the node stamps on a step start it could not tie (R3-2), as the summary reads it.
    static let untied = HydrangeaTraceEnvironmentRef(kind: .unknown("untied"), id: "untied")
    static let extensionID = "com.example.guest.es"

    static func vmMapper() -> VMGuestEndpointSecurityMapper {
        VMGuestEndpointSecurityMapper(
            vm: "dev-mac",
            capability: VMGuestEndpointSecurityCapability(expectedExtensionID: extensionID))
    }

    enum Order {
        /// Claude and Codex: the call is announced, then the step starts.
        case production
        /// The step starts, then the call is announced inside it.
        case reversed
    }

    struct Result {
        var events: [HydrangeaTraceEvent]
        /// Step 1, the step under test.
        var summary: HydrangeaTraceStepSummary
        /// Step 0, in which the call of step 1 is announced (production order).
        var previous: HydrangeaTraceStepSummary
    }

    static func completed(_ index: Int, _ name: String) -> HydrangeaTraceAgentSignal {
        .stepCompleted(StepCompleted(
            stepIndex: index, toolCallID: "c\(index)", toolName: name,
            durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: nil)))
    }

    static func started(_ index: Int, _ name: String) -> HydrangeaTraceAgentSignal {
        .stepStarted(StepStarted(stepIndex: index, toolCallID: "c\(index)", toolName: name))
    }

    /// The declarations of one run: the container (declared with the agent's pid, the mark of the
    /// container that runs the session's agent), and when `withVM` the VM as the real mapper
    /// declares it.
    static func declarations(
        withVM: Bool, at t0: UInt64, agentMark: Bool = true
    ) -> [HydrangeaTraceObservation] {
        var batch: [HydrangeaTraceObservation] = [
            .environment(
                sessionID: session,
                environment: HydrangeaTraceEnvironment(
                    environment: container, coverage: .containerWithShell, gate: "active",
                    agentPid: agentMark ? 4242 : nil),
                atMs: t0 + 1),
        ]
        if withVM {
            var mapper = vmMapper()
            batch += mapper.addMember(session, roots: [], atMs: t0 + 2)
            batch += mapper.apply(status: nil, atMs: t0 + 2)
        }
        return batch
    }

    /// One turn: the declarations, step 0 (a `Read` in the agent's own environment), then step 1,
    /// one tool call reported with `target`, with no captured event of any environment in it.
    static func run(
        target: HydrangeaTraceEnvironmentRef?, toolName: String, withVM: Bool = true,
        order: Order = .production
    ) async throws -> Result {
        let rig = try HydrangeaNodeTraceRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.own(session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        var batch: [HydrangeaTraceObservation] =
            [.agent(sessionID: session, signal: .runStarted, atMs: t0)]
            + declarations(withVM: withVM, at: t0)
        func agent(
            _ signal: HydrangeaTraceAgentSignal, _ offset: UInt64,
            environment: HydrangeaTraceEnvironmentRef? = nil
        ) -> HydrangeaTraceObservation {
            .agent(sessionID: session, signal: signal, atMs: t0 + offset, environment: environment)
        }
        batch += [
            agent(.toolCallStarted(toolCallID: "c0", toolName: "Read"), 10, environment: own),
            agent(started(0, "Read"), 11),
        ]
        switch order {
        case .production:
            batch += [
                agent(
                    .toolCallStarted(toolCallID: "c1", toolName: toolName), 20, environment: target),
                agent(completed(0, "Read"), 21),
                agent(started(1, toolName), 22),
            ]
        case .reversed:
            batch += [
                agent(completed(0, "Read"), 20),
                agent(started(1, toolName), 21),
                agent(
                    .toolCallStarted(toolCallID: "c1", toolName: toolName), 22, environment: target),
            ]
        }
        batch += [agent(completed(1, toolName), 30), agent(.turnCompleted, 31)]
        await trace.process(batch)
        rig.advance(20_000)
        let events = try await HydrangeaNodeTraceTests.stored(trace)
        return Result(
            events: events,
            summary: try await trace.stepSummary(sessionID: session, turn: 0, step: 1),
            previous: try await trace.stepSummary(sessionID: session, turn: 0, step: 0))
    }

    static func agentEvents(
        _ events: [HydrangeaTraceEvent], phase: HydrangeaTraceAgentStep.Phase, callID: String
    ) -> [HydrangeaTraceEvent] {
        events.filter {
            if case .agentStep(let step) = $0.body {
                return step.phase == .known(phase) && step.toolCallID == callID
            }
            return false
        }
    }

    static func toolCall(
        _ events: [HydrangeaTraceEvent], _ callID: String = "c1"
    ) throws -> HydrangeaTraceEvent {
        try #require(agentEvents(events, phase: .toolCall, callID: callID).first)
    }

    static func stepStart(
        _ events: [HydrangeaTraceEvent], _ callID: String = "c1"
    ) throws -> HydrangeaTraceEvent {
        try #require(agentEvents(events, phase: .stepStarted, callID: callID).first)
    }

    static var vmReference: HydrangeaTraceEnvironmentRef { vmMapper().environmentRef }

    // MARK: What the node files

    /// The target is filed on the call event and on the step start of the same call id (so the
    /// step that made the call finds it, whichever event is placed where). Nothing else carries
    /// one: not the other steps' events, not the completion markers.
    @Test func theTargetIsFiledOnTheCallAndOnTheStepStartOfTheSameCall() async throws {
        let result = try await Self.run(target: Self.vmReference, toolName: "mac_vm_computer")
        let call = try Self.toolCall(result.events)
        #expect(call.attribution.environment == Self.vmReference)
        // The coverage the VM declared, as the shell events of an environment are filed.
        #expect(call.attribution.coverage == .shellOnly)
        // The premise of the fix: the announcement is placed in the previous step.
        #expect(call.attribution.step.index == 0)
        let start = try Self.stepStart(result.events)
        #expect(start.attribution.environment == Self.vmReference)
        #expect(start.attribution.step.index == 1)
        let stated = result.events.filter {
            guard $0.attribution.source == .known(.agent) else { return false }
            return $0.attribution.environment
                != HydrangeaTraceEnvironmentRef(.host, id: $0.attribution.host)
        }
        // Step 0's call and start state "own"; step 1's call and start state the VM.
        #expect(stated.count == 4)
        #expect(stated.filter { $0.attribution.environment == Self.vmReference }.count == 2)
        #expect(stated.filter { $0.attribution.environment.isOwnToolTarget }.count == 2)
    }

    /// A tool call whose producer reported nothing (`nil`, the default of the public case) is
    /// stated as UNRESOLVED, on the call and on its step start: a producer that omits the
    /// argument never marks a call harmless, and a trace written by this build never leaves a tool
    /// call without a place. The step reads `unknown`.
    @Test func aToolCallWithNoTargetIsStatedAsUnresolved() async throws {
        let result = try await Self.run(target: nil, toolName: "Bash")
        let call = try Self.toolCall(result.events)
        #expect(call.attribution.environment.isUnresolvedToolTarget)
        #expect(!call.attribution.environment.isOwnToolTarget)
        #expect(call.attribution.coverage == .unknown)
        #expect(try Self.stepStart(result.events).attribution.environment.isUnresolvedToolTarget)
        #expect(result.summary.networkReach == .unknown([.facetMissing(environment: "unresolved")]))
    }

    /// The three-label construction of the public case (no `environment:` at all) is the same as
    /// passing nil.
    @Test func anObservationBuiltWithoutTheArgumentStatesUnresolved() async throws {
        let rig = try HydrangeaNodeTraceRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        await trace.process([
            .agent(sessionID: Self.session, signal: .runStarted, atMs: t0),
            .agent(
                sessionID: Self.session,
                signal: .toolCallStarted(toolCallID: "c1", toolName: "Bash"), atMs: t0 + 5),
        ])
        let events = try await HydrangeaNodeTraceTests.stored(trace)
        #expect(try Self.toolCall(events).attribution.environment.isUnresolvedToolTarget)
    }

    /// A call stated as "own" (the explicit value the app sends for its allow-listed tools) is
    /// filed as "own", on the call and on its step start.
    @Test func aToolCallStatedAsOwnIsFiledAsOwn() async throws {
        let result = try await Self.run(target: Self.own, toolName: "Bash")
        let call = try Self.toolCall(result.events)
        #expect(call.attribution.environment.isOwnToolTarget)
        #expect(!call.attribution.environment.isUnresolvedToolTarget)
        #expect(try Self.stepStart(result.events).attribution.environment.isOwnToolTarget)
    }

    /// A step start whose call id nothing announced is stamped "untied" (R3-2: not the older
    /// placeholder, which an older build left): the summary ties it through the trace when it
    /// can, and reads it as unresolved otherwise (see
    /// `aStartWhoseCallLeftTheTableIsTiedThroughTheTrace` and the Codex test).
    @Test func aStepStartWithNoAnnouncedCallIsStampedUntied() async throws {
        let rig = try HydrangeaNodeTraceRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        await trace.process([
            .agent(sessionID: Self.session, signal: .runStarted, atMs: t0),
            .agent(sessionID: Self.session, signal: Self.started(0, "fileChange"), atMs: t0 + 10),
        ])
        let events = try await HydrangeaNodeTraceTests.stored(trace)
        let start = try Self.stepStart(events, "c0")
        #expect(start.attribution.environment == Self.untied)
        #expect(start.attribution.environment.isUntiedToolTarget)
    }

    /// The pending targets belong to a turn: a call announced in one turn does not stamp a step
    /// start with the same id in the next.
    @Test func aTargetIsNotCarriedIntoTheNextTurn() async throws {
        let rig = try HydrangeaNodeTraceRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        await trace.process([
            .agent(sessionID: Self.session, signal: .turnStarted(turnIndex: 0), atMs: t0),
            .agent(
                sessionID: Self.session, signal: .toolCallStarted(toolCallID: "c1", toolName: "x"),
                atMs: t0 + 5, environment: Self.unresolved),
            .agent(sessionID: Self.session, signal: .turnCompleted, atMs: t0 + 6),
            .agent(sessionID: Self.session, signal: .turnStarted(turnIndex: 1), atMs: t0 + 10),
            .agent(sessionID: Self.session, signal: Self.started(1, "x"), atMs: t0 + 11),
        ])
        let events = try await HydrangeaNodeTraceTests.stored(trace)
        let start = try Self.stepStart(events)
        #expect(start.attribution.environment == Self.untied)
    }

    /// A target given with a signal that is not a tool call start is not read.
    @Test func aTargetOnAnotherSignalIsIgnored() async throws {
        let rig = try HydrangeaNodeTraceRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        await trace.process([
            .agent(sessionID: Self.session, signal: .runStarted, atMs: t0, environment: Self.host),
        ])
        let events = try await HydrangeaNodeTraceTests.stored(trace)
        let started = try #require(events.first)
        #expect(started.attribution.environment != Self.host)
    }

    // MARK: What the summary says for each kind of tool call (the app's mapping, by reference)

    /// Built-in tools and app tools that only ask are stated as "own": the container that runs the
    /// agent (declared with its mark) answers, and a VM attached earlier and not used does not
    /// taint the step (the point of OPT-0.2).
    @Test func aToolCallInTheAgentsOwnEnvironmentIsAnsweredByTheContainer() async throws {
        let result = try await Self.run(target: Self.own, toolName: "Bash")
        #expect(result.summary.networkReach == .notObserved)
        #expect(result.summary.coverage == .containerWithShell)
    }

    /// Without any VM declared, the same step reads `notObserved`: the container alone answers.
    @Test func aToolCallInTheAgentsOwnEnvironmentWithOnlyTheContainerIsNotObserved() async throws {
        let result = try await Self.run(target: Self.own, toolName: "Bash", withVM: false)
        #expect(result.summary.networkReach == .notObserved)
        #expect(result.summary.coverage == .containerWithShell)
    }

    /// A macOS VM tool call (a computer-use click, no captured event) in the order the adapters
    /// emit: the VM's declared coverage is shell-only, so the step is unknown, and the step the
    /// call was announced in is not touched by it. Before the fix the target counted in step 0 and
    /// step 1 read `notObserved`.
    @Test func aVMToolCallIsCountedInItsOwnStepAtTheCoverageTheVMDeclared() async throws {
        let result = try await Self.run(target: Self.vmReference, toolName: "mac_vm_computer")
        #expect(result.summary.networkReach == .unknown([.facetMissing(environment: Self.vmReference.id)]))
        #expect(result.summary.coverage == .shellOnly)
        #expect(result.previous.networkReach == .unknown([.basisNotA4]))
    }

    /// The same answers when the step starts first: the call id ties the call to its step.
    @Test func theSameAnswersWhenTheStepStartsBeforeTheCall() async throws {
        let result = try await Self.run(
            target: Self.vmReference, toolName: "mac_vm_computer", order: .reversed)
        #expect(result.summary.networkReach == .unknown([.facetMissing(environment: Self.vmReference.id)]))
        #expect(result.previous.networkReach == .unknown([.basisNotA4]))
        let own = try await Self.run(target: Self.own, toolName: "Bash", order: .reversed)
        #expect(own.summary.networkReach == .notObserved)
    }

    /// A producer that states "own" for a VM tool is believed (the app's classification test
    /// pins that it never does): this is the row that fails when the node ignores the reported
    /// target.
    @Test func theSameVMStepStatedAsOwnReadsNotObserved() async throws {
        let result = try await Self.run(target: Self.own, toolName: "mac_vm_computer")
        #expect(result.summary.networkReach == .notObserved)
    }

    /// The same step from a producer that passes nothing is unresolved, never harmless.
    @Test func theSameVMStepWithNoTargetReadsUnknown() async throws {
        let result = try await Self.run(target: nil, toolName: "mac_vm_computer")
        #expect(result.summary.networkReach == .unknown([.facetMissing(environment: "unresolved")]))
    }

    /// The session's container declared WITHOUT the agent's mark (what production writes until
    /// `feedHydrangeaTrace(agentExec:)` is wired): an "own" step reads `unknown` for the host.
    @Test func anOwnStepInAContainerDeclaredWithoutTheMarkReadsUnknown() async throws {
        let rig = try HydrangeaNodeTraceRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        await trace.process(
            [.agent(sessionID: Self.session, signal: .runStarted, atMs: t0)]
                + Self.declarations(withVM: false, at: t0, agentMark: false) + [
                .agent(
                    sessionID: Self.session,
                    signal: .toolCallStarted(toolCallID: "c0", toolName: "Bash"), atMs: t0 + 10,
                    environment: Self.own),
                .agent(sessionID: Self.session, signal: Self.started(0, "Bash"), atMs: t0 + 11),
                .agent(sessionID: Self.session, signal: Self.completed(0, "Bash"), atMs: t0 + 20),
                .agent(sessionID: Self.session, signal: .turnCompleted, atMs: t0 + 21),
            ])
        rig.advance(20_000)
        let summary = try await trace.stepSummary(sessionID: Self.session, turn: 0, step: 0)
        #expect(summary.networkReach == .unknown([.facetMissing(environment: "host"), .basisNotA4]))
    }

    /// A host tool call: the host never declares, so it counts at the unknown coverage of the event.
    @Test func aHostToolCallIsUnknown() async throws {
        let result = try await Self.run(target: Self.host, toolName: "host_exec", withVM: false)
        #expect(result.summary.networkReach == .unknown([.facetMissing(environment: "host")]))
    }

    /// A Linux VM nothing declared (the app's reference does not equal the id the engine declares
    /// Linux guests under): the target counts an undeclared environment, so the step is unknown.
    @Test func aLinuxVMToolCallWhoseReferenceDeclaredNothingIsUnknown() async throws {
        let linux = HydrangeaTraceEnvironmentRef(.linuxVM, id: "linux-vm:nucleic-lin-1")
        let result = try await Self.run(target: linux, toolName: "linux_vm_exec", withVM: false)
        #expect(result.summary.networkReach == .unknown([.facetMissing(environment: linux.id)]))
    }

    /// An unresolved call is `unknown` whatever is declared: with only the container (fully
    /// covered) and with a VM too. Before, the step read `notObserved` when only the container was
    /// declared.
    @Test func anUnresolvedToolCallIsUnknownWhateverIsDeclared() async throws {
        let withVM = try await Self.run(target: Self.unresolved, toolName: "linux_container")
        #expect(withVM.summary.networkReach == .unknown([.facetMissing(environment: "unresolved")]))
        let call = try Self.toolCall(withVM.events)
        #expect(call.attribution.environment.isUnresolvedToolTarget)

        let containerOnly = try await Self.run(
            target: Self.unresolved, toolName: "linux_container", withVM: false)
        #expect(containerOnly.summary.networkReach
            == .unknown([.facetMissing(environment: "unresolved")]))
        #expect(containerOnly.previous.networkReach == .unknown([.basisNotA4]))
    }

    // MARK: The adapters' own event sequences, through a real node

    /// Claude: two calls announced in one message, then one hook per call (stepCompleted(N-1),
    /// then stepStarted(N)).
    @Test func theClaudeSequenceThroughTheNode() async throws {
        let rig = try HydrangeaNodeTraceRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        func agent(
            _ signal: HydrangeaTraceAgentSignal, _ offset: UInt64,
            environment: HydrangeaTraceEnvironmentRef? = nil
        ) -> HydrangeaTraceObservation {
            .agent(sessionID: Self.session, signal: signal, atMs: t0 + offset, environment: environment)
        }
        let vmTool = "mcp__nucleic__mac_vm_computer"
        await trace.process(
            [agent(.runStarted, 0)] + Self.declarations(withVM: true, at: t0) + [
                agent(.toolCallStarted(toolCallID: "c0", toolName: "Read"), 10, environment: Self.own),
                agent(Self.started(0, "Read"), 11),
                agent(.toolResult(toolCallID: "c0", isError: false), 12),
                agent(.toolCallStarted(toolCallID: "c1", toolName: vmTool), 20, environment: Self.vmReference),
                agent(.toolCallStarted(toolCallID: "c2", toolName: "Read"), 21, environment: Self.own),
                agent(Self.completed(0, "Read"), 22),
                agent(Self.started(1, vmTool), 23),
                agent(.toolResult(toolCallID: "c1", isError: false), 24),
                agent(Self.completed(1, vmTool), 30),
                agent(Self.started(2, "Read"), 31),
                agent(.toolResult(toolCallID: "c2", isError: false), 32),
                agent(Self.completed(2, "Read"), 40),
                agent(.turnCompleted, 41),
            ])
        rig.advance(20_000)
        let click = try await trace.stepSummary(sessionID: Self.session, turn: 0, step: 1)
        #expect(click.networkReach == .unknown([.facetMissing(environment: Self.vmReference.id)]))
        let after = try await trace.stepSummary(sessionID: Self.session, turn: 0, step: 2)
        #expect(after.networkReach == .notObserved)
        let first = try await trace.stepSummary(sessionID: Self.session, turn: 0, step: 0)
        #expect(first.networkReach == .unknown([.basisNotA4]))
    }

    /// Codex: per item the decoder's announcement comes first, then the tracker's start; the
    /// rollout record closes the step, so the next announcement is a late event of the closed one.
    /// A `fileChange` item has no announcement.
    @Test func theCodexSequenceThroughTheNode() async throws {
        let rig = try HydrangeaNodeTraceRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        func agent(
            _ signal: HydrangeaTraceAgentSignal, _ offset: UInt64,
            environment: HydrangeaTraceEnvironmentRef? = nil
        ) -> HydrangeaTraceObservation {
            .agent(sessionID: Self.session, signal: signal, atMs: t0 + offset, environment: environment)
        }
        await trace.process(
            [agent(.runStarted, 0)] + Self.declarations(withVM: true, at: t0) + [
                agent(.toolCallStarted(toolCallID: "c0", toolName: "Bash"), 10, environment: Self.own),
                agent(Self.started(0, "commandExecution"), 11),
                agent(.toolResult(toolCallID: "c0", isError: false), 12),
                agent(Self.completed(0, "commandExecution"), 13),
                agent(
                    .toolCallStarted(toolCallID: "c1", toolName: "mcp__nucleic__mac_vm_computer"), 20,
                    environment: Self.vmReference),
                agent(Self.started(1, "mac_vm_computer"), 21),
                agent(.toolResult(toolCallID: "c1", isError: false), 22),
                agent(Self.completed(1, "mac_vm_computer"), 23),
                agent(Self.started(2, "fileChange"), 30),
                agent(Self.completed(2, "fileChange"), 31),
                agent(.turnCompleted, 32),
            ])
        rig.advance(20_000)
        let click = try await trace.stepSummary(sessionID: Self.session, turn: 0, step: 1)
        #expect(click.networkReach == .unknown([.facetMissing(environment: Self.vmReference.id)]))
        // The edit step can be tied to nothing (no announcement): unresolved, in a trace that
        // states places.
        let edit = try await trace.stepSummary(sessionID: Self.session, turn: 0, step: 2)
        #expect(edit.networkReach == .unknown([.facetMissing(environment: "unresolved")]))
    }

    /// P2-A: a Codex patch in a session that runs on the host and has a scratch container
    /// declared (no agent mark). The older rule counted only the scratch box and read the patch
    /// as `notObserved`.
    @Test func aCodexPatchInAHostRunSessionWithAScratchContainerReadsUnknown() async throws {
        let rig = try HydrangeaNodeTraceRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        func agent(
            _ signal: HydrangeaTraceAgentSignal, _ offset: UInt64,
            environment: HydrangeaTraceEnvironmentRef? = nil
        ) -> HydrangeaTraceObservation {
            .agent(sessionID: Self.session, signal: signal, atMs: t0 + offset, environment: environment)
        }
        await trace.process([
            agent(.runStarted, 0),
            .environment(
                sessionID: Self.session,
                environment: HydrangeaTraceEnvironment(
                    environment: HydrangeaTraceEnvironmentRef(.container, id: "scratch-1"),
                    coverage: .containerWithShell, gate: "active"),
                atMs: t0 + 1),
            agent(.toolCallStarted(toolCallID: "c0", toolName: "Bash"), 10, environment: Self.own),
            agent(Self.started(0, "commandExecution"), 11),
            agent(Self.completed(0, "commandExecution"), 13),
            agent(Self.started(1, "fileChange"), 30),
            agent(Self.completed(1, "fileChange"), 31),
            agent(.turnCompleted, 32),
        ])
        rig.advance(20_000)
        let patch = try await trace.stepSummary(sessionID: Self.session, turn: 0, step: 1)
        #expect(patch.outsideWorktreeWrite == .unknown([.facetMissing(environment: "unresolved")]))
    }

    /// R3-2: the first tool item of a NEW trace is a Codex `fileChange` (never announced), with a
    /// scratch container declared at full coverage before it and nothing stamped yet. The start is
    /// stamped untied by the node and read as unresolved; the older rule, which only the older
    /// build's unstamped starts are read by, would have counted the scratch container alone and
    /// read `notObserved` for a patch that wrote on the host.
    @Test func aCodexPatchAsTheFirstToolItemOfATraceReadsUnknown() async throws {
        let rig = try HydrangeaNodeTraceRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        func agent(
            _ signal: HydrangeaTraceAgentSignal, _ offset: UInt64
        ) -> HydrangeaTraceObservation {
            .agent(sessionID: Self.session, signal: signal, atMs: t0 + offset)
        }
        await trace.process([
            agent(.runStarted, 0),
            .environment(
                sessionID: Self.session,
                environment: HydrangeaTraceEnvironment(
                    environment: HydrangeaTraceEnvironmentRef(.container, id: "scratch-1"),
                    coverage: .containerWithShell, gate: "active"),
                atMs: t0 + 1),
            agent(Self.started(0, "fileChange"), 10),
            agent(Self.completed(0, "fileChange"), 11),
            agent(.turnCompleted, 12),
        ])
        rig.advance(20_000)
        let events = try await HydrangeaNodeTraceTests.stored(trace)
        #expect(try Self.stepStart(events, "c0").attribution.environment == Self.untied)
        let patch = try await trace.stepSummary(sessionID: Self.session, turn: 0, step: 0)
        #expect(patch.outsideWorktreeWrite == .unknown([.facetMissing(environment: "unresolved")]))
        #expect(patch.networkReach == .unknown([.facetMissing(environment: "unresolved")]))
    }

    /// R3-2, the shape of `HydrangeaNodeTraceEndpointSecurityTests` before its starts were
    /// announced: a new node, only the VM declared (Endpoint Security active), and a start that no
    /// call announced as the first agent event. The older rule would count the VM alone and read a
    /// write `notObserved`; the start is untied, so the step reads `unknown` for the unresolved
    /// environment.
    @Test func aNeverAnnouncedStartAfterADeclarationReadsUnknown() async throws {
        let rig = try HydrangeaNodeTraceRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        var mapper = Self.vmMapper()
        var batch: [HydrangeaTraceObservation] = [.agent(sessionID: Self.session, signal: .runStarted, atMs: t0)]
        batch += mapper.addMember(Self.session, roots: [], atMs: t0)
        batch += mapper.apply(status: nil, atMs: t0 + 1)
        batch += [
            .agent(sessionID: Self.session, signal: Self.started(0, "Bash"), atMs: t0 + 10),
            .agent(sessionID: Self.session, signal: Self.completed(0, "Bash"), atMs: t0 + 20),
            .agent(sessionID: Self.session, signal: .turnCompleted, atMs: t0 + 21),
        ]
        await trace.process(batch)
        rig.advance(20_000)
        let summary = try await trace.stepSummary(sessionID: Self.session, turn: 0, step: 0)
        guard case .unknown(let reasons) = summary.outsideWorktreeWrite else {
            Issue.record("expected unknown, got \(summary.outsideWorktreeWrite)")
            return
        }
        #expect(reasons.contains(.facetMissing(environment: "unresolved")))
    }

    /// R3-1 through a real node: a call id reused by a later turn. Turn 0 announces and starts c1
    /// at the VM; turn 1 starts a `fileChange` with the same id and no announcement. The start is
    /// not tied to the announcement turn 0's own start already followed: it reads unresolved.
    @Test func aReusedCallIDInALaterTurnIsNotTiedToTheEarlierAnnouncement() async throws {
        let rig = try HydrangeaNodeTraceRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        func agent(
            _ signal: HydrangeaTraceAgentSignal, _ offset: UInt64,
            environment: HydrangeaTraceEnvironmentRef? = nil
        ) -> HydrangeaTraceObservation {
            .agent(sessionID: Self.session, signal: signal, atMs: t0 + offset, environment: environment)
        }
        await trace.process(
            [agent(.runStarted, 0)] + Self.declarations(withVM: true, at: t0) + [
                agent(.toolCallStarted(toolCallID: "c0", toolName: "Read"), 10, environment: Self.own),
                agent(Self.started(0, "Read"), 11),
                agent(
                    .toolCallStarted(toolCallID: "c1", toolName: "mac_vm_computer"), 20,
                    environment: Self.vmReference),
                agent(Self.completed(0, "Read"), 21),
                agent(Self.started(1, "mac_vm_computer"), 22),
                agent(Self.completed(1, "mac_vm_computer"), 23),
                agent(.turnCompleted, 24),
                agent(.turnStarted(turnIndex: 1), 100),
                agent(
                    .stepStarted(StepStarted(stepIndex: 0, toolCallID: "c1", toolName: "fileChange")),
                    101),
                agent(
                    .stepCompleted(StepCompleted(
                        stepIndex: 0, toolCallID: "c1", toolName: "fileChange",
                        durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: nil))),
                    110),
                agent(.turnCompleted, 111),
            ])
        rig.advance(20_000)
        let events = try await HydrangeaNodeTraceTests.stored(trace)
        let starts = events.filter {
            guard case .agentStep(let step) = $0.body else { return false }
            return step.phase == .stepStarted && step.toolCallID == "c1"
        }
        // The premise: the table was cleared by the new turn, so the later start is untied.
        #expect(starts.map(\.attribution.environment) == [Self.vmReference, Self.untied])
        let reused = try await trace.stepSummary(sessionID: Self.session, turn: 1, step: 0)
        #expect(reused.networkReach == .unknown([.facetMissing(environment: "unresolved")]))
    }

    /// Review 6 F3: a call id reused INSIDE one turn. c1 is announced and started at the VM, and
    /// completes; later in the same turn a `fileChange` with the same id (never announced) starts.
    /// The first start consumed the table's entry, so the second is stamped untied (not with the
    /// earlier call's VM) and its step reads `unknown` for the unresolved environment.
    @Test func aCallIDReusedInOneTurnDoesNotTakeTheEarlierCallsTarget() async throws {
        let rig = try HydrangeaNodeTraceRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        func agent(
            _ signal: HydrangeaTraceAgentSignal, _ offset: UInt64,
            environment: HydrangeaTraceEnvironmentRef? = nil
        ) -> HydrangeaTraceObservation {
            .agent(sessionID: Self.session, signal: signal, atMs: t0 + offset, environment: environment)
        }
        await trace.process(
            [agent(.runStarted, 0)] + Self.declarations(withVM: true, at: t0) + [
                agent(.toolCallStarted(toolCallID: "c0", toolName: "Read"), 10, environment: Self.own),
                agent(Self.started(0, "Read"), 11),
                agent(
                    .toolCallStarted(toolCallID: "c1", toolName: "mac_vm_computer"), 20,
                    environment: Self.vmReference),
                agent(Self.completed(0, "Read"), 21),
                agent(Self.started(1, "mac_vm_computer"), 22),
                agent(Self.completed(1, "mac_vm_computer"), 23),
                agent(
                    .stepStarted(StepStarted(stepIndex: 2, toolCallID: "c1", toolName: "fileChange")),
                    30),
                agent(
                    .stepCompleted(StepCompleted(
                        stepIndex: 2, toolCallID: "c1", toolName: "fileChange",
                        durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: nil))),
                    40),
                agent(.turnCompleted, 41),
            ])
        rig.advance(20_000)
        let events = try await HydrangeaNodeTraceTests.stored(trace)
        let starts = events.filter {
            guard case .agentStep(let step) = $0.body else { return false }
            return step.phase == .stepStarted && step.toolCallID == "c1"
        }
        #expect(starts.map(\.attribution.environment) == [Self.vmReference, Self.untied],
            "the first start consumed its entry: the second is untied")
        let reused = try await trace.stepSummary(sessionID: Self.session, turn: 0, step: 2)
        #expect(reused.networkReach == .unknown([.facetMissing(environment: "unresolved")]))
        // Guard: the first call still counts the VM.
        let vm = try await trace.stepSummary(sessionID: Self.session, turn: 0, step: 1)
        #expect(vm.networkReach != .unknown([.facetMissing(environment: "unresolved")]))
    }

    // MARK: P2-A: a step start the node's table could not tie

    /// One session, a host call announced in turn 0, whose step starts in turn 1 (a paused turn
    /// continued: both `runFinished` and `turnStarted` clear the node's table of pending calls).
    /// The node stamps nothing on the start; the summary ties it through the trace to the
    /// announcement, and the step reads `unknown` for the host.
    @Test func aStartWhoseCallLeftTheTableIsTiedThroughTheTrace() async throws {
        let rig = try HydrangeaNodeTraceRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        func agent(
            _ signal: HydrangeaTraceAgentSignal, _ offset: UInt64,
            environment: HydrangeaTraceEnvironmentRef? = nil
        ) -> HydrangeaTraceObservation {
            .agent(sessionID: Self.session, signal: signal, atMs: t0 + offset, environment: environment)
        }
        let send = "mcp__nucleic__nucleic_send_message"
        await trace.process(
            [agent(.runStarted, 0)] + Self.declarations(withVM: false, at: t0) + [
                agent(.toolCallStarted(toolCallID: "c0", toolName: "Read"), 10, environment: Self.own),
                agent(Self.started(0, "Read"), 11),
                agent(.toolCallStarted(toolCallID: "held", toolName: send), 20, environment: Self.host),
                agent(Self.completed(0, "Read"), 21),
                agent(.paused, 22),
                agent(.runFinished, 23),
                agent(.turnStarted(turnIndex: 1), 100),
                agent(
                    .stepStarted(StepStarted(stepIndex: 0, toolCallID: "held", toolName: send)), 101),
                agent(
                    .stepCompleted(StepCompleted(
                        stepIndex: 0, toolCallID: "held", toolName: send,
                        durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: nil))),
                    110),
                agent(.turnCompleted, 111),
            ])
        rig.advance(20_000)
        let events = try await HydrangeaNodeTraceTests.stored(trace)
        let start = try Self.stepStart(events, "held")
        #expect(start.attribution.environment == Self.untied,
            "the premise: the node's table was cleared, so the start is untied")
        let summary = try await trace.stepSummary(sessionID: Self.session, turn: 1, step: 0)
        #expect(summary.networkReach == .unknown([.facetMissing(environment: "host")]))
    }

    /// More than 64 calls pending in one turn: the table keeps the 64 newest, so the first call's
    /// start finds nothing in it. The trace still holds the announcement.
    @Test func theSixtyFifthPendingCallIsTiedThroughTheTrace() async throws {
        let rig = try HydrangeaNodeTraceRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        func agent(
            _ signal: HydrangeaTraceAgentSignal, _ offset: UInt64,
            environment: HydrangeaTraceEnvironmentRef? = nil
        ) -> HydrangeaTraceObservation {
            .agent(sessionID: Self.session, signal: signal, atMs: t0 + offset, environment: environment)
        }
        var batch: [HydrangeaTraceObservation] =
            [agent(.runStarted, 0)] + Self.declarations(withVM: false, at: t0) + [
                agent(.toolCallStarted(toolCallID: "c0", toolName: "Read"), 10, environment: Self.own),
                agent(Self.started(0, "Read"), 11),
                agent(
                    .toolCallStarted(toolCallID: "p0", toolName: "host_exec"), 20,
                    environment: Self.host),
            ]
        // 64 more announcements push p0 out of the node's table of 64.
        for index in 1...64 {
            batch.append(agent(
                .toolCallStarted(toolCallID: "p\(index)", toolName: "Read"), 20 + UInt64(index),
                environment: Self.own))
        }
        batch += [
            agent(Self.completed(0, "Read"), 100),
            agent(.stepStarted(StepStarted(stepIndex: 1, toolCallID: "p0", toolName: "host_exec")), 101),
            agent(Self.completed(1, "host_exec"), 110),
            agent(.turnCompleted, 111),
        ]
        await trace.process(batch)
        rig.advance(20_000)
        let events = try await HydrangeaNodeTraceTests.stored(trace)
        let start = try Self.stepStart(events, "p0")
        #expect(start.attribution.environment == Self.untied,
            "the premise: p0 was evicted from the table, so the start is untied")
        let summary = try await trace.stepSummary(sessionID: Self.session, turn: 0, step: 1)
        #expect(summary.networkReach == .unknown([.facetMissing(environment: "host")]))
    }

    // MARK: Finding C (diagnostic, owner's question; not part of OPT-0.2b's change)

    /// What a real containerized step with a captured agent shell command looks like to the node:
    /// the gate declares the session container under its logical name, and the app files the
    /// agent's own shell events under the shell's `agent` environment (`HydrashellEnvironment.agent`,
    /// kind `agent`, id `agent`, which `hydrangeaTraceShellObservation` stamps on each wire event).
    /// The summary keys environments by id, so the step counts an environment nothing declared.
    /// This test pins what the code does today so the question has a checkable answer; if the shell
    /// feed is changed to file the agent's container under the gate's name, it must change with it.
    @Test func aCapturedAgentShellCommandIsFiledUnderAgentNotUnderTheGatesContainerName() async throws {
        let rig = try HydrangeaNodeTraceRig()
        defer { try? FileManager.default.removeItem(at: rig.root) }
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        let gateName = "nucleic-0a1b2c3d"
        let gate = HydrangeaTraceCoverage([.processExec, .fileWrites, .network, .shellCommands])
        var wire = HydrangeaNodeTraceQueryTests.exec(["ls"])
        if case .object(var fields) = wire {
            fields["environmentKind"] = .string("agent")
            fields["environmentId"] = .string("agent")
            fields["environmentLabel"] = .string("Agent")
            wire = .object(fields)
        }
        await trace.process([
            .agent(sessionID: Self.session, signal: .runStarted, atMs: t0),
            .environment(
                sessionID: Self.session,
                environment: HydrangeaTraceEnvironment(
                    environment: HydrangeaTraceEnvironmentRef(.container, id: gateName),
                    coverage: gate, gate: "gate: enforce", agentPid: 4242),
                atMs: t0 + 1),
            .agent(
                sessionID: Self.session,
                signal: .stepStarted(StepStarted(stepIndex: 0, toolCallID: "c0", toolName: "Bash")),
                atMs: t0 + 10),
            .agent(
                sessionID: Self.session, signal: .toolCallStarted(toolCallID: "c0", toolName: "Bash"),
                atMs: t0 + 11, environment: Self.own),
            .shell(
                sessionID: Self.session,
                environment: HydrangeaTraceEnvironmentRef(.container, id: "agent"),
                events: [wire], atMs: t0 + 12),
            .agent(
                sessionID: Self.session,
                signal: .stepCompleted(StepCompleted(
                    stepIndex: 0, toolCallID: "c0", toolName: "Bash",
                    durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: nil))),
                atMs: t0 + 20),
            .agent(sessionID: Self.session, signal: .turnCompleted, atMs: t0 + 21),
        ])
        rig.advance(20_000)
        let summary = try await trace.stepSummary(sessionID: Self.session, turn: 0, step: 0)
        let shell = try await HydrangeaNodeTraceTests.stored(trace).filter {
            $0.attribution.source == .known(.shell)
        }
        print("FINDING-C shell event environments:", shell.map(\.attribution.environment.id))
        print("FINDING-C summary:", summary)
        #expect(shell.allSatisfy { $0.attribution.environment.id == "agent" })
        #expect(summary.networkReach == .unknown([.facetMissing(environment: "agent")]))
    }

    /// The package's constants are the spellings the node and the app use: the app builds both the
    /// unresolved and the "own" value through the public initialiser (the app's own test proves,
    /// through a real node, that it does).
    @Test func theStatedConstantsAreTheValuesTheAppSpells() {
        #expect(HydrangeaTraceEnvironmentRef.unresolvedToolTarget == Self.unresolved)
        #expect(HydrangeaTraceEnvironmentRef.ownToolTarget
            == HydrangeaTraceEnvironmentRef(kind: .unknown("own"), id: "own"))
    }
}
