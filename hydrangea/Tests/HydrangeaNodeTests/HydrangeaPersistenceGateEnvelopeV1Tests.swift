import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaContinuity

@testable import HydrangeaMesh
@testable import HydrangeaNode

/// §6.2: "The marker envelope stays at version 1. Every marker retains the Phase-6 fields
/// `source`, `version`, `fingerprint`, `recordCount`, and `completedAt`; Phase 7 adds optional
/// `destinationFingerprint` and `byteCount`. Thus Phase-6 bytes decode under Phase 7, and a
/// Phase-6 store can load and write the complete eight-marker Phase-7 envelope (unknown fields
/// are discarded); the following upgrade performs full verification again. [...] Corrupt or
/// unsupported marker envelopes claim no completion, but the next verified import atomically
/// repairs them to envelope v1."
///
/// `HydrangeaPersistenceUpgradeRoundTripTests` proves the Phase-6-write path once, for the
/// dispatch row. This suite pins the rule for all eight rows, field for field, and the repair half.
@Suite("Hydrangea persistence gate: envelope v1", .serialized)
struct HydrangeaPersistenceGateEnvelopeV1Tests {
    @Test("Phase 6 decodes every Phase-7 row field for field and Phase 7 reads every Phase-6 rewrite")
    func phaseSixAndPhaseSevenAgreeOnEveryRow() async throws {
        let fixture = try await GateRealMediaFixture.make()
        defer { fixture.cleanup() }
        let first = fixture.makeRun()
        #expect(await first.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        gateAssertEightVerified(await first.coordinator.statuses())
        try gateAssertCompleteEnvelope(at: fixture.paths.importMarkers)

        // The shipped Phase-6 decoder (sticky load-failure and all) reads the complete envelope.
        let phaseSix = PhaseSixImportMarkerStore(url: fixture.paths.importMarkers)
        var phaseSixRows: [PhaseSixImportMarker] = []
        for source in HydrangeaPersistenceSourceID.allCases {
            let seven = try #require(await first.markers.marker(for: source.rawValue))
            let six = try #require(
                phaseSix.marker(for: source.rawValue), "Phase 6 cannot look up \(source.rawValue)")
            #expect(six.source == seven.source)
            #expect(six.version == 1 && seven.version == 1)
            #expect(six.fingerprint == seven.fingerprint)
            #expect(six.recordCount == seven.recordCount)
            #expect(six.completedAt == seven.completedAt)
            phaseSixRows.append(six)
        }

        // The shipped Phase-6 write path rewrites the envelope from what it understood.
        for row in phaseSixRows { try phaseSix.write(row) }
        let stripped = try #require(try JSONSerialization.jsonObject(
            with: Data(contentsOf: fixture.paths.importMarkers)) as? [String: Any])
        #expect((stripped["version"] as? NSNumber)?.intValue == 1)
        let strippedRows = try #require(stripped["markers"] as? [String: [String: Any]])
        #expect(Set(strippedRows.keys) == Set(GateFrozen.sourceIDs.values))
        for row in strippedRows.values {
            #expect(Set(row.keys) == ["source", "version", "fingerprint", "recordCount", "completedAt"])
        }

        // Phase 7 reads the stripped envelope: every row present, new fields absent, old fields
        // preserved — and a start over it re-verifies everything and restores the full envelope.
        let reopened = HydrangeaImportMarkerStore(url: fixture.paths.importMarkers)
        for row in phaseSixRows {
            let marker = try #require(await reopened.marker(for: row.source))
            #expect(marker.fingerprint == row.fingerprint)
            #expect(marker.recordCount == row.recordCount)
            #expect(marker.completedAt == row.completedAt)
            #expect(marker.destinationFingerprint == nil)
            #expect(marker.byteCount == nil)
        }
        let second = fixture.makeRun(markers: reopened)
        #expect(await second.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        gateAssertEightVerified(await second.coordinator.statuses())
        try gateAssertCompleteEnvelope(at: fixture.paths.importMarkers)
        try gateAssertHostKey(fixture, expected: fixture.seed.identityA, leg: "after Phase-6 rewrite")
    }

    @Test("a Phase-6-only envelope still starts: later sources verify and complete the envelope")
    func phaseSixShapedEnvelopeUpgrades() async throws {
        let fixture = try await GateRealMediaFixture.make(seedPhaseSixMarker: true)
        defer { fixture.cleanup() }
        let phaseSixBytes = try Data(contentsOf: fixture.paths.importMarkers)
        #expect(phaseSixBytes == (try Data(contentsOf: gateFixtureURL("phase6-import-markers.json"))))
        let before = PhaseSixImportMarkerStore(url: fixture.paths.importMarkers)
        #expect(before.marker(for: HydrangeaPersistenceSourceID.meshDispatch.rawValue)
            == .dispatchSeed)
        for source in HydrangeaPersistenceSourceID.allCases where source != .meshDispatch {
            #expect(before.marker(for: source.rawValue) == nil)
        }

        let run = fixture.makeRun()
        #expect(await run.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        gateAssertEightVerified(await run.coordinator.statuses())
        try gateAssertCompleteEnvelope(at: fixture.paths.importMarkers)
        let after = PhaseSixImportMarkerStore(url: fixture.paths.importMarkers)
        for source in HydrangeaPersistenceSourceID.allCases {
            #expect(after.marker(for: source.rawValue) != nil)
        }
    }

    @Test(
        "an unreadable or unsupported envelope claims no completion and the next verified import repairs it",
        arguments: GateBadEnvelope.allCases)
    func badEnvelopeClaimsNothingAndIsRepaired(_ bad: GateBadEnvelope) async throws {
        let fixture = try await GateRealMediaFixture.make()
        defer { fixture.cleanup() }
        let first = fixture.makeRun()
        #expect(await first.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        try gateAssertCompleteEnvelope(at: fixture.paths.importMarkers)

        try bad.bytes.write(to: fixture.paths.importMarkers, options: .atomic)
        let reopened = HydrangeaImportMarkerStore(url: fixture.paths.importMarkers)
        let phaseSix = PhaseSixImportMarkerStore(url: fixture.paths.importMarkers)
        for source in HydrangeaPersistenceSourceID.allCases {
            #expect(await reopened.marker(for: source.rawValue) == nil,
                "\(bad.rawValue): Phase 7 claimed completion from a bad envelope")
            #expect(phaseSix.marker(for: source.rawValue) == nil)
        }

        let second = fixture.makeRun(markers: reopened)
        #expect(await second.coordinator.prepareAndRequireVerified(.serverPrerequisites),
            "\(bad.rawValue): the next start did not verify")
        gateAssertEightVerified(await second.coordinator.statuses())
        try gateAssertCompleteEnvelope(at: fixture.paths.importMarkers)
        let repaired = PhaseSixImportMarkerStore(url: fixture.paths.importMarkers)
        for source in HydrangeaPersistenceSourceID.allCases {
            #expect(repaired.marker(for: source.rawValue) != nil)
        }
        #expect(try await second.nodeDispatch.queuedMeshDispatches().map(\.id) == ["dispatch-seed"])
        try gateAssertHostKey(fixture, expected: fixture.seed.identityA, leg: bad.rawValue)
        try gateAssertSentinels(fixture)
    }
}

extension HydrangeaPersistenceGateEnvelopeV1Tests {
    @Test("a lost envelope after a downgrade deletion still converges on the legacy dispatch table")
    func lostEnvelopeAfterDowngradeDeletionConverges() async throws {
        let fixture = try await GateRealMediaFixture.make()
        defer { fixture.cleanup() }
        let first = fixture.makeRun()
        #expect(await first.coordinator.prepareAndRequireVerified(.serverPrerequisites))

        // A downgraded build deletes the parked dispatch; the marker file is also lost.
        try await fixture.legacyDispatch.removeMeshDispatch(id: "dispatch-seed")
        try Data("not json at all".utf8).write(to: fixture.paths.importMarkers, options: .atomic)

        // GATE GAP (reported, production code deliberately untouched): with no marker the
        // importer takes its first-import path, which imports legacy rows and then demands the
        // node queue equal the legacy rows exactly. The node-only `dispatch-seed` row makes that
        // comparison fail forever, so `grdb.mesh_dispatch.v28` never verifies, the unmarked
        // envelope is never repaired for that source, and `serverPrerequisites` stays closed.
        // §6.2 says the next verified import repairs the envelope; here none can verify. Every
        // other source reconciles legacy-authoritatively with or without a marker. Remove this
        // wrapper once `MeshDispatchImporter.importIfNeeded` reconciles on a missing marker.
        let second = fixture.makeRun()
        await withKnownIssue(
            "MeshDispatchImporter first-import path cannot converge when the node queue holds rows the legacy table no longer has"
        ) {
            #expect(await second.coordinator.prepareAndRequireVerified(.serverPrerequisites))
            gateAssertEightVerified(await second.coordinator.statuses())
            let queued = try? await second.nodeDispatch.queuedMeshDispatches()
            #expect(queued?.isEmpty == true)
        }
    }
}

/// Envelope bytes a Phase-7 build must refuse to treat as completion.
enum GateBadEnvelope: String, CaseIterable, Sendable {
    case empty
    case notJSON
    case truncated
    case futureVersion
    case zeroVersion
    case rowMissingRequiredField

    var bytes: Data {
        switch self {
        case .empty:
            return Data()
        case .notJSON:
            return Data("not json at all".utf8)
        case .truncated:
            return Data(#"{"version":1,"markers":{"grdb.mesh_dispatch.v28":"#.utf8)
        case .futureVersion:
            return Data(#"{"markers":{},"version":2}"#.utf8)
        case .zeroVersion:
            return Data(#"{"markers":{},"version":0}"#.utf8)
        case .rowMissingRequiredField:
            return Data(
                #"{"markers":{"grdb.mesh_dispatch.v28":{"source":"grdb.mesh_dispatch.v28","version":1}},"version":1}"#
                    .utf8)
        }
    }
}
