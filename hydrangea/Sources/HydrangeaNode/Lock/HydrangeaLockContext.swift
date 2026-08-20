import Foundation
import HydrangeaProtocol

/// One project's lock-relevant context: the project facts the node needs to key a domain, resolve
/// a ledger's owning project and build a fence root map, plus every session this host knows in
/// that project. Codable + Sendable, no live objects (the facade carries data, never model).
///
/// The batch these belong to is **complete with respect to the host's live session controllers**,
/// not with respect to its projects. That completeness is the authorization: the node answers a
/// peer's acquire by testing whether the named session id is *absent* from the batch
/// (`HYDRANGEA_SHARDING` §17.5 anti-laundering refusal), so a session the batch omits is a session
/// a peer can acquire — and then release — under a locally-live id. Any future edit that derives
/// the batch only from the project list reintroduces that bypass.
public struct HydrangeaLockContext: Codable, Sendable, Equatable {
    /// nil for the single **unattached** context: live sessions this host owns that belong to no
    /// listed project — ephemeral / out-of-project chats above all (they have no project row and
    /// never enter the app's project list, yet run the full agent and therefore hold a live
    /// controller), plus any controller whose project row is missing or not yet reconciled. They
    /// carry no project facts, contribute NO fence root and NO ledger-project candidate, and exist
    /// solely so the §17.5 locality predicate is complete over live controllers. Encoded as an
    /// absent key, so canonical JSON for the common case is unchanged.
    public let project: HydrangeaLockProjectContext?
    /// Every session this host knows in this project. A session id absent from **every** context's
    /// `sessions` — including the unattached one — is not local to this host (§17.5 acquire
    /// refusal 1).
    public let sessions: [HydrangeaLockSessionContext]
    public let formatVersion: Int

    public init(
        project: HydrangeaLockProjectContext?,
        sessions: [HydrangeaLockSessionContext],
        formatVersion: Int = HydrangeaFormat.version
    ) {
        self.project = project
        self.sessions = sessions
        self.formatVersion = formatVersion
    }
}

/// The project half of a lock context — the three values a `HydrangeaService.ProjectInput` carries,
/// plus the two facts lock policy keys on.
public struct HydrangeaLockProjectContext: Codable, Sendable, Equatable {
    /// The same identity `HydrangeaService.ProjectInput.uuid` carries, including the legacy-id
    /// derivation, so a context and a project input for one project agree by construction.
    public let uuid: UUID
    public let rootPath: String
    public let defaultBranch: String
    /// Locking is Nucleic-Control-only: `false` ⇒ no domain, no ledger, no authority — but the
    /// project still contributes a fence root path, so it is still listed.
    public let isNucleicControlled: Bool
    /// The nvrsion shared-trunk checkout, when this project has one. A session whose `worktreePath`
    /// equals this is an nvrsion trunk session.
    public let resolvedTrunkPath: String?

    public init(
        uuid: UUID,
        rootPath: String,
        defaultBranch: String,
        isNucleicControlled: Bool,
        resolvedTrunkPath: String?
    ) {
        self.uuid = uuid
        self.rootPath = rootPath
        self.defaultBranch = defaultBranch
        self.isNucleicControlled = isNucleicControlled
        self.resolvedTrunkPath = resolvedTrunkPath
    }
}

/// One session's lock-relevant facts, as the host resolved them.
public struct HydrangeaLockSessionContext: Codable, Sendable, Equatable {
    /// Which term of the LOCKING §2 precedence chain produced `domainRef`. Carried so a portable
    /// test can pin invariant 2 (the domain is the **root** ref) without an app; the node never
    /// branches on it.
    public enum DomainOrigin: String, Codable, Sendable {
        case rootRef
        case parentRef
        case projectDefaultBranch
    }

    /// `liveController` ⇔ this host has a live session controller for the id — nothing weaker.
    /// This is the exact predicate the §17.5 anti-laundering acquire refusal uses; widening it
    /// (e.g. to "the app knows this session") would change behaviour.
    public enum Liveness: String, Codable, Sendable {
        case liveController
        case dormant
    }

    public let sessionID: String
    public let liveness: Liveness
    public let worktreePath: String?
    public let branch: String?
    public let parentRef: String?
    public let rootRef: String?
    /// Resolved host-side by the single existing domain helper — `rootRef ?? parentRef ??
    /// project.defaultBranch`, nil when the project is not Nucleic Control. Shipped **resolved** so
    /// the precedence chain has exactly one implementation: a second copy in the node tree is a
    /// drift hazard, and LOCKING §4's `// value = parent branch ref` sketch is the wrong one to
    /// copy (invariant 2 says the root ref; the parent ref is the *release target*).
    public let domainRef: String?
    public let domainOrigin: DomainOrigin?
    /// NVRSION §3.2: no per-session worktree, so re-ground is a trunk-move check, not a merge.
    public let isNvrsionTrunkSession: Bool
    /// The LOCKING §11 holder of record when it is not this session: the supervising chat, already
    /// folded host-side (a live Orchestra worker under an active supervisor with a live
    /// controller), else nil — meaning this session is its own holder. The fold is deliberately
    /// host-side: replicating its three conditions node-side is drift, and §5.7 requires supervisor
    /// ownership be resolvable from data without calling back into the app.
    public let lockOwnerSessionID: String?

    public let formatVersion: Int

    public init(
        sessionID: String,
        liveness: Liveness,
        worktreePath: String?,
        branch: String?,
        parentRef: String?,
        rootRef: String?,
        domainRef: String?,
        domainOrigin: DomainOrigin?,
        isNvrsionTrunkSession: Bool,
        lockOwnerSessionID: String?,
        formatVersion: Int = HydrangeaFormat.version
    ) {
        self.sessionID = sessionID
        self.liveness = liveness
        self.worktreePath = worktreePath
        self.branch = branch
        self.parentRef = parentRef
        self.rootRef = rootRef
        self.domainRef = domainRef
        self.domainOrigin = domainOrigin
        self.isNvrsionTrunkSession = isNvrsionTrunkSession
        self.lockOwnerSessionID = lockOwnerSessionID
        self.formatVersion = formatVersion
    }
}

/// Update-on-grant work for the host to perform before node-granted locks are used (LOCKING §4.5).
public struct HydrangeaLockPreparationBatch: Codable, Sendable, Equatable {
    public struct Item: Codable, Sendable, Equatable {
        /// The session whose worktree is updated — the HOLDER of record. For an Orchestra worker
        /// this is already the supervisor (the host folds it when arbitrating; the node passes
        /// through whatever the engine granted).
        public let sessionID: String
        public let domainRef: String
        /// The files this grant covers — update-on-grant is scoped to them (§4.5).
        public let paths: [String]

        public init(sessionID: String, domainRef: String, paths: [String]) {
            self.sessionID = sessionID
            self.domainRef = domainRef
            self.paths = paths
        }
    }

    public let items: [Item]
    public let formatVersion: Int

    public init(items: [Item], formatVersion: Int = HydrangeaFormat.version) {
        self.items = items
        self.formatVersion = formatVersion
    }
}

/// Per-worktree outcomes for a `HydrangeaLockPreparationBatch`. Per-item outcome is mandatory, not
/// stylistic: one worktree that fails to re-ground must hold only *its own* grant.
public struct HydrangeaLockPreparationBatchResult: Codable, Sendable, Equatable {
    /// Mirrors the engine's update result one-for-one, plus `failed` — the case its three-case enum
    /// cannot express and a batch boundary needs (a host that could not run the merge at all).
    public enum Outcome: Codable, Sendable, Equatable {
        /// Up to date, or nothing relevant moved — the agent may proceed unchanged.
        case clean
        /// The parent moved a file this edit targets. `diff` may be empty when too large to inline.
        case changed(files: [String], diff: String)
        /// Merging the parent conflicted; the merge was rolled back, the worktree is unchanged, the
        /// lock is HELD and the session pauses (§4.5).
        case conflicted(files: [String])
        /// The host could not perform the preparation at all. Fail-closed: the node maps this to a
        /// conflict, never to `.clean`.
        case failed(reason: String)

        /// Ambiguity resolves toward held locks: `failed` > `conflicted` > `changed` > `clean`.
        var severity: Int {
            switch self {
            case .clean: return 0
            case .changed: return 1
            case .conflicted: return 2
            case .failed: return 3
            }
        }
    }

    public struct Item: Codable, Sendable, Equatable {
        public let sessionID: String
        public let outcome: Outcome

        public init(sessionID: String, outcome: Outcome) {
            self.sessionID = sessionID
            self.outcome = outcome
        }
    }

    public let items: [Item]
    public let formatVersion: Int

    public init(items: [Item], formatVersion: Int = HydrangeaFormat.version) {
        self.items = items
        self.formatVersion = formatVersion
    }

    /// The reason a session's outcome is missing from a result that named it. Frozen text: the
    /// node's grant path maps it to a conflict and the wording rides the engine's lock event.
    public static let missingOutcomeReason = "no outcome returned"

    /// Fail-closed lookup for the node's update-on-grant closure.
    ///
    /// - A session the result **omits** yields `.failed(reason: missingOutcomeReason)`, never
    ///   `.clean`: a truncated or reordered result cannot silently grant.
    /// - **Duplicate** items collapse to the most severe outcome rather than last-wins.
    ///
    /// The node maps `.failed` to a held-lock conflict at the engine boundary (the engine's update
    /// result type lives in core and deliberately does not cross this facade).
    public func outcome(for sessionID: String) -> Outcome {
        var resolved: Outcome?
        for item in items where item.sessionID == sessionID {
            if let current = resolved, current.severity >= item.outcome.severity { continue }
            resolved = item.outcome
        }
        return resolved ?? .failed(reason: Self.missingOutcomeReason)
    }
}
