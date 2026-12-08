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

    // MARK: - The registry: membership, not freshness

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
