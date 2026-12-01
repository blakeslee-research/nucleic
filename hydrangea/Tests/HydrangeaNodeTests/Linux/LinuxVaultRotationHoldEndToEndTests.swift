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

    @Test("The daemon's narrowing that rotates narrows at once on the Mac; laundering it is refused; the Mac's Disable now reaches the daemon with A's secret")
    func daemonRotationAndTheMacsAuthoring() async throws {
        let pair = VaultPair()
        defer { pair.cleanup() }
        try await withRunning([pair.macNode, pair.daemonNode]) {
            try await pair.join()
            let author = try #require(await pair.macNode.vaultAuthoring())
            let daemonAuthor = try #require(await pair.daemonNode.vaultAuthoring())
            let macR = try #require(await pair.macNode.vaultReplicator())
            let daemonR = try #require(await pair.daemonNode.vaultReplicator())
            let (mac8, daemon8) = (pair.mac8, pair.daemon8)

            let v1 = try author.create(VaultNodeEndpoint.entry(delivery: [pair.macID, pair.daemonID]))
            let id8 = String(v1.id.uuidString.lowercased().prefix(8))
            try await macR.commitAuthored(v1)
            #expect(await pair.daemon.eventuallyLogs { $0.hasPrefix("vault: held entry \(id8) v1") })
            #expect(await daemonR.confirmHeld(v1.id, expecting: VaultOrder(v1)))

            // The daemon disables the grant and rotates the secret in one version: held on the Mac for the rotation,
            // while the narrowing is in force there at once.
            let v2 = try daemonAuthor.newVersion(of: v1) {
                $0.grant.mode = .disabled
                $0.secret = .password(Self.daemonSecret)
            }
            try await daemonR.commitAuthored(v2)
            #expect(await pair.mac.eventuallyLogs(
                "vault: held entry \(id8) v2 from \(daemon8) author \(daemon8) memberDaemon narrowing fields grantMode for rotation"))
            let onMac = try #require(await macR.effectiveEntry(v1.id))
            #expect(onMac.grant.mode == .disabled)
            #expect(onMac.secret == v1.secret)
            #expect(onMac.version == 1)

            // Rule A: a Mac version built on the held rotation would re-sign it as the Mac's; refused.
            let held = try #require(await macR.localView(v1.id)?.held)
            let laundered = try author.newVersion(of: held.entry, heldClock: held.entry.clock) { $0.label = "Relabelled" }
            await #expect(throws: VaultCommitRefusal.heldContent) {
                try await macR.commitAuthored(laundered)
            }
            #expect(await pair.mac.eventuallyLogs("vault: not committed entry \(id8) reason heldContent"))
            #expect(await macR.localView(v1.id)?.held?.entry.version == 2)

            // "Disable now" built on the authoring base carries A's secret; it reaches the daemon and applies there as a
            // trusted Mac's version, so the daemon's unconfirmed rotation is no longer in force anywhere.
            let (base, heldClock) = try #require(await macR.authoringBase(v1.id))
            let disable = try author.newVersion(of: base, heldClock: heldClock) { $0.grant.mode = .disabled }
            #expect(disable.secret == v1.secret)
            try await macR.commitAuthored(disable)
            // (Review fix R1) The Mac keeps the daemon's held rotation as a recently-deleted copy before dropping it, so
            // the daemon's new secret (perhaps already set at the site) survives somewhere in the mesh; the copy is lent
            // to nothing: the fill and the list are the Mac's own version.
            #expect(await macR.localView(v1.id)?.held == nil)
            let macCopies = try pair.mac.localStore().deleted(v1.id, nowMilliseconds: 0)
            let keptRotation = macCopies.first { $0.canonicalBytes == held.canonicalBytes }
            #expect(keptRotation != nil, "the Mac kept no copy of the daemon's held rotation")
            #expect(try keptRotation.map { try VaultEntryCodec.decode($0.canonicalBytes).secret } == v2.secret)
            #expect(await macR.effectiveEntry(v1.id)?.secret == v1.secret)
            #expect(await macR.effectiveEntry(v1.id)?.version == disable.version)
            #expect(await macR.effectiveMetadata(v1.id)?.version == disable.version)
            #expect(await pair.mac.eventuallyLogs {
                $0.hasPrefix("vault audit: seq ") && $0.hasSuffix("kind heldSuperseded entry \(id8)")
            })
            #expect(await pair.daemon.eventuallyLogs {
                $0.hasPrefix("vault: applied entry \(id8) v\(disable.version) from \(mac8) author \(mac8) memberMac")
            })
            let onDaemon = try #require(await daemonR.effectiveEntry(v1.id))
            #expect(onDaemon.secret == v1.secret)
            #expect(onDaemon.grant.mode == .disabled)
            // A daemon keeps no copies (V2-D10): the Mac's copy is the only one.
            #expect(try pair.daemon.localStore().deleted(v1.id, nowMilliseconds: 0).isEmpty)

            // A trusted Mac's own rotation applies at once on the daemon.
            let rotated = try author.newVersion(of: disable) { $0.secret = .password(Self.macSecret) }
            try await macR.commitAuthored(rotated)
            #expect(await pair.daemon.eventuallyLogs(
                "vault: applied entry \(id8) v\(rotated.version) from \(mac8) author \(mac8) memberMac rotation"))
            #expect(await daemonR.effectiveEntry(v1.id)?.secret == rotated.secret)
        }
    }

    @Test("The node's audit accessor writes on the replicator's chain, and its local store is the replicator's")
    func nodeAccessors() async throws {
        let pair = VaultPair()
        defer { pair.cleanup() }
        try await withRunning([pair.macNode, pair.daemonNode]) {
            try await pair.join()
            let author = try #require(await pair.macNode.vaultAuthoring())
            let macR = try #require(await pair.macNode.vaultReplicator())
            let entry = try author.create(VaultNodeEndpoint.entry(delivery: [pair.macID, pair.daemonID]))
            try await macR.commitAuthored(entry)
            // The accessor's store holds what the replicator wrote.
            let store = try #require(await pair.macNode.vaultLocalStore())
            #expect(try store.view(entry.id).active?.entry.version == 1)
            // Two drafts through the accessor take consecutive sequence numbers on the one chain.
            let first = try #require(await pair.macNode.vaultAudit(VaultAuditDraft(kind: .held, entryID: entry.id)))
            let second = try #require(await pair.macNode.vaultAudit(VaultAuditDraft(kind: .held, entryID: entry.id)))
            #expect(second == first + 1)
            // The replicator's next event takes a sequence number on the same chain (at least one between).
            try await macR.commitAuthored(try author.newVersion(of: entry) { $0.label = "Relabelled" })
            let third = try #require(await pair.macNode.vaultAudit(VaultAuditDraft(kind: .held, entryID: entry.id)))
            #expect(third >= second + 2)
        }
    }
}
#endif
