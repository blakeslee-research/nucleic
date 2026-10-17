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

    @Test func importsTheBacklogUnderItsOwnMarkerAndVerifiesTheCount() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let table = FakeTable(launch: "old-launch")
        for _ in 0..<3 { table.append() }
        table.append(details: #"{"notACase":{}}"#)  // unreadable: counted and skipped
        table.append(session: "buildrun:proj", envKind: "app")  // stays in nash_event
        table.relaunch("trace-launch")
        let trace = rig.trace(legacy: table)

        let summary = try #require(await trace.runLegacyImport())
        #expect(summary.imported == 3 && summary.skipped == 1)
        #expect(summary.completedSessions == [Self.session.rawValue])
        #expect(try await Self.legacyRowIDs(trace) == [1, 2, 3])
        #expect(await trace.legacyImportComplete(sessionID: Self.session))

        let markers = HydrangeaTraceImportMarkerStore(durabilityStoreRoot: rig.durability)
        let marker = try #require(try await markers.read())
        #expect(marker.source == "grdb.nash_event.v35" && marker.version == 1)
        #expect(marker.importedThroughRowID == 5 && marker.traceLaunchIDs == ["trace-launch"])
        #expect(marker.sessions[Self.session.rawValue]?.imported == 3)
        #expect(marker.sessions["buildrun:proj"] == nil)
        #expect(markers.url.path.hasSuffix("hydrangea/trace/import-markers.json"))
        // The eight-source Phase-7 marker file is never written by the trace import.
        let settings = HydrangeaPersistencePaths(durabilityStoreRoot: rig.durability).importMarkers
        #expect(!FileManager.default.fileExists(atPath: settings.path))
        // Imported events carry generation 0, seq = row id, an unplaced legacy step, unknown coverage.
        let event = try #require(try await trace.storedEvents(sessionID: Self.session).first)
        #expect(event.generation == 0 && event.attribution.step == .legacy)
        #expect(!event.attribution.coverage.isKnown)
    }

    @Test func theImportIsIdempotent() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let table = FakeTable(launch: "old")
        for _ in 0..<4 { table.append() }
        table.relaunch("trace-1")
        let trace = rig.trace(legacy: table)
        _ = await trace.runLegacyImport()
        let again = try #require(await trace.runLegacyImport())
        #expect(again.imported == 0)
        #expect(try await Self.legacyRowIDs(trace) == [1, 2, 3, 4])

        // A run interrupted between its seal and its marker write: the marker lags the chain.
        let markers = HydrangeaTraceImportMarkerStore(durabilityStoreRoot: rig.durability)
        var marker = try #require(try await markers.read())
        marker.sessions[Self.session.rawValue] = .init()
        try await markers.write(marker)
        let restarted = rig.trace(legacy: table)
        let resumed = try #require(await restarted.runLegacyImport())
        #expect(resumed.imported == 0 && resumed.completedSessions == [Self.session.rawValue])
        #expect(try await Self.legacyRowIDs(restarted) == [1, 2, 3, 4])
    }

    @Test func dualWritesAreSkippedAndADowngradedBuildsRowsAreImported() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let table = FakeTable(launch: "pre-c3")
        table.append()  // 1: backlog
        table.relaunch("upgrade-1")
        let trace = rig.trace(legacy: table)
        _ = await trace.runLegacyImport()  // watermark 1
        table.append()  // 2: a dual-write by the trace launch (ingested live)
        table.relaunch("downgrade")
        table.append()  // 3: written by a downgraded build, never ingested
        table.relaunch("upgrade-2")
        table.append()  // 4: a dual-write by the second trace launch

        let restarted = rig.trace(legacy: table)
        let summary = try #require(await restarted.runLegacyImport())
        #expect(summary.imported == 1 && summary.dualWrites == 2)
        #expect(try await Self.legacyRowIDs(restarted) == [1, 3])
        let marker = try #require(try await HydrangeaTraceImportMarkerStore(durabilityStoreRoot: rig.durability).read())
        #expect(marker.traceLaunchIDs == ["upgrade-1", "upgrade-2"])
        #expect(marker.importedThroughRowID == 1)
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

    @Test func aMarkerFromAnotherDatabaseIsNeverContinued() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let table = FakeTable(launch: "old")
        table.append()
        table.relaunch("new")
        _ = await rig.trace(legacy: table).runLegacyImport()
        table.fingerprintValue = "db-2"
        table.append()
        let summary = try #require(await rig.trace(legacy: table).runLegacyImport())
        #expect(summary.fingerprintMismatch && summary.imported == 0)
    }

    @Test func aSessionThisHostCannotOpenStaysPendingAndIncomplete() async throws {
        let rig = try HydrangeaNodeTraceRig()
        let table = FakeTable(launch: "old")
        table.append()
        table.relaunch("new")
        let trace = rig.trace(legacy: table)
        let summary = try #require(await trace.runLegacyImport())
        #expect(summary.pendingSessions == [Self.session.rawValue] && summary.imported == 0)
        #expect(!(await trace.legacyImportComplete(sessionID: Self.session)))
        // Owned later (on the next run), it imports.
        rig.own(Self.session)
        let later = try #require(await trace.runLegacyImport())
        #expect(later.imported == 1 && later.completedSessions == [Self.session.rawValue])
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
