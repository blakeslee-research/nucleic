import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
import HydrangeaVault

@testable import HydrangeaNode

#if !canImport(Network)
/// Decision t (credential vault plan §6.2.3, table P3, rules A, E and L3) between real nodes over loopback TCP: the
/// production NIO listener and dialer, the real Noise ceremony, the rooted persistence a daemon uses. A Mac-kind node
/// and a headless member node that dials it (`VaultPair`, from `LinuxVaultReplicationEndToEndTests`). A third member
/// headless device, pinned on both, has no node of its own: its records are handed to each node's credential entry
/// point as the other node relaying them (`VaultNodeEndpoint.inject`). Log lines are asserted as golden strings. Secrets
/// are compared as `VaultSecret` values, whose descriptions are redacted.
@Suite("Linux vault rotation hold over loopback TCP", .serialized)
struct LinuxVaultRotationHoldEndToEndTests {
    static let thirdSecret = "SENTINEL-PASSWORD-THIRD-e2e1"
    static let daemonSecret = "SENTINEL-PASSWORD-DAEMON-e2e2"
    static let macSecret = "SENTINEL-PASSWORD-MAC-e2e3"

    @Test("A third daemon's rotation is held on both nodes and fills nothing; neither confirms it byte for byte; the Mac's re-signed confirm applies on both")
    func thirdDaemonRotationHeldThenConfirmedByTheMac() async throws {
        let pair = VaultPair()
        defer { pair.cleanup() }
        try await withRunning([pair.macNode, pair.daemonNode]) {
            try await pair.join()
            let author = try #require(await pair.macNode.vaultAuthoring())
            let macR = try #require(await pair.macNode.vaultReplicator())
            let daemonR = try #require(await pair.daemonNode.vaultReplicator())
            let (mac8, daemon8) = (pair.mac8, pair.daemon8)

            // A third member daemon, pinned on both nodes as kind headless at control scope: author class memberDaemon.
            let third = DeviceIdentity()
            let third8 = String(third.hostID.prefix(8))
            let macServer = try #require(await pair.macNode.currentCommittedServer())
            let daemonServer = try #require(await pair.daemonNode.currentCommittedServer())
            await macServer.store.upsert(VaultNodeEndpoint.memberPin(third, kind: .headless))
            await daemonServer.store.upsert(VaultNodeEndpoint.memberPin(third, kind: .headless))
            #expect(await pair.macNode.vaultTrustsMacKind(third.hostID) == false)
            #expect(await pair.macNode.vaultTrustsMacKind(pair.macID))
            #expect(await pair.daemonNode.vaultTrustsMacKind(pair.macID))
            #expect(await pair.daemonNode.vaultTrustsMacKind(pair.daemonID) == false)

            let v1 = try author.create(VaultNodeEndpoint.entry(delivery: [pair.macID, pair.daemonID, third.hostID]))
            let id8 = String(v1.id.uuidString.lowercased().prefix(8))
            try await macR.commitAuthored(v1)
            #expect(await pair.daemon.eventuallyLogs { $0.hasPrefix("vault: held entry \(id8) v1") })
            #expect(await daemonR.confirmHeld(v1.id, expecting: VaultOrder(v1)))

            // The third device rotates the secret; each node receives it relayed by the other.
            let thirdAuthoring = VaultAuthoring(deviceID: third.hostID, sign: { try third.sign($0) })
            let v2 = try thirdAuthoring.newVersion(of: v1) { $0.secret = .password(Self.thirdSecret) }
            await pair.mac.inject(v2, from: pair.daemonID, fromHost: false)
            await pair.daemon.inject(v2, from: pair.macID, fromHost: true)
            #expect(await pair.mac.eventuallyLogs(
                "vault: held entry \(id8) v2 from \(daemon8) author \(third8) memberDaemon rotation for rotation"))
            #expect(await pair.daemon.eventuallyLogs(
                "vault: held entry \(id8) v2 from \(mac8) author \(third8) memberDaemon rotation for rotation"))

            // Fills are unaffected: A's secret at A's version on both (rule E).
            for replicator in [macR, daemonR] {
                let effective = try #require(await replicator.effectiveEntry(v1.id))
                #expect(effective.secret == v1.secret)
                #expect(effective.version == 1)
                #expect(effective.authoredBy == v1.authoredBy)
            }

            // Table L3: the daemon's operator may not confirm a held rotation, and a Mac must re-sign it.
            #expect(await daemonR.confirmHeld(v1.id, expecting: VaultOrder(v2)) == false)
            #expect(await pair.daemon.eventuallyLogs("vault: not confirmed entry \(id8) reason needsMac"))
            #expect(await macR.confirmHeld(v1.id, expecting: VaultOrder(v2)) == false)
            #expect(await pair.mac.eventuallyLogs("vault: not confirmed entry \(id8) reason useAuthoring"))
            #expect(await macR.localView(v1.id)?.held?.entry.version == 2)
            // (Review fixes 2026-11-14) The documented re-signed confirm is a Mac's only: the daemon's is refused.
            await #expect(throws: VaultConfirmRefusal.needsMac) {
                try await daemonR.confirmHeldRotation(v1.id, expecting: VaultOrder(v2))
            }
            #expect(await daemonR.localView(v1.id)?.held?.entry.version == 2)

            // The Mac confirms through VaultAuthoring.confirmed and commitAuthored: the rotation applies there as the
            // Mac's version, and on the daemon as a trusted Mac's rotation, which clears the daemon's held copy.
            let view = try #require(await macR.localView(v1.id))
            let held = try #require(view.held)
            let confirmed = try author.confirmed(
                active: view.active?.entry, held: held.entry, expecting: held.order, confirmingDelivery: false)
            try await macR.commitAuthored(confirmed, audit: .confirmed)
            #expect(await macR.effectiveEntry(v1.id)?.secret == v2.secret)
            #expect(await macR.effectiveEntry(v1.id)?.version == confirmed.version)
            #expect(await pair.daemon.eventuallyLogs(
                "vault: applied entry \(id8) v\(confirmed.version) from \(mac8) author \(mac8) memberMac rotation"))
            #expect(await daemonR.effectiveEntry(v1.id)?.secret == v2.secret)
            #expect(await daemonR.localView(v1.id)?.held == nil)
        }
    }

}
#endif
