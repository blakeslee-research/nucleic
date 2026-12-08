import Foundation
import XCTest

@testable import HydrangeaWorkspacesMDM
import HydrangeaWorkspaces

final class MDMCommandQueueTests: XCTestCase {
    private func idle(_ udid: String = "DEV") -> MDMCommandStatusReport {
        MDMCommandStatusReport(status: "Idle", commandUUID: nil, udid: udid)
    }
    private func ack(_ uuid: String, _ udid: String = "DEV") -> MDMCommandStatusReport {
        MDMCommandStatusReport(status: "Acknowledged", commandUUID: uuid, udid: udid)
    }

    func testDrainDeliversCommandsOneByOneInOrder() async throws {
        let q = MDMCommandQueue()
        await q.enqueue([
            MDMCommand.installProfile(Data("a".utf8), uuid: "A"),
            MDMCommand.installProfile(Data("b".utf8), uuid: "B"),
        ])

        // Initial Idle → first command.
        let first = await q.next(afterReport: idle())
        XCTAssertEqual(first?.uuid, "A")
        // Before ack, the queue must NOT advance even on another poll — it re-offers the in-flight.
        let stillFirst = await q.next(afterReport:
            MDMCommandStatusReport(status: "NotNow", commandUUID: "A", udid: "DEV"))
        XCTAssertEqual(stillFirst?.uuid, "A")
        // Ack A → B.
        let second = await q.next(afterReport: ack("A"))
        XCTAssertEqual(second?.uuid, "B")
        // Ack B → empty (queue drained).
        let none = await q.next(afterReport: ack("B"))
        XCTAssertNil(none)

        let drained = await q.isDrained
        let acked = await q.acknowledgedCount
        XCTAssertTrue(drained)
        XCTAssertEqual(acked, 2)
    }

    func testReportForWrongUUIDIsIgnored() async throws {
        let q = MDMCommandQueue()
        await q.enqueue(MDMCommand.installProfile(Data("x".utf8), uuid: "X"))
        _ = await q.next(afterReport: idle())  // X in flight
        let matched = await q.report(status: "Acknowledged", commandUUID: "WRONG")
        XCTAssertFalse(matched)
        let flight = await q.inFlightUUID
        XCTAssertEqual(flight, "X")  // still in flight
    }
}
