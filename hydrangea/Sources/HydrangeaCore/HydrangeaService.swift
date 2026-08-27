import Foundation
import HydrangeaProtocol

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
    private static let settingsRuntimeNotification = Notification.Name(
        "org.hydrangea.node.settings-runtime-changed")
    private static let settingsRuntimeRootKey = "durabilityStoreRoot"
    private static let settingsRuntimeSnapshotSecondsKey = "snapshotSeconds"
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
    private let ownerDeviceID: @MainActor () -> String
    /// The resuscitation-fence stamp (spec §10). Constant 1 until the fence ships (phase 4),
    /// which will thread the real per-session generation through here.
    private let ownerGeneration: UInt64 = 1

    private var cadences: [String: HydrangeaCadence] = [:]
    private var lastTicked: [String: Date] = [:]
    public private(set) var snapshotInterval: TimeInterval = HydrangeaCadence.baseInterval
    private let settingsRuntimeRoot: String
    private nonisolated(unsafe) var settingsObserver: NSObjectProtocol?
    private var enrollment: [UUID: Enrollment] = [:]
    /// The project-identity triple per enrolled project (§6.3 `project`), probed once —
    /// `normalizedRemote == nil` is what marks a project `localOnly` (D9).
    private var projectRefs: [UUID: HydrangeaManifest.ProjectRef] = [:]
    /// The mesh replication half — non-nil only while the peer client is up.
    private(set) var coordinator: HydrangeaSyncCoordinator?
    /// Fired on every locally produced manifest so the node can push
    /// `hydrangeaHeadAdvanced` to connected mirrors (§8.2 step 1).
    public var onHeadAdvanced: (@MainActor (HydrangeaHead) -> Void)?
    /// Fired on every lock-ledger append so the node can push
    /// `hydrangeaLockLedgerAdvanced` to connected mirrors (§17.5).
    public var onLockLedgerAdvanced: (@MainActor (HydrangeaHead) -> Void)?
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
        ownerDeviceID: @escaping @MainActor () -> String
    ) {
        let custody = HydrangeaKeyCustody(root: root, escrow: escrow, recover: recover)
        self.custody = custody
        self.git = git
        self.ownerDeviceID = ownerDeviceID
        self.settingsRuntimeRoot = root.standardizedFileURL.path
        self.store = HydrangeaShardStore(root: root, keyProvider: { custody.key(for: $0) })
        self.snapshotter = HydrangeaSnapshotter(
            git: git, store: store, keyProvider: { custody.key(for: $0) })
        let settingsRuntimeRootKey = Self.settingsRuntimeRootKey
        let settingsRuntimeSnapshotSecondsKey = Self.settingsRuntimeSnapshotSecondsKey
        self.settingsObserver = NotificationCenter.default.addObserver(
            forName: Self.settingsRuntimeNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let root = notification.userInfo?[settingsRuntimeRootKey] as? String,
                  let seconds = notification.userInfo?[settingsRuntimeSnapshotSecondsKey]
                    as? Int
            else { return }
            Task { @MainActor [weak self] in
                guard let self, self.settingsRuntimeRoot == root else { return }
                self.updateSnapshotInterval(TimeInterval(seconds))
            }
        }
    }

    deinit {
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
        }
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

    /// Node-owned settings feed the dirty-session base cadence. The three persistence-only
    /// settings deliberately do not acquire unbuilt policy behavior here.
    public func updateSnapshotInterval(_ interval: TimeInterval) {
        precondition(interval > 0)
        snapshotInterval = interval
        for sessionID in cadences.keys {
            cadences[sessionID]?.reconfigure(baseInterval: interval)
        }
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
        let canonicalProjects = Dictionary(
            projects.map { ($0.uuid, $0) },
            uniquingKeysWith: { _, newest in newest })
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
            guard custodyKeyEnsured(for: session.project) else { continue }
            touchedProjects[session.project.uuid] = session.project

            let cadence = cadence(for: session.sessionID)
            if let last = lastTicked[session.sessionID],
                now.timeIntervalSince(last) < cadence.interval
            {
                continue
            }
            lastTicked[session.sessionID] = now
            await produce(for: session)
        }
        for project in touchedProjects.values {
            await produceProjectBaseHistory(project)
        }
    }

    /// Immediate single-session capture (turn boundary — always snapshots, D8).
    public func tickSession(_ session: SessionInput) async {
        guard await enrollmentState(for: session.project) == .enrolled,
            custodyKeyEnsured(for: session.project)
        else { return }
        noteActivity(sessionID: session.sessionID)
        lastTicked[session.sessionID] = Date()
        await produce(for: session)
        await produceProjectBaseHistory(session.project)
    }

    private func produce(for session: SessionInput) async {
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
            ownerDeviceID: ownerDeviceID(), ownerGeneration: ownerGeneration)

        // Session-branch history first (the D1 coupling: snapshot packs assume the tip's
        // objects are independently sharded).
        let originSafe = await originSafeSHA(
            project: session.project, ref: ref, baseSHA: session.baseSHA,
            repoPath: session.worktreePath)
        if let id = try? await snapshotter.snapshotHistory(
            project: ref, sessionID: session.sessionID,
            repoPath: session.worktreePath, ref: "refs/heads/\(session.branch)",
            baseSHA: session.baseSHA, originSafeSHA: originSafe,
            ownerDeviceID: ownerDeviceID(), ownerGeneration: ownerGeneration), id != nil
        {
            await announceHead(
                stream: .history, sessionID: session.sessionID, project: session.project.uuid)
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
                project: session.project.uuid)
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
                    project: session.project.uuid)
            }
        }
    }

    /// The per-project base chain (§3.2 as amended): the local default branch's delta over
    /// origin — what the §17.4 release fence rides. localOnly projects shard everything.
    private func produceProjectBaseHistory(_ project: ProjectInput) async {
        _ = await produceBaseHistoryNow(project)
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
        guard await enrollmentState(for: project) == .enrolled,
            custodyKeyEnsured(for: project)
        else { return nil }
        let ref = await projectRef(for: project)
        let originSafe = ref.localOnly ? nil : await lastKnownOriginDefault(project)
        let produced = try? await snapshotter.snapshotHistory(
            project: ref, sessionID: nil, repoPath: project.rootPath,
            ref: "refs/heads/\(branch ?? project.defaultBranch)", originSafeSHA: originSafe,
            ownerDeviceID: ownerDeviceID(), ownerGeneration: ownerGeneration)
        if produced != nil {
            await announceHead(stream: .history, sessionID: nil, project: project.uuid)
        }
        let key = HydrangeaStreamKey(projectUUID: project.uuid, stream: .history, sessionID: nil)
        return await store.heads(projectUUID: project.uuid)[key]
    }

    /// Landing-site production of a **session-branch** history head (§17.4: a nested child's
    /// release also fences on its parent session's branch content). Same synchronous
    /// discipline as `produceBaseHistoryNow`.
    public func produceSessionHistoryNow(_ session: SessionInput) async -> HydrangeaHead? {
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
            originSafeSHA: originSafe, ownerDeviceID: ownerDeviceID(),
            ownerGeneration: ownerGeneration)
        if produced != nil {
            await announceHead(
                stream: .history, sessionID: session.sessionID, project: session.project.uuid)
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
        let device = ownerDeviceID()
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
            _ = try? await lockLedger.append(
                HydrangeaLockEvent(kind: .authorityChanged, deviceID: device),
                project: ref, ownerDeviceID: device, generation: 1)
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
        _ = try? await lockLedger.append(
            HydrangeaLockEvent(kind: .authorityChanged, deviceID: device),
            project: ref, ownerDeviceID: device, generation: generation)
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

    private func announceHead(stream: HydrangeaStreamKind, sessionID: String?, project: UUID) async {
        let key = HydrangeaStreamKey(projectUUID: project, stream: stream, sessionID: sessionID)
        guard let head = await store.heads(projectUUID: project)[key] else { return }
        onHeadAdvanced?(head)
    }

    // MARK: - Replication (mesh-up wiring; §8.2)

    /// Bind the sync coordinator to live peer transport (called when the peer client starts;
    /// torn down with it). Idempotent per activation.
    public func activateReplication(transport: HydrangeaSyncCoordinator.PeerTransport) {
        coordinator = HydrangeaSyncCoordinator(
            store: store, keyProvider: { [custody] in custody.key(for: $0) },
            transport: transport)
    }

    public func deactivateReplication() {
        coordinator = nil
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

    // MARK: - Viewer snapshot (§12 — read-only)

    /// Assemble ``HydrangeaStoreSnapshot`` for `peers` (the mesh members that can hold Copies).
    public func storeSnapshot(peers: [String]) async -> HydrangeaStoreSnapshot {
        var projects: [HydrangeaStoreSnapshot.ProjectHoldings] = []
        var localHeads: [HydrangeaStreamKey: HydrangeaHead] = [:]
        for uuid in await store.knownProjects() {
            let heads = await store.heads(projectUUID: uuid)
            localHeads.merge(heads) { a, _ in a }
            projects.append(HydrangeaStoreSnapshot.ProjectHoldings(
                uuid: uuid,
                usage: await store.usage(project: uuid),
                heads: heads.values.sorted {
                    ($0.key.stream.rawValue, $0.key.sessionID ?? "")
                        < ($1.key.stream.rawValue, $1.key.sessionID ?? "")
                }))
        }

        let gossip = await coordinator?.peerHeadState() ?? [:]
        let peerRows = peers.map { deviceID -> HydrangeaStoreSnapshot.PeerHoldings in
            let theirs = gossip[deviceID]
            var caughtUp = 0
            for (key, ours) in localHeads
            where HydrangeaStoreSnapshot.isAtOrPast(theirs?[key], ours) { caughtUp += 1 }
            return HydrangeaStoreSnapshot.PeerHoldings(
                deviceID: deviceID, reported: theirs != nil, caughtUp: caughtUp,
                behind: localHeads.count - caughtUp)
        }

        return HydrangeaStoreSnapshot(
            projects: projects.sorted { $0.uuid.uuidString < $1.uuid.uuidString },
            blocked: enrollment.compactMap { uuid, state in
                guard case .blocked(let reason) = state else { return nil }
                return HydrangeaStoreSnapshot.BlockedProject(uuid: uuid, reason: reason)
            }.sorted { $0.uuid.uuidString < $1.uuid.uuidString },
            peers: peerRows.sorted { $0.deviceID < $1.deviceID })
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
public struct HydrangeaStoreSnapshot: Codable, Sendable, Equatable {
    /// One project's holdings on this member.
    public struct ProjectHoldings: Codable, Sendable, Equatable, Identifiable {
        public let uuid: UUID
        public let usage: HydrangeaStoreUsage
        /// This member's head per stream, ordered by stream then session for stable rows.
        public let heads: [HydrangeaHead]

        public init(uuid: UUID, usage: HydrangeaStoreUsage, heads: [HydrangeaHead]) {
            self.uuid = uuid
            self.usage = usage
            self.heads = heads
        }

        /// Set when this member holds the chain but not the project key (§4.3): it can mirror,
        /// not restore. Surfaced rather than silently shown as healthy.
        public var keyMissing: Bool { heads.contains(where: \.keyMissing) }
        public var id: UUID { uuid }

        private enum CodingKeys: String, CodingKey { case uuid, usage, heads }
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

    public init(
        projects: [ProjectHoldings], blocked: [BlockedProject], peers: [PeerHoldings]
    ) {
        self.projects = projects
        self.blocked = blocked
        self.peers = peers
    }

    private enum CodingKeys: String, CodingKey { case projects, blocked, peers }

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
