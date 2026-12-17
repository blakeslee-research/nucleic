import Foundation
import HydrangeaProtocol

// os.Logger on Darwin; the stderr shim in Support/PortableLogging.swift elsewhere.
#if canImport(os)
import os
#endif

private let compactionLog = Logger(subsystem: "com.nucleic", category: "storage")

private func reportHydrangeaKeyReadDiagnostic(_ diagnostic: HydrangeaKeyReadDiagnostic) {
    HydrangeaKeyReadDiagnosticSink.report(diagnostic)
}

public struct HydrangeaServiceStoragePolicy: Sendable, Equatable {
    public let role: HydrangeaStorageRole
    public let capBytes: UInt64?
    public let snapshotSeconds: Int
    public let revision: UInt64

    public init(
        role: HydrangeaStorageRole,
        capBytes: UInt64?,
        snapshotSeconds: Int,
        revision: UInt64
    ) {
        self.role = role
        self.capBytes = capBytes
        self.snapshotSeconds = snapshotSeconds
        self.revision = revision
    }
}

public enum HydrangeaServiceError: Error, Sendable, Equatable {
    case offline
}

public enum HydrangeaRestoreOutcome: Sendable, Equatable {
    case restored(HydrangeaRestore.RestoredSession)
    case needsDirectLink(HydrangeaDirectLinkRequirement)
    case nothingToRestore
}

public enum HydrangeaFetchOutcome: Sendable, Equatable {
    case current
    case needsDirectLink(HydrangeaDirectLinkRequirement)
    case nothingToFetch
}

/// Whether this device may still *produce* into a project's chains, and if not, why (§7.3.1).
///
/// One predicate for every capture path there is. They used to disagree: the periodic producer pass
/// filtered locally-evicted projects and the turn-boundary capture did not, so a project this
/// device had just evicted under pressure started a fresh generation-1 chain the moment the user
/// typed into it — re-anchoring the directory the pass had reclaimed, and orphaning the mesh's
/// copies behind a chain that no longer descends from them.
public enum HydrangeaCaptureAdmission: String, Sendable, Equatable {
    /// Capture may proceed.
    case admitted
    /// This device evicted the project and has not back-filled it; its data lives on the mesh.
    case blockedLocallyEvicted
    /// The eviction history could not be read and the project shows no head to reason from.
    /// Unknown eviction state is not permission (§13, fail-closed).
    case blockedHistoryUnreadable
    /// The eviction history could not be read and the project's heads cannot be shown to be this
    /// device's own — no project key, or a head some other device owns.
    case blockedUnverifiableHead
}

/// Why a dispatch-time project capture did not happen — the typed vocabulary
/// ``HydrangeaService/captureProjectForDispatch(_:)`` refuses with.
///
/// Every case here is an *expected* answer, not a failure: a project the user has archived, a
/// checkout mid-rebase, a working tree that would not sit still. Ordinary I/O, crypto, store and
/// Git failures propagate unchanged rather than being folded in here, because those are bugs or
/// broken disks and deserve their own diagnosis. Nothing in this enum is ever encoded as a string,
/// and no refusal returns a stale or partial pin.
public enum HydrangeaProjectCaptureError: Error, Sendable, Equatable {
    public enum Ineligibility: Sendable, Equatable {
        /// Missing from the service's latest active registered project inventory. This includes
        /// archived, remote-projection-only, and ephemeral projects.
        case notAdmitted
        case notGitWorktree
        case bareRepository
        case shallowRepository
        case partialClone
        case gitLFS
        case detachedHEAD
        case operationInProgress(String)
        case unmergedIndex
        case captureBlocked(HydrangeaCaptureAdmission)
        case ownerUnavailable
        case projectKeyUnavailable
        /// No project mutation fence is installed on this service, so the waiting reader lease a
        /// dispatch capture must hold cannot be taken. Refusing is the only honest answer: the
        /// alternative is a capture that races integration and session transfer with nothing
        /// arbitrating it, which is precisely the barrier this lease exists to provide. Reachable
        /// only in harnesses that never construct a node — ``HydrangeaNode`` always installs one.
        case fenceUnavailable
        /// This service's ``HydrangeaService/projectContentPolicy`` does not extend project-content
        /// production to this project yet. Under the shipping `.localOnlyProjects` policy that is
        /// every cloned project: the delivery plan defers their full-history base to its
        /// all-enrolled slice, so what this device holds for them is still a thin pack negated
        /// against `origin/<default>` — objects a receiving device is not promised and may never
        /// be able to fetch. Refusing is the honest answer; the project is still captured on the
        /// legacy path, it simply yields no pin.
        case projectContentPolicyExcluded
        /// The project's configured default branch does not resolve in its checkout, so the ref a
        /// pin must promise first does not exist. Carries the short branch name as configured.
        case defaultBranchMissing(String)
        case historyCaptureBudgetExceeded(
            dimension: HydrangeaProjectHistoryBudgetDimension,
            limit: UInt64,
            observedAtLeast: UInt64)
    }

    case ineligible(Ineligibility)
    /// Three complete attempts (the initial attempt plus two retries) observed different state.
    case captureBusy
}

/// The host-side Hydrangea orchestrator owned by the complete node
/// (docs/HYDRANGEA_SHARDING.md §15 phase 3). It contains
/// one store + key custody + producer + (when the mesh is up) a sync coordinator. Hydrangea is **mandatory**
/// (D17): the producer runs whenever the app runs — a mesh of one still snapshots locally
/// (that alone powers the restore browser); replication activates when peers exist.
///
/// The selected owner's data-source adapter resolves *what* to snapshot each pass and hands
/// it in as plain inputs; this service owns cadence, enrollment gating, key custody, and the
/// produce → head-advance pipeline. Enrollment is per-repo-shape *inability*, never a
/// preference (§17.6): shallow/partial/LFS repos surface `blocked(reason)` and are skipped.
@MainActor
public final class HydrangeaService {
    // MARK: - Inputs (resolved by the selected owner per pass)

    public struct ProjectInput: Codable, Sendable, Equatable {
        public let uuid: UUID
        public let displayName: String
        public let rootPath: String
        public let defaultBranch: String

        public init(
            uuid: UUID, displayName: String, rootPath: String, defaultBranch: String
        ) {
            self.uuid = uuid
            self.displayName = displayName
            self.rootPath = rootPath
            self.defaultBranch = defaultBranch
        }

        private enum CodingKeys: String, CodingKey {
            case uuid, displayName, rootPath, defaultBranch
        }
    }

    public struct SessionInput: Codable, Sendable, Equatable {
        public let sessionID: String
        public let worktreePath: String
        public let branch: String
        public let baseSHA: String?
        public let project: ProjectInput
        /// The agent CLI's resume file + its backend session id, when the session has one —
        /// the `nativeTranscript` stream's source (§6.5).
        public let nativeTranscriptURL: URL?
        public let backendSessionID: String?
        /// The session fence's generation (AGENT_RESUSCITATION §4): the generation this device's
        /// manifests for the session carry, so a resuscitated chain outranks the dead owner's.
        public let ownerGeneration: UInt64

        public init(
            sessionID: String, worktreePath: String, branch: String, baseSHA: String?,
            project: ProjectInput, nativeTranscriptURL: URL? = nil,
            backendSessionID: String? = nil,
            ownerGeneration: UInt64 = SessionOwnership.baselineGeneration
        ) {
            self.sessionID = sessionID
            self.worktreePath = worktreePath
            self.branch = branch
            self.baseSHA = baseSHA
            self.project = project
            self.nativeTranscriptURL = nativeTranscriptURL
            self.backendSessionID = backendSessionID
            self.ownerGeneration = ownerGeneration
        }

        private enum CodingKeys: String, CodingKey {
            case sessionID, worktreePath, branch, baseSHA, project
            case nativeTranscriptURL, backendSessionID, ownerGeneration
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            sessionID = try c.decode(String.self, forKey: .sessionID)
            worktreePath = try c.decode(String.self, forKey: .worktreePath)
            branch = try c.decode(String.self, forKey: .branch)
            baseSHA = try c.decodeIfPresent(String.self, forKey: .baseSHA)
            project = try c.decode(ProjectInput.self, forKey: .project)
            nativeTranscriptURL = try c.decodeIfPresent(URL.self, forKey: .nativeTranscriptURL)
            backendSessionID = try c.decodeIfPresent(String.self, forKey: .backendSessionID)
            // An input written before the fence carries no generation: it is the baseline.
            ownerGeneration = try c.decodeIfPresent(UInt64.self, forKey: .ownerGeneration)
                ?? SessionOwnership.baselineGeneration
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(sessionID, forKey: .sessionID)
            try c.encode(worktreePath, forKey: .worktreePath)
            try c.encode(branch, forKey: .branch)
            try c.encodeIfPresent(baseSHA, forKey: .baseSHA)
            try c.encode(project, forKey: .project)
            try c.encodeIfPresent(nativeTranscriptURL, forKey: .nativeTranscriptURL)
            try c.encodeIfPresent(backendSessionID, forKey: .backendSessionID)
            // Omitted at the baseline, so every session that was never resuscitated or moved
            // encodes exactly as it did before the fence.
            if ownerGeneration != SessionOwnership.baselineGeneration {
                try c.encode(ownerGeneration, forKey: .ownerGeneration)
            }
        }

        /// This input over `project`, every other field carried, so canonicalizing a project
        /// can never drop a later-added field such as the generation.
        public func with(project: ProjectInput) -> SessionInput {
            SessionInput(
                sessionID: sessionID, worktreePath: worktreePath, branch: branch,
                baseSHA: baseSHA, project: project, nativeTranscriptURL: nativeTranscriptURL,
                backendSessionID: backendSessionID, ownerGeneration: ownerGeneration)
        }
    }

    public enum Enrollment: Sendable, Equatable {
        case enrolled
        /// An honest inability (repo shape), not an opt-out — surfaced, never silent (§13).
        case blocked(reason: String)
    }

    /// Which enrolled projects take the segmented self-contained project-content path — marked
    /// `full` history for both promised branches, the nil-session root checkout, the reseed, and
    /// the materialization pin that rests on all three.
    ///
    /// This is a *delivery* boundary, not a preference. Removing the origin negative for a cloned
    /// project means packing its entire graph from the root commit, which is the all-enrolled
    /// slice's work and its risk; until that slice lands, a cloned project keeps the legacy
    /// single thin-pack base it has always had rather than half of a new one. A project excluded
    /// here is never materialization-ready and refuses a dispatch capture with
    /// ``HydrangeaProjectCaptureError/Ineligibility/projectContentPolicyExcluded``.
    public enum ProjectContentPolicy: Sendable, Equatable {
        /// Ship default: only projects with no remote (``HydrangeaManifest/ProjectRef/localOnly``)
        /// take the new path. They already have no origin to negate against, so their base is
        /// whole-graph either way and the new path costs them nothing they were not already paying.
        case localOnlyProjects
        /// Every enrolled project takes the new path. The all-enrolled slice flips the default.
        case allEnrolledProjects
    }

    // MARK: - State

    public let store: HydrangeaShardStore
    public let custody: HydrangeaKeyCustody
    private let snapshotter: HydrangeaSnapshotter
    private let git: GitRunner
    /// This device's id, or nil while the node has not yet loaded the host identity — or has
    /// invalidated it for a transports restart. Read once at every producing entry point, so a
    /// pass runs with one owner or not at all (`productionSkippedWithoutOwner`); every other path
    /// treats nil as unknown and fails closed. Never a trap: 0.8.1 (996) trapped here on launch.
    private let ownerDeviceID: @Sendable () -> String?
    private let storagePolicyState: HydrangeaStoragePolicy
    private var policy: HydrangeaServiceStoragePolicy?
    private var lastBudget: HydrangeaStorageBudgetSnapshot?
    private var selfAlwaysOn: Bool
    /// Test seam only. Production leaves this nil and the service measures its own store — see
    /// ``currentUsage()``.
    private let usageProvider: (@Sendable () async -> (total: UInt64, counted: UInt64)?)?
    /// Bytes held outside the service's own store that count against the same cap: the node's
    /// `hydrangea-trace/` root (C3 §3.2). Per project, so the same holding-ledger allow-list
    /// decides what counts. No provider adds nothing. An answer of nil means the root's usage is
    /// unknown (a project not yet measured, or an unreadable root): the budget's ``currentUsage()``
    /// then answers unknown too, while ``strictCombinedUsage()`` (a display and admission read
    /// that must not stall on a trace root) adds nothing.
    private var auxiliaryUsage: (@Sendable () async -> HydrangeaStoreTotalUsage?)?
    /// An injected provider (tests, embedders) is called inline on every evaluation, exactly as
    /// before. Nil on the default path, which reads ``volumeFreeCache`` instead: the volume query
    /// is a synchronous XPC round trip to the CacheDelete daemon (hang 2026-11-10T22-47-52Z held
    /// the main thread in it for 1.8 s+), so the main actor never makes it.
    private let volumeFreeProvider: (@Sendable () -> UInt64?)?
    private var volumeFreeCache: HydrangeaVolumeFreeCache?
    /// A change handler hop is queued and has not started yet: a burst of changes costs one
    /// evaluation.
    private var volumeFreeRerunQueued = false
    private var placementRoster: HydrangeaPlacementRosterSnapshot?
    /// The local inputs to this member's hold and admission decisions as last applied. A change
    /// can turn a chain declined as not-assigned, or deferred for disk cap or bulk, into one this
    /// member should now hold — so it re-offers what peers already reported instead of waiting
    /// for the next periodic reconcile.
    private struct PlacementInputs: Equatable {
        let role: HydrangeaStorageRole?
        let capBytes: UInt64?
        let acceptsNewPlacements: Bool
        let alwaysOn: Bool
    }
    private var lastPlacementInputs: PlacementInputs?
    /// Single-flight, coalescing: a burst of setting changes costs one pass plus at most one more.
    private var replicationRefreshTask: Task<Void, Never>?
    private var replicationRefreshRequested = false
    private var reofferRequested = false
    /// An increment is durable before its parentless checkpoint is. Reuse that allocated epoch
    /// only during this process lifetime while publication is retried; after a restart the absence
    /// of an exact local/peer lane is treated as loss and increments again.
    private var pendingProjectWriterEpochs: [UUID: UInt64] = [:]

    private var cadences: [String: HydrangeaCadence] = [:]
    private var lastTicked: [String: Date] = [:]
    /// Project-content cadence, beside the session cadence above and never merged with it: a
    /// project's root checkout and base history move on their own schedule (an editor save, a
    /// `git pull`, a branch switch), none of which is a session tick, and a project with no live
    /// session at all still has to be captured.
    private var projectCadences: [UUID: HydrangeaCadence] = [:]
    private var projectLastTicked: [UUID: Date] = [:]
    /// The canonical active project inventory of the most recent `tick(sessions:projects:now:)`.
    /// It is what makes `.notAdmitted` answerable in Core: a dispatch capture is handed a
    /// `ProjectInput` by a caller, and the only thing that distinguishes a live registered project
    /// from an archived, ephemeral, or remote-projection-only one is whether the owner's data
    /// source still resolves it. A value that differs in any field is treated as absent rather than
    /// merged, because capturing `rootPath` B under a pass that admitted `rootPath` A pins a
    /// directory nothing vouched for.
    private var latestProjectInventory: [UUID: ProjectInput] = [:]
    /// Writer lanes this process has already proven (or freshly reseeded into) a marked-`full`
    /// materialization base for. Per launch, deliberately: the proof is about what a *build* wrote,
    /// so a new build re-inspects rather than trusting a cache it did not produce.
    private var materializationReadyProjects: Set<UUID> = []
    /// Which enrolled projects take the segmented project-content path. Settable rather than an
    /// initializer parameter so nothing that constructs a service has to know about it: the ship
    /// default *is* production behavior until the all-enrolled slice flips it, and the durability
    /// runtime installs its fence the same post-construction way.
    public var projectContentPolicy: ProjectContentPolicy = .allEnrolledProjects
    /// Why the most recent project-content pass declined to make each project
    /// materialization-ready. Diagnostic only — nothing branches on it — but it is the difference
    /// between a project that is quietly never ready and one whose reason can be read off. Cleared
    /// the moment a pass does produce a valid pin.
    public private(set) var projectContentDiagnostics: [UUID: String] = [:]
    /// Reseed pacing (one project per producer pass). The session/inventory half starts the pass
    /// before the producer calls each separately fenced project half. This identity is deliberately
    /// independent of cadence state: project activity may make a project immediately due, but it
    /// must not create another whole-repository reseed grant inside the same producer pass.
    private var producerPassSeq: UInt64 = 0
    private var reseedPassSeq: UInt64?
    private var reseedGrantedThisPass = false
    private var reseedDeferredByRotation = false
    /// Persistent rotation point for the reseed budget, beside the eviction scan's below: the next
    /// pass starts looking strictly *after* this UUID, so a project whose reseed keeps failing
    /// cannot hold the budget forever while the projects below it starve.
    private var lastReseededProjectUUID: UUID?
    /// The node's project arbitration fence, installed by the durability runtime at construction
    /// (`HydrangeaDurabilityRuntimeFactory.projectMutationFence`). `package` rather than `public`
    /// because the fence type itself is package-scoped. Nil only in harnesses that never build a
    /// node, where a dispatch capture refuses with `.ineligible(.fenceUnavailable)`.
    package var projectMutationFence: HydrangeaProjectMutationFence?
    /// The durability-owned record of which project keys this device *produces*, installed after
    /// construction by `HydrangeaDurabilityRuntimeFactory.live` and only on a device that actually
    /// escrows keys (slice-4 §3.1). Nil on a runner and in harnesses: a device that merely receives
    /// keys through the credential mesh is not a producer and must never publish a bundle.
    public private(set) var projectKeyInventory: HydrangeaProjectKeyProducerInventory?
    /// Projects whose generation-1 enrollment this process has already recorded, so the per-tick
    /// producer path does not re-read and re-validate the inventory JSON on every capture. A memo
    /// only — the inventory itself is content-gated, so a miss costs a redundant no-op read rather
    /// than a duplicate event, and a failed record is un-memoized so the next pass retries.
    private var recordedKeyEnrollments: Set<UUID> = []
    /// A post-rename directory-sync failure is reported to the caller, but the current process may
    /// observe the installed inventory revision. Keep its revoke pending until a retry reconciles
    /// that durable state and emits the announcement the failed call deliberately withheld.
    private var pendingProjectKeyRevokeAnnouncements: [UUID: UInt64] = [:]
    public private(set) var snapshotInterval: TimeInterval = HydrangeaCadence.baseInterval
    private var enrollment: [UUID: Enrollment] = [:]
    /// The project-identity triple per enrolled project (§6.3 `project`), probed once —
    /// `normalizedRemote == nil` is what marks a project `localOnly` (D9).
    private var projectRefs: [UUID: HydrangeaManifest.ProjectRef] = [:]
    private let projectHistoryCaptureBudget: HydrangeaProjectHistoryCaptureBudget
    private var projectHistoryBudgetRefusals: [UUID: ProjectHistoryBudgetRefusal] = [:]
    private var inFlightProjectCaptures: [UUID: InFlightProjectCapture] = [:]
    /// The mesh replication half — non-nil only while the peer client is up.
    private(set) var coordinator: HydrangeaSyncCoordinator?
    /// Persistent rotation point for bounded whole-project eviction scans.
    private var lastEvictionProjectUUID: UUID?
    /// Fired on every locally produced manifest so the node can push
    /// `hydrangeaHeadAdvanced` to connected mirrors (§8.2 step 1).
    public var onHeadAdvanced: (@MainActor (HydrangeaHead) -> Void)?
    /// Fired on every lock-ledger append so the node can push
    /// `hydrangeaLockLedgerAdvanced` to connected mirrors (§17.5).
    public var onLockLedgerAdvanced: (@MainActor (HydrangeaHead) -> Void)?
    /// Fired after a mutation that *actually advanced* this device's durable producer key
    /// inventory: committed enrollment, a real escrow recovery, rotation provisioning or
    /// activation, or a revoke. Each of those sites already asks the inventory whether anything
    /// changed, and only a `true` fires — a replay, a duplicate record, or a failed persist is
    /// silent, so a reconnect cannot turn into a reseal loop (slice-4 §3.3 trigger 3).
    ///
    /// Carries no key material and no project identity: it says "the bundle this device would
    /// seal is no longer the one it last sealed", and the recipient re-derives the rest.
    public var onProjectKeyInventoryChanged: (@MainActor () -> Void)?
    /// Publishes only when the bucketed storage-placement posture changes.
    public var advertisementDidChange:
        (@Sendable (HydrangeaStorageAdvertisement) async -> Void)?
    /// The per-project lock ledger (§17.2) — this host appends as lock authority (§17.3).
    public private(set) lazy var lockLedger = HydrangeaLockLedger(
        store: store, keyProvider: { [custody] in
            custody.key(for: $0, onFailure: reportHydrangeaKeyReadDiagnostic)
        })
    /// Project-history closures this service has already validated, shared by the producer's
    /// classifier and pin proof and the follower's foreign pins (``validatedHistoryClosure(pin:requireShards:)``).
    public nonisolated let validatedClosureMemo = HydrangeaValidatedClosureMemo()
    /// The lock authority's fence stamp, per project (§17.3), resolved once per launch by
    /// `claimLockAuthority`. `1` for a chain this host opens or already owns; one above the
    /// incumbent's when this host succeeds a prior authority, which is what makes the claim win
    /// the §10 head-advance race. Rides the resuscitation generation once the phase 4 fence ships.
    private var lockAuthorityGeneration: [UUID: UInt64] = [:]

    /// A service whose custody does **not** latch at construction. Test-only, and named to say so:
    /// every production path must start latched so a restart cannot serve a key before startup
    /// reconstruction has read the durable markers back (slice-4 §18).
    public static func unsafeUnlatchedForTesting(
        root: URL, git: GitRunner = GitRunner(),
        escrow: (@Sendable (HydrangeaCrypto.ProjectKey, UUID) throws -> Void)? = nil,
        recover: (@Sendable (UUID) throws -> HydrangeaCrypto.ProjectKey?)? = nil,
        ownerDeviceID: @escaping @Sendable () -> String?,
        selfAlwaysOn: Bool = false,
        usageProvider: (@Sendable () async -> (total: UInt64, counted: UInt64)?)? = nil,
        volumeFreeProvider: (@Sendable () -> UInt64?)? = nil,
        projectHistoryCaptureBudget: HydrangeaProjectHistoryCaptureBudget = .standard
    ) -> HydrangeaService {
        HydrangeaService(
            root: root, git: git, escrow: escrow, recover: recover,
            ownerDeviceID: ownerDeviceID, selfAlwaysOn: selfAlwaysOn,
            usageProvider: usageProvider, volumeFreeProvider: volumeFreeProvider,
            startLatched: false, projectHistoryCaptureBudget: projectHistoryCaptureBudget)
    }

    /// `startLatched` defaults to **true**: an unlatched custody serves keys before startup
    /// reconstruction has verified the durable markers, so the safe posture has to be the one you
    /// get by saying nothing (slice-4 §18). Tests that need the other one say
    /// `unsafeUnlatchedForTesting`.
    public init(
        root: URL, git: GitRunner = GitRunner(),
        escrow: (@Sendable (HydrangeaCrypto.ProjectKey, UUID) throws -> Void)? = nil,
        recover: (@Sendable (UUID) throws -> HydrangeaCrypto.ProjectKey?)? = nil,
        ownerDeviceID: @escaping @Sendable () -> String?,
        selfAlwaysOn: Bool = false,
        usageProvider: (@Sendable () async -> (total: UInt64, counted: UInt64)?)? = nil,
        volumeFreeProvider: (@Sendable () -> UInt64?)? = nil,
        startLatched: Bool = true,
        projectHistoryCaptureBudget: HydrangeaProjectHistoryCaptureBudget = .standard
    ) {
        let custody = HydrangeaKeyCustody(
            root: root, escrow: escrow, recover: recover, startLatched: startLatched)
        self.custody = custody
        self.git = git
        self.ownerDeviceID = ownerDeviceID
        self.storagePolicyState = HydrangeaStoragePolicy(resolvingSelfDeviceID: ownerDeviceID)
        self.selfAlwaysOn = selfAlwaysOn
        self.usageProvider = usageProvider
        self.projectHistoryCaptureBudget = projectHistoryCaptureBudget
        self.volumeFreeProvider = volumeFreeProvider
        self.volumeFreeCache = volumeFreeProvider == nil
            ? HydrangeaVolumeFreeCache(reader: { Self.defaultVolumeFreeBytes(at: root) })
            : nil
        self.store = HydrangeaShardStore(root: root, keyProvider: {
            custody.key(for: $0, onFailure: reportHydrangeaKeyReadDiagnostic)
        })
        self.snapshotter = HydrangeaSnapshotter(
            git: git, store: store, keyProvider: {
                custody.key(for: $0, onFailure: reportHydrangeaKeyReadDiagnostic)
            },
            // Beside the store's own root-level `eviction-history.json`, outside every project
            // directory, so no per-project file list (memo, usage walk, eviction) sees it.
            compactionLedgerURL: root.appendingPathComponent(HydrangeaCompactionLedger.fileName))
        // First refresh as early as the service exists, so the launch window where the volume's
        // free size is unknown lasts one query, not one query plus a tick.
        startVolumeFreeCache()
    }

    /// Hooks the cache's change handler to this service and starts its first refresh.
    private func startVolumeFreeCache() {
        volumeFreeCache?.start { [weak self] in
            Task { @MainActor [weak self] in self?.volumeFreeDidChange() }
        }
    }

    /// Test seam: replaces the default path's cache (its reader, clock and logger). A no-op for a
    /// service built with an injected provider, which never uses a cache.
    func installVolumeFreeCacheForTesting(_ cache: HydrangeaVolumeFreeCache) {
        guard volumeFreeProvider == nil else { return }
        volumeFreeCache?.stop()
        volumeFreeCache = cache
        startVolumeFreeCache()
    }

    /// A refresh landed a different free size: evaluate the budget once more from it. Coalesced
    /// (a burst is one evaluation) and skipped while no policy has been applied, in which case
    /// `updatePolicy` evaluates from the cache anyway. The evaluation itself re-checks the policy
    /// after each suspension, so a policy that changed meanwhile is handled there.
    private func volumeFreeDidChange() {
        guard policy != nil, !volumeFreeRerunQueued else { return }
        volumeFreeRerunQueued = true
        Task { [weak self] in
            guard let self else { return }
            self.volumeFreeRerunQueued = false
            guard self.policy != nil else { return }
            await self.reevaluateBudget()
        }
    }

    /// The injected provider inline (unchanged behaviour), else the cache: never a volume query on
    /// the main actor, nil until the first refresh lands.
    private func currentVolumeFreeBytes() -> UInt64? {
        if let volumeFreeProvider { return volumeFreeProvider() }
        return volumeFreeCache?.current()
    }

    /// Producing calls that arrived while the owner identity was unresolved, and were skipped
    /// rather than stamped. The node guards its passes on the provider, but a transports restart
    /// invalidates it between that guard and the stamp; skipping is the fail-closed answer, and
    /// trapping — the 0.8.1 (996) behaviour — was the crash. Diagnostic only; nothing branches on
    /// these, and a skipped pass simply runs again on the next tick.
    public private(set) var productionSkippedWithoutOwner = 0
    public private(set) var lastProductionSkip: (entry: String, at: Date)?

    private func skipProduction(_ entry: String) {
        productionSkippedWithoutOwner += 1
        lastProductionSkip = (entry, Date())
    }

    private nonisolated static func defaultVolumeFreeBytes(at root: URL) -> UInt64? {
        #if canImport(Darwin)
        if let values = try? root.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey
        ]), let capacity = values.volumeAvailableCapacityForImportantUsage, capacity >= 0 {
            return UInt64(capacity)
        }
        #endif
        guard let values = try? root.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
              let capacity = values.volumeAvailableCapacity,
              capacity >= 0
        else { return nil }
        return UInt64(capacity)
    }

    // MARK: - Enrollment (§3 gate; §17.6 honesty)

    /// Cached per launch; the shape of a repo doesn't change under us in ways worth polling.
    public func enrollmentState(for project: ProjectInput) async -> Enrollment {
        if let cached = enrollment[project.uuid] { return cached }
        let state: Enrollment
        do {
            let probe = TransferGitProbe(git: git)
            let shape = try await probe.repoShape(rootPath: project.rootPath)
            if shape.isShallow {
                state = .blocked(reason: "shallow clone")
            } else if shape.isPartialClone {
                state = .blocked(reason: "partial clone")
            } else if shape.usesLFS {
                state = .blocked(reason: "Git LFS")
            } else {
                state = .enrolled
            }
        } catch {
            state = .blocked(reason: "repo probe failed")
        }
        enrollment[project.uuid] = state
        return state
    }

    /// The manifest `project` block (identity triple + localOnly), probed once per project.
    ///
    /// h3-sdk-fix-6-r2 (review sdk-3 F-9): cached only when git really answered both reads (`identityReads`): a read
    /// refused before git ran (the profile could not be built), one that could not be spawned or timed out, or a
    /// `remote get-url` that exited other than 0 or 2, gives this call's block (no remote, `localOnly`) but is not kept,
    /// so the next call probes again; before, such a failure marked the project local-only for the rest of the run. One
    /// `remote get-url origin` now serves both the normalised remote (review sdk-3 F-1: `normalizedRemote`, host and path
    /// only) and the stripped clone URL. A remote that cannot be normalised safely is published as no remote at all (no
    /// normalised remote, no clone URL, `localOnly`), exactly like a project without one.
    private func projectRef(for project: ProjectInput) async -> HydrangeaManifest.ProjectRef {
        if let cached = projectRefs[project.uuid] { return cached }
        let reads = await TransferGitProbe(git: git).identityReads(rootPath: project.rootPath)
        let normalizedRemote = reads.origin.rawURL.flatMap(TransferGitProbe.normalizedRemote)
        let rawOrigin = normalizedRemote == nil ? nil : reads.origin.rawURL
        let ref = HydrangeaManifest.ProjectRef(
            uuid: project.uuid, rootCommitSHA: reads.rootCommitSHA,
            normalizedRemote: normalizedRemote,
            cloneURL: rawOrigin.flatMap(ProjectDescriptor.publishableCloneURL),
            localOnly: normalizedRemote == nil)
        if reads.answered { projectRefs[project.uuid] = ref }
        return ref
    }

    // MARK: - Producer driving (§6.4 cadence, owner-side only)

    public func updateSnapshotInterval(_ interval: TimeInterval) {
        precondition(interval > 0)
        snapshotInterval = interval
        for sessionID in cadences.keys {
            cadences[sessionID]?.reconfigure(baseInterval: interval)
        }
        for projectUUID in projectCadences.keys {
            projectCadences[projectUUID]?.reconfigure(baseInterval: interval)
        }
    }

    public func updatePolicy(_ policy: HydrangeaServiceStoragePolicy) async {
        guard self.policy.map({ policy.revision >= $0.revision }) ?? true else { return }
        self.policy = policy
        updateSnapshotInterval(TimeInterval(policy.snapshotSeconds))
        await reevaluateBudget()
    }

    /// What this device is actually holding, in bytes — the input every capacity answer is built
    /// from. The service measures its own store by default and only defers to an injected provider
    /// when tests supply one.
    ///
    /// It has to work that way. When this was provider-only with a `nil` default, the live factory
    /// never passed one, so every production Optimized Mac reported zero used *and* zero counted:
    /// `HydrangeaStorageBudget.evaluate` then folded the nil into an effective remainder of zero,
    /// advertised no remaining budget, declined every new placement, and could never report cap
    /// pressure. A store this service already owns is the one thing that is never absent.
    ///
    /// nil means the strict read *failed* — genuinely unknown usage, which the budget treats as the
    /// honest unknown it is. It never means "nothing stored".
    ///
    /// At install this must not walk the store: the durability install runs before the node
    /// starts, and a walk of a large replica store (519,571 files, 26 s on canary 1030) held the
    /// mesh service back by 45 s. The store answers from the usage account the last run persisted
    /// when the directories still match it, and re-measures strictly in the background; this
    /// service asks to hear when that lands (``bindUsageVerification()``) and evaluates the
    /// budget again from the measured figures.
    ///
    /// One unmeasured project does not blank the budget when it provably does not matter to it
    /// (1042: nine restored accounts, one placeholder, and the whole Mac advertised nothing). The
    /// cap and the advertisement read only the bytes *counted against the cap*, which is an
    /// allow-list over the holding ledger (``bytesCountedAgainstCap(from:)``); so a project whose
    /// walk is still deferred is skipped here only if its ledger is present and says it is exempt
    /// (`.owner`, `.materialized`, `.unknown` — the user's own project, not a replication
    /// obligation), which makes the counted figure exact without it. A project that counts (or
    /// whose ledger is absent or unreadable, which may yet be written as a replica's) leaves the
    /// answer unknown, exactly as before: there is no lower bound to use instead — see
    /// ``HydrangeaShardStore/strictUsageReading(now:)``. `total` is then a lower bound, a display
    /// figure no decision reads (``HydrangeaStorageBudgetSnapshot/bytesUsedTotal`` is only shown).
    /// Admission and eviction preparation keep the strict, all-or-nothing read.
    ///
    /// The trace root is held to the same rule, more bluntly: its projects share the main
    /// project ids, so a replica's trace bytes count against the cap, and an installed auxiliary
    /// provider (``setAuxiliaryUsage(_:)``) that answers nil — a trace project not yet measured,
    /// or a root that cannot be read — makes the answer unknown here, never the trace root counted
    /// as zero (which would advertise capacity the node does not have). The provider's type is
    /// public, so it cannot report *which* project is unmeasured and no exemption test is applied
    /// to it; the log line names the trace root.
    private func currentUsage() async -> (total: UInt64, counted: UInt64)? {
        if let usageProvider {
            budgetUsageUnknownDetail = "usage provider answered nothing"
            return await usageProvider()
        }
        await bindUsageVerification()
        let reading: HydrangeaStoreUsageReading
        do {
            reading = try await store.strictUsageReading()
        } catch {
            budgetUsageUnknownDetail = "strict read failed: \(error)"
            return nil
        }
        for project in reading.unmeasured {
            if await unmeasuredProjectIsExemptFromCap(project) { continue }
            budgetUsageUnknownDetail =
                "project=\(project.uuidString.prefix(8)) unmeasured,"
                + " \(reading.unmeasured.count) of \(reading.projectCount) projects"
            return nil
        }
        var extra: HydrangeaStoreTotalUsage?
        if let provider = auxiliaryUsage {
            guard let answer = await provider() else {
                budgetUsageUnknownDetail = "trace root usage unavailable"
                    + " (a trace project is unmeasured, or the root is unreadable)"
                return nil
            }
            extra = answer
        }
        let usage = Self.mergingAuxiliary(reading.measured, extra)
        return (total: usage.bytesTotal, counted: await bytesCountedAgainstCap(from: usage))
    }

    /// Whether `project`'s bytes are certain not to count against the cap: only a *present* ledger
    /// whose reason ``holdingReasonCountsAgainstCap(_:)`` says is exempt. An absent or unreadable
    /// ledger may yet be written as a replica's, so it is not exempt here, although
    /// ``bytesCountedAgainstCap(from:)`` skips a project it cannot read a ledger for.
    private func unmeasuredProjectIsExemptFromCap(_ project: UUID) async -> Bool {
        guard case .present(let ledger) = await store.holdingLedger(project: project) else {
            return false
        }
        return !Self.holdingReasonCountsAgainstCap(ledger.holdingReason)
    }

    /// ``strictCombinedUsage()``'s sum of the main and auxiliary roots, project by project, for a
    /// main reading that is already in hand.
    private static func mergingAuxiliary(
        _ main: HydrangeaStoreTotalUsage, _ extra: HydrangeaStoreTotalUsage?
    ) -> HydrangeaStoreTotalUsage {
        guard let extra else { return main }
        func add(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
            let sum = lhs.addingReportingOverflow(rhs)
            return sum.overflow ? UInt64.max : sum.partialValue
        }
        var byProject = main.bytesByProject
        for (project, bytes) in extra.bytesByProject {
            byProject[project] = add(byProject[project] ?? 0, bytes)
        }
        return HydrangeaStoreTotalUsage(
            bytesTotal: add(main.bytesTotal, extra.bytesTotal), bytesByProject: byProject)
    }

    /// Why the last ``currentUsage()`` answered unknown, for the transition line.
    private var budgetUsageUnknownDetail = "usage unavailable"
    /// When the budget's usage went unknown, while it still is: the edge the two `budget:` lines
    /// are logged on.
    private var budgetUsageUnknownSince: ContinuousClock.Instant?
    /// The `budget:` transition lines logged so far. Test observability.
    private(set) var budgetTransitionLines: [String] = []

    /// Logs the budget's usage turning unknown, and known again — once per transition, never per
    /// evaluation (1042 logged neither, so "unknown, never zero" could not be checked from a log).
    private func noteBudgetUsage(_ usage: (total: UInt64, counted: UInt64)?) {
        let line: String
        if let usage {
            guard let since = budgetUsageUnknownSince else { return }
            budgetUsageUnknownSince = nil
            let parts = since.duration(to: ContinuousClock.now).components
            let ms = Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000)
            line = "budget: usage known again bytes=\(usage.total) after \(ms) ms"
        } else {
            guard budgetUsageUnknownSince == nil else { return }
            budgetUsageUnknownSince = ContinuousClock.now
            line = "budget: usage unknown (\(budgetUsageUnknownDetail)), advertising nothing"
        }
        budgetTransitionLines.append(line)
        compactionLog.notice("\(line, privacy: .public)")
    }

    private var usageVerificationBound = false
    /// Sibling stores (the trace root's) whose usage accounts this service also flushes.
    private var auxiliaryUsageStores: [HydrangeaShardStore] = []

    /// Once, before the first measure: the store re-measures a restored account in the
    /// background, after a delay and yielding between directories, and calls back here when its
    /// account leaves the restored state, however it does. Registered ahead of the first read
    /// because that read is what restores.
    private func bindUsageVerification() async {
        guard !usageVerificationBound else { return }
        usageVerificationBound = true
        await store.setUsageVerificationHandler { [weak self] in
            await self?.reevaluateBudget()
        }
    }

    /// The same for a sibling store whose bytes count against this service's cap (see
    /// ``setAuxiliaryUsage(_:)``): it restores its own accounts, and the budget has to be
    /// evaluated again when they are measured, or dropped, there too. Call it before the
    /// sibling's first read, next to ``setAuxiliaryUsage(_:)``.
    public func bindAuxiliaryUsageVerification(of sibling: HydrangeaShardStore) async {
        auxiliaryUsageStores.append(sibling)
        await sibling.setUsageVerificationHandler { [weak self] in
            await self?.reevaluateBudget()
        }
    }

    /// Writes the usage accounts that have moved since they were last written — this service's
    /// store and every bound sibling's — so a quit inside the persistence debounce does not leave
    /// the next launch with a stale file or none. For the app's termination path
    /// (`NSApplication.willTerminateNotification`). An account that is still only restored *is*
    /// written here, because every tracked change since the restore has kept its figures exact:
    /// one `unverifiedGenerations` deeper than the file it came from. Only one that came from a
    /// verified file is written: a file already at generation 1 whose project changed this
    /// session was unlinked at the first change and is not written again, so the next launch
    /// walks it (see ``HydrangeaShardStore/flushUsageAccounts(atQuit:)``). A placeholder holds no
    /// figures and is never written.
    public func flushUsageAccounts() async {
        await store.flushUsageAccounts()
        for sibling in auxiliaryUsageStores { await sibling.flushUsageAccounts() }
    }

    /// Registers the bytes a sibling store holds, to be counted with this store's against the one
    /// cap: admission, the budget and the storage snapshot all read the sum.
    public func setAuxiliaryUsage(_ provider: (@Sendable () async -> HydrangeaStoreTotalUsage?)?) {
        auxiliaryUsage = provider
    }

    /// The store's strict usage plus the auxiliary root's, project by project. The main store's
    /// read stays strict (a failure is unknown usage); the auxiliary root is best-effort, because
    /// an absent or unreadable trace root is not a reason to stall the main store's admissions.
    func strictCombinedUsage() async throws -> HydrangeaStoreTotalUsage {
        try await Self.strictCombinedUsage(store: store, auxiliaryUsage: auxiliaryUsage)
    }

    /// ``strictCombinedUsage()`` over captured inputs, so the viewer snapshot can read it off the
    /// main actor.
    nonisolated static func strictCombinedUsage(
        store: HydrangeaShardStore,
        auxiliaryUsage: (@Sendable () async -> HydrangeaStoreTotalUsage?)?
    ) async throws -> HydrangeaStoreTotalUsage {
        let main = try await store.strictTotalUsage()
        guard let provider = auxiliaryUsage, let extra = await provider() else { return main }
        func add(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
            let sum = lhs.addingReportingOverflow(rhs)
            return sum.overflow ? UInt64.max : sum.partialValue
        }
        var byProject = main.bytesByProject
        for (project, bytes) in extra.bytesByProject {
            byProject[project] = add(byProject[project] ?? 0, bytes)
        }
        return HydrangeaStoreTotalUsage(
            bytesTotal: add(main.bytesTotal, extra.bytesTotal), bytesByProject: byProject)
    }

    public func reevaluateBudget() async {
        guard let policy else { return }
        let previousAdvertisement = await currentStorageAdvertisement()
        let usage = await currentUsage()
        guard self.policy == policy else { return }
        noteBudgetUsage(usage)
        let volumeFreeBytes = currentVolumeFreeBytes()
        lastBudget = HydrangeaStorageBudget.evaluate(
            role: policy.role,
            capBytes: policy.capBytes,
            bytesUsedTotal: usage?.total ?? 0,
            bytesCountedAgainstCap: usage?.counted ?? 0,
            volumeFreeBytes: usage == nil && policy.role == .optimize ? nil : volumeFreeBytes,
            previouslyAccepting: lastBudget?.acceptsNewPlacements)
        await applyPlacementRoster()
        guard let advertisement = await currentStorageAdvertisement(),
              advertisement != previousAdvertisement
        else { return }
        await advertisementDidChange?(advertisement)
    }

    public func replacePlacementRoster(_ roster: HydrangeaPlacementRosterSnapshot) async {
        placementRoster = roster
        await applyPlacementRoster()
    }

    public func currentStorageAdvertisement() async -> HydrangeaStorageAdvertisement? {
        guard let policy, let lastBudget else { return nil }
        return HydrangeaStorageAdvertisement(
            role: policy.role,
            advertisedRemainingBytes: lastBudget.advertisedRemainingBytes,
            acceptsNewPlacements: lastBudget.acceptsNewPlacements,
            alwaysOn: selfAlwaysOn)
    }

    public func storagePolicy() async -> HydrangeaStoragePolicy { storagePolicyState }

    private func applyPlacementRoster() async {
        // No identity yet means no self-advertisement to fold in. The roster stays staged and the
        // next policy or roster update re-applies it once the node has resolved the identity.
        guard let placementRoster, let selfDeviceID = ownerDeviceID() else { return }
        let role = policy?.role ?? .optimize
        let selfAdvertisement = HydrangeaPlacementPeerAdvertisement(
            deviceID: selfDeviceID,
            canMirrorHydrangea: true,
            allCopies: role == .all,
            alwaysOn: selfAlwaysOn,
            acceptsNewPlacements: lastBudget?.acceptsNewPlacements ?? false,
            advertisedRemainingBytes: lastBudget?.advertisedRemainingBytes)
        await storagePolicyState.replaceRoster(
            placementRoster, selfAdvertisement: selfAdvertisement)
        // Roster changes need no trigger here: they arrive with peer presence, whose consumer
        // reconciles against every peer right after replacing the roster. Local inputs have no
        // such follow-up, which is why flipping this device to All Copies used to sit idle.
        let inputs = PlacementInputs(
            role: policy?.role, capBytes: policy?.capBytes,
            acceptsNewPlacements: selfAdvertisement.acceptsNewPlacements,
            alwaysOn: selfAlwaysOn)
        guard inputs != lastPlacementInputs else { return }
        lastPlacementInputs = inputs
        scheduleReplicationRefresh()
    }

    /// `reoffer: false` asks only for the bulk back-fill — after a reconcile, which has just
    /// offered every head itself.
    private func scheduleReplicationRefresh(reoffer: Bool = true) {
        guard coordinator != nil else { return }
        if reoffer { reofferRequested = true }
        replicationRefreshRequested = true
        guard replicationRefreshTask == nil else { return }
        replicationRefreshTask = Task { [weak self] in
            while let self, let reoffer = self.takeReplicationRefreshRequest() {
                await self.refreshReplication(reoffer: reoffer)
            }
        }
    }

    /// The next pass to run (whether it re-offers), or nil when the queue is empty.
    private func takeReplicationRefreshRequest() -> Bool? {
        // A cancelled task was already detached by `deactivateReplication`; leave the slot alone
        // so it cannot clear a successor's.
        guard !Task.isCancelled else { return nil }
        guard replicationRefreshRequested, coordinator != nil else {
            replicationRefreshTask = nil
            return nil
        }
        let reoffer = reofferRequested
        replicationRefreshRequested = false
        reofferRequested = false
        return reoffer
    }

    /// Re-offer retained peer heads under the current policy, then pull any bulk chains an owner
    /// or All Copies member should hold. No network round trip for the re-offer itself.
    private func refreshReplication(reoffer: Bool) async {
        guard let coordinator else { return }
        if reoffer { await coordinator.reofferObservedHeads() }
        await coordinator.backfillDeferredBulkChains(
            candidates: await coordinator.connectedPeers())
    }

    private func cadence(for sessionID: String) -> HydrangeaCadence {
        cadences[sessionID] ?? HydrangeaCadence(configuredBaseInterval: snapshotInterval)
    }

    /// Is this session still *in* the cadence wheel? `cadence(for:)` synthesizes an entry on
    /// demand and so can never answer that; retirement's whole point is that the entry goes away
    /// and stays away. Read-only, and read by nothing in production.
    func hasCadenceEntry(sessionID: String) -> Bool { cadences[sessionID] != nil }

    /// A turn boundary / user input / file event for `sessionID` — reset its cadence so the
    /// next `tick` captures immediately (D8: turn boundaries always snapshot).
    public func noteActivity(sessionID: String) {
        var cadence = cadence(for: sessionID)
        cadence.recordActivity()
        cadences[sessionID] = cadence
        lastTicked[sessionID] = nil
    }

    private func projectCadence(for projectUUID: UUID) -> HydrangeaCadence {
        projectCadences[projectUUID] ?? HydrangeaCadence(configuredBaseInterval: snapshotInterval)
    }

    /// The project-level counterpart of ``noteActivity(sessionID:)``: something changed the
    /// project's own content — a checkout, a pull, an editor write a future watcher notices — so
    /// the next pass captures it immediately instead of serving out whatever backoff a run of
    /// quiet ticks had accumulated.
    public func noteProjectActivity(projectUUID: UUID) {
        projectRefs[projectUUID] = nil
        var cadence = projectCadence(for: projectUUID)
        cadence.recordActivity()
        projectCadences[projectUUID] = cadence
        // Activity resets only this project's cadence. `producerPassSeq` belongs to the producer
        // loop, so an activity delivered between two project turns cannot mint a second reseed.
        projectLastTicked[projectUUID] = nil
    }

    /// Unfenced harness/direct-call entry: snapshot every due session (worktree + history + native
    /// streams) and extend each involved project's base-branch history chain. The node-owned
    /// periodic producer calls ``tickSessions(_:projects:now:)`` and ``tickProject(_:now:)``
    /// separately; sessions mid-transfer/integrate are excluded by the caller (§6 quiesce).
    /// Enrollment-blocked projects are skipped (honestly, cached).
    public func tick(sessions: [SessionInput], now: Date = Date()) async {
        var projects: [UUID: ProjectInput] = [:]
        for session in sessions { projects[session.project.uuid] = session.project }
        await tick(sessions: sessions, projects: Array(projects.values), now: now)
    }

    /// Both halves of a pass, back to back and unfenced: every due session, then every admitted
    /// project in canonical order. The direct-call entry — harnesses, and any caller that holds no
    /// project lease of its own.
    ///
    /// The node's periodic producer deliberately does *not* come through here. It drives the two
    /// halves separately so that each project's content runs under that project's *own* reader
    /// lease, taken and dropped around one project's turn (B3); a single batch lease spanning the
    /// whole pass made one integration wait out every other project, and made a session capture
    /// hostage to a fence that has nothing to say about sessions. What that producer calls is
    /// ``tickSessions(_:projects:now:)`` followed by one ``tickProject(_:now:)`` per leased project
    /// — which is exactly what this call does, minus the leases.
    public func tick(
        sessions: [SessionInput],
        projects: [ProjectInput],
        now: Date = Date()
    ) async {
        let canonicalProjects = Dictionary(
            projects.map { ($0.uuid, $0) },
            uniquingKeysWith: { _, newest in newest })
        await tickSessions(sessions, projects: Array(canonicalProjects.values), now: now)
        // One skip per pass, not one per project: the session half has already counted this pass
        // and named the entry, and a project loop that counted again would turn "this pass found no
        // owner" into a number that varies with how many projects happen to be live.
        guard ownerDeviceID() != nil else { return }
        for projectUUID in canonicalProjects.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let project = canonicalProjects[projectUUID] else { continue }
            await tickProject(project, now: now)
        }
    }

    /// The session half of a producer pass: every due session, and nothing else.
    ///
    /// Project identity is canonicalized from the separately captured project batch; a session
    /// whose project is no longer live is omitted rather than producing from its duplicated nested
    /// value. The batch is also this pass's project *inventory* — what the dispatch barrier
    /// (``captureProjectForDispatch(_:)``) measures a caller's project against — so it is the whole
    /// live set, not the subset whose content this pass goes on to capture.
    ///
    /// Nothing here consults the project mutation fence: a session capture is arbitrated by the
    /// per-session transfer claim its caller already holds, and gating it on the project as well
    /// would stop a chat from being snapshotted because an unrelated sibling was being integrated.
    public func tickSessions(
        _ sessions: [SessionInput],
        projects: [ProjectInput],
        now: Date = Date()
    ) async {
        producerPassSeq &+= 1
        await reevaluateBudget()
        guard let owner = ownerDeviceID() else {
            skipProduction("tick")
            return
        }
        let canonicalProjects = Dictionary(
            projects.map { ($0.uuid, $0) },
            uniquingKeysWith: { _, newest in newest })
        latestProjectInventory = canonicalProjects
        await snapshotter.forgetRootProbes(notIn: Set(canonicalProjects.keys))
        // Once per project per pass, not once per session: the answer is a property of the project.
        var admission: [UUID: HydrangeaCaptureAdmission] = [:]
        for projectUUID in canonicalProjects.keys {
            admission[projectUUID] = await captureAdmission(projectUUID: projectUUID)
        }
        for session in sessions {
            guard let project = canonicalProjects[session.project.uuid] else { continue }
            let session = session.with(project: project)
            guard await enrollmentState(for: session.project) == .enrolled else { continue }
            guard admission[session.project.uuid] == .admitted else { continue }
            guard custodyKeyEnsured(for: session.project, periodic: true) else { continue }

            let cadence = cadence(for: session.sessionID)
            if let last = lastTicked[session.sessionID],
                now.timeIntervalSince(last) < cadence.interval
            {
                continue
            }
            lastTicked[session.sessionID] = now
            await produce(for: session, owner: owner)
        }
    }

    /// One project's content — the root-branch checkout snapshot and the project's own history
    /// chain — on its cadence.
    ///
    /// Called for every admitted project, not merely the ones a session touched. A project's
    /// content is not a function of whether a chat happens to be open on it: the user pulls,
    /// switches branch, or edits in another editor, and a materialization pin has to be able to
    /// promise *that* state.
    ///
    /// This is the fenced half of a pass, and the lease belongs to the *caller*: the node's
    /// producer holds this project's reader across this one call and drops it before moving to the
    /// next project. Nothing below may acquire the fence itself — the nonblocking variant would
    /// refuse against the caller's own lease, and the waiting variant would deadlock on it — so a
    /// project whose writer is held is skipped by the caller declining to call, never by anything
    /// here.
    ///
    /// The periodic pass: its key gate is the polling one (see
    /// ``custodyKeyEnsured(for:periodic:)``). ``captureNow(projectUUID:sessionID:project:session:now:)``
    /// runs the same body with the one-off gate.
    public func tickProject(_ project: ProjectInput, now: Date = Date()) async {
        await tickProject(project, now: now, periodicKeyGate: true)
    }

    private func tickProject(
        _ project: ProjectInput, now: Date, periodicKeyGate: Bool
    ) async {
        guard let owner = ownerDeviceID() else {
            skipProduction("tickProject")
            return
        }
        guard await captureAdmission(projectUUID: project.uuid) == .admitted else { return }
        guard await enrollmentState(for: project) == .enrolled else { return }
        guard custodyKeyEnsured(for: project, periodic: periodicKeyGate) else { return }
        var cadence = projectCadence(for: project.uuid)
        if let last = projectLastTicked[project.uuid],
            now.timeIntervalSince(last) < cadence.interval
        {
            return
        }
        projectLastTicked[project.uuid] = now
        let changed = await produceProjectContent(project, owner: owner)
        if changed {
            cadence.recordSnapshot()
        } else {
            cadence.recordNoOp()
        }
        projectCadences[project.uuid] = cadence
    }

    /// Immediate single-session capture (turn boundary — always snapshots, D8).
    ///
    /// "Always" is bounded by ``captureAdmission(projectUUID:)``, same as the periodic pass. The
    /// caller checks it too so it can report *why* nothing was captured; this guard is what makes
    /// the rule hold for every other caller as well.
    public func tickSession(_ session: SessionInput) async {
        guard await captureAdmission(projectUUID: session.project.uuid) == .admitted else { return }
        guard await enrollmentState(for: session.project) == .enrolled,
            custodyKeyEnsured(for: session.project)
        else { return }
        guard let owner = ownerDeviceID() else {
            skipProduction("tickSession")
            return
        }
        noteActivity(sessionID: session.sessionID)
        lastTicked[session.sessionID] = Date()
        await produce(for: session, owner: owner)
        // The project half is *noted*, not produced. It used to be produced here, which is now
        // duplicate work: `tick` walks every admitted project on its own cadence, and what it
        // produces is strictly more than this call ever did (segmented history for both promised
        // branches plus the root checkout), so running a one-branch history capture here would
        // only race the fuller pass with a weaker result. Resetting the project cadence keeps the
        // promptness the old call provided: the next pass captures immediately rather than
        // serving out whatever backoff a run of quiet ticks had accumulated.
        noteProjectActivity(projectUUID: session.project.uuid)
    }

    /// Watcher-triggered capture (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §3.1): the same
    /// capture the cadence pass makes, run now rather than at the next tick, so admission, budget,
    /// enrollment and two-head publication are exactly the cadence's. With a session, its worktree
    /// (``tickSession(_:)``, which also notes the project); without one, the project's root
    /// checkout and history (``tickProject(_:now:)``).
    ///
    /// The caller holds what the cadence pass holds for the same call: the session's durability
    /// capture claim, or a reader lease on the project's fence. The rate limit (one in flight and
    /// one per 2 s per stream) is the caller's too, on the node's clock. Returns whether capture
    /// was admitted; a refused project captures nothing and keeps its cadence.
    ///
    /// A capture is a one-off action, so both forms take the one-off key gate: a recovery miss or
    /// failure another lookup recorded a moment ago is never served to it (the project form used
    /// to inherit the cadence pass's polling gate and could be refused for up to 60 s).
    @discardableResult
    public func captureNow(
        projectUUID: UUID, sessionID: String?,
        project: ProjectInput, session: SessionInput? = nil, now: Date = Date()
    ) async -> Bool {
        guard project.uuid == projectUUID,
            await captureAdmission(projectUUID: projectUUID) == .admitted
        else { return false }
        if let sessionID {
            guard let session, session.sessionID == sessionID else { return false }
            await tickSession(session.with(project: project))
            return true
        }
        noteProjectActivity(projectUUID: projectUUID)
        await tickProject(project, now: now, periodicKeyGate: false)
        return true
    }

    private func produce(for session: SessionInput, owner: String) async {
        // Retire baseline for the whole pass, taken here rather than inside `snapshotWorktree`.
        // Everything between this line and that call suspends — project-ref resolution, the
        // origin-safe walk, and the session-branch history capture, which packs and shards and so
        // can run for a long time. A retire landing in that stretch would be *already reflected*
        // in a baseline read at `snapshotWorktree`'s own entry, so the capture would sail past
        // every epoch check and re-anchor a chat being put away. Reading it at the pass's entry
        // makes those windows abort instead.
        //
        // ACCEPTED RESIDUE: a retire that completes entirely between the caller's
        // capturable-sessions query and this read still looks like "no retire" to this pass — the
        // one-pass straggler §7.4 accepts, since excluding it needs per-session mutual exclusion
        // between produce and retire. Its refs are collected by the archived-worktree sweep; note
        // that the sweep's per-launch set means a session the sweep already retired *this* launch
        // is not re-swept until the next one, so the residue can persist until then.
        let retireBaseline = await snapshotter.currentRetireEpoch(sessionID: session.sessionID)
        let ref = await projectRef(for: session.project)
        let context = HydrangeaSnapshotter.SessionContext(
            sessionID: session.sessionID, worktreePath: session.worktreePath,
            branch: session.branch, baseSHA: session.baseSHA, project: ref,
            ownerDeviceID: owner, ownerGeneration: session.ownerGeneration)

        // Session-branch history first (the D1 coupling: snapshot packs assume the tip's
        // objects are independently sharded).
        let originSafe = await originSafeSHA(
            project: session.project, ref: ref, baseSHA: session.baseSHA,
            repoPath: session.worktreePath)
        if let id = try? await snapshotter.snapshotHistory(
            project: ref, sessionID: session.sessionID,
            repoPath: session.worktreePath, ref: "refs/heads/\(session.branch)",
            baseSHA: session.baseSHA, originSafeSHA: originSafe,
            ownerDeviceID: owner, ownerGeneration: session.ownerGeneration), id != nil
        {
            await announceHead(
                stream: .history, sessionID: session.sessionID, project: session.project.uuid, owner: owner)
        }

        var cadence = cadence(for: session.sessionID)
        // The worktree capture now runs inside the §10 Stage-2a checkpoint transaction: a pass that
        // owes a checkpoint adopts the retention ledger first, cuts a parentless manifest, and
        // commits the new head together with the root it severs — or throws. That throw lands here,
        // deliberately as a no-op tick with ordinary backoff, exactly like the git failures this
        // `try?` has always absorbed: nothing was announced, no head moved, and the chain is
        // untouched, which is the guarantee that matters. It is not promoted to `recordActivity` —
        // a project whose ledger is durably unreadable would then spin the producer hot instead of
        // ticking quietly past it, and there is nothing for it to come back fast *for*.
        let worktreeOutcome =
            (try? await snapshotter.snapshotWorktree(context, expectedEpoch: retireBaseline))
            ?? .clean
        switch worktreeOutcome {
        case .snapshotted:
            cadence.recordSnapshot()
            // Reads the head back from the store, so whatever retention the capture attached to it
            // — an advertised root set carried forward, or a checkpoint's declaration — is what
            // gossips, with no second source of truth to drift from.
            await announceHead(
                stream: .worktreeSnapshot, sessionID: session.sessionID,
                project: session.project.uuid, owner: owner)
        case .clean, .identical:
            cadence.recordNoOp()
        case .abortedTipMoved:
            cadence.recordActivity()  // a ship raced us — come back hot
        case .abortedSessionRetired:
            // A pure no-op for scheduling state, which means returning rather than falling
            // through: `retireSession` ran while this pass was in flight and has already cleared
            // this session's `cadences` and `lastTicked` entries, so *any* write below — even the
            // backoff a no-op would normally record — puts the retired session straight back in
            // the wheel, where nothing will ever remove it again. The transcript capture below is
            // skipped for the same reason: it would persist a fresh manifest and announce a head
            // for a chat being put away.
            return
        }
        cadences[session.sessionID] = cadence

        if let fileURL = session.nativeTranscriptURL, let backendID = session.backendSessionID {
            if let id = try? await snapshotter.snapshotNativeTranscript(
                context: context, fileURL: fileURL, backendSessionID: backendID), id != nil
            {
                await announceHead(
                    stream: .nativeTranscript, sessionID: session.sessionID,
                    project: session.project.uuid, owner: owner)
            }
        }
    }

    // MARK: - Project content (§3.2 as amended: segmented history + the root checkout)

    /// What one project-content pass did, for the cadence to score and the dispatch barrier to
    /// judge. `unstable` is the barrier's answer and nothing else's: the periodic pass treats it
    /// exactly like a no-op, because a working tree that moved under the capture will simply be
    /// captured next time.
    private struct ProjectContentOutcome {
        var changed: Bool
        /// The root checkout as it now stands — present whether it was captured or already
        /// current, absent only when the capture barrier refused to call the tree settled.
        var root: HydrangeaSnapshotter.RootCheckout?
    }

    private enum ProjectLaneClassification {
        case empty
        case ready(HydrangeaSnapshotter.RootCheckout)
        case needsSelfContainedReseed
        case unreadable(String)
    }

    private struct ProjectHistoryRefFingerprint: Equatable {
        let ref: String
        let tipSHA: String
    }

    private struct ProjectHistoryBudgetRefusal {
        let budget: HydrangeaProjectHistoryCaptureBudget
        let refs: [ProjectHistoryRefFingerprint]
        let ineligibility: HydrangeaProjectCaptureError.Ineligibility
    }

    private struct InFlightProjectCapture {
        let id: UUID
        let task: Task<ProjectContentOutcome, Error>
    }

    /// The branch refs a project promises, in the order a pin must list them: the default branch
    /// first, then the checked-out branch when it is a distinct attached branch.
    ///
    /// A detached HEAD yields the default alone here rather than throwing — the periodic pass has
    /// no business refusing to capture a project's history because the user is looking at an old
    /// commit, and the root capture refuses it on its own with the typed `.detachedHEAD` the
    /// dispatch caller needs.
    ///
    /// The default branch is *probed*, never assumed: a project registered with a default branch
    /// its checkout does not have (renamed trunk, a repo whose first branch was never the
    /// configured one) would otherwise hand `rev-parse` a ref that does not resolve, and the
    /// untyped `GitError` that came back was swallowed whole by the periodic pass. `strict`
    /// callers — the dispatch barrier — get the typed refusal instead; the periodic pass records
    /// a diagnostic and carries on with whatever refs do exist, because capturing the branch the
    /// user is actually on beats capturing nothing.
    private func promisedBranchRefs(
        _ project: ProjectInput, strict: Bool
    ) async throws -> [String] {
        var refs: [String] = []
        let defaultRef = "refs/heads/\(project.defaultBranch)"
        if await branchRefExists(defaultRef, in: project.rootPath) {
            refs.append(defaultRef)
        } else if strict {
            throw HydrangeaProjectCaptureError.ineligible(
                .defaultBranchMissing(project.defaultBranch))
        } else {
            noteProjectContentDiagnostic(
                projectUUID: project.uuid,
                "the default branch \(project.defaultBranch) does not resolve in this checkout")
        }
        let head = try? await git.run(
            ["symbolic-ref", "--quiet", "--short", "HEAD"], in: project.rootPath)
        guard let head, head.ok else { return refs }
        let branch = head.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !branch.isEmpty else { return refs }
        let ref = "refs/heads/\(branch)"
        if !refs.contains(ref) { refs.append(ref) }
        return refs
    }

    /// Does this exact ref resolve? `--verify --quiet` so a missing ref is an exit status rather
    /// than a diagnostic on stderr, and the full `refs/heads/...` spelling so nothing can be
    /// satisfied by a tag or a remote-tracking ref of the same short name.
    private func branchRefExists(_ ref: String, in repoPath: String) async -> Bool {
        let result = try? await git.run(
            ["rev-parse", "--verify", "--quiet", ref], in: repoPath)
        guard let result, result.ok else { return false }
        return !result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Record why this project is not materialization-ready, for whoever asks later — and log it
    /// when it changes. The periodic pass swallows its errors, so without the log a lane that
    /// fails every pass is silent until a dispatch finds no pin and falls back to a git clone.
    private func noteProjectContentDiagnostic(projectUUID: UUID, _ reason: String) {
        if projectContentDiagnostics[projectUUID] != reason {
            print("hydrangea: project-content-not-ready project=\(projectUUID) reason=\(reason)")
        }
        projectContentDiagnostics[projectUUID] = reason
    }

    /// One whole project-content pass: the promised branches' history groups, then the root
    /// checkout — in that order, because the root pack is thin against the branch tip and so
    /// depends on that tip's objects already being sharded (the D1 coupling).
    ///
    /// `reseed` forces the first promised branch's group to be a parentless marked `full`; the
    /// rest are deliberately left to their ordinary `selfContainedDelta`, parented on that full
    /// group's final manifest, which is what makes the set one self-contained base.
    ///
    /// A reseeding pass also carries `laneRestarted` into *every* ref, which is what stops the
    /// second branch from being skipped. Its tip has not moved, so the group producer's unchanged
    /// fast path would decline to capture it — leaving the restarted chain with nothing proving
    /// that ref, `validatedProjectPin` throwing `promisedTipMissing`, and the project silently
    /// never ready. One reseed pass must leave every promised ref proven by the new chain.
    ///
    /// Errors propagate. The periodic caller absorbs them into a no-op tick; the dispatch caller
    /// needs the typed ineligibility the snapshotter raises.
    private func captureProjectContent(
        _ project: ProjectInput, owner: String,
        generation: UInt64, reseed: Bool, strict: Bool, branchRefs: [String]? = nil,
        followUpIfJoined: Bool = false
    ) async throws -> ProjectContentOutcome {
        if let inFlight = inFlightProjectCaptures[project.uuid] {
            let outcome = try await inFlight.task.value
            if inFlightProjectCaptures[project.uuid]?.id == inFlight.id {
                inFlightProjectCaptures[project.uuid] = nil
            }
            guard followUpIfJoined else { return outcome }
            let followUpReseed: Bool
            switch await classifyProjectLane(project, owner: owner, generation: generation) {
            case .ready:
                followUpReseed = false
            case .empty, .needsSelfContainedReseed:
                followUpReseed = true
            case .unreadable(let reason):
                throw HydrangeaStoreError.io(reason)
            }
            return try await captureProjectContent(
                project, owner: owner, generation: generation, reseed: followUpReseed,
                strict: true, branchRefs: branchRefs, followUpIfJoined: false)
        }
        let id = UUID()
        let task = Task { @MainActor [self] in
            try await prepareAndCommitProjectContent(
                project, owner: owner, generation: generation, reseed: reseed,
                strict: strict, branchRefs: branchRefs)
        }
        inFlightProjectCaptures[project.uuid] = InFlightProjectCapture(id: id, task: task)
        do {
            let outcome = try await task.value
            if inFlightProjectCaptures[project.uuid]?.id == id {
                inFlightProjectCaptures[project.uuid] = nil
            }
            return outcome
        } catch {
            if inFlightProjectCaptures[project.uuid]?.id == id {
                inFlightProjectCaptures[project.uuid] = nil
            }
            throw error
        }
    }

    private func prepareAndCommitProjectContent(
        _ project: ProjectInput, owner: String,
        generation: UInt64, reseed: Bool, strict: Bool, branchRefs: [String]?
    ) async throws -> ProjectContentOutcome {
        var outcome = ProjectContentOutcome(changed: false, root: nil)
        let ref = await projectRef(for: project)
        let promisedRefs: [String]
        if let branchRefs {
            promisedRefs = branchRefs
        } else {
            promisedRefs = try await promisedBranchRefs(project, strict: strict)
        }
        guard !promisedRefs.isEmpty else { return outcome }
        let fingerprint = try await projectHistoryFingerprint(
            project: project, refs: promisedRefs)
        if let refusal = projectHistoryBudgetRefusals[project.uuid] {
            if refusal.budget == projectHistoryCaptureBudget, refusal.refs == fingerprint {
                if case .historyCaptureBudgetExceeded(let dimension, _, _) = refusal.ineligibility,
                    dimension != .elapsedSeconds
                {
                    throw HydrangeaProjectCaptureError.ineligible(refusal.ineligibility)
                }
            }
            projectHistoryBudgetRefusals[project.uuid] = nil
        }

        let history: HydrangeaSnapshotter.PreparedProjectHistoryCaptureOutcome
        do {
            history = try await snapshotter.prepareProjectHistoryCapture(
                project: ref, repoPath: project.rootPath, refs: promisedRefs,
                ownerDeviceID: owner, ownerGeneration: generation, reseed: reseed,
                budget: projectHistoryCaptureBudget)
        } catch let error as HydrangeaProjectHistoryError {
            if case .captureBudgetExceeded(let dimension, let limit, let observedAtLeast) = error {
                let ineligibility = HydrangeaProjectCaptureError.Ineligibility
                    .historyCaptureBudgetExceeded(
                        dimension: dimension, limit: limit, observedAtLeast: observedAtLeast)
                // Content-derived limits are stable for this exact promised-tip fingerprint.
                // Elapsed time is machine-load-dependent, so it gets no memo or time backoff: the
                // very next capture attempt retries it with the same refs and budget.
                if dimension == .elapsedSeconds {
                    projectHistoryBudgetRefusals[project.uuid] = nil
                } else {
                    projectHistoryBudgetRefusals[project.uuid] = ProjectHistoryBudgetRefusal(
                        budget: projectHistoryCaptureBudget, refs: fingerprint,
                        ineligibility: ineligibility)
                }
                let retryPolicy = dimension == .elapsedSeconds
                    ? "retried on the next capture attempt"
                    : "memoized until a promised tip or the capture budget changes"
                materializationReadyProjects.remove(project.uuid)
                noteProjectContentDiagnostic(
                    projectUUID: project.uuid,
                    "project history exceeds \(dimension.rawValue) capture budget (limit \(limit), observed at least \(observedAtLeast)); clone fallback required; \(retryPolicy)")
                throw HydrangeaProjectCaptureError.ineligible(ineligibility)
            }
            throw error
        }

        let root = try await snapshotter.prepareStableRootCheckout(
            project: ref, rootPath: project.rootPath, ownerDeviceID: owner,
            ownerGeneration: generation, exact: strict, forceCheckpoint: reseed)
        switch root {
        case .unstable:
            return outcome
        case .unchanged(let root):
            outcome.root = root
        case .prepared(let prepared):
            outcome.root = prepared.checkout
        }

        if reseed {
            guard case .prepared(let preparedHistory) = history,
                  case .prepared(let preparedRoot) = root
            else {
                throw HydrangeaStoreError.io(
                    "a project-content reseed did not prepare both required heads")
            }
            try await store.advanceProjectContentHeads(
                history: preparedHistory.head, root: preparedRoot.checkout.head)
            try await replaceProjectHistoryBranchIndex(
                preparedHistory.branchIndexWriter, projectUUID: project.uuid)
            outcome.changed = true
            await announceHead(preparedHistory.head, verifiedOwner: owner)
            await announceHead(preparedRoot.checkout.head, verifiedOwner: owner)
        } else {
            if case .prepared(let preparedHistory) = history {
                try await store.advanceHead(preparedHistory.head)
                try await replaceProjectHistoryBranchIndex(
                    preparedHistory.branchIndexWriter, projectUUID: project.uuid)
                outcome.changed = true
                await announceHead(preparedHistory.head, verifiedOwner: owner)
            }
            if case .prepared(let preparedRoot) = root {
                try await advancePreparedRootHead(
                    preparedRoot.checkout.head, projectUUID: project.uuid)
                outcome.changed = true
                await announceHead(preparedRoot.checkout.head, verifiedOwner: owner)
            }
        }
        projectHistoryBudgetRefusals[project.uuid] = nil
        await persistProjectWriterEpochFloor(projectUUID: project.uuid, owner: owner)
        return outcome
    }

    private func projectHistoryFingerprint(
        project: ProjectInput, refs: [String]
    ) async throws -> [ProjectHistoryRefFingerprint] {
        var result: [ProjectHistoryRefFingerprint] = []
        result.reserveCapacity(refs.count)
        for ref in refs {
            let tip = try await git.checked(
                ["rev-parse", "--verify", ref], in: project.rootPath)
            result.append(ProjectHistoryRefFingerprint(ref: ref, tipSHA: tip))
        }
        return result
    }

    private func replaceProjectHistoryBranchIndex(
        _ writer: HydrangeaHistoryBranchIndex.Writer, projectUUID: UUID
    ) async throws {
        let index = (await store.historyBranchIndex(projectUUID: projectUUID)
            ?? HydrangeaHistoryBranchIndex(writers: []))
            .replacing(writer: writer)
        try await store.replaceHistoryBranchIndex(index, projectUUID: projectUUID)
    }

    private func advancePreparedRootHead(
        _ head: HydrangeaHead, projectUUID: UUID
    ) async throws {
        if head.retention?.v == HydrangeaHeadRetention.version,
            try await store.manifest(id: head.manifestID, projectUUID: projectUUID)?.parentManifest
                == nil
        {
            try await store.advanceHeadWithRetention(head)
        } else {
            try await store.advanceHead(head)
        }
    }

    /// Raise this writer's durable epoch record to whatever its project-scoped lanes now publish,
    /// and retire any epoch this process had allocated but not yet managed to publish.
    ///
    /// Best-effort on purpose: the content is already durable and announced by the time this runs,
    /// and the record is a floor, so a failure here costs one redundant recovery attempt on the
    /// next pass rather than anything the mesh can observe.
    private func persistProjectWriterEpochFloor(projectUUID: UUID, owner: String) async {
        guard let heads = try? await store.strictWriterHeads(projectUUID: projectUUID) else {
            return
        }
        let published = heads.compactMap { storedKey, head -> UInt64? in
            guard HydrangeaStoredHeadKey.isWriterDiscriminated(storedKey.streamKey),
                storedKey.writerDeviceID == owner
            else { return nil }
            return head.ownerGeneration
        }.max()
        guard let published,
            (try? await store.ensureWriterEpoch(
                projectUUID: projectUUID, writerDeviceID: owner, atLeast: published,
                updatedAtMs: UInt64(Date().timeIntervalSince1970 * 1_000))) != nil
        else { return }
        pendingProjectWriterEpochs[projectUUID] = nil
    }

    /// The periodic project pass: capture this project's content once, and say whether anything
    /// moved so the cadence can back off on a quiet project.
    ///
    /// Non-throwing by design, exactly like the session pass above: a project mid-rebase, on a
    /// detached HEAD, or with a working tree that will not sit still is an ordinary state of
    /// affairs on a developer's machine, not something to spin the producer hot over. All of it
    /// scores as a no-op and is retried on the next due tick.
    private func produceProjectContent(_ project: ProjectInput, owner: String) async -> Bool {
        guard let generation = await projectWriterGeneration(
            projectUUID: project.uuid, owner: owner)
        else { return false }
        let ref = await projectRef(for: project)
        guard projectTakesContentPath(ref) else {
            return await produceExcludedProjectHistory(
                project, ref: ref, owner: owner, generation: generation)
        }
        guard let promisedRefs = try? await promisedBranchRefs(project, strict: false),
            !promisedRefs.isEmpty
        else { return false }
        let lane = await classifyProjectLane(project, owner: owner, generation: generation)
        let reseed: Bool
        switch lane {
        case .ready:
            reseed = false
        case .empty, .needsSelfContainedReseed:
            guard admitReseed(projectUUID: project.uuid) else {
                materializationReadyProjects.remove(project.uuid)
                noteProjectContentDiagnostic(
                    projectUUID: project.uuid,
                    "a parentless project-content pair is waiting for this pass's reseed grant")
                return false
            }
            reseed = true
        case .unreadable(let reason):
            materializationReadyProjects.remove(project.uuid)
            noteProjectContentDiagnostic(projectUUID: project.uuid, reason)
            return false
        }
        guard let outcome = try? await captureProjectContent(
            project, owner: owner, generation: generation, reseed: reseed,
            strict: false, branchRefs: promisedRefs)
        else { return false }
        guard let root = outcome.root else {
            // The capture barrier would not call the tree settled. Nothing was published for the
            // root lane, so there is nothing to pin — an ordinary state of affairs, not a defect.
            materializationReadyProjects.remove(project.uuid)
            noteProjectContentDiagnostic(
                projectUUID: project.uuid, "the working tree would not sit still for a capture")
            return outcome.changed
        }
        do {
            _ = try await validatedProjectPin(
                project, owner: owner, generation: generation, root: root)
            materializationReadyProjects.insert(project.uuid)
            projectContentDiagnostics[project.uuid] = nil
        } catch {
            // Was a bare `try?`, which removed readiness and said nothing — so a reseed pass that
            // left a promised ref unproven looked exactly like a project that had simply not been
            // captured yet, forever. The refusal is kept here rather than thrown: the periodic
            // pass is still a no-op tick, but a readable one.
            materializationReadyProjects.remove(project.uuid)
            noteProjectContentDiagnostic(
                projectUUID: project.uuid, String(describing: error))
        }
        return outcome.changed
    }

    /// Does this project take the segmented project-content path under the current policy?
    private func projectTakesContentPath(_ ref: HydrangeaManifest.ProjectRef) -> Bool {
        switch projectContentPolicy {
        case .allEnrolledProjects: return true
        case .localOnlyProjects: return ref.localOnly
        }
    }

    /// The pre-slice-2 project-content pass, kept verbatim for a project the content policy
    /// excludes: one thin `history` pack for the default branch, negated against origin's
    /// last-known default tip, no root checkout, no reseed, and no pin. Returns whether a new
    /// manifest was produced, so the project cadence still backs off on a quiet project.
    private func produceExcludedProjectHistory(
        _ project: ProjectInput, ref: HydrangeaManifest.ProjectRef, owner: String,
        generation: UInt64
    ) async -> Bool {
        materializationReadyProjects.remove(project.uuid)
        noteProjectContentDiagnostic(
            projectUUID: project.uuid,
            "the project-content policy excludes this project from full-history production")
        let captured = await produceLegacyProjectHistory(
            project, ref: ref, branchRef: "refs/heads/\(project.defaultBranch)", owner: owner,
            generation: generation)
        if captured {
            await announceHead(
                stream: .history, sessionID: nil, project: project.uuid, owner: owner)
        }
        await persistProjectWriterEpochFloor(projectUUID: project.uuid, owner: owner)
        return captured
    }

    /// The legacy origin-negated project history capture, shared by the excluded periodic pass and
    /// the excluded release fence. Returns whether a new manifest was produced.
    private func produceLegacyProjectHistory(
        _ project: ProjectInput, ref: HydrangeaManifest.ProjectRef, branchRef: String,
        owner: String, generation: UInt64
    ) async -> Bool {
        let originSafe = ref.localOnly ? nil : await lastKnownOriginDefault(project)
        let produced = try? await snapshotter.snapshotHistory(
            project: ref, sessionID: nil, repoPath: project.rootPath, ref: branchRef,
            originSafeSHA: originSafe, ownerDeviceID: owner, ownerGeneration: generation)
        return (produced ?? nil) != nil
    }

    /// Admit at most one reseed per producer pass, rotating by `uuidString`.
    ///
    /// A reseed re-packs a project's entire graph. On the first pass after an upgrade *every*
    /// enrolled project is owed one, and the pass ran them back to back — a thundering herd of
    /// whole-repository packs on a machine the user is trying to work on. One per pass turns that
    /// into a rollout that finishes in as many ticks as there are projects, which is the right
    /// trade for work nothing is waiting on. The dispatch barrier and the release fence are
    /// deliberately exempt: something *is* waiting on those.
    ///
    /// `tickSessions` advances `producerPassSeq` exactly once before the separately fenced project
    /// turns begin. Project cadence and activity never mutate it.
    private func admitReseed(projectUUID: UUID) -> Bool {
        if reseedPassSeq != producerPassSeq {
            // A whole pass in which the rotation cursor was the only thing holding a reseed back
            // means the cursor has run off the end of the roster. Clear it, so the next pass
            // starts from the lowest UUID again instead of starving everything below it.
            if !reseedGrantedThisPass, reseedDeferredByRotation { lastReseededProjectUUID = nil }
            reseedPassSeq = producerPassSeq
            reseedGrantedThisPass = false
            reseedDeferredByRotation = false
        }
        guard !reseedGrantedThisPass else { return false }
        if let last = lastReseededProjectUUID, projectUUID.uuidString <= last.uuidString {
            reseedDeferredByRotation = true
            return false
        }
        reseedGrantedThisPass = true
        lastReseededProjectUUID = projectUUID
        return true
    }

    /// Resolve this device's durable project-content epoch. A first capture starts at one. An
    /// existing exact lane is resumed and raises the durable floor; a missing lane is recovered
    /// from peers before an increment is considered. A peer that still advertises the lane but
    /// fails a fetch is a transient failure, never evidence authorizing a new epoch.
    private func projectWriterGeneration(projectUUID: UUID, owner: String) async -> UInt64? {
        let localHeads: [HydrangeaStoredHeadKey: HydrangeaHead]
        do {
            localHeads = try await store.strictWriterHeads(projectUUID: projectUUID)
        } catch {
            return nil
        }
        let localGeneration = localHeads.compactMap { storedKey, head -> UInt64? in
            guard HydrangeaStoredHeadKey.isWriterDiscriminated(storedKey.streamKey),
                storedKey.writerDeviceID == owner
            else { return nil }
            return head.ownerGeneration
        }.max()
        let updatedAtMs = UInt64(Date().timeIntervalSince1970 * 1_000)
        if let localGeneration {
            guard let epoch = try? await store.ensureWriterEpoch(
                projectUUID: projectUUID, writerDeviceID: owner,
                atLeast: localGeneration, updatedAtMs: updatedAtMs)
            else { return nil }
            pendingProjectWriterEpochs[projectUUID] = nil
            return epoch.ownerGeneration
        }
        if let pending = pendingProjectWriterEpochs[projectUUID] { return pending }

        let persisted: HydrangeaWriterEpochRecord?
        do {
            persisted = try await store.writerEpoch(
                projectUUID: projectUUID, writerDeviceID: owner)
        } catch {
            return nil
        }
        let peerState = await coordinator?.peerWriterHeadState() ?? [:]
        let recoveryPeers = peerState.compactMap { peer, heads -> (String, UInt64)? in
            let generation = heads.compactMap { storedKey, head -> UInt64? in
                guard storedKey.streamKey.projectUUID == projectUUID,
                    HydrangeaStoredHeadKey.isWriterDiscriminated(storedKey.streamKey),
                    storedKey.writerDeviceID == owner
                else { return nil }
                return head.ownerGeneration
            }.max()
            return generation.map { (peer, $0) }
        }
        let peerGeneration = recoveryPeers.map(\.1).max()

        if let peerGeneration,
            persisted == nil || peerGeneration >= persisted!.ownerGeneration
        {
            guard let coordinator else { return nil }
            do {
                _ = try await coordinator.ensureProjectCurrent(
                    projectUUID: projectUUID,
                    candidates: recoveryPeers.map(\.0).sorted(), progress: { _ in })
                let recovered = try await store.strictWriterHeads(projectUUID: projectUUID)
                let generation = recovered.compactMap { storedKey, head -> UInt64? in
                    guard HydrangeaStoredHeadKey.isWriterDiscriminated(storedKey.streamKey),
                        storedKey.writerDeviceID == owner
                    else { return nil }
                    return head.ownerGeneration
                }.max()
                guard let generation,
                    let epoch = try? await store.ensureWriterEpoch(
                        projectUUID: projectUUID, writerDeviceID: owner,
                        atLeast: generation, updatedAtMs: updatedAtMs)
                else { return nil }
                return epoch.ownerGeneration
            } catch {
                return nil
            }
        }

        guard persisted != nil else { return 1 }
        // A durable epoch with no exact recoverable lane proves this writer existed and was lost.
        // Allocate once per process and retry publication at that value. Across a restart an
        // unpublished value is deliberately skipped: generations only need to be monotonic, while
        // reusing one after genuine loss could collide with unseen `(generation, seq)` content and
        // quarantine the lane.
        guard let incremented = try? await store.incrementWriterEpoch(
            projectUUID: projectUUID, writerDeviceID: owner, updatedAtMs: updatedAtMs)
        else { return nil }
        pendingProjectWriterEpochs[projectUUID] = incremented.ownerGeneration
        return incremented.ownerGeneration
    }

    /// Landing-site production (§6.6 as amended): extend the per-project base chain for
    /// `branch` (default: the project's default branch; nvrsion callers pass the trunk)
    /// **synchronously**, returning the chain head that now covers the branch tip — the
    /// `requiredHeads` input for a fenced lock release (§17.4). Must run *before* the release
    /// is published. Returns the current chain head even when the tip was already covered
    /// (no new manifest ⇒ the existing head is the fence).
    public func produceBaseHistoryNow(
        _ project: ProjectInput, branch: String? = nil
    ) async -> HydrangeaHead? {
        guard let owner = ownerDeviceID() else {
            skipProduction("produceBaseHistoryNow")
            return nil
        }
        return await produceBaseHistory(project, branch: branch, owner: owner)
    }

    private func produceBaseHistory(
        _ project: ProjectInput, branch: String?, owner: String
    ) async -> HydrangeaHead? {
        guard await enrollmentState(for: project) == .enrolled,
            custodyKeyEnsured(for: project)
        else { return nil }
        guard let generation = await projectWriterGeneration(
            projectUUID: project.uuid, owner: owner)
        else { return nil }
        let ref = await projectRef(for: project)
        let branchRef = "refs/heads/\(branch ?? project.defaultBranch)"
        var legacyCaptured = false
        if projectTakesContentPath(ref) {
            guard var refs = try? await promisedBranchRefs(project, strict: false) else {
                return nil
            }
            if !refs.contains(branchRef) {
                guard await branchRefExists(branchRef, in: project.rootPath) else { return nil }
                refs.append(branchRef)
            }
            let reseed: Bool
            switch await classifyProjectLane(project, owner: owner, generation: generation) {
            case .ready:
                reseed = false
            case .empty, .needsSelfContainedReseed:
                reseed = true
            case .unreadable(let reason):
                noteProjectContentDiagnostic(projectUUID: project.uuid, reason)
                return nil
            }
            do {
                _ = try await captureProjectContent(
                    project, owner: owner, generation: generation, reseed: reseed,
                    strict: false, branchRefs: refs, followUpIfJoined: true)
            } catch {
                return nil
            }
        } else {
            // The content policy excludes this project, so its fence rides exactly the chain it
            // always did: one thin pack over `origin/<default>`. The head is still a real fence —
            // it covers the branch tip for every device that shares this project's origin, which
            // before this slice was the only kind of device there was.
            legacyCaptured = await produceLegacyProjectHistory(
                project, ref: ref, branchRef: branchRef, owner: owner, generation: generation)
        }
        let storedKey = HydrangeaStoredHeadKey(
            streamKey: HydrangeaStreamKey(
                projectUUID: project.uuid, stream: .history, sessionID: nil),
            writerDeviceID: owner)
        guard let head = try? await store.strictWriterHeads(
                projectUUID: project.uuid)[storedKey],
            (try? await store.ensureWriterEpoch(
                projectUUID: project.uuid, writerDeviceID: owner,
                atLeast: head.ownerGeneration,
                updatedAtMs: UInt64(Date().timeIntervalSince1970 * 1_000))) != nil
        else { return nil }
        pendingProjectWriterEpochs[project.uuid] = nil
        if legacyCaptured { await announceHead(head, verifiedOwner: owner) }
        return head
    }

    /// Landing-site production of a **session-branch** history head (§17.4: a nested child's
    /// release also fences on its parent session's branch content). Same synchronous
    /// discipline as `produceBaseHistoryNow`.
    public func produceSessionHistoryNow(_ session: SessionInput) async -> HydrangeaHead? {
        guard let owner = ownerDeviceID() else {
            skipProduction("produceSessionHistoryNow")
            return nil
        }
        guard await enrollmentState(for: session.project) == .enrolled,
            custodyKeyEnsured(for: session.project)
        else { return nil }
        let ref = await projectRef(for: session.project)
        let originSafe = await originSafeSHA(
            project: session.project, ref: ref, baseSHA: session.baseSHA,
            repoPath: session.worktreePath)
        let produced = try? await snapshotter.snapshotHistory(
            project: ref, sessionID: session.sessionID, repoPath: session.worktreePath,
            ref: "refs/heads/\(session.branch)", baseSHA: session.baseSHA,
            originSafeSHA: originSafe, ownerDeviceID: owner,
            ownerGeneration: session.ownerGeneration)
        if produced != nil {
            await announceHead(
                stream: .history, sessionID: session.sessionID, project: session.project.uuid, owner: owner)
        }
        let key = HydrangeaStreamKey(
            projectUUID: session.project.uuid, stream: .history, sessionID: session.sessionID)
        return await store.heads(projectUUID: session.project.uuid)[key]
    }

    // MARK: - Materialization readiness and the dispatch capture barrier

    /// The stored head key for one of a project's two writer-discriminated lanes.
    private func projectLaneKey(
        _ stream: HydrangeaStreamKind, projectUUID: UUID, owner: String
    ) -> HydrangeaStoredHeadKey {
        HydrangeaStoredHeadKey(
            streamKey: HydrangeaStreamKey(
                projectUUID: projectUUID, stream: stream, sessionID: nil),
            writerDeviceID: owner)
    }

    /// Both project-scoped lane heads, read **strictly**. An unreadable heads file must never
    /// present as an absent lane here: "absent" is what authorizes a reseed, and reseeding a lane
    /// that is merely unreadable throws away a base that is still perfectly good.
    private func projectLaneHeads(
        projectUUID: UUID, owner: String, ownerGeneration: UInt64? = nil
    ) async throws -> (history: HydrangeaHead?, root: HydrangeaHead?) {
        let heads = try await store.strictWriterHeads(projectUUID: projectUUID)
        let history = heads[projectLaneKey(.history, projectUUID: projectUUID, owner: owner)]
        let root = heads[projectLaneKey(.worktreeSnapshot, projectUUID: projectUUID, owner: owner)]
        return (
            history: history.flatMap {
                ownerGeneration == nil || $0.ownerGeneration == ownerGeneration ? $0 : nil
            },
            root: root.flatMap {
                ownerGeneration == nil || $0.ownerGeneration == ownerGeneration ? $0 : nil
            }
        )
    }

    /// Walk a pinned project-history head back to its parentless start and validate the whole
    /// closure as a self-contained marked base, returning it partitioned into capture groups.
    ///
    /// Deliberately the *receiver's* validator rather than a producer-side approximation of it:
    /// the only proof worth having is that the code which will refuse this closure on some other
    /// device accepts it here first.
    ///
    /// Memoized (``validatedClosureMemo``): a closure this service already validated at an
    /// unchanged removal generation and memo epoch answers without a walk, and a head that moved
    /// is walked only back to the last validated one. `requireShards` misses an entry whose closure
    /// shards were never seen present, so the caller's shard loop runs on what a walk returns and
    /// is skipped only when the memo has already watched it pass. Failures are never remembered.
    private func validatedHistoryClosure(
        pin: HydrangeaMaterializationPin, requireShards: Bool
    ) async throws -> ValidatedHistoryClosure {
        let memo = validatedClosureMemo
        defer {
            if let report = memo.takeReport() {
                compactionLog.notice("\(report, privacy: .public)")
            }
        }
        let key = HydrangeaValidatedClosureMemo.ClosureKey(pin: pin)
        // Taken before anything is read, so a removal or invalidation during the walk leaves the
        // result stamped stale.
        let token = memo.token(
            projectUUID: pin.projectUUID,
            removalGeneration: await store.contentRemovalGeneration(projectUUID: pin.projectUUID))
        if let proven = memo.closure(
            key, headSnapshotSeq: pin.history.snapshotSeq, token: token,
            requireShards: requireShards)
        {
            return ValidatedHistoryClosure(proven: proven, groups: nil, key: key, token: token)
        }
        let restore = HydrangeaRestore(
            git: git, store: store, keyProvider: { [custody] in
                custody.key(for: $0, onFailure: reportHydrangeaKeyReadDiagnostic)
            }, chainMemo: memo)
        let entries = try await restore.chain(
            from: pin.history.manifestID, projectUUID: pin.projectUUID)
        let groups = try HydrangeaRestore.validateHistorySegments(entries, pin: pin)
        // The latest group naming a ref is the one that promises its tip. An earlier group's tip
        // for the same ref is still contained in the closure, so nothing is lost by preferring the
        // newest — and the newest is the only one that can equal the repository's current tip.
        var proven: [String: String] = [:]
        for group in groups {
            guard let ref = group[0].manifest.branch,
                let tip = group[0].manifest.branchTipSHA
            else { continue }
            proven[ref] = tip
        }
        memo.storeChain(entries, projectUUID: pin.projectUUID, token: token)
        if let head = entries.last {
            memo.storeClosure(
                key, proven: proven, closureLength: entries.count,
                headSnapshotSeq: head.manifest.snapshotSeq, shardsVerified: false, token: token)
        }
        return ValidatedHistoryClosure(proven: proven, groups: groups, key: key, token: token)
    }

    /// A validated history closure: the refs it proves, and — from a walk — the groups whose shards
    /// the caller still checks. `groups` is nil on a memo hit that already watched them pass.
    private struct ValidatedHistoryClosure {
        let proven: [String: String]
        let groups: [[HydrangeaRestore.HistorySegmentEntry]]?
        let key: HydrangeaValidatedClosureMemo.ClosureKey
        let token: HydrangeaValidatedClosureMemo.Token?
    }

    /// Classify only this device's exact project-content lane. Absence authorizes a new paired
    /// baseline; a receiver-recognized old partial lane authorizes a policy reseed; every other
    /// read or validation failure is corruption/unknown and must leave both heads untouched.
    private func classifyProjectLane(
        _ project: ProjectInput, owner: String, generation: UInt64
    ) async -> ProjectLaneClassification {
        do {
            let lanes = try await projectLaneHeads(
                projectUUID: project.uuid, owner: owner, ownerGeneration: generation)
            if lanes.history == nil, lanes.root == nil { return .empty }

            let openedRoot: (branch: String, tipSHA: String)?
            if let root = lanes.root {
                let manifest = try await exactProjectLaneManifest(
                    root, stream: .worktreeSnapshot, projectUUID: project.uuid,
                    owner: owner, generation: generation)
                guard let branch = manifest.branch, !branch.isEmpty,
                      let tipSHA = manifest.branchTipSHA, !tipSHA.isEmpty
                else {
                    return .unreadable(
                        "the project root-checkout head is not structurally complete")
                }
                openedRoot = (branch, tipSHA)
            } else {
                openedRoot = nil
            }
            if lanes.history == nil { return .needsSelfContainedReseed }

            if let history = lanes.history {
                let historyManifest = try await exactProjectLaneManifest(
                    history, stream: .history, projectUUID: project.uuid,
                    owner: owner, generation: generation)
                if let root = lanes.root,
                    (history.keyGeneration ?? 1) != (root.keyGeneration ?? 1)
                {
                    return .unreadable(
                        "the project-content heads do not form one exact lane")
                }
                if historyManifest.historySegment == nil {
                    try await verifyReadablePartialHistory(
                        from: history, projectUUID: project.uuid,
                        owner: owner, generation: generation)
                    return .needsSelfContainedReseed
                }
                let probe = HydrangeaPinnedHead(
                    projectUUID: project.uuid, stream: .history, writerDeviceID: owner,
                    manifestID: history.manifestID, ownerGeneration: generation,
                    snapshotSeq: history.snapshotSeq, keyGeneration: history.keyGeneration)
                let probePin = HydrangeaMaterializationPin(
                    sourceDeviceID: owner, projectUUID: project.uuid, history: probe,
                    rootCheckout: probe, branches: [], headBranch: "", headTipSHA: "")
                do {
                    _ = try await validatedHistoryClosure(pin: probePin, requireShards: false)
                } catch HydrangeaRestoreError.incompleteHistoryBase {
                    try await verifyReadablePartialHistory(
                        from: history, projectUUID: project.uuid,
                        owner: owner, generation: generation)
                    return .needsSelfContainedReseed
                }
            }

            guard let history = lanes.history, let root = lanes.root, let openedRoot else {
                return .needsSelfContainedReseed
            }
            let checkout = HydrangeaSnapshotter.RootCheckout(
                manifestID: root.manifestID, head: root,
                branch: openedRoot.branch, tipSHA: openedRoot.tipSHA)
            do {
                _ = try await validatedProjectPin(
                    project, owner: owner, generation: generation, root: checkout)
                return .ready(checkout)
            } catch HydrangeaRestoreError.incompleteHistoryBase {
                return .needsSelfContainedReseed
            } catch HydrangeaRestoreError.promisedTipMissing {
                return .needsSelfContainedReseed
            } catch {
                return .unreadable(
                    "the project-content lane failed strict validation: \(error)")
            }
        } catch {
            return .unreadable(
                "the project-content lane could not be read strictly: \(error)")
        }
    }

    private func exactProjectLaneManifest(
        _ head: HydrangeaHead, stream: HydrangeaStreamKind, projectUUID: UUID,
        owner: String, generation: UInt64
    ) async throws -> HydrangeaManifest {
        guard head.key.projectUUID == projectUUID, head.key.stream == stream,
              head.key.sessionID == nil, head.ownerDeviceID == owner,
              head.ownerGeneration == generation,
              let manifest = try await store.manifest(
                id: head.manifestID, projectUUID: projectUUID),
              manifest.project.uuid == projectUUID, manifest.stream == stream,
              manifest.sessionID == nil, manifest.ownerDeviceID == owner,
              manifest.ownerGeneration == generation,
              manifest.snapshotSeq == head.snapshotSeq,
              (manifest.keyGeneration ?? 1) == (head.keyGeneration ?? 1)
        else {
            throw HydrangeaStoreError.io("a project-content head does not open on its exact lane")
        }
        guard await store.missingShards(for: manifest).isEmpty else {
            throw HydrangeaStoreError.io("a project-content manifest has missing shards")
        }
        return manifest
    }

    private func verifyReadablePartialHistory(
        from head: HydrangeaHead, projectUUID: UUID, owner: String, generation: UInt64
    ) async throws {
        let restore = HydrangeaRestore(
            git: git, store: store, keyProvider: { [custody] in
                custody.key(for: $0, onFailure: reportHydrangeaKeyReadDiagnostic)
            })
        let entries = try await restore.chain(from: head.manifestID, projectUUID: projectUUID)
        guard !entries.isEmpty else {
            throw HydrangeaRestoreError.incompleteHistoryBase
        }
        for entry in entries {
            let manifest = entry.manifest
            // Before per-writer lanes, every device appended to one shared project history head,
            // so a legacy chain's ancestry legitimately interleaves other writers' manifests. The
            // head itself was already opened on this writer's exact lane; an ancestor is only
            // required to be *this* writer's epoch when it is this writer's manifest. A foreign
            // ancestor must still be a segmentless legacy one — a segmented manifest is never
            // shared-lane ancestry. The reseed this authorizes is parentless, so it inherits
            // nothing from these ancestors either way.
            let ownedHere = manifest.ownerDeviceID == owner
            guard manifest.project.uuid == projectUUID, manifest.stream == .history,
                  manifest.sessionID == nil,
                  ownedHere
                    ? manifest.ownerGeneration == generation
                    : manifest.historySegment == nil,
                  (manifest.keyGeneration ?? 1) == (head.keyGeneration ?? 1),
                  manifest.payloadKind == .gitPack,
                  await store.missingShards(for: manifest).isEmpty
            else {
                throw HydrangeaRestoreError.invalidHistorySegments(
                    "the old project-history lane is not a readable legacy chain")
            }
        }
    }

    /// Return the already-durable pin for this device's writer lane without producing anything.
    /// This is the cold-launch preview proof: it reopens the marked full-history closure and root
    /// snapshot with the same validator as dispatch capture, but never takes the mutation fence or
    /// advances a head. Missing/unmarked state is an ordinary nil answer.
    public func existingDurablePin(
        for project: ProjectInput
    ) async throws -> HydrangeaMaterializationPin? {
        guard latestProjectInventory[project.uuid] == project,
              projectHistoryBudgetRefusals[project.uuid] == nil,
              let owner = ownerDeviceID(), !owner.isEmpty
        else { return nil }
        guard projectTakesContentPath(await projectRef(for: project)) else { return nil }
        let lanes = try await projectLaneHeads(projectUUID: project.uuid, owner: owner)
        guard let generation = lanes.history?.ownerGeneration else { return nil }
        guard case .ready(let root) = await classifyProjectLane(
            project, owner: owner, generation: generation)
        else { return nil }
        return try await validatedProjectPin(
            project, owner: owner, generation: generation, root: root)
    }

    /// Build this project's materialization pin from its exact local writer lane and prove every
    /// claim it makes before handing it back. Throws rather than returning a partial pin.
    ///
    /// What is proved, in order: both lane heads open; both manifests are project-scoped, on this
    /// writer's exact epoch and key generation, and agree with the head coordinates naming them;
    /// the root manifest describes the branch and tip the capture barrier settled on; the history
    /// closure is a valid marked base; every promised ref is proven by that closure at the tip the
    /// pin names; and every shard the closure and the root manifest reference is present on disk.
    private func validatedProjectPin(
        _ project: ProjectInput, owner: String, generation: UInt64,
        root: HydrangeaSnapshotter.RootCheckout
    ) async throws -> HydrangeaMaterializationPin {
        guard !owner.isEmpty else {
            throw HydrangeaStoreError.io("a pin cannot name an empty source device")
        }
        let lanes = try await projectLaneHeads(
            projectUUID: project.uuid, owner: owner, ownerGeneration: generation)
        guard let historyHead = lanes.history, let rootHead = lanes.root else {
            throw HydrangeaRestoreError.incompleteHistoryBase
        }
        // The pin names the root head this capture settled on, never one the lane drifted to
        // while the pin was being assembled.
        guard rootHead.manifestID == root.head.manifestID else {
            throw HydrangeaRestoreError.invalidHistorySegments(
                "the root lane moved under the capture")
        }
        guard let historyManifest = try await store.manifest(
            id: historyHead.manifestID, projectUUID: project.uuid)
        else { throw HydrangeaRestoreError.missingManifest(historyHead.manifestID) }
        guard let rootManifest = try await store.manifest(
            id: rootHead.manifestID, projectUUID: project.uuid)
        else { throw HydrangeaRestoreError.missingManifest(rootHead.manifestID) }

        let keyGeneration = historyManifest.keyGeneration ?? 1
        guard historyManifest.project.uuid == project.uuid,
            historyManifest.stream == .history, historyManifest.sessionID == nil,
            historyManifest.ownerDeviceID == owner,
            historyManifest.ownerGeneration == generation,
            historyHead.ownerGeneration == generation,
            historyHead.snapshotSeq == historyManifest.snapshotSeq,
            rootManifest.project.uuid == project.uuid,
            rootManifest.stream == .worktreeSnapshot, rootManifest.sessionID == nil,
            rootManifest.ownerDeviceID == owner,
            rootManifest.ownerGeneration == generation,
            rootHead.ownerGeneration == generation,
            rootHead.snapshotSeq == rootManifest.snapshotSeq,
            (rootManifest.keyGeneration ?? 1) == keyGeneration,
            rootManifest.branch == root.branch, rootManifest.branchTipSHA == root.tipSHA
        else {
            throw HydrangeaRestoreError.invalidHistorySegments(
                "the project's lane heads do not open as this device's own generation-"
                    + "\(generation) lane")
        }

        let pinnedHistory = HydrangeaPinnedHead(
            projectUUID: project.uuid, stream: .history, writerDeviceID: owner,
            manifestID: historyHead.manifestID, ownerGeneration: generation,
            snapshotSeq: historyManifest.snapshotSeq,
            keyGeneration: historyManifest.keyGeneration)
        let pinnedRoot = HydrangeaPinnedHead(
            projectUUID: project.uuid, stream: .worktreeSnapshot, writerDeviceID: owner,
            manifestID: rootHead.manifestID, ownerGeneration: generation,
            snapshotSeq: rootManifest.snapshotSeq, keyGeneration: rootManifest.keyGeneration)
        // Validated before `branches` is known, which is sound because the closure validator reads
        // only the pinned history lane; the branches it proves are then read back out of it.
        let closure = try await validatedHistoryClosure(
            pin: HydrangeaMaterializationPin(
                sourceDeviceID: owner, projectUUID: project.uuid, history: pinnedHistory,
                rootCheckout: pinnedRoot, branches: [], headBranch: root.branch,
                headTipSHA: root.tipSHA),
            requireShards: true)

        // The newest group naming each ref (see `validatedHistoryClosure`).
        let proven = closure.proven
        var branches: [HydrangeaPinnedBranch] = []
        var seenRefs = Set<String>()
        for ref in [
            "refs/heads/\(project.defaultBranch)", "refs/heads/\(root.branch)",
        ] where seenRefs.insert(ref).inserted {
            guard let tip = proven[ref] else {
                throw HydrangeaRestoreError.promisedTipMissing(ref)
            }
            branches.append(HydrangeaPinnedBranch(ref: ref, tipSHA: tip))
        }
        guard branches.contains(
            HydrangeaPinnedBranch(ref: "refs/heads/\(root.branch)", tipSHA: root.tipSHA))
        else {
            throw HydrangeaRestoreError.promisedTipMissing(root.tipSHA)
        }

        // A memo hit carries no groups: it already watched this loop pass at an unchanged removal
        // generation, and shards only ever disappear through a removal.
        if let groups = closure.groups {
            for group in groups {
                for entry in group {
                    let missing = await store.missingShards(for: entry.manifest)
                    guard missing.isEmpty else {
                        throw HydrangeaRestoreError.invalidHistorySegments(
                            "manifest \(entry.id) references \(missing.count) missing shard(s)")
                    }
                }
            }
            validatedClosureMemo.markShardsVerified(closure.key, token: closure.token)
        }
        let missingRootShards = await store.missingShards(for: rootManifest)
        guard missingRootShards.isEmpty else {
            throw HydrangeaRestoreError.invalidHistorySegments(
                "the root manifest references \(missingRootShards.count) missing shard(s)")
        }

        return HydrangeaMaterializationPin(
            sourceDeviceID: owner, projectUUID: project.uuid, history: pinnedHistory,
            rootCheckout: pinnedRoot, branches: branches, headBranch: root.branch,
            headTipSHA: root.tipSHA)
    }

    // MARK: - Live project convergence: following other writers' lanes

    /// The current project-content pin of every *other* writer whose lanes this device holds for
    /// `projectUUID`, each validated the way a materializing receiver validates one.
    ///
    /// This is the read half of follow-the-lane convergence: a device holding a project's checkout
    /// applies these to its live checkout so the root checkout and branch tips track the rest of
    /// the mesh instead of freezing at the dispatch pin. A writer whose lanes are incomplete — one
    /// head without the other, a closure with a missing shard, an epoch mismatch — is skipped
    /// rather than thrown: the coordinator is still fetching it, and the next pass retries.
    public func followablePins(projectUUID: UUID) async throws -> [HydrangeaMaterializationPin] {
        guard let owner = ownerDeviceID(), !owner.isEmpty else { return [] }
        let heads = try await store.strictWriterHeads(projectUUID: projectUUID)
        var writers = Set<String>()
        for key in heads.keys
        where key.streamKey.sessionID == nil && key.streamKey.stream == .history {
            if let writer = key.writerDeviceID, !writer.isEmpty, writer != owner {
                writers.insert(writer)
            }
        }
        var pins: [HydrangeaMaterializationPin] = []
        for writer in writers.sorted() {
            guard let pin = try? await foreignProjectPin(projectUUID: projectUUID, writer: writer)
            else { continue }
            pins.append(pin)
        }
        return pins
    }

    /// One foreign writer's pin, proved exactly as ``validatedProjectPin(_:owner:generation:root:)``
    /// proves this device's own — both lanes on one epoch and key generation, a valid marked
    /// history base, every promised ref proven by that closure, every shard on disk — except that
    /// the promised refs are every branch the writer's history proves, not a dispatch's two.
    private func foreignProjectPin(
        projectUUID: UUID, writer: String
    ) async throws -> HydrangeaMaterializationPin {
        let lanes = try await projectLaneHeads(projectUUID: projectUUID, owner: writer)
        guard let historyHead = lanes.history, let rootHead = lanes.root,
            historyHead.ownerGeneration == rootHead.ownerGeneration
        else { throw HydrangeaRestoreError.incompleteHistoryBase }
        let generation = historyHead.ownerGeneration
        guard let historyManifest = try await store.manifest(
            id: historyHead.manifestID, projectUUID: projectUUID)
        else { throw HydrangeaRestoreError.missingManifest(historyHead.manifestID) }
        guard let rootManifest = try await store.manifest(
            id: rootHead.manifestID, projectUUID: projectUUID)
        else { throw HydrangeaRestoreError.missingManifest(rootHead.manifestID) }

        let keyGeneration = historyManifest.keyGeneration ?? 1
        guard historyManifest.project.uuid == projectUUID,
            historyManifest.stream == .history, historyManifest.sessionID == nil,
            historyManifest.ownerDeviceID == writer,
            historyManifest.ownerGeneration == generation,
            historyHead.snapshotSeq == historyManifest.snapshotSeq,
            rootManifest.project.uuid == projectUUID,
            rootManifest.stream == .worktreeSnapshot, rootManifest.sessionID == nil,
            rootManifest.ownerDeviceID == writer,
            rootManifest.ownerGeneration == generation,
            rootHead.snapshotSeq == rootManifest.snapshotSeq,
            (rootManifest.keyGeneration ?? 1) == keyGeneration,
            let headBranch = rootManifest.branch, let headTip = rootManifest.branchTipSHA
        else {
            throw HydrangeaRestoreError.invalidHistorySegments(
                "writer \(writer)'s lane heads do not open as one generation-\(generation) lane")
        }

        let pinnedHistory = HydrangeaPinnedHead(
            projectUUID: projectUUID, stream: .history, writerDeviceID: writer,
            manifestID: historyHead.manifestID, ownerGeneration: generation,
            snapshotSeq: historyManifest.snapshotSeq,
            keyGeneration: historyManifest.keyGeneration)
        let pinnedRoot = HydrangeaPinnedHead(
            projectUUID: projectUUID, stream: .worktreeSnapshot, writerDeviceID: writer,
            manifestID: rootHead.manifestID, ownerGeneration: generation,
            snapshotSeq: rootManifest.snapshotSeq, keyGeneration: rootManifest.keyGeneration)
        let closure = try await validatedHistoryClosure(
            pin: HydrangeaMaterializationPin(
                sourceDeviceID: writer, projectUUID: projectUUID, history: pinnedHistory,
                rootCheckout: pinnedRoot, branches: [], headBranch: headBranch,
                headTipSHA: headTip),
            requireShards: true)

        let proven = closure.proven
        // Unlike a dispatch pin, the history lane may be *ahead* of the root lane here: a landed
        // merge produces base history at once (the fenced lock release) while the root checkout is
        // recaptured on its own cadence. Refs follow the newest proven tips; the root replay is
        // the follower's to defer until the checked-out branch sits at `headTipSHA` again.
        let headRef = "refs/heads/\(headBranch)"
        guard let provenHeadTip = proven[headRef] else {
            throw HydrangeaRestoreError.promisedTipMissing(headTip)
        }
        // The checked-out branch first, as a dispatch pin orders it; the rest in a stable order.
        let branches = [HydrangeaPinnedBranch(ref: headRef, tipSHA: provenHeadTip)]
            + proven.filter { $0.key != headRef }.sorted { $0.key < $1.key }
                .map { HydrangeaPinnedBranch(ref: $0.key, tipSHA: $0.value) }

        if let groups = closure.groups {
            for group in groups {
                for entry in group {
                    guard (await store.missingShards(for: entry.manifest)).isEmpty else {
                        throw HydrangeaRestoreError.invalidHistorySegments(
                            "manifest \(entry.id) has shards still in flight")
                    }
                }
            }
            validatedClosureMemo.markShardsVerified(closure.key, token: closure.token)
        }
        guard (await store.missingShards(for: rootManifest)).isEmpty else {
            throw HydrangeaRestoreError.invalidHistorySegments(
                "the root manifest has shards still in flight")
        }

        return HydrangeaMaterializationPin(
            sourceDeviceID: writer, projectUUID: projectUUID, history: pinnedHistory,
            rootCheckout: pinnedRoot, branches: branches, headBranch: headBranch,
            headTipSHA: headTip)
    }

    /// Capture this project's content *now*, exactly, and return the pin a mesh dispatch hands to
    /// the device that will materialize it (§ dispatch barrier).
    ///
    /// Refuses with ``HydrangeaProjectCaptureError`` for every expected answer — a project that is
    /// not in the latest admitted inventory, a repository shape that cannot be reproduced, a
    /// checkout mid-operation, a working tree that will not sit still. Ordinary I/O, crypto, store
    /// and Git failures propagate unchanged; no refusal returns a stale or partial pin.
    public func captureProjectForDispatch(
        _ project: ProjectInput
    ) async throws -> HydrangeaMaterializationPin {
        guard latestProjectInventory[project.uuid] == project else {
            throw HydrangeaProjectCaptureError.ineligible(.notAdmitted)
        }
        guard let owner = ownerDeviceID(), !owner.isEmpty else {
            skipProduction("captureProjectForDispatch")
            throw HydrangeaProjectCaptureError.ineligible(.ownerUnavailable)
        }
        let admission = await captureAdmission(projectUUID: project.uuid)
        guard admission == .admitted else {
            throw HydrangeaProjectCaptureError.ineligible(.captureBlocked(admission))
        }
        guard custodyKeyEnsured(for: project) else {
            throw HydrangeaProjectCaptureError.ineligible(.projectKeyUnavailable)
        }
        // Probed fresh rather than read out of the enrollment cache: that cache holds a
        // human-readable reason string, and this caller is owed a typed cause it can branch on.
        // Enrollment *is* these three rules (§17.6), so answering them answers enrollment.
        let shape = try await TransferGitProbe(git: git).repoShape(rootPath: project.rootPath)
        if shape.isShallow {
            throw HydrangeaProjectCaptureError.ineligible(.shallowRepository)
        }
        if shape.isPartialClone {
            throw HydrangeaProjectCaptureError.ineligible(.partialClone)
        }
        if shape.usesLFS { throw HydrangeaProjectCaptureError.ineligible(.gitLFS) }
        // After the shape probes, not before: a shallow or partial clone is refused for what it
        // is, which is the more specific and more actionable answer, and stays refused after the
        // all-enrolled slice flips the default below.
        guard projectTakesContentPath(await projectRef(for: project)) else {
            throw HydrangeaProjectCaptureError.ineligible(.projectContentPolicyExcluded)
        }
        guard let fence = projectMutationFence else {
            throw HydrangeaProjectCaptureError.ineligible(.fenceUnavailable)
        }

        // Dispatch capture is immediate and resets the project cadence rather than waiting for
        // its deadline — and it does so before queueing, so a long wait behind a writer does not
        // also postpone the periodic pass that follows.
        noteProjectActivity(projectUUID: project.uuid)
        // Exactly one waiting reader, taken once and held across history capture, root capture,
        // every stability retry, final-head verification and pin construction. Three admissions
        // would be three windows for a queued writer to slip through between observations, which
        // is precisely what this barrier exists to close. Released exactly once on either path:
        // `defer` cannot await, so both exits are written out.
        let lease = try await fence.acquireReader(projectUUID: project.uuid)
        do {
            let pin = try await captureProjectForDispatch(project, owner: owner)
            await fence.releaseReader(lease)
            return pin
        } catch {
            await fence.releaseReader(lease)
            throw error
        }
    }

    /// The dispatch barrier's body, run under one already-held waiting reader lease.
    private func captureProjectForDispatch(
        _ project: ProjectInput, owner: String
    ) async throws -> HydrangeaMaterializationPin {
        guard let generation = await projectWriterGeneration(
            projectUUID: project.uuid, owner: owner)
        else {
            throw HydrangeaStoreError.io(
                "the writer epoch for project \(project.uuid.uuidString) could not be resolved")
        }
        // The initial attempt plus two retries, each of which redoes the *entire* sequence —
        // history decisions included — because a tree that moved may have moved a branch too.
        var lastFailure: Error?
        for _ in 0..<3 {
            let reseed: Bool
            switch await classifyProjectLane(project, owner: owner, generation: generation) {
            case .ready:
                reseed = false
            case .empty, .needsSelfContainedReseed:
                reseed = true
            case .unreadable(let reason):
                materializationReadyProjects.remove(project.uuid)
                noteProjectContentDiagnostic(projectUUID: project.uuid, reason)
                throw HydrangeaStoreError.io(reason)
            }
            // `strict`: a dispatch pin that cannot promise the default branch must say so with a
            // typed cause, not quietly promise one ref fewer than the receiving device expects.
            // Unpaced for the same reason the release fence is: a caller is blocked on this.
            let outcome = try await captureProjectContent(
                project, owner: owner, generation: generation, reseed: reseed,
                strict: true, followUpIfJoined: true)
            guard let root = outcome.root else {
                // The barrier reported the tree unstable. Nothing was persisted for the root lane
                // and nothing was announced; observe again.
                lastFailure = nil
                continue
            }
            do {
                let pin = try await validatedProjectPin(
                    project, owner: owner, generation: generation, root: root)
                materializationReadyProjects.insert(project.uuid)
                return pin
            } catch {
                // A lane that will not validate is not instability, and reporting it as
                // `captureBusy` would hide a real defect behind a retry. Keep it, and let it out
                // if the remaining attempts do not produce a pin.
                materializationReadyProjects.remove(project.uuid)
                lastFailure = error
            }
        }
        if let lastFailure { throw lastFailure }
        throw HydrangeaProjectCaptureError.captureBusy
    }

    /// Retire a session's producer state, on archive or delete (§7.3 rule 6). Forgets its
    /// cadence and drops the hidden anchor refs and scratch index, so the repo's own `git gc`
    /// can reclaim the snapshot objects it has been pinning — for every session that ever
    /// snapshotted, forever, including ones whose worktree the archived-worktree sweep long ago
    /// reclaimed (`refs/nucleic/*` are shared refs and survive `git worktree remove`).
    ///
    /// Loses no snapshots: the authoritative copies are in the shard store, and restore replays
    /// chains from there without ever resolving an anchor ref. Best-effort, non-throwing and
    /// idempotent, because the callers are teardown paths that must not fail on it — archive
    /// must never fail because ref deletion did.
    ///
    /// `repoPath` is caller-supplied: a retired session is by definition gone from the
    /// capturable batch, so there is nothing left to resolve it from. Pass the session worktree
    /// while it exists (which also reclaims its scratch index), else the project root.
    ///
    /// Dropping the cadence matters as much as the refs: `cadences` and `lastTicked` are keyed
    /// by raw session ID and otherwise never pruned, so without this they'd accumulate an entry
    /// per retired session for the life of the process. It also means an un-archived session
    /// resumes at the base interval rather than inheriting the backoff it was put away with.
    public func retireSession(_ sessionID: String, repoPath: String) async {
        cadences[sessionID] = nil
        lastTicked[sessionID] = nil
        await snapshotter.dropAnchorRefs(sessionID: sessionID, repoPath: repoPath)
    }

    /// Session IDs whose Hydrangea streams in `projectUUID` this device heads and has not
    /// deleted — every chat ``compactSessionHistory(_:project:repoPath:)`` may re-cut and
    /// ``deleteSessionStreams(_:project:)`` may retire, including chats deleted before deletion
    /// retired their streams, whose heads outlived the chat row. Any generation: each chat has
    /// its own since the session fence, and a head this device wrote is at the one it writes at.
    public func ownedSessionIDs(projectUUID: UUID) async -> [String] {
        guard let owner = ownerDeviceID() else { return [] }
        return await snapshotter.ownedSessionIDs(
            projectUUID: projectUUID, ownerDeviceID: owner, ownerGeneration: nil)
    }

    /// The fence generation this device writes `sessionID`'s streams at, for work that has no
    /// `SessionInput` (compaction, deletion): the generation of the session's head when this
    /// device wrote it, else the baseline. A head another device wrote outranks this device's
    /// chain, which is then not this device's to compact or retire at a newer generation.
    private func ownedSessionGeneration(
        _ sessionID: String, projectUUID: UUID, owner: String
    ) async -> UInt64 {
        for (key, head) in await store.heads(projectUUID: projectUUID)
        where key.sessionID == sessionID
            && HydrangeaSnapshotter.retirableSessionStreams.contains(key.stream)
        {
            if let manifest = try? await store.manifest(
                id: head.manifestID, projectUUID: projectUUID),
                manifest.ownerDeviceID == owner
            {
                return head.ownerGeneration
            }
        }
        return SessionOwnership.baselineGeneration
    }

    /// Re-cut an idle session's history chain as one pack thin against the project lane
    /// (``HydrangeaSnapshotter/compactSessionHistory(project:sessionID:repoPath:originSafeSHA:ownerDeviceID:ownerGeneration:minimumSavings:allowStaging:nowMs:)``),
    /// announcing the new head so peers adopt it and their orphan GC drops the old chain too.
    ///
    /// Gated like a capture — admission, enrollment, custody key, owner — because it writes a
    /// head. `repoPath` is caller-supplied for the same reason as ``retireSession(_:repoPath:)``:
    /// the sessions worth compacting are the archived ones `capturableSessions()` leaves out.
    /// Returns the superseded bytes, or nil when nothing was compacted. Never throws: a failure
    /// leaves the chain exactly as it was, and the next sweep simply tries again.
    @discardableResult
    public func compactSessionHistory(
        _ sessionID: String, project: ProjectInput, repoPath: String
    ) async -> UInt64? {
        // A one-off action (Clean Up): it always attempts key recovery, never a recorded miss.
        let judgement = await judgeSessionHistoryCompaction(
            sessionID, project: project, repoPath: repoPath, allowStaging: true,
            periodicKeyGate: false)
        if case .compacted(let superseded) = judgement.verdict { return superseded }
        return nil
    }

    /// ``compactSessionHistory(_:project:repoPath:)`` that says what happened, for the sweep's
    /// summary and pacing: compacted, declined (estimated, or after a real pass), or skipped.
    /// `allowStaging: false` judges from the ledger, the size floor and the estimate only and
    /// reports a chain that needs staging as skipped and `deferred`.
    ///
    /// A decline is `.debug` here: the sweep prints one summary line per pass
    /// (``HydrangeaCompactionSweepTally/line``), and 658 per-session lines in three hours were
    /// what canary 1034's log held. A compaction stays a notice: it is rare and changes the store.
    public func judgeSessionHistoryCompaction(
        _ sessionID: String, project: ProjectInput, repoPath: String, allowStaging: Bool
    ) async -> HydrangeaCompactionJudgement {
        // The storage sweep's entry point: a poll, so its key gate tolerates a recent recovery
        // miss (see ``custodyKeyEnsured(for:periodic:)``).
        await judgeSessionHistoryCompaction(
            sessionID, project: project, repoPath: repoPath, allowStaging: allowStaging,
            periodicKeyGate: true)
    }

    private func judgeSessionHistoryCompaction(
        _ sessionID: String, project: ProjectInput, repoPath: String, allowStaging: Bool,
        periodicKeyGate: Bool
    ) async -> HydrangeaCompactionJudgement {
        // Each refusal names itself (1036: 1,045 sessions were skipped for a reason the log never
        // gave). All of them say nothing about the chain, so none is a judgement.
        guard await captureAdmission(projectUUID: project.uuid) == .admitted else {
            return HydrangeaCompactionJudgement(verdict: .skipped, reason: .notAdmitted)
        }
        guard await enrollmentState(for: project) == .enrolled else {
            return HydrangeaCompactionJudgement(verdict: .skipped, reason: .notEnrolled)
        }
        guard custodyKeyEnsured(for: project, periodic: periodicKeyGate) else {
            return HydrangeaCompactionJudgement(verdict: .skipped, reason: .noCustodyKey)
        }
        guard let owner = ownerDeviceID() else {
            skipProduction("compactSessionHistory")
            return HydrangeaCompactionJudgement(verdict: .skipped, reason: .noOwner)
        }
        let ref = await projectRef(for: project)
        // The fork base the chain recorded, so origin-safe resolves exactly as capture did.
        let storedKey = HydrangeaStoredHeadKey(
            streamKey: HydrangeaStreamKey(
                projectUUID: project.uuid, stream: .history, sessionID: sessionID),
            writerDeviceID: owner)
        guard let headID = await store.writerHeads(projectUUID: project.uuid)[storedKey]?.manifestID
        else { return HydrangeaCompactionJudgement(verdict: .skipped, reason: .noOwnedHead) }
        let baseSHA = (try? await store.manifest(id: headID, projectUUID: project.uuid))?.baseSHA
        let originSafe = await originSafeSHA(
            project: project, ref: ref, baseSHA: baseSHA, repoPath: repoPath)
        let outcome: HydrangeaSnapshotter.HistoryCompactionOutcome
        do {
            outcome = try await snapshotter.compactSessionHistory(
                project: ref, sessionID: sessionID, repoPath: repoPath,
                originSafeSHA: originSafe, ownerDeviceID: owner,
                ownerGeneration: await ownedSessionGeneration(
                    sessionID, projectUUID: project.uuid, owner: owner),
                allowStaging: allowStaging)
        } catch {
            // Silent before: a chain that could never compact looked exactly like one not yet
            // offered, which is how ~90 GB of compactable history sat unnoticed. It may have
            // failed after staging, so it counts against the pass's real-pass allowance.
            compactionLog.notice(
                "HYDRANGEA compaction failed session=\(sessionID, privacy: .public) error=\(String(describing: error), privacy: .public)"
            )
            return HydrangeaCompactionJudgement(
                verdict: .skipped, ranRealPass: true, reason: .failed)
        }
        switch outcome {
        case .declined(let reason):
            if reason.isNoteworthy {
                compactionLog.debug(
                    "HYDRANGEA compaction declined session=\(sessionID, privacy: .public) reason=\(reason.description, privacy: .public)"
                )
            }
            switch reason {
            case .deferred:
                return HydrangeaCompactionJudgement(
                    verdict: .skipped, deferred: true, reason: .deferred)
            case .inFlight:
                return HydrangeaCompactionJudgement(verdict: .skipped, reason: .inFlight)
            case .notProjectedHead:
                return HydrangeaCompactionJudgement(verdict: .skipped, reason: .notProjectedHead)
            case .unwalkable:
                return HydrangeaCompactionJudgement(verdict: .skipped, reason: .unwalkable)
            case .noOwnedHead:
                // Not a property of the chain: a later pass judges it again.
                return HydrangeaCompactionJudgement(verdict: .skipped, reason: .noOwnedHead)
            case .estimated:
                return HydrangeaCompactionJudgement(
                    verdict: .declined, estimated: true, reason: .estimated)
            case .insufficientSavings:
                return HydrangeaCompactionJudgement(
                    verdict: .declined, ranRealPass: true, reason: .insufficientSavings)
            case .alreadyDeclined:
                // Answered from the ledger without a walk: declined, not skipped.
                return HydrangeaCompactionJudgement(verdict: .declined, reason: .ledgerHit)
            case .belowMinimum:
                return HydrangeaCompactionJudgement(verdict: .declined, reason: .belowMinimum)
            case .noNegatives:
                return HydrangeaCompactionJudgement(verdict: .declined, reason: .noNegatives)
            case .noTip:
                return HydrangeaCompactionJudgement(verdict: .declined, reason: .noTip)
            case .foreignLink:
                return HydrangeaCompactionJudgement(verdict: .declined, reason: .foreignLink)
            case .retired:
                return HydrangeaCompactionJudgement(verdict: .declined, reason: .retired)
            }
        case .compacted(let compaction):
            compactionLog.notice(
                "HYDRANGEA compacted session=\(sessionID, privacy: .public) superseded=\(compaction.supersededBytes) pack=\(compaction.packBytes) added=\(compaction.addedBytes) rechunked=\(compaction.rechunked)"
            )
            await announceHead(
                stream: .history, sessionID: sessionID, project: project.uuid, owner: owner)
            return HydrangeaCompactionJudgement(
                verdict: .compacted(supersededBytes: compaction.supersededBytes),
                ranRealPass: true, reason: .compacted)
        }
    }

    /// Rate limit for the routine compaction-decline line (see ``compactSessionHistory(_:project:repoPath:)``).
    var routineDeclineLog = HydrangeaRoutineLogThrottle(interval: 3600)

    /// Admits one log line per key per `interval`, and reports how many it turned away since the
    /// last admitted one. Bounded: keys idle past the interval are dropped when the table grows.
    struct HydrangeaRoutineLogThrottle: Sendable {
        let interval: TimeInterval
        private var entries: [String: (admittedAt: Date, suppressed: Int)] = [:]
        private static let sweepThreshold = 512

        init(interval: TimeInterval) { self.interval = interval }

        /// The suppressed count to print when this line is admitted (0 the first time), or nil when
        /// it should be demoted.
        mutating func admit(key: String, now: Date) -> Int? {
            if let entry = entries[key], now.timeIntervalSince(entry.admittedAt) < interval,
                now >= entry.admittedAt
            {
                entries[key] = (entry.admittedAt, entry.suppressed + 1)
                return nil
            }
            let suppressed = entries[key]?.suppressed ?? 0
            if entries.count >= Self.sweepThreshold {
                entries = entries.filter { now.timeIntervalSince($0.value.admittedAt) < interval }
            }
            entries[key] = (now, 0)
            return suppressed
        }
    }

    /// Delete a session's Hydrangea data
    /// (``HydrangeaSnapshotter/retireSessionStreams(project:sessionID:ownerDeviceID:ownerGeneration:)``),
    /// announcing each tombstone head so peers adopt it and their orphan GC drops the chains too.
    ///
    /// For a chat deleted on this Mac, never one that moved to another: the caller owns that
    /// distinction, and the snapshotter additionally refuses any stream this device does not head.
    /// Returns the number of streams retired — 0 when there is provably nothing here to retire
    /// (the project's store is empty or evicted, or no head in it is this device's), so the
    /// caller's durable retire obligation can be cleared — or nil for a skip worth retrying. Never
    /// throws: an unretired chain stays listed by ``ownedSessionIDs(projectUUID:)`` and its
    /// obligation stays pending, so the next sweep tries again.
    ///
    /// Gated like ``compactSessionHistory(_:project:repoPath:)`` except for enrollment, which
    /// probes the repository: a deleted project may no longer have one, and a retire reads
    /// nothing from it.
    @discardableResult
    public func deleteSessionStreams(_ sessionID: String, project: ProjectInput) async -> Int? {
        guard let owner = ownerDeviceID() else {
            skipProduction("deleteSessionStreams")
            return nil
        }
        switch await captureAdmission(projectUUID: project.uuid) {
        case .admitted:
            break
        case .blockedLocallyEvicted:
            return 0
        case .blockedHistoryUnreadable:
            let heads = try? await store.strictHeads(projectUUID: project.uuid)
            return heads?.isEmpty == true ? 0 : nil
        case .blockedUnverifiableHead:
            // Owner resolved above, so a readable key means no head here is ours.
            let key = custody.key(for: project.uuid, onFailure: reportHydrangeaKeyReadDiagnostic)
            return key == nil ? nil : 0
        }
        // Nothing stored for the project: nothing to retire, and no key worth minting for it.
        guard !(await store.heads(projectUUID: project.uuid)).isEmpty else { return 0 }
        guard custodyKeyEnsured(for: project) else { return nil }
        let ref = await projectRef(for: project)
        let retired: [HydrangeaStreamKind]
        do {
            retired = try await snapshotter.retireSessionStreams(
                project: ref, sessionID: sessionID, ownerDeviceID: owner,
                ownerGeneration: await ownedSessionGeneration(
                    sessionID, projectUUID: project.uuid, owner: owner))
        } catch {
            compactionLog.notice(
                "HYDRANGEA session delete failed session=\(sessionID, privacy: .public) error=\(String(describing: error), privacy: .public)"
            )
            return nil
        }
        guard !retired.isEmpty else { return 0 }
        compactionLog.notice(
            "HYDRANGEA deleted session=\(sessionID, privacy: .public) streams=\(retired.map(\.rawValue).joined(separator: ","), privacy: .public)"
        )
        for stream in retired {
            await announceHead(
                stream: stream, sessionID: sessionID, project: project.uuid, owner: owner)
        }
        return retired.count
    }

    // MARK: - Lock ledger (§17.2–17.5)

    /// OPT-1.5 (A5): whether this host may re-claim `project`'s lock chain after another host's head
    /// reached it, and what to do with a lock event it did not append because it may not. Installed by
    /// the node's lock authority; unset (every other embedding) keeps the unconditional re-claim.
    private var lockAuthorityEntitled: (@Sendable (UUID) async -> Bool)?
    private var lockEventDropped: (@Sendable (HydrangeaLockLedgerRecord) async -> Void)?

    package func setLockAuthorityEntitlement(
        entitled: @escaping @Sendable (UUID) async -> Bool,
        onDrop: @escaping @Sendable (HydrangeaLockLedgerRecord) async -> Void
    ) {
        lockAuthorityEntitled = entitled
        lockEventDropped = onDrop
    }

    /// A lock event this host may not append (it is superseded): logged, and reported to the
    /// authority so that a wire-arbitrated grant without a record is undone.
    private func dropSupersededLockEvent(
        _ record: HydrangeaLockLedgerRecord, project: UUID
    ) async {
        compactionLog.notice(
            "HYDRANGEA lock event dropped: superseded project=\(project.uuidString, privacy: .public) kind=\(record.kind.rawValue, privacy: .public)")
        await lockEventDropped?(record)
    }

    /// Append one lock-table mutation to the owning project's ledger — the
    /// `HydrangeaLockManager.setLedgerAppend` collaborator, resolved per domain by `AppStore`.
    /// Claims the chain first (§17.3, see `claimLockAuthority`). Pushes `onLockLedgerAdvanced`
    /// for mesh fan-out.
    public func appendLockEvent(
        _ record: HydrangeaLockLedgerRecord, project: ProjectInput, sessionDeviceID: String? = nil
    ) async {
        guard await enrollmentState(for: project) == .enrolled,
            custodyKeyEnsured(for: project)
        else { return }
        let ref = await projectRef(for: project)
        guard let device = ownerDeviceID() else {
            skipProduction("appendLockEvent")
            return
        }
        guard var generation = await claimLockAuthority(
            for: project.uuid, ref: ref, device: device)
        else {
            await dropSupersededLockEvent(record, project: project.uuid)
            return
        }
        let event = HydrangeaLockEvent(
            kind: record.kind, domainRef: record.domain.ref,
            sessionID: record.session?.rawValue, deviceID: sessionDeviceID ?? device,
            paths: record.paths,
            requiredHeads: record.requiredHeads.isEmpty ? nil : record.requiredHeads)
        var head: HydrangeaHead
        do {
            head = try await lockLedger.append(
                event, project: ref, ownerDeviceID: device, generation: generation)
        } catch HydrangeaStoreError.staleHead {
            // The chain advanced past our memoized generation — someone else claimed it. Re-read
            // and retry once rather than dropping the event: silently losing a lock mutation
            // desynchronizes every member's fold from this host's actual lock table.
            //
            // OPT-1.5 (A5): only if this host is still the authority. When another roster member's
            // head has reached it, re-claiming would take the chain BACK (`authorityChanged(head+1)`),
            // and two hosts that both keep granting would flip the chain between them. The event is
            // dropped instead, and the generation memo is KEPT stale on purpose: the next append is
            // stale again and asks again, so the moment this host is entitled once more (the stamped
            // host left the roster) the clear-and-claim below runs as before. The drop is reported to
            // the authority, which revokes a wire-arbitrated grant whose record was never written.
            if let entitled = lockAuthorityEntitled, !(await entitled(project.uuid)) {
                await dropSupersededLockEvent(record, project: project.uuid)
                return
            }
            lockAuthorityGeneration[project.uuid] = nil
            guard let reclaimed = await claimLockAuthority(
                for: project.uuid, ref: ref, device: device)
            else {
                await dropSupersededLockEvent(record, project: project.uuid)
                return
            }
            generation = reclaimed
            guard let retried = try? await lockLedger.append(
                event, project: ref, ownerDeviceID: device, generation: generation)
            else {
                // The retried append failed too: no record will exist for this event (review F14).
                await lockEventDropped?(record)
                return
            }
            head = retried
        } catch {
            return
        }
        // §17.2 compaction: every N appends, fold the chain into a `snapshot` event so replay
        // (and a joining member's backfill walk) stays bounded.
        if head.snapshotSeq.isMultiple(of: 64),
            let compacted = try? await lockLedger.compact(
                project: ref, ownerDeviceID: device, generation: generation)
        {
            head = compacted
        }
        await storagePolicyState.noteVerifiedOwner(
            projectUUID: project.uuid, ownerDeviceID: device)
        onLockLedgerAdvanced?(head)
    }

    /// Resolve — and if necessary take — this host's authority over `projectUUID`'s lock chain
    /// (§17.3), returning the generation its appends ride. Memoized per launch: the answer can
    /// only change through a mesh event, and re-reading the head on every append would put a
    /// manifest decrypt in front of every lock mutation.
    ///
    /// Three cases, in the order they are decided:
    ///
    /// 1. **No chain.** Bootstrap: "the first host to open a session in the domain appends
    ///    `authorityChanged(gen+1)` and becomes the authority". Generation 1.
    /// 2. **This host's chain.** Keep writing at the generation the chain is already at; touching
    ///    it would be a self-inflicted fence bump for no reader's benefit.
    /// 3. **Another device's chain.** This host is arbitrating a domain a prior authority opened —
    ///    reached only because `HydrangeaLockAuthority.remoteAuthority` answered `nil`, i.e. that
    ///    device is not on the mesh roster and can never answer the §17.5 verbs. Succeed it: claim
    ///    at `incumbent + 1`, which the §10 head-advance rule and `HydrangeaLockLedger.fold`'s
    ///    generation fencing turn into a clean cutover (the incumbent's events become chain
    ///    ancestors, its `authorityChanged` clears stale waiters, held locks and fences survive).
    ///
    /// Deliberately lazy rather than a startup sweep: the claim belongs at the first *grant*, so a
    /// host that merely replicates a project's ledger without ever locking in it never takes an
    /// authority it isn't using.
    ///
    /// OPT-1.5 (A5, review F1): nil when another roster member's head is on the chain (or the head
    /// cannot be attributed while another member may exist) and the installed entitlement predicate
    /// says this host is not the authority: it neither writes into that chain nor claims it. The
    /// caller drops the event. The memo is left unset so the next append asks again.
    private func claimLockAuthority(
        for projectUUID: UUID, ref: HydrangeaManifest.ProjectRef, device: String
    ) async -> UInt64? {
        if let known = lockAuthorityGeneration[projectUUID] { return known }
        let chainKey = HydrangeaStreamKey(
            projectUUID: projectUUID, stream: .lock, sessionID: nil)
        guard let head = await store.heads(projectUUID: projectUUID)[chainKey] else {
            lockAuthorityGeneration[projectUUID] = 1
            if (try? await lockLedger.append(
                HydrangeaLockEvent(kind: .authorityChanged, deviceID: device),
                project: ref, ownerDeviceID: device, generation: 1)) != nil
            {
                await storagePolicyState.noteVerifiedOwner(
                    projectUUID: projectUUID, ownerDeviceID: device)
            }
            return 1
        }
        // An unreadable head (manifest not yet back-filled, key absent) carries no attribution, so
        // it is handled like our own: writing at the generation already on the chain is what
        // `append` accepts, whereas claiming on a chain we cannot even read would bump the fence
        // on evidence we don't have.
        let readable = try? await store.manifest(id: head.manifestID, projectUUID: projectUUID)
        guard let manifest = readable, manifest.ownerDeviceID != device else {
            // Our own chain, or one whose head cannot be read yet. An unreadable head may be
            // another member's (F11): without the predicate's say-so this host does not write into it.
            if readable == nil, let entitled = lockAuthorityEntitled, !(await entitled(projectUUID)) {
                return nil
            }
            lockAuthorityGeneration[projectUUID] = head.ownerGeneration
            return head.ownerGeneration
        }
        // Another device's chain: only an entitled host succeeds it (A5, F1).
        if let entitled = lockAuthorityEntitled, !(await entitled(projectUUID)) { return nil }
        let generation = head.ownerGeneration + 1
        lockAuthorityGeneration[projectUUID] = generation
        if (try? await lockLedger.append(
            HydrangeaLockEvent(kind: .authorityChanged, deviceID: device),
            project: ref, ownerDeviceID: device, generation: generation)) != nil
        {
            await storagePolicyState.noteVerifiedOwner(
                projectUUID: projectUUID, ownerDeviceID: device)
        }
        return generation
    }

    /// The locally-held ledger's fold (§17.2) — the lock viewer's mesh-side source and the
    /// remote-member observed view. nil when the chain is unreadable (no key) or absent.
    public func lockFold(projectUUID: UUID) async -> HydrangeaLockFold? {
        try? await lockLedger.fold(projectUUID: projectUUID)
    }

    /// The one refusal ledger every fence `makeLockFence` builds logs through. A fence is built
    /// per check (`lockFenceSatisfied`), so a ledger per fence logged a release that stays refused
    /// on every lock snapshot.
    private let lockFenceRefusals = HydrangeaFenceRefusalLedger()

    /// Build the §17.4 observation fence for `HydrangeaLockManager.setFenceCheck`. `repoPath`
    /// resolves a project's local clone root (nil ⇒ store-level check only).
    public func makeLockFence(
        repoPath: @escaping @Sendable (UUID) -> String?
    ) -> HydrangeaLockFence {
        HydrangeaLockFence(
            git: git, store: store, keyProvider: { [custody] in custody.key(for: $0) },
            repoPath: repoPath, refusals: lockFenceRefusals)
    }

    /// §6.6 `originSafeSHA` for a session chain: the fork base when origin provably has it,
    /// else origin's last-known default tip, else nothing (ship everything reachable).
    private func originSafeSHA(
        project: ProjectInput, ref: HydrangeaManifest.ProjectRef, baseSHA: String?, repoPath: String
    ) async -> String? {
        if ref.localOnly { return nil }
        guard let originDefault = await lastKnownOriginDefault(project) else { return nil }
        if let baseSHA {
            let isAncestor = try? await git.run(
                ["merge-base", "--is-ancestor", baseSHA, originDefault], in: repoPath)
            if isAncestor?.status == 0 { return baseSHA }
        }
        return originDefault
    }

    /// The remote-tracking ref as of the last real fetch/clone/push — never fetched here
    /// (§6.6: no new network ops on the producer path).
    private func lastKnownOriginDefault(_ project: ProjectInput) async -> String? {
        let result = try? await git.run(
            ["rev-parse", "--verify", "--quiet", "refs/remotes/origin/\(project.defaultBranch)"],
            in: project.rootPath)
        guard let result, result.ok else { return nil }
        let sha = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return sha.isEmpty ? nil : sha
    }

    /// The project key every producer path has to hold before it writes anything, and the single
    /// gate where a runtime's key authority is decided.
    ///
    /// Two different questions, depending on what this runtime is. A device that mints keys
    /// *enrols*: generation 1 is created on first use, escrowed, and recorded in the inventory. A
    /// recover-only device — a headless runner holding a bundle another device sealed (slice-4
    /// §4.2) — may do no such thing, so it demands the exact generation it was given and skips when
    /// that generation is not there. Minting a substitute there used to look like success and
    /// produced content encrypted under a key no other device in the fleet, the project's owner
    /// included, could ever open; for a project whose keys were revoked it also silently re-armed
    /// the runner as a writer on a project it had been cut off from.
    ///
    /// `periodic` is for the callers that POLL this gate on a timer (the producer tick, the storage
    /// sweep's compaction judge). Each escrow ask is a synchronous Keychain round trip on the main
    /// actor (`tickProject -> custodyKeyEnsured -> ensureKey -> HydrangeaKeyEscrow.recover ->
    /// SecItemCopyMatching` in three build-1041 hang reports), so for a key that is not held the
    /// polling form asks at most once per 60 s per slot: after the escrow answered "found nothing"
    /// (which only stands on a device that may not mint; one that may mints at once), and after a
    /// recovery that THREW (the shape that repeats on a Mac). Either remembered answer is reported
    /// as "unavailable for now", which this gate turns into `false` exactly as for a fresh one, and
    /// neither ever mints. On a held key whose escrow write failed, the polling form also retries
    /// that Keychain write at most once per 60 s. A one-off action (a capture, including
    /// ``captureNow(projectUUID:sessionID:project:session:now:)`` without a session, a delivery, a
    /// lock append, a delete) keeps `periodic: false` and always attempts recovery, so a key that
    /// just arrived is never refused for a stale answer.
    private func custodyKeyEnsured(for project: ProjectInput, periodic: Bool = false) -> Bool {
        let key: HydrangeaCrypto.ProjectKey
        do {
            key = custody.canMintProjectKeys
                ? try custody.ensureKey(
                    for: project.uuid, toleratingRecentRecoveryMiss: periodic)
                : try custody.requireExistingKey(
                    for: project.uuid, generation: 1, toleratingRecentRecoveryMiss: periodic)
        } catch {
            // Edge-triggered: one line when the periodic gate first finds the key unavailable,
            // after which the escrow is asked at most every 60 s. Re-armed by the key arriving.
            // A recovery that throws surfaces its own error on the first pass and
            // `keyUnavailable` (the remembered failure) on the next, so it logs one pass later.
            if periodic, case HydrangeaKeyCustodyError.keyUnavailable = error,
                periodicCustodyUnavailable.insert(project.uuid).inserted
            {
                print("custody: project=\(project.uuid.uuidString.prefix(8)) key unavailable;"
                    + " recovery retried at most every 60 s")
            }
            // A revoked, never-delivered, or no-longer-readable key is a routine state for a runner
            // that has been cut off from a project it once materialized — a diagnostic, not a
            // crash. The caller stops, which is the whole point: no head, no shard, no inventory
            // entry for content this device cannot key.
            noteProjectContentDiagnostic(
                projectUUID: project.uuid, "hydrangea-project-key-unavailable")
            return false
        }
        periodicCustodyUnavailable.remove(project.uuid)
        recordKeyEnrollment(project.uuid, key: key)
        return true
    }

    /// Projects the periodic key gate has found unavailable and logged since a key last arrived:
    /// the edge state of the `custody: project=… key unavailable` line. Internal for tests.
    private(set) var periodicCustodyUnavailable: Set<UUID> = []

    // MARK: - Producer key inventory (slice-4 §3.1)

    /// Install the producer inventory and start recording escrow recoveries into it.
    ///
    /// Post-construction injection for the same reason as `projectMutationFence`: the inventory is
    /// rooted in the durability store, which only the node's factory has resolved, and threading it
    /// through `init` would change a signature a lot of non-key code depends on.
    package func installProjectKeyInventory(_ inventory: HydrangeaProjectKeyProducerInventory) {
        projectKeyInventory = inventory
        // Recovery is an event about *where the key lives*, so it is recorded only when the escrow
        // callback — not the cache, not the on-disk file — produced it. A record failure never
        // blocks the read: custody already holds the key, and the inventory is a report of that.
        custody.bindRecoveryObserver { [weak self] projectUUID, generation, key in
            // Synchronous by design: once custody returns the recovered key, its producer inventory
            // already reflects the event. `bundle` never calls its key provider under the inventory
            // lock, so this inline record cannot self-deadlock; its revision revalidation causes an
            // in-flight export to retry and include the recovered generation.
            do {
                guard try inventory.recordRecovered(
                    projectUUID: projectUUID, generation: generation, key: key)
                else { return }
                // The record is synchronous; only the main-actor notification needs a hop.
                Task { @MainActor [weak self] in self?.noteProjectKeyInventoryChanged() }
            } catch {
                print("hydrangea: project-key-recovery-record-failed "
                    + "project=\(projectUUID) generation=\(generation) reason=\(error)")
            }
        }
    }

    /// Runtime passthrough used when reset retains the installed durability service.
    public func rearmStartupLatch() {
        custody.rearmStartupLatch()
    }

    /// Standalone-node startup authority. AppStore has a wider reconstruction transaction (runner
    /// aggregate, credential tombstone ledger and v49 cleanup obligation) and therefore does not
    /// call this. A standalone live Mac can prove the complete producer-side state available to
    /// Core: durable pending suppression, inventory revocations, physical key removal and marker
    /// clearance, in that order.
    ///
    /// Without an inventory only a self-contained receiver may release (2026-10-16, D1: a Linux
    /// standalone node, whose live seam has neither escrow nor a vault): it mints nothing and has
    /// no source outside custody's own files, so the custody steps alone are its complete
    /// reconstruction. A producer without an inventory, or a runner that reads a vault, still fails
    /// runtime construction rather than existing forever latched with no release path: the vault's
    /// revocations live where Core cannot prove them.
    package func releaseStandaloneProjectKeyCustodyAfterReconstruction() throws {
        let inventory = projectKeyInventory
        if inventory == nil,
           custody.canMintProjectKeys || custody.hasExternalKeySource
        {
            throw HydrangeaProjectKeyStoreError.inventoryReconciliationRequired
        }
        try custody.retrySuppressionPersistence()
        var slots = Set(custody.suppressedSlots())
        slots.formUnion(try custody.unresolvedSuppressionSlots())
        if let inventory { slots.formUnion(try inventory.revokedKeyGenerations()) }
        if !slots.isEmpty {
            try custody.suppress(Array(slots))
            for slot in slots {
                _ = try custody.purgeKey(
                    projectUUID: slot.projectUUID, generation: slot.generation)
            }
        }
        if custody.quarantineState == .purgePending {
            _ = try custody.purgeAllKeys()
        }
        try custody.releaseStartupLatch()
    }

    /// Announce a durable inventory advance. Every caller has already confirmed the inventory
    /// actually changed, so this never filters — it is the one place that fans the fact out.
    private func noteProjectKeyInventoryChanged() {
        onProjectKeyInventoryChanged?()
    }

    /// Record enrollment only once the key is genuinely in custody — never on the way in, where a
    /// failed persist would leave the inventory claiming a key this device cannot actually produce.
    ///
    /// A key another Mac delivered for one materialization (HYDRANGEA_MATERIALIZATION §5.1) is
    /// never enrolled: the inventory is what this device seals to its own runners, and the origin
    /// consented to this Mac opening the project, not to it handing the key on. An unreadable
    /// delivery record skips too (without latching the enrollment), so the check fails closed.
    private func recordKeyEnrollment(_ projectUUID: UUID, key: HydrangeaCrypto.ProjectKey) {
        guard let inventory = projectKeyInventory,
              !recordedKeyEnrollments.contains(projectUUID)
        else { return }
        guard (try? custody.isDeliveredKey(projectUUID: projectUUID, generation: 1)) == false
        else { return }
        recordedKeyEnrollments.insert(projectUUID)
        do {
            // Only a genuine first record advances the inventory; re-recording the same generation
            // returns false and must not schedule a reseal.
            if try inventory.recordAvailable(projectUUID: projectUUID, generation: 1, key: key) {
                noteProjectKeyInventoryChanged()
            }
        } catch {
            recordedKeyEnrollments.remove(projectUUID)
        }
    }

    /// This device's canonical bundle: the inventory's metadata joined against a real custody read
    /// per generation. Nil when nothing is enrolled, or when no inventory is installed at all —
    /// answering here must never mint a key or make a receiver into a producer.
    public func projectKeyBundle(
        producerDeviceID: String
    ) async throws -> HydrangeaProjectKeyBundle? {
        guard let inventory = projectKeyInventory else { return nil }
        do {
            if try reconcilePendingProjectKeyRevocations(inventory) {
                noteProjectKeyInventoryChanged()
            }
            return try inventory.bundle(
                producerDeviceID: producerDeviceID
            ) { [custody] uuid, gen in
                custody.key(
                    for: uuid, generation: gen,
                    onFailure: reportHydrangeaKeyReadDiagnostic)
            }
        } catch {
            let prefix = String(producerDeviceID.prefix(8))
            print("hydrangea: project-key-bundle-export-failed "
                + "producer-prefix=\(prefix) reason=\(error)")
            throw error
        }
    }

    /// Complete a post-rotation revoke. Section 5.2 requires every protected shard to have moved
    /// to the active successor before this point, so the old local key is suppressed and durably
    /// unlinked before the producer inventory commit can be announced.
    public func purgeProjectKeys(
        projectUUID: UUID, throughGeneration: UInt64
    ) async throws {
        guard let inventory = projectKeyInventory else { return }
        // On every exit, a partial purge included: nothing validated with a key that may now be
        // gone is served again.
        defer { validatedClosureMemo.invalidate(projectUUID: projectUUID) }
        var changed = false
        do {
            changed = try reconcilePendingProjectKeyRevocations(inventory)
            changed = try inventory.recordRevoked(
                projectUUID: projectUUID,
                throughGeneration: throughGeneration,
                beforeCommit: { [custody] slots in
                    try custody.suppress(slots)
                    _ = try custody.purgeKeys(
                        projectUUID: projectUUID, throughGeneration: throughGeneration)
                }) || changed
        } catch let error as SecretFileError {
            if case .committedButNotDurable = error {
                pendingProjectKeyRevokeAnnouncements[projectUUID] = max(
                    pendingProjectKeyRevokeAnnouncements[projectUUID] ?? 0,
                    throughGeneration)
            }
            throw error
        }
        let pendingAnnouncement = pendingProjectKeyRevokeAnnouncements[projectUUID]
        let reconciled = pendingAnnouncement.map { $0 <= throughGeneration } ?? false
        if reconciled { pendingProjectKeyRevokeAnnouncements[projectUUID] = nil }
        if changed || reconciled {
            noteProjectKeyInventoryChanged()
        }
    }

    /// Resolve every durable pre-revocation obligation before export or announcement. Replaying
    /// through `recordRevoked` deliberately repeats suppression and verified unlink; when the
    /// inventory rename was visible but its parent sync failed, that method canonically rewrites
    /// and syncs the inventory before it clears the obligation.
    private func reconcilePendingProjectKeyRevocations(
        _ inventory: HydrangeaProjectKeyProducerInventory
    ) throws -> Bool {
        var changed = false
        for obligation in try inventory.pendingRevocations() {
            defer { validatedClosureMemo.invalidate(projectUUID: obligation.projectUUID) }
            changed = try inventory.recordRevoked(
                projectUUID: obligation.projectUUID,
                throughGeneration: obligation.throughGeneration,
                beforeCommit: { [custody] slots in
                    try custody.suppress(slots)
                    _ = try custody.purgeKeys(
                        projectUUID: obligation.projectUUID,
                        throughGeneration: obligation.throughGeneration)
                }) || changed
            if pendingProjectKeyRevokeAnnouncements[obligation.projectUUID]
                .map({ $0 <= obligation.throughGeneration }) == true
            {
                pendingProjectKeyRevokeAnnouncements[obligation.projectUUID] = nil
            }
        }
        return changed
    }

    /// Record a rotated generation this device has provisioned, so the next bundle carries it
    /// alongside the standing active one (§5.2's "provision, then activate, then revoke").
    ///
    /// A thin pass-through to the durable inventory: the seam exists so rotation has one entry
    /// point that is also where the inventory-changed fact is announced from. It neither mints nor
    /// activates — `activateProjectKeyGeneration` is the separate, deliberate second step.
    @discardableResult
    public func provisionRotatedProjectKey(
        projectUUID: UUID, generation: UInt64, key: HydrangeaCrypto.ProjectKey
    ) async -> Bool {
        guard let inventory = projectKeyInventory else { return false }
        do {
            guard try inventory.recordRotationProvisioned(
                projectUUID: projectUUID, generation: generation, key: key)
            else { return false }
            noteProjectKeyInventoryChanged()
            return true
        } catch {
            print("hydrangea: project-key-rotation-record-failed "
                + "project=\(projectUUID) generation=\(generation) reason=\(error)")
            return false
        }
    }

    /// Move a project's active generation forward onto an already-provisioned one. Monotonic and
    /// fail-closed in the inventory: an unprovisioned, revoked, or backwards generation throws
    /// there and is reported here as "nothing changed" rather than silently substituted.
    @discardableResult
    public func activateProjectKeyGeneration(
        projectUUID: UUID, generation: UInt64
    ) async -> Bool {
        guard let inventory = projectKeyInventory else { return false }
        do {
            guard try inventory.markActive(projectUUID: projectUUID, generation: generation)
            else { return false }
            validatedClosureMemo.invalidate(projectUUID: projectUUID)
            noteProjectKeyInventoryChanged()
            return true
        } catch {
            print("hydrangea: project-key-activation-record-failed "
                + "project=\(projectUUID) generation=\(generation) reason=\(error)")
            return false
        }
    }

    private func announceHead(
        stream: HydrangeaStreamKind, sessionID: String?, project: UUID, owner: String
    ) async {
        let key = HydrangeaStreamKey(projectUUID: project, stream: stream, sessionID: sessionID)
        let storedKey = HydrangeaStoredHeadKey(streamKey: key, writerDeviceID: owner)
        guard let head = await store.writerHeads(projectUUID: project)[storedKey] else { return }
        await announceHead(head, verifiedOwner: owner)
    }

    private func announceHead(_ head: HydrangeaHead, verifiedOwner owner: String) async {
        await storagePolicyState.noteVerifiedOwner(
            projectUUID: head.key.projectUUID, ownerDeviceID: owner)
        onHeadAdvanced?(head)
    }

    // MARK: - Capture admission (§7.3.1)

    /// The single capture-admission predicate, consulted by every path that can start or extend a
    /// chain. Cheap enough to call per capture: the common answer costs one small JSON read, and
    /// the head/manifest reads happen only on the unreadable-history fallback.
    ///
    /// The unreadable-history rule is the strict half. "History unreadable, but the project has
    /// *some* head" is not proof of anything — a completed eviction leaves the directory holding
    /// whatever the mesh has since gossiped at it, and a foreign or stale head is exactly what that
    /// looks like. The only durable evidence that this device is still the producer is a head whose
    /// target manifest opens with the local key and names this device as its owner. Without a key
    /// there is no evidence at all, so there is no admission.
    public func captureAdmission(projectUUID: UUID) async -> HydrangeaCaptureAdmission {
        if let evicted = await store.locallyEvictedProjects() {
            return evicted.contains(projectUUID) ? .blockedLocallyEvicted : .admitted
        }
        guard let heads = try? await store.strictHeads(projectUUID: projectUUID), !heads.isEmpty
        else { return .blockedHistoryUnreadable }
        guard custody.key(
            for: projectUUID, onFailure: reportHydrangeaKeyReadDiagnostic) != nil
        else { return .blockedUnverifiableHead }
        // Unresolved identity: nothing can prove this device is the producer, so no admission.
        guard let selfDeviceID = ownerDeviceID() else { return .blockedUnverifiableHead }
        for head in heads.values {
            guard let manifest = try? await store.manifest(
                id: head.manifestID, projectUUID: projectUUID),
                manifest.project.uuid == projectUUID,
                manifest.ownerDeviceID == selfDeviceID
            else { continue }
            return .admitted
        }
        return .blockedUnverifiableHead
    }

    // MARK: - Whole-project eviction

    public func confirmedHolders(
        projectUUID: UUID,
        heads: [HydrangeaStreamKey: HydrangeaHead],
        among candidates: Set<String>,
        deadline: TimeInterval = HydrangeaSyncCoordinator.defaultConfirmationDeadline
    ) async -> Set<String> {
        guard let coordinator else { return [] }
        return await coordinator.confirmedHolders(
            projectUUID: projectUUID, heads: heads, among: candidates, deadline: deadline)
    }

    /// The last crash-recovery outcome. Kept rather than discarded: a record recovery could not
    /// resolve still has its serving gate on and its prepared record on disk, and that is worth
    /// reporting.
    private var lastEvictionRecovery = HydrangeaEvictionRecoveryReport()

    public func evictionRecoveryReport() -> HydrangeaEvictionRecoveryReport {
        lastEvictionRecovery
    }

    /// Diagnostics projection of ``evictionRecoveryReport()``.
    public func evictionRecoveryCounts() -> (recovered: Int, unresolved: Int) {
        (lastEvictionRecovery.restored.count, lastEvictionRecovery.unresolved.count)
    }

    /// Crash recovery is the first install-time store operation. Only after pending preparations
    /// have been cancelled/completed do we inspect durable heads to rebuild the verified-owner
    /// index used by the fail-closed placement policy.
    ///
    /// A recovery that throws must not cost the warm-up: the verified-owner index is what lets the
    /// placement policy answer anything other than `.unknown`, so skipping it silently downgrades
    /// every hold decision for the rest of the process.
    public func recoverPendingEvictions() async -> [UUID] {
        let report: HydrangeaEvictionRecoveryReport
        do {
            report = try await store.recoverPendingEvictions()
        } catch {
            report = HydrangeaEvictionRecoveryReport(
                unresolved: [.init(projectUUID: nil, message: String(describing: error))])
        }
        lastEvictionRecovery = report
        await warmVerifiedOwnerIndex()
        return report.restored
    }

    public func locallyEvictedProjects() async -> Set<UUID>? {
        await store.locallyEvictedProjects()
    }

    private func warmVerifiedOwnerIndex() async {
        let warmTask = HydrangeaActiveTasks.shared.begin("warm-owner-index")
        defer { HydrangeaActiveTasks.shared.end(warmTask) }
        guard let projects = try? await store.strictKnownProjects() else { return }
        for projectUUID in projects {
            guard let heads = try? await store.strictWriterHeads(projectUUID: projectUUID) else {
                continue
            }
            guard !heads.isEmpty else { continue }
            var owners = Set<String>()
            var complete = true
            for (storedKey, head) in heads {
                do {
                    guard let manifest = try await store.manifest(
                        id: head.manifestID, projectUUID: projectUUID),
                        manifest.project.uuid == projectUUID,
                        manifest.stream == head.key.stream,
                        manifest.sessionID == head.key.sessionID,
                        manifest.ownerGeneration == head.ownerGeneration,
                        manifest.snapshotSeq == head.snapshotSeq,
                        (manifest.keyGeneration ?? 1) == (head.keyGeneration ?? 1),
                        !HydrangeaStoredHeadKey.isWriterDiscriminated(storedKey.streamKey)
                            || (storedKey.writerDeviceID == manifest.ownerDeviceID
                                && head.ownerDeviceID == manifest.ownerDeviceID)
                    else {
                        complete = false
                        break
                    }
                    owners.insert(manifest.ownerDeviceID)
                } catch {
                    complete = false
                    break
                }
            }
            guard complete else { continue }
            for owner in owners {
                await storagePolicyState.noteVerifiedOwner(
                    projectUUID: projectUUID, ownerDeviceID: owner)
            }
        }
    }

    // MARK: - Materialized tenancy (§7.2)

    /// What this device durably knows about materialized tenancy right now.
    ///
    /// `durable` is the set derived by the last *complete* inventory read — live Project rows,
    /// materialized namespace bindings, nonterminal acquisition journals, and registered
    /// applied-pin markers. `durableIsComplete` records whether such a read has actually been
    /// seen, which is what makes a UUID's absence mean "not yet known" rather than "proved gone":
    /// a `.materialized` ledger is never demoted on the strength of an inventory that could not
    /// be read.
    ///
    /// `provisional` is tenancy a materialization has claimed but not yet committed. It is
    /// recorded *before* the pinned heads advance, because the window between an advanced head
    /// and a registered Project row is exactly the window in which a grace or cap pass would
    /// otherwise see unowned bytes with no tenancy behind them and start collecting user data.
    private struct MaterializedTenancy {
        var durable: Set<UUID> = []
        var durableIsComplete = false
        var provisional: Set<UUID> = []

        func contains(_ projectUUID: UUID) -> Bool {
            durable.contains(projectUUID) || provisional.contains(projectUUID)
        }

        /// Only a complete durable read that does not name the project — with no provisional
        /// claim outstanding — proves the tenancy is gone. Every other state fails closed.
        func provesAbsent(_ projectUUID: UUID) -> Bool {
            durableIsComplete && !contains(projectUUID)
        }
    }

    private var materializedTenancy = MaterializedTenancy()

    /// Every project UUID this device currently tenants, durably or provisionally.
    public var materializedTenantedProjectUUIDs: Set<UUID> {
        materializedTenancy.durable.union(materializedTenancy.provisional)
    }

    /// Fold one inventory's tenancy derivation into the service's own view (§7.2).
    ///
    /// An incomplete inventory contributes nothing and clears the "complete read seen" flag: the
    /// previously known set keeps protecting what it named, and nothing can be proved absent
    /// until a complete read lands again.
    public func updateMaterializedTenancy(projectUUIDs: Set<UUID>, isComplete: Bool) {
        guard isComplete else {
            materializedTenancy.durableIsComplete = false
            return
        }
        let gained = !projectUUIDs.subtracting(materializedTenancy.durable).isEmpty
        materializedTenancy.durable = projectUUIDs
        materializedTenancy.durableIsComplete = true
        if gained { scheduleCheckoutHolderReoffer() }
        // A durable read that names the project has superseded its provisional claim; leaving the
        // claim behind would make the tenancy un-releasable by any later inventory.
        materializedTenancy.provisional.subtract(projectUUIDs)
    }

    /// Claim tenancy for a materialization that is about to advance pinned heads (§5.2). Held
    /// until `commitMaterializedTenancy` sees it in a durable read, or the apply gives it back.
    public func noteProvisionalMaterializedTenancy(projectUUID: UUID) {
        materializedTenancy.provisional.insert(projectUUID)
    }

    /// Registration succeeded: the tenancy is durable from here, so it holds even if the next
    /// inventory read is the one that fails.
    public func commitMaterializedTenancy(projectUUID: UUID) {
        materializedTenancy.provisional.remove(projectUUID)
        let added = materializedTenancy.durable.insert(projectUUID).inserted
        if added { scheduleCheckoutHolderReoffer() }
    }

    /// Live project convergence: a device holding a project's checkout keeps every writer's lanes
    /// for that project — root checkout, history and every chat's worktree stream — whatever
    /// rendezvous placement says. Placement decides where *extra* copies go; it was never meant to
    /// decide whether a device that is actively working in a project sees the rest of the mesh's
    /// work in it. Without this a materialized holder outside the R=2 replica set declined its
    /// origin's newer heads as not-assigned, so its copy froze at the dispatch pin.
    ///
    /// `.owner` and `.unknown` pass through: the first already holds everything, and the second is
    /// the fail-closed early-lifetime answer that the next reconcile re-asks.
    func checkoutHolderDecision(
        _ decision: HydrangeaHoldDecision, projectUUID: UUID
    ) -> HydrangeaHoldDecision {
        switch decision {
        case .notAssigned, .replica:
            return materializedTenancy.contains(projectUUID) ? .pinned : decision
        case .owner, .pinned, .unknown:
            return decision
        }
    }

    /// Heads declined before this device took a checkout are retained, not refetched; re-offer them
    /// so the newly tenanted project catches up now rather than at the next roster change.
    private func scheduleCheckoutHolderReoffer() {
        Task { @MainActor [weak self] in await self?.refreshReplication(reoffer: true) }
    }

    /// The apply failed before anything durable existed. Only a provisional claim is given back —
    /// a committed tenancy is released by the durable inventory, never by an error path.
    public func discardProvisionalMaterializedTenancy(projectUUID: UUID) {
        materializedTenancy.provisional.remove(projectUUID)
    }

    /// The Project row or binding was deliberately removed. The ledger's next reconciliation
    /// recomputes an ordinary placement reason, which for a namespace nothing else holds is
    /// `.unassigned` — the start of the grace clock, not an immediate collection.
    public func releaseMaterializedTenancy(projectUUID: UUID) {
        materializedTenancy.provisional.remove(projectUUID)
        materializedTenancy.durable.remove(projectUUID)
    }

    /// Fold a placement decision with tenancy (§7.2).
    ///
    /// Three rules, in order. An `.owner` placement wins outright: an adopted project whose local
    /// writer lane now exists *is* an owner, and its Project row keeps protecting it from eviction
    /// through `tenantedProjectUUIDs` rather than through the ledger reason (design D.3). Live
    /// tenancy otherwise produces `.materialized`. And a ledger that already reads `.materialized`
    /// keeps it until a complete inventory proves every tenancy gone — the non-demotion rule that
    /// makes reconcile, the cap pass, the eviction pass, `fetchCopies`, and `restoreWorktree`
    /// unable to turn user data into a placement result.
    private func tenancyAwareReason(
        placement: HydrangeaHoldingReason,
        projectUUID: UUID,
        current: HydrangeaHoldingReason?
    ) -> HydrangeaHoldingReason {
        if placement == .owner { return .owner }
        if materializedTenancy.contains(projectUUID) { return .materialized }
        if current == .materialized, !materializedTenancy.provesAbsent(projectUUID) {
            return .materialized
        }
        return placement
    }

    /// Pure mapping, so `nonisolated`: the accepted-head ledger writer below runs off the main
    /// actor and needs it before it can even ask the service about tenancy.
    private nonisolated static func placementReason(
        for decision: HydrangeaHoldDecision
    ) -> HydrangeaHoldingReason {
        switch decision {
        case .owner: .owner
        case .pinned: .pinned
        case .replica: .replica
        case .notAssigned: .unassigned
        case .unknown: .unknown
        }
    }

    /// Reconcile with an explicit tenancy input (§7.2). The no-argument form below is the
    /// `HydrangeaDurabilityRuntime` requirement and keeps its signature; this overload is what a
    /// caller holding a fresh inventory should use, because folding first means the pass cannot
    /// act on a tenancy view one pass old.
    public func reconcileHoldingLedgers(
        now: Date, inventory: HydrangeaStorageInventorySnapshot?
    ) async {
        updateMaterializedTenancy(
            projectUUIDs: inventory?.tenantedProjectUUIDs ?? [],
            isComplete: inventory?.isComplete ?? false)
        await reconcileHoldingLedgers(now: now)
    }

    public func reconcileHoldingLedgers(now: Date) async {
        guard let projects = try? await store.strictKnownProjects() else { return }
        for projectUUID in projects {
            let decision = await storagePolicyState.holdDecision(projectUUID: projectUUID)
            let placement = Self.placementReason(for: decision)
            let next: HydrangeaHoldingLedger
            switch await store.holdingLedger(project: projectUUID) {
            case .absent:
                // Legacy directories get one full pass as unknown before their current placement
                // is trusted. That makes absence a keep decision, never an implicit grace start.
                next = HydrangeaHoldingLedger(
                    projectUUID: projectUUID, holdingReason: .unknown, updatedAt: now)
            case .present(let ledger):
                let reason = tenancyAwareReason(
                    placement: placement, projectUUID: projectUUID,
                    current: ledger.holdingReason)
                next = ledger.transitioned(to: reason, now: now)
            case .unreadable:
                continue
            }
            try? await store.writeHoldingLedger(next)
        }
    }

    public func runEvictionPass(
        inventory: HydrangeaStorageInventorySnapshot?,
        connectedPeers: Set<String>,
        now: Date,
        inspectLimit: Int = 32,
        confirmationDeadline: TimeInterval = HydrangeaSyncCoordinator.defaultConfirmationDeadline
    ) async -> HydrangeaEvictionPassReport {
        // Fold tenancy before any early return: the inventory in hand is the freshest view of what
        // this device durably holds, and the ledger rewrite below must not act on a stale one.
        updateMaterializedTenancy(
            projectUUIDs: inventory?.tenantedProjectUUIDs ?? [],
            isComplete: inventory?.isComplete ?? false)
        guard let policy, policy.role != .all else { return HydrangeaEvictionPassReport() }
        // Eviction is destructive and every hold decision below is relative to this device, so an
        // unresolved identity makes this a keep-everything pass rather than a guess.
        guard let selfDeviceID = ownerDeviceID() else { return HydrangeaEvictionPassReport() }
        let projects: [UUID]
        do {
            projects = try await store.strictKnownProjects()
        } catch {
            return HydrangeaEvictionPassReport(errors: [
                .init(projectUUID: nil, message: String(describing: error))
            ])
        }
        guard !projects.isEmpty, inspectLimit > 0 else { return HydrangeaEvictionPassReport() }

        let ordered: [UUID]
        if let cursor = lastEvictionProjectUUID,
           let split = projects.firstIndex(where: { $0.uuidString > cursor.uuidString })
        {
            ordered = Array(projects[split...]) + Array(projects[..<split])
        } else {
            ordered = projects
        }
        let selected = Array(ordered.prefix(min(inspectLimit, projects.count)))
        var inspected: [UUID] = []
        var kept: [HydrangeaEvictionPassReport.Kept] = []
        var errors: [HydrangeaEvictionPassReport.Failure] = []
        var evicted: HydrangeaEvictionPassReport.Evicted?

        for projectUUID in selected {
            inspected.append(projectUUID)
            lastEvictionProjectUUID = projectUUID

            let rawDecision = await storagePolicyState.holdDecision(projectUUID: projectUUID)
            var knownOwners = await storagePolicyState.knownOwners(projectUUID: projectUUID)
            // A project the user deleted locally still has our device in its verified-owner set,
            // so the folded decision stays `.owner` and nothing would ever reclaim the directory.
            // Downgrading here — before the ledger write — is what starts the unassigned grace
            // clock at the first pass that observes the deletion.
            let decision = HydrangeaEvictionPlanner.decisionForRelinquishedProject(
                rawDecision,
                projectUUID: projectUUID,
                inventory: inventory,
                knownOwners: knownOwners,
                selfDeviceID: selfDeviceID)
            let ledgerState = await store.holdingLedger(project: projectUUID)
            do {
                if case .absent = ledgerState {
                    try await store.writeHoldingLedger(HydrangeaHoldingLedger(
                        projectUUID: projectUUID, holdingReason: .unknown, updatedAt: now))
                } else if case .present(let ledger) = ledgerState {
                    let reason = tenancyAwareReason(
                        placement: Self.placementReason(for: decision),
                        projectUUID: projectUUID,
                        current: ledger.holdingReason)
                    try await store.writeHoldingLedger(ledger.transitioned(to: reason, now: now))
                }
            } catch {
                errors.append(.init(
                    projectUUID: projectUUID, message: String(describing: error)))
                kept.append(.init(projectUUID: projectUUID, reason: .ledgerUnreadable))
                continue
            }

            var digest: String?
            var heads: [HydrangeaStoredHeadKey: HydrangeaHead] = [:]
            var replicaSetsByLane: [HydrangeaStoredHeadKey: Set<String>] = [:]
            do {
                heads = try await store.strictWriterHeads(projectUUID: projectUUID)
                // The store owns the canonical head digest; recomputing it here once produced a
                // second encoding that `prepareEviction` could reject as `.changed`.
                digest = try await store.writerHeadsDigest(of: heads)
                // Presence is a key-less question, and it has to stay one: a mirror holds the
                // ciphertext without ever holding the project key. Requiring a decrypt here made
                // every key-less mirrored project permanently un-evictable *and* appended one
                // error to the pass report on every pass, forever. Identity is verified only when
                // a key happens to be available.
                let hasKey = custody.key(
                    for: projectUUID, onFailure: reportHydrangeaKeyReadDiagnostic) != nil
                // Pass 1: prove what can be proven. Only a writer-discriminated lane needs a
                // per-head owner; every other stream is single-authority and its heads legitimately
                // carry none, so demanding one there made a single legacy nil-owner session or lock
                // head block eviction of the *whole* project on a key-less mirror.
                var projectLevelLanes: Set<HydrangeaStoredHeadKey> = []
                var provenLaneOwner: [HydrangeaStoredHeadKey: String] = [:]
                for (storedKey, head) in heads {
                    guard await store.manifestBlob(
                        id: head.manifestID, projectUUID: projectUUID) != nil
                    else { throw HydrangeaStoreError.io("head manifest is missing") }
                    var verifiedOwner: String?
                    if hasKey {
                        guard let manifest = try await store.manifest(
                            id: head.manifestID, projectUUID: projectUUID),
                            manifest.project.uuid == projectUUID,
                            manifest.stream == head.key.stream,
                            manifest.sessionID == head.key.sessionID,
                            manifest.ownerGeneration == head.ownerGeneration,
                            manifest.snapshotSeq == head.snapshotSeq,
                            (manifest.keyGeneration ?? 1) == (head.keyGeneration ?? 1)
                        else { throw HydrangeaStoreError.io("head manifest is missing") }
                        verifiedOwner = manifest.ownerDeviceID
                    }
                    if let verifiedOwner, !verifiedOwner.isEmpty {
                        knownOwners.insert(verifiedOwner)
                        await storagePolicyState.noteVerifiedOwner(
                            projectUUID: projectUUID, ownerDeviceID: verifiedOwner)
                    }
                    guard HydrangeaStoredHeadKey.isWriterDiscriminated(storedKey.streamKey) else {
                        projectLevelLanes.insert(storedKey)
                        continue
                    }
                    guard let writer = storedKey.writerDeviceID, !writer.isEmpty else { continue }
                    if hasKey {
                        // The manifest is readable, so the lane's own claim has to match it
                        // exactly; a lane that names someone the manifest contradicts is unproven.
                        if writer == verifiedOwner { provenLaneOwner[storedKey] = writer }
                    } else if knownOwners.contains(writer) {
                        // Key-less mirror: there is no manifest to read, so the verified-owner
                        // record the policy accumulated (from a pass or peer that *could* read one)
                        // is the only proof available. A writer nothing ever verified stays
                        // unproven and blocks — but only its own lane.
                        provenLaneOwner[storedKey] = writer
                    }
                }
                // Pass 2: place each lane independently. A project-level lane uses the project's
                // conservative owner union; a proven writer lane uses that writer's own placement;
                // an unproven discriminated lane is an empty set and blocks by itself.
                let projectLevelSet = projectLevelLanes.isEmpty
                    ? nil
                    : await storagePolicyState.replicaSet(projectUUID: projectUUID)
                for storedKey in heads.keys {
                    if projectLevelLanes.contains(storedKey) {
                        replicaSetsByLane[storedKey] = projectLevelSet ?? []
                    } else if let owner = provenLaneOwner[storedKey] {
                        replicaSetsByLane[storedKey] = await storagePolicyState.replicaSet(
                            projectUUID: projectUUID, ownerDeviceID: owner) ?? []
                    } else {
                        replicaSetsByLane[storedKey] = []
                    }
                }
            } catch {
                digest = nil
                errors.append(.init(
                    projectUUID: projectUUID, message: String(describing: error)))
            }

            let budget = lastBudget
            let verdict = HydrangeaEvictionPlanner.evaluate(.init(
                projectUUID: projectUUID,
                decision: decision,
                ledgerState: ledgerState,
                headsDigest: digest,
                headCount: heads.count,
                knownOwners: knownOwners,
                connectedPeers: connectedPeers,
                inventory: inventory,
                overCap: budget?.overCap == true,
                diskPressure: Self.diskPressure(role: policy.role, budget: budget),
                selfDeviceID: selfDeviceID,
                now: now,
                replicaSetsByLane: replicaSetsByLane))
            guard case .candidate(let laneRequirements, _) = verdict,
                  let expectedDigest = digest
            else {
                if case .keep(let reason) = verdict {
                    kept.append(.init(projectUUID: projectUUID, reason: reason))
                }
                continue
            }
            // The *poll* set is a union only because one round-trip asks every candidate peer about
            // every lane at once. The replies are still counted lane by lane below against that
            // lane's own requirement, so a peer that only holds one lane can never stand in for
            // another.
            let candidates = laneRequirements.values.reduce(into: Set<String>()) {
                $0.formUnion($1.confirmationCandidates)
            }

            // Prepare *first*. Preparation retracts our heads behind the serving gate, so a second
            // device evaluating the same project concurrently cannot count us as one of its
            // confirming holders — the two passes can no longer confirm each other into deleting
            // the last two copies. Every insufficiency below therefore cancels rather than skips.
            var stopAfterPreparationFailure = false
            switch await store.prepareEviction(
                project: projectUUID, expectedHeadsDigest: expectedDigest)
            {
            case .prepared(let preparation):
                // Everything from here to the commit runs inside a `do` whose every exit either
                // commits or cancels. Preparation has already retracted this project's heads
                // behind the serving gate, so an escape that leaves the preparation pending is a
                // project that serves nothing until the next launch recovers it. A thrown error and
                // a cancelled pass are both such escapes, and neither used to be handled.
                var keepReason: HydrangeaEvictionKeepReason?
                var confirmationFailure: String?
                do {
                    try Task.checkCancellation()
                    let confirmed = await coordinator?.confirmedHoldersByLane(
                        projectUUID: projectUUID, heads: heads, among: candidates,
                        deadline: confirmationDeadline) ?? [:]
                    try Task.checkCancellation()
                    let allLanesConfirmed = heads.keys.allSatisfy { storedKey in
                        guard let requirement = laneRequirements[storedKey],
                              requirement.required > 0
                        else { return false }
                        return confirmed[storedKey, default: []].count >= requirement.required
                    }
                    if !allLanesConfirmed {
                        keepReason = .confirmationInsufficient
                    } else {
                        // A second live, exact-identity fetch is the decision-edge connectivity
                        // re-check. The coordinator drops a peer marked disconnected even when it
                        // retained an older reply.
                        let stillConnected = confirmed.values.reduce(into: Set<String>()) {
                            $0.formUnion($1)
                        }.intersection(connectedPeers)
                        let stillConfirmed = await coordinator?.confirmedHoldersByLane(
                            projectUUID: projectUUID, heads: heads,
                            among: stillConnected, deadline: confirmationDeadline) ?? [:]
                        try Task.checkCancellation()
                        if !heads.keys.allSatisfy({ storedKey in
                            guard let requirement = laneRequirements[storedKey],
                                  requirement.required > 0
                            else { return false }
                            return stillConfirmed[storedKey, default: []].count
                                >= requirement.required
                        }) {
                            keepReason = .confirmationDisconnected
                        }
                    }
                } catch {
                    // Unproven is unconfirmed. Restore the project and let a later pass decide.
                    confirmationFailure = String(describing: error)
                    keepReason = .confirmationInsufficient
                }
                if let confirmationFailure {
                    errors.append(.init(
                        projectUUID: projectUUID, message: confirmationFailure))
                    stopAfterPreparationFailure = true
                }

                if let keepReason {
                    kept.append(.init(projectUUID: projectUUID, reason: keepReason))
                    do {
                        try await store.cancelEviction(preparation)
                    } catch {
                        errors.append(.init(
                            projectUUID: projectUUID, message: String(describing: error)))
                        stopAfterPreparationFailure = true
                    }
                    break
                }

                do {
                    let result = try await store.commitEviction(preparation)
                    evicted = .init(
                        projectUUID: result.projectUUID, bytesFreed: result.bytesFreed)
                    await reevaluateBudget()
                } catch HydrangeaStoreError.projectBusy {
                    try? await store.cancelEviction(preparation)
                    kept.append(.init(projectUUID: projectUUID, reason: .projectBusy))
                    stopAfterPreparationFailure = true
                } catch {
                    try? await store.cancelEviction(preparation)
                    errors.append(.init(
                        projectUUID: projectUUID, message: String(describing: error)))
                    stopAfterPreparationFailure = true
                }
            case .busy:
                kept.append(.init(projectUUID: projectUUID, reason: .projectBusy))
                stopAfterPreparationFailure = true
            case .missing:
                kept.append(.init(projectUUID: projectUUID, reason: .projectMissing))
            case .changed:
                kept.append(.init(projectUUID: projectUUID, reason: .headsChanged))
                stopAfterPreparationFailure = true
            case .unreadable(let message):
                _ = try? await store.recoverPendingEvictions()
                errors.append(.init(projectUUID: projectUUID, message: message))
                kept.append(.init(projectUUID: projectUUID, reason: .headsUnreadable))
                stopAfterPreparationFailure = true
            }
            // Whole-project passes remove at most one directory, including inspect-all manual runs.
            if evicted != nil || stopAfterPreparationFailure { break }
        }

        return HydrangeaEvictionPassReport(
            inspected: inspected, kept: kept, evicted: evicted, errors: errors)
    }

    // MARK: - Replication (mesh-up wiring; §8.2)

    /// §Capacity: only mirrored bytes count against the Optimized cap, and "mirrored" is an
    /// allow-list, not "anything that is not owner". An absent, unreadable, or `.unknown` ledger
    /// used to be counted, so a legacy directory or a transient read failure inflated usage and
    /// could push the device over cap — which is itself an eviction trigger.
    ///
    /// Internal rather than private: the allow-list is the whole of the capacity rule, and the
    /// only other way to observe it is `advertisedRemainingBytes`, which is bucket-quantized and
    /// therefore cannot tell an exempt project from a small counted one.
    func bytesCountedAgainstCap(from usage: HydrangeaStoreTotalUsage) async -> UInt64 {
        await Self.bytesCountedAgainstCap(store: store, from: usage)
    }

    /// The allow-list itself, the one copy: a holding reason counts against the cap only if it is
    /// a replication obligation this device took on. `.materialized` joins `.owner` on the exempt
    /// side because it is the user's own project living here, so counting it against the mirror
    /// cap would let a materialized project push the device over cap and trigger eviction of the
    /// replicas it is supposed to be holding. Exhaustive on purpose: a new reason must be placed.
    nonisolated static func holdingReasonCountsAgainstCap(_ reason: HydrangeaHoldingReason) -> Bool {
        switch reason {
        case .pinned, .replica, .unassigned: return true
        case .owner, .materialized, .unknown: return false
        }
    }

    /// ``bytesCountedAgainstCap(from:)`` over a captured store, so the viewer snapshot can read it
    /// off the main actor.
    nonisolated static func bytesCountedAgainstCap(
        store: HydrangeaShardStore, from usage: HydrangeaStoreTotalUsage
    ) async -> UInt64 {
        var counted: UInt64 = 0
        for (projectUUID, bytes) in usage.bytesByProject {
            guard case .present(let ledger) = await store.holdingLedger(project: projectUUID)
            else { continue }
            guard holdingReasonCountsAgainstCap(ledger.holdingReason) else { continue }
            let sum = counted.addingReportingOverflow(bytes)
            counted = sum.overflow ? UInt64.max : sum.partialValue
        }
        return counted
    }

    /// §Capacity: disk pressure is an Optimized-role signal derived from *measured* free space.
    /// `.all` is never under it (it holds everything by definition), and an unknown volume free
    /// size is not pressure — `HydrangeaStorageBudget.evaluate` folds a nil into an effective
    /// remainder of zero, which read as permanent pressure and made every owner-held project
    /// evictable on a volume whose free space simply could not be measured.
    nonisolated static func diskPressure(
        role: HydrangeaStorageRole,
        budget: HydrangeaStorageBudgetSnapshot?
    ) -> Bool {
        guard role == .optimize, let budget, budget.volumeFreeBytes != nil else { return false }
        return budget.effectiveRemainingBytes < HydrangeaStorageBudget.lowWaterBytes
    }

    /// Bind the sync coordinator to live peer transport (called when the peer client starts;
    /// torn down with it). Idempotent per activation.
    public func activateReplication(transport: HydrangeaSyncCoordinator.PeerTransport) {
        let store = self.store
        coordinator = HydrangeaSyncCoordinator(
            store: store, keyProvider: { [custody] in
                custody.key(for: $0, onFailure: reportHydrangeaKeyReadDiagnostic)
            },
            transport: transport,
            holdDecision: { [weak self] projectUUID, ownerDeviceID in
                guard let self else { return .unknown }
                let storagePolicy = await self.storagePolicy()
                await storagePolicy.noteVerifiedOwner(
                    projectUUID: projectUUID, ownerDeviceID: ownerDeviceID)
                let decision = await storagePolicy.holdDecision(
                    projectUUID: projectUUID, ownerDeviceID: ownerDeviceID)
                return await self.checkoutHolderDecision(decision, projectUUID: projectUUID)
            },
            capacityAdmission: { [weak self, store] plan in
                guard let self else {
                    return .deferredDiskCap(
                        requiredBytes: plan.additionalBytes, availableBytes: 0)
                }
                let activePolicy = await self.policy
                do {
                    let usage = try await self.strictCombinedUsage()
                    let countedBytes = await self.bytesCountedAgainstCap(from: usage)
                    switch await store.reserve(
                        bytes: plan.additionalBytes, capBytes: activePolicy?.capBytes,
                        countedBytes: countedBytes)
                    {
                    case .admitted(let reservation):
                        return .admitted(reservation)
                    case .deferredDiskCap(let requiredBytes, let availableBytes):
                        return .deferredDiskCap(
                            requiredBytes: requiredBytes, availableBytes: availableBytes)
                    }
                } catch {
                    if activePolicy?.role == .all { return .admitted(nil) }
                    return .deferredDiskCap(
                        requiredBytes: plan.additionalBytes, availableBytes: 0)
                }
            },
            ledgerWriter: { [weak self, store] projectUUID, decision, now in
                let placement = HydrangeaService.placementReason(for: decision)
                let ledger: HydrangeaHoldingLedger
                switch await store.holdingLedger(project: projectUUID) {
                case .present(let current):
                    // Tenancy is folded here rather than at the call sites because this closure is
                    // the only ledger-write path behind `fetchCopies` and `restoreWorktree`: a
                    // back-fill of a materialized project would otherwise rewrite a `.materialized`
                    // ledger to whatever placement the accepted head implies.
                    let reason = await self?.tenancyAwareReason(
                        placement: placement, projectUUID: projectUUID,
                        current: current.holdingReason) ?? placement
                    ledger = current.transitioned(to: reason, now: now)
                case .absent, .unreadable:
                    let reason = await self?.tenancyAwareReason(
                        placement: placement, projectUUID: projectUUID,
                        current: nil) ?? placement
                    ledger = HydrangeaHoldingLedger(
                        projectUUID: projectUUID, holdingReason: reason,
                        lastAcceptedHeadAt: now, updatedAt: now)
                }
                // Throwing, not best-effort. The ledger is what makes accepted bytes *counted*
                // bytes; swallowing the failure let the head advance anyway, so the store grew by
                // a chain that the capacity allow-list would never see and the cap could never
                // catch. The coordinator releases the reservation and defers the stream instead.
                try await store.writeHoldingLedger(ledger)
                await self?.reevaluateBudget()
            })
    }

    public func deactivateReplication() {
        replicationRefreshTask?.cancel()
        replicationRefreshTask = nil
        replicationRefreshRequested = false
        reofferRequested = false
        coordinator = nil
    }

    /// Back-fill every current stream for a project without materializing a checkout.
    public func fetchCopies(
        projectUUID: UUID, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaFetchOutcome {
        guard let coordinator else { throw HydrangeaServiceError.offline }
        guard custody.key(
            for: projectUUID, onFailure: reportHydrangeaKeyReadDiagnostic) != nil
        else {
            throw HydrangeaBackfillError.keyMissing(projectUUID)
        }
        let store = self.store
        return try await store.withProjectActivity(project: projectUUID) {
            let preparation = try await coordinator.ensureProjectCurrentWithActivity(
                projectUUID: projectUUID, candidates: candidates, progress: progress)
            switch preparation {
            case .ready:
                if await store.locallyEvictedProjects()?.contains(projectUUID) == true {
                    try await store.markBackfilled(project: projectUUID, at: Date())
                }
                return .current
            case .needsDirectLink(let requirement):
                return .needsDirectLink(requirement)
            case .nothingToRestore:
                return .nothingToFetch
            }
        }
    }

    /// Back-fill and reconstruct one worktree while one project activity lease excludes GC.
    public func restoreWorktree(
        projectRepoPath: String, projectUUID: UUID, sessionID: String,
        at worktreePath: String, manifestID: String? = nil, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaRestoreOutcome {
        guard let coordinator else { throw HydrangeaServiceError.offline }
        guard custody.key(
            for: projectUUID, onFailure: reportHydrangeaKeyReadDiagnostic) != nil
        else {
            throw HydrangeaBackfillError.keyMissing(projectUUID)
        }
        let store = self.store
        let restore = HydrangeaRestore(
            git: git, store: store, keyProvider: { [custody] in
                custody.key(for: $0, onFailure: reportHydrangeaKeyReadDiagnostic)
            })
        return try await store.withProjectActivity(project: projectUUID) {
            // Stage, apply, *then* publish. Back-fill proves the closure is servable; only the
            // apply below proves it is usable, and a head advertised before that is a promise
            // this member may not be able to keep.
            let staging = HydrangeaStagedHeads()
            let preparation: HydrangeaBackfillPreparation
            do {
                preparation = try await coordinator.prepareRestoreWithActivity(
                    projectUUID: projectUUID, sessionID: sessionID, manifestID: manifestID,
                    candidates: candidates, staging: staging, progress: progress)
            } catch {
                staging.discard()
                throw error
            }
            switch preparation {
            case .ready(let readyManifestID):
                progress(.materializing)
                // Git worktree reconstruction is non-transactional. Once it starts, finish it
                // even if the requesting UI task is cancelled.
                let restored: HydrangeaRestore.RestoredSession
                do {
                    restored = try await Task.detached {
                        try await restore.materializeWorktreeWithActivity(
                            projectRepoPath: projectRepoPath, projectUUID: projectUUID,
                            sessionID: sessionID, at: worktreePath,
                            manifestID: readyManifestID)
                    }.value
                } catch {
                    // A pack that would not index, a hole in the object graph, a cancelled
                    // restore: publish nothing. Whatever did index stays as harmless spare
                    // objects, the local heads never moved, and a retry redoes this from
                    // exactly the same starting point.
                    staging.discard()
                    throw error
                }
                // Proved usable — publish, detached for the same reason the apply is: abandoning
                // a restore that actually succeeded half-published helps nobody.
                try await Task.detached {
                    try await coordinator.commitStagedHeads(staging)
                }.value
                if await store.locallyEvictedProjects()?.contains(projectUUID) == true {
                    try await store.markBackfilled(project: projectUUID, at: Date())
                }
                return .restored(restored)
            case .needsDirectLink(let requirement):
                staging.discard()
                return .needsDirectLink(requirement)
            case .nothingToRestore:
                staging.discard()
                return .nothingToRestore
            }
        }
    }

    /// Reassemble a session's native agent transcript from its `nativeTranscript` chain into
    /// `fileURL` (HYDRANGEA_SHARDING §9.1 step 7), returning the backend session ID to resume
    /// with, or nil when no chain is held (the caller falls back to fresh context). The chain is
    /// back-filled by ``restoreWorktree(projectRepoPath:projectUUID:sessionID:at:manifestID:candidates:progress:)``,
    /// which session resuscitation runs first.
    public func restoreNativeTranscript(
        projectUUID: UUID, sessionID: String, to fileURL: URL
    ) async throws -> String? {
        guard custody.key(
            for: projectUUID, onFailure: reportHydrangeaKeyReadDiagnostic) != nil
        else {
            throw HydrangeaBackfillError.keyMissing(projectUUID)
        }
        let restore = HydrangeaRestore(
            git: git, store: store, keyProvider: { [custody] in
                custody.key(for: $0, onFailure: reportHydrangeaKeyReadDiagnostic)
            })
        return try await restore.restoreNativeTranscript(
            projectUUID: projectUUID, sessionID: sessionID, to: fileURL)
    }

    /// A peer pushed a head (via `PeerClient`'s observer) — chain-sync it, falling through to
    /// the other reachable members.
    public func observePeerHead(_ head: HydrangeaHead, from deviceID: String, candidates: [String]) async {
        await coordinator?.observeHeadAdvanced(head, from: deviceID, candidates: candidates)
    }

    /// Reconcile all chains against `peers` (connect/presence-change/ticker — §8.2 step 4).
    public func reconcile(peers: [String]) async {
        guard let coordinator else { return }
        await coordinator.reconcile(projectUUID: nil, peers: peers)
        // Bulk chains the pass just deferred would otherwise wait for a manual Fetch Copies. Off
        // the caller's path: the presence consumer awaits this, and a bulk walk is long. Back-off
        // inside the coordinator keeps an unservable closure off every tick.
        if await !coordinator.chainsDeferredBulk().isEmpty {
            scheduleReplicationRefresh(reoffer: false)
        }
    }

    public func updatePeerConnections(_ connections: [String: Bool]) async {
        guard let coordinator else { return }
        for (peer, connected) in connections {
            if connected {
                await coordinator.markPeerConnected(peer)
            } else {
                await coordinator.markPeerDisconnected(peer)
            }
        }
    }

    // MARK: - Viewer snapshot (§12 — read-only)

    /// Everything ``storeSnapshot(peers:)`` reads from the service, captured on the main actor in
    /// one synchronous step. The stores and the coordinator are actors; the rest is value state at
    /// that instant. Assembly runs from this alone, so it never needs the main actor back.
    struct StoreSnapshotInputs: Sendable {
        let store: HydrangeaShardStore
        let coordinator: HydrangeaSyncCoordinator?
        let storagePolicyState: HydrangeaStoragePolicy
        let auxiliaryUsage: (@Sendable () async -> HydrangeaStoreTotalUsage?)?
        let enrollment: [UUID: Enrollment]
        let policy: HydrangeaServiceStoragePolicy?
        let lastBudget: HydrangeaStorageBudgetSnapshot?
        /// Test seam: called first thing in assembly, on whatever executor assembly runs on.
        var onAssemblyStart: (@Sendable () -> Void)?
    }

    /// Assemble ``HydrangeaStoreSnapshot`` for `peers` (the mesh members that can hold Copies).
    ///
    /// The viewer polls this every 2 s while the Control pane is visible, and it walks every local
    /// project's heads and ledgers — so the walk runs off the main actor, from inputs captured here.
    /// The result is a diagnostic: each actor read is its own instant (a head can advance between
    /// two of them), which was already true when this interleaved with other main-actor work, and
    /// nothing may use it to decide durability.
    public func storeSnapshot(peers: [String]) async -> HydrangeaStoreSnapshot {
        await Self.assembleStoreSnapshot(storeSnapshotInputs(), peers: peers)
    }

    func storeSnapshotInputs() -> StoreSnapshotInputs {
        StoreSnapshotInputs(
            store: store, coordinator: coordinator, storagePolicyState: storagePolicyState,
            auxiliaryUsage: auxiliaryUsage, enrollment: enrollment, policy: policy,
            lastBudget: lastBudget, onAssemblyStart: storeSnapshotAssemblyObserver)
    }

    /// Test seam; nil in production. See ``StoreSnapshotInputs/onAssemblyStart``.
    var storeSnapshotAssemblyObserver: (@Sendable () -> Void)?

    nonisolated static func assembleStoreSnapshot(
        _ inputs: StoreSnapshotInputs, peers: [String]
    ) async -> HydrangeaStoreSnapshot {
        inputs.onAssemblyStart?()
        let store = inputs.store
        let coordinator = inputs.coordinator
        let storagePolicyState = inputs.storagePolicyState
        let enrollment = inputs.enrollment
        let policy = inputs.policy
        let lastBudget = inputs.lastBudget
        var projects: [HydrangeaStoreSnapshot.ProjectHoldings] = []
        // Keyed by writer lane, not by bare stream key. The legacy projection deliberately omits a
        // writer-discriminated key once a second lane exists, so counting `store.heads` here made
        // the project-history row vanish from the catch-up totals exactly when there was most to
        // report, and `behind` under-reported by the lanes it dropped.
        var localHeads: [HydrangeaStoredHeadKey: HydrangeaHead] = [:]
        let gossip = await coordinator?.peerHeadState() ?? [:]
        let writerGossip = await coordinator?.peerWriterHeadState() ?? [:]
        let diskBudget = await coordinator?.chainsAwaitingDiskBudget() ?? [:]
        let declinedNotAssigned = await coordinator?.chainsDeclinedNotAssigned() ?? []
        let awaitingDirect = await coordinator?.chainsAwaitingDirectLink() ?? []
        let awaitingKey = await coordinator?.chainsAwaitingProjectKey() ?? []
        let declinedForCap = Set(diskBudget.keys.map(\.streamKey.projectUUID))
        let connectedPeers = Set(peers)
        let underPressure = lastBudget.map {
            $0.overCap || $0.effectiveRemainingBytes < HydrangeaStorageBudget.lowWaterBytes
        } ?? false
        var evictionPreview: [HydrangeaEvictionPreviewEntry] = []
        var unreadableLedgerCount = 0
        for uuid in await store.knownProjects() {
            let heads = await store.heads(projectUUID: uuid)
            localHeads.merge(await store.writerHeads(projectUUID: uuid)) { a, _ in a }
            let orderedHeads = heads.values.sorted {
                ($0.key.stream.rawValue, $0.key.sessionID ?? "")
                    < ($1.key.stream.rawValue, $1.key.sessionID ?? "")
            }
            let holdingReason: HydrangeaHoldingReason
            let graceDeadline: Date?
            switch await store.holdingLedger(project: uuid) {
            case .present(let ledger):
                holdingReason = ledger.holdingReason
                graceDeadline = ledger.holdingReason == .unassigned
                    ? ledger.unassignedSince?.addingTimeInterval(
                        HydrangeaEvictionPlanner.graceInterval)
                    : nil
            case .absent:
                holdingReason = .unknown
                graceDeadline = nil
            case .unreadable:
                holdingReason = .unknown
                graceDeadline = nil
                unreadableLedgerCount += 1
            }
            if holdingReason == .unassigned {
                evictionPreview.append(HydrangeaEvictionPreviewEntry(
                    projectUUID: uuid,
                    graceDeadline: graceDeadline,
                    underPressure: underPressure,
                    lastKeepReason: nil))
            }

            let holderCount: Int
            if orderedHeads.isEmpty {
                holderCount = 1
            } else {
                holderCount = 1 + connectedPeers.filter { deviceID in
                    guard let reported = gossip[deviceID] else { return false }
                    return orderedHeads.allSatisfy {
                        HydrangeaStoreSnapshot.isAtOrPast(reported[$0.key], $0)
                    }
                }.count
            }

            let durability: HydrangeaDurabilityStatus
            if declinedForCap.contains(uuid) {
                durability = .notProtected(reason: "disk cap")
            } else if orderedHeads.isEmpty {
                durability = .notProtected(reason: "no current heads")
            } else if let coordinator {
                let replicaSet = await storagePolicyState.replicaSet(projectUUID: uuid) ?? []
                var worst: HydrangeaDurabilityStatus?
                for head in orderedHeads {
                    let status = await coordinator.durability(
                        of: head, replicaSet: replicaSet)
                    switch (worst, status) {
                    case (nil, _):
                        worst = status
                    case let (.protected(current)?, .protected(candidate)):
                        worst = .protected(holders: min(current, candidate))
                    case let (current?, _) where status.severity > current.severity:
                        worst = status
                    default:
                        break
                    }
                }
                durability = worst ?? .notProtected(reason: "no current heads")
            } else {
                durability = .notProtected(reason: "no eligible replica members")
            }
            projects.append(HydrangeaStoreSnapshot.ProjectHoldings(
                uuid: uuid,
                usage: await store.usage(project: uuid),
                heads: orderedHeads,
                holdingReason: holdingReason,
                holderCount: holderCount,
                durability: durability,
                graceDeadline: graceDeadline,
                declinedNotAssigned: declinedNotAssigned.contains {
                    $0.streamKey.projectUUID == uuid
                },
                awaitingDirectLink: awaitingDirect.contains { $0.streamKey.projectUUID == uuid },
                awaitingProjectKey: awaitingKey.contains { $0.streamKey.projectUUID == uuid }))
        }

        let peerRows = peers.map { deviceID -> HydrangeaStoreSnapshot.PeerHoldings in
            // Compare lane against the same lane. A peer that is current on writer A's history but
            // has never seen writer B's is behind by one lane, which the bare-key comparison could
            // not express at all.
            let theirs = writerGossip[deviceID]
            var caughtUp = 0
            for (key, ours) in localHeads
            where HydrangeaStoreSnapshot.isAtOrPast(theirs?[key], ours) { caughtUp += 1 }
            return HydrangeaStoreSnapshot.PeerHoldings(
                deviceID: deviceID, reported: theirs != nil, caughtUp: caughtUp,
                behind: localHeads.count - caughtUp)
        }

        let strictUsage = try? await Self.strictCombinedUsage(
            store: store, auxiliaryUsage: inputs.auxiliaryUsage)
        let bytesUsed = strictUsage?.bytesTotal ?? lastBudget?.bytesUsedTotal ?? 0
        let countedAgainstCap: UInt64
        if let strictUsage {
            countedAgainstCap = await Self.bytesCountedAgainstCap(store: store, from: strictUsage)
        } else {
            countedAgainstCap = lastBudget?.bytesCountedAgainstCap ?? 0
        }
        let completedEvictions: [HydrangeaEvictionRecord]
        var evictionHistoryUnreadable = false
        switch await store.evictionHistory() {
        case .present(let history):
            completedEvictions = history.records.filter { $0.state == .completed }.sorted {
                let lhsDate = $0.completedAt ?? $0.preparedAt
                let rhsDate = $1.completedAt ?? $1.preparedAt
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return $0.id.uuidString < $1.id.uuidString
            }
        case .unreadable:
            completedEvictions = []
            evictionHistoryUnreadable = true
        case .absent:
            completedEvictions = []
        }
        evictionPreview.sort {
            switch ($0.graceDeadline, $1.graceDeadline) {
            case let (lhs?, rhs?) where lhs != rhs: return lhs < rhs
            case (_?, nil): return true
            case (nil, _?): return false
            default: return $0.projectUUID.uuidString < $1.projectUUID.uuidString
            }
        }
        let capBytes = policy?.capBytes
        return HydrangeaStoreSnapshot(
            projects: projects.sorted { $0.uuid.uuidString < $1.uuid.uuidString },
            blocked: enrollment.compactMap { uuid, state in
                guard case .blocked(let reason) = state else { return nil }
                return HydrangeaStoreSnapshot.BlockedProject(uuid: uuid, reason: reason)
            }.sorted { $0.uuid.uuidString < $1.uuid.uuidString },
            peers: peerRows.sorted { $0.deviceID < $1.deviceID },
            role: policy?.role,
            bytesUsed: bytesUsed,
            bytesCountedAgainstCap: countedAgainstCap,
            capBytes: capBytes,
            overCap: capBytes.map { countedAgainstCap > $0 } ?? false,
            acceptsNewPlacements: lastBudget?.acceptsNewPlacements,
            declinedForCap: declinedForCap.sorted { $0.uuidString < $1.uuidString },
            lastEvictions: Array(completedEvictions.prefix(32)),
            evictionPreview: evictionPreview,
            unreadableLedgerCount: unreadableLedgerCount,
            diskPressure: Self.diskPressure(role: policy?.role ?? .all, budget: lastBudget),
            evictionHistoryUnreadable: evictionHistoryUnreadable)
    }

    /// One production project pass. Lifecycle rows select the project in the node; `fullModePolicy`
    /// carries the Stage-2b capability that authorizes retirement, and is forwarded verbatim —
    /// this seam decides nothing, so a `.full` pass with a nil policy reaches the store's refusal
    /// rather than being quietly downgraded here.
    ///
    /// `HydrangeaRetention()` stays a default: the planner ignores its first three fields in every
    /// mode (K and lifecycle come from the policy), and only its age floors still apply.
    public func collectGarbage(
        projectUUID: UUID, mode: HydrangeaGCMode, now: Date,
        fullModePolicy: HydrangeaGCFullModePolicy? = nil
    ) async -> HydrangeaGCProjectReport {
        let report = await store.collectGarbage(
            project: projectUUID,
            policy: HydrangeaRetention(),
            mode: mode,
            now: now,
            fullModePolicy: fullModePolicy)
        // Invalidate only after collection has finished deleting. Otherwise a concurrent heads
        // probe can repopulate the cache while collection is still running and leave that pass
        // live after the objects it proved have been retired (§7.1).
        await invalidateAppliedPinProofs(projectUUID: projectUUID)
        // Every deletion already bumped the store's removal generation; a pass that ran drops the
        // project's validated closures as well. Skipped and report-only passes deleted nothing.
        switch report.outcome {
        case .skippedBusy, .skippedKeyMissing, .skippedUnchanged, .reportOnly: break
        default: validatedClosureMemo.invalidate(projectUUID: projectUUID)
        }
        return report
    }

    /// Install the callback the store fires when a sync-coordinator GC window wants the pass for a
    /// project run now (`HydrangeaShardStore.runGCWindow`). The producer owns when and how a pass
    /// runs; this only carries the request to it.
    public func setGarbageCollectionWindowHandler(_ handler: (@Sendable (UUID) -> Void)?) async {
        await store.setGCWindowHandler(handler)
    }

    // MARK: - Serving (the SyncHostBridge surface)

    /// A stable UUID for a legacy non-UUID project id: the first 16 bytes of its SHA-256,
    /// version/variant-stamped — every member derives the same key for the same project.
    public nonisolated static func derivedUUID(fromLegacyID id: String) -> UUID {
        let hex = Array(HydrangeaCrypto.blobID(Data(id.utf8)).utf8)  // 64 lowercase hex chars
        func nibble(_ c: UInt8) -> UInt8 { c >= 0x61 ? c - 0x57 : c - 0x30 }
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 { bytes[i] = nibble(hex[i * 2]) << 4 | nibble(hex[i * 2 + 1]) }
        bytes[6] = (bytes[6] & 0x0F) | 0x40  // version 4
        bytes[8] = (bytes[8] & 0x3F) | 0x80  // RFC 4122 variant
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    public func headsSnapshot(projectUUID: UUID?) async -> [HydrangeaHead] {
        func canonicalHeads(_ heads: [HydrangeaStoredHeadKey: HydrangeaHead]) -> [HydrangeaHead] {
            // `uuidString` allocates, and a sort compares each element O(log n) times: render each
            // project's string once (the dictionary has few distinct projects) instead of per compare.
            var projectStrings: [UUID: String] = [:]
            for key in heads.keys {
                let uuid = key.streamKey.projectUUID
                if projectStrings[uuid] == nil { projectStrings[uuid] = uuid.uuidString }
            }
            return heads.sorted { lhs, rhs in
                let left = lhs.key
                let right = rhs.key
                if left.streamKey.projectUUID != right.streamKey.projectUUID {
                    return projectStrings[left.streamKey.projectUUID]!
                        < projectStrings[right.streamKey.projectUUID]!
                }
                if left.streamKey.stream != right.streamKey.stream {
                    return left.streamKey.stream.rawValue < right.streamKey.stream.rawValue
                }
                if left.streamKey.sessionID != right.streamKey.sessionID {
                    guard let leftSession = left.streamKey.sessionID else { return true }
                    guard let rightSession = right.streamKey.sessionID else { return false }
                    return leftSession < rightSession
                }
                if left.writerDeviceID != right.writerDeviceID {
                    guard let leftWriter = left.writerDeviceID else { return true }
                    guard let rightWriter = right.writerDeviceID else { return false }
                    return leftWriter < rightWriter
                }
                return lhs.value.manifestID < rhs.value.manifestID
            }.map(\.value)
        }
        if let projectUUID {
            return canonicalHeads(await store.writerHeads(projectUUID: projectUUID))
        }
        var all: [HydrangeaHead] = []
        for uuid in await store.knownProjects().sorted(by: {
            $0.uuidString < $1.uuidString
        }) {
            all.append(contentsOf: canonicalHeads(await store.writerHeads(projectUUID: uuid)))
        }
        return all
    }

    /// The `(project, generation)` pairs project-scoped content heads need to be opened. Answered
    /// by the store without copying or sorting the full head set onto the main actor; see
    /// ``HydrangeaShardStore/projectLaneKeySlots()``.
    public func projectLaneKeySlots() async -> Set<HydrangeaDecryptableProjectKey> {
        await store.projectLaneKeySlots()
    }

    // MARK: - Applied-pin proof production (§7.1)

    /// Prove, right now, which applied-pin markers may be attached to a heads reply (§7.1).
    ///
    /// A thin seam over ``HydrangeaAppliedPinProver/shared`` — the prover is process-wide because
    /// what it caches is a fact about this machine's Git object databases, not about any one
    /// service instance, and the GC hook below has to be able to invalidate whatever the host
    /// bridge's own calls cached.
    public func appliedProjectPinProofs(
        _ candidates: [HydrangeaAppliedPinProofCandidate],
        projectUUID: UUID? = nil,
        limit: Int = 32,
        now: Date = Date()
    ) async -> HydrangeaAppliedPinProofResult {
        await HydrangeaAppliedPinProver.shared.proofs(
            candidates, projectUUID: projectUUID, limit: limit, now: now)
    }

    /// Drop every cached probe for a project whose object database just changed.
    public func invalidateAppliedPinProofs(projectUUID: UUID?) async {
        await HydrangeaAppliedPinProver.shared.invalidate(projectUUID: projectUUID)
    }
}

// MARK: - Applied-pin proof inputs (§7.1)

/// One durable `hydrangea_applied_project_pin` record, in the shape the reply proof needs.
///
/// The service never reads the metadata database, so the caller supplies the record's fields —
/// which is also what keeps a mirrored shard, a descriptor match, or a local head from ever
/// becoming an input to the proof. `repositoryPath` is a path inside the project's *current*
/// working repository, used to resolve the object database that must still match
/// `commonGitDirectory`.
///
/// Top-level rather than nested in ``HydrangeaService`` so it stays outside the service's
/// `@MainActor` isolation and a caller can build one off the main actor.
public struct HydrangeaAppliedPinProofCandidate: Sendable, Equatable {
    public let pin: HydrangeaAppliedProjectPin
    public let repositoryPath: String
    public let commonGitDirectory: String
    public let promisedCommitSHAs: [String]
    public let promisedTreeSHAs: [String]

    public init(
        pin: HydrangeaAppliedProjectPin,
        repositoryPath: String,
        commonGitDirectory: String,
        promisedCommitSHAs: [String],
        promisedTreeSHAs: [String]
    ) {
        self.pin = pin
        self.repositoryPath = repositoryPath
        self.commonGitDirectory = commonGitDirectory
        self.promisedCommitSHAs = promisedCommitSHAs
        self.promisedTreeSHAs = promisedTreeSHAs
    }

    /// Keyed by everything a probe's answer depends on, prefixed by the project so a GC of one
    /// project can invalidate exactly its own entries.
    var cacheKey: String {
        ([
            pin.sourceProjectUUID.uuidString,
            pin.writerDeviceID,
            pin.historyManifestID,
            pin.rootCheckoutManifestID,
            repositoryPath,
            commonGitDirectory,
        ] + promisedCommitSHAs.sorted() + ["\u{2}"] + promisedTreeSHAs.sorted())
            .joined(separator: "\u{1}")
    }
}

/// The outcome of one applied-pin proof pass.
public struct HydrangeaAppliedPinProofResult: Sendable, Equatable {
    /// Markers that passed a live probe, in candidate order. These are the only entries that may
    /// be attached to a heads reply.
    public let pins: [HydrangeaAppliedProjectPin]
    /// Markers that failed. The reply already omits them; the caller retires their records.
    public let stale: [HydrangeaAppliedProjectPin]

    public init(pins: [HydrangeaAppliedProjectPin] = [], stale: [HydrangeaAppliedProjectPin] = []) {
        self.pins = pins
        self.stale = stale
    }
}

/// The live-probe engine behind every applied-pin proof (§7.1).
///
/// Deliberately not part of ``HydrangeaService``: the two callers that need it — the service seam
/// and the host bridge that answers `fetchHydrangeaHeads` — reach it from different places, and a
/// cache that one of them could not invalidate would be worse than no cache. What it caches is a
/// fact about this machine's Git object databases, so `shared` is the honest scope.
public actor HydrangeaAppliedPinProver {
    public static let shared = HydrangeaAppliedPinProver()

    /// A probe may be reused for this long. Short on purpose: the proof's whole value is that it
    /// was true *at reply time*, and a `git gc` or a manual prune between two replies is exactly
    /// the case it must not paper over. Long enough that a burst of heads requests — several peers
    /// polling one project at once — costs one probe rather than one per request.
    public static let cacheTTL: TimeInterval = 30

    /// Bounded so a device serving many projects cannot grow the cache without limit. Overflow
    /// drops the oldest entries, which costs a re-probe and never a wrong answer.
    static let cacheLimit = 256

    private struct Entry {
        let verifiedAt: Date
        let passed: Bool
    }

    private let git: GitRunner
    private var cache: [String: Entry] = [:]

    public init(git: GitRunner = GitRunner()) {
        self.git = git
    }

    /// Filter `candidates` down to the markers that pass a live probe now.
    ///
    /// The proof is deliberately narrow. Every input is a durable `hydrangea_applied_project_pin`
    /// record the caller read from the metadata database — a mirrored shard, a matching
    /// descriptor, a prior presence card, and a local head are all *not* proof, because a holder
    /// can hold every shard of a closure it has never applied. What this adds on top of the record
    /// is liveness: the recorded common object database is still the repository's, and Git still
    /// holds every promised object under the type it was promised as.
    ///
    /// Failures come back in `stale` rather than being silently dropped, so the caller can retire
    /// the record; the reply simply omits them either way.
    public func proofs(
        _ candidates: [HydrangeaAppliedPinProofCandidate],
        projectUUID: UUID? = nil,
        limit: Int = 32,
        now: Date = Date()
    ) async -> HydrangeaAppliedPinProofResult {
        guard limit > 0 else { return HydrangeaAppliedPinProofResult() }
        let scoped: [HydrangeaAppliedPinProofCandidate] =
            if let projectUUID {
                candidates.filter { $0.pin.sourceProjectUUID == projectUUID }
            } else {
                candidates
            }
        var pins: [HydrangeaAppliedProjectPin] = []
        var stale: [HydrangeaAppliedProjectPin] = []
        for candidate in scoped.prefix(limit) {
            let key = candidate.cacheKey
            let passed: Bool
            if let cached = cache[key],
               now >= cached.verifiedAt,
               now.timeIntervalSince(cached.verifiedAt) < Self.cacheTTL
            {
                passed = cached.passed
            } else {
                passed = await probe(candidate)
                cache[key] = Entry(verifiedAt: now, passed: passed)
                evictOverflow()
            }
            if passed { pins.append(candidate.pin) } else { stale.append(candidate.pin) }
        }
        return HydrangeaAppliedPinProofResult(pins: pins, stale: stale)
    }

    /// Drop cached probes for one project, or for everything when `projectUUID` is nil.
    ///
    /// A garbage collection is the one local event that can retire an object a marker promised, so
    /// it is also the one event a cached proof must not outlive.
    public func invalidate(projectUUID: UUID?) {
        guard let projectUUID else {
            cache.removeAll()
            return
        }
        let prefix = projectUUID.uuidString + "\u{1}"
        for key in cache.keys where key.hasPrefix(prefix) {
            cache.removeValue(forKey: key)
        }
    }

    private func evictOverflow() {
        guard cache.count > Self.cacheLimit else { return }
        let excess = cache.count - Self.cacheLimit
        for oldest in cache.sorted(by: { $0.value.verifiedAt < $1.value.verifiedAt })
            .prefix(excess)
        {
            cache.removeValue(forKey: oldest.key)
        }
    }

    /// One live probe. Fails closed at every step: a repository that cannot be asked is not a
    /// repository that proved anything.
    private func probe(_ candidate: HydrangeaAppliedPinProofCandidate) async -> Bool {
        guard !candidate.repositoryPath.isEmpty,
              !candidate.commonGitDirectory.isEmpty,
              // A marker that promised nothing proves nothing. Passing it would make the weakest
              // possible record the cheapest one to serve.
              !candidate.promisedCommitSHAs.isEmpty || !candidate.promisedTreeSHAs.isEmpty
        else { return false }
        // The object database first. The record was verified against one common directory, and a
        // project whose repository has since been recloned or re-pointed may well hold objects
        // with those hashes without holding the ones this marker was written about.
        guard let common = try? await git.run(
            ["rev-parse", "--path-format=absolute", "--git-common-dir"],
            in: candidate.repositoryPath),
            common.ok
        else { return false }
        let resolved = common.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resolved.isEmpty,
              Self.sameGitDirectory(resolved, candidate.commonGitDirectory)
        else { return false }
        // Typed probes. A bare `cat-file -e <sha>` passes for an object of any type, so a promised
        // tree that has become something else would read as present; peeling to the promised type
        // is what makes the answer mean what the marker claimed.
        for sha in candidate.promisedCommitSHAs
        where !(await objectExists(sha + "^{commit}", in: candidate.repositoryPath)) {
            return false
        }
        for sha in candidate.promisedTreeSHAs
        where !(await objectExists(sha + "^{tree}", in: candidate.repositoryPath)) {
            return false
        }
        return true
    }

    private func objectExists(_ spec: String, in repositoryPath: String) async -> Bool {
        guard !spec.hasPrefix("^"),
              let result = try? await git.run(["cat-file", "-e", spec], in: repositoryPath)
        else { return false }
        return result.ok
    }

    /// Compare two absolute `.git` paths tolerantly enough to survive a trailing slash, which
    /// `--git-common-dir` emits inconsistently across Git versions.
    static func sameGitDirectory(_ lhs: String, _ rhs: String) -> Bool {
        func normalized(_ path: String) -> String {
            var trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            while trimmed.count > 1, trimmed.hasSuffix("/") { trimmed.removeLast() }
            return trimmed
        }
        return normalized(lhs) == normalized(rhs)
    }
}

// MARK: - Viewer snapshot (spec §12)

/// Everything the Hydrangea Viewer renders, in one pass: what this member actually holds per
/// project, which projects are enrollment-blocked, and what gossip says each peer holds.
/// Purely a read — assembling it never produces a snapshot or touches the wire.
///
/// Top-level rather than nested in ``HydrangeaService`` so these stay outside the service's
/// `@MainActor` isolation: `Identifiable`'s `id` is a nonisolated requirement, which a
/// global-actor-inferred property can't satisfy.
public enum HydrangeaDurabilityStatus: Codable, Sendable, Equatable, Hashable {
    case protected(holders: Int)
    case reducedRedundancy(reason: String)
    case notProtected(reason: String)

    fileprivate var severity: Int {
        switch self {
        case .protected: 0
        case .reducedRedundancy: 1
        case .notProtected: 2
        }
    }
}

public struct HydrangeaEvictionPreviewEntry: Codable, Sendable, Equatable, Identifiable {
    public let projectUUID: UUID
    public let graceDeadline: Date?
    public let underPressure: Bool
    public let lastKeepReason: String?

    public init(
        projectUUID: UUID, graceDeadline: Date?, underPressure: Bool,
        lastKeepReason: String?
    ) {
        self.projectUUID = projectUUID
        self.graceDeadline = graceDeadline
        self.underPressure = underPressure
        self.lastKeepReason = lastKeepReason
    }

    public var id: UUID { projectUUID }
}

public struct HydrangeaStoreSnapshot: Codable, Sendable, Equatable {
    /// One project's holdings on this member.
    public struct ProjectHoldings: Codable, Sendable, Equatable, Identifiable {
        public let uuid: UUID
        public let usage: HydrangeaStoreUsage
        /// This member's head per stream, ordered by stream then session for stable rows.
        public let heads: [HydrangeaHead]
        public let holdingReason: HydrangeaHoldingReason
        public let holderCount: Int
        public let durability: HydrangeaDurabilityStatus
        public let graceDeadline: Date?
        public let declinedNotAssigned: Bool
        public let awaitingDirectLink: Bool
        /// Set when a peer offered a newer chain for this project that this member can't pull yet
        /// because it has no project key. The periodic reconcile retries once the key is recovered.
        public let awaitingProjectKey: Bool

        public init(
            uuid: UUID, usage: HydrangeaStoreUsage, heads: [HydrangeaHead],
            holdingReason: HydrangeaHoldingReason = .unknown,
            holderCount: Int = 1,
            durability: HydrangeaDurabilityStatus = .notProtected(reason: "unknown"),
            graceDeadline: Date? = nil,
            declinedNotAssigned: Bool = false,
            awaitingDirectLink: Bool = false,
            awaitingProjectKey: Bool = false
        ) {
            self.uuid = uuid
            self.usage = usage
            self.heads = heads
            self.holdingReason = holdingReason
            self.holderCount = holderCount
            self.durability = durability
            self.graceDeadline = graceDeadline
            self.declinedNotAssigned = declinedNotAssigned
            self.awaitingDirectLink = awaitingDirectLink
            self.awaitingProjectKey = awaitingProjectKey
        }

        /// Set when this member holds the chain but not the project key (§4.3): it can mirror,
        /// not restore. Surfaced rather than silently shown as healthy.
        public var keyMissing: Bool { heads.contains(where: \.keyMissing) }
        public var id: UUID { uuid }

        private enum CodingKeys: String, CodingKey {
            case uuid, usage, heads, holdingReason, holderCount, durability, graceDeadline
            case declinedNotAssigned, awaitingDirectLink, awaitingProjectKey
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                uuid: try container.decode(UUID.self, forKey: .uuid),
                usage: try container.decode(HydrangeaStoreUsage.self, forKey: .usage),
                heads: try container.decode([HydrangeaHead].self, forKey: .heads),
                holdingReason: try container.decodeIfPresent(
                    HydrangeaHoldingReason.self, forKey: .holdingReason) ?? .unknown,
                holderCount: try container.decodeIfPresent(Int.self, forKey: .holderCount) ?? 1,
                durability: try container.decodeIfPresent(
                    HydrangeaDurabilityStatus.self, forKey: .durability)
                    ?? .notProtected(reason: "unknown"),
                graceDeadline: try container.decodeIfPresent(Date.self, forKey: .graceDeadline),
                declinedNotAssigned: try container.decodeIfPresent(
                    Bool.self, forKey: .declinedNotAssigned) ?? false,
                awaitingDirectLink: try container.decodeIfPresent(
                    Bool.self, forKey: .awaitingDirectLink) ?? false,
                awaitingProjectKey: try container.decodeIfPresent(
                    Bool.self, forKey: .awaitingProjectKey) ?? false)
        }
    }

    /// A project Hydrangea can't protect because of its repo shape (§17.6) — never an opt-out,
    /// always an honest inability, so the viewer explains the absence instead of hiding it.
    public struct BlockedProject: Codable, Sendable, Equatable, Identifiable {
        public let uuid: UUID
        public let reason: String

        public init(uuid: UUID, reason: String) {
            self.uuid = uuid
            self.reason = reason
        }

        public var id: UUID { uuid }

        private enum CodingKeys: String, CodingKey { case uuid, reason }
    }

    /// One mesh member's holdings *as gossip reports them* (§8.2: heads are state). A member
    /// that has never gossiped reports nothing here — "unknown", not "holds nothing".
    public struct PeerHoldings: Codable, Sendable, Equatable, Identifiable {
        public let deviceID: String
        /// Whether this peer has gossiped *any* head to us. False means we know nothing about
        /// its holdings — which is not the same as knowing it holds nothing, and must not be
        /// rendered as a lag figure.
        public let reported: Bool
        /// Streams where this peer's gossiped head is at or past ours.
        public let caughtUp: Int
        /// Streams we hold a head for that this peer's gossip does not cover at our level.
        public let behind: Int

        public init(deviceID: String, reported: Bool, caughtUp: Int, behind: Int) {
            self.deviceID = deviceID
            self.reported = reported
            self.caughtUp = caughtUp
            self.behind = behind
        }

        public var id: String { deviceID }

        private enum CodingKeys: String, CodingKey {
            case deviceID, reported, caughtUp, behind
        }
    }

    public let projects: [ProjectHoldings]
    public let blocked: [BlockedProject]
    public let peers: [PeerHoldings]
    public let role: HydrangeaStorageRole?
    public let bytesUsed: UInt64
    public let bytesCountedAgainstCap: UInt64
    public let capBytes: UInt64?
    public let overCap: Bool
    public let acceptsNewPlacements: Bool?
    public let declinedForCap: [UUID]
    public let lastEvictions: [HydrangeaEvictionRecord]
    public let evictionPreview: [HydrangeaEvictionPreviewEntry]
    public let unreadableLedgerCount: Int
    /// Measured free space is below the low-water mark while this device is in the Optimized role.
    /// Distinct from `overCap`: pressure is about the volume, not the configured cap, and an
    /// unmeasurable volume is never pressure.
    public let diskPressure: Bool
    /// The eviction history could not be read, so "was this project evicted here?" is unanswerable.
    /// Surfaced rather than folded into a false, because callers must fail closed on it.
    public let evictionHistoryUnreadable: Bool

    public init(
        projects: [ProjectHoldings], blocked: [BlockedProject], peers: [PeerHoldings],
        role: HydrangeaStorageRole? = nil,
        bytesUsed: UInt64 = 0,
        bytesCountedAgainstCap: UInt64 = 0,
        capBytes: UInt64? = nil,
        overCap: Bool = false,
        acceptsNewPlacements: Bool? = nil,
        declinedForCap: [UUID] = [],
        lastEvictions: [HydrangeaEvictionRecord] = [],
        evictionPreview: [HydrangeaEvictionPreviewEntry] = [],
        unreadableLedgerCount: Int = 0,
        diskPressure: Bool = false,
        evictionHistoryUnreadable: Bool = false
    ) {
        self.projects = projects
        self.blocked = blocked
        self.peers = peers
        self.role = role
        self.bytesUsed = bytesUsed
        self.bytesCountedAgainstCap = bytesCountedAgainstCap
        self.capBytes = capBytes
        self.overCap = overCap
        self.acceptsNewPlacements = acceptsNewPlacements
        self.declinedForCap = declinedForCap
        self.lastEvictions = lastEvictions
        self.evictionPreview = evictionPreview
        self.unreadableLedgerCount = unreadableLedgerCount
        self.diskPressure = diskPressure
        self.evictionHistoryUnreadable = evictionHistoryUnreadable
    }

    private enum CodingKeys: String, CodingKey {
        case projects, blocked, peers, role, bytesUsed, bytesCountedAgainstCap, capBytes, overCap
        case acceptsNewPlacements, declinedForCap, lastEvictions, evictionPreview
        case unreadableLedgerCount, diskPressure, evictionHistoryUnreadable
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            projects: try container.decode([ProjectHoldings].self, forKey: .projects),
            blocked: try container.decode([BlockedProject].self, forKey: .blocked),
            peers: try container.decode([PeerHoldings].self, forKey: .peers),
            role: try container.decodeIfPresent(HydrangeaStorageRole.self, forKey: .role),
            bytesUsed: try container.decodeIfPresent(UInt64.self, forKey: .bytesUsed) ?? 0,
            bytesCountedAgainstCap: try container.decodeIfPresent(
                UInt64.self, forKey: .bytesCountedAgainstCap) ?? 0,
            capBytes: try container.decodeIfPresent(UInt64.self, forKey: .capBytes),
            overCap: try container.decodeIfPresent(Bool.self, forKey: .overCap) ?? false,
            acceptsNewPlacements: try container.decodeIfPresent(
                Bool.self, forKey: .acceptsNewPlacements),
            declinedForCap: try container.decodeIfPresent(
                [UUID].self, forKey: .declinedForCap) ?? [],
            lastEvictions: try container.decodeIfPresent(
                [HydrangeaEvictionRecord].self, forKey: .lastEvictions) ?? [],
            evictionPreview: try container.decodeIfPresent(
                [HydrangeaEvictionPreviewEntry].self, forKey: .evictionPreview) ?? [],
            unreadableLedgerCount: try container.decodeIfPresent(
                Int.self, forKey: .unreadableLedgerCount) ?? 0,
            diskPressure: try container.decodeIfPresent(Bool.self, forKey: .diskPressure) ?? false,
            evictionHistoryUnreadable: try container.decodeIfPresent(
                Bool.self, forKey: .evictionHistoryUnreadable) ?? false)
    }

    public var totalShards: Int { projects.reduce(0) { $0 + $1.usage.shardCount } }
    public var totalManifests: Int { projects.reduce(0) { $0 + $1.usage.manifestCount } }
    public var totalBytes: UInt64 { projects.reduce(0) { $0 + $1.usage.bytes } }
    public var totalQuarantined: Int { projects.reduce(0) { $0 + $1.usage.quarantinedCount } }

    /// The §10 fencing comparison, reused for read-only lag accounting: is `candidate` at or
    /// past `ours`? A missing candidate head is never caught up.
    static func isAtOrPast(_ candidate: HydrangeaHead?, _ ours: HydrangeaHead) -> Bool {
        guard let candidate else { return false }
        return candidate.ownerGeneration > ours.ownerGeneration
            || (candidate.ownerGeneration == ours.ownerGeneration
                && candidate.snapshotSeq >= ours.snapshotSeq)
    }
}
