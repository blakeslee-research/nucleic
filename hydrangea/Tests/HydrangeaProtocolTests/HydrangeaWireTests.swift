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
