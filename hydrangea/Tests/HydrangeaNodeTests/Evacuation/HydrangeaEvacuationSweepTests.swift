import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTransfer

@testable import HydrangeaNode

/// A clock whose sleeps return at once and move `now` forward, so a 60 s hold costs nothing.
private final class SteppingClock: @unchecked Sendable {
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

/// The transfer seam's stand-in: records every move, holds each one open briefly so moves to
/// different refuges overlap, and answers from a script.
private actor MoveLog {
    enum Answer: Sendable {
        case commit
        case ackPending
        case error(SessionTransferError)
        case other
    }

    private(set) var started: [(session: SessionID, refuge: String)] = []
    private(set) var requests: [TransferRequest] = []
    private var inFlight: [String: Int] = [:]
    private(set) var maxPerRefuge = 0
    private(set) var maxTotal = 0
    private var script: [String: Answer]
    private var refugeScript: [String: Answer]
    private var onStart: (@Sendable (SessionID) async -> Void)?
    /// Each move waits (boundedly) until this many refuges have seen a move, so lanes that can
    /// run in parallel are seen to.
    private let rendezvous: Int

    init(
        script: [String: Answer] = [:], refugeScript: [String: Answer] = [:],
        rendezvous: Int = 0, onStart: (@Sendable (SessionID) async -> Void)? = nil
    ) {
        self.script = script
        self.refugeScript = refugeScript
        self.rendezvous = rendezvous
        self.onStart = onStart
    }

    func move(_ request: TransferRequest) async throws -> TransferResult {
        let refuge = request.destinationDeviceID
        started.append((request.sessionID, refuge))
        requests.append(request)
        inFlight[refuge, default: 0] += 1
        maxPerRefuge = max(maxPerRefuge, inFlight[refuge] ?? 0)
        maxTotal = max(maxTotal, inFlight.values.reduce(0, +))
        await onStart?(request.sessionID)
        var spins = 0
        while Set(started.map(\.refuge)).count < rendezvous, spins < 1_000_000 {
            await Task.yield()
            spins += 1
        }
        for _ in 0..<50 { await Task.yield() }
        inFlight[refuge, default: 1] -= 1
        let answer = script["\(request.sessionID.rawValue)@\(refuge)"]
            ?? script[request.sessionID.rawValue] ?? refugeScript[refuge] ?? .commit
        let completion = TransferCompletion(
            transferID: "t-\(request.sessionID.rawValue)", sessionID: request.sessionID,
            destinationDeviceID: refuge, tombstonedAt: Date(timeIntervalSince1970: 0))
        switch answer {
        case .commit: return .committed(completion)
        case .ackPending: throw SessionTransferError.committedButUnconfirmed
        case .error(let error): throw error
        case .other: throw CancellationError()
        }
    }
}

/// One outbound journal row per listed session: the engine still owns those moves.
private struct JournalPersistence: HydrangeaTransferPersistence {
    let active: Set<SessionID>

    func beginTransfer(_ lock: SessionTransferLock) async throws {}
    func updateTransferState(
        transferID: String, to state: SessionTransferState, at: Date
    ) async throws {}
    func tombstoneSource(_ request: TransferSourceTombstoneRequest) async throws {}
    func activateDestination(_ activation: TransferDestinationActivation) async throws {}
    func clearTransfer(transferID: String) async throws {}
    func transfer(transferID: String) async throws -> SessionTransferLock? { nil }
    func activeTransfer(sessionID: SessionID) async throws -> SessionTransferLock? {
        guard active.contains(sessionID) else { return nil }
        return SessionTransferLock(
            transferID: "journal-\(sessionID.rawValue)", sessionID: sessionID,
            direction: .outbound, peerDeviceID: "refuge-a", state: .tombstoned,
            createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0))
    }
    func allActiveTransfers() async throws -> [SessionTransferLock] { [] }
    func sourceRecoveryFacts(
        transferID: String
    ) async throws -> TransferSourceRecoveryFacts? { nil }
}

@Suite struct HydrangeaEvacuationSweepTests {
    static let project = ProjectDescriptor(
        projectID: ProjectID(rawValue: "evacuation-project"), name: "Evacuation",
        rootCommitSHA: "root", normalizedRemote: nil, defaultBranch: "main")

    static func refuge(_ hostID: String, live: Bool = true) -> MeshDispatchScorer.Candidate {
        MeshDispatchScorer.Candidate(
            hostID: hostID,
            presence: RunnerPresence(
                hostName: hostID, kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
                activeSessionCount: 0, backends: [.claudeCode], projects: [project],
                updatedAt: Date(timeIntervalSince1970: 0)),
            live: live, canAcknowledgeDispatch: true, canReceiveSessionTransfer: true)
    }

    static func session(
        _ name: String, _ kind: HydrangeaDrillScenario.WorkloadSession.Kind = .idle,
        bytes: Int64? = nil
    ) -> HydrangeaEvacuationCandidate {
        var candidate = HydrangeaEvacuationCandidate.workload(
            SessionID(rawValue: name), kind: kind, project: project)
        if let bytes { candidate.estimatedPayloadBytes = bytes }
        return candidate
    }

    private struct Harness {
        let node: HydrangeaNode
        let delegate: ScriptedEvacuationDelegate
        let clock: SteppingClock
        let root: URL
    }

    private static func harness(
        _ candidates: [HydrangeaEvacuationCandidate], pipelineFreeIn: TimeInterval? = nil,
        root: URL? = nil, journal: Set<SessionID> = []
    ) -> Harness {
        let clock = SteppingClock()
        let root = root ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("evacuation-\(UUID().uuidString)", isDirectory: true)
        let delegate = ScriptedEvacuationDelegate(
            candidates,
            pipelineFreeAt: pipelineFreeIn.map { clock.now() + $0 } ?? .distantFuture,
            now: { clock.now() })
        let node = makeEvacuationTestNode(
            hostID: "self", hostName: "Laptop", delegate: delegate, clock: clock.node, root: root,
            transferPersistence: JournalPersistence(active: journal))
        return Harness(node: node, delegate: delegate, clock: clock, root: root)
    }

    private static func evacuate(
        _ node: HydrangeaNode, _ request: HydrangeaEvacuationRequest = .init(),
        refuges: [MeshDispatchScorer.Candidate] = [refuge("refuge-a"), refuge("refuge-b")],
        log: MoveLog
    ) async throws -> HydrangeaEvacuationRun {
        try await HydrangeaNode.$evacuationTransferOperation.withValue({ _, request in
            try await log.move(request)
        }) {
            try await HydrangeaNode.$evacuationRefugeSource.withValue({ _ in refuges }) {
                try await node.evacuate(request)
            }
        }
    }

    private static func id(_ name: String) -> SessionID { SessionID(rawValue: name) }

    // MARK: Concurrency and order (R5)

    @Test func fiveSessionsSpreadAcrossTwoRefugesInPlanOrderOneMoveAtATimeEach() async throws {
        let sessions = [
            Self.session("s-large", bytes: 900), Self.session("s-dirty", .dirty, bytes: 500),
            Self.session("s-small", bytes: 100), Self.session("s-mid", bytes: 300),
            Self.session("s-here", .startedHere, bytes: 200),
        ]
        let harness = Self.harness(sessions)
        let log = MoveLog(rendezvous: 2)
        let run = try await Self.evacuate(harness.node, log: log)

        #expect(run.movedCount == 5)
        let plan = try #require(run.plan)
        // Unshipped work first, then the smallest payload; arrivals alternate between refuges.
        #expect(plan.movable.map(\.sessionID.rawValue)
            == ["s-dirty", "s-small", "s-here", "s-mid", "s-large"])
        #expect(plan.movable.map { $0.refuges.first } == [
            "refuge-a", "refuge-b", "refuge-a", "refuge-b", "refuge-a",
        ])
        let started = await log.started
        for refuge in ["refuge-a", "refuge-b"] {
            let expected = plan.movable.filter { $0.refuges.first == refuge }.map(\.sessionID)
            #expect(started.filter { $0.refuge == refuge }.map(\.session) == expected)
        }
        #expect(await log.maxPerRefuge == 1)
        #expect(await log.maxTotal == 2)
        for session in sessions {
            guard case .moved(let refuge)? = run.outcomes[session.sessionID] else {
                Issue.record("\(session.sessionID) did not move")
                continue
            }
            #expect(plan.rows.first { $0.sessionID == session.sessionID }?.refuges.first == refuge)
        }
        // Every request carries the evacuation context (R7, R16).
        for request in await log.requests {
            #expect(request.evacuation?.evacuationID == run.id)
            #expect(request.evacuation?.reason == .userRequested)
            #expect(request.evacuation?.sourceHostName == "Laptop")
            #expect(request.evacuation?.interruptedTurn == false)
        }
        #expect(harness.delegate.finished == [run])
    }

    @Test func aSessionStartedHereAndOneWhosePipelineFinishesBothMove() async throws {
        let harness = Self.harness(
            [Self.session("here", .startedHere), Self.session("pipeline", .pipelineBusy)],
            pipelineFreeIn: 10)
        let run = try await Self.evacuate(harness.node, log: MoveLog())
        #expect(run.outcomes[Self.id("here")]?.countsAsMoved == true)
        #expect(run.outcomes[Self.id("pipeline")]?.countsAsMoved == true)
        #expect(run.plan?.rows.first { $0.sessionID == Self.id("pipeline") }?.holds == [.pipelineBusy])
    }

    // MARK: Cancel (R5)

    @Test func cancellingMidRunFinishesTheMoveInFlightAndStartsNoOther() async throws {
        let sessions = (1...4).map { Self.session("s\($0)", bytes: Int64($0)) }
        let harness = Self.harness(sessions)
        let node = harness.node
        let events = node.evacuationEvents
        let log = MoveLog(onStart: { session in
            if session == Self.id("s1"), let id = await node.activeEvacuationID {
                await node.cancelEvacuation(id)
            }
        })
        let run = try await Self.evacuate(node, refuges: [Self.refuge("refuge-a")], log: log)

        #expect(run.cancelled)
        // The move in flight when cancel came finished; nothing else started.
        #expect(await log.started.map(\.session) == [Self.id("s1")])
        #expect(run.outcomes[Self.id("s1")] == .moved(refuge: "refuge-a"))
        for name in ["s2", "s3", "s4"] { #expect(run.outcomes[Self.id(name)] == .cancelled) }
        // No session is half-moved: each has exactly one terminal outcome.
        #expect(run.outcomes.count == 4)

        var seen: [HydrangeaEvacuationEvent] = []
        for await event in events {
            seen.append(event)
            if case .finished = event { break }
        }
        #expect(seen.contains(.cancelled(run.id)))
        #expect(seen.filter { if case .stranded(_, .cancelled) = $0 { true } else { false } }.count == 3)
        let ledger = await node.evacuationLedger()
        #expect(ledger.runs.last?.state == .cancelled)
    }

    // MARK: Relaunch (R5, R14)

    @Test func aRelaunchAfterAnUnconfirmedCommitNeverMovesTheSessionAgain() async throws {
        let first = Self.harness([Self.session("pending"), Self.session("plain")])
        let firstRun = try await Self.evacuate(
            first.node, refuges: [Self.refuge("refuge-a")],
            log: MoveLog(script: ["pending": .ackPending]))
        #expect(firstRun.outcomes[Self.id("pending")] == .movedAckPending(refuge: "refuge-a"))
        #expect(firstRun.movedCount == 2)

        // The relaunched process: same durability root, the tombstoned journal row still held
        // for recovery, and a delegate that (wrongly) still lists the session.
        let relaunched = Self.harness(
            [Self.session("pending")], root: first.root, journal: [Self.id("pending")])
        let log = MoveLog()
        let secondRun = try await Self.evacuate(
            relaunched.node, refuges: [Self.refuge("refuge-a")], log: log)
        #expect(await log.started.isEmpty)
        #expect(secondRun.outcomes[Self.id("pending")] == .stranded(.inFlight))

        let ledger = await relaunched.node.evacuationLedger()
        #expect(ledger.runs.count == 2)
        #expect(ledger.runs.first?.rows.first { $0.sessionID == Self.id("pending") }?.outcome
            == .movedAckPending(refuge: "refuge-a"))
    }

    @Test func aRunCutOffByTheProcessGoingAwayReadsInterrupted() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("evacuation-\(UUID().uuidString)", isDirectory: true)
        let store = FileHydrangeaEvacuationLedgerStore(durabilityStoreRoot: root)
        let id = HydrangeaEvacuationID(rawValue: "cut-off")
        let plan = HydrangeaEvacuationPlan(id: id, rows: [
            .init(sessionID: Self.id("moving"), refuges: ["refuge-a"]),
            .init(sessionID: Self.id("queued"), refuges: ["refuge-a"]),
        ])
        await store.update {
            HydrangeaEvacuationLedger.begin(
                &$0, run: .init(id: id, request: .init(), startedAt: Date(timeIntervalSince1970: 0)),
                plan: plan)
            HydrangeaEvacuationLedger.moving(
                &$0, run: id, session: Self.id("moving"), refuge: "refuge-a")
        }

        let relaunched = Self.harness([], root: root)
        let ledger = await relaunched.node.evacuationLedger()
        let run = try #require(ledger.runs.first)
        #expect(run.state == .interrupted)
        #expect(run.rows.map(\.interruptedInFlight) == [true, false])
        #expect(run.rows.map(\.phase) == [.moving, .pending])
    }

    @Test func theLedgerKeepsTheLastTwentyRuns() {
        var document = HydrangeaEvacuationLedgerDocument()
        for index in 0..<25 {
            let id = HydrangeaEvacuationID(rawValue: "run-\(index)")
            HydrangeaEvacuationLedger.begin(
                &document, run: .init(id: id, request: .init(), startedAt: .distantPast),
                plan: .init(id: id, rows: []))
        }
        #expect(document.runs.count == HydrangeaEvacuationLedger.retainedRuns)
        #expect(document.runs.first?.id.rawValue == "run-5")
    }

    // MARK: Every reason a run can produce (R13)

    @Test func everyRunTimeStrandReasonHasACause() async throws {
        let harness = Self.harness([
            Self.session("refused"), Self.session("source-side"), Self.session("failed"),
            Self.session("pipeline", .pipelineBusy), Self.session("gone"),
            Self.session("in-flight"),
            // Planning reasons, through the same run.
            Self.session("nested", .nested), Self.session("lfs", .lfsRepo),
            Self.session("mid-turn", .midTurn),
        ], journal: [Self.id("in-flight")])
        let log = MoveLog(script: [
            "refused": .error(.rejected(.branchCollision, message: "")),
            "source-side": .error(.rejected(.submoduleRepo, message: "")),
            "failed": .other,
            "gone": .error(.disconnected("")),
        ])
        let request = HydrangeaEvacuationRequest(sendAllTo: "refuge-a")
        let run = try await Self.evacuate(harness.node, request, log: log)

        #expect(run.outcomes[Self.id("refused")] == .refused(reason: .branchCollision))
        #expect(run.outcomes[Self.id("source-side")] == .stranded(.submoduleRepo))
        #expect(run.outcomes[Self.id("failed")] == .stranded(.transferFailed))
        #expect(run.outcomes[Self.id("pipeline")] == .stranded(.pipelineBusy))
        #expect(run.outcomes[Self.id("gone")] == .stranded(.refusedEverywhere))
        #expect(run.outcomes[Self.id("in-flight")] == .stranded(.inFlight))
        #expect(run.outcomes[Self.id("nested")] == .stranded(.nestedOrParent))
        #expect(run.outcomes[Self.id("lfs")] == .stranded(.lfsRepo))
        #expect(run.outcomes[Self.id("mid-turn")] == .stranded(.notQuiescent))
        // The pipeline hold waited its full minute on the node's clock before giving up.
        #expect(harness.clock.now().timeIntervalSince1970 >= 1_800_000_060)
    }

    @Test func aRefusalFallsThroughToTheNextRankedRefuge() async throws {
        let harness = Self.harness([Self.session("only")])
        let log = MoveLog(refugeScript: [
            "refuge-a": .error(.rejected(.branchCollision, message: "")),
        ])
        let run = try await Self.evacuate(harness.node, log: log)
        #expect(await log.started.map(\.refuge) == ["refuge-a", "refuge-b"])
        #expect(run.outcomes[Self.id("only")] == .moved(refuge: "refuge-b"))
    }

    @Test func aRefugeThatNoLongerQualifiesIsSkippedWithoutAMove() async throws {
        let harness = Self.harness([Self.session("only")])
        let log = MoveLog()
        let plan = await HydrangeaNode.$evacuationRefugeSource.withValue({ _ in
            [Self.refuge("refuge-a"), Self.refuge("refuge-b")]
        }) {
            await harness.node.evacuationPlan(.init())
        }
        #expect(plan.movable.first?.refuges == ["refuge-a", "refuge-b"])
        // refuge-a went away between the preview and the move.
        let run = try await Self.evacuate(
            harness.node, .init(plan: plan),
            refuges: [Self.refuge("refuge-a", live: false), Self.refuge("refuge-b")], log: log)
        #expect(await log.started.map(\.refuge) == ["refuge-b"])
        #expect(run.outcomes[Self.id("only")] == .moved(refuge: "refuge-b"))
    }

    @Test func aPreviewedPlanRunsAsPreviewed() async throws {
        let harness = Self.harness([Self.session("kept"), Self.session("dropped")])
        let previewed = HydrangeaEvacuationPlan(
            id: HydrangeaEvacuationID(rawValue: "previewed"),
            rows: [.init(sessionID: Self.id("kept"), refuges: ["refuge-b"])])
        let log = MoveLog()
        let run = try await Self.evacuate(harness.node, .init(plan: previewed), log: log)
        #expect(run.id == previewed.id)
        // Only the previewed row moves, to the refuge the user saw.
        #expect(await log.started.map(\.session) == [Self.id("kept")])
        #expect(run.outcomes == [Self.id("kept"): .moved(refuge: "refuge-b")])
    }

    // MARK: The API's edges

    @Test func noDelegateEveryUrgencyAndOneRunAtATime() async throws {
        let clock = SteppingClock()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("evacuation-\(UUID().uuidString)", isDirectory: true)
        var delegates = HydrangeaNode.Delegates(
            host: NodeTestHostDelegate(), durability: NodeTestEmptyDurabilityDataSource(),
            dispatch: nil)
        delegates.evacuation = nil
        var dependencies = HydrangeaNodeServerDependencies.live(
            hostObservation: delegates.hostObservation, hostControl: delegates.hostControl)
        dependencies.clock = clock.node
        let bare = HydrangeaNode(
            uncheckedForTesting: .init(
                hostName: "Bare", selfKind: .mac,
                transports: .init(enabled: [], directPathEnabled: false),
                inboundPairingPolicy: .requireApproval, durabilityStoreRoot: root,
                profile: .headless),
            delegates: delegates, serverDependencies: dependencies)
        await #expect(throws: HydrangeaEvacuationError.unavailable) {
            try await bare.evacuate(.init())
        }
        #expect(await bare.evacuationPlan(.init()).rows.isEmpty)

        let harness = Self.harness([Self.session("one"), Self.session("two")])
        // Every urgency runs since B3: a caller (the R4 triggers above all) may ask for soon or
        // imminent. With no refuge here both sessions strand, and neither run throws.
        for urgency in [HydrangeaEvacuationUrgency.soon, .imminent] {
            let run = try await harness.node.evacuate(.init(urgency: urgency))
            #expect(run.request.urgency == urgency)
            #expect(run.strandedCount == 2)
        }
        let node = harness.node
        let log = MoveLog(onStart: { _ in
            guard let running = await node.activeEvacuationID else { return }
            await #expect(throws: HydrangeaEvacuationError.alreadyRunning(running)) {
                try await node.evacuate(.init())
            }
        })
        let run = try await Self.evacuate(node, refuges: [Self.refuge("refuge-a")], log: log)
        #expect(run.movedCount == 2)
        #expect(await node.activeEvacuationID == nil)
    }

    @Test func progressReachesBothStreamsAndTheLedger() async throws {
        let harness = Self.harness([Self.session("moves"), Self.session("nested", .nested)])
        let node = harness.node
        let dedicated = node.evacuationEvents
        let run = try await Self.evacuate(node, refuges: [Self.refuge("refuge-a")], log: MoveLog())

        var seen: [HydrangeaEvacuationEvent] = []
        for await event in dedicated {
            seen.append(event)
            if case .finished = event { break }
        }
        let plan = try #require(run.plan)
        #expect(seen == [
            .started(plan),
            .stranded(sessionID: Self.id("nested"), reason: .nestedOrParent),
            .moving(sessionID: Self.id("moves"), refuge: "refuge-a"),
            .moved(sessionID: Self.id("moves"), outcome: .moved(refuge: "refuge-a")),
            .finished(run),
        ])
        var facade: [HydrangeaEvacuationEvent] = []
        for await event in node.events {
            guard case .evacuation(let progress) = event else { continue }
            facade.append(progress)
            if case .finished = progress { break }
        }
        #expect(facade == seen)

        let entry = try #require(await node.evacuationLedger().runs.last)
        #expect(entry.id == run.id)
        #expect(entry.state == .finished)
        #expect(entry.rows.map(\.outcome) == [
            .moved(refuge: "refuge-a"), .stranded(.nestedOrParent),
        ])
    }

    @Test func thePreferredRefugeSettingRanksFirst() async throws {
        let harness = Self.harness([Self.session("one")])
        await harness.node.setPreferredRefugeHostIDs(["refuge-b"])
        let run = try await Self.evacuate(harness.node, log: MoveLog())
        #expect(run.outcomes[Self.id("one")] == .moved(refuge: "refuge-b"))
    }
}
