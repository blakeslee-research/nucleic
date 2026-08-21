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

    @Test("A project more than an hour fresher overtakes the one above it")
    func clearingTheGapPromotes() {
        let projects = [project("alpha"), project("bravo")]
        let activity = ["local-alpha": ago(5), "local-bravo": ago(66)]
        let order = SidebarProjectOrder.promoting(
            projects, activity: activity, order: ["local-bravo", "local-alpha"], now: now)
        #expect(order == ["local-alpha", "local-bravo"])
    }

    @Test("Exactly the gap is not enough — it has to be more")
    func theGapIsExclusive() {
        let projects = [project("alpha"), project("bravo")]
        let activity = [
            "local-alpha": now,
            "local-bravo": now.addingTimeInterval(-SidebarProjectOrder.promotionGap),
        ]
        let order = SidebarProjectOrder.promoting(
            projects, activity: activity, order: ["local-bravo", "local-alpha"], now: now)
        #expect(order == ["local-bravo", "local-alpha"])
    }

    @Test("One promotion cascades past every row it clears")
    func promotionCascades() {
        let projects = [project("alpha"), project("bravo"), project("charlie"), project("delta")]
        let activity = [
            "local-bravo": ago(200), "local-charlie": ago(190), "local-delta": ago(180),
            "local-alpha": ago(2),
        ]
        let order = SidebarProjectOrder.promoting(
            projects, activity: activity,
            order: ["local-bravo", "local-charlie", "local-delta", "local-alpha"], now: now)
        #expect(order == ["local-alpha", "local-bravo", "local-charlie", "local-delta"])
    }

    @Test("Promoting is idempotent — the order settles instead of oscillating")
    func promotingIsIdempotent() {
        let projects = [project("alpha"), project("bravo"), project("charlie")]
        let activity = ["local-alpha": ago(400), "local-bravo": ago(3), "local-charlie": ago(70)]
        let once = SidebarProjectOrder.promoting(
            projects, activity: activity,
            order: ["local-alpha", "local-bravo", "local-charlie"], now: now)
        let twice = SidebarProjectOrder.promoting(
            projects, activity: activity, order: once, now: now)
        #expect(once == twice)
        #expect(once == ["local-bravo", "local-charlie", "local-alpha"])
    }

    @Test("A stale project sinks below the ones that have passed it")
    func staleProjectsSink() {
        let projects = [project("alpha"), project("bravo"), project("charlie")]
        // alpha leads the stored order but is a day cold; the other two are live.
        let activity = ["local-alpha": ago(1_500), "local-bravo": ago(4), "local-charlie": ago(9)]
        let order = SidebarProjectOrder.promoting(
            projects, activity: activity,
            order: ["local-alpha", "local-bravo", "local-charlie"], now: now)
        // bravo and charlie are within the gap of each other, so they keep their stored order.
        #expect(order == ["local-bravo", "local-charlie", "local-alpha"])
    }

    // MARK: - The quiet tail

    @Test("Quiet and never-used projects form an alphabetical tail")
    func quietProjectsSortAlphabetically() {
        let projects = [project("yankee"), project("alpha"), project("mike"), project("bravo")]
        let activity = [
            "local-yankee": ago(10),
            // Older than the quiet window.
            "local-mike": now.addingTimeInterval(-SidebarProjectOrder.quietWindow - 60),
            "local-bravo": ago(20),
            // alpha has no chats at all, so no entry here.
        ]
        let names = arranged(projects, activity, ["local-yankee", "local-bravo"])
        #expect(names == ["yankee", "bravo", "alpha", "mike"])
    }

    @Test("The tail ignores a stored position — it is always alphabetical")
    func theTailIsNotSticky() {
        let projects = [project("alpha"), project("bravo")]
        let names = arranged(projects, [:], ["local-bravo", "local-alpha"])
        #expect(names == ["alpha", "bravo"])
    }

    @Test("A quiet project that wakes up joins the head by recency")
    func wakingUpLeavesTheTail() {
        let projects = [project("alpha"), project("bravo"), project("charlie")]
        let activity = ["local-bravo": ago(30), "local-charlie": ago(90)]
        // alpha was in the tail, so the stored order has never heard of it. One message later
        // it's the freshest thing there is, and belongs at the top rather than appended.
        let woken = activity.merging(["local-alpha": ago(1)]) { _, new in new }
        let names = arranged(projects, woken, ["local-bravo", "local-charlie"])
        #expect(names == ["alpha", "bravo", "charlie"])
    }

    @Test("The stored baseline covers only the head, never the tail")
    func theTailIsNotStored() {
        let projects = [project("alpha"), project("bravo"), project("charlie")]
        // Only bravo is live; alpha is long cold and charlie has no chats at all.
        let activity = [
            "local-alpha": now.addingTimeInterval(-SidebarProjectOrder.quietWindow - 60),
            "local-bravo": ago(8),
        ]
        let order = SidebarProjectOrder.promoting(
            projects, activity: activity, order: ["local-bravo"], now: now)
        // Recording the tail here would pin alpha and charlie to the bottom of the *head* on the
        // day they woke up, instead of letting them land by recency.
        #expect(order == ["local-bravo"])
    }

    // MARK: - Degrading on a stale or missing baseline

    @Test("A baseline survives a refresh that runs before any chats have loaded")
    func launchingWithNoActivityKeepsTheStoredOrder() {
        let projects = [project("alpha"), project("bravo"), project("charlie")]
        let stored = ["local-charlie", "local-alpha", "local-bravo"]
        // The sidebar draws before summaries finish hydrating, so a refresh can land with the
        // projects known and not one timestamp among them. Flattening the order here would throw
        // away what was persisted a moment before the data needed to rebuild it arrived.
        let order = SidebarProjectOrder.promoting(
            projects, activity: [:], order: stored, now: now)
        #expect(order == stored)
    }

    @Test("An empty baseline falls back to strict recency, tail alphabetical")
    func emptyOrderFallsBackToRecency() {
        let projects = [project("alpha"), project("bravo"), project("charlie"), project("delta")]
        let activity = ["local-alpha": ago(50), "local-bravo": ago(5), "local-charlie": ago(500)]
        let names = arranged(projects, activity, [])
        #expect(names == ["bravo", "alpha", "charlie", "delta"])
    }

    @Test("Entries naming a project that's gone are skipped")
    func staleRowIDsAreIgnored() {
        let projects = [project("alpha"), project("bravo")]
        let activity = ["local-alpha": ago(10), "local-bravo": ago(20)]
        let names = arranged(
            projects, activity, ["local-deleted", "local-bravo", "peer1-gone", "local-alpha"])
        #expect(names == ["bravo", "alpha"])
    }

    @Test("A peer's project keeps its own slot, keyed by origin")
    func remoteProjectsAreKeyedByOrigin() {
        // Same name, same ProjectID, two origins — the rowID qualifier is what keeps them apart.
        let projects = [project("shared"), project("shared", host: "peer1")]
        let activity = ["local-shared": ago(300), "peer1-shared": ago(4)]
        let order = SidebarProjectOrder.promoting(
            projects, activity: activity, order: ["local-shared", "peer1-shared"], now: now)
        #expect(order == ["peer1-shared", "local-shared"])
    }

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
