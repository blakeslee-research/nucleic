import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaMesh
@testable import HydrangeaNode
@testable import NucleicCore

/// The app's `store.pairedDevices` is a projection of the node's `HydrangeaPairedDevice` rows. The
/// Mesh Viewer's Fleet gate and Sealed-v2 chip read `wireObservation` from that projection, so a
/// field dropped on the way reads as "no evidence at all" for a peer the node has fully attested.
@MainActor
@Suite("Node paired-device fold", .serialized, .isolatedContainerSettings, .serializedHydrangeaNodeOverride)
struct PairedDeviceFoldTests {
    @Test func pairedDevicesChangedKeepsTheWireObservation() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }

        let seenAt = Date(timeIntervalSince1970: 1_800_000_000)
        let observation = PeerWireObservation(
            canOpenSealedV2At: seenAt,
            lastAdvertisedCanOpenSealedV2: true,
            canRestoreHydrangeaRetainedRootsV1At: seenAt,
            lastAdvertisedCanRestoreHydrangeaRetainedRootsV1: true,
            maxDecodableWireDialect: 2,
            negotiatedWireDialect: 1,
            channel: .canary,
            observedAt: seenAt)
        let device = HydrangeaPairedDevice(
            deviceID: "mac-atlas",
            label: "atlas",
            staticPublicKey: Data(repeating: 0x2a, count: 32),
            scope: .control,
            pushToken: "token",
            pairedAt: seenAt.addingTimeInterval(-86_400),
            lastSeenAt: seenAt,
            kind: .mac,
            capabilities: .hostAndAgents,
            addresses: PeerAddresses(tailnet: "100.64.0.2"),
            relayMembershipToken: "membership",
            relayURL: "https://relay.example",
            wireObservation: observation)

        await fixture.store.foldHydrangeaNode(event: .pairedDevicesChanged([device]))

        let folded = try #require(fixture.store.pairedDevices.first)
        #expect(folded.wireObservation == observation)
        // Every other field the projection carries survives too; `signingPublicKey` is the one
        // `PairedDevice` field `HydrangeaPairedDevice` does not model, so it is not asserted.
        #expect(folded.deviceID == device.deviceID)
        #expect(folded.label == device.label)
        #expect(folded.staticPublicKey == device.staticPublicKey)
        #expect(folded.scope == device.scope)
        #expect(folded.pushToken == device.pushToken)
        #expect(folded.pairedAt == device.pairedAt)
        #expect(folded.lastSeenAt == device.lastSeenAt)
        #expect(folded.kind == device.kind)
        #expect(folded.capabilities == device.capabilities)
        #expect(folded.addresses == device.addresses)
        #expect(folded.relayMembershipToken == device.relayMembershipToken)
        #expect(folded.relayURL == device.relayURL)

        // End to end through the same rows the Fleet gate readout aggregates.
        let summary = HydrangeaFleetGateSummary(rows: fixture.store.pairedDevices.map {
            .init(deviceID: $0.deviceID, kind: $0.kind, observation: $0.wireObservation)
        })
        #expect(summary.cryptoFloor.confirmed == 1)
        #expect(summary.unknownChannel == 0)
    }
}
