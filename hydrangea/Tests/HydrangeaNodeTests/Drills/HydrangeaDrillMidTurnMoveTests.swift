import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTransfer

@testable import HydrangeaNode

/// The `mid-turn-move` drill (platform plan B2): the subject is evacuated while one session is
/// three steps into an eight-step tool-using turn. The real node plans and sweeps the evacuation,
/// the real step-handoff orchestration pauses the turn with the lease held, and on the refuge the
/// real payload wrapper hands the activated arrival's checkpoint to the host, which continues the
/// turn. The backends are the fake below; the 2PC is a fake that moves ownership at its commit.
///
/// Judged against the scenario's own expectations, plus the two checks the scenario vocabulary
/// has no kind for: the refuge's transcript is exactly what the same turn left in place produces,
/// and every tool call ran exactly once across both hosts.
@Suite struct HydrangeaDrillMidTurnMoveTests {
    static let stepHandoff = HydrangeaDrillCapability(rawValue: "stepHandoff")
    static let project = HydrangeaEvacuationSweepTests.project

    @Test func theScenarioFileIsPinned() throws {
        let url = HydrangeaDrillScenarioLibrary.url("mid-turn-move")
        let (file, canonical, scenario) = try HydrangeaDrillScenarioLibrary.pin(url)
        #expect(canonical == file)
        #expect(scenario.name == "mid-turn-move")
        #expect(scenario.workload.map(\.kind) == [.midTurn])
    }

    @Test func aTurnMovedAtAStepBoundaryEndsAsIfItHadStayed() async throws {
        let scenario = try HydrangeaDrillScenarioLibrary.load("mid-turn-move")
        let workload = try #require(scenario.workload.first)
        let refugeRole = try #require(scenario.roles.refuges.first)
        let session = SessionID(rawValue: "drill-\(workload.name)")
        let subjectID = "drill-host-\(scenario.roles.subject)"
        let refugeID = "drill-host-\(refugeRole)"

        // The same turn left in place.
        let reference = DrillToolLedger()
        let unmoved = DrillStepBackend(host: "in-place", session: session, ledger: reference)
        await unmoved.start()
        await unmoved.runToEnd()
        let expected = await unmoved.transcript

        // The moved run.
        let ledger = DrillToolLedger()
        let source = DrillStepBackend(host: subjectID, session: session, ledger: ledger)
        let refuge = DrillStepBackend(host: refugeID, session: session, ledger: ledger)
        let sourceHost = DrillStepHost(backend: source)
        let refugeHost = DrillStepHost(backend: refuge)
        let owners = DrillOwnerLedger(session: session, hosts: [subjectID, refugeID])
        let original = SessionOwnership(ownerDeviceID: subjectID, generation: 1)
        await owners.store(subjectID).seed(session, original)
        await owners.store(refugeID).seed(session, original)
        let moves = DrillStepHandoff2PC(
            source: (subjectID, source), refuge: (refugeID, refuge, refugeHost), owners: owners)

        await source.start()
        for _ in 0..<3 { _ = await source.advance() }
        #expect(await source.transcript.count == 1 + 3 * 2)

        let clock = DrillSteppingClock()
        var candidate = HydrangeaEvacuationCandidate.workload(
            session, kind: workload.kind, project: Self.project)
        let facts = candidate.eligibility
        // The host reports its backend can stop at a step; evacuation asks for a step handoff.
        candidate.eligibility = TransferSourceEligibilityFacts(
            hasTurnInFlight: facts.hasTurnInFlight, nvrsionActive: facts.nvrsionActive,
            hasWorktree: facts.hasWorktree, hasBranch: facts.hasBranch,
            hasBaseSHA: facts.hasBaseSHA, isNested: facts.isNested,
            isParentOfLiveChild: facts.isParentOfLiveChild, supportsStepBoundaries: true,
            stepHandoffRequested: true)
        let node = makeEvacuationTestNode(
            hostID: subjectID, hostName: scenario.roles.subject,
            delegate: ScriptedEvacuationDelegate([candidate], now: { clock.now() }),
            clock: clock.node,
            root: FileManager.default.temporaryDirectory
                .appendingPathComponent("drill-mid-turn-\(UUID().uuidString)", isDirectory: true))
        let refuges = [HydrangeaEvacuationSweepTests.refuge(refugeID)]

        let evacuation = Task {
            try await HydrangeaNode.$evacuationTransferOperation.withValue({ _, request in
                try await HydrangeaNode.runStepHandoffMove(request, host: sourceHost) {
                    request, hook in try await moves.transfer(request, hook: hook)
                }
            }) {
                try await HydrangeaNode.$evacuationRefugeSource.withValue({ _ in refuges }) {
                    try await node.evacuate(HydrangeaEvacuationRequest())
                }
            }
        }
        // The turn keeps going until the pause lands on its next step boundary.
        var spins = 0
        while !(await source.isPauseArmed), spins < 1_000_000 {
            await Task.yield()
            spins += 1
        }
        #expect(await source.isPauseArmed)
        #expect(await source.advance() == false)
        let run = try await evacuation.value

        // The scenario's expectations, as this runner can judge them.
        let capabilities: Set<HydrangeaDrillCapability> = [.manualEvacuation, Self.stepHandoff]
        for expectation in scenario.expectations.liveness + scenario.expectations.safety {
            #expect(Set(expectation.requires ?? []).isSubset(of: capabilities))
            switch expectation.kind {
            case .evacuationStarted:
                #expect(run.plan != nil)
            case .evacuationOutcome:
                #expect(expectation.outcome == "moved")
                #expect(run.outcomes[session] == .moved(refuge: "drill-host-\(expectation.refuge ?? "")"))
            case .exactlyOneOwner:
                let violations = await owners.violations
                #expect(violations.isEmpty, "\(violations)")
                #expect(await owners.owner() == refugeID)
                #expect(await moves.runnersAtResume == [refugeID])
            case .nothingSeizedBy:
                // The refuge took the session only through the source's handover.
                #expect(await owners.claims.map(\.by) == [subjectID, refugeID])
            default:
                Issue.record("mid-turn-move: no judge for \(expectation.kind)")
            }
        }

        // The same turn, to the same end, with no tool call run twice.
        #expect(await refuge.transcript == expected)
        #expect(await source.isRunning == false)
        let calls = ledger.runs
        #expect(calls.map(\.callID) == reference.runs.map(\.callID))
        #expect(Set(calls.map(\.callID)).count == DrillStepBackend.steps)
        #expect(calls.prefix(3).allSatisfy { $0.host == subjectID })
        #expect(calls.dropFirst(3).allSatisfy { $0.host == refugeID })
        #expect(await refugeHost.continuations.map(\.kind) == [.arrived])
    }

    @Test func aMoveThatFailsAfterThePauseFinishesTheTurnAtHome() async throws {
        let session = SessionID(rawValue: "drill-restored")
        let reference = DrillToolLedger()
        let unmoved = DrillStepBackend(host: "in-place", session: session, ledger: reference)
        await unmoved.start()
        await unmoved.runToEnd()

        let ledger = DrillToolLedger()
        let source = DrillStepBackend(host: "home", session: session, ledger: ledger)
        let host = DrillStepHost(backend: source)
        await source.start()
        for _ in 0..<5 { _ = await source.advance() }
        let move = Task {
            try await HydrangeaNode.runStepHandoffMove(
                TransferRequest(sessionID: session, destinationDeviceID: "away", stepHandoff: true),
                host: host
            ) { _, hook in
                _ = try await hook?(stepHandoffTestLease(transferID: "cut", sessionID: session))
                throw SessionTransferError.disconnected("the refuge went away before its tombstone")
            }
        }
        while !(await source.isPauseArmed) { await Task.yield() }
        _ = await source.advance()
        await #expect(throws: SessionTransferError.self) { try await move.value }

        #expect(await host.continuations.map(\.kind) == [.restored])
        let expected = await unmoved.transcript
        #expect(await source.transcript == expected)
        #expect(ledger.runs.map(\.callID) == reference.runs.map(\.callID))
        #expect(ledger.runs.allSatisfy { $0.host == "home" })
    }
}

// MARK: - The fake backend

/// Every tool call any host ran, in order: the "no duplicated tool execution" judge.
final class DrillToolLedger: @unchecked Sendable {
    struct Run: Equatable { let host: String; let callID: String }
    private let lock = NSLock()
    private var recorded: [Run] = []
    func record(host: String, callID: String) {
        lock.withLock { recorded.append(Run(host: host, callID: callID)) }
    }
    var runs: [Run] { lock.withLock { recorded } }
}

/// A fake agent backend running one long tool-using turn of `steps` tool calls, each a durable
/// step, with the A4/A5 shape: `pauseAtNextStep` parks in front of the next call (deferring it,
/// as Claude's `defer` does) and `resume(at:)` runs that call first, then the rest. Each
/// `advance()` is one step boundary, so a test decides exactly where the pause lands.
actor DrillStepBackend {
    static let steps = 8
    struct NotRunning: Error {}
    struct WrongCheckpoint: Error {}

    let host: String
    let session: SessionID
    let ledger: DrillToolLedger
    private(set) var transcript: [String] = []
    private(set) var isRunning = false
    private(set) var isPauseArmed = false
    private var nextStep = 0
    private var pauseWaiter: CheckedContinuation<AgentStepCheckpoint, Error>?

    init(host: String, session: SessionID, ledger: DrillToolLedger) {
        self.host = host
        self.session = session
        self.ledger = ledger
    }

    func start() {
        transcript.append("user: run the eight checks")
        nextStep = 0
        isRunning = true
    }

    /// One step boundary: park here when a pause is armed, else run the next call. Returns
    /// whether the turn is still running.
    func advance() -> Bool {
        guard isRunning else { return false }
        if isPauseArmed {
            park()
            return false
        }
        let callID = "call-\(nextStep)"
        ledger.record(host: host, callID: callID)
        transcript.append("tool \(callID): check \(nextStep) ok")
        transcript.append("assistant: step \(nextStep) done")
        nextStep += 1
        if nextStep == Self.steps {
            transcript.append("assistant: all eight checks passed")
            isRunning = false
        }
        return isRunning
    }

    func runToEnd() { while advance() {} }

    func pauseAtNextStep() async throws -> AgentStepCheckpoint {
        guard isRunning, pauseWaiter == nil else { throw NotRunning() }
        return try await withCheckedThrowingContinuation { waiter in
            pauseWaiter = waiter
            isPauseArmed = true
        }
    }

    /// The transcript the transfer copied from the source.
    func adopt(_ copied: [String]) { transcript = copied }

    func resume(at checkpoint: AgentStepCheckpoint) throws {
        guard !isRunning, checkpoint.sessionID == session,
              checkpoint.pendingToolCall?.toolCallID == "call-\(checkpoint.stepIndex)"
        else { throw WrongCheckpoint() }
        nextStep = checkpoint.stepIndex
        isRunning = true
    }

    private func park() {
        isPauseArmed = false
        isRunning = false
        let callID = "call-\(nextStep)"
        let checkpoint = AgentStepCheckpoint(
            sessionID: session, backend: .claudeCode,
            turn: .init(turnIndex: 1, nativeTurnID: nil), stepIndex: nextStep,
            native: .init(
                backendSessionID: "native-\(session.rawValue)", relativePath: nil,
                byteLength: nil, sha256: nil, boundary: .claudeDeferMarker(toolUseID: callID)),
            pendingToolCall: .init(
                toolCallID: callID, toolName: "check", input: .object(["n": .number(Double(nextStep))])),
            pendingApprovals: [],
            worktree: .init(path: "/w", branch: "nucleic/drill", headCommit: nil, uncommittedDigest: nil),
            resume: .init(model: nil, effort: nil, autoApprove: true, sandbox: nil),
            createdAt: Date(timeIntervalSince1970: 1_800_000_000))
        pauseWaiter?.resume(returning: checkpoint)
        pauseWaiter = nil
    }
}

/// The host side of the fake: the step-boundary port over one `DrillStepBackend`.
actor DrillStepHost: HydrangeaStepHandoffDelegate {
    let backend: DrillStepBackend
    private(set) var continuations: [HydrangeaStepHandoffContinuation] = []

    init(backend: DrillStepBackend) { self.backend = backend }

    func pauseForHandoff(
        _ request: HydrangeaStepHandoffPauseRequest
    ) async throws -> HydrangeaStepHandoffPause {
        guard await backend.isRunning else { return .quiescent }
        return .paused(TransferStepHandoff(checkpoint: try await backend.pauseAtNextStep()))
    }

    func continueAfterHandoff(_ continuation: HydrangeaStepHandoffContinuation) async {
        continuations.append(continuation)
        guard continuation.kind != .heldForUser,
              (try? await backend.resume(at: continuation.checkpoint)) != nil
        else { return }
        await backend.runToEnd()
    }

    func stepHandoffPayloadDestination(
        _ request: HydrangeaStepHandoffPayloadRequest
    ) async -> URL? { nil }
}

// MARK: - The fake mesh

/// Each host's ownership store, and every instant at which two hosts believed they owned the
/// session (`exactlyOneOwner`). Between the source's tombstone and the refuge's activation nobody
/// does, as in the real 2PC; the judge also requires exactly one owner at the end.
actor DrillOwnerLedger {
    struct Claim: Equatable { let by: String; let generation: UInt64 }
    let session: SessionID
    private var stores: [String: DrillOwnershipStore] = [:]
    private(set) var violations: [String] = []
    /// Every write, in order, by the host whose store took it.
    private(set) var claims: [Claim] = []

    init(session: SessionID, hosts: [String]) {
        self.session = session
        for host in hosts { stores[host] = DrillOwnershipStore() }
    }

    func store(_ host: String) -> DrillOwnershipStore { stores[host]! }

    /// `host`'s store takes `claim`; then every host's belief is checked.
    func write(_ host: String, _ claim: SessionOwnership) async throws {
        _ = try await stores[host]?.claimSession(id: session, claim, at: Date())
        claims.append(Claim(by: host, generation: claim.generation))
        var believers: [String] = []
        for (name, store) in stores
        where try await store.sessionOwnership(id: session)?.ownerDeviceID == name {
            believers.append(name)
        }
        if believers.count > 1 { violations.append("owners \(believers.sorted())") }
    }

    func owner() async -> String? {
        for (name, store) in stores
        where (try? await store.sessionOwnership(id: session))?.ownerDeviceID == name {
            return name
        }
        return nil
    }
}

/// The 2PC the drill moves through: lease, the step-handoff hook (the pause), offer and copy, the
/// source's tombstone, the refuge's activation through the real payload wrapper, commit.
actor DrillStepHandoff2PC {
    private let source: (deviceID: String, backend: DrillStepBackend)
    private let refuge: (deviceID: String, backend: DrillStepBackend, host: DrillStepHost)
    private let owners: DrillOwnerLedger
    /// The hosts whose backend was running when the refuge was told to continue.
    private(set) var runnersAtResume: [String] = []

    init(
        source: (String, DrillStepBackend), refuge: (String, DrillStepBackend, DrillStepHost),
        owners: DrillOwnerLedger
    ) {
        self.source = (source.0, source.1)
        self.refuge = (refuge.0, refuge.1, refuge.2)
        self.owners = owners
    }

    func transfer(
        _ request: TransferRequest, hook: TransferSourceStepHandoffProvider?
    ) async throws -> TransferResult {
        let lease = stepHandoffTestLease(
            transferID: "drill-\(request.sessionID.rawValue)", sessionID: request.sessionID)
        let handoff = try await hook?(lease)
        // The offer is built now: the copy reads what the pause left.
        await refuge.backend.adopt(await source.backend.transcript)
        let current = SessionOwnership(ownerDeviceID: source.deviceID, generation: 1)
        let claim = SessionOwnership.claim(by: refuge.deviceID, over: current)
        // The source gives the session up (its tombstone) before the refuge claims it.
        try await owners.write(source.deviceID, claim)
        try await owners.write(refuge.deviceID, claim)
        if await source.backend.isRunning { runnersAtResume.append(source.deviceID) }
        let manifest = TransferStagedSessionManifest(
            transferID: lease.transferID, sourceDeviceID: source.deviceID, record: lease.record,
            project: HydrangeaNodeStepHandoffTests.project,
            worktree: TransferStagedWorktree(
                path: URL(fileURLWithPath: "/w/drill"), branch: lease.record.branch,
                baseSHA: lease.record.baseSHA),
            transcriptURL: URL(fileURLWithPath: "/t/drill.jsonl"), payloads: [],
            effectiveBackendSessionID: lease.record.backendSessionID, nativeTranscriptPath: nil,
            revertEpoch: 0, stagedAt: Date(), stepCheckpoint: handoff?.checkpoint)
        let wrapper = HydrangeaNodeStepHandoffPayloads(
            inner: RecordingTransferPayloads(), host: refuge.host)
        runnersAtResume.append(refuge.deviceID)
        await wrapper.activateTransferredSession(TransferDestinationActivation(
            manifest: manifest, status: .awaitingInput, activatedAt: Date()))
        return .committed(TransferCompletion(
            transferID: lease.transferID, sessionID: request.sessionID,
            destinationDeviceID: refuge.deviceID, tombstonedAt: Date()))
    }
}

/// A clock whose sleeps return at once and move `now` forward.
final class DrillSteppingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)

    func now() -> Date { lock.withLock { current } }

    var node: HydrangeaNodeClock {
        HydrangeaNodeClock(
            now: { [self] in now() },
            sleep: { [self] duration in
                let seconds = Double(duration.components.seconds)
                    + Double(duration.components.attoseconds) / 1e18
                lock.withLock { current += seconds }
            })
    }
}
