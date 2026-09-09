import Foundation
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore

struct HydrangeaDurabilityEscrowSeam: Sendable {
    var prepareProjectKeyServiceMigration: (@Sendable () -> Void)?
    var escrow: (@Sendable (HydrangeaCrypto.ProjectKey, UUID) throws -> Void)?
    var recover: (@Sendable (UUID) throws -> HydrangeaCrypto.ProjectKey?)?

    static let live = makeLive(
        projectKeyServiceActivated: HydrangeaProjectKeyServiceMigration.newServiceActivated)

    static func makeLive(projectKeyServiceActivated: Bool) -> HydrangeaDurabilityEscrowSeam {
        #if canImport(Security)
        return HydrangeaDurabilityEscrowSeam(
            prepareProjectKeyServiceMigration: projectKeyServiceActivated
                ? { @Sendable in
                    Task.detached(priority: .utility) {
                        HydrangeaKeyEscrow.prepareMigration(activated: true)
                    }
                }
                : nil,
            escrow: { key, uuid in
                try HydrangeaKeyEscrow.escrow(
                    key, projectUUID: uuid, activated: projectKeyServiceActivated)
            },
            recover: { uuid in
                try HydrangeaKeyEscrow.recover(
                    projectUUID: uuid, activated: projectKeyServiceActivated)
            })
        #else
        return .none
        #endif
    }

    static let none = HydrangeaDurabilityEscrowSeam(
        prepareProjectKeyServiceMigration: nil, escrow: nil, recover: nil)
}

/// Synchronous identity seam used by owner-stamping core code. The unchecked conformance is
/// justified by the lock around the complete optional value and every access to it.
final class HydrangeaOwnerDeviceIDProvider: @unchecked Sendable {
    private let lock = NSLock()
    private var deviceID: String?

    init() {}

    func install(_ deviceID: String) {
        precondition(!deviceID.isEmpty, "Hydrangea owner device ID must not be empty")
        lock.lock()
        self.deviceID = deviceID
        lock.unlock()
    }

    func invalidate() {
        lock.lock()
        deviceID = nil
        lock.unlock()
    }

    func value() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return deviceID
    }

    func isResolved() -> Bool { value() != nil }
}

public struct HydrangeaDurabilityPolicy: Sendable, Equatable {
    public let storageMode: HydrangeaStorageMode
    public let diskCapBytes: UInt64
    public let snapshotSeconds: Int
    public let revision: UInt64

    public init(_ settings: HydrangeaSettingsSnapshot) {
        storageMode = settings.storageMode
        diskCapBytes = UInt64(settings.diskCapGiB) * 1_073_741_824
        snapshotSeconds = settings.snapshotSeconds
        revision = settings.revision
    }

    public var role: HydrangeaStorageRole {
        switch storageMode {
        case .all: .all
        case .optimize: .optimize
        }
    }

    public var capBytes: UInt64? { storageMode == .all ? nil : diskCapBytes }
}

@MainActor
protocol HydrangeaDurabilityRuntime: AnyObject, Sendable {
    var onHeadAdvanced: (@MainActor (HydrangeaHead) -> Void)? { get set }
    var onLockLedgerAdvanced: (@MainActor (HydrangeaHead) -> Void)? { get set }

    func tick(
        sessions: [HydrangeaService.SessionInput],
        projects: [HydrangeaService.ProjectInput],
        now: Date
    ) async
    func tickSession(_ session: HydrangeaService.SessionInput) async
    func updatePolicy(_ policy: HydrangeaDurabilityPolicy) async
    func replacePlacementRoster(_ roster: HydrangeaPlacementRosterSnapshot) async
    func currentStorageAdvertisement() async -> HydrangeaStorageAdvertisement?
    func storagePolicy() async -> HydrangeaStoragePolicy
    // Storage-advertisement lifecycle and coordinator connectivity are live-runtime state.
    var advertisementDidChange:
        (@Sendable (HydrangeaStorageAdvertisement) async -> Void)? { get set }
    func updatePeerConnections(_ connections: [String: Bool]) async
    /// Session archive/delete (§7.3 rule 6). `repoPath` is caller-supplied because a retired
    /// session is by definition absent from `capturableSessions()`, so there is nothing left to
    /// resolve it from — the same shape as `produceBaseHistoryNow`'s app-supplied inputs.
    func retireSession(_ sessionID: String, repoPath: String) async
    func fetchCopies(
        projectUUID: UUID, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaFetchOutcome
    func restoreWorktree(
        projectRepoPath: String, projectUUID: UUID, sessionID: String,
        at worktreePath: String, manifestID: String?, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaRestoreOutcome
    func activateReplication(transport: HydrangeaSyncCoordinator.PeerTransport)
    func deactivateReplication()
    func reconcile(peers: [String]) async
    func observePeerHead(
        _ head: HydrangeaHead, from deviceID: String, candidates: [String]
    ) async
    func headsSnapshot(projectUUID: UUID?) async -> [HydrangeaHead]
    func manifestBlob(id: String, projectUUID: UUID) async -> Data?
    func shardBlob(id: String, projectUUID: UUID) async -> Data?
    func appendLockEvent(
        _ record: HydrangeaLockLedgerRecord,
        project: HydrangeaService.ProjectInput,
        sessionDeviceID: String?
    ) async
    func remoteLockAuthority(projectUUID: UUID, localDeviceID: String?) async -> String?
    func lockFenceSatisfied(
        _ heads: [HydrangeaHead], projectRoots: [UUID: String]
    ) async -> Bool
    func produceSessionHistoryNow(
        _ session: HydrangeaService.SessionInput
    ) async -> HydrangeaHead?
    func produceBaseHistoryNow(
        _ project: HydrangeaService.ProjectInput, branch: String?
    ) async -> HydrangeaHead?
    func lockFold(projectUUID: UUID) async -> HydrangeaLockFold?
    func storeSnapshot(peers: [String]) async -> HydrangeaStoreSnapshot
    /// - Parameter fullModePolicy: The Stage-2b capability authorizing a `.full` pass, or nil when
    ///   the caller cannot vouch for the fleet. Spelled as a required argument rather than a
    ///   defaulted one on purpose: a conformer or call site that silently omitted it would
    ///   downgrade an authorized pass to an unauthorized one without anything failing, which is
    ///   the fail-open shape the store's nil-policy refusal exists to prevent.
    func collectGarbage(
        projectUUID: UUID, mode: HydrangeaGCMode, now: Date,
        fullModePolicy: HydrangeaGCFullModePolicy?
    ) async -> HydrangeaGCProjectReport
    func runStorageEvictionPass(
        inventory: HydrangeaStorageInventorySnapshot?,
        connectedPeers: Set<String>,
        now: Date,
        inspectAll: Bool
    ) async -> HydrangeaEvictionPassReport?
    func reconcileHoldingLedgers(now: Date) async
    func recoverPendingEvictions() async -> [UUID]
    /// What the last crash recovery did, for diagnostics. Defaulted, unlike `captureAdmission`:
    /// this is a reporting surface, so a conformer that omits it under-reports rather than
    /// fails open.
    func evictionRecoveryCounts() async -> (recovered: Int, unresolved: Int)
    func locallyEvictedProjects() async -> Set<UUID>?
    /// The §7.3.1 snapshot-capture predicate, asked of the runtime rather than re-derived by each
    /// caller. Required rather than defaulted on purpose: a conformer that silently inherited an
    /// `.admitted` default would let a locally evicted project start a fresh generation-1 chain,
    /// which is the fail-open shape the store's nil-policy refusal exists to prevent.
    func captureAdmission(projectUUID: UUID) async -> HydrangeaCaptureAdmission
    func reevaluateBudget() async
    /// Every project the store holds a directory for — what is physically on disk, which is not
    /// the same set as what the app still knows about. The difference is the leak: nothing ever
    /// evicted a deleted project's shards, so its whole directory outlives it forever.
    func knownStoreProjects() async -> [UUID]
    /// Drop a project's entire store directory. Destructive and irreversible, so it goes through
    /// the same producing-runtime admission gate as a write: it must not race a snapshot mid-flight
    /// or run against a runtime that is shutting down.
    func evictStoreProject(_ projectUUID: UUID) async
}

extension HydrangeaDurabilityRuntime {
    func runStorageEvictionPass(
        inventory: HydrangeaStorageInventorySnapshot?, connectedPeers: Set<String>,
        now: Date, inspectAll: Bool
    ) async -> HydrangeaEvictionPassReport? { nil }
    func reconcileHoldingLedgers(now: Date) async {}
    func recoverPendingEvictions() async -> [UUID] { [] }
    func evictionRecoveryCounts() async -> (recovered: Int, unresolved: Int) { (0, 0) }
    func locallyEvictedProjects() async -> Set<UUID>? { nil }
    func reevaluateBudget() async {}
}

struct HydrangeaDurabilityRuntimeFactory: Sendable {
    var makeRuntime: @Sendable @MainActor (
        _ root: URL,
        _ escrow: HydrangeaDurabilityEscrowSeam,
        _ ownerDeviceID: HydrangeaOwnerDeviceIDProvider
    ) throws -> any HydrangeaDurabilityRuntime

    /// No `usageProvider` here on purpose: the service measures the store itself (strict total
    /// usage plus the counted-against-cap allow-list). The injection seam exists for tests, and
    /// leaving it nil in production used to mean the live runtime reported *no* usage at all — an
    /// Optimized Mac then advertised a full budget it did not have.
    static let live = HydrangeaDurabilityRuntimeFactory { root, escrow, ownerDeviceID in
        HydrangeaService(
            root: root,
            escrow: escrow.escrow,
            recover: escrow.recover,
            // Non-trapping on purpose. The box installs and warms the service before the server
            // generation has resolved the identity — `reconcileServerIfNeeded` starts durability
            // first and installs the provider only after loading the identity — and the first
            // Optimized build trapped here on every launch that found an existing store. The
            // service reads the provider live, fails closed on nil, and keeps the gate itself on
            // its owner-stamping paths (`HydrangeaService.requireOwnerDeviceID()`).
            ownerDeviceID: { ownerDeviceID.value() })
    }
}

/// Process-lifetime runtime holder and the single admission/drain barrier for owner-stamping
/// writes. Reads and replication use `withRuntime`; only producing calls use the gated variant.
actor HydrangeaDurabilityRuntimeBox {
    private var runtime: (any HydrangeaDurabilityRuntime)?
    private var ownerDeviceID: HydrangeaOwnerDeviceIDProvider?
    private var cachedPolicy: HydrangeaDurabilityPolicy?
    private var cachedPlacementRoster: HydrangeaPlacementRosterSnapshot?
    private var connectedPeerIDs: Set<String> = []
    private var acceptingProduction = false
    private var evictionRecovery: (recovered: Int, unresolved: Int) = (0, 0)
    private var producingOperations = 0
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []

    func installIfNeeded(
        factory: HydrangeaDurabilityRuntimeFactory,
        root: URL,
        escrow: HydrangeaDurabilityEscrowSeam,
        ownerDeviceID: HydrangeaOwnerDeviceIDProvider
    ) async throws {
        guard runtime == nil else { return }
        escrow.prepareProjectKeyServiceMigration?()
        let installed = try await factory.makeRuntime(root, escrow, ownerDeviceID)
        // The recovery outcome is not discarded any more: a project recovery could neither restore
        // nor finalize still has its serving gate on, and that has to reach diagnostics.
        _ = await installed.recoverPendingEvictions()
        evictionRecovery = await installed.evictionRecoveryCounts()
        var appliedPolicy: HydrangeaDurabilityPolicy?
        var appliedRoster: HydrangeaPlacementRosterSnapshot?
        while appliedPolicy != cachedPolicy || appliedRoster != cachedPlacementRoster {
            if appliedPolicy != cachedPolicy, let policy = cachedPolicy {
                await installed.updatePolicy(policy)
                appliedPolicy = policy
            }
            if appliedRoster != cachedPlacementRoster, let roster = cachedPlacementRoster {
                await installed.replacePlacementRoster(roster)
                appliedRoster = roster
            }
        }
        runtime = installed
        self.ownerDeviceID = ownerDeviceID
    }

    func updatePolicy(_ policy: HydrangeaDurabilityPolicy) async {
        guard cachedPolicy.map({ policy.revision >= $0.revision }) ?? true else { return }
        cachedPolicy = policy
        guard runtime != nil else { return }
        var applied: HydrangeaDurabilityPolicy?
        while applied != cachedPolicy, let newest = cachedPolicy {
            await withRuntime { runtime in await runtime.updatePolicy(newest) }
            applied = newest
        }
    }

    func replacePlacementRoster(_ roster: HydrangeaPlacementRosterSnapshot) async {
        cachedPlacementRoster = roster
        guard runtime != nil else { return }
        var applied: HydrangeaPlacementRosterSnapshot?
        while applied != cachedPlacementRoster, let newest = cachedPlacementRoster {
            await withRuntime { runtime in await runtime.replacePlacementRoster(newest) }
            applied = newest
        }
    }

    /// Live connectivity, cached the same way policy and roster are: the runtime consumes it, but
    /// the box also has to *answer* it. `evictOrphanProjectStores` is a destructive pass whose
    /// holder-confirmation round is only as good as the peer set it is given, and the port had no
    /// way to learn one.
    func updatePeerConnections(_ connections: [String: Bool]) async {
        for (peer, connected) in connections {
            if connected {
                connectedPeerIDs.insert(peer)
            } else {
                connectedPeerIDs.remove(peer)
            }
        }
        await withRuntime { runtime in await runtime.updatePeerConnections(connections) }
    }

    func currentConnectedPeerIDs() -> Set<String> { connectedPeerIDs }

    func startProducing() { acceptingProduction = true }

    func producerIsRunning() -> Bool { acceptingProduction && runtime != nil }

    func beginStoppingProduction() { acceptingProduction = false }

    func drainProducingOperations() async {
        guard producingOperations > 0 else { return }
        await withCheckedContinuation { drainWaiters.append($0) }
    }

    /// Install-time crash-recovery counts, for the storage diagnostics snapshot.
    func evictionRecoveryCounts() -> (recovered: Int, unresolved: Int) { evictionRecovery }

    func withProducingRuntime<Result: Sendable>(
        _ operation: @escaping @Sendable @MainActor (
            any HydrangeaDurabilityRuntime
        ) async -> Result
    ) async -> Result? {
        guard acceptingProduction,
              ownerDeviceID?.isResolved() == true,
              let runtime
        else { return nil }
        producingOperations += 1
        defer { finishProducingOperation() }
        return await operation(runtime)
    }

    func withRuntime<Result: Sendable>(
        _ operation: @escaping @Sendable @MainActor (
            any HydrangeaDurabilityRuntime
        ) async -> Result
    ) async -> Result? {
        guard let runtime else { return nil }
        return await operation(runtime)
    }

    private func finishProducingOperation() {
        producingOperations -= 1
        guard producingOperations == 0 else { return }
        let waiters = drainWaiters
        drainWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

@MainActor
extension HydrangeaService: HydrangeaDurabilityRuntime {
    func updatePolicy(_ policy: HydrangeaDurabilityPolicy) async {
        await updatePolicy(HydrangeaServiceStoragePolicy(
            role: policy.role,
            capBytes: policy.capBytes,
            snapshotSeconds: policy.snapshotSeconds,
            revision: policy.revision))
    }

    func manifestBlob(id: String, projectUUID: UUID) async -> Data? {
        await store.manifestBlob(id: id, projectUUID: projectUUID)
    }

    func shardBlob(id: String, projectUUID: UUID) async -> Data? {
        await store.shard(id: id, projectUUID: projectUUID)
    }

    func remoteLockAuthority(projectUUID: UUID, localDeviceID: String?) async -> String? {
        let key = HydrangeaStreamKey(
            projectUUID: projectUUID,
            stream: .lock,
            sessionID: nil)
        guard let head = await store.heads(projectUUID: projectUUID)[key],
              let manifest = try? await store.manifest(
                id: head.manifestID,
                projectUUID: projectUUID),
              manifest.ownerDeviceID != localDeviceID
        else { return nil }
        return manifest.ownerDeviceID
    }

    func lockFenceSatisfied(
        _ heads: [HydrangeaHead], projectRoots: [UUID: String]
    ) async -> Bool {
        await makeLockFence(repoPath: { projectRoots[$0] }).satisfied(heads)
    }

    func runStorageEvictionPass(
        inventory: HydrangeaStorageInventorySnapshot?,
        connectedPeers: Set<String>,
        now: Date,
        inspectAll: Bool
    ) async -> HydrangeaEvictionPassReport? {
        await runEvictionPass(
            inventory: inventory,
            connectedPeers: connectedPeers,
            now: now,
            inspectLimit: inspectAll ? Int.max : 32)
    }

    func knownStoreProjects() async -> [UUID] {
        await store.knownProjects()
    }

    func evictStoreProject(_ projectUUID: UUID) async {
        try? await store.evict(project: projectUUID)
    }
}

/// The node's port for the DURABILITY operations the app still drives: the two on-demand history
/// productions and the producer-liveness read they are gated on. It exposes operations, never the
/// runtime or store.
///
/// The lock operations that used to live here moved to `HydrangeaLockAuthority`, which owns the
/// remote-session bindings the ledger append needs for attribution and answers the wire trio
/// directly. Nothing lock-shaped belongs on this port: routing a lock decision through an
/// operation seam would put the authorization record on one side and the decision on the other.
actor HydrangeaNodeDurabilityPort {
    private let runtimeBox: HydrangeaDurabilityRuntimeBox

    init(runtimeBox: HydrangeaDurabilityRuntimeBox) { self.runtimeBox = runtimeBox }

    func producerIsRunning() async -> Bool { await runtimeBox.producerIsRunning() }

    func produceSessionHistoryNow(
        _ session: HydrangeaService.SessionInput
    ) async -> HydrangeaHead? {
        await runtimeBox.withProducingRuntime { runtime in
            await runtime.produceSessionHistoryNow(session)
        } ?? nil
    }

    func produceBaseHistoryNow(
        _ project: HydrangeaService.ProjectInput, branch: String?
    ) async -> HydrangeaHead? {
        await runtimeBox.withProducingRuntime { runtime in
            await runtime.produceBaseHistoryNow(project, branch: branch)
        } ?? nil
    }

    func fetchCopies(
        projectUUID: UUID, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaFetchOutcome {
        let admitted = await runtimeBox.withRuntime { runtime in
            do {
                return Result<HydrangeaFetchOutcome, any Error>.success(try await runtime.fetchCopies(
                    projectUUID: projectUUID, candidates: candidates, progress: progress))
            } catch {
                return Result<HydrangeaFetchOutcome, any Error>.failure(error)
            }
        }
        guard let admitted else { throw HydrangeaNodeOperationError.serverUnavailable }
        return try admitted.get()
    }

    func rebuildSession(
        sessionID: String, projectUUID: UUID, repoPath: String, worktreePath: String,
        manifestID: String? = nil, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaRestoreOutcome {
        let admitted = await runtimeBox.withProducingRuntime { runtime in
            do {
                return Result<HydrangeaRestoreOutcome, any Error>.success(try await runtime.restoreWorktree(
                    projectRepoPath: repoPath, projectUUID: projectUUID, sessionID: sessionID,
                    at: worktreePath, manifestID: manifestID, candidates: candidates,
                    progress: progress))
            } catch {
                return Result<HydrangeaRestoreOutcome, any Error>.failure(error)
            }
        }
        guard let admitted else { throw HydrangeaNodeOperationError.serverUnavailable }
        return try admitted.get()
    }

    /// One on-demand collection pass for a project — the manual "Clean Up" counterpart to the
    /// replication producer's hourly, one-project-per-pass rotation.
    ///
    /// `fullModePolicy` is deliberately not a parameter: constructing one requires a fleet
    /// attestation read that only the producer holds, and a nil policy is exactly what the store's
    /// fail-closed refusal expects. So this seam can only ever run a mode that needs no
    /// authorization — `HydrangeaGarbageCollectionActivation.shippingMode`'s orphan collection —
    /// and cannot be used to
    /// smuggle an unauthorized `.full` pass in from the UI.
    func collectGarbageNow(
        projectUUID: UUID, now: Date
    ) async -> HydrangeaGCProjectReport? {
        await runtimeBox.withProducingRuntime { runtime in
            await runtime.collectGarbage(
                projectUUID: projectUUID,
                mode: HydrangeaGarbageCollectionActivation.shippingMode, now: now,
                fullModePolicy: nil)
        }
    }

    func runStorageEvictionPass(
        inventory: HydrangeaStorageInventorySnapshot?,
        connectedPeers: Set<String>,
        now: Date,
        inspectAll: Bool
    ) async -> HydrangeaEvictionPassReport? {
        await runtimeBox.withProducingRuntime { runtime in
            await runtime.runStorageEvictionPass(
                inventory: inventory,
                connectedPeers: connectedPeers,
                now: now,
                inspectAll: inspectAll)
        } ?? nil
    }

    /// Drop every store directory whose project this Mac no longer has — a deleted project's
    /// shards, which nothing has ever collected. `keeping` must be the app's **complete** project
    /// set, active and archived both: a project missing from it loses its entire history here.
    /// Returns the UUIDs actually evicted.
    ///
    /// Guarded rather than trusted: a `keeping` set that arrives empty is refused outright, because
    /// the one way this call can be catastrophically wrong — an inventory read that failed and
    /// returned nothing — is indistinguishable from "this Mac has no projects" at this seam, and
    /// the difference is every project's history.
    ///
    /// The pass runs against the peers currently known to be connected, not against an empty set.
    /// An empty set makes every replica-set member unreachable, so `min(2, replicaSet.count)`
    /// confirmations can never be gathered — which sounds safe but is the opposite: it is the
    /// reason this seam could delete a project's only remaining copies without a single peer ever
    /// being asked whether it held one.
    func evictOrphanProjectStores(keeping: Set<UUID>) async -> [UUID] {
        guard !keeping.isEmpty else { return [] }
        let connectedPeers = await runtimeBox.currentConnectedPeerIDs()
        let inventory = HydrangeaStorageInventorySnapshot(
            capturedAt: Date(),
            isComplete: true,
            ownedProjectUUIDs: keeping,
            // This legacy signature has no session rows. Protect every app-known project so it can
            // target only deleted/orphan directories while still using the policy pass.
            openProjectUUIDs: keeping,
            sessions: [])
        let report = await runStorageEvictionPass(
            inventory: inventory, connectedPeers: connectedPeers, now: inventory.capturedAt,
            inspectAll: true)
        return report?.evicted.map { [$0.projectUUID] } ?? []
    }
}
