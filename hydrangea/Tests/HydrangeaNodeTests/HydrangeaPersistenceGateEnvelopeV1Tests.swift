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

        // With no readable marker the importer's first-import path reconciles the dispatch queue
        // legacy-authoritatively like the other seven sources (fixed 2026-10-09): the node-only
        // `dispatch-seed` row is removed, the source verifies, and the envelope is repaired.
        let second = fixture.makeRun()
        #expect(await second.coordinator.prepareAndRequireVerified(.serverPrerequisites))
        gateAssertEightVerified(await second.coordinator.statuses())
        try gateAssertCompleteEnvelope(at: fixture.paths.importMarkers)
        let queued = try await second.nodeDispatch.queuedMeshDispatches()
        #expect(queued.isEmpty)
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
