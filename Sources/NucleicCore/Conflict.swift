import Foundation

// MARK: - Conflict-aware task coordination (internal project management)
//
// Nucleic runs agents in parallel, each isolated in its own worktree, so edits
// never physically collide — but two agents working the same files (or area)
// produce work that fights at integration time. The edit gate checks each write
// against other *currently active* agents' work; if it overlaps, the user gets a
// Defer / Cancel / Override prompt. This file holds the pure, model-free detector
// and the seam (`ConflictArbiter`) the backend calls into.

/// The task an agent is about to start: a one-line description plus the
/// repo-relative paths/areas it expects to touch (its best guess up front).
public struct ConflictCandidate: Sendable, Equatable {
    public let task: String
    public let files: [String]
    public init(task: String, files: [String]) {
        self.task = task
        self.files = files
    }
}

/// One other in-flight session's footprint: what it's working on (`task`, derived
/// from its title/summary) and the repo-relative files its worktree has changed.
public struct ActiveWork: Sendable, Equatable {
    public let sessionID: SessionID
    public let title: String
    public let task: String
    public let changedFiles: [String]
    public init(sessionID: SessionID, title: String, task: String, changedFiles: [String]) {
        self.sessionID = sessionID
        self.title = title
        self.task = task
        self.changedFiles = changedFiles
    }
}

/// A detected overlap between the candidate task and one active session.
public struct ConflictMatch: Sendable, Equatable, Identifiable {
    public let sessionID: SessionID
    public let sessionTitle: String
    /// Repo-relative paths the two tasks both touch (empty for an intent-only match).
    public let sharedPaths: [String]
    /// Short human-readable why, shown in the prompt.
    public let reason: String
    public var id: String { sessionID.rawValue }
    public init(sessionID: SessionID, sessionTitle: String, sharedPaths: [String], reason: String) {
        self.sessionID = sessionID
        self.sessionTitle = sessionTitle
        self.sharedPaths = sharedPaths
        self.reason = reason
    }
}

/// What the agent should do, resolved by the user (or `.noConflict` automatically).
public enum ConflictResolution: String, Sendable, Equatable {
    /// No overlap with active work — proceed silently.
    case noConflict
    /// User filed the task on the Nucleic to-do list; the agent must stop.
    case deferred
    /// User cancelled the task outright; the agent must stop.
    case cancelled
    /// User chose to override the conflict; the agent continues.
    case proceed
}

/// What `arbitrate` returns: the conflict/lock `resolution`, plus an optional `refreshNotice`.
///
/// `refreshNotice` is set when the lock was granted but update-on-grant pulled a parent change into a
/// file this edit targets (LOCKING §4.5) — the worktree on disk is fresh, but the agent's in-context
/// view is stale (it read the file before the lock). The backend blocks this one edit with the notice
/// (the scoped diff + a re-issue instruction) so the agent re-grounds; the lock is held, so its retry
/// proceeds. Riding alongside `.proceed` keeps the existing `ConflictResolution` contract intact.
///
/// `denialNotice` is the mirror image: set alongside `.cancelled`/`.deferred` when the arbiter
/// refused for a reason the agent needs stated precisely rather than as the generic "another agent
/// holds this" text — today, an Orchestra worker editing outside the file scope its supervisor
/// assigned it (LOCKING §11.3). Every edit gate prefers it over its own default denial message.
public struct ArbitrationOutcome: Sendable, Equatable {
    public let resolution: ConflictResolution
    public let refreshNotice: String?
    public let denialNotice: String?
    public init(
        _ resolution: ConflictResolution, refreshNotice: String? = nil, denialNotice: String? = nil
    ) {
        self.resolution = resolution
        self.refreshNotice = refreshNotice
        self.denialNotice = denialNotice
    }
}

/// Whether a raw-shell write may run, from ``ConflictCoordinator/arbitrateShellWrites(sessionID:command:workdir:toolUseID:)``.
/// `.clear` means the locks on every worktree file the command writes are held by this session;
/// `.deny` carries the agent-facing reason (a conflict resolved against it, a re-ground notice, or
/// a target too dynamic to lock).
public enum ShellWriteClearance: Sendable, Equatable {
    case clear
    case deny(String)
}

/// The user's button choice in the conflict prompt (maps to a `ConflictResolution`).
public enum ConflictChoice: Sendable, Equatable {
    case `defer`
    case cancel
    case proceed
    /// Queue behind the conflicting work: the agent stays blocked until every session
    /// holding an overlapping file merges/releases it, then resumes as if it had chosen
    /// `proceed`. Multiple waiters on the same file are granted in FIFO order.
    case waitForAccess
}

/// A surfaced conflict awaiting the user's choice — drives the `ConflictSheet`.
public struct ConflictPrompt: Identifiable, Sendable, Equatable {
    public let id: String
    /// The session whose agent asked (and is blocked waiting on the answer).
    public let sessionID: SessionID
    /// The asking session's project, used to file the to-do on "defer".
    public let projectID: ProjectID?
    public let sessionTitle: String
    public let task: String
    public let matches: [ConflictMatch]

    public init(
        id: String, sessionID: SessionID, projectID: ProjectID?, sessionTitle: String,
        task: String, matches: [ConflictMatch]
    ) {
        self.id = id
        self.sessionID = sessionID
        self.projectID = projectID
        self.sessionTitle = sessionTitle
        self.task = task
        self.matches = matches
    }
}

// MARK: - Queue viewer

/// A session participating in the file-lock queue — either holding a lock or waiting
/// for one. `task` is its current objective, shown for context in the queue viewer.
public struct LockParticipant: Sendable, Equatable, Identifiable {
    public let sessionID: SessionID
    public let title: String
    public let task: String
    /// Origin-qualified identity. nil means this Mac owns the session; a non-nil host is a
    /// replicated participant whose lock actions route to that owner (`NucleicOwnerRouter`).
    public let hostID: String?
    public let hostLabel: String?
    public var id: String { "\(hostID ?? "local")-\(sessionID.rawValue)" }
    public init(
        sessionID: SessionID, title: String, task: String,
        hostID: String? = nil, hostLabel: String? = nil
    ) {
        self.sessionID = sessionID
        self.title = title
        self.task = task
        self.hostID = hostID
        self.hostLabel = hostLabel
    }
}

/// Project/domain-qualified lock path. A bare repo-relative path is not globally unique: two
/// projects (or two root-tree domains in one project) can both lock `Sources/App.swift`.
public struct LockLocation: Sendable, Equatable, Hashable, Identifiable {
    public let projectID: ProjectID?
    public let projectName: String?
    public let domainRef: String
    public let path: String
    public var id: String { "\(projectID?.rawValue ?? "unknown")|\(domainRef)|\(path)" }

    public init(
        projectID: ProjectID? = nil, projectName: String? = nil,
        domainRef: String = "", path: String
    ) {
        self.projectID = projectID
        self.projectName = projectName
        self.domainRef = domainRef
        self.path = path
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.projectID == rhs.projectID && lhs.domainRef == rhs.domainRef && lhs.path == rhs.path
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(projectID)
        hasher.combine(domainRef)
        hasher.combine(path)
    }
}

/// One locked file and the sessions around it: who currently holds it (its unmerged
/// changes to the file are the implicit lock) and who is queued ("Wait for Access")
/// behind it. Sorted holders first, then waiters, for the queue viewer.
public struct FileLock: Sendable, Equatable, Identifiable {
    public let location: LockLocation
    public var path: String { location.path }
    public var projectID: ProjectID? { location.projectID }
    public var projectName: String? { location.projectName }
    public var domainRef: String { location.domainRef }
    public let holders: [LockParticipant]
    public let waiters: [LockParticipant]
    public var id: String { location.id }
    public init(
        path: String, holders: [LockParticipant], waiters: [LockParticipant],
        projectID: ProjectID? = nil, projectName: String? = nil, domainRef: String = ""
    ) {
        self.location = LockLocation(
            projectID: projectID, projectName: projectName, domainRef: domainRef, path: path)
        self.holders = holders
        self.waiters = waiters
    }
    public init(location: LockLocation, holders: [LockParticipant], waiters: [LockParticipant]) {
        self.location = location
        self.holders = holders
        self.waiters = waiters
    }
}

/// A session queued for access via "Wait for Access", with the files it expects to
/// touch and the sessions currently blocking it (re-checked live, not at prompt time).
/// Intent-only waiters (no predicted files) still appear, with an empty `wantedFiles`.
public struct WaitingSession: Sendable, Equatable, Identifiable {
    public let sessionID: SessionID
    public let title: String
    public let task: String
    public let wantedFiles: [String]
    public let blockedBy: [LockParticipant]
    public let hostID: String?
    public let hostLabel: String?
    public var id: String { "\(hostID ?? "local")-\(sessionID.rawValue)" }
    public init(
        sessionID: SessionID, title: String, task: String,
        wantedFiles: [String], blockedBy: [LockParticipant],
        hostID: String? = nil, hostLabel: String? = nil
    ) {
        self.sessionID = sessionID
        self.title = title
        self.task = task
        self.wantedFiles = wantedFiles
        self.blockedBy = blockedBy
        self.hostID = hostID
        self.hostLabel = hostLabel
    }
}

/// A point-in-time view of the file-lock queue across every active session, for the
/// queue viewer. `files` lists each locked path with its holder(s) and queued
/// waiter(s); `waiters` lists every queued session (including intent-only ones that
/// map to no specific file). Built from the same footprints the detector reasons over.
public struct LockQueueSnapshot: Sendable, Equatable {
    public let files: [FileLock]
    public let waiters: [WaitingSession]
    /// Paths whose release is published but fenced on Hydrangea content this device doesn't
    /// hold yet (HYDRANGEA_SHARDING §17.4) — rendered `releasing — syncing files`.
    public let releasingLocations: [LockLocation]
    public var releasing: [String] { releasingLocations.map(\.path) }
    public init(files: [FileLock], waiters: [WaitingSession], releasing: [String] = []) {
        self.files = files
        self.waiters = waiters
        self.releasingLocations = releasing.map { LockLocation(path: $0) }
    }
    public init(
        files: [FileLock], waiters: [WaitingSession], releasingLocations: [LockLocation]
    ) {
        self.files = files
        self.waiters = waiters
        self.releasingLocations = releasingLocations
    }
    public var isEmpty: Bool { files.isEmpty && waiters.isEmpty && releasingLocations.isEmpty }
}

/// The seam the backend's edit gate calls. `AppStore` (which alone knows every
/// session) conforms; the shared `ConflictCoordinator` forwards to it.
public protocol ConflictArbiter: AnyObject, Sendable {
    /// `toolUseID` is the id of the edit tool call requesting these files, when the backend knows
    /// it (the real edit gate; `nil` when no tool call is being attributed). It lets the arbiter
    /// attribute the lock-lifecycle notes it emits to that edit, so a worker's lock notes nest in
    /// its transcript card rather than leaking into the main transcript.
    @MainActor func arbitrate(sessionID: SessionID, task: String, files: [String], toolUseID: String?) async -> ArbitrationOutcome
    /// Whether `paths` reach into a Nucleic project other than the one `sessionID` runs in — the
    /// misrouted-prompt guard (docs/PROJECT_MISROUTE.md). Returns the project the prompt was
    /// probably meant for, or nil.
    ///
    /// The arbiter owns the whole policy, not just the path match: the feature toggle, the
    /// per-chat mute, the one-card-per-chat rule, and the "this chat hasn't changed a file yet"
    /// precondition that keeps a deliberate cross-project read late in a real session from
    /// nagging. On a suspected misroute the arbiter raises the card and suspends until the user
    /// answers; a non-nil result means they chose to restart elsewhere and the gate must refuse
    /// the call, nil that the call may proceed.
    @MainActor func projectMisrouteTarget(sessionID: SessionID, paths: [String]) async -> ProjectMisrouteMatch?
    /// Prompt-side companion to `projectMisrouteTarget`: checks file-looking references in the
    /// user's messages against knowledge-graph anchors before the current tool is allowed.
    @MainActor func projectMisroutePromptTarget(sessionID: SessionID) async -> ProjectMisrouteMatch?
    /// A ground-truth git op the in-container interceptor shim observed for `sessionID` (the
    /// tokens after `git`, plus its exit code). The arbiter uses it to release file locks the
    /// moment work lands — the certain `git merge` signal the content poll only approximated —
    /// and to record an agent-performed merge as an autoship ship. No-op outside Nucleic Control.
    @MainActor func observeGitOp(sessionID: SessionID, argv: [String], exitCode: Int) async
    /// A ground-truth `gh` action the in-container interceptor shim observed for `sessionID` (the
    /// tokens after `gh`, plus its exit code). The arbiter records the agentic GitHub action
    /// (open/merge a PR, cut a release, write the API, …) for the Control activity feed. No-op
    /// outside Nucleic Control.
    @MainActor func observeGhOp(sessionID: SessionID, argv: [String], exitCode: Int) async
    /// A ground-truth non-git command the in-container interceptor observed for `sessionID` (a
    /// shim or bash-tracer report). The arbiter classifies it and records it into the command
    /// activity feed + structured log. No-op outside Nucleic Control.
    @MainActor func observeCommand(sessionID: SessionID, call: MCPApprovalServer.CommandReportCall) async
    /// One hydrashell batch of ground-truth events observed for `sessionID` (the `POST /shell-event`
    /// route, in the order hydrashell emitted them). The arbiter converges exec events onto the
    /// command/git/gh feeds (docs/HYDRASHELL.md §9) and records shell state changes. No-op outside
    /// Nucleic Control.
    ///
    /// Delivered a batch at a time because that is hydrashell's own unit — up to 200 events per post —
    /// and the arbiter's per-delivery costs (the actor hop, the viewer's ring append and its
    /// observation invalidation) are what a build storm multiplies (docs/HYDRASHELL_STREAM_PERF_PLAN.md
    /// §P1). ``observeShellEvent(sessionID:call:)`` remains for single-event callers.
    @MainActor func observeShellEvents(sessionID: SessionID, calls: [MCPApprovalServer.ShellReportCall]) async
    /// Try to claim a host-run slot for `sessionID` before a `host_exec` command runs on the shared
    /// host (HOST_EXEC §concurrency). Registers the command as running and returns `.clear` when no
    /// *similar* command is already running in another session (the fuzzy
    /// `HostCommandConflictDetector`); otherwise registers nothing and returns `.conflict` naming the
    /// overlapping session(s), so the caller can surface the in-chat override prompt. Pass
    /// `override: true` to force the claim (the user dismissed a false positive). Fails open
    /// (`.clear`) when coordination is unavailable, so a gap never blocks a build.
    @MainActor func beginHostCommand(sessionID: SessionID, command: String, override: Bool) async -> HostCommandClearance
    /// Release the host-run slot claimed by `beginHostCommand` once the command finishes (or the
    /// claim is abandoned), so later commands stop conflicting with it. Idempotent.
    @MainActor func endHostCommand(sessionID: SessionID) async
    /// Join the FIFO wait queue for a host-run slot (HOST_EXEC §concurrency) — the user chose
    /// **Wait** on a conflict prompt rather than "Run anyway"/"Cancel". Idempotent: re-enqueuing a
    /// session already waiting keeps its original place, so a re-poll never loses FIFO position.
    @MainActor func enqueueHostCommandWait(sessionID: SessionID, command: String) async
    /// Poll for a queued waiter's turn (HOST_EXEC §concurrency). Returns `.clear` — atomically
    /// registering the command as running and leaving the queue — once no running twin conflicts and
    /// no earlier waiter is still in the way; otherwise `.conflict` (keep polling). Enqueues the
    /// session if it isn't already queued, so a first poll establishes its place.
    @MainActor func claimQueuedHostCommand(sessionID: SessionID, command: String) async -> HostCommandClearance
    /// Leave the wait queue without claiming (HOST_EXEC §concurrency) — the waiter gave up (Stop /
    /// teardown). Idempotent.
    @MainActor func dequeueHostCommandWait(sessionID: SessionID) async
}

extension ConflictArbiter {
    /// One hydrashell event on its own — the same delivery as ``observeShellEvents(sessionID:calls:)``
    /// with a batch of one. For callers that genuinely have a single event (tests, a replay); the
    /// live `/shell-event` route always delivers whole batches.
    @MainActor public func observeShellEvent(
        sessionID: SessionID, call: MCPApprovalServer.ShellReportCall
    ) async {
        await observeShellEvents(sessionID: sessionID, calls: [call])
    }

    /// Fail-open default: an arbiter that doesn't know about projects never claims a misroute. The
    /// guard is a safety net, so a conformer that hasn't opted in must never block a tool call.
    @MainActor public func projectMisrouteTarget(
        sessionID _: SessionID, paths _: [String]
    ) async -> ProjectMisrouteMatch? { nil }

    /// Fail-open for arbiters that do not expose project knowledge.
    @MainActor public func projectMisroutePromptTarget(
        sessionID _: SessionID
    ) async -> ProjectMisrouteMatch? { nil }
}

/// Pure, deterministic conflict detection — the model-free core (mirrors
/// `HeuristicTriage`). File-path overlap is the strong signal; a task-intent token
/// overlap is a secondary net for when the agent can't predict the files up front.
public enum ConflictDetector {
    /// Detect overlaps between `candidate` and each `active` session. The candidate's
    /// own session must already be excluded by the caller.
    public static func detect(_ candidate: ConflictCandidate, against active: [ActiveWork]) -> [ConflictMatch] {
        let candidatePaths = candidate.files.map(normalize).filter { !$0.isEmpty }
        let candidateTokens = tokens(candidate.task)

        var matches: [ConflictMatch] = []
        for work in active {
            let activePaths = work.changedFiles.map(normalize).filter { !$0.isEmpty }

            // 1. File overlap (primary): any candidate path that equals or is a
            //    path-segment prefix of an active path (or vice versa).
            var shared: [String] = []
            for c in candidatePaths {
                for a in activePaths where pathsOverlap(c, a) {
                    // Record the more specific (longer) of the two as the shared path.
                    shared.append(a.count >= c.count ? a : c)
                }
            }
            if !shared.isEmpty {
                let unique = orderedUnique(shared)
                matches.append(ConflictMatch(
                    sessionID: work.sessionID, sessionTitle: work.title, sharedPaths: unique,
                    reason: "Both touch \(unique.prefix(3).joined(separator: ", "))"
                        + (unique.count > 3 ? " (+\(unique.count - 3) more)" : "")))
                continue
            }

            // 2. Intent overlap (secondary): strong shared-token signal between the two
            //    task descriptions. Conservative so unrelated tasks don't false-positive.
            let activeTokens = tokens(work.task)
            if intentOverlaps(candidateTokens, activeTokens) {
                let common = orderedUnique(candidateTokens.filter { activeTokens.contains($0) })
                matches.append(ConflictMatch(
                    sessionID: work.sessionID, sessionTitle: work.title, sharedPaths: [],
                    reason: "Similar task (\(common.prefix(3).joined(separator: ", ")))"))
            }
        }
        return matches
    }

    // MARK: - Path matching

    /// Trim `./`, surrounding slashes, and whitespace to a bare repo-relative path.
    static func normalize(_ path: String) -> String {
        var p = path.trimmingCharacters(in: .whitespaces)
        while p.hasPrefix("./") { p.removeFirst(2) }
        while p.hasPrefix("/") { p.removeFirst() }
        while p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// True when two repo-relative paths refer to the same file or one is a directory
    /// ancestor of the other — compared componentwise so `src` never matches `src2/x`.
    ///
    /// Allocation-free: callers run this in `held × unmerged`-shaped loops (the lock reconcile
    /// poll most of all), and the previous `split(separator:)` pair allocated two substring
    /// arrays per comparison — enough to pin the main thread for tens of seconds per pass on a
    /// heavily diverged trunk. Byte-wise UTF-8 comparison keeps `split`'s semantics (empty
    /// components from repeated slashes are skipped) without any allocation.
    static func pathsOverlap(_ a: String, _ b: String) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        let ua = a.utf8, ub = b.utf8
        let slash = UInt8(ascii: "/")
        var i = ua.startIndex, j = ub.startIndex
        while true {
            while i < ua.endIndex, ua[i] == slash { i = ua.index(after: i) }
            while j < ub.endIndex, ub[j] == slash { j = ub.index(after: j) }
            // One side exhausted ⇒ its components are a prefix of the other's ⇒ overlap.
            if i == ua.endIndex || j == ub.endIndex { return true }
            while true {
                let aBoundary = i == ua.endIndex || ua[i] == slash
                let bBoundary = j == ub.endIndex || ub[j] == slash
                if aBoundary || bBoundary {
                    // Both components must end together, or one is a strict prefix of the
                    // other within a component (`src` vs `src2`) — not an overlap.
                    if aBoundary != bBoundary { return false }
                    break
                }
                if ua[i] != ub[j] { return false }
                i = ua.index(after: i)
                j = ub.index(after: j)
            }
        }
    }

    // MARK: - Intent matching

    private static let stopwords: Set<String> = [
        "the", "and", "for", "with", "this", "that", "from", "into", "your", "have",
        "make", "add", "fix", "update", "change", "implement", "create", "support",
        "should", "will", "when", "then", "also", "code", "file", "files", "task",
    ]

    /// Significant lowercased tokens of a task description (length ≥ 4, minus stopwords).
    static func tokens(_ text: String) -> [String] {
        let raw = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return orderedUnique(raw.filter { $0.count >= 4 && !stopwords.contains($0) })
    }

    /// Conservative: at least two shared significant tokens AND a meaningful Jaccard
    /// similarity, so only genuinely-similar tasks flag without file evidence.
    static func intentOverlaps(_ a: [String], _ b: [String]) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        let sa = Set(a), sb = Set(b)
        let shared = sa.intersection(sb).count
        guard shared >= 2 else { return false }
        let union = sa.union(sb).count
        return Double(shared) / Double(union) >= 0.3
    }

    private static func orderedUnique(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for item in items where seen.insert(item).inserted { out.append(item) }
        return out
    }
}
