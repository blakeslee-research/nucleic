import Foundation
import Testing

@testable import NucleicCore

/// The Sessions tab's sticky activity order. The property that matters most is the *negative*
/// one: two projects you're switching between must never trade places, however many times you
/// go back and forth. Everything else here exists so that stickiness doesn't also mean "stale".
@Suite("Sidebar project order")
struct SidebarProjectOrderTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func project(_ name: String, host: String? = nil) -> ProjectSummary {
        ProjectSummary(id: ProjectID(rawValue: name), name: name, hostID: host)
    }

    /// Minutes before `now`, which is how every fixture below dates its activity.
    private func ago(_ minutes: Double) -> Date { now.addingTimeInterval(-minutes * 60) }

    private func arranged(
        _ projects: [ProjectSummary], _ activity: [String: Date], _ order: [String]
    ) -> [String] {
        SidebarProjectOrder.arrange(projects, activity: activity, order: order, now: now)
            .map(\.name)
    }

    // MARK: - Stickiness

    @Test("Alternating between two live projects never re-sorts them")
    func alternatingProjectsHoldTheirPlaces() {
        let projects = [project("alpha"), project("bravo")]
        var order = ["local-bravo", "local-alpha"]
        // bravo is on top to begin with. Now type in one, then the other, then back again —
        // each exchange leaves the two within the gap of each other, so nothing may move.
        for (a, b) in [(5.0, 1.0), (1.0, 5.0), (2.0, 30.0), (30.0, 2.0)] {
            let activity = ["local-alpha": ago(a), "local-bravo": ago(b)]
            order = SidebarProjectOrder.promoting(
                projects, activity: activity, order: order, now: now)
            #expect(order == ["local-bravo", "local-alpha"])
        }
    }

    // MARK: - The quiet tail

    // MARK: - Degrading on a stale or missing baseline

    @Test("Arranging by a baseline never adds or drops a project")
    func everyProjectSurvivesTheFold() {
        let projects = (1...12).map { project("p\($0)") }
        // Every third project is left with no activity at all, so the tail is exercised too.
        var activity: [String: Date] = [:]
        for (index, project) in projects.enumerated() where !index.isMultiple(of: 3) {
            activity[project.rowID] = ago(Double(index) * 45)
        }
        let names = arranged(projects, activity, ["local-p5", "local-p2", "local-nope"])
        #expect(Set(names) == Set(projects.map(\.name)))
        #expect(names.count == projects.count)
    }
}
