import Foundation
import HydrangeaCore
import HydrangeaTransfer
import HydrangeaNode

/// A persisted, derived rollup of one session's transcript activity — the home
/// dashboard's message count and per-day histogram, cached so the dashboard never
/// has to re-scan transcripts (RUNTIME §4). Keyed by session; rebuildable at any time
/// from the transcript, so it's a pure cache. `lastSeq` is the transcript cursor the
/// rollup was computed at: when a session's live `lastSeq` advances past it the entry
/// is stale and gets recomputed.
public struct ActivityCacheEntry: Sendable, Equatable {
    public let lastSeq: UInt64
    /// The session's revert epoch the rollup was computed at (`Session.revertEpoch`). A revert
    /// resets the seq counter, so a revert-then-regrow can land the transcript back on the exact
    /// `lastSeq` this entry was keyed to while its content — and so the rollup — changed; the
    /// epoch is what makes that case read as stale. 0 for entries that predate the field (they
    /// recompute once on the next dashboard load of an ever-reverted session).
    public let revertEpoch: UInt64
    /// Total user messages in the transcript.
    public let messageCount: Int
    /// User-message counts bucketed by start-of-day.
    public let activityByDay: [Date: Int]
    /// Total tokens used across the transcript (every turn's input + cache + output + reasoning;
    /// see `Usage.totalTokens`). Drives the dashboard's total-tokens metric.
    public let tokenCount: Int
    /// Tokens-used totals bucketed by start-of-day — the per-day series the activity grid shades
    /// by (falling back to `activityByDay` for days with no recorded usage) and the backing for a
    /// token time series. Empty for transcripts that predate usage capture.
    public let tokensByDay: [Date: Int]

    public init(
        lastSeq: UInt64, revertEpoch: UInt64 = 0, messageCount: Int, activityByDay: [Date: Int],
        tokenCount: Int = 0, tokensByDay: [Date: Int] = [:]
    ) {
        self.lastSeq = lastSeq
        self.revertEpoch = revertEpoch
        self.messageCount = messageCount
        self.activityByDay = activityByDay
        self.tokenCount = tokenCount
        self.tokensByDay = tokensByDay
    }
}

/// Which step of the Bash map→reduce a cached tool-summary row holds.
public enum ToolSummaryKind: String, Sendable, Codable {
    /// The merged headline for one Bash block, keyed by the block's first call's `toolCallID`.
    case block
    /// One command's gist (the map step), keyed by that command's own `toolCallID`.
    case gist
}

/// A persisted AI tool-call summary line — the on-device model's output for one Bash block or
/// one command, cached so reopening a chat shows the line it already generated instead of
/// paying for it again (or falling back to the deterministic heuristic). Pure cache:
/// rebuildable by re-running the model, dropped with its session.
///
/// Keyed by `toolCallID` rather than by content signature, because `Hasher` is seeded per
/// process — a signature computed in one app run means nothing in the next. A `toolCallID`
/// comes from the backend and is stable across runs and across Macs.
public struct ToolSummaryCacheEntry: Sendable, Equatable {
    public let toolCallID: String
    public let kind: ToolSummaryKind
    public let line: String
    /// Freshness cursor, `.block` rows only: the newline-joined ordered `toolCallID`s of the
    /// commands whose gists were merged into `line`. A block grows as its run appends, so a
    /// line cached from a shorter prefix must not be adopted for the longer block — comparing
    /// this against the block's current command list is what detects that. Empty for `.gist`
    /// rows (a gist is a pure function of its one command).
    public let inputs: String

    public init(toolCallID: String, kind: ToolSummaryKind, line: String, inputs: String = "") {
        self.toolCallID = toolCallID
        self.kind = kind
        self.line = line
        self.inputs = inputs
    }
}

/// The local project a foreign device's project namespace was materialized into.
///
/// A dispatch names the project by the *origin's* `ProjectID`. The destination may already have
/// that repository under a different local ID, or may have had to allocate one, so the mapping
/// has to be durable: without it a second dispatch from the same origin cannot tell "already
/// materialized here" from "never seen", and would either duplicate the checkout or adopt an
/// unrelated local row.
public struct HydrangeaMaterializedNamespaceBinding: Sendable, Codable, Equatable {
    public let localProjectID: ProjectID
    public let sourceProjectUUID: UUID
    public let sourceDeviceID: String
    public let createdAt: Date

    public init(
        localProjectID: ProjectID, sourceProjectUUID: UUID,
        sourceDeviceID: String, createdAt: Date
    ) {
        self.localProjectID = localProjectID
        self.sourceProjectUUID = sourceProjectUUID
        self.sourceDeviceID = sourceDeviceID
        self.createdAt = createdAt
    }
}

/// The durable journal of one project acquisition, keyed by `(sourceDeviceID,
/// acquisitionRequestID)`.
///
/// `payloadDigest` is immutable for the life of the key and covers every fact the request is
/// allowed to assert. A retry that arrives with the same key and a different digest is a
/// different request wearing an old name, and is rejected *before* any fetch, Git, filesystem,
/// project-cache, binding, or presence mutation — which is the whole reason the digest is stored
/// rather than recomputed and compared loosely.
public struct HydrangeaProjectAcquisitionRecord: Sendable, Codable, Equatable {
    public let sourceDeviceID: String
    public let acquisitionRequestID: String
    public let payloadDigest: String
    public let phase: HydrangeaAcquisitionJournalPhase
    /// Deterministic hidden directory this request owns. Cleanup may delete this path and
    /// nothing else — and only when `adoptedExistingProject` is false.
    public let stagingPath: String
    /// True when this request resolved to a project that already existed on this host, in which
    /// case `stagingPath` is that project's own root and belongs to the *user*, not the request.
    ///
    /// The decision has to be durable because it is made before any phase advances: an adopt row
    /// sits at `staging` for as long as the fetch takes and never reaches `renamed`, so a crash
    /// recovery that reads only the phase ladder cannot tell "half-built scratch directory" from
    /// "the user's project", and would delete the latter.
    public let adoptedExistingProject: Bool
    /// Reserved from `destinationReserved` onward; nil before.
    public let finalPath: String?
    /// Destination-local project ID, known from `destinationReserved` onward.
    public let localProjectID: ProjectID?
    /// The ID the origin knows the project by, which may differ from `localProjectID`.
    public let originProjectID: ProjectID
    public let sourceProjectUUID: UUID
    /// The exact pin this request was validated against.
    public let pin: HydrangeaMaterializationPin
    /// Set only in `registered`.
    public let terminalAcquisition: HydrangeaProjectAcquisition?
    /// Set only in `failed`.
    public let terminalError: String?
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        sourceDeviceID: String, acquisitionRequestID: String, payloadDigest: String,
        phase: HydrangeaAcquisitionJournalPhase, stagingPath: String,
        adoptedExistingProject: Bool = false, finalPath: String? = nil,
        localProjectID: ProjectID? = nil, originProjectID: ProjectID, sourceProjectUUID: UUID,
        pin: HydrangeaMaterializationPin, terminalAcquisition: HydrangeaProjectAcquisition? = nil,
        terminalError: String? = nil, createdAt: Date, updatedAt: Date
    ) {
        self.sourceDeviceID = sourceDeviceID
        self.acquisitionRequestID = acquisitionRequestID
        self.payloadDigest = payloadDigest
        self.phase = phase
        self.stagingPath = stagingPath
        self.adoptedExistingProject = adoptedExistingProject
        self.finalPath = finalPath
        self.localProjectID = localProjectID
        self.originProjectID = originProjectID
        self.sourceProjectUUID = sourceProjectUUID
        self.pin = pin
        self.terminalAcquisition = terminalAcquisition
        self.terminalError = terminalError
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// A destination's durable proof that it applied one exact writer-lane pair into one specific
/// object database.
///
/// The common Git directory is part of the record because the proof is about *objects*, not about
/// a project row: a project whose repository was replaced or re-pointed no longer holds what this
/// record claims, and comparing the recorded directory is how that is noticed. `verifiedAt` is
/// when the promised objects last passed a live probe — the record is evidence of a past check,
/// never a substitute for the next one.
public struct HydrangeaAppliedProjectPinRecord: Sendable, Codable, Equatable {
    public let localProjectID: ProjectID
    public let sourceProjectUUID: UUID
    /// The *origin* this host bound the namespace to (`pin.sourceDeviceID`), so that this marker
    /// and the namespace binding for the same materialization are keyed alike. It is deliberately
    /// not the content's writer lane — see `appliedPin`, which carries that separately.
    public let sourceDeviceID: String
    public let historyManifestID: String
    public let rootCheckoutManifestID: String
    /// The canonical pin this record proves.
    public let pin: HydrangeaMaterializationPin
    /// Absolute `--git-common-dir` of the project whose objects were verified.
    public let commonGitDirectory: String
    /// Every promised commit object, including the pinned head tip.
    public let promisedCommitSHAs: [String]
    /// The root checkout's worktree tree and, when present, its index tree.
    public let promisedTreeSHAs: [String]
    public let verifiedAt: Date

    public init(
        localProjectID: ProjectID, sourceProjectUUID: UUID, sourceDeviceID: String,
        historyManifestID: String, rootCheckoutManifestID: String,
        pin: HydrangeaMaterializationPin, commonGitDirectory: String,
        promisedCommitSHAs: [String], promisedTreeSHAs: [String], verifiedAt: Date
    ) {
        self.localProjectID = localProjectID
        self.sourceProjectUUID = sourceProjectUUID
        self.sourceDeviceID = sourceDeviceID
        self.historyManifestID = historyManifestID
        self.rootCheckoutManifestID = rootCheckoutManifestID
        self.pin = pin
        self.commonGitDirectory = commonGitDirectory
        self.promisedCommitSHAs = promisedCommitSHAs
        self.promisedTreeSHAs = promisedTreeSHAs
        self.verifiedAt = verifiedAt
    }

    /// The wire-facing proof this record backs.
    ///
    /// `writerDeviceID` is read from the stored pin's history lane, not from this record's
    /// `sourceDeviceID` key: a peer matches the proof against `pin.history.writerDeviceID` when it
    /// decides whether remote custody covers this content, so the field has to mean the lane the
    /// content was written on even once that stops being the origin that dispatched it.
    public var appliedPin: HydrangeaAppliedProjectPin {
        HydrangeaAppliedProjectPin(
            projectID: localProjectID, sourceProjectUUID: sourceProjectUUID,
            writerDeviceID: pin.history.writerDeviceID, historyManifestID: historyManifestID,
            rootCheckoutManifestID: rootCheckoutManifestID)
    }
}

/// Why a dispatched start was refused, and therefore whether the sender's *same* dispatch ID may
/// be presented again.
///
/// Without this every refusal was terminal, so a host that happened to have no durable runtime
/// yet, or that failed one storage write, poisoned `(sourceDeviceID, dispatchIntentID)` forever:
/// the sender's retry replayed the stored failure rather than re-attempting, and the only way
/// through was a new intent ID — which is exactly the key that must not change, because changing
/// it is how one dispatch becomes two sessions.
///
/// Terminal is the default everywhere, including for a refusal nobody classified: an unmarked
/// error must never provoke a retry loop.
public enum HydrangeaStartRefusalClass: String, Sendable, Codable, Equatable {
    /// This host's answer will not change: an identity conflict, a policy exclusion, a malformed
    /// or structurally impossible request. The stored receipt is the answer to every retry.
    case terminal
    /// This host couldn't answer *yet* — no durable runtime, a write that didn't land, a delivery
    /// already in flight. The receipt stays incomplete, so the same dispatch ID re-attempts.
    case transient

    /// The class a peer should read off a refusal's wire text.
    ///
    /// `WireChatStarted` is frozen at three fields, so the class rides the one field that already
    /// crosses, as the prefix `HydrangeaDispatchRefusalClass.transientPrefix`. That constant is the
    /// single definition of the marker, shared with the dispatching node (which re-attempts the same
    /// intent ID only for a reply carrying it) and twinned into the standalone Hydrangea package —
    /// so it is spelled here exactly once, by reference. Absence of the prefix means `.terminal`,
    /// which is what every peer built before the marker existed already assumed.
    public static func classify(wireError: String) -> HydrangeaStartRefusalClass {
        HydrangeaDispatchRefusalClass.isTransient(wireError) ? .transient : .terminal
    }

    /// `message` marked for the wire in this class.
    public func wireError(_ message: String) -> String {
        self == .transient ? HydrangeaDispatchRefusalClass.transientPrefix + message : message
    }
}

/// The durable receipt for one acknowledged dispatched start, keyed by `(sourceDeviceID,
/// dispatchIntentID)`.
///
/// Reserved *before* any side effect. A row with neither `sessionID` nor `terminalError` means the
/// receiver began and did not finish: it must reconcile that one side effect, not create a second
/// session. The in-memory recent-dispatch cache is an optimization over this row, never authority.
public struct HydrangeaDispatchStartReceipt: Sendable, Codable, Equatable {
    public let sourceDeviceID: String
    public let dispatchIntentID: String
    public let payloadDigest: String
    /// The one session this start produced, once it exists.
    public let sessionID: SessionID?
    public let terminalError: String?
    /// Why `terminalError` was refused, when one is recorded. Nil alongside a nil `terminalError`
    /// (nothing was refused) and nil on a row written before the class existed — both of which
    /// read as `.terminal`, the fail-closed answer.
    public let refusalClass: HydrangeaStartRefusalClass?
    public let createdAt: Date
    public let updatedAt: Date

    public init(
        sourceDeviceID: String, dispatchIntentID: String, payloadDigest: String,
        sessionID: SessionID? = nil, terminalError: String? = nil,
        refusalClass: HydrangeaStartRefusalClass? = nil,
        createdAt: Date, updatedAt: Date
    ) {
        self.sourceDeviceID = sourceDeviceID
        self.dispatchIntentID = dispatchIntentID
        self.payloadDigest = payloadDigest
        self.sessionID = sessionID
        self.terminalError = terminalError
        self.refusalClass = refusalClass
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// A receipt is complete once it carries an outcome the key will keep: a session, or a refusal
    /// this host will give again. A transiently refused row is *not* complete — it records an
    /// attempt that failed, and the same dispatch ID is free to re-attempt against it.
    public var isTerminal: Bool {
        if sessionID != nil { return true }
        guard terminalError != nil else { return false }
        return refusalClass != .transient
    }
}

/// A deleted chat whose Hydrangea streams this Mac still has to retire, written in the same
/// transaction as the row delete and cleared once the tombstone heads are down. The project is
/// carried whole because the project row may be gone too by the time the retire runs.
public struct HydrangeaPendingRetirement: Sendable, Equatable {
    public let sessionID: SessionID
    public let project: HydrangeaService.ProjectInput
    public let createdAt: Date

    public init(sessionID: SessionID, project: HydrangeaService.ProjectInput, createdAt: Date) {
        self.sessionID = sessionID
        self.project = project
        self.createdAt = createdAt
    }
}

/// Everything that must land in one transaction when a materialization is registered: the
/// compare-and-insert of the project row (absent for a strict match into an existing project),
/// the namespace binding, the applied-pin marker, and the journal's `registered` transition.
///
/// It is one value rather than four calls because a crash between any two of them leaves a
/// destination that is registered but unprovable, or provable but unregistered — and both states
/// have to fail closed rather than be repaired by guesswork.
public struct HydrangeaMaterializedRegistration: Sendable, Equatable {
    /// The project row to insert, or nil when registering into an existing strict match.
    public let project: Project?
    public let binding: HydrangeaMaterializedNamespaceBinding
    public let appliedPin: HydrangeaAppliedProjectPinRecord
    public let sourceDeviceID: String
    public let acquisitionRequestID: String
    public let acquisition: HydrangeaProjectAcquisition
    public let finalPath: String
    public let at: Date

    public init(
        project: Project?, binding: HydrangeaMaterializedNamespaceBinding,
        appliedPin: HydrangeaAppliedProjectPinRecord, sourceDeviceID: String,
        acquisitionRequestID: String, acquisition: HydrangeaProjectAcquisition,
        finalPath: String, at: Date
    ) {
        self.project = project
        self.binding = binding
        self.appliedPin = appliedPin
        self.sourceDeviceID = sourceDeviceID
        self.acquisitionRequestID = acquisitionRequestID
        self.acquisition = acquisition
        self.finalPath = finalPath
        self.at = at
    }
}

/// What a registration transaction actually did.
///
/// `insertedProject` alone cannot carry this: it is false for three unrelated reasons — an adopt
/// registration that had no project row to insert and committed everything else, a lost
/// project-ID race that committed nothing, and a journal row that was already terminal and so
/// committed nothing either. Reading the flag as "lost the race" made the fresh path delete the
/// directory it had just promoted on a request that had simply already finished. `disposition`
/// says which of the three happened; the flag says only whether a row was written.
public struct HydrangeaMaterializedRegistrationOutcome: Sendable, Equatable {
    /// Which of the three exits the transaction took.
    public enum Disposition: String, Sendable, Equatable {
        /// The transaction landed: journal `registered`, binding and applied marker written, and
        /// the project row inserted when the registration carried one.
        case registered
        /// Another writer owns that project ID. Nothing was committed, and the winner's row — not
        /// this call's promoted directory — is the answer.
        case projectIDTaken
        /// The journal row had already reached a terminal phase. Nothing was committed, and the
        /// stored result is the answer to this request.
        case journalTerminal
    }

    public let insertedProject: Bool
    public let record: HydrangeaProjectAcquisitionRecord
    public let disposition: Disposition

    public init(
        insertedProject: Bool, record: HydrangeaProjectAcquisitionRecord,
        disposition: Disposition = .registered
    ) {
        self.insertedProject = insertedProject
        self.record = record
        self.disposition = disposition
    }
}

/// Durable-idempotency failures. Both are terminal for the request that raised them: the caller
/// must not retry the same key with different content, and must not invent a new key to get past
/// a conflict.
public enum HydrangeaDurableRequestError: Error, Equatable, Sendable {
    /// The key exists with a different immutable payload digest.
    case digestConflict(key: String, stored: String, offered: String)
    /// The journal row named by an advance/finish does not exist.
    case unknownAcquisition(sourceDeviceID: String, acquisitionRequestID: String)
    /// The receipt row named by a finish does not exist.
    case unknownStartReceipt(sourceDeviceID: String, dispatchIntentID: String)
    /// A journal phase transition that is not monotonic, or leaves a terminal phase.
    case nonMonotonicPhase(from: HydrangeaAcquisitionJournalPhase, to: HydrangeaAcquisitionJournalPhase)
}

/// The metadata persistence surface (RUNTIME §4) — the public API of Nucleic's **Hydrangea**
/// layer, the data layer. Event bodies stay in the JSONL transcript; this stores only what must
/// be *queried* — session lists, status, resume pointers, the live approval queue, and the
/// derived dashboard activity cache. Together with the append-only transcripts and the
/// `SessionHydrangeaCopy` replica, this is the durable "Copy" of a user's work that the
/// Hydrangea (network) layer syncs and the Control layer runs against.
///
/// SessionController depends on this protocol, not on GRDB directly, so the event
/// pipeline stays storage-agnostic and tests can use an in-memory fake.
public struct ProjectKeyStoreAuthorityBinding: Equatable, Sendable {
    public enum State: String, Equatable, Sendable {
        case active
        case retired
    }

    public let canonicalRoot: String
    public let authorityID: UUID
    public let epoch: UInt64
    public let state: State

    public init(canonicalRoot: String, authorityID: UUID, epoch: UInt64, state: State) {
        self.canonicalRoot = canonicalRoot
        self.authorityID = authorityID
        self.epoch = epoch
        self.state = state
    }
}

public struct ProjectKeyStoreAuthorityRelocation: Equatable, Sendable {
    public let sourceBefore: ProjectKeyStoreAuthorityBinding
    public let destinationBefore: ProjectKeyStoreAuthorityBinding?
    public let sourceAfter: ProjectKeyStoreAuthorityBinding
    public let destinationAfter: ProjectKeyStoreAuthorityBinding

    public init(
        sourceBefore: ProjectKeyStoreAuthorityBinding,
        destinationBefore: ProjectKeyStoreAuthorityBinding?,
        sourceAfter: ProjectKeyStoreAuthorityBinding,
        destinationAfter: ProjectKeyStoreAuthorityBinding
    ) {
        self.sourceBefore = sourceBefore
        self.destinationBefore = destinationBefore
        self.sourceAfter = sourceAfter
        self.destinationAfter = destinationAfter
    }
}

public enum ProjectKeyTombstoneRetryPersistenceError: Error, Sendable, Equatable {
    case malformedState
    case unexpectedKind(String)
    case verificationFailed
}

public protocol ProjectKeyStoreAuthorityPersistence: Sendable {
    func projectKeyStoreAuthorityBindings() async throws
        -> [ProjectKeyStoreAuthorityBinding]
    func initializeProjectKeyStoreAuthority(
        canonicalRoot: String, authorityID: UUID
    ) async throws -> ProjectKeyStoreAuthorityBinding
    func reactivateProjectKeyStoreAuthorityAfterVerifiedPurge(
        canonicalRoot: String, authorityID: UUID
    ) async throws -> ProjectKeyStoreAuthorityBinding
    func relocateProjectKeyStoreAuthority(
        sourceCanonicalRoot: String, sourceAuthorityID: UUID,
        destinationCanonicalRoot: String, destinationAuthorityID: UUID
    ) async throws -> ProjectKeyStoreAuthorityRelocation
    func rollbackProjectKeyStoreAuthorityRelocation(
        _ relocation: ProjectKeyStoreAuthorityRelocation
    ) async throws
}

/// Round 6h (review Z, Z6g-16; H3-D165): what `SessionMetadataStore.setProjectLocation` did with a project's row.
public enum ProjectLocationUpdate: Sendable, Equatable {
    /// The row named one of the expected (old) places and now names the new one.
    case changed
    /// There is no row for the project (it was removed).
    case rowMissing
    /// The row names this place, none of the expected ones: it was left as it is.
    case rowElsewhere(String)
}

public protocol SessionMetadataStore:
    HydrangeaTransferPersistence, ProjectKeyStoreAuthorityPersistence,
    HydrangeaResuscitationCandidatePersistence, Sendable
{
    func saveProject(_ project: Project) async throws
    /// H3 round 6d (delta review 9 F5): stores `sandbox` as the project's sandbox value only when the row still has none,
    /// touching no other column; true when a row changed. Defaulted (read, then a whole-row save) for test doubles.
    func storeProjectSandboxIfUnset(id: ProjectID, sandbox: ProjectSandbox) async throws -> Bool
    /// H3 round 6e (review C-3): saves the whole row like `saveProject`, except that a nil sandbox value never replaces
    /// one the row already holds (a stored sandbox value is never removed by a save of a user's edit). Returns the project
    /// as stored. Defaulted (read, then a whole-row save; not atomic) for test doubles.
    func saveProjectKeepingSandbox(_ project: Project) async throws -> Project
    /// Round 6g (review RD, RD6f-5; H3-D144): writes only the project's `rootPath` and `worktreeBase` (nil writes none),
    /// whatever else the row holds now. A move sets its new location again with it when a whole-row save that raced the
    /// move put the old one back.
    /// Round 6h (review Z, Z6g-16; H3-D165): only where the row still names one of `expectedRoots` (the old place, by
    /// bytes), and the worktree base only where it is still `previousWorktreeBase` (by bytes; nil matches only none); a row
    /// that names a third place, or a base changed meanwhile, is never overwritten. `.changed` when the row was written,
    /// `.rowMissing` when there is no row, `.rowElsewhere(<its root>)` when it names another place now (which may be
    /// `rootPath` itself). Defaulted (read, compare, then a whole-row save; NOT atomic) for test doubles only: the one
    /// production store, `GRDBMetadataStore`, implements it as one conditional `UPDATE`.
    func setProjectLocation(
        id: ProjectID, expectedRoots: [String], rootPath: String, worktreeBase: String?, previousWorktreeBase: String?
    ) async throws -> ProjectLocationUpdate
    func loadProjects() async throws -> [Project]
    func deleteProject(id: ProjectID) async throws

    /// Nucleic-owned MCP servers and user choices applied to imported MCP entries.
    func saveMCPServer(_ server: MCPServerConfig) async throws
    func loadMCPServers() async throws -> [MCPServerConfig]
    func deleteMCPServer(id: String) async throws
    func saveMCPServerOverride(_ override: MCPServerOverride) async throws
    func loadMCPServerOverrides() async throws -> [MCPServerOverride]
    func deleteMCPServerOverride(serverID: String) async throws

    /// Insert-or-update a session row (the SessionController calls this as metadata
    /// changes — status transitions, lastSeq, diffstat).
    func saveSession(_ session: Session) async throws
    func loadSession(id: SessionID) async throws -> Session?
    func loadSessions(projectID: ProjectID) async throws -> [Session]
    /// Every session across all projects in one query — the launch/dashboard fast path,
    /// so the sidebar and dashboard load without a per-project round-trip.
    func loadAllSessions() async throws -> [Session]
    /// Every stored session whose backend id this build does not know, newest first: the rows the
    /// loaders skip and keep as stored (A2 P10), which the store surfaces as not installed.
    /// Defaulted to none, for a store that never keeps such a row.
    func loadUnavailableBackendSessions() async throws -> [GRDBMetadataStore.UnavailableBackendSession]
    /// Rewrite the transcript paths of rows stranded by a Chat Storage move, each as a
    /// compare-and-set against the values it was planned from, all in one transaction; a row
    /// changed by anyone in between is left alone. Returns how many rows changed. Defaulted to a
    /// no-op (0) for a store that keeps no transcript paths.
    func rebaseSessionTranscriptPaths(
        _ rebases: [SessionTranscriptPathRepair.Rebase]
    ) async throws -> Int
    /// The rows the launch path repair has to look at: a non-empty stored transcript path that
    /// does not lie under `sessionsRoot` (byte-exact prefix ranges, for the root's spelling and
    /// its Darwin `/private` spelling), not a "Moved to" tombstone, and naming a backend this build
    /// knows. Only the planner's columns, no `Session` decode: the ordinary launch gets no rows.
    /// Defaulted to none, for a store that keeps no transcript paths.
    func loadSessionTranscriptPathRepairCandidates(
        outside sessionsRoot: URL
    ) async throws -> [SessionTranscriptPathRepair.Row]
    func deleteSession(id: SessionID) async throws
    /// Delete a session row and, in the same transaction, record that its Hydrangea streams are
    /// still to be retired — so a crash, quit or skipped retire between the two can't leave the
    /// chat's chains rooted with no row left to find them from. `retiring` nil deletes only.
    func deleteSession(id: SessionID, retiring: HydrangeaPendingRetirement?) async throws
    /// Chats deleted here whose Hydrangea streams are not yet retired, oldest first.
    func pendingHydrangeaRetirements() async throws -> [HydrangeaPendingRetirement]
    func clearHydrangeaRetirement(sessionID: SessionID) async throws

    /// Complete legacy attribution column, including rows whose origin is null. These are the
    /// only mutation methods allowed to write `covalence_origin_device_id`; ordinary session
    /// saves deliberately omit that column.
    func hydrangeaSessionAttributions() async throws -> [HydrangeaLegacySessionAttribution]
    func upsertHydrangeaSessionAttribution(
        _ attribution: HydrangeaLegacySessionAttribution
    ) async throws
    func deleteHydrangeaSessionAttribution(sessionID: String) async throws

    /// The full dashboard activity cache, keyed by session id.
    func loadActivityCache() async throws -> [SessionID: ActivityCacheEntry]
    /// Insert-or-update one session's cached activity rollup.
    func saveActivityCache(_ sessionID: SessionID, _ entry: ActivityCacheEntry) async throws

    /// Every cached AI tool-summary line for one session (both merged block lines and the
    /// per-command gists behind them), read once when the chat is opened.
    func loadToolSummaries(sessionID: SessionID) async throws -> [ToolSummaryCacheEntry]
    /// Insert-or-update cached tool-summary lines for one session, as the model produces them.
    func saveToolSummaries(_ entries: [ToolSummaryCacheEntry], sessionID: SessionID) async throws

    /// Record an approval as pending (resolved_at IS NULL).
    func saveApproval(_ request: ApprovalRequest) async throws
    /// Mark an approval resolved with the winning decision.
    func resolveApproval(_ resolved: ApprovalResolved) async throws
    func pendingApprovals(sessionID: SessionID) async throws -> [ApprovalRequest]
    /// Every unresolved approval, grouped by session. This is the launch fast path: recovery can
    /// identify the handful of sessions that need controllers without issuing one query per row
    /// or decoding any transcript.
    func loadPendingApprovals() async throws -> [SessionID: [ApprovalRequest]]

    /// Insert-or-update a captured idea (the home "to-do" inbox).
    func saveTodo(_ todo: Todo) async throws
    /// All todos, most-recently-updated first.
    func loadTodos() async throws -> [Todo]
    func deleteTodo(id: TodoID) async throws

    // MARK: - Session transfer (mesh P5)

    /// Claim the transfer lock for a session. Throws `SessionTransferConflict` if that session
    /// already has an active transfer (the UNIQUE-while-active guard).
    func beginTransfer(_ lock: SessionTransferLock) async throws
    /// Advance a transfer's durable state (idempotent by `transferID`).
    func updateTransferState(transferID: String, to state: SessionTransferState, at: Date) async throws
    /// Remove a completed/abandoned transfer's lock row.
    func clearTransfer(transferID: String) async throws
    func transfer(transferID: String) async throws -> SessionTransferLock?
    /// The active transfer for a session, if any (reconcile/sweep visibility).
    func activeTransfer(sessionID: SessionID) async throws -> SessionTransferLock?
    /// Every active transfer — the relaunch-recovery scan.
    func allActiveTransfers() async throws -> [SessionTransferLock]

    /// Pure persisted facts needed to finish a tombstoned source after relaunch. Returns nil for
    /// every non-outbound/non-tombstoned row or when the archived source facts are incomplete.
    func sourceRecoveryFacts(transferID: String) async throws -> TransferSourceRecoveryFacts?

    /// Tombstone a moved session (source side) in one write: `archived = true` + `archived_at`
    /// + the moved-to columns. Reuses the existing archived read/sweep path.
    func tombstoneSession(id: SessionID, movedToDeviceID: String, at: Date) async throws

    /// The session owner fence's stamp (AGENT_RESUSCITATION §4.3), `nil` without a row. The store
    /// keeps a NULL owner for "this host", so the caller supplies the device ID it resolves to.
    func sessionOwnership(id: SessionID, localDeviceID: String) async throws -> SessionOwnership?

    /// Compare-and-set: stores `claim` only if it outranks the stored stamp, and returns the stamp
    /// stored afterwards (`nil` without a row). A claim that takes the session from this host
    /// tombstones it as moved to the claim's owner in the same write.
    func claimSession(
        id: SessionID, _ claim: SessionOwnership, localDeviceID: String, at: Date
    ) async throws -> SessionOwnership?

    /// Every session row's fence generation, so summaries can carry the stamp without a read each.
    func sessionOwnerGenerations() async throws -> [SessionID: UInt64]

    /// Every session another device owns (a fence claim or a "Moved to" tombstone), mapped to
    /// that device. Needs no local device ID: this host's own ownership is always stored as NULL.
    func sessionsOwnedElsewhere() async throws -> [SessionID: String]

    /// DTO-only source edge: tombstone the session and advance its transfer row to `.tombstoned`
    /// in the same database writer transaction.
    func tombstoneSource(_ request: TransferSourceTombstoneRequest) async throws

    /// Activate a staged transferred session (destination side) atomically: insert the session
    /// row AND advance the transfer lock to `.activated`, in one transaction. Idempotent — a
    /// re-commit of an already-activated transfer is a no-op that still reports success. A row
    /// that is this Mac's own "Moved to" tombstone (the session returning) is replaced.
    func activateTransferredSession(_ session: Session, transferID: String) async throws

    /// DTO-only destination edge: map and insert the staged session and advance its transfer row
    /// to `.activated` in the same database writer transaction.
    func activateDestination(_ activation: TransferDestinationActivation) async throws

    // MARK: - Hydrangea project materialization (slice 3)

    /// Independent restart obligation for a project-key deletion whose physical cleanup has not
    /// yet been verified. This lives in the metadata database rather than custody's control
    /// directory so one filesystem failure cannot erase both reasons to keep admission closed.
    /// The backing state is a strict singleton: missing, duplicate, or malformed rows throw, and
    /// callers must keep startup custody/admission latched on any read or write failure.
    func projectKeyMaterialCleanupPending() async throws -> Bool
    func setProjectKeyMaterialCleanupPending(_ pending: Bool) async throws
    func pendingProjectKeyCredentialTombstone() async throws -> CredentialTombstone?
    func setPendingProjectKeyCredentialTombstone(
        _ tombstone: CredentialTombstone?
    ) async throws
    /// The root-keyed boot-volume mirror of `control/store-authority`. Every binding carries an
    /// epoch and an explicit active/retired state. At most one root is active; selecting a retired
    /// or unknown root cannot make it active except after a verified whole-store purge.

    /// Insert a project row, or report that the ID was already taken. Never updates any existing
    /// column — which is the entire difference from `saveProject`, whose upsert would silently
    /// overwrite a local project's name, root path, sandbox, and nvrsion settings with an origin
    /// device's copy of them.
    func insertProjectIfAbsent(_ project: Project) async throws -> Bool

    /// The acquisition journal row for one request key, or nil if the request is new here.
    func hydrangeaAcquisition(
        sourceDeviceID: String, acquisitionRequestID: String
    ) async throws -> HydrangeaProjectAcquisitionRecord?
    /// Every acquisition whose phase is not terminal — the boot-recovery scan.
    func unfinishedHydrangeaAcquisitions() async throws -> [HydrangeaProjectAcquisitionRecord]
    /// Compare-and-insert the journal row. Returns the stored row when the key already exists
    /// (so a retry reads its own history); throws `digestConflict` when the stored digest differs.
    func reserveHydrangeaAcquisition(
        _ record: HydrangeaProjectAcquisitionRecord
    ) async throws -> HydrangeaProjectAcquisitionRecord
    /// Move the journal forward. Rejects non-monotonic transitions and any move out of a terminal
    /// phase; the optional fields are recorded only when supplied, so an advance never erases a
    /// path or ID an earlier phase reserved.
    func advanceHydrangeaAcquisition(
        sourceDeviceID: String, acquisitionRequestID: String,
        to phase: HydrangeaAcquisitionJournalPhase, stagingPath: String?, finalPath: String?,
        localProjectID: ProjectID?, at: Date
    ) async throws -> HydrangeaProjectAcquisitionRecord
    /// Commit the journal's terminal phase: `registered` with an acquisition, or `failed` with an
    /// error. Idempotent — re-finishing an already-terminal row returns the stored result.
    func finishHydrangeaAcquisition(
        sourceDeviceID: String, acquisitionRequestID: String,
        acquisition: HydrangeaProjectAcquisition?, localProjectID: ProjectID?,
        finalPath: String?, terminalError: String?, at: Date
    ) async throws -> HydrangeaProjectAcquisitionRecord
    /// The compare-and-insert registration transaction (§5.2): project insert, binding insert,
    /// applied-marker insert, and the journal's `registered` transition, all or nothing.
    func registerMaterializedProject(
        _ registration: HydrangeaMaterializedRegistration
    ) async throws -> HydrangeaMaterializedRegistrationOutcome

    /// The start receipt for one dispatch-intent key, or nil if this start is new here.
    func hydrangeaStartReceipt(
        sourceDeviceID: String, dispatchIntentID: String
    ) async throws -> HydrangeaDispatchStartReceipt?
    /// Compare-and-insert the receipt before any side effect. Returns the stored receipt when the
    /// key exists; throws `digestConflict` when the stored digest differs.
    func reserveHydrangeaStartReceipt(
        _ receipt: HydrangeaDispatchStartReceipt
    ) async throws -> HydrangeaDispatchStartReceipt
    /// Commit the receipt's one outcome. Idempotent against a *terminal* row — a second finish
    /// returns the stored result rather than replacing it, so a reconciled retry can never relabel
    /// a started session. A transiently refused row is not terminal, so the re-attempt it invites
    /// does overwrite it; that is the whole point of the class.
    func finishHydrangeaStartReceipt(
        sourceDeviceID: String, dispatchIntentID: String,
        sessionID: SessionID?, terminalError: String?,
        refusalClass: HydrangeaStartRefusalClass?, at: Date
    ) async throws -> HydrangeaDispatchStartReceipt

    func hydrangeaNamespaceBindings() async throws -> [HydrangeaMaterializedNamespaceBinding]
    func upsertHydrangeaNamespaceBinding(
        _ binding: HydrangeaMaterializedNamespaceBinding
    ) async throws
    func deleteHydrangeaNamespaceBinding(
        localProjectID: ProjectID, sourceProjectUUID: UUID, sourceDeviceID: String
    ) async throws

    func hydrangeaAppliedProjectPins() async throws -> [HydrangeaAppliedProjectPinRecord]
    func upsertHydrangeaAppliedProjectPin(_ record: HydrangeaAppliedProjectPinRecord) async throws
    func deleteHydrangeaAppliedProjectPin(
        localProjectID: ProjectID, sourceProjectUUID: UUID, sourceDeviceID: String,
        historyManifestID: String, rootCheckoutManifestID: String
    ) async throws

    // MARK: - The origin pin (H3 landing 1b)

    /// The pins of one project (at most one per remote name). Defaulted (empty) for test doubles.
    func remotePins(projectID: ProjectID) async throws -> [HostGitOriginPin]
    /// Every project's pins. Defaulted (empty) for test doubles.
    func allRemotePins() async throws -> [HostGitOriginPin]
    /// Upserts by (project, name); a `push-and-fetch` save first removes the project's other `push-and-fetch` row, in
    /// one transaction. Defaulted (no-op) for test doubles.
    func saveRemotePin(_ pin: HostGitOriginPin) async throws
    /// Removes every pin of the project. Defaulted (no-op) for test doubles.
    func deleteRemotePins(projectID: ProjectID) async throws
}

extension SessionMetadataStore {
    /// H3 round 6d: a store without a conditional column update reads the row and saves it whole when its sandbox value
    /// is still nil (not atomic; `GRDBMetadataStore` implements it as one conditional `UPDATE`).
    public func storeProjectSandboxIfUnset(id: ProjectID, sandbox: ProjectSandbox) async throws -> Bool {
        guard var project = try await loadProjects().first(where: { $0.id == id }), project.sandbox == nil else {
            return false
        }
        project.sandbox = sandbox
        try await saveProject(project)
        return true
    }

    /// H3 round 6e: a store without a transaction of its own reads the row, keeps its sandbox value when `project` has
    /// none, and saves the row whole (not atomic; `GRDBMetadataStore` does it in one write transaction).
    public func saveProjectKeepingSandbox(_ project: Project) async throws -> Project {
        var stored = project
        if stored.sandbox == nil,
           let existing = try await loadProjects().first(where: { $0.id == project.id })?.sandbox
        {
            stored.sandbox = existing
        }
        try await saveProject(stored)
        return stored
    }

    /// Round 6g: a store without a column update of its own reads the row, sets the two location fields and saves the
    /// row whole (not atomic; `GRDBMetadataStore` writes the two columns in one `UPDATE`).
    /// Round 6h (Z6g-16): the same outcomes as the GRDB statement, by load, compare (by bytes) and a whole-row save. NOT
    /// atomic: for test doubles only (`GRDBMetadataStore`, the only conformer in the app, implements the requirement).
    public func setProjectLocation(
        id: ProjectID, expectedRoots: [String], rootPath: String, worktreeBase: String?, previousWorktreeBase: String?
    ) async throws -> ProjectLocationUpdate {
        guard var project = try await loadProjects().first(where: { $0.id == id }) else { return .rowMissing }
        guard expectedRoots.contains(where: { HostPathBytes.same($0, project.rootPath) }) else {
            return .rowElsewhere(project.rootPath)
        }
        project.rootPath = rootPath
        // As SQL's `IS`: nil equals only nil.
        if HostPathBytes.same(project.worktreeBase, previousWorktreeBase) {
            project.worktreeBase = worktreeBase
        }
        try await saveProject(project)
        return .changed
    }

    /// A store that never keeps a row naming an unknown backend id has none to report.
    public func loadUnavailableBackendSessions() async throws
        -> [GRDBMetadataStore.UnavailableBackendSession]
    {
        []
    }

    /// A store that keeps no transcript paths has nothing to rebase.
    public func rebaseSessionTranscriptPaths(
        _ rebases: [SessionTranscriptPathRepair.Rebase]
    ) async throws -> Int {
        0
    }

    /// A store that keeps no transcript paths has no row to repair.
    public func loadSessionTranscriptPathRepairCandidates(
        outside sessionsRoot: URL
    ) async throws -> [SessionTranscriptPathRepair.Row] {
        []
    }

    /// A store that keeps no pins has none to report (the origin pin, H3 landing 1b).
    public func remotePins(projectID: ProjectID) async throws -> [HostGitOriginPin] { [] }
    public func allRemotePins() async throws -> [HostGitOriginPin] { [] }
    public func saveRemotePin(_ pin: HostGitOriginPin) async throws {}
    public func deleteRemotePins(projectID: ProjectID) async throws {}
}
