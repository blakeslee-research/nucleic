import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaNode

/// The lease drills (C5 P9; hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §8.15): four scenarios of
/// the shared drill format, replayed on the lease fake mesh by `HydrangeaLeaseDrillRunner`. They
/// live in the corpus beside the others, but are not in `HydrangeaDrillScenarioLibrary.names`:
/// the node runner has no leases to play them on.
@Suite("Lease drills", .serialized, .timeLimit(.minutes(5)))
struct HydrangeaLeaseDrillTests {
    private typealias Library = HydrangeaDrillScenarioLibrary

    private func failures(_ report: HydrangeaDrillReport) -> [String] {
        report.results.filter { !$0.outcome.isPass }.map {
            "\(report.scenario) \($0.expectation.kind.rawValue)(\($0.expectation.outcome ?? "")): "
                + "\($0.outcome)"
        }
    }

    @Test(arguments: HydrangeaLeaseDrillLibrary.names)
    func theScenarioFileIsPinned(name: String) throws {
        let (file, canonical, scenario) = try Library.pin(Library.url(name))
        #expect(canonical == file)
        #expect(scenario.name == name)
        // Every lease outcome is the lease runner's own capability; safety stays on the model's.
        #expect(scenario.expectations.safety.allSatisfy { ($0.requires ?? []).isEmpty })
        #expect(scenario.expectations.liveness.allSatisfy {
            $0.requires == [HydrangeaLeaseDrillRunner.capability]
        })
    }

    @Test func theLeaseScenariosStayOutOfTheNodeRunnersLibrary() {
        #expect(Set(HydrangeaLeaseDrillLibrary.names).isDisjoint(with: Library.names))
    }

    @Test(arguments: HydrangeaLeaseDrillLibrary.names)
    func theDrillReplaysGreen(name: String) async throws {
        let report = try await HydrangeaLeaseDrillRunner.run(Library.load(name))
        let found = failures(report)
        let log = report.events.map { "\($0.at) \($0.role ?? "-") \($0.kind): \($0.detail)" }
        if !found.isEmpty { print("\(name) events:\n" + log.joined(separator: "\n")) }
        #expect(found.isEmpty, "\(found)\n\(log.joined(separator: "\n"))")
        #expect(report.safetyHolds)
        #expect(report.passed)
        #expect(report.endedBy == .completed)
        #expect(report.capabilities == [HydrangeaLeaseDrillRunner.capability])
        // I3: every event is marked with the drill.
        #expect(report.events.allSatisfy { $0.drillID == report.drillID })
    }
}
