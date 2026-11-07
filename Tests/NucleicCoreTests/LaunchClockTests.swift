import XCTest
@testable import NucleicCore

private final class Emitted: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [(category: String, message: String)] = []
    func append(_ category: String, _ message: String) {
        lock.withLock { storage.append((category, message)) }
    }
    var all: [(category: String, message: String)] { lock.withLock { storage } }
}

final class LaunchClockTests: XCTestCase {
    private let launch = Date(timeIntervalSince1970: 1_000_000)

    private func makeClock() -> (LaunchClock, Emitted) {
        let emitted = Emitted()
        let clock = LaunchClock(launchedAt: launch, emit: { emitted.append($0, $1) })
        return (clock, emitted)
    }

    func testMillisecondsAreMeasuredFromLaunchAndNeverNegative() {
        let (clock, _) = makeClock()
        XCTAssertEqual(clock.milliseconds(at: launch.addingTimeInterval(8.4567)), 8457)
        XCTAssertEqual(clock.milliseconds(at: launch), 0)
        XCTAssertEqual(clock.milliseconds(at: launch.addingTimeInterval(-5)), 0)
    }

    func testTheDurabilityMilestoneIsOneLineInTheDurabilityCategory() {
        let (clock, emitted) = makeClock()
        XCTAssertTrue(clock.noteOnce(.durabilityStarted, at: launch.addingTimeInterval(6.2)))
        XCTAssertEqual(emitted.all.count, 1)
        XCTAssertEqual(emitted.all.first?.category, "durability")
        XCTAssertEqual(
            emitted.all.first?.message, "Hydrangea durability started in 6200 ms since launch")
    }

    func testTheMeshMilestoneIsOneLineInTheMeshCategory() {
        let (clock, emitted) = makeClock()
        XCTAssertTrue(clock.noteOnce(.meshStarted, at: launch.addingTimeInterval(9.05)))
        XCTAssertEqual(emitted.all.first?.category, "mesh")
        XCTAssertEqual(emitted.all.first?.message, "mesh started in 9050 ms since launch")
    }

    func testEachMilestoneIsLoggedOncePerProcess() {
        let (clock, emitted) = makeClock()
        XCTAssertTrue(clock.noteOnce(.meshStarted, at: launch.addingTimeInterval(9)))
        XCTAssertFalse(clock.noteOnce(.meshStarted, at: launch.addingTimeInterval(40)))
        // A restart of the mesh later (transport change, wake) does not re-report.
        XCTAssertFalse(clock.noteOnce(.meshStarted, at: launch.addingTimeInterval(4_000)))
        // The other milestone is independent.
        XCTAssertTrue(clock.noteOnce(.durabilityStarted, at: launch.addingTimeInterval(7)))
        XCTAssertEqual(emitted.all.map(\.category), ["mesh", "durability"])
    }

    func testTheLinesCarryNoRedactableInterpolationOfTheMilestoneNames() {
        // The soak greps these exact prefixes.
        for milestone in LaunchClock.Milestone.allCases {
            let line = milestone.line(milliseconds: 1)
            XCTAssertTrue(
                line == "Hydrangea durability started in 1 ms since launch"
                    || line == "mesh started in 1 ms since launch")
        }
    }

    func testTheProcessStartDateIsInThePastWhereThePlatformReportsIt() {
        guard let start = LaunchClock.processStartDate() else { return }  // Linux has none
        XCTAssertLessThanOrEqual(start, Date())
        XCTAssertGreaterThan(start, Date().addingTimeInterval(-86_400 * 365))
    }
}
