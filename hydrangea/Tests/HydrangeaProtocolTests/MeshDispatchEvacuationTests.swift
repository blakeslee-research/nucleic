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

    @Test func lowBatteryGatesOnlyOnBattery() {
        let low = candidate("low", presence(power: .battery, bucket: .low))
        let critical = candidate("critical", presence(power: .battery, bucket: .critical))
        let medium = candidate("medium", presence(power: .battery, bucket: .medium))
        let charging = candidate("charging", presence(power: .ac, bucket: .low))
        let noPower = candidate("no-power", presence(bucket: .low))
        #expect(dispatched([low, critical, medium, charging, noPower]).sorted()
            == ["charging", "medium", "no-power"])
        #expect(refuges([low, critical]).isEmpty)
        #expect(Scorer.rebalanceTarget(
            current: presence(active: 8, max: 8), candidates: [low], project: project) == nil)
        #expect(Scorer.materializerMisses(
            candidates: [low], project: project, backend: nil, pin: nil)[0]
            .misses.contains(.lowBattery))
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

    @Test func anUnknownStrainIsNoInformation() {
        let future = candidate(
            "future", presence(strain: [HydrangeaHostStrain(rawValue: "cosmicRays")]))
        #expect(dispatched([future]) == ["future"])
    }

    // MARK: Refuge ranking (R6)

    @Test func everyHardFilter() {
        #expect(refuges([candidate("x", presence(), live: false)]).isEmpty)
        #expect(refuges([candidate("x", presence(), transfer: false)]).isEmpty)
        #expect(refuges([candidate("x", presence(holds: false))]).isEmpty)
        #expect(refuges([candidate("x", presence(accepts: false))]).isEmpty)
        #expect(refuges([candidate("x", presence(active: 2, max: 2))]).isEmpty)
        // The user's own pick waives mesh dispatch opt-out, and nothing else.
        #expect(refuges([candidate("x", presence(accepts: false))], explicit: "x") == ["x"])
        #expect(refuges(
            [candidate("x", presence(power: .battery, bucket: .low))], explicit: "x").isEmpty)
        // Capacity is soft only at Imminent.
        #expect(refuges([candidate("x", presence(active: 2, max: 2))], urgency: .imminent)
            == ["x"])
        #expect(refuges([candidate("x", presence(active: 2, max: 2))], urgency: .soon).isEmpty)
        #expect(Scorer.evacuationTargets(
            project: project, backend: .claudeCode, candidates: [candidate("x", presence())],
            excluding: ["x"]).isEmpty)
    }

    @Test func aBatteryRefugeIsNeverChosenWhileOneOnACQualifies() {
        let battery = candidate("a-battery", presence(power: .battery, bucket: .high))
        let ac = candidate("z-ac", presence(active: 6, power: .ac))
        let unknown = candidate("m-unknown", presence())
        let runner = candidate("r-runner", presence(active: 7, alwaysOn: true))
        #expect(refuges([battery, ac, unknown, runner]) == ["z-ac", "r-runner", "m-unknown",
                                                           "a-battery"])
    }

    @Test func thePreferenceOrder() {
        // 1. Preferred beats power.
        let preferredBattery = candidate("p", presence(power: .battery, bucket: .high))
        let ac = candidate("a", presence(power: .ac))
        #expect(refuges([preferredBattery, ac], preferred: ["p"]) == ["p", "a"])
        // 3. Shards beat failure domain and load.
        let holder = candidate("h", presence(active: 5, power: .ac), residency: .complete)
        let idle = candidate("i", presence(power: .ac))
        #expect(refuges([holder, idle]) == ["h", "i"])
        // 4. Outside the avoided domain beats load.
        let home = candidate("home", presence(power: .ac, domain: "home"))
        let away = candidate("away", presence(active: 5, power: .ac, domain: "office"))
        #expect(refuges([home, away], avoid: "HOME") == ["away", "home"])
        #expect(refuges([home, away]) == ["home", "away"])
        // 6. Host ID breaks ties.
        #expect(refuges([candidate("b", presence()), candidate("a", presence())]) == ["a", "b"])
    }

    @Test func plannedArrivalsSpreadMovesAcrossRefuges() {
        let a = candidate("a", presence(power: .ac))
        let b = candidate("b", presence(active: 1, power: .ac))
        var planned: [String: Int] = [:]
        var picks: [String] = []
        for _ in 0..<5 {
            let first = refuges([a, b], planned: planned)[0]
            picks.append(first)
            planned[first, default: 0] += 1
        }
        #expect(picks == ["a", "a", "b", "a", "b"])
    }
}
