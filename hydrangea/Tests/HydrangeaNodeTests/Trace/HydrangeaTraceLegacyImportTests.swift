import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTrace
import Testing

@testable import HydrangeaNode

/// The `nash_event` import (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.8) against a fake legacy
/// table: its own marker file, the row-id watermark, dual-writes skipped, a downgraded build's rows
/// imported on the next start, count verification, idempotence, and the eight-source gate untouched.
@Suite("Hydrangea trace legacy import", .serialized)
struct HydrangeaTraceLegacyImportTests {
    static let session = SessionID(rawValue: "legacy-session")

    /// An in-memory `nash_event`, appended to by "launches".
    final class FakeTable: HydrangeaTraceLegacyShellSource, @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [HydrangeaTraceLegacyRow] = []
        private var nextID: Int64 = 1
        private var launch: String
        var fingerprintValue = "db-1"

        init(launch: String) { self.launch = launch }

        var launchID: String { lock.withLock { launch } }
        func relaunch(_ id: String) { lock.withLock { launch = id } }

        /// Appends one row as the current launch would (a session `cd`, or an app-scoped row).
        @discardableResult
        func append(session: String = HydrangeaTraceLegacyImportTests.session.rawValue, envKind: String = "agent", details: String? = nil) -> Int64 {
            lock.withLock {
                let id = nextID
                nextID += 1
                rows.append(HydrangeaTraceLegacyRow(
                    id: id, sessionID: session, launchID: launch, atMs: 1_700_000_000_000 + UInt64(id),
                    envKind: envKind, envID: envKind, envLabel: envKind, shellID: "sh", kind: "cd",
                    summary: "cd", detail: nil,
                    details: details ?? #"{"directory":{"from":"/a","to":"/b\#(id)"}}"#,
                    preview: nil, bytes: nil, truncated: false, hash: nil))
                return id
            }
        }

        func fingerprint() async throws -> String { lock.withLock { fingerprintValue } }
        func maxRowID() async throws -> Int64 { lock.withLock { rows.map(\.id).max() ?? 0 } }
        func sessions() async throws -> [String] {
            lock.withLock {
                Array(Set(rows.filter { $0.envKind != "app" && !$0.sessionID.hasPrefix("buildrun:") }
                    .map(\.sessionID))).sorted()
            }
        }
        func rows(session: String, afterRowID: Int64, limit: Int) async throws -> [HydrangeaTraceLegacyRow] {
            lock.withLock {
                Array(rows.filter { $0.sessionID == session && $0.id > afterRowID && $0.envKind != "app" }
                    .prefix(limit))
            }
        }
    }

    static func legacyRowIDs(_ trace: HydrangeaNodeTrace) async throws -> [UInt64] {
        try await trace.storedEvents(sessionID: session)
            .filter { $0.attribution.source == .legacy }.map(\.seq)
    }

    @Test func anUpgradeDowngradeUpgradeRoundTripLosesNothing() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let table = FakeTable(launch: "v-old")
        for _ in 0..<2 { table.append() }  // 1, 2
        table.relaunch("v-new-1")
        _ = await rig.trace(legacy: table).runLegacyImport()
        table.relaunch("v-old-again")
        for _ in 0..<2 { table.append() }  // 3, 4: the downgraded build's history
        table.relaunch("v-new-2")
        let trace = rig.trace(legacy: table)
        _ = await trace.runLegacyImport()
        #expect(try await Self.legacyRowIDs(trace) == [1, 2, 3, 4])
        #expect(await trace.legacyImportComplete(sessionID: Self.session))
    }

    @Test func completionIsRefusedWhenTheChainDisagrees() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let table = FakeTable(launch: "old")
        table.append()
        table.relaunch("new")
        let trace = rig.trace(legacy: table)
        _ = await trace.runLegacyImport()
        // The marker claims more than the chain holds.
        let markers = HydrangeaTraceImportMarkerStore(durabilityStoreRoot: rig.durability)
        var marker = try #require(try await markers.read())
        marker.sessions[Self.session.rawValue]?.imported = 7
        marker.sessions[Self.session.rawValue]?.complete = false
        try await markers.write(marker)
        let summary = try #require(await trace.runLegacyImport())
        #expect(summary.mismatchedSessions == [Self.session.rawValue])
        #expect(!(await trace.legacyImportComplete(sessionID: Self.session)))
    }
}
