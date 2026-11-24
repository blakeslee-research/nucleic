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

    @Test("A member pin of kind mac at control scope is trusted; below control scope it is not")
    func memberMacPins() async throws {
        let (endpoint, node) = try await Self.started(.mac)
        let server = try #require(await node.currentCommittedServer())
        let control = VaultNodeEndpoint.memberPin(DeviceIdentity(), kind: .mac, scope: .control)
        let approve = VaultNodeEndpoint.memberPin(DeviceIdentity(), kind: .mac, scope: .approve)
        let view = VaultNodeEndpoint.memberPin(DeviceIdentity(), kind: .mac, scope: .view)
        for pin in [control, approve, view] { await server.store.upsert(pin) }
        #expect(await node.vaultTrustsMacKind(control.deviceID))
        #expect(await node.vaultTrustsMacKind(approve.deviceID) == false)
        #expect(await node.vaultTrustsMacKind(view.deviceID) == false)
        // The same answer as the class the arrival classifier gives an author from the same pin.
        #expect(await node.vaultFacts(control.deviceID)?.authorClass == .memberMac)
        #expect(await node.vaultFacts(approve.deviceID)?.authorClass == .memberDaemon)
        await Self.finish(endpoint, node)
    }

    @Test("Members of other kinds at control scope are not trusted as a Mac")
    func otherKinds() async throws {
        let (endpoint, node) = try await Self.started(.mac)
        let server = try #require(await node.currentCommittedServer())
        let pins = [PeerKind.headless, .cloud, .iphone].map {
            VaultNodeEndpoint.memberPin(DeviceIdentity(), kind: $0, scope: .control)
        }
        for pin in pins { await server.store.upsert(pin) }
        for pin in pins {
            #expect(await node.vaultTrustsMacKind(pin.deviceID) == false, "kind \(pin.kind.rawValue)")
        }
        await Self.finish(endpoint, node)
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

    @Test("A device with no pin is not trusted")
    func unknownDevice() async throws {
        let (endpoint, node) = try await Self.started(.mac)
        #expect(await node.vaultTrustsMacKind(DeviceIdentity().hostID) == false)
        #expect(await node.vaultTrustsMacKind("") == false)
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

    @Test("Self is trusted on a Mac node, not on a headless node")
    func selfTrust() async throws {
        let (macEndpoint, macNode) = try await Self.started(.mac)
        #expect(await macNode.vaultTrustsMacKind(macEndpoint.identity.hostID))
        await Self.finish(macEndpoint, macNode)

        let (daemonEndpoint, daemonNode) = try await Self.started(.headless)
        #expect(await daemonNode.vaultTrustsMacKind(daemonEndpoint.identity.hostID) == false)
        await Self.finish(daemonEndpoint, daemonNode)
    }
}
