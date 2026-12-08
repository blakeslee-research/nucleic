import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
import HydrangeaVault

@testable import HydrangeaNode

/// Rule K of the credential vault plan §6.2.3 on both platforms: `HydrangeaNode.vaultTrustsMacKind(_:)`, the single
/// implementation of "a trusted Mac", which decides whose rotation applies at once (table P3) and who may confirm one.
/// A member pin of kind `mac` at scope `.control` is trusted; a `mac` pin below control scope, a guest pin of kind `mac`,
/// a device with no pin and a revoked device are not. Self is trusted on a Mac node and not on a headless one. Each node
/// is a `VaultNodeEndpoint` with the idle in-memory listener (it never accepts), so the suite needs no network and runs
/// on macOS and Linux alike; pins are written into the committed server's store, as pairing would leave them.
@Suite("Vault rule K: the devices a node trusts as a Mac", .serialized)
struct HydrangeaNodeVaultTrustTests {
    /// A started node of `kind` with a committed server.
    static func started(_ kind: PeerKind) async throws -> (endpoint: VaultNodeEndpoint, node: HydrangeaNode) {
        let endpoint = VaultNodeEndpoint(name: "Trust \(kind.rawValue)", kind: kind, listener: .idle)
        let node = endpoint.makeNode()
        await node.start()
        let ready = await nodeTestEventually(timeout: .seconds(10)) {
            await node.currentCommittedServer() != nil
        }
        #expect(ready, "the node did not commit a server")
        return (endpoint, node)
    }

    static func finish(_ endpoint: VaultNodeEndpoint, _ node: HydrangeaNode) async {
        await node.stop()
        endpoint.removePersistenceRoot()
    }

    /// A guest pin of kind `mac` at control scope: the strongest pin a guest can hold, still not a member.
    static func guestPinOfKindMac(_ identity: DeviceIdentity) -> PairedDevice {
        PairedDevice(
            deviceID: identity.hostID, label: identity.hostID, staticPublicKey: identity.staticPublicKey,
            signingPublicKey: identity.signingPublicKey, scope: .control,
            pairedAt: Date(timeIntervalSince1970: 1_704_164_645), kind: .mac, capabilities: .hostAndAgents,
            trust: .guest)
    }

    @Test("A guest pin of kind mac at control scope is not trusted")
    func guestMacPin() async throws {
        let (endpoint, node) = try await Self.started(.mac)
        let server = try #require(await node.currentCommittedServer())
        let guest = Self.guestPinOfKindMac(DeviceIdentity())
        await server.store.upsert(guest)
        #expect(await server.store.device(guest.deviceID)?.isGuest == true)
        #expect(await node.vaultTrustsMacKind(guest.deviceID) == false)
        await Self.finish(endpoint, node)
    }

    @Test("A revoked member Mac is no longer trusted")
    func revokedDevice() async throws {
        let (endpoint, node) = try await Self.started(.mac)
        let server = try #require(await node.currentCommittedServer())
        let pin = VaultNodeEndpoint.memberPin(DeviceIdentity(), kind: .mac, scope: .control)
        await server.store.upsert(pin)
        #expect(await node.vaultTrustsMacKind(pin.deviceID))
        #expect(await node.revokePairedDevice(id: pin.deviceID))
        #expect(await node.vaultTrustsMacKind(pin.deviceID) == false)
        await Self.finish(endpoint, node)
    }

}
