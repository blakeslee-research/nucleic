import Foundation
import Testing

@testable import HydrangeaProtocol

/// The evacuation gates shared by dispatch, rebalance and refuge choice (AGENT_EVACUATION R8, R4's
/// advisory rows), and refuge ranking (R6).
@Suite struct MeshDispatchEvacuationTests {
    private typealias Scorer = MeshDispatchScorer

    private let project = ProjectDescriptor(
        projectID: ProjectID(rawValue: "p-local"), name: "demo",
        rootCommitSHA: "root-sha", normalizedRemote: "github.com/x/demo", defaultBranch: "main")

    private func presence(
        active: Int = 0, max: Int? = nil, accepts: Bool = true,
        holds: Bool = true, power: HydrangeaPowerSource? = nil,
        bucket: HydrangeaBatteryBucket? = nil, alwaysOn: Bool = false,
        strain: [HydrangeaHostStrain] = [], domain: String? = nil,
        departing: HydrangeaDeparture? = nil, drill: HydrangeaDrillID? = nil
    ) -> RunnerPresence {
        RunnerPresence(
            hostName: "host", kind: .mac, canRunAgents: true, acceptsMeshDispatch: accepts,
            activeSessionCount: active, maxConcurrent: max, backends: [.claudeCode],
            projects: holds
                ? [ProjectDescriptor(
                    projectID: ProjectID(rawValue: "p-remote"), name: "demo",
                    rootCommitSHA: "root-sha", normalizedRemote: nil, defaultBranch: "main")]
                : [],
            canCreateProjects: true, updatedAt: Date(timeIntervalSince1970: 0),
            powerSource: power, batteryBucket: bucket, alwaysOn: alwaysOn, hostStrain: strain,
            failureDomain: domain, drill: drill, departing: departing)
    }

    private func candidate(
        _ hostID: String, _ presence: RunnerPresence, live: Bool = true,
        transfer: Bool = true, residency: Scorer.ShardResidency = .unknown
    ) -> Scorer.Candidate {
        Scorer.Candidate(
            hostID: hostID, presence: presence, live: live, canAcknowledgeDispatch: true,
            canReceiveSessionTransfer: transfer, shardResidency: residency)
    }

    private static let departure = HydrangeaDeparture(
        reason: .userRequested, deadline: Date(timeIntervalSince1970: 60),
        evacuationID: HydrangeaEvacuationID(rawValue: "evac-1"))

    private func dispatched(_ candidates: [Scorer.Candidate]) -> [String] {
        Scorer.rank(
            candidates: candidates, project: project, backend: .claudeCode,
            cloneURL: "https://example.test/demo.git"
        ).map(\.hostID)
    }

    private func refuges(
        _ candidates: [Scorer.Candidate], preferred: [String] = [], explicit: String? = nil,
        avoid: String? = nil, planned: [String: Int] = [:],
        urgency: HydrangeaEvacuationUrgency = .explicit
    ) -> [String] {
        Scorer.evacuationTargets(
            project: project, backend: .claudeCode, candidates: candidates,
            preferred: preferred, explicitRefuge: explicit, avoidFailureDomain: avoid,
            plannedArrivals: planned, urgency: urgency
        ).map(\.hostID)
    }

    // MARK: Gates

    @Test func aPeerOlderThanB1RanksExactlyAsBefore() {
        let old = presence(active: 1)
        #expect(old.conditionFields == HydrangeaPresenceConditionFields())
        #expect(dispatched([candidate("old", old)]) == ["old"])
        let misses = Scorer.materializerMisses(
            candidates: [candidate("old", old)], project: project, backend: .claudeCode, pin: nil)
        #expect(!misses[0].misses.contains(.departing))
        #expect(!misses[0].misses.contains(.lowBattery))
        #expect(!misses[0].misses.contains(.hostStrained))
    }

    @Test func aDepartingHostGetsNoDispatchRebalanceOrRefuge() {
        let gone = candidate("gone", presence(departing: Self.departure))
        let ok = candidate("ok", presence(active: 4))
        #expect(dispatched([gone, ok]) == ["ok"])
        #expect(refuges([gone, ok]) == ["ok"])
        #expect(Scorer.rebalanceTarget(
            current: presence(active: 8, max: 8), candidates: [gone], project: project) == nil)
        // A simulated departure, on a card a drill marked, repels just the same (R19.2).
        let simulated = candidate(
            "sim", presence(departing: Self.departure, drill: HydrangeaDrillID(rawValue: "d")))
        #expect(dispatched([simulated]).isEmpty)
        #expect(Scorer.materializerMisses(
            candidates: [gone], project: project, backend: nil, pin: nil)[0]
            .misses.contains(.departing))
    }

    @Test(arguments: [
        HydrangeaHostStrain.lowPowerMode, .thermalSerious, .thermalCritical, .diskCriticallyLow,
    ])
    func eachStrainGatesDispatchRebalanceAndRefuge(strain: HydrangeaHostStrain) {
        let strained = candidate("strained", presence(strain: [strain]))
        #expect(dispatched([strained]).isEmpty)
        #expect(refuges([strained]).isEmpty)
        #expect(Scorer.rebalanceTarget(
            current: presence(active: 8, max: 8), candidates: [strained], project: project)
            == nil)
        #expect(Scorer.materializerMisses(
            candidates: [strained], project: project, backend: nil, pin: nil)[0]
            .misses.contains(.hostStrained))
    }

    // MARK: Refuge ranking (R6)

}
