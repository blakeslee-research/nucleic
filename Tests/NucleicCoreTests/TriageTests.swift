import Foundation
import Testing

@testable import NucleicCore

@Suite("Triage heuristics")
struct TriageTests {
    private func input(_ id: String, _ text: String) -> TriageInput {
        TriageInput(id: TodoID(rawValue: id), text: text)
    }

    @Test func extremeUrgencyPinsToTopRegardlessOfImpact() {
        let items = [
            input("a", "add a dark mode toggle to settings"),                       // low impact
            input("b", "refactor the auth architecture for scale and reliability"), // high impact
            input("c", "users hit a crash on launch, data loss reported"),          // critical
        ]
        let triaged = HeuristicTriage.triage(items)
        // The crash/data-loss idea pins to the very top even though (b) has the most
        // impact words — extreme urgency always wins.
        #expect(triaged.first?.id == TodoID(rawValue: "c"))
        #expect(triaged.first?.level == .critical)
        // Every idea gets exactly one verdict, ranked contiguously from the top.
        #expect(Set(triaged.map(\.id)) == Set(items.map(\.id)))
        #expect(triaged.map(\.rank) == [0, 1, 2])
    }

}
