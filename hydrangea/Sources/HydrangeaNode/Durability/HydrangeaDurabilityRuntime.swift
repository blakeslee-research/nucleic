import Foundation
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaCore

public struct HydrangeaDurabilityEscrowSeam: Sendable {
    public var prepareProjectKeyServiceMigration: (@Sendable () -> Void)?
    public var escrow: (@Sendable (HydrangeaCrypto.ProjectKey, UUID) throws -> Void)?
    public var recover: (@Sendable (UUID) throws -> HydrangeaCrypto.ProjectKey?)?
    /// Generation-aware escrow, bound onto custody after the service is constructed. A
    /// materialization reads whichever generation the origin's pin names, and a device that only
    /// knows how to ask for generation 1 cannot open content written after a rotation.
    public var escrowGeneration:
        (@Sendable (HydrangeaCrypto.ProjectKey, UUID, UInt64) throws -> Void)?
    public var recoverGeneration: (@Sendable (UUID, UInt64) throws -> HydrangeaCrypto.ProjectKey?)?
    /// Keep custody closed until AppStore reconstructs durable tombstones and suppression.
    public var startLatched: Bool
    /// The standalone `.live` route owns no AppStore startup coordinator, so it must carry its
    /// own verified reconstruction-and-release authority. AppStore supplies nil and performs its
    /// broader vault/ledger reconstruction before calling custody's release API itself.
    public var releaseStartupLatch:
        (@Sendable @MainActor (HydrangeaService) throws -> Void)?

    public init(
        prepareProjectKeyServiceMigration: (@Sendable () -> Void)?,
        escrow: (@Sendable (HydrangeaCrypto.ProjectKey, UUID) throws -> Void)?,
        recover: (@Sendable (UUID) throws -> HydrangeaCrypto.ProjectKey?)?,
        escrowGeneration: (
            @Sendable (HydrangeaCrypto.ProjectKey, UUID, UInt64) throws -> Void
        )? = nil,
        recoverGeneration: (
            @Sendable (UUID, UInt64) throws -> HydrangeaCrypto.ProjectKey?
        )? = nil,
        startLatched: Bool = true,
        releaseStartupLatch: (
            @Sendable @MainActor (HydrangeaService) throws -> Void
        )? = nil
    ) {
        self.prepareProjectKeyServiceMigration = prepareProjectKeyServiceMigration
        self.escrow = escrow
        self.recover = recover
        self.escrowGeneration = escrowGeneration
        self.recoverGeneration = recoverGeneration
        self.startLatched = startLatched
        self.releaseStartupLatch = releaseStartupLatch
    }

    /// Whether this seam belongs to a device that *makes* project keys, rather than one that only
    /// receives them. Exactly "it can escrow": the durability factory binds the producer inventory
    /// only to a producing seam, which is what keeps a runner that was handed a key bundle from
    /// turning itself into an escrow authority and re-publishing the fleet's keys as its own.
    public var producesProjectKeys: Bool { escrow != nil || escrowGeneration != nil }

    /// Whether custody bound to this seam may *mint* a project key. Deliberately the same fact as
    /// `producesProjectKeys` rather than a second switch: a device that cannot escrow a key it made
    /// has nowhere to put it and no way to tell the fleet it exists, so any key it minted would be
    /// content only it can read. Naming it separately is what lets custody enforce that instead of
    /// trusting every caller to check the seam first.
    public var canMintProjectKeys: Bool { producesProjectKeys }

    public static let live = makeLive(
        projectKeyServiceActivated: HydrangeaProjectKeyServiceMigration.newServiceActivated,
        startLatched: true,
        releaseStartupLatch: { service in
            try service.releaseStandaloneProjectKeyCustodyAfterReconstruction()
        })

    /// - Parameter runnerRecoverGeneration: A non-escrowing device's read-only source for a key it
    ///   was given — the runner credential vault (slice-4 §4.2). Supplied only where such a source
    ///   exists; a Mac with a Keychain ignores it and keeps `HydrangeaKeyEscrow`.
    public static func makeLive(
        projectKeyServiceActivated: Bool,
        runnerRecoverGeneration: (
            @Sendable (UUID, UInt64) throws -> HydrangeaCrypto.ProjectKey?
        )? = nil,
        startLatched: Bool = true,
        releaseStartupLatch: (
            @Sendable @MainActor (HydrangeaService) throws -> Void
        )? = nil
    ) -> HydrangeaDurabilityEscrowSeam {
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
            },
            escrowGeneration: { key, uuid, generation in
                try HydrangeaKeyEscrow.escrow(
                    key, projectUUID: uuid, generation: generation,
                    activated: projectKeyServiceActivated)
            },
            recoverGeneration: { uuid, generation in
                try HydrangeaKeyEscrow.recover(
                    projectUUID: uuid, generation: generation,
                    activated: projectKeyServiceActivated)
            },
            startLatched: startLatched,
            releaseStartupLatch: releaseStartupLatch)
        #else
        return .runner(
            recoverGeneration: runnerRecoverGeneration, startLatched: startLatched,
            releaseStartupLatch: releaseStartupLatch)
        #endif
    }

    /// A device that holds keys it was given and can mint none: both escrow closures nil, so
    /// custody's "never generates" stays literally true and `producesProjectKeys` is false.
    /// `recover` exists only so a pre-rotation caller asking for the unqualified key reaches the
    /// same source; generation 1 is spelled explicitly rather than left to custody's fallback.
    public static func runner(
        recoverGeneration: (@Sendable (UUID, UInt64) throws -> HydrangeaCrypto.ProjectKey?)?,
        startLatched: Bool = true,
        releaseStartupLatch: (
            @Sendable @MainActor (HydrangeaService) throws -> Void
        )? = nil
    ) -> HydrangeaDurabilityEscrowSeam {
        guard let recoverGeneration else {
            var seam = Self.none
            seam.startLatched = startLatched
            seam.releaseStartupLatch = releaseStartupLatch
            return seam
        }
        return HydrangeaDurabilityEscrowSeam(
            prepareProjectKeyServiceMigration: nil,
            escrow: nil,
            recover: { uuid in try recoverGeneration(uuid, 1) },
            escrowGeneration: nil,
            recoverGeneration: recoverGeneration,
            startLatched: startLatched,
            releaseStartupLatch: releaseStartupLatch)
    }

    public static let none = HydrangeaDurabilityEscrowSeam(
        prepareProjectKeyServiceMigration: nil, escrow: nil, recover: nil,
        escrowGeneration: nil, recoverGeneration: nil, startLatched: false,
        releaseStartupLatch: nil)
}

/// Synchronous identity seam used by owner-stamping core code. The unchecked conformance is
/// justified by the lock around the complete optional value and every access to it.
public final class HydrangeaOwnerDeviceIDProvider: @unchecked Sendable {
    private let lock = NSLock()
    private var deviceID: String?

    public init() {}

    public func install(_ deviceID: String) {
        precondition(!deviceID.isEmpty, "Hydrangea owner device ID must not be empty")
        lock.lock()
        self.deviceID = deviceID
        lock.unlock()
    }

    public func invalidate() {
        lock.lock()
        deviceID = nil
        lock.unlock()
    }

    public func value() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return deviceID
    }

    public func isResolved() -> Bool { value() != nil }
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
public protocol HydrangeaDurabilityRuntime: AnyObject, Sendable {
    var onHeadAdvanced: (@MainActor (HydrangeaHead) -> Void)? { get set }
    var onLockLedgerAdvanced: (@MainActor (HydrangeaHead) -> Void)? { get set }

    func tick(
        sessions: [HydrangeaService.SessionInput],
        projects: [HydrangeaService.ProjectInput],
        now: Date
    ) async
    /// The session half of a periodic pass. `projects` is the pass's whole live project inventory
    /// (session identity is canonicalized against it, and the dispatch barrier measures against
    /// it) — not the subset whose content the pass goes on to capture, which the producer leases
    /// and ticks one project at a time through ``tickProject(_:now:)``.
    ///
    /// Defaulted to the unfenced `tick` for test doubles only. A conformer that produces real
    /// project content MUST override both this and ``tickProject(_:now:)``; otherwise the
    /// producer's per-project fencing is not represented by the runtime.
    func tickSessions(
        _ sessions: [HydrangeaService.SessionInput],
        projects: [HydrangeaService.ProjectInput],
        now: Date
    ) async
    /// One project's content, under a reader lease the *caller* holds for exactly this call.
    ///
    /// Defaulted to nothing for test doubles only. A conformer that produces real project content
    /// MUST override both this and ``tickSessions(_:projects:now:)``; inheriting this default
    /// produces no project content, while routing it back through `tick` would lose the producer's
    /// per-project fencing and double-record a pass.
    func tickProject(_ project: HydrangeaService.ProjectInput, now: Date) async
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
    /// Re-cut an idle session's history chain against the project lane; the superseded bytes, or
    /// nil when nothing was compacted. `repoPath` is caller-supplied, as for `retireSession`.
    func compactSessionHistory(
        _ sessionID: String, project: HydrangeaService.ProjectInput, repoPath: String
    ) async -> UInt64?
    /// ``compactSessionHistory(_:project:repoPath:)`` that reports what happened (compacted,
    /// declined, estimated, skipped, whether a real pass ran) for the sweep's pacing and summary
    /// line. `allowStaging: false` judges from the ledger, the size floor and the estimate only.
    /// Defaulted for test doubles to the plain method with the verdict read off its answer.
    func judgeSessionHistoryCompaction(
        _ sessionID: String, project: HydrangeaService.ProjectInput, repoPath: String,
        allowStaging: Bool
    ) async -> HydrangeaCompactionJudgement
    /// Delete a session's streams this device heads, as tombstone heads; the number of streams
    /// retired, or nil when refused.
    func deleteSessionStreams(_ sessionID: String, project: HydrangeaService.ProjectInput) async
        -> Int?
    /// Sessions whose streams in `projectUUID` this device heads and has not deleted, chats deleted
    /// before deletion retired their streams included.
    func ownedSessionIDs(projectUUID: UUID) async -> [String]
    func fetchCopies(
        projectUUID: UUID, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaFetchOutcome
    func restoreWorktree(
        projectRepoPath: String, projectUUID: UUID, sessionID: String,
        at worktreePath: String, manifestID: String?, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaRestoreOutcome
    /// Reassemble a session's native transcript from its local chain (session resuscitation).
    func restoreNativeTranscript(
        projectUUID: UUID, sessionID: String, to fileURL: URL
    ) async throws -> String?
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
    /// This device's canonical project-key bundle, derived read-only from the durability-owned
    /// producer inventory plus a real custody read per generation (slice-4 §3.1). Nil when this
    /// runtime owns no inventory or the inventory is empty — a runtime is never coerced into
    /// minting a key to answer. Defaulted to nil so test doubles keep their current arity; a
    /// double that answers nil simply has nothing to distribute.
    func projectKeyBundle(producerDeviceID: String) async throws -> HydrangeaProjectKeyBundle?
    /// Record a per-project revoke through `throughGeneration` in the producer inventory, so the
    /// next bundle carries the tombstone. Defaulted to a no-op for the same reason.
    func purgeProjectKeys(projectUUID: UUID, throughGeneration: UInt64) async
    /// Re-close project-key custody before a reset while retaining the installed runtime. The live
    /// service advances its shared custody epoch; defaulted to a no-op for non-custody test doubles.
    func rearmStartupLatch()
    /// Install the observer fired whenever this runtime's durable producer key inventory *actually*
    /// advanced — committed enrollment, a real escrow recovery, rotation provisioning or
    /// activation, a revoke (slice-4 §3.3 trigger 3). This is how the node learns that the bundle
    /// it would seal is no longer the one it last sealed, instead of resealing on a timer or on
    /// every reconnect. Carries no key material: the recipient re-reads `projectKeyBundle`.
    ///
    /// Last writer wins — the node installs exactly one. Defaulted to a no-op so test doubles keep
    /// their current arity; a double that never fires simply never schedules a resync.
    func setProjectKeyInventoryObserver(_ observer: @escaping @MainActor () -> Void) async
    /// The concrete service behind this runtime, when the runtime is one.
    ///
    /// The single seam by which node-owned collaborators that the protocol deliberately does not
    /// model — currently the project mutation fence — reach the service. A protocol requirement
    /// rather than an extension-only convenience because the box holds an existential: a default
    /// on an extension alone would dispatch statically and answer nil for every conformer,
    /// including the live one. Defaulted to nil so test doubles keep their current arity.
    var hydrangeaService: HydrangeaService? { get async }
}

extension HydrangeaDurabilityRuntime {
    public func tickSessions(
        _ sessions: [HydrangeaService.SessionInput],
        projects: [HydrangeaService.ProjectInput],
        now: Date
    ) async {
        await tick(sessions: sessions, projects: projects, now: now)
    }
    public func tickProject(_ project: HydrangeaService.ProjectInput, now: Date) async {}
    public func compactSessionHistory(
        _ sessionID: String, project: HydrangeaService.ProjectInput, repoPath: String
    ) async -> UInt64? { nil }
    public func judgeSessionHistoryCompaction(
        _ sessionID: String, project: HydrangeaService.ProjectInput, repoPath: String,
        allowStaging: Bool
    ) async -> HydrangeaCompactionJudgement {
        guard let superseded = await compactSessionHistory(
            sessionID, project: project, repoPath: repoPath)
        else { return .skipped }
        return HydrangeaCompactionJudgement(
            verdict: .compacted(supersededBytes: superseded), ranRealPass: true)
    }
    public func deleteSessionStreams(_ sessionID: String, project: HydrangeaService.ProjectInput) async
        -> Int? { nil }
    public func ownedSessionIDs(projectUUID: UUID) async -> [String] { [] }
    public func restoreNativeTranscript(
        projectUUID: UUID, sessionID: String, to fileURL: URL
    ) async throws -> String? { nil }
    public func runStorageEvictionPass(
        inventory: HydrangeaStorageInventorySnapshot?, connectedPeers: Set<String>,
        now: Date, inspectAll: Bool
    ) async -> HydrangeaEvictionPassReport? { nil }
    public func reconcileHoldingLedgers(now: Date) async {}
    public func recoverPendingEvictions() async -> [UUID] { [] }
    public func evictionRecoveryCounts() async -> (recovered: Int, unresolved: Int) { (0, 0) }
    public func locallyEvictedProjects() async -> Set<UUID>? { nil }
    public func reevaluateBudget() async {}
    public func projectKeyBundle(
        producerDeviceID: String
    ) async throws -> HydrangeaProjectKeyBundle? { nil }
    public func purgeProjectKeys(projectUUID: UUID, throughGeneration: UInt64) async {}
    public func rearmStartupLatch() {}
    public func setProjectKeyInventoryObserver(_ observer: @escaping @MainActor () -> Void) async {}
    public var hydrangeaService: HydrangeaService? { get async { nil } }
}

public struct HydrangeaDurabilityRuntimeFactory: Sendable {
    public var makeRuntime: @Sendable @MainActor (
        _ root: URL,
        _ escrow: HydrangeaDurabilityEscrowSeam,
        _ ownerDeviceID: HydrangeaOwnerDeviceIDProvider
    ) throws -> any HydrangeaDurabilityRuntime

    /// The node's single project fence, carried on the factory rather than threaded through
    /// `makeRuntime`: `installIfNeeded` is reached from the producer's start-up path, which has no
    /// business knowing about project arbitration, and every existing factory literal keeps its
    /// arity. `HydrangeaNode.init` sets this to the one instance it created; nil only in harnesses
    /// that never construct a node.
    public var projectMutationFence: HydrangeaProjectMutationFence? = nil

    /// No `usageProvider` here on purpose: the service measures the store itself (strict total
    /// usage plus the counted-against-cap allow-list). The injection seam exists for tests, and
    /// leaving it nil in production used to mean the live runtime reported *no* usage at all — an
    /// Optimized Mac then advertised a full budget it did not have.
    public static let live = HydrangeaDurabilityRuntimeFactory { root, escrow, ownerDeviceID in
        let service = HydrangeaService(
            root: root,
            escrow: escrow.escrow,
            recover: escrow.recover,
            // Non-trapping on purpose. The box installs and warms the service before the server
            // generation has resolved the identity — `reconcileServerIfNeeded` starts durability
            // first and installs the provider only after loading the identity — and the first
            // Optimized build trapped here on every launch that found an existing store. The
            // service reads the provider live, fails closed on nil, and keeps the gate itself on
            // its owner-stamping paths (`HydrangeaService.requireOwnerDeviceID()`).
            ownerDeviceID: { ownerDeviceID.value() },
            startLatched: escrow.startLatched)
        // The live store never walks a project inline to measure it (1041: four strict walks inside
        // the install took it from 3.8 s to 30 s). Set before anything can read usage; synchronous.
        service.store.setUsageMeasurementDeferred(true)
        // Bound after construction rather than threaded through `init`: the generation-aware pair
        // is only reachable where the Keychain is, and every other construction site of the
        // service keeps its present arity.
        service.custody.bindGenerationAware(
            escrow: escrow.escrowGeneration, recover: escrow.recoverGeneration)
        // The same fact, enforced one level down. Leaving mint authority to the callers meant a
        // runner reaching any enrolment path minted a random generation 1 for a project it does not
        // own and produced content under it that nobody else — the project's real owner included —
        // could open. Custody now refuses, so a missed check fails closed instead of silently.
        service.custody.bindMintAuthority(canMintProjectKeys: escrow.canMintProjectKeys)
        // Only a device that escrows keys keeps an inventory of the keys it produces. A runner
        // reaches this path with a recover-only seam, and installing an inventory there would let
        // a key it was *given* come back out as a bundle it claims to own (slice-4 §3.1).
        if escrow.producesProjectKeys {
            service.installProjectKeyInventory(
                HydrangeaProjectKeyProducerInventory(root: root))
        }
        // `.live` outside AppStore carries this authority and either proves reconstruction before
        // release or makes runtime construction fail. A latched seam with no closure is AppStore's
        // explicit contract: its startup coordinator owns the vault, credential ledger and v49
        // cleanup obligation that this Core-only factory cannot reconstruct.
        if let releaseStartupLatch = escrow.releaseStartupLatch {
            try releaseStartupLatch(service)
        }
        return service
    }
}

/// Process-lifetime runtime holder and the single admission/drain barrier for owner-stamping
/// writes. Reads and replication use `withRuntime`; only producing calls use the gated variant.
public actor HydrangeaDurabilityRuntimeBox {
    private var runtime: (any HydrangeaDurabilityRuntime)?
    private var ownerDeviceID: HydrangeaOwnerDeviceIDProvider?
    private var cachedPolicy: HydrangeaDurabilityPolicy?
    private var cachedPlacementRoster: HydrangeaPlacementRosterSnapshot?
    private var connectedPeerIDs: Set<String> = []
    private var acceptingProduction = false
    private var evictionRecovery: (recovered: Int, unresolved: Int) = (0, 0)
    private var producingOperations = 0
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    /// The trace root's replication (C3 §3.2), installed by the node at construction: every
    /// replication seam already holds this box, so this is how they route `trace` heads.
    public nonisolated let traceReplication = HydrangeaTraceReplicationSlot()

    /// The newest storage policy, for the trace root's admission against the one disk cap.
    public func currentPolicy() -> HydrangeaDurabilityPolicy? { cachedPolicy }

    public func installIfNeeded(
        factory: HydrangeaDurabilityRuntimeFactory,
        root: URL,
        escrow: HydrangeaDurabilityEscrowSeam,
        ownerDeviceID: HydrangeaOwnerDeviceIDProvider
    ) async throws {
        guard runtime == nil else { return }
        escrow.prepareProjectKeyServiceMigration?()
        let installed = try await factory.makeRuntime(root, escrow, ownerDeviceID)
        // Hand the node's single project fence to the service before anything can produce with it.
        // It has to happen here rather than in the factory literal because the fence is the node's,
        // not the runtime's: every existing factory literal keeps its arity, and a harness that
        // never built a node simply leaves it nil — which the dispatch barrier refuses on
        // (`.fenceUnavailable`) rather than capturing unfenced.
        if let fence = factory.projectMutationFence, let service = await installed.hydrangeaService
        {
            await MainActor.run { service.projectMutationFence = fence }
        }
        // C3: the trace root's bytes count against the same cap as the service's own store.
        if let service = await installed.hydrangeaService {
            await service.setAuxiliaryUsage { [slot = traceReplication] in
                await slot.current?.strictUsage()
            }
            // The trace root restores and re-measures its own accounts; the budget is evaluated
            // again when they land (or are dropped) there too, and the termination flush covers it.
            if let trace = traceReplication.current {
                // The trace root defers its measures too, before its first read (the service's
                // `setAuxiliaryUsage` provider above is what first asks it).
                trace.store.shards.setUsageMeasurementDeferred(true)
                await service.bindAuxiliaryUsageVerification(of: trace.store.shards)
            }
        }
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

    public func updatePolicy(_ policy: HydrangeaDurabilityPolicy) async {
        guard cachedPolicy.map({ policy.revision >= $0.revision }) ?? true else { return }
        cachedPolicy = policy
        guard runtime != nil else { return }
        var applied: HydrangeaDurabilityPolicy?
        while applied != cachedPolicy, let newest = cachedPolicy {
            await withRuntime { runtime in await runtime.updatePolicy(newest) }
            applied = newest
        }
    }

    public func replacePlacementRoster(_ roster: HydrangeaPlacementRosterSnapshot) async {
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
    public func updatePeerConnections(_ connections: [String: Bool]) async {
        for (peer, connected) in connections {
            if connected {
                connectedPeerIDs.insert(peer)
            } else {
                connectedPeerIDs.remove(peer)
            }
        }
        await withRuntime { runtime in await runtime.updatePeerConnections(connections) }
    }

    public func currentConnectedPeerIDs() -> Set<String> { connectedPeerIDs }

    public func startProducing() { acceptingProduction = true }

    public func producerIsRunning() -> Bool { acceptingProduction && runtime != nil }

    public func beginStoppingProduction() { acceptingProduction = false }

    public func rearmStartupLatch() async {
        _ = await withRuntime { runtime in runtime.rearmStartupLatch() }
    }

    public func drainProducingOperations() async {
        guard producingOperations > 0 else { return }
        await withCheckedContinuation { drainWaiters.append($0) }
    }

    /// Install-time crash-recovery counts, for the storage diagnostics snapshot.
    public func evictionRecoveryCounts() -> (recovered: Int, unresolved: Int) { evictionRecovery }

    public func withProducingRuntime<Result: Sendable>(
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

    public func withRuntime<Result: Sendable>(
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
    public var hydrangeaService: HydrangeaService? { self }

    public func setProjectKeyInventoryObserver(_ observer: @escaping @MainActor () -> Void) async {
        onProjectKeyInventoryChanged = observer
    }

    public func updatePolicy(_ policy: HydrangeaDurabilityPolicy) async {
        await updatePolicy(HydrangeaServiceStoragePolicy(
            role: policy.role,
            capBytes: policy.capBytes,
            snapshotSeconds: policy.snapshotSeconds,
            revision: policy.revision))
    }

    public func manifestBlob(id: String, projectUUID: UUID) async -> Data? {
        await store.manifestBlob(id: id, projectUUID: projectUUID)
    }

    public func shardBlob(id: String, projectUUID: UUID) async -> Data? {
        await store.shard(id: id, projectUUID: projectUUID)
    }

    public func remoteLockAuthority(projectUUID: UUID, localDeviceID: String?) async -> String? {
        let key = HydrangeaStreamKey(
            projectUUID: projectUUID,
            stream: .lock,
            sessionID: nil)
        guard let head = await store.heads(projectUUID: projectUUID)[key] else { return nil }
        // A head whose manifest cannot be read yet (not back-filled, key absent) carries no
        // attribution: it is reported as `HydrangeaLockChainHead.unreadable`, never as "nobody"
        // (OPT-1.5 review F11, fail closed). `HydrangeaLockAuthority.anotherAuthorityMayExist` turns
        // it into "another host may be the authority" while another roster member exists.
        guard let manifest = try? await store.manifest(
            id: head.manifestID, projectUUID: projectUUID)
        else { return HydrangeaLockChainHead.unreadable }
        guard manifest.ownerDeviceID != localDeviceID else { return nil }
        return manifest.ownerDeviceID
    }

    public func lockFenceSatisfied(
        _ heads: [HydrangeaHead], projectRoots: [UUID: String]
    ) async -> Bool {
        await makeLockFence(repoPath: { projectRoots[$0] }).satisfied(heads)
    }

    public func runStorageEvictionPass(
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

    public func knownStoreProjects() async -> [UUID] {
        await store.knownProjects()
    }

    public func evictStoreProject(_ projectUUID: UUID) async {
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
public actor HydrangeaNodeDurabilityPort {
    private let runtimeBox: HydrangeaDurabilityRuntimeBox

    public init(runtimeBox: HydrangeaDurabilityRuntimeBox) { self.runtimeBox = runtimeBox }

    public func producerIsRunning() async -> Bool { await runtimeBox.producerIsRunning() }

    public func produceSessionHistoryNow(
        _ session: HydrangeaService.SessionInput
    ) async -> HydrangeaHead? {
        await runtimeBox.withProducingRuntime { runtime in
            await runtime.produceSessionHistoryNow(session)
        } ?? nil
    }

    public func produceBaseHistoryNow(
        _ project: HydrangeaService.ProjectInput, branch: String?
    ) async -> HydrangeaHead? {
        await runtimeBox.withProducingRuntime { runtime in
            await runtime.produceBaseHistoryNow(project, branch: branch)
        } ?? nil
    }

    /// The §4.1 dispatch capture barrier, exposed as an operation. `nil` means there is no
    /// producing runtime (or no concrete service behind it) — the "capture unavailable" case the
    /// caller must treat exactly like a typed ineligibility rather than as a pin. A `.failure`
    /// carries the service's `HydrangeaProjectCaptureError` verbatim so the caller can map each
    /// case to its own honest outcome.
    public func captureProjectForDispatch(
        _ project: HydrangeaService.ProjectInput
    ) async -> Result<HydrangeaMaterializationPin, any Error>? {
        await runtimeBox.withProducingRuntime { runtime in
            guard let service = await runtime.hydrangeaService else {
                return Result<HydrangeaMaterializationPin, any Error>?.none
            }
            do {
                return .success(try await service.captureProjectForDispatch(project))
            } catch {
                return .failure(error)
            }
        } ?? nil
    }

    /// Read the validated pin already present in the local writer lane. Unlike capture this never
    /// produces, but it uses the same producing-runtime admission so a stopped service cannot make
    /// the cockpit advertise materialization from stale on-disk state.
    public func existingDurablePin(
        for project: HydrangeaService.ProjectInput
    ) async -> Result<HydrangeaMaterializationPin?, any Error>? {
        await runtimeBox.withProducingRuntime { runtime in
            guard let service = await runtime.hydrangeaService else {
                return Result<HydrangeaMaterializationPin?, any Error>?.none
            }
            do {
                return .success(try await service.existingDurablePin(for: project))
            } catch {
                return .failure(error)
            }
        } ?? nil
    }

    /// The §5 repository half of a materialization, exposed as an operation. `nil` carries the
    /// same meaning it does for capture — no producing runtime, so there is no engine to ask —
    /// and the caller must journal that as a failure rather than proceeding as if nothing
    /// happened. A `.failure` carries the engine's own error verbatim.
    public func materializeProject(
        _ request: HydrangeaProjectMaterializationRequest,
        progress: @escaping @Sendable (HydrangeaAcquisitionJournalPhase) async -> Void
    ) async -> Result<HydrangeaMaterializedProject, any Error>? {
        await runtimeBox.withProducingRuntime { runtime in
            guard let service = await runtime.hydrangeaService else {
                return Result<HydrangeaMaterializedProject, any Error>?.none
            }
            do {
                return .success(
                    try await service.materializeProject(request, progress: progress))
            } catch {
                return .failure(error)
            }
        } ?? nil
    }

    /// §6.2/§7.1 revalidation: both stored heads at the pinned positions, and every promised
    /// object live in this repository with the right type.
    public func verifyAppliedPin(
        _ pin: HydrangeaMaterializationPin, projectID: ProjectID, repositoryPath: String
    ) async -> Result<HydrangeaAppliedPinVerification, any Error>? {
        await runtimeBox.withProducingRuntime { runtime in
            guard let service = await runtime.hydrangeaService else {
                return Result<HydrangeaAppliedPinVerification, any Error>?.none
            }
            do {
                return .success(
                    try await service.verifyAppliedPin(
                        pin, projectID: projectID, repositoryPath: repositoryPath))
            } catch {
                return .failure(error)
            }
        } ?? nil
    }

    /// §6.2 re-dirty: replay the pinned root snapshot onto a freshly cut worktree that is already
    /// sitting on `pin.headTipSHA`. The last step before an agent may see the checkout.
    ///
    /// Takes the whole pin rather than a bare `(projectUUID, manifestID)` pair because the root
    /// lane carries its own key generation: a snapshot written after a rotation is unreadable with
    /// generation 1, and a replay that quietly read the wrong generation would hand the agent an
    /// empty tree instead of an error.
    public func redirtyExistingWorktree(
        _ pin: HydrangeaMaterializationPin, at worktreePath: String
    ) async -> Result<Void, any Error>? {
        await runtimeBox.withProducingRuntime { runtime in
            guard let service = await runtime.hydrangeaService else {
                return Result<Void, any Error>?.none
            }
            do {
                try await service.redirtyMaterializedWorktree(pin, at: worktreePath)
                return .success(())
            } catch {
                return .failure(error)
            }
        } ?? nil
    }

    /// Live project convergence: every other writer's validated pin this device holds lanes for.
    /// `nil` means no producing runtime, exactly as for ``existingDurablePin(for:)``.
    public func followablePins(
        projectUUID: UUID
    ) async -> Result<[HydrangeaMaterializationPin], any Error>? {
        await runtimeBox.withProducingRuntime { runtime in
            guard let service = await runtime.hydrangeaService else {
                return Result<[HydrangeaMaterializationPin], any Error>?.none
            }
            do {
                return .success(try await service.followablePins(projectUUID: projectUUID))
            } catch {
                return .failure(error)
            }
        } ?? nil
    }

    /// Live project convergence: index a followed pin's objects into `repositoryPath` without
    /// moving a ref or touching a working tree.
    public func applyFollowedPinObjects(
        _ pin: HydrangeaMaterializationPin, repositoryPath: String
    ) async -> Result<HydrangeaPinnedCheckoutObjects, any Error>? {
        await runtimeBox.withProducingRuntime { runtime in
            guard let service = await runtime.hydrangeaService else {
                return Result<HydrangeaPinnedCheckoutObjects, any Error>?.none
            }
            do {
                return .success(
                    try await service.applyFollowedPinObjects(
                        pin, repositoryPath: repositoryPath))
            } catch {
                return .failure(error)
            }
        } ?? nil
    }

    /// Watcher-triggered capture (B5 phase 2): ``HydrangeaService/captureNow(projectUUID:sessionID:project:session:now:)``
    /// on the producing runtime. `nil` means no producing runtime; `false`, capture not admitted.
    /// The caller holds the session's capture claim or the project's reader lease.
    public func captureNow(
        project: HydrangeaService.ProjectInput, session: HydrangeaService.SessionInput?,
        now: Date
    ) async -> Bool? {
        await runtimeBox.withProducingRuntime { runtime in
            guard let service = await runtime.hydrangeaService else { return Bool?.none }
            return await service.captureNow(
                projectUUID: project.uuid, sessionID: session?.sessionID,
                project: project, session: session, now: now)
        } ?? nil
    }

    public func fetchCopies(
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

    public func rebuildSession(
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
    public func collectGarbageNow(
        projectUUID: UUID, now: Date
    ) async -> HydrangeaGCProjectReport? {
        await runtimeBox.withProducingRuntime { runtime in
            await runtime.collectGarbage(
                projectUUID: projectUUID,
                mode: HydrangeaGarbageCollectionActivation.shippingMode, now: now,
                fullModePolicy: nil)
        }
    }

    public func runStorageEvictionPass(
        inventory: HydrangeaStorageInventorySnapshot?,
        connectedPeers: Set<String>,
        now: Date,
        inspectAll: Bool
    ) async -> HydrangeaEvictionPassReport? {
        let report = await runtimeBox.withProducingRuntime { runtime in
            await runtime.runStorageEvictionPass(
                inventory: inventory,
                connectedPeers: connectedPeers,
                now: now,
                inspectAll: inspectAll)
        } ?? nil
        // Eviction drops the project from both roots (C3 §3.2).
        if let evicted = report?.evicted {
            await runtimeBox.traceReplication.current?.evict(projects: [evicted.projectUUID])
        }
        return report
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
    public func evictOrphanProjectStores(keeping: Set<UUID>) async -> [UUID] {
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
