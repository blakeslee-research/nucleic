import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaNode

private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

/// B6's per-session standby election: the scorer's filters and order, the elector's incumbency
/// and grace, the assignments the host reads, and the configuration that switches it.
@Suite struct HydrangeaStandbyElectionTests {
    private typealias Election = HydrangeaStandbyElection
    private static let projectUUID = UUID(uuidString: "B6B6B6B6-0000-4000-8000-000000000001")!
    private static let project = ProjectDescriptor(
        projectID: ProjectID(rawValue: "proj"), name: "Project", rootCommitSHA: "root",
        normalizedRemote: nil, defaultBranch: "main")
    private let session = HydrangeaStandbySession(
        sessionID: SessionID(rawValue: "chat-1"), projectID: "proj", projectUUID: projectUUID)

    private static func card(
        power: HydrangeaPowerSource? = .ac, alwaysOn: Bool = false, domain: String? = nil,
        project: Bool = true, key: Bool = true, active: Int = 0, kind: PeerKind = .mac,
        strain: [HydrangeaHostStrain] = [], coverage: [HydrangeaStandbyCoverage] = []
    ) -> RunnerPresence {
        RunnerPresence(
            hostName: "host", kind: kind, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: active, maxConcurrent: 8, backends: [.codex],
            projects: project ? [Self.project] : [], canCreateProjects: true, updatedAt: epoch,
            decryptableProjectKeyGenerations: key
                ? [HydrangeaDecryptableProjectKey(projectUUID: projectUUID, generation: 1)] : [],
            powerSource: power, alwaysOn: alwaysOn, hostStrain: strain, failureDomain: domain,
            standbyCoverage: coverage)
    }

    private func peer(
        _ id: String, _ card: RunnerPresence = card(), direct: Bool = true, rtt: Double? = nil
    ) -> Election.Peer {
        .init(deviceID: id, presence: card, directPath: direct, rttMilliseconds: rtt)
    }

    private func elect(
        _ peers: [Election.Peer], owner: RunnerPresence? = card(), incumbent: String? = nil,
        pin: String? = nil, setAside: Set<String> = []
    ) -> Election.Choice? {
        Election.elect(
            session: session, ownerDeviceID: "owner", ownerPresence: owner, peers: peers,
            incumbent: incumbent, pin: pin, setAside: setAside)
    }

    @Test func everyHardFilterKeepsAPeerOut() {
        let misses: [(Election.Peer, Election.Miss)] = [
            (peer("owner"), .owner),
            (peer("relay-only", direct: false), .noDirectPath),
            (peer("phone", Self.card(kind: .iphone)), .cannotOwnSessions),
            (peer("battery", Self.card(power: .battery)), .notOnSteadyPower),
            (peer("unknown-power", Self.card(power: nil)), .notOnSteadyPower),
            (peer("hot", Self.card(strain: [.lowPowerMode])), .strained),
            (peer("no-project", Self.card(project: false)), .projectNotHeld),
            (peer("no-key", Self.card(key: false)), .projectKeyNotHeld),
        ]
        for (candidate, miss) in misses {
            #expect(elect([candidate]) == nil, "\(candidate.deviceID)")
            #expect(Election.misses(
                candidate, session: session, ownerDeviceID: "owner",
                ownerProject: Self.project).contains(miss), "\(candidate.deviceID)")
        }
        #expect(elect([peer("aside")], setAside: ["aside"]) == nil)
        // Always on stands in for AC: a runner with no power reading qualifies.
        #expect(elect([peer("runner", Self.card(power: nil, alwaysOn: true))])?.deviceID == "runner")
    }

    @Test func anIncumbentKeepsTheRoleOverABetterPeer() {
        let peers = [peer("closer", rtt: 0.2), peer("incumbent", rtt: 4)]
        #expect(elect(peers, incumbent: "incumbent") == .init(deviceID: "incumbent", reason: .incumbent))
        // A peer already covering the session at this generation is an incumbent too.
        let coverage = [HydrangeaStandbyCoverage(
            sessionID: session.sessionID, ownerDeviceID: "owner", ownerGeneration: 1)]
        let covering = [peer("closer", rtt: 0.2), peer("covers", Self.card(coverage: coverage), rtt: 4)]
        #expect(elect(covering) == .init(deviceID: "covers", reason: .incumbent))
        // An incumbent that stopped qualifying loses the role.
        #expect(elect([peer("closer", rtt: 0.2), peer("incumbent", direct: false)],
                      incumbent: "incumbent")?.deviceID == "closer")
    }

    @Test func theRankingPrefersAnotherDomainThenRTTThenAlwaysOnThenLoadThenID() {
        let owner = Self.card(domain: "home")
        #expect(elect([peer("a-same", Self.card(domain: "home"), rtt: 0.1),
                       peer("b-away", Self.card(domain: "office"), rtt: 9)],
                      owner: owner)?.deviceID == "b-away")
        #expect(elect([peer("a-far", rtt: 3), peer("b-near", rtt: 0.4)])?.deviceID == "b-near")
        #expect(elect([peer("a-unmeasured"), peer("b-measured", rtt: 30)])?.deviceID == "b-measured")
        #expect(elect([peer("a-ac"), peer("b-always", Self.card(alwaysOn: true))])?.deviceID
            == "b-always")
        #expect(elect([peer("a-busy", Self.card(active: 6)), peer("b-idle")])?.deviceID == "b-idle")
        #expect(elect([peer("b"), peer("a")]) == .init(deviceID: "a", reason: .ranked))
    }

    @Test func theElectorSetsASilentStandbyAsideAfterTheGraceAndTriesTheNext() {
        var elector = HydrangeaStandbyElector()
        var inputs = HydrangeaStandbyElectionInputs(
            policy: .init(coverageGraceSeconds: 120, setAsideSeconds: 600),
            localDeviceID: "owner", ownerPresence: Self.card(), pin: nil,
            peers: [peer("a"), peer("b")])
        #expect(elector.run(sessions: [session], inputs: inputs, now: epoch)[session.sessionID] == "a")
        // b would rank first now, but a is the incumbent while its grace runs.
        inputs.peers = [peer("a", rtt: 9), peer("b", rtt: 1)]
        #expect(elector.run(sessions: [session], inputs: inputs, now: epoch + 119)[session.sessionID] == "a")
        #expect(elector.run(sessions: [session], inputs: inputs, now: epoch + 120)[session.sessionID] == "b")
        #expect(elector.setAsideCount == 1)
        // b covers in time and stays; a comes back after its 600 s aside, but b is the incumbent.
        let coverage = [HydrangeaStandbyCoverage(
            sessionID: session.sessionID, ownerDeviceID: "owner", ownerGeneration: 1)]
        inputs.peers = [peer("a", rtt: 0.1), peer("b", Self.card(coverage: coverage), rtt: 1)]
        #expect(elector.run(sessions: [session], inputs: inputs, now: epoch + 900)[session.sessionID] == "b")
        #expect(elector.setAsideCount == 1)
    }

}

/// B9 W4, the election tie-break: among peers the scorer cannot tell apart, the one already
/// mirroring the session is elected, then the lower device ID, whatever order the peers come in
/// and on every pass; a better-ranked peer, the pin and the incumbent still win.
/// Canary 1036b (octopus, CAAF084B to atlas, every 12 min 02 s): a standby's reset is a listing
/// part or two, then tens of MB of chunk frames over a slow link; the owner's lanes report each
/// frame leaving, and the elector keeps the standby through every grace while they do.
/// Canary 1037 (CAAF084B to atlas, at the 120 s grace): the 36-frame reset was acked about a
/// minute before the grace ran out, atlas's coverage had not reached the owner yet, and the
/// elector set it aside for one pass, naming nobody; atlas stopped the lane as unwanted and the
/// re-election reset it all again. Now an acked reset earns `coverageSettleSeconds` from the ack,
/// and a peer that worked is never replaced by nobody.
/// Canary 1039 (host, CAAF084B to atlas, 15:43-16:54): atlas worked, never covered, and no other
/// peer qualified, so the owner kept it; but every 120 s grace also logged a full `set aside ...
/// held out 600 s` line and counted another set-aside (36 lines, "35 set-asides overridden"),
/// and no line said what the owner held of atlas's card. Now the set-aside is logged once, the
/// keep line alone repeats (every 10 minutes), and both say what the peer's card holds.
