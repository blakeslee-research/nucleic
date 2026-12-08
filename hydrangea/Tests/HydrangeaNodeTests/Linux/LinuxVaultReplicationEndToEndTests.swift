import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore
import HydrangeaVault

@testable import HydrangeaNode

#if !canImport(Network)
/// Vault replication (credential vault plan §6.1, W4) between real nodes over loopback TCP: the production NIO listener
/// and dialer, the real Noise ceremony, the rooted persistence a daemon uses. A Mac-kind node authors through
/// `VaultAuthoring`; a headless member node dials it and receives. Records travel as sealed credential records over the
/// existing verbs (`credentialManifest`, `credentialNeeded`, `credentialUpdate`, `credentialProvision`,
/// `credentialRevoke`); the few cases with no second real sender (a phone, a forged signature, a stale resend, a
/// relayed record from an unpaired author) hand a sealed record to the receiving node's own entry point, which is the
/// point a connection hands it to. Log lines are asserted as golden strings.
@Suite("Linux vault replication over loopback TCP", .serialized)
struct LinuxVaultReplicationEndToEndTests {
    @Test("Authored on the Mac, arriving sealed on the daemon: held, confirmed, widened (held), narrowed, rotated, withdrawn")
    func entryLifecycle() async throws {
        let pair = VaultPair()
        defer { pair.cleanup() }
        try await withRunning([pair.macNode, pair.daemonNode]) {
            try await pair.join()
            let author = try #require(await pair.macNode.vaultAuthoring())
            let daemonAuthor = try #require(await pair.daemonNode.vaultAuthoring())
            let macR = try #require(await pair.macNode.vaultReplicator())
            let daemonR = try #require(await pair.daemonNode.vaultReplicator())
            let (mac8, daemon8) = (pair.mac8, pair.daemon8)

            // v1, a new entry, with autoAccept set for the daemon: held anyway (V2-D8), then confirmed there.
            let v1 = try author.create(VaultNodeEndpoint.entry(
                delivery: [pair.macID, pair.daemonID], autoAccept: [pair.daemonID]))
            let id8 = String(v1.id.uuidString.lowercased().prefix(8))
            try await macR.commitAuthored(v1)
            #expect(await pair.daemon.eventuallyLogs(
                "vault: held entry \(id8) v1 from \(mac8) author \(mac8) memberMac newEntry for newEntry"))
            #expect(pair.daemon.vault.openCount >= 1)
            #expect(await daemonR.effectiveEntry(v1.id) == nil)
            // The confirm names the order the user was shown (review fixes 2026-11-13, item 6).
            #expect(await daemonR.confirmHeld(v1.id, expecting: VaultOrder(v1)))
            #expect(await daemonR.effectiveEntry(v1.id)?.version == 1)
            #expect(await pair.daemon.eventuallyLogs { $0.hasPrefix("vault audit: seq ") && $0.hasSuffix("kind held entry \(id8)") })

            // v2 widens the bindings, authored by the Mac with autoAccept for the daemon: held (V2-D8).
            let v2 = try author.newVersion(of: v1) {
                $0.bindings.append(.web(VaultWebBinding(host: "sso.example.com")))
            }
            try await macR.commitAuthored(v2)
            #expect(await pair.daemon.eventuallyLogs(
                "vault: held entry \(id8) v2 from \(mac8) author \(mac8) memberMac widening fields bindings for widening"))
            #expect(await daemonR.localView(v1.id)?.active?.entry.version == 1)

            // v3, authored by the daemon over the held v2, turns the grant standing: held on the Mac.
            let v3 = try daemonAuthor.newVersion(of: v2) { $0.grant.mode = .standing }
            try await daemonR.commitAuthored(v3)
            #expect(await pair.mac.eventuallyLogs(
                "vault: held entry \(id8) v3 from \(daemon8) author \(daemon8) memberDaemon widening fields grantMode for widening"))
            #expect(await macR.localView(v1.id)?.held?.entry.version == 3)

            // v4, the Mac's confirm of v3 with a narrowing: on the daemon it narrows grant.devices and applies at once.
            let v4 = try author.newVersion(of: v3) { $0.grant.devices = [pair.macID] }
            try await macR.commitAuthored(v4)
            #expect(await pair.daemon.eventuallyLogs(
                "vault: applied entry \(id8) v4 from \(mac8) author \(mac8) memberMac narrowing fields grantDevices"))

            // v5 rotates the secret: applies at once.
            let v5 = try author.newVersion(of: v4) { $0.secret = .password("e2e-password-2") }
            try await macR.commitAuthored(v5)
            #expect(await pair.daemon.eventuallyLogs(
                "vault: applied entry \(id8) v5 from \(mac8) author \(mac8) memberMac rotation"))
            #expect(await daemonR.effectiveEntry(v1.id)?.secret.value == "e2e-password-2")

            // A record whose signed content was changed after signing is refused.
            var forged = v5
            forged.label = "forged"
            await pair.daemon.inject(forged, from: pair.macID, fromHost: true)
            #expect(await pair.daemon.eventuallyLogs(
                "vault: refused entry \(id8) v5 from \(mac8) reason badSignature"))

            // v6 withdraws the daemon: the stub reaches it and it deletes its copy, leaving a floor.
            let (v6, stub) = try author.withdrawal(of: v5, removing: pair.daemonID)
            try await macR.commitWithdrawal(newVersion: v6, stub: stub, removing: pair.daemonID)
            #expect(await pair.daemon.eventuallyLogs(
                "vault: withdrawn entry \(id8) v6 from \(mac8) author \(mac8) memberMac withdrawal"))
            #expect(await daemonR.localView(v1.id)?.active == nil)
            #expect(await daemonR.localView(v1.id)?.floor?.reason == .withdrawn)
            // A daemon keeps no recently-deleted copy.
            #expect(try pair.daemon.localStore().deleted(v1.id, nowMilliseconds: 0).isEmpty)

            // A stale resend of v5 is below the floor: ignored, nothing applied.
            await pair.daemon.inject(v5, from: pair.macID, fromHost: true)
            try await Task.sleep(for: .milliseconds(200))
            #expect(await daemonR.localView(v1.id)?.active == nil)

            // The Mac published its audit; neither credential delegate saw a vault kind.
            #expect(!pair.mac.vault.publishedPayloads.isEmpty)
            #expect(!pair.mac.credentials.seenKinds.contains { $0.isVaultEntry })
            #expect(!pair.daemon.credentials.seenKinds.contains { $0.isVaultEntry })
        }
    }

    @Test("A version from an author later unpaired stays in force and is not relayed; its next version is refused (V2-D7)")
    func unpairedAuthor() async throws {
        let pair = VaultPair()
        defer { pair.cleanup() }
        try await withRunning([pair.macNode, pair.daemonNode]) {
            try await pair.join()
            let server = try #require(await pair.macNode.currentCommittedServer())
            let macR = try #require(await pair.macNode.vaultReplicator())
            // A third member Mac, pinned on the Mac; its records reach the Mac relayed by the daemon.
            let third = DeviceIdentity()
            await server.store.upsert(VaultNodeEndpoint.memberPin(third, kind: .mac))
            let thirdAuthoring = VaultAuthoring(deviceID: third.hostID, sign: { try third.sign($0) })
            let v1 = try thirdAuthoring.create(VaultNodeEndpoint.entry(
                delivery: [third.hostID, pair.macID, pair.daemonID]))
            let id8 = String(v1.id.uuidString.lowercased().prefix(8))
            await pair.mac.inject(v1, from: pair.daemonID, fromHost: false)
            #expect(await pair.mac.eventuallyLogs { $0.hasPrefix("vault: held entry \(id8) v1 from \(pair.daemon8) author \(third.hostID.prefix(8)) memberMac") })
            #expect(await macR.confirmHeld(v1.id, expecting: VaultOrder(v1)))
            #expect(await !macR.peerNeed(
                [.vaultEntry(v1.id)], sealingKey: pair.daemon.vault.sealing.staticPublicKey, from: pair.daemonID
            ).isEmpty)

            await server.store.remove(third.hostID)
            // Still in force here, and fillable.
            #expect(await macR.effectiveEntry(v1.id)?.version == 1)
            // Not relayed to a device that lacks it.
            #expect(await macR.peerNeed(
                [.vaultEntry(v1.id)], sealingKey: pair.daemon.vault.sealing.staticPublicKey, from: pair.daemonID
            ).isEmpty)
            // Its next version is refused.
            let v2 = try thirdAuthoring.newVersion(of: v1) { $0.secret = .password("from-the-lost-device") }
            await pair.mac.inject(v2, from: pair.daemonID, fromHost: false)
            #expect(await pair.mac.eventuallyLogs(
                "vault: refused entry \(id8) v2 from \(pair.daemon8) reason authorUnknown"))
            #expect(await macR.effectiveEntry(v1.id)?.secret.value == v1.secret.value)
        }
    }
}

// MARK: - Harness

/// A Mac-kind node and a headless member node that dials it.
struct VaultPair {
    let mac = VaultNodeEndpoint(name: "Authoring Mac", kind: .mac, listener: .loopback)
    let daemon = VaultNodeEndpoint(name: "Member Daemon", kind: .headless, listener: .loopback)
    let macNode: HydrangeaNode
    let daemonNode: HydrangeaNode

    init() {
        macNode = mac.makeNode()
        daemonNode = daemon.makeNode()
    }

    var macID: String { mac.identity.hostID }
    var daemonID: String { daemon.identity.hostID }
    var mac8: String { String(macID.prefix(8)) }
    var daemon8: String { String(daemonID.prefix(8)) }

    func cleanup() {
        mac.removePersistenceRoot()
        daemon.removePersistenceRoot()
    }

    /// The daemon joins the Mac as a member; returns once each side's replicator knows the other's sealing key (the
    /// daemon's manifest at the Mac, the Mac's vault need at the daemon).
    func join() async throws {
        try await vaultJoin(daemonNode, to: macNode, hostEndpoint: mac)
        let macNode = self.macNode
        let daemonNode = self.daemonNode
        let (macID, daemonID) = (self.macID, self.daemonID)
        #expect(await nodeTestEventually(timeout: .seconds(20)) {
            await macNode.vaultReplicator()?.knownSealingKey(for: daemonID) != nil
        })
        #expect(await nodeTestEventually(timeout: .seconds(20)) {
            await daemonNode.vaultReplicator()?.knownSealingKey(for: macID) != nil
        })
    }
}

extension VaultNodeEndpoint {
    /// Seals `entry` to this node's vault key and hands it to the node's credential path as if `sender` sent it.
    func inject(_ entry: VaultEntry, from sender: String, fromHost: Bool) async {
        guard let node, let record = try? VaultReplicationRecord.seal(entry, to: vault.sealing.staticPublicKey)
        else { return }
        let tombstones = await node.credentialTombstones() ?? []
        _ = await node.vaultReceive([record], from: sender, fromHost: fromHost, tombstones: tombstones)
    }

    func eventuallyLogs(_ line: String) async -> Bool {
        await eventuallyLogs { $0 == line }
    }

    func eventuallyLogs(_ match: @escaping @Sendable (String) -> Bool) async -> Bool {
        await nodeTestEventually(timeout: .seconds(20)) { await self.log().contains(where: match) }
    }

    /// The vault's local state in this node's rooted store: the test delegate names no store, so the node's vault uses
    /// the rooted file store over `<root>/hydrangea/secrets/`, built here as `HydrangeaNode.rootedVaultStore()` does.
    func localStore() throws -> VaultLocalStore {
        guard node != nil else { throw VaultEndToEndError.noStore }
        let store = HydrangeaRootedFileSecretStore(
            directory: HydrangeaRootedPersistenceLayout(root: persistenceRoot).secretsDirectory,
            refusal: HydrangeaPersistenceRuntime.claimStoreRoot(persistenceRoot))
        return VaultLocalStore(store: store)
    }
}

enum VaultEndToEndError: Error { case noStore, noPairingRequest }

/// `joiner` joins `host` as a member, approved on the host.
func vaultJoin(_ joiner: HydrangeaNode, to host: HydrangeaNode, hostEndpoint: VaultNodeEndpoint) async throws {
    let before = await hostEndpoint.control.requests().count
    let window = try await host.openPairingWindow()
    let task = Task { try await joiner.joinMesh(with: window.qrString) }
    let arrived = await nodeTestEventually(timeout: .seconds(10)) {
        await hostEndpoint.control.requests().count > before
    }
    guard arrived, let request = await hostEndpoint.control.requests().last else {
        task.cancel()
        throw VaultEndToEndError.noPairingRequest
    }
    await host.respondToInboundPairing(HydrangeaInboundPairingResponse(requestID: request.requestID, approved: true))
    _ = try await task.value
}
#endif
