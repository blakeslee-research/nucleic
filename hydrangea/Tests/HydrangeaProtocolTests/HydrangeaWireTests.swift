import Foundation
import Testing

@testable import HydrangeaProtocol

/// HYDRANGEA_SHARDING §8.1: the Hydrangea wire verbs round-trip through the envelope codec, and
/// every new field/bit decode-defaults so an old peer's frames still parse (legacy tolerance —
/// the WireMessageTests discipline).
@Suite("Hydrangea wire messages")
struct HydrangeaWireTests {
    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        try CBORDecoder().decode(T.self, from: CBOREncoder().encode(value))
    }

    private let projectUUID = UUID(uuidString: "3D4E5F60-7182-4934-A5B6-C7D8E9F00112")!

    private var head: HydrangeaHead {
        HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: "s1"),
            manifestID: String(repeating: "a", count: 64), ownerGeneration: 3, snapshotSeq: 17,
            keyMissing: true)
    }

    @Test func clientVerbsRoundTrip() throws {
        let cases: [ClientMsg] = [
            .fetchHydrangeaHeads(HydrangeaHeadsFetch(requestID: "r1", projectUUID: projectUUID)),
            .fetchHydrangeaHeads(HydrangeaHeadsFetch(requestID: "r2", projectUUID: nil)),
            .fetchHydrangeaManifests(HydrangeaBlobsFetch(
                requestID: "r3", projectUUID: projectUUID, ids: ["m1", "m2"])),
            .fetchHydrangeaShards(HydrangeaBlobsFetch(
                requestID: "r4", projectUUID: projectUUID, ids: ["s1"])),
            .hydrangeaShardAck(HydrangeaShardAck(requestID: "r4", ids: ["s1", "s2"])),
        ]
        for original in cases {
            #expect(try roundTrip(original) == original)
        }
    }

    @Test func hostRepliesRoundTrip() throws {
        let blob = Data((0..<64).map { UInt8($0) })
        let cases: [HostMsg] = [
            .hydrangeaHeads(HydrangeaHeadsReply(requestID: "r1", heads: [head])),
            .hydrangeaHeadAdvanced(head),
            .hydrangeaManifestData(HydrangeaBlobData(
                requestID: "r3", projectUUID: projectUUID, id: "m1", blob: blob)),
            .hydrangeaManifestUnavailable(HydrangeaBlobUnavailable(
                requestID: "r3", id: "m2", reason: .notHeld)),
            .hydrangeaShardData(HydrangeaBlobData(
                requestID: "r4", projectUUID: projectUUID, id: "s1", blob: blob)),
            .hydrangeaShardUnavailable(HydrangeaBlobUnavailable(
                requestID: "r4", id: nil, reason: .unsupportedFormat)),
        ]
        for original in cases {
            #expect(try roundTrip(original) == original)
        }
    }

    @Test func lockVerbsRoundTrip() throws {
        // HYDRANGEA_SHARDING §17.5: the lock verbs ride the same envelope codec.
        let clientCases: [ClientMsg] = [
            .hydrangeaLockAcquire(HydrangeaLockRequest(
                requestID: "l1", projectUUID: projectUUID, domainRef: "dev",
                sessionID: "sess-1", paths: ["src/a.swift", "src/b.swift"])),
            .hydrangeaLockRelease(HydrangeaLockRequest(
                requestID: "l2", projectUUID: projectUUID, domainRef: "dev",
                sessionID: "sess-1", paths: nil, requiredHeads: [head])),
        ]
        for original in clientCases {
            #expect(try roundTrip(original) == original)
        }
        let hostCases: [HostMsg] = [
            .hydrangeaLockDecision(HydrangeaLockDecisionMsg(
                requestID: "l1", projectUUID: projectUUID, domainRef: "dev",
                sessionID: "sess-1", outcome: .queued)),
            .hydrangeaLockDecision(HydrangeaLockDecisionMsg(
                requestID: "l1", projectUUID: projectUUID, domainRef: "dev",
                sessionID: "sess-1", outcome: .granted)),
            .hydrangeaLockDecision(HydrangeaLockDecisionMsg(
                requestID: "l2", projectUUID: projectUUID, domainRef: "dev",
                sessionID: "sess-1", outcome: .released)),
            .hydrangeaLockDecision(HydrangeaLockDecisionMsg(
                requestID: "l3", projectUUID: projectUUID, domainRef: "dev",
                sessionID: "sess-1", outcome: .refused)),
            .hydrangeaLockLedgerAdvanced(head),
        ]
        for original in hostCases {
            #expect(try roundTrip(original) == original)
        }
    }

    @Test func headKeyMissingDecodeDefaultsFalse() throws {
        // An old peer's head frame omits `keyMissing` — it must decode as false, not throw.
        let json = """
            {"key":{"projectUUID":"\(projectUUID.uuidString)","stream":"history"},
             "manifestID":"abc","ownerGeneration":1,"snapshotSeq":2}
            """
        let decoded = try JSONDecoder().decode(HydrangeaHead.self, from: Data(json.utf8))
        #expect(decoded.keyMissing == false)
        #expect(decoded.key.sessionID == nil)
    }

    @Test func capabilityBitsDecodeDefaultFalse() throws {
        // A pre-Hydrangea host's capabilities omit `canServeHydrangea`.
        let hostJSON = """
            {"canModifyToolInput":true,"allowAlwaysScopes":[]}
            """
        let caps = try JSONDecoder().decode(WireCapabilities.self, from: Data(hostJSON.utf8))
        #expect(caps.canServeHydrangea == false)

        // A pre-Hydrangea client's hello omits `canMirrorHydrangea`/`alwaysOn`.
        let clientJSON = """
            {"mesh":1,"canHost":true}
            """
        let clientCaps = try JSONDecoder().decode(
            WireClientCapabilities.self, from: Data(clientJSON.utf8))
        #expect(clientCaps.canMirrorHydrangea == false)
        #expect(clientCaps.alwaysOn == false)
    }

    // MARK: Retained restore roots (§10 GC) — `HydrangeaHead.retention`

    /// **The compatibility promise.** A head that says nothing about retention must serialize to
    /// exactly the bytes it did before the field existed — not "an equivalent document", the same
    /// document — because `hydrangeaHeads`/`hydrangeaHeadAdvanced` and the lock verbs'
    /// `requiredHeads` are all pinned in the ABI corpus. So the assertion here is the *absence* of
    /// the key, which is the only form of it that a fixture diff would agree with.
    @Test func nilRetentionEmitsNoKey() throws {
        let json = try ProtocolJSON.makeEncoder().encode(head)
        let text = String(decoding: json, as: UTF8.self)
        #expect(!text.contains("retention"))
        #expect(try roundTrip(head).retention == nil)
    }

    /// A head from a build that predates the field decodes as `nil` — *unknown*, which is a
    /// different claim from the empty set below and must never be collapsed into it: unknown
    /// licenses no deletion, empty does.
    @Test func absentRetentionDecodesNilNotEmpty() throws {
        let json = """
            {"key":{"projectUUID":"\(projectUUID.uuidString)","stream":"history"},
             "manifestID":"abc","ownerGeneration":1,"snapshotSeq":2,"keyMissing":false}
            """
        let decoded = try JSONDecoder().decode(HydrangeaHead.self, from: Data(json.utf8))
        #expect(decoded.retention == nil)
    }

    /// The explicit known-empty assertion — "I looked, nothing is pinned here" — survives the trip
    /// as an empty list rather than degrading to `nil`.
    @Test func explicitEmptyRetentionRoundTripsDistinctFromNil() throws {
        let key = HydrangeaStreamKey(projectUUID: projectUUID, stream: .history)
        let asserted = HydrangeaHead(
            key: key, manifestID: "m", ownerGeneration: 1, snapshotSeq: 2,
            retention: HydrangeaHeadRetention(retainedRestoreRoots: []))
        let silent = HydrangeaHead(key: key, manifestID: "m", ownerGeneration: 1, snapshotSeq: 2)
        let decoded = try roundTrip(asserted)
        #expect(decoded.retention?.v == 1)
        #expect(decoded.retention?.retainedRestoreRoots.isEmpty == true)
        // Known-empty and unknown are different heads, all the way through the codec.
        #expect(asserted != silent)
        #expect(decoded != silent)
    }

    @Test func populatedRetentionRoundTrips() throws {
        let roots = [
            HydrangeaRetainedRestoreRoot(
                manifestID: "root-a", ownerGeneration: 2, snapshotSeq: 9,
                successorCheckpointManifestID: "ckpt-1"),
            HydrangeaRetainedRestoreRoot(
                manifestID: "root-b", ownerGeneration: 3, snapshotSeq: 4,
                successorCheckpointManifestID: "ckpt-2"),
        ]
        let pinned = HydrangeaHead(
            key: HydrangeaStreamKey(projectUUID: projectUUID, stream: .worktreeSnapshot,
                                    sessionID: "s1"),
            manifestID: "m", ownerGeneration: 3, snapshotSeq: 11, keyMissing: false,
            retention: HydrangeaHeadRetention(retainedRestoreRoots: roots))
        #expect(try roundTrip(pinned) == pinned)
        // The producer's order is carried verbatim — the wire never re-sorts, so two members
        // retaining the same set gossip the same bytes only because they sorted before sending.
        #expect(try roundTrip(pinned).retention?.retainedRestoreRoots.map(\.manifestID)
            == ["root-a", "root-b"])
        // …and it rides the envelope, not just the bare struct.
        let msg = HostMsg.hydrangeaHeadAdvanced(pinned)
        #expect(try roundTrip(msg) == msg)
    }

    /// Forward tolerance: a head from a *newer* build carrying keys this one has never heard of
    /// still decodes, including keys inside the retention payload. Without this a single added
    /// field on the far side would take the whole head frame down.
    @Test func unknownRetentionKeysAreTolerated() throws {
        let json = """
            {"key":{"projectUUID":"\(projectUUID.uuidString)","stream":"history"},
             "manifestID":"abc","ownerGeneration":1,"snapshotSeq":2,"keyMissing":false,
             "someFutureHeadField":42,
             "retention":{"v":1,"someFutureRetentionField":"x","retainedRestoreRoots":[
               {"manifestID":"root-a","ownerGeneration":2,"snapshotSeq":9,
                "successorCheckpointManifestID":"ckpt-1","someFutureRootField":true}]}}
            """
        let decoded = try JSONDecoder().decode(HydrangeaHead.self, from: Data(json.utf8))
        #expect(decoded.retention?.retainedRestoreRoots.count == 1)
        #expect(decoded.retention?.retainedRestoreRoots.first?.successorCheckpointManifestID
            == "ckpt-1")
    }

    @Test func newBitsSurviveRoundTrip() throws {
        let caps = WireCapabilities(
            canModifyToolInput: false, allowAlwaysScopes: [], canServeHydrangea: true)
        #expect(try roundTrip(caps).canServeHydrangea == true)
        let clientCaps = WireClientCapabilities(canMirrorHydrangea: true, alwaysOn: true)
        let decoded = try roundTrip(clientCaps)
        #expect(decoded.canMirrorHydrangea == true)
        #expect(decoded.alwaysOn == true)
    }
}
