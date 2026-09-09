import Foundation
import HydrangeaProtocol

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

        public init(
            sessionID: String, worktreePath: String, branch: String, baseSHA: String?,
            project: ProjectInput, nativeTranscriptURL: URL? = nil,
            backendSessionID: String? = nil
        ) {
            self.sessionID = sessionID
            self.worktreePath = worktreePath
            self.branch = branch
            self.baseSHA = baseSHA
            self.project = project
            self.nativeTranscriptURL = nativeTranscriptURL
            self.backendSessionID = backendSessionID
        }

        private enum CodingKeys: String, CodingKey {
            case sessionID, worktreePath, branch, baseSHA, project
            case nativeTranscriptURL, backendSessionID
        }
    }

    public enum Enrollment: Sendable, Equatable {
        case enrolled
        /// An honest inability (repo shape), not an opt-out — surfaced, never silent (§13).
        case blocked(reason: String)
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
    private let volumeFreeProvider: @Sendable () -> UInt64?
    private var placementRoster: HydrangeaPlacementRosterSnapshot?
    /// The resuscitation-fence stamp (spec §10). Constant 1 until the fence ships (phase 4),
    /// which will thread the real per-session generation through here.
    private let ownerGeneration: UInt64 = 1

    private var cadences: [String: HydrangeaCadence] = [:]
    private var lastTicked: [String: Date] = [:]
    public private(set) var snapshotInterval: TimeInterval = HydrangeaCadence.baseInterval
    private var enrollment: [UUID: Enrollment] = [:]
    /// The project-identity triple per enrolled project (§6.3 `project`), probed once —
    /// `normalizedRemote == nil` is what marks a project `localOnly` (D9).
    private var projectRefs: [UUID: HydrangeaManifest.ProjectRef] = [:]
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
    /// Publishes only when the bucketed storage-placement posture changes.
    public var advertisementDidChange:
        (@Sendable (HydrangeaStorageAdvertisement) async -> Void)?
    /// The per-project lock ledger (§17.2) — this host appends as lock authority (§17.3).
    public private(set) lazy var lockLedger = HydrangeaLockLedger(
        store: store, keyProvider: { [custody] in custody.key(for: $0) })
    /// The lock authority's fence stamp, per project (§17.3), resolved once per launch by
    /// `claimLockAuthority`. `1` for a chain this host opens or already owns; one above the
    /// incumbent's when this host succeeds a prior authority, which is what makes the claim win
    /// the §10 head-advance race. Rides the resuscitation generation once the phase 4 fence ships.
    private var lockAuthorityGeneration: [UUID: UInt64] = [:]

    public init(
        root: URL, git: GitRunner = GitRunner(),
        escrow: (@Sendable (HydrangeaCrypto.ProjectKey, UUID) throws -> Void)? = nil,
        recover: (@Sendable (UUID) throws -> HydrangeaCrypto.ProjectKey?)? = nil,
        ownerDeviceID: @escaping @Sendable () -> String?,
        selfAlwaysOn: Bool = false,
        usageProvider: (@Sendable () async -> (total: UInt64, counted: UInt64)?)? = nil,
        volumeFreeProvider: (@Sendable () -> UInt64?)? = nil
    ) {
        let custody = HydrangeaKeyCustody(root: root, escrow: escrow, recover: recover)
        self.custody = custody
        self.git = git
        self.ownerDeviceID = ownerDeviceID
        self.storagePolicyState = HydrangeaStoragePolicy(resolvingSelfDeviceID: ownerDeviceID)
        self.selfAlwaysOn = selfAlwaysOn
        self.usageProvider = usageProvider
        self.volumeFreeProvider = volumeFreeProvider ?? {
            Self.defaultVolumeFreeBytes(at: root)
        }
        self.store = HydrangeaShardStore(root: root, keyProvider: { custody.key(for: $0) })
        self.snapshotter = HydrangeaSnapshotter(
            git: git, store: store, keyProvider: { custody.key(for: $0) })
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
    private func projectRef(for project: ProjectInput) async -> HydrangeaManifest.ProjectRef {
        if let cached = projectRefs[project.uuid] { return cached }
        let identity = try? await TransferGitProbe(git: git).repoIdentity(
            rootPath: project.rootPath)
        let ref = HydrangeaManifest.ProjectRef(
            uuid: project.uuid, rootCommitSHA: identity?.rootCommitSHA,
            normalizedRemote: identity?.normalizedRemote,
            localOnly: identity?.normalizedRemote == nil)
        projectRefs[project.uuid] = ref
        return ref
    }

    // MARK: - Producer driving (§6.4 cadence, owner-side only)

    public func updateSnapshotInterval(_ interval: TimeInterval) {
        precondition(interval > 0)
        snapshotInterval = interval
        for sessionID in cadences.keys {
            cadences[sessionID]?.reconfigure(baseInterval: interval)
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
    private func currentUsage() async -> (total: UInt64, counted: UInt64)? {
        if let usageProvider { return await usageProvider() }
        guard let usage = try? await store.strictTotalUsage() else { return nil }
        return (total: usage.bytesTotal, counted: await bytesCountedAgainstCap(from: usage))
    }

    public func reevaluateBudget() async {
        guard let policy else { return }
        let previousAdvertisement = await currentStorageAdvertisement()
        let usage = await currentUsage()
        guard self.policy == policy else { return }
        let volumeFreeBytes = volumeFreeProvider()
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

    /// One producer pass: snapshot every due session (worktree + history + native streams)
    /// and extend each involved project's base-branch history chain. `AppStore` calls this on
    /// its ticker and after turn boundaries; sessions mid-transfer/integrate are excluded by
    /// the caller (§6 quiesce). Enrollment-blocked projects are skipped (honestly, cached).
    public func tick(sessions: [SessionInput], now: Date = Date()) async {
        var projects: [UUID: ProjectInput] = [:]
        for session in sessions { projects[session.project.uuid] = session.project }
        await tick(sessions: sessions, projects: Array(projects.values), now: now)
    }

    /// Batch producer entry used by the node-owned data-source boundary. Project identity is
    /// canonicalized from the separately captured project batch; a session whose project is no
    /// longer live is omitted rather than producing from its duplicated nested value.
    public func tick(
        sessions: [SessionInput],
        projects: [ProjectInput],
        now: Date = Date()
    ) async {
        await reevaluateBudget()
        guard let owner = ownerDeviceID() else {
            skipProduction("tick")
            return
        }
        let canonicalProjects = Dictionary(
            projects.map { ($0.uuid, $0) },
            uniquingKeysWith: { _, newest in newest })
        // Once per project per pass, not once per session: the answer is a property of the project.
        var admission: [UUID: HydrangeaCaptureAdmission] = [:]
        for projectUUID in canonicalProjects.keys {
            admission[projectUUID] = await captureAdmission(projectUUID: projectUUID)
        }
        var touchedProjects: [UUID: ProjectInput] = [:]
        for session in sessions {
            guard let project = canonicalProjects[session.project.uuid] else { continue }
            let session = SessionInput(
                sessionID: session.sessionID,
                worktreePath: session.worktreePath,
                branch: session.branch,
                baseSHA: session.baseSHA,
                project: project,
                nativeTranscriptURL: session.nativeTranscriptURL,
                backendSessionID: session.backendSessionID)
            guard await enrollmentState(for: session.project) == .enrolled else { continue }
            guard admission[session.project.uuid] == .admitted else { continue }
            guard custodyKeyEnsured(for: session.project) else { continue }
            touchedProjects[session.project.uuid] = session.project

            let cadence = cadence(for: session.sessionID)
            if let last = lastTicked[session.sessionID],
                now.timeIntervalSince(last) < cadence.interval
            {
                continue
            }
            lastTicked[session.sessionID] = now
            await produce(for: session, owner: owner)
        }
        for project in touchedProjects.values {
            await produceProjectBaseHistory(project, owner: owner)
        }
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
        await produceProjectBaseHistory(session.project, owner: owner)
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
            ownerDeviceID: owner, ownerGeneration: ownerGeneration)

        // Session-branch history first (the D1 coupling: snapshot packs assume the tip's
        // objects are independently sharded).
        let originSafe = await originSafeSHA(
            project: session.project, ref: ref, baseSHA: session.baseSHA,
            repoPath: session.worktreePath)
        if let id = try? await snapshotter.snapshotHistory(
            project: ref, sessionID: session.sessionID,
            repoPath: session.worktreePath, ref: "refs/heads/\(session.branch)",
            baseSHA: session.baseSHA, originSafeSHA: originSafe,
            ownerDeviceID: owner, ownerGeneration: ownerGeneration), id != nil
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

    /// The per-project base chain (§3.2 as amended): the local default branch's delta over
    /// origin — what the §17.4 release fence rides. localOnly projects shard everything.
    private func produceProjectBaseHistory(_ project: ProjectInput, owner: String) async {
        _ = await produceBaseHistory(project, branch: nil, owner: owner)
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
        let ref = await projectRef(for: project)
        let originSafe = ref.localOnly ? nil : await lastKnownOriginDefault(project)
        let produced = try? await snapshotter.snapshotHistory(
            project: ref, sessionID: nil, repoPath: project.rootPath,
            ref: "refs/heads/\(branch ?? project.defaultBranch)", originSafeSHA: originSafe,
            ownerDeviceID: owner, ownerGeneration: ownerGeneration)
        if produced != nil {
            await announceHead(stream: .history, sessionID: nil, project: project.uuid, owner: owner)
        }
        let key = HydrangeaStreamKey(projectUUID: project.uuid, stream: .history, sessionID: nil)
        return await store.heads(projectUUID: project.uuid)[key]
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
            ownerGeneration: ownerGeneration)
        if produced != nil {
            await announceHead(
                stream: .history, sessionID: session.sessionID, project: session.project.uuid, owner: owner)
        }
        let key = HydrangeaStreamKey(
            projectUUID: session.project.uuid, stream: .history, sessionID: session.sessionID)
        return await store.heads(projectUUID: session.project.uuid)[key]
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

    // MARK: - Lock ledger (§17.2–17.5)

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
        var generation = await claimLockAuthority(for: project.uuid, ref: ref, device: device)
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
            lockAuthorityGeneration[project.uuid] = nil
            generation = await claimLockAuthority(
                for: project.uuid, ref: ref, device: device)
            guard let retried = try? await lockLedger.append(
                event, project: ref, ownerDeviceID: device, generation: generation)
            else { return }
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
    private func claimLockAuthority(
        for projectUUID: UUID, ref: HydrangeaManifest.ProjectRef, device: String
    ) async -> UInt64 {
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
        guard let manifest = try? await store.manifest(
                id: head.manifestID, projectUUID: projectUUID),
            manifest.ownerDeviceID != device
        else {
            lockAuthorityGeneration[projectUUID] = head.ownerGeneration
            return head.ownerGeneration
        }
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

    /// Build the §17.4 observation fence for `HydrangeaLockManager.setFenceCheck`. `repoPath`
    /// resolves a project's local clone root (nil ⇒ store-level check only).
    public func makeLockFence(
        repoPath: @escaping @Sendable (UUID) -> String?
    ) -> HydrangeaLockFence {
        HydrangeaLockFence(
            git: git, store: store, keyProvider: { [custody] in custody.key(for: $0) },
            repoPath: repoPath)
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

    private func custodyKeyEnsured(for project: ProjectInput) -> Bool {
        _ = custody.ensureKey(for: project.uuid)
        return custody.key(for: project.uuid) != nil
    }

    private func announceHead(
        stream: HydrangeaStreamKind, sessionID: String?, project: UUID, owner: String
    ) async {
        let key = HydrangeaStreamKey(projectUUID: project, stream: stream, sessionID: sessionID)
        guard let head = await store.heads(projectUUID: project)[key] else { return }
        await storagePolicyState.noteVerifiedOwner(projectUUID: project, ownerDeviceID: owner)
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
        guard custody.key(for: projectUUID) != nil else { return .blockedUnverifiableHead }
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
        guard let projects = try? await store.strictKnownProjects() else { return }
        for projectUUID in projects {
            guard let heads = try? await store.strictHeads(projectUUID: projectUUID) else {
                continue
            }
            guard !heads.isEmpty else { continue }
            var owners = Set<String>()
            var complete = true
            for head in heads.values {
                do {
                    guard let manifest = try await store.manifest(
                        id: head.manifestID, projectUUID: projectUUID),
                        manifest.project.uuid == projectUUID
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

    public func reconcileHoldingLedgers(now: Date) async {
        guard let projects = try? await store.strictKnownProjects() else { return }
        for projectUUID in projects {
            let decision = await storagePolicyState.holdDecision(projectUUID: projectUUID)
            let reason: HydrangeaHoldingReason = switch decision {
            case .owner: .owner
            case .pinned: .pinned
            case .replica: .replica
            case .notAssigned: .unassigned
            case .unknown: .unknown
            }
            let next: HydrangeaHoldingLedger
            switch await store.holdingLedger(project: projectUUID) {
            case .absent:
                // Legacy directories get one full pass as unknown before their current placement
                // is trusted. That makes absence a keep decision, never an implicit grace start.
                next = HydrangeaHoldingLedger(
                    projectUUID: projectUUID, holdingReason: .unknown, updatedAt: now)
            case .present(let ledger):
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
            let replicaSet = await storagePolicyState.replicaSet(projectUUID: projectUUID)
            let knownOwners = await storagePolicyState.knownOwners(projectUUID: projectUUID)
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
                    let reason: HydrangeaHoldingReason = switch decision {
                    case .owner: .owner
                    case .pinned: .pinned
                    case .replica: .replica
                    case .notAssigned: .unassigned
                    case .unknown: .unknown
                    }
                    try await store.writeHoldingLedger(ledger.transitioned(to: reason, now: now))
                }
            } catch {
                errors.append(.init(
                    projectUUID: projectUUID, message: String(describing: error)))
                kept.append(.init(projectUUID: projectUUID, reason: .ledgerUnreadable))
                continue
            }

            var digest: String?
            var heads: [HydrangeaStreamKey: HydrangeaHead] = [:]
            do {
                heads = try await store.strictHeads(projectUUID: projectUUID)
                // The store owns the canonical head digest; recomputing it here once produced a
                // second encoding that `prepareEviction` could reject as `.changed`.
                digest = try await store.headsDigest(of: heads)
                // Presence is a key-less question, and it has to stay one: a mirror holds the
                // ciphertext without ever holding the project key. Requiring a decrypt here made
                // every key-less mirrored project permanently un-evictable *and* appended one
                // error to the pass report on every pass, forever. Identity is verified only when
                // a key happens to be available.
                let hasKey = custody.key(for: projectUUID) != nil
                for head in heads.values {
                    guard await store.manifestBlob(
                        id: head.manifestID, projectUUID: projectUUID) != nil
                    else { throw HydrangeaStoreError.io("head manifest is missing") }
                    guard hasKey else { continue }
                    guard let manifest = try await store.manifest(
                        id: head.manifestID, projectUUID: projectUUID),
                        manifest.project.uuid == projectUUID
                    else { throw HydrangeaStoreError.io("head manifest is missing") }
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
                replicaSet: replicaSet,
                knownOwners: knownOwners,
                connectedPeers: connectedPeers,
                inventory: inventory,
                overCap: budget?.overCap == true,
                diskPressure: Self.diskPressure(role: policy.role, budget: budget),
                selfDeviceID: selfDeviceID,
                now: now))
            guard case .candidate(let required, let candidates, _) = verdict,
                  let expectedDigest = digest
            else {
                if case .keep(let reason) = verdict {
                    kept.append(.init(projectUUID: projectUUID, reason: reason))
                }
                continue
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
                    let confirmed = await confirmedHolders(
                        projectUUID: projectUUID, heads: heads, among: candidates,
                        deadline: confirmationDeadline)
                    try Task.checkCancellation()
                    if confirmed.count < required {
                        keepReason = .confirmationInsufficient
                    } else {
                        // A second live, exact-identity fetch is the decision-edge connectivity
                        // re-check. The coordinator drops a peer marked disconnected even when it
                        // retained an older reply.
                        let stillConfirmed = await confirmedHolders(
                            projectUUID: projectUUID,
                            heads: heads,
                            among: confirmed.intersection(connectedPeers),
                            deadline: confirmationDeadline)
                        try Task.checkCancellation()
                        if stillConfirmed.count < required {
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
    private func bytesCountedAgainstCap(from usage: HydrangeaStoreTotalUsage) async -> UInt64 {
        var counted: UInt64 = 0
        for (projectUUID, bytes) in usage.bytesByProject {
            guard case .present(let ledger) = await store.holdingLedger(project: projectUUID)
            else { continue }
            switch ledger.holdingReason {
            case .pinned, .replica, .unassigned: break
            case .owner, .unknown: continue
            }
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
    static func diskPressure(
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
            store: store, keyProvider: { [custody] in custody.key(for: $0) },
            transport: transport,
            holdDecision: { [weak self] projectUUID, ownerDeviceID in
                guard let self else { return .unknown }
                let storagePolicy = await self.storagePolicy()
                await storagePolicy.noteVerifiedOwner(
                    projectUUID: projectUUID, ownerDeviceID: ownerDeviceID)
                return await storagePolicy.holdDecision(
                    projectUUID: projectUUID, ownerDeviceID: ownerDeviceID)
            },
            capacityAdmission: { [weak self, store] plan in
                guard let self else {
                    return .deferredDiskCap(
                        requiredBytes: plan.additionalBytes, availableBytes: 0)
                }
                let activePolicy = await self.policy
                do {
                    let usage = try await store.strictTotalUsage()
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
                let reason: HydrangeaHoldingReason = switch decision {
                case .owner: .owner
                case .pinned: .pinned
                case .replica: .replica
                case .notAssigned: .unassigned
                case .unknown: .unknown
                }
                let ledger: HydrangeaHoldingLedger
                switch await store.holdingLedger(project: projectUUID) {
                case .present(let current):
                    ledger = current.transitioned(to: reason, now: now)
                case .absent, .unreadable:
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
        coordinator = nil
    }

    /// Back-fill every current stream for a project without materializing a checkout.
    public func fetchCopies(
        projectUUID: UUID, candidates: [String],
        progress: @escaping @Sendable (HydrangeaBackfillProgress) -> Void
    ) async throws -> HydrangeaFetchOutcome {
        guard let coordinator else { throw HydrangeaServiceError.offline }
        guard custody.key(for: projectUUID) != nil else {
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
        guard custody.key(for: projectUUID) != nil else {
            throw HydrangeaBackfillError.keyMissing(projectUUID)
        }
        let store = self.store
        let restore = HydrangeaRestore(
            git: git, store: store, keyProvider: { [custody] in custody.key(for: $0) })
        return try await store.withProjectActivity(project: projectUUID) {
            let preparation = try await coordinator.prepareRestoreWithActivity(
                projectUUID: projectUUID, sessionID: sessionID, manifestID: manifestID,
                candidates: candidates, progress: progress)
            switch preparation {
            case .ready(let readyManifestID):
                progress(.materializing)
                // Git worktree reconstruction is non-transactional. Once it starts, finish it
                // even if the requesting UI task is cancelled.
                let restored = try await Task.detached {
                    try await restore.materializeWorktreeWithActivity(
                        projectRepoPath: projectRepoPath, projectUUID: projectUUID,
                        sessionID: sessionID, at: worktreePath,
                        manifestID: readyManifestID)
                }.value
                if await store.locallyEvictedProjects()?.contains(projectUUID) == true {
                    try await store.markBackfilled(project: projectUUID, at: Date())
                }
                return .restored(restored)
            case .needsDirectLink(let requirement):
                return .needsDirectLink(requirement)
            case .nothingToRestore:
                return .nothingToRestore
            }
        }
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

    /// Assemble ``HydrangeaStoreSnapshot`` for `peers` (the mesh members that can hold Copies).
    public func storeSnapshot(peers: [String]) async -> HydrangeaStoreSnapshot {
        var projects: [HydrangeaStoreSnapshot.ProjectHoldings] = []
        var localHeads: [HydrangeaStreamKey: HydrangeaHead] = [:]
        let gossip = await coordinator?.peerHeadState() ?? [:]
        let diskBudget = await coordinator?.chainsAwaitingDiskBudget() ?? [:]
        let declinedNotAssigned = await coordinator?.chainsDeclinedNotAssigned() ?? []
        let awaitingDirect = await coordinator?.chainsAwaitingDirectLink() ?? []
        let declinedForCap = Set(diskBudget.keys.map(\.projectUUID))
        let connectedPeers = Set(peers)
        let underPressure = lastBudget.map {
            $0.overCap || $0.effectiveRemainingBytes < HydrangeaStorageBudget.lowWaterBytes
        } ?? false
        var evictionPreview: [HydrangeaEvictionPreviewEntry] = []
        var unreadableLedgerCount = 0
        for uuid in await store.knownProjects() {
            let heads = await store.heads(projectUUID: uuid)
            localHeads.merge(heads) { a, _ in a }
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
                    $0.projectUUID == uuid
                },
                awaitingDirectLink: awaitingDirect.contains { $0.projectUUID == uuid }))
        }

        let peerRows = peers.map { deviceID -> HydrangeaStoreSnapshot.PeerHoldings in
            let theirs = gossip[deviceID]
            var caughtUp = 0
            for (key, ours) in localHeads
            where HydrangeaStoreSnapshot.isAtOrPast(theirs?[key], ours) { caughtUp += 1 }
            return HydrangeaStoreSnapshot.PeerHoldings(
                deviceID: deviceID, reported: theirs != nil, caughtUp: caughtUp,
                behind: localHeads.count - caughtUp)
        }

        let strictUsage = try? await store.strictTotalUsage()
        let bytesUsed = strictUsage?.bytesTotal ?? lastBudget?.bytesUsedTotal ?? 0
        let countedAgainstCap: UInt64
        if let strictUsage {
            countedAgainstCap = await bytesCountedAgainstCap(from: strictUsage)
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
        await store.collectGarbage(
            project: projectUUID,
            policy: HydrangeaRetention(),
            mode: mode,
            now: now,
            fullModePolicy: fullModePolicy)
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
        if let projectUUID {
            return Array(await store.heads(projectUUID: projectUUID).values)
        }
        var all: [HydrangeaHead] = []
        for uuid in await store.knownProjects() {
            all.append(contentsOf: await store.heads(projectUUID: uuid).values)
        }
        return all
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

        public init(
            uuid: UUID, usage: HydrangeaStoreUsage, heads: [HydrangeaHead],
            holdingReason: HydrangeaHoldingReason = .unknown,
            holderCount: Int = 1,
            durability: HydrangeaDurabilityStatus = .notProtected(reason: "unknown"),
            graceDeadline: Date? = nil,
            declinedNotAssigned: Bool = false,
            awaitingDirectLink: Bool = false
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
        }

        /// Set when this member holds the chain but not the project key (§4.3): it can mirror,
        /// not restore. Surfaced rather than silently shown as healthy.
        public var keyMissing: Bool { heads.contains(where: \.keyMissing) }
        public var id: UUID { uuid }

        private enum CodingKeys: String, CodingKey {
            case uuid, usage, heads, holdingReason, holderCount, durability, graceDeadline
            case declinedNotAssigned, awaitingDirectLink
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
                    Bool.self, forKey: .awaitingDirectLink) ?? false)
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
