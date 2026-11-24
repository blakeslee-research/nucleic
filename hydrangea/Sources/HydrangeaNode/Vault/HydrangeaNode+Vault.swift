import Foundation
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaVault

// The node's half of the credential vault (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §6.1.5, W4 step 4).
//
// `Delegates.vault` supplies the store, the sealing key, the box opener, the audit sink and the recently-deleted
// rule. The node resolves them at start (that decides `canHoldVaultEntries`), and builds the replicator once the
// committed server's identity is known, because the identity signs the audit chain and names Self. Every credential
// path (`HydrangeaClientHandlers.swift`, `HydrangeaServerBridgeAdapter.swift`) reaches the vault only through the
// methods below, so no `vault-entry/` kind ever reaches `delegates.credentials`.

/// What `Delegates.vault` resolved to at start.
struct HydrangeaNodeVaultResolution: Sendable {
    let delegate: any HydrangeaVaultHostDelegate
    let store: any EnumerableSecretStore
    let sealingPublicKey: Data
}

/// The node's vault state: the resolution, the replicator built for one identity, and the test seam.
struct HydrangeaNodeVaultState: Sendable {
    var resolution: HydrangeaNodeVaultResolution?
    var replicator: VaultReplicator?
    var replicatorHostID: String?
    /// (V3, §6.2.4 P2) The local store and the audit writer `makeVaultReplicator` built the replicator on, kept with it
    /// (set and dropped together), for `vaultLocalStore()` and `vaultAudit(_:)`.
    var localStore: VaultLocalStore?
    var auditWriter: VaultAuditWriter?
    /// `setAdvertisesCanHoldVaultEntriesForTesting(false)`: the node stands in for a build without the vault.
    var disabledForTesting = false
    /// (Review fixes 2026-11-13, item 12) A sealing-key read that outlasted `vaultKeyWait` on the start path: it keeps
    /// running, and the vault turns on when it returns a key.
    var pendingKeyRead: Task<Void, Never>?
}

/// The first of a sealing-key read and a timeout.
private enum HydrangeaVaultKeyRead: Sendable {
    case key(Data?)
    case timedOut
}

/// Resumes a continuation once, whichever of two racing tasks gets there first.
private final class HydrangeaVaultOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

extension Array where Element == CredentialTombstone {
    /// The tombstones without any `vault-entry/` kind: what every `tombstones:` argument to `delegates.credentials`
    /// carries (W4, path 11).
    var withoutVaultKinds: [CredentialTombstone] { filter { !$0.kind.isVaultEntry } }
}

extension HydrangeaNode {
    // MARK: - Lifecycle

    /// How long the start path waits for the host's sealing key (on a Mac, a Keychain read that can stall waiting for
    /// an unlock) before it goes on with the vault off.
    static var vaultKeyWait: Duration { .seconds(3) }

    /// Resolves `Delegates.vault` (W4 step 4): its store, or the node's rooted store when it names none, and its
    /// sealing key. `canHoldVaultEntries` is advertised exactly when both resolve. Idempotent.
    ///
    /// (Review fixes 2026-11-13, item 12) Laps `vault` in the start timing line, and waits for the sealing key at most
    /// `vaultKeyWait`: a read that stalls leaves the vault off (`vault: off reason sealingKeyPending`) rather than the
    /// node not started. The read keeps running; when it returns a key the vault turns on (`vault: on after
    /// sealingKeyPending`), and connections made from then on advertise the bit (a connection made meanwhile carries
    /// `false` until it reconnects). A read that returns nothing leaves the vault off until the next start.
    func startVault() async {
        defer { nodeStartLaps?.lap("vault") }
        guard !vaultState.disabledForTesting, let delegate = delegates.vault else {
            vaultState.resolution = nil
            advertisesCanHoldVaultEntries = false
            return
        }
        if vaultState.resolution != nil {
            advertisesCanHoldVaultEntries = true
            return
        }
        // A deferred read from an earlier start is still running: it finishes the resolution.
        if vaultState.pendingKeyRead != nil {
            advertisesCanHoldVaultEntries = false
            return
        }
        guard let store = delegate.vaultSecretStore() ?? rootedVaultStore() else {
            logVault("vault: off reason noStore")
            advertisesCanHoldVaultEntries = false
            return
        }
        let read = Task { await delegate.vaultSealingPublicKey() }
        switch await Self.firstOf(read, timeout: Self.vaultKeyWait) {
        case .key(let key):
            resolveVault(delegate: delegate, store: store, key: key)
        case .timedOut:
            logVault("vault: off reason sealingKeyPending")
            advertisesCanHoldVaultEntries = false
            vaultState.pendingKeyRead = Task { [weak self] in
                let key = await read.value
                // `stopVault()` cancels this task; a later start owns any new read.
                guard !Task.isCancelled else { return }
                await self?.finishDeferredVaultKey(delegate: delegate, store: store, key: key)
            }
        }
    }

    /// Installs the resolution for a key that arrived; logs and stays off for none.
    private func resolveVault(
        delegate: any HydrangeaVaultHostDelegate, store: any EnumerableSecretStore, key: Data?
    ) {
        guard let key, key.count == 32 else {
            logVault("vault: off reason noSealingKey")
            advertisesCanHoldVaultEntries = false
            return
        }
        vaultState.resolution = HydrangeaNodeVaultResolution(
            delegate: delegate, store: store, sealingPublicKey: key)
        advertisesCanHoldVaultEntries = true
    }

    /// The deferred read of `startVault()` returned. Ignored once the node has stopped or the test seam turned the
    /// vault off.
    private func finishDeferredVaultKey(
        delegate: any HydrangeaVaultHostDelegate, store: any EnumerableSecretStore, key: Data?
    ) {
        vaultState.pendingKeyRead = nil
        guard desiredRunning, !vaultState.disabledForTesting, vaultState.resolution == nil else { return }
        resolveVault(delegate: delegate, store: store, key: key)
        if vaultState.resolution != nil { logVault("vault: on after sealingKeyPending") }
    }

    /// The key read's answer, or `timedOut` when `timeout` passes first. Neither task is awaited past the first
    /// answer: a read that cannot be cancelled (a Keychain wait) does not hold the caller.
    private static func firstOf(
        _ read: Task<Data?, Never>, timeout: Duration
    ) async -> HydrangeaVaultKeyRead {
        await withCheckedContinuation { (continuation: CheckedContinuation<HydrangeaVaultKeyRead, Never>) in
            let once = HydrangeaVaultOnce()
            Task {
                let key = await read.value
                if once.claim() { continuation.resume(returning: .key(key)) }
            }
            Task {
                try? await Task.sleep(for: timeout)
                if once.claim() { continuation.resume(returning: .timedOut) }
            }
        }
    }

    /// Stops the replicator's purge timer and drops it; the resolution stays, so a restart advertises the same.
    func stopVault() async {
        vaultState.pendingKeyRead?.cancel()
        vaultState.pendingKeyRead = nil
        let replicator = vaultState.replicator
        vaultState.replicator = nil
        vaultState.replicatorHostID = nil
        vaultState.localStore = nil
        vaultState.auditWriter = nil
        await replicator?.stop()
    }

    /// The node's own rooted persistence store, which `hydrangead` uses: only for a node with a persistence root.
    private func rootedVaultStore() -> (any EnumerableSecretStore)? {
        guard let root = configuration.persistenceRoot else { return nil }
        // The same stateless file store `HydrangeaPersistenceRuntime.live(root:)` builds over
        // `<root>/hydrangea/secrets/`, under the same store-root claim (this process's claim is
        // reused; a root another process holds yields a store that refuses every call).
        return HydrangeaRootedFileSecretStore(
            directory: HydrangeaRootedPersistenceLayout(root: root).secretsDirectory,
            refusal: HydrangeaPersistenceRuntime.claimStoreRoot(root))
    }

    /// The replicator for the committed server's identity, built (and its purge timer started) on first need. nil
    /// while the vault is off or no server is committed.
    func vaultReplicator() async -> VaultReplicator? {
        guard !vaultState.disabledForTesting, let resolution = vaultState.resolution,
              let server = currentCommittedServer()
        else { return nil }
        let identity = server.identity
        if let existing = vaultState.replicator, vaultState.replicatorHostID == identity.hostID {
            return existing
        }
        let previous = vaultState.replicator
        let (replicator, localStore, writer) = makeVaultReplicator(resolution: resolution, identity: identity)
        // Installed before any await, so a concurrent caller finds this one rather than building a second.
        vaultState.replicator = replicator
        vaultState.replicatorHostID = identity.hostID
        vaultState.localStore = localStore
        vaultState.auditWriter = writer
        await previous?.stop()
        await replicator.start()
        // (Review fixes 2026-11-13, item 11) A deletion whose removals failed before the process ended is finished
        // from the recorded tombstones.
        if let tombstones = await credentialTombstones() {
            await replicator.reconcileDeletions(tombstones)
        }
        return replicator
    }

    /// The replicator for `identity`, with the local store and the audit writer it was built on (the writer's chain is
    /// the replicator's; `vaultAudit(_:)` appends through the same one).
    private func makeVaultReplicator(
        resolution: HydrangeaNodeVaultResolution, identity: DeviceIdentity
    ) -> (VaultReplicator, VaultLocalStore, VaultAuditWriter) {
        let log = diagnosticsLog
        let clock = serverDependencies.clock
        let nowMilliseconds: @Sendable () -> Int64 = {
            Int64((clock.now().timeIntervalSince1970 * 1000).rounded())
        }
        let localStore = VaultLocalStore(store: resolution.store)
        let delegate = resolution.delegate
        let writer = VaultAuditWriter(
            origin: identity.hostID,
            sign: { try identity.sign($0) },
            // (Review fixes 2026-11-13, item 11) A read failure is not an absent head: the writer waits rather than
            // start a new chain that a verifier would report as a restart.
            readHead: {
                do {
                    guard let data = try localStore.readItem(VaultLocalStateKey.auditHead) else { return .absent }
                    return .present(data)
                } catch {
                    return .unreadable
                }
            },
            saveHead: { data in (try? localStore.writeItem(VaultLocalStateKey.auditHead, data)) != nil },
            nowMilliseconds: { UInt64(max(0, nowMilliseconds())) },
            publish: { event in
                // Logged when the host takes it (a daemon has no cast store and takes it by design, V2-D2), and
                // published where there is a store. false: the writer keeps the signed event and offers it again.
                guard let payload = event.encodedCastPayload(), await delegate.vaultPublishAudit(payload) else {
                    return false
                }
                let entry = event.entryID.map { String($0.prefix(8)) } ?? "-"
                log.append(
                    subsystem: .server,
                    message: "vault audit: seq \(event.seq) kind \(event.kind.rawValue) entry \(entry)",
                    at: clock.now())
                return true
            },
            log: { message in log.append(subsystem: .server, message: message, at: clock.now()) })
        let selfFacts = VaultDeviceFacts(
            deviceID: identity.hostID, kind: configuration.selfKind, isGuest: false, scope: .control,
            signingPublicKey: identity.signingPublicKey)
        let link = HydrangeaNodeVaultLink(node: self)
        let replicator = VaultReplicator(
            selfFacts: selfFacts,
            sealingPublicKey: resolution.sealingPublicKey,
            store: localStore,
            directory: link,
            transport: link,
            open: { box, additionalData in await delegate.vaultOpen(box, additionalData: additionalData) },
            keepsRecentlyDeleted: delegate.vaultKeepsRecentlyDeleted(),
            audit: { draft in _ = await writer.append(draft) },
            log: { level, message in
                // Ignores log at debug level (§6.1.3): the node's diagnostics log keeps info lines only.
                guard level == .info else { return }
                log.append(subsystem: .server, message: message, at: clock.now())
            },
            nowMilliseconds: nowMilliseconds,
            // (Review fixes 2026-11-14) This identity's authoring, for `confirmHeldRotation`, which re-signs a held
            // record as this device's in the same actor turn as it checks it (as `vaultAuthoring()` builds it).
            authoring: VaultAuthoring(
                deviceID: identity.hostID, sign: { try identity.sign($0) }, nowMilliseconds: nowMilliseconds))
        return (replicator, localStore, writer)
    }

    // MARK: - Accessors for the fill service (V3, §6.2.4 P2; P6 calls them and does not edit this file)

    /// The `VaultLocalStore` the replicator was built on (the one made in `makeVaultReplicator`); nil while the vault is
    /// off or no server is committed.
    package func vaultLocalStore() async -> VaultLocalStore? {
        guard await vaultReplicator() != nil else { return nil }
        return vaultState.localStore
    }

    /// Rule K (§6.2.3), the single implementation: whether this node trusts `deviceID` as a Mac. Self is trusted on a Mac
    /// (this node's configured kind is `mac`); any other device when its pin here is a member (`!isGuest`) of kind `mac`
    /// at scope `.control`, which is `VaultDeviceFacts.authorClass == .memberMac`, the class the arrival classifier
    /// gives an author (after the tenancy fix K0, auto-approve never promotes a pin to `mac`).
    package func vaultTrustsMacKind(_ deviceID: String) async -> Bool {
        if let selfID = currentCommittedServer()?.identity.hostID, deviceID == selfID {
            return configuration.selfKind == .mac
        }
        guard let facts = await vaultFacts(deviceID) else { return false }
        return facts.authorClass == .memberMac
    }

    /// Appends `draft` through the node's `VaultAuditWriter`, the replicator's chain; the event's seq, or nil when it was
    /// not written (the vault is off, or the writer could not sign, save or read its head).
    package func vaultAudit(_ draft: VaultAuditDraft) async -> UInt64? {
        guard await vaultReplicator() != nil, let writer = vaultState.auditWriter else { return nil }
        return await writer.append(draft)?.seq
    }

    // MARK: - What the credential paths call

    /// Whether the vault is on: resolved, and a replicator exists or can be built now.
    func vaultIsActive() async -> Bool {
        await vaultReplicator() != nil
    }

    /// The vault's part of this device's credential manifest: its descriptors and the sealing key they were sealed to.
    func vaultManifestPart() async -> (descriptors: [CredentialRecordDescriptor], sealingPublicKey: Data)? {
        guard let replicator = await vaultReplicator(), let key = vaultState.resolution?.sealingPublicKey
        else { return nil }
        return (await replicator.descriptors(), key)
    }

    /// Vault records that arrived from `sender`, over the connection to our host (`fromHost`) or from our client.
    /// false when the vault is off: the caller logs the drop, and the records go nowhere else.
    func vaultReceive(
        _ records: [SealedCredentialRecord], from sender: String?, fromHost: Bool,
        tombstones: [CredentialTombstone]
    ) async -> Bool {
        guard let replicator = await vaultReplicator() else { return false }
        await replicator.receive(
            records, from: sender, over: fromHost ? .host : .client, tombstones: tombstones)
        return true
    }

    /// A host's need for vault kinds, answered from the replicator (empty when the vault is off).
    func vaultAnswerNeed(
        _ kinds: [CredentialKind], sealingKey: Data, from deviceID: String
    ) async -> [SealedCredentialRecord] {
        guard let replicator = await vaultReplicator() else { return [] }
        return await replicator.peerNeed(kinds, sealingKey: sealingKey, from: deviceID)
    }

    /// A client's manifest arrived at this host: the replicator learns its key, pushes and asks.
    func vaultPeerManifest(_ manifest: CredentialManifest, from deviceID: String) async {
        guard let replicator = await vaultReplicator(),
              let tombstones = await credentialTombstones()
        else { return }
        await replicator.peerManifest(
            descriptors: manifest.records.filter(\.kind.isVaultEntry),
            sealingKey: manifest.sealingPublicKey, from: deviceID, tombstones: tombstones)
    }

    /// Table T's sender rules for vault tombstones (`local`: this device's own deletion, row T1, honoured as it is).
    /// nil when the vault is off: the caller logs the drop, and nothing is recorded or relayed.
    func vaultAcceptTombstones(
        _ tombstones: [CredentialTombstone], from sender: String?, fromHost: Bool?, local: Bool
    ) async -> [CredentialTombstone]? {
        guard let replicator = await vaultReplicator() else { return nil }
        if local { return tombstones.filter { $0.kind.vaultEntryID != nil } }
        let link: VaultLink? = fromHost.map { $0 ? .host : .client }
        return await replicator.receiveTombstones(tombstones, from: sender, over: link)
    }

    func vaultRevisionStamps(for kinds: [CredentialKind]) async -> [CredentialKind: Date] {
        guard !kinds.isEmpty, let replicator = await vaultReplicator() else { return [:] }
        return await replicator.revisionStamps(for: kinds)
    }

    func vaultApplyDeletions(_ fresh: [CredentialTombstone], from sender: String?) async {
        await vaultReplicator()?.applyDeletions(fresh, from: sender)
    }

    func logVaultDropped(_ what: String, from sender: String?, reason: String) {
        logVault("vault: dropped \(what) from \(sender.map { String($0.prefix(8)) } ?? "-") reason \(reason)")
    }

    private func logVault(_ message: String) {
        diagnosticsLog.append(subsystem: .server, message: message, at: serverDependencies.clock.now())
    }

    // MARK: - Directory and transport

    func vaultFacts(_ deviceID: String) async -> VaultDeviceFacts? {
        guard let pin = await committedPin(deviceID) else { return nil }
        return VaultDeviceFacts(
            deviceID: pin.deviceID, kind: pin.kind, isGuest: pin.isGuest, scope: pin.scope,
            signingPublicKey: pin.signingPublicKey, grant: pin.grant)
    }

    /// Whether `deviceID` advertised `canHoldVaultEntries` on its live connection: as our client (its `Hello`), as our
    /// host (its `Welcome`), or either.
    func vaultPeerAdvertises(_ deviceID: String, over link: VaultLink?) async -> Bool {
        if link != .host, let server = currentCommittedServer(),
           await server.host.clientAdvertisesVaultEntries(deviceID)
        {
            return true
        }
        if link != .client, let client = currentCommittedClient(),
           await client.runtime.peerAdvertisesVaultEntries(deviceID)
        {
            return true
        }
        return false
    }

    /// `credentialUpdate` to a client, else `credentialProvision` to a host.
    func vaultPush(_ envelope: SealedCredentialEnvelope, to deviceID: String) async -> Bool {
        if let server = currentCommittedServer(),
           await server.host.clientAdvertisesVaultEntries(deviceID),
           await server.host.pushCredentialUpdate(to: deviceID, envelope)
        {
            return true
        }
        if let client = currentCommittedClient(),
           await client.runtime.peerAdvertisesVaultEntries(deviceID)
        {
            return await client.runtime.pushCredentialProvision(envelope, to: deviceID)
        }
        return false
    }

    /// A vault need to one client (a client cannot ask its host).
    func vaultSendNeed(_ need: WireCredentialNeed, to deviceID: String) async -> Bool {
        guard let server = currentCommittedServer(),
              await server.host.clientAdvertisesVaultEntries(deviceID)
        else { return false }
        return await server.host.pushCredentialNeed(to: deviceID, need)
    }

    // MARK: - Local actions (no production caller in V2, V2-D4; tests, then V4 and V7)

    /// Authoring as this node's identity.
    func vaultAuthoring() -> VaultAuthoring? {
        guard let identity = currentCommittedServer()?.identity else { return nil }
        let clock = serverDependencies.clock
        return VaultAuthoring(
            deviceID: identity.hostID, sign: { try identity.sign($0) },
            nowMilliseconds: { Int64((clock.now().timeIntervalSince1970 * 1000).rounded()) })
    }

    /// Records this device's own deletion of an entry (row T1) and gossips it as any deletion.
    func vaultDeleteLocally(_ id: UUID) async {
        guard let server = currentCommittedServer(), await vaultIsActive(),
              let stone = vaultAuthoring()?.deletion(of: id)
        else { return }
        await landCredentialRevocation(
            [stone], excluding: nil, generationID: server.generationID, vaultLocalDeletion: true)
    }
}

/// The replicator's view of the mesh through the node. Holds the node weakly: the node owns the replicator.
final class HydrangeaNodeVaultLink: VaultReplicatorDirectory, VaultReplicatorTransport, @unchecked Sendable {
    // Written once in `init`, read only after.
    private weak var node: HydrangeaNode?

    init(node: HydrangeaNode) {
        self.node = node
    }

    func facts(for deviceID: String) async -> VaultDeviceFacts? {
        await node?.vaultFacts(deviceID)
    }

    func advertisesVaultEntries(_ deviceID: String, over link: VaultLink?) async -> Bool {
        await node?.vaultPeerAdvertises(deviceID, over: link) ?? false
    }

    @discardableResult
    func push(_ envelope: SealedCredentialEnvelope, to deviceID: String) async -> Bool {
        await node?.vaultPush(envelope, to: deviceID) ?? false
    }

    @discardableResult
    func sendNeed(_ need: WireCredentialNeed, to deviceID: String) async -> Bool {
        await node?.vaultSendNeed(need, to: deviceID) ?? false
    }
}
