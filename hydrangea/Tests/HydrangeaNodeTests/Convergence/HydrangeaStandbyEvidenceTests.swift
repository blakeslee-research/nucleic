import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity
import HydrangeaCore
@testable import HydrangeaNode

/// B5 §5.1–5.3: standby coverage on presence becomes B4's election members, and a covering
/// designated standby moves failover from the 45 s fallback to the 3 s standby debounce.
@Suite struct HydrangeaStandbyEvidenceTests {
    private static let epoch = Date(timeIntervalSince1970: 1_800_000_000)
    private static let id = SessionID(rawValue: "standby-session")
    private static let project = ProjectDescriptor(
        projectID: ProjectID(rawValue: "p"), name: "Project", rootCommitSHA: "abc",
        normalizedRemote: nil, defaultBranch: "main", cloneURL: nil)

    static func candidate(generation: UInt64 = 1) -> HydrangeaResuscitationCandidate {
        let ownership = generation == SessionOwnership.baselineGeneration
            ? SessionOwnership.baseline(ownerDeviceID: "owner")
            : SessionOwnership.claim(by: "owner", over: .baseline(ownerDeviceID: "elsewhere"))
        return HydrangeaResuscitationCandidate(summary: WireSessionSummary(
            sessionID: id, projectID: "p", projectName: "Project", backend: .claudeCode,
            status: .running, title: "Session", branch: "work", lastSeq: 1, diffStat: nil,
            updatedAt: epoch, ownership: ownership), observedAt: epoch)!
    }

    static func card(
        _ host: String, covering: [HydrangeaStandbyCoverage] = [], holds: Bool = true
    ) -> RunnerPresence {
        RunnerPresence(
            hostName: host, kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, backends: [], projects: holds ? [project] : [],
            updatedAt: epoch, standbyCoverage: covering)
    }

    static func coverage(generation: UInt64 = 1, owner: String = "owner")
        -> HydrangeaStandbyCoverage
    {
        HydrangeaStandbyCoverage(sessionID: id, ownerDeviceID: owner, ownerGeneration: generation)
    }

    static let local = HydrangeaResuscitationMember(
        deviceID: "observer", canResuscitate: true, holdsProject: true, mirrorComplete: true,
        relayReachable: true)

    // MARK: - Truth table

    @Test func noCoverageMeansNoPeerMember() {
        let result = HydrangeaStandbyEvidence.members(
            candidate: Self.candidate(), local: Self.local,
            peers: [.init(deviceID: "standby", presence: Self.card("standby"), fresh: true)],
            designatedStandby: "standby")
        #expect(result.members == [Self.local])
        #expect(result.designatedBackup == nil)
        #expect(!result.standbyCovered)
    }

    @Test func coverageAtAnotherGenerationOrOwnerIsNoMember() {
        let candidate = Self.candidate()
        for entry in [Self.coverage(generation: 2), Self.coverage(owner: "someone-else")] {
            let result = HydrangeaStandbyEvidence.members(
                candidate: candidate, local: Self.local,
                peers: [.init(
                    deviceID: "standby", presence: Self.card("standby", covering: [entry]),
                    fresh: true)],
                designatedStandby: "standby")
            #expect(result.members.map(\.deviceID) == ["observer"])
            #expect(!result.standbyCovered)
        }
    }

    @Test func theDesignatedCoveringStandbyIsAMemberAndCoversTheSession() {
        let result = HydrangeaStandbyEvidence.members(
            candidate: Self.candidate(), local: Self.local,
            peers: [
                .init(deviceID: "owner", presence: Self.card("owner", covering: [Self.coverage()]),
                      fresh: false),
                .init(deviceID: "standby", presence: Self.card("standby", covering: [Self.coverage()]),
                      fresh: true),
            ],
            designatedStandby: "standby")
        // The owner never stands by for its own session.
        #expect(result.members.map(\.deviceID) == ["observer", "standby"])
        let standby = result.members[1]
        #expect(standby.canResuscitate && standby.holdsProject && standby.mirrorComplete)
        #expect(standby.relayReachable && standby.newestDurableSnapshotReplica)
        #expect(result.designatedBackup == "standby")
        #expect(result.standbyCovered)
        #expect(HydrangeaResuscitationMonitor.electedMember(result.members) == "standby")
    }

    @Test func aCoveringPeerThatIsNotDesignatedIsAMemberWithoutTheFastDebounce() {
        let result = HydrangeaStandbyEvidence.members(
            candidate: Self.candidate(), local: Self.local,
            peers: [.init(
                deviceID: "standby", presence: Self.card("standby", covering: [Self.coverage()]),
                fresh: false)],
            designatedStandby: nil)
        #expect(result.members.map(\.deviceID) == ["observer", "standby"])
        #expect(result.members[1].relayReachable == false)
        #expect(!result.standbyCovered)
    }

    @Test func aStandbyRanksItselfTheWayItsPeersRankIt() {
        // Seen from the standby itself: its own coverage makes it the newest replica, so it and
        // every other observer elect the same winner.
        var standbyLocal = Self.local
        standbyLocal.deviceID = "standby"
        let result = HydrangeaStandbyEvidence.members(
            candidate: Self.candidate(), local: standbyLocal,
            localCoverage: [Self.coverage()],
            peers: [.init(deviceID: "aaa-observer", presence: Self.card("aaa-observer"), fresh: true)],
            designatedStandby: "standby")
        #expect(result.members.map(\.deviceID) == ["standby"])
        #expect(result.members[0].newestDurableSnapshotReplica)
        #expect(result.standbyCovered)
    }

    // MARK: - The registry: membership, not freshness

    /// Coverage is a finished lane reset (B5 wave 3), not a complete mirror: a candidate whose
    /// mirror is complete but whose lane has not reset yet is not covered.
    @Test func coverageStartsAtAFinishedLaneResetAndSurvivesFallingBehind() {
        var registry = HydrangeaStandbyRegistry()
        func candidate(_ generation: UInt64) -> HydrangeaStandbyCandidate {
            .init(sessionID: Self.id, ownerDeviceID: "owner", ownerGeneration: generation,
                  complete: true)
        }
        func lanes(ready: UInt64?, held: Bool = true) -> HydrangeaLaneCoverageState {
            HydrangeaLaneCoverageState(
                covered: ready.map { [Self.coverage(generation: $0)] } ?? [],
                held: held ? [Self.id] : [])
        }
        func step(
            _ isStandby: Bool, _ candidate: HydrangeaStandbyCandidate,
            _ lanes: HydrangeaLaneCoverageState
        ) -> Bool {
            registry.update(
                isStandby: isStandby, localDeviceID: "standby", candidates: [candidate],
                lanes: lanes)
        }
        // A complete mirror and a lane still resetting: not yet.
        #expect(!step(true, candidate(1), lanes(ready: nil)))
        #expect(registry.coverage.isEmpty)
        #expect(step(true, candidate(1), lanes(ready: 1)))
        #expect(registry.coverage == [Self.coverage()])
        // A drift reset in progress or a detached stream: the lane is held, the entry stays.
        #expect(!step(true, candidate(1), lanes(ready: nil)))
        #expect(registry.coverage == [Self.coverage()])
        // Another host took the session over: the entry goes until the new generation's lane
        // has reset.
        #expect(step(true, candidate(2), lanes(ready: 1)))
        #expect(registry.coverage.isEmpty)
        #expect(step(true, candidate(2), lanes(ready: 2)))
        #expect(registry.coverage == [Self.coverage(generation: 2)])
        // The lane was discarded.
        #expect(step(true, candidate(2), lanes(ready: nil, held: false)))
        #expect(registry.coverage.isEmpty)
        #expect(step(true, candidate(2), lanes(ready: 2)))
        // Unassigned.
        #expect(step(false, candidate(2), lanes(ready: 2)))
        #expect(registry.coverage.isEmpty)
    }

    @Test func aSessionThisHostOwnsIsNeverCovered() {
        var registry = HydrangeaStandbyRegistry()
        _ = registry.update(isStandby: true, localDeviceID: "owner", candidates: [
            .init(sessionID: Self.id, ownerDeviceID: "owner", ownerGeneration: 1, complete: true),
        ], lanes: HydrangeaLaneCoverageState(
            covered: [HydrangeaStandbyCoverage(
                sessionID: Self.id, ownerDeviceID: "owner", ownerGeneration: 1)],
            held: [Self.id]))
        #expect(registry.coverage.isEmpty)
    }

    // MARK: - On the node

    @Test func theNodePublishesCoverageOnlyAsTheStandbyAndFeedsItToTheElection() async throws {
        let clock = HydrangeaDrillVirtualClock(start: Self.epoch)
        let delegate = ScriptedConvergenceDelegate(candidates: [
            .init(sessionID: Self.id, ownerDeviceID: "owner", ownerGeneration: 1, complete: true),
        ])
        let standby = makeConvergenceTestNode(
            hostID: "standby", delegate: delegate, clock: clock.nodeClock)
        await standby.ensureConvergenceService()
        await standby.convergenceService?.refreshStandby()
        #expect(await standby.standbyCoverage.isEmpty)
        // The standby, with a complete mirror but no lane of the session yet: still nothing.
        await standby.setStandbyDevice("standby")
        #expect(await standby.standbyCoverage.isEmpty)

        // Its lane finished a reset: the convergence service publishes it.
        let laneReady = HydrangeaNodeConvergence(environment: HydrangeaNodeConvergenceEnvironment(
            clock: clock.nodeClock, delegate: delegate, fence: HydrangeaProjectMutationFence(),
            followablePins: { _ in nil }, applyFollowedPinObjects: { _, _ in nil },
            captureTargets: { [] }, capture: { _ in false }, localDeviceID: { "standby" },
            standbyDeviceID: { "standby" }, connectedPeerIDs: { [] }, coverageChanged: {},
            log: { _ in },
            laneCoverage: {
                HydrangeaLaneCoverageState(covered: [Self.coverage()], held: [Self.id])
            }))
        await laneReady.refreshStandby()
        #expect(await laneReady.standbyCoverage == [Self.coverage()])

        // An observer that sees the standby's card elects it, and knows the session is covered.
        let observer = makeConvergenceTestNode(
            hostID: "observer", delegate: ScriptedConvergenceDelegate(candidates: []),
            clock: clock.nodeClock)
        await observer.setStandbyDevice("standby")
        await observer.seedRunnerPresence([
            "owner": Self.card("owner"),
            "standby": Self.card("standby", covering: await laneReady.standbyCoverage),
        ])
        let evidence = await observer.standbyEvidence(for: Self.candidate(), local: Self.local)
        #expect(evidence.members.map(\.deviceID) == ["observer", "standby"])
        #expect(evidence.standbyCovered)
    }

    /// The acceptance test: on virtual time, a covering peer is an election member and the
    /// monitor takes the 3 s standby debounce, electing it; without coverage it is still waiting
    /// out the 45 s fallback at that point.
    @Test(arguments: [true, false])
    func aCoveringPeerIsElectedAfterTheStandbyDebounce(covered: Bool) async {
        let clock = HydrangeaDrillVirtualClock(start: Self.epoch)
        let candidate = Self.candidate()
        let evidence = HydrangeaStandbyEvidence.members(
            candidate: candidate, local: Self.local,
            peers: [.init(
                deviceID: "standby",
                presence: Self.card("standby", covering: covered ? [Self.coverage()] : []),
                fresh: true)],
            designatedStandby: "standby")
        let observation = HydrangeaResuscitationObservation(
            candidate: candidate, ownerConnected: false, standbyCovered: evidence.standbyCovered,
            eligibility: .eligible, members: evidence.members)
        let monitor = HydrangeaResuscitationMonitor(
            localDeviceID: "observer", clock: clock.nodeClock,
            policy: .init(automaticProjectIDs: ["p"]),
            environment: .init(observations: { [observation] }, probe: { _ in .hostAbsent }),
            restore: { candidate, _, _ in .claim(by: "observer", over: candidate.ownership) })

        await monitor.poll()
        clock.advance(by: .milliseconds(2999))
        await monitor.poll()
        guard case .debouncing? = await monitor.states[Self.id] else {
            Issue.record("expected debouncing, got \(String(describing: await monitor.states[Self.id]))")
            return
        }
        clock.advance(by: .milliseconds(1))
        await monitor.poll()
        let state = await monitor.states[Self.id]
        if covered {
            guard case .electing(let winner, _)? = state else {
                Issue.record("expected the standby to be elected, got \(String(describing: state))")
                return
            }
            #expect(winner == "standby")
        } else {
            guard case .debouncing? = state else {
                Issue.record("expected the 45 s fallback, got \(String(describing: state))")
                return
            }
        }
    }
}

/// A convergence delegate with a fixed standby candidate list and nothing to follow.
final class ScriptedConvergenceDelegate: HydrangeaConvergenceHostDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var scripted: [HydrangeaStandbyCandidate]
    private var projects: [HydrangeaConvergenceProject]
    let source: (any HydrangeaTreeChangeSource)?
    private(set) var lines: [String] = []

    init(
        candidates: [HydrangeaStandbyCandidate], projects: [HydrangeaConvergenceProject] = [],
        source: (any HydrangeaTreeChangeSource)? = nil
    ) {
        scripted = candidates
        self.projects = projects
        self.source = source
    }

    func convergenceProjects() async -> [HydrangeaConvergenceProject] {
        lock.withLock { projects }
    }

    func treeChangeSource() async -> (any HydrangeaTreeChangeSource)? { source }

    func standbyCandidates() async -> [HydrangeaStandbyCandidate] {
        lock.withLock { scripted }
    }

    func convergenceDidLog(_ line: String) async {
        lock.withLock { lines.append(line) }
    }
}

func makeConvergenceTestNode(
    hostID: String, delegate: any HydrangeaConvergenceHostDelegate, clock: HydrangeaNodeClock
) -> HydrangeaNode {
    var delegates = HydrangeaNode.Delegates(
        host: NodeTestHostDelegate(), durability: NodeTestEmptyDurabilityDataSource(),
        dispatch: nil)
    delegates.convergence = delegate
    var dependencies = HydrangeaNodeServerDependencies.live(
        hostObservation: delegates.hostObservation, hostControl: delegates.hostControl)
    dependencies.clock = clock
    dependencies.ownerDeviceIDProvider = HydrangeaOwnerDeviceIDProvider()
    dependencies.ownerDeviceIDProvider.install(hostID)
    return HydrangeaNode(
        uncheckedForTesting: HydrangeaNode.Configuration(
            hostName: hostID, selfKind: .mac,
            transports: TransportSelection(enabled: [], directPathEnabled: false),
            inboundPairingPolicy: .requireApproval,
            durabilityStoreRoot: FileManager.default.temporaryDirectory
                .appendingPathComponent("convergence-\(UUID().uuidString)", isDirectory: true),
            profile: .headless),
        delegates: delegates, serverDependencies: dependencies)
}
