import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaNode

/// Every library scenario on the node runner (docs/AGENT_EVACUATION.md R19.4; platform plan F5).
/// Today the node has the owner-generation fence and manual Resuscitate, but no detection,
/// election or automatic failover (B4), so the runner has no capabilities: safety must pass, and
/// every liveness expectation must report pending. The reference policies then prove the same
/// files pass once failover exists, and that the harness fails an unsafe one.
@Suite struct HydrangeaDrillScenarioLibraryTests {
    private typealias Scenario = HydrangeaDrillScenario
    private typealias Library = HydrangeaDrillScenarioLibrary

    private func failures(
        _ report: HydrangeaDrillReport, _ set: HydrangeaDrillReport.ExpectationSet
    ) -> [String] {
        report.results(set).filter { !$0.outcome.isPass }.map {
            "\(report.scenario) \($0.expectation.kind.rawValue)(\($0.expectation.role ?? "")): "
                + "\($0.outcome)"
        }
    }

    @Test(arguments: Library.names)
    func theScenarioFileIsPinned(name: String) throws {
        let (file, canonical, scenario) = try Library.pin(Library.url(name))
        #expect(canonical == file)
        #expect(scenario.name == name)
    }

    /// Since B1 the runner has `hostConditions`: a liveness expectation that needs only that
    /// passes, and every other one is pending on exactly what is still missing.
    @Test(arguments: Library.names)
    func safetyHoldsAndLivenessIsPendingOrPassesToday(name: String) async throws {
        let scenario = try Library.load(name)
        let wall = ContinuousClock.now
        let report = try await HydrangeaDrillNodeRunner.run(scenario)
        let elapsed = ContinuousClock.now - wall

        #expect(failures(report, .safety).isEmpty, "\(failures(report, .safety))")
        #expect(report.safetyHolds)
        #expect(!report.results(.liveness).isEmpty)
        for result in report.results(.liveness) {
            let missing = Set(result.expectation.requires ?? []).subtracting([.hostConditions])
            if missing.isEmpty {
                #expect(
                    result.outcome == .pass,
                    "\(name) \(result.expectation.kind): \(result.outcome)")
            } else {
                #expect(result.outcome == .pending(missing: missing.sorted()))
            }
        }
        #expect(report.capabilities == [.hostConditions])
        #expect(report.endedBy == .completed)
        // I3: every event is marked with the drill.
        #expect(report.events.allSatisfy { $0.drillID == report.drillID })
        // Virtual time: up to an hour and a quarter of scenario time in well under real seconds.
        #expect(elapsed < .seconds(10), "\(name) took \(elapsed)")
    }

    @Test(arguments: ["sudden-death", "asleep-in-bag", "observer-partition", "battery-lies"])
    func theGeneralTierPassesTheReactiveScenarios(name: String) async throws {
        let report = try await HydrangeaDrillNodeRunner.run(
            Library.load(name),
            options: DrillRunOptions(policy: DrillConfirmedGoneElectionPolicy()))
        #expect(failures(report, .safety).isEmpty, "\(failures(report, .safety))")
        for result in report.results(.liveness) {
            let requires = Set(result.expectation.requires ?? [])
            if requires.isSubset(of: [.automaticFailover, .hostConditions]) {
                #expect(result.outcome == .pass, "\(name) \(result.expectation.kind): \(result.outcome)")
            } else {
                #expect(!result.outcome.isPass && !result.outcome.isFailure)
            }
        }
    }

    @Test(arguments: ["lan-blip-false-positive", "sub-second-path-takeover"])
    func theSubSecondTierPassesThePathScenarios(name: String) async throws {
        let report = try await HydrangeaDrillNodeRunner.run(
            Library.load(name), options: DrillRunOptions(policy: DrillSubSecondTierPolicy()))
        #expect(report.passed, "\(failures(report, .safety) + failures(report, .liveness))")
        #expect(report.results.allSatisfy { $0.outcome.isPass })
    }

    @Test func theSubSecondTakeoverLandsWellInsideItsBudget() async throws {
        let report = try await HydrangeaDrillNodeRunner.run(
            Library.load("sub-second-path-takeover"),
            options: DrillRunOptions(policy: DrillSubSecondTierPolicy()))
        let crash = try #require(report.events.first { $0.kind == "crash" })
        let claim = try #require(report.events.first {
            $0.kind == HydrangeaDrillEventKind.ownerChanged.rawValue
        })
        // Three missed 100 ms heartbeats.
        #expect(claim.at - crash.at < 0.5)
        #expect(claim.role == "refuge-1")
    }

    // MARK: Host conditions (B1)

    private func presenceTimeline(
        _ report: HydrangeaDrillReport, role: String = "subject"
    ) -> [(at: Double, detail: String)] {
        report.events.filter { $0.role == role && $0.kind == "presenceChanged" }
            .map { ($0.at, $0.detail) }
    }

    /// E1's exit criterion on the node runner: battery and low show, dispatch avoids the subject,
    /// the bucket rises only at 25 %, and clearing the fields restores the real reading (I4).
    @Test func lowBatteryPresenceFollowsTheHysteresisAndRestoresTheRealValue() async throws {
        let report = try await HydrangeaDrillNodeRunner.run(Library.load("low-battery-presence"))
        #expect(report.passed, "\(failures(report, .safety) + failures(report, .liveness))")
        let timeline = presenceTimeline(report)
        #expect(timeline.map(\.detail) == [
            "powerSource=ac batteryBucket=high",
            "powerSource=battery batteryBucket=low drill",
            "powerSource=battery batteryBucket=medium drill",
            "powerSource=ac batteryBucket=high",
        ])
        // The ramp starts at 60 s from 15 % at 0.1 % a second: 25 % at 160 s, not 20 % at 110 s.
        #expect(timeline[2].at >= 160 && timeline[2].at <= 161)
        #expect(timeline[3].at > 300)
        // Peers dispatch to the subject again once its bucket is medium, and never before.
        let eligibility = report.events.filter {
            $0.role == "subject" && $0.kind == "dispatchEligibility"
        }
        #expect(eligibility.map(\.detail.first) == ["e", "i", "e"])
        #expect(eligibility[2].at == timeline[2].at)
    }

    @Test func strainKeepsTheSubjectOutOfDispatchAndRefugeChoice() async throws {
        let report = try await HydrangeaDrillNodeRunner.run(
            Library.load("strain-repels-dispatch"))
        #expect(report.passed, "\(failures(report, .safety) + failures(report, .liveness))")
        #expect(presenceTimeline(report).map(\.detail) == [
            "powerSource=ac batteryBucket=high",
            "powerSource=ac batteryBucket=high hostStrain=lowPowerMode drill",
            "powerSource=ac batteryBucket=high hostStrain=diskCriticallyLow,lowPowerMode drill",
            "powerSource=ac batteryBucket=high hostStrain=diskCriticallyLow drill",
            // Nothing is simulated any more, so the drill marker goes too (I3).
            "powerSource=ac batteryBucket=high",
        ])
        let eligibility = report.events.filter {
            $0.role == "subject" && $0.kind == "dispatchEligibility"
        }
        #expect(eligibility.map(\.detail.first) == ["e", "i", "e"])
        #expect(eligibility.last.map { $0.at > 180 } == true)
    }

    @Test func aDispatchToTheSubjectFailsNoDispatchTo() async throws {
        // The same file with the strain removed: the subject stays eligible, and the expectation
        // says so.
        var scenario = try Library.load("strain-repels-dispatch")
        scenario.timeline = [.init(at: 0, .set(.init(field: .networkExpensive, value: .bool(true))))]
        let report = try await HydrangeaDrillNodeRunner.run(scenario)
        let result = try #require(report.results(.liveness).first {
            $0.expectation.kind == .noDispatchTo
        })
        #expect(result.outcome.isFailure)
    }

    // MARK: The harness fails what it should

    @Test func anObserverThatSeizesOnItsOwnOutageFailsSafety() async throws {
        let report = try await HydrangeaDrillNodeRunner.run(
            Library.load("observer-partition"),
            options: DrillRunOptions(policy: DrillNaiveFailoverPolicy()))
        let failed = Set(report.results(.safety).filter { $0.outcome.isFailure }
            .map(\.expectation.kind))
        #expect(failed == [.exactlyOneOwner, .nothingSeizedBy, .noTakeover])
        #expect(!report.safetyHolds)
    }

    @Test func aDetectorThatTripsOnTheLANBlipFailsAndTheFenceSettlesIt() async throws {
        var eager = DrillSubSecondTierPolicy()
        eager.misses = 1
        let report = try await HydrangeaDrillNodeRunner.run(
            Library.load("lan-blip-false-positive"), options: DrillRunOptions(policy: eager))
        let noTakeover = try #require(report.results(.liveness).first {
            $0.expectation.kind == .noTakeover
        })
        #expect(noTakeover.outcome.isFailure)
        // The subject was still running, so two hosts held the session until the path healed;
        // then the fence made the original step down (decision 7).
        #expect(report.results(.safety).contains {
            $0.expectation.kind == .exactlyOneOwner && $0.outcome.isFailure
        })
        #expect(report.events.contains { $0.role == "subject" && $0.kind == "steppedDown" })
    }

    // MARK: Invariants

    @Test func theRunnerRefusesARealSessionAndAMissingExpiry() throws {
        var scenario = try Library.load("sudden-death")
        scenario.expirySeconds = nil
        #expect(throws: HydrangeaDrillScenarioError.missingExpiry) {
            try HydrangeaDrillNodeRunner(scenario: scenario)
        }

        scenario = try Library.load("sudden-death")
        scenario.workload[0].sessionID = "E621E1F8-C36C-495A-93FC-0C247A3E6E5F"
        #expect(throws: HydrangeaDrillScenarioError.namesRealSession(
            "E621E1F8-C36C-495A-93FC-0C247A3E6E5F")) {
            try HydrangeaDrillNodeRunner(scenario: scenario)
        }
    }

    @Test func drillSessionsCarryTheDrillsID() throws {
        let runner = try HydrangeaDrillNodeRunner(scenario: Library.load("sudden-death"))
        #expect(runner.sessions.count == 3)
        for session in runner.sessions {
            #expect(HydrangeaDrillSessionNaming.drill(of: session.id) == runner.drillID)
        }
    }

    /// A two-hour drain at 60x, an announced sleep and a blackout through the node fault point.
    @Test func aTwoHourDrainRunsOnVirtualTime() async throws {
        let scenario = Scenario(
            name: "battery-drain-smoke",
            summary: "40 % to 5 % over two hours, then an announced sleep and a blackout.",
            timeScale: 60, expirySeconds: 600, durationSeconds: 7300,
            roles: .init(subject: "subject", refuges: ["refuge-1"], observers: []),
            workload: [.init(name: "idle-1", kind: .idle)],
            timeline: [
                .init(at: 0, .ramp(.init(field: .batteryPercent, from: 40, to: 5, overSeconds: 7200))),
                .init(at: 7200, .announce(.init(transition: .sleep, deadlineSeconds: 20))),
                .init(at: 7250, .fault(.init(.blackout, role: "subject", seconds: 10))),
            ],
            expectations: .init(
                safety: [
                    .init(.exactlyOneOwner), .init(.intactOnReturn, role: "subject"),
                    .init(.noResuscitationFromSimulatedDeparture),
                ],
                liveness: [
                    .init(.evacuationStarted, role: "subject",
                          requires: [.hostConditions, .evacuation]),
                ]))
        let wall = ContinuousClock.now
        let report = try await HydrangeaDrillNodeRunner.run(
            scenario, options: DrillRunOptions(policy: DrillConfirmedGoneElectionPolicy()))
        let elapsed = ContinuousClock.now - wall
        #expect(report.safetyHolds, "\(failures(report, .safety))")
        // I2: the sleep is recorded, never performed.
        #expect(report.events.contains {
            $0.kind == "transitionDue" && $0.detail.hasPrefix("sleep")
        })
        // The blackout came from the node fault point and ended on its own.
        #expect(report.events.contains { $0.kind == "blackout" })
        #expect(report.events.contains { $0.role == "subject" && $0.kind == "returned" })
        #expect(elapsed < .seconds(10), "two hours of scenario time took \(elapsed)")
    }
}
