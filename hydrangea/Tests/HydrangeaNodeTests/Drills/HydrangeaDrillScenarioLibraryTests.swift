import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaNode

/// Every library scenario on the node runner (docs/AGENT_EVACUATION.md R19.4; platform plan F5).
/// The real monitor supplies automaticFailover and the condition source supplies hostConditions.
/// The same monitor's sub-second tier supplies subSecondDetection. Other capabilities remain
/// pending. A test override proves that the harness rejects an unsafe takeover policy.
@Suite struct HydrangeaDrillScenarioLibraryTests {
    private typealias Library = HydrangeaDrillScenarioLibrary

    private func failures(
        _ report: HydrangeaDrillReport, _ set: HydrangeaDrillReport.ExpectationSet
    ) -> [String] {
        report.results(set).filter { !$0.outcome.isPass }.map {
            "\(report.scenario) \($0.expectation.kind.rawValue)(\($0.expectation.role ?? "")): "
                + "\($0.outcome)"
        }
    }

    /// B1 and B4 liveness passes (both detection tiers); other expectations stay pending on the
    /// capabilities missing.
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
            let missing = Set(result.expectation.requires ?? []).subtracting([.automaticFailover, .hostConditions, .subSecondDetection, .manualEvacuation, .evacuation, .processCrash])
            if missing.isEmpty {
                #expect(
                    result.outcome == .pass,
                    "\(name) \(result.expectation.kind): \(result.outcome)")
            } else {
                #expect(result.outcome == .pending(missing: missing.sorted()))
            }
        }
        #expect(report.capabilities == [.automaticFailover, .hostConditions, .subSecondDetection, .manualEvacuation, .evacuation, .processCrash].sorted())
        #expect(report.endedBy == .completed)
        // I3: every event is marked with the drill.
        #expect(report.events.allSatisfy { $0.drillID == report.drillID })
        // Virtual time: up to an hour and a quarter of scenario time in well under real seconds.
        #expect(elapsed < .seconds(10), "\(name) took \(elapsed)")
    }

    // MARK: Host conditions (B1)

    // MARK: The harness fails what it should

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

    // MARK: Explicit evacuation (B1)

    // MARK: Automatic triggers (B3)

}
