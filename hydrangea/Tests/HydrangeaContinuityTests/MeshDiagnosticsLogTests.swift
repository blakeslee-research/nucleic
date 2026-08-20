import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaContinuity

@MainActor
@Suite("Mesh diagnostics log", .serialized)
struct MeshDiagnosticsLogTests {
    @Test func ringTrimsRowsButPreservesLifetimeTotals() {
        let log = MeshDiagnosticsLog(capacity: 2)
        log.record(.peer, "one", at: Date(timeIntervalSince1970: 1))
        log.record(.peer, "two", at: Date(timeIntervalSince1970: 2))
        log.record(.dispatch, level: .warning, "three", at: Date(timeIntervalSince1970: 3))

        #expect(log.events.map(\.seq) == [2, 3])
        #expect(log.events.map(\.message) == ["two", "three"])
        #expect(log.totalsByCategory[.peer] == 2)
        #expect(log.totalsByCategory[.dispatch] == 1)
    }

    @Test func clearDropsRowsWithoutResettingSequenceOrTotals() {
        let log = MeshDiagnosticsLog()
        log.record(.cast, "before clear")
        log.clear()
        let after = log.record(.cast, "after clear")

        #expect(log.events == [after])
        #expect(after.seq == 2)
        #expect(log.totalsByCategory[.cast] == 2)
    }

    @Test func diskSinkIsInertUntilItsRootIsInjected() throws {
        let inert = MeshDiagnosticsLog()
        #expect(inert.debugLogFileURL == nil)
        #expect(inert.recentDebugText() == nil)

        let defaults = UserDefaults.standard
        let old = defaults.object(forKey: MeshDebugLog.enabledKey)
        defaults.set(true, forKey: MeshDebugLog.enabledKey)
        defer {
            if let old { defaults.set(old, forKey: MeshDebugLog.enabledKey) }
            else { defaults.removeObject(forKey: MeshDebugLog.enabledKey) }
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mesh-diag-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = MeshDiagnosticsLog(debugLogRoot: root)
        log.record(.transfer, level: .error, "transfer sentinel")

        #expect(log.debugLogFileURL == MeshDebugLog.logFileURL(in: root))
        #expect(log.recentDebugText()?.contains("transfer sentinel") == true)
    }
}
