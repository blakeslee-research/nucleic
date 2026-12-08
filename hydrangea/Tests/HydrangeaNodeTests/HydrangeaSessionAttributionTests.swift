import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaContinuity
import HydrangeaTransfer

@testable import HydrangeaNode

@Suite("Hydrangea session attribution")
struct HydrangeaSessionAttributionTests {
    @Test("legacy rows import exactly and explicit nil remains distinct from a missing row")
    func importsPresenceBearingRows() async throws {
        let rows = [
            HydrangeaLegacySessionAttribution(
                sessionID: "session-b", originDeviceID: nil),
            HydrangeaLegacySessionAttribution(
                sessionID: "session-a", originDeviceID: "origin-a"),
        ]
        let fixture = try makeNodeTestPersistenceImportFixture(documents: [
            .sessionAttribution: try canonical(rows),
        ])
        defer { fixture.remove() }

        await #expect(throws: HydrangeaPersistenceError.self) {
            _ = try await fixture.coordinator.sessionAttribution(sessionID: "session-a")
        }
        #expect(await fixture.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        #expect(try await fixture.coordinator.sessionAttributions().map(\.sessionID)
            == ["session-a", "session-b"])
        #expect(try await fixture.coordinator.sessionAttribution(
            sessionID: "session-b") != nil)
        #expect(try await fixture.coordinator.sessionAttribution(
            sessionID: "session-b")?.originDeviceID == nil)
        #expect(try await fixture.coordinator.sessionAttribution(
            sessionID: "session-missing") == nil)
    }

    private func canonical<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }
}
