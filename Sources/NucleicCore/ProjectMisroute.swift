import Foundation
import NucleicProtocol

/// Detection for a prompt that was typed into the wrong project.
///
/// Nucleic keeps many projects open and a chat always starts *inside* one of them, so it is easy to
/// ask in the wrong window. Nothing about the prompt itself reliably says which project it meant —
/// but the agent's first move does: if it reaches for a file that belongs to *another* registered
/// project, the prompt almost certainly belonged there too. That touch is nearly always a **read**,
/// which is what lets the guard halt the chat before a single edit lands.
///
/// Everything here is pure and `AppStore`-free so the matching rules are unit-testable without a
/// repo on disk. The seam that calls it is `ConflictArbiter.projectMisrouteTarget`, and the UI it
/// feeds is `ProjectMisrouteBar`.

/// One project the agent reached into, plus the path that gave it away.
public struct ProjectMisrouteMatch: Sendable, Equatable, Hashable {
    public var targetProjectID: ProjectID
    public var targetProjectName: String
    /// The candidate root the evidence path fell under (the *most specific* one, when roots nest).
    public var targetRoot: String
    /// The absolute path the agent tried to touch. Shown verbatim in the card — it is the whole
    /// argument for why the guard fired.
    public var evidencePath: String

    public init(
        targetProjectID: ProjectID, targetProjectName: String, targetRoot: String,
        evidencePath: String
    ) {
        self.targetProjectID = targetProjectID
        self.targetProjectName = targetProjectName
        self.targetRoot = targetRoot
        self.evidencePath = evidencePath
    }
}

/// A project the detector may attribute a path to. Flattened from `Project` (plus that project's
/// worktree base and trunk) by the caller, so the matching rules never need the model type.
public struct ProjectMisrouteCandidate: Sendable, Equatable {
    public var id: ProjectID
    public var name: String
    public var roots: [String]

    public init(id: ProjectID, name: String, roots: [String]) {
        self.id = id
        self.name = name
        self.roots = roots
    }
}

/// The matching rules: which of `candidates`, if any, owns one of `paths`.
public enum ProjectMisrouteScope {
    /// The first path that belongs to another project, attributed to the most specific candidate
    /// root that contains it.
    ///
    /// - Parameters:
    ///   - paths: absolute or relative paths the tool call names. Relative paths resolve inside the
    ///     session's own worktree, so they can never be evidence and are dropped.
    ///   - ownRoots: every root that counts as "here" — the session's project root, its worktree
    ///     base, its trunk, and its own worktree. A path under any of these is never a misroute,
    ///     even when a candidate root also contains it (nested/controlled projects).
    ///   - candidates: the other non-archived projects.
    ///
    /// Sandboxed sessions bind-mount the worktree at the same absolute path inside the container,
    /// so paths coming back from a containerized agent compare correctly with no translation.
    public static func match(
        paths: [String], ownRoots: [String], candidates: [ProjectMisrouteCandidate]
    ) -> ProjectMisrouteMatch? {
        let own = ownRoots.compactMap(normalize)
        // Longest first so a nested project wins over the parent that contains it.
        let rooted: [(candidate: ProjectMisrouteCandidate, root: String)] = candidates
            .flatMap { candidate in
                candidate.roots.compactMap(normalize).map { (candidate, $0) }
            }
            .sorted { $0.1.count > $1.1.count }
        guard !rooted.isEmpty else { return nil }

        for raw in paths {
            guard let path = normalize(raw) else { continue }
            // A path inside our own tree is ordinary work, whoever else claims to contain it.
            if own.contains(where: { contains(root: $0, path: path) }) { continue }
            guard let hit = rooted.first(where: { contains(root: $0.root, path: path) })
            else { continue }
            return ProjectMisrouteMatch(
                targetProjectID: hit.candidate.id, targetProjectName: hit.candidate.name,
                targetRoot: hit.root, evidencePath: raw)
        }
        return nil
    }

    /// Absolute paths only, `~` expanded, trailing slashes and `.`/`..` resolved away. Returns nil
    /// for anything relative — those resolve against the session's own worktree.
    static func normalize(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return nil }
        var standardized = (expanded as NSString).standardizingPath
        while standardized.count > 1, standardized.hasSuffix("/") {
            standardized = String(standardized.dropLast())
        }
        return standardized
    }

    /// Containment by path *component*, so `/a/foobar` is not "under" `/a/foo`. A path equal to the
    /// root counts as contained (an `LS` of the other project's root is evidence too).
    static func contains(root: String, path: String) -> Bool {
        if path == root { return true }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return path.hasPrefix(prefix)
    }
}

/// The in-composer offer to restart this chat in the project it was meant for. One card that morphs
/// through the restart, mirroring `ContextSwitchOffer`.
public struct ProjectMisrouteAlert: Identifiable, Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case offered
        case restarting
        case failed(message: String)
    }

    public let id: UUID
    public let sessionID: SessionID
    public let fromProjectID: ProjectID
    /// The project name the chat is currently in — the card says "meant for B, not A".
    public let fromProjectName: String
    public let match: ProjectMisrouteMatch
    /// What the new chat opens with: this chat's user messages, verbatim. Materialized at alert
    /// time because the old chat (and its transcript) is discarded by the restart.
    public let carriedPrompt: String
    /// Whether the misrouted worktree has uncommitted work, which turns on "Bring my changes over".
    public var canCarryChanges: Bool
    public var phase: Phase

    public init(
        id: UUID = UUID(), sessionID: SessionID, fromProjectID: ProjectID,
        fromProjectName: String, match: ProjectMisrouteMatch, carriedPrompt: String,
        canCarryChanges: Bool = false, phase: Phase = .offered
    ) {
        self.id = id
        self.sessionID = sessionID
        self.fromProjectID = fromProjectID
        self.fromProjectName = fromProjectName
        self.match = match
        self.carriedPrompt = carriedPrompt
        self.canCarryChanges = canCarryChanges
        self.phase = phase
    }
}

/// Per-session suppression. Deliberately in-memory and unpersisted: a misroute is a property of one
/// chat's opening moments, not something to remember across launches.
public struct ProjectMisrouteThrottle: Sendable, Equatable {
    /// Chats the user told to stop asking ("Don't ask again for this chat").
    private var muted: Set<SessionID> = []
    /// Chats that have already shown a card. The guard is a one-shot per chat: once the user has
    /// answered it (either way), a later cross-project touch is deliberate.
    private var fired: Set<SessionID> = []

    public init() {}

    public func isSuppressed(_ sessionID: SessionID) -> Bool {
        muted.contains(sessionID) || fired.contains(sessionID)
    }

    public mutating func noteFired(_ sessionID: SessionID) { fired.insert(sessionID) }
    public mutating func mute(_ sessionID: SessionID) { muted.insert(sessionID) }

    /// Drop transient state when a session is deleted or transferred away.
    public mutating func removeSession(_ sessionID: SessionID) {
        muted.remove(sessionID)
        fired.remove(sessionID)
    }
}

/// Builds the opening prompt for the restarted chat.
public enum ProjectMisroutePrompt {
    /// The user's own messages and nothing else.
    ///
    /// Agent replies and tool output are deliberately excluded: they were produced against the
    /// *wrong* repo, so carrying them would open the new chat with confident claims about files
    /// that don't exist there. The same rule the Context Switch handover follows — carry intent,
    /// never residue.
    ///
    /// The overwhelmingly common case is a single message (the guard fires on the first turn), and
    /// it is passed through byte-for-byte so the new chat reads exactly as if the user had typed it
    /// in the right project to begin with.
    public static func carried(userMessages: [String]) -> String {
        let messages = userMessages
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let first = messages.first else { return "" }
        guard messages.count > 1 else { return first }
        var lines = [
            "(Restarted here from another project — my messages from that chat, in order.)", "",
        ]
        for (index, message) in messages.enumerated() {
            if index > 0 { lines.append("---") }
            lines.append(message)
            lines.append("")
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The message the denied tool call carries back to the agent. It has to read as a hard stop:
    /// the agent must not retry the read, pick a different path, or start guessing.
    public static func denial(match: ProjectMisrouteMatch) -> String {
        """
        Stopped: `\(match.evidencePath)` belongs to a different Nucleic project \
        (“\(match.targetProjectName)”), not the one this chat is running in. This prompt was \
        probably sent in the wrong project. Do not retry this or any other path outside this \
        chat's worktree — the user has been asked whether to restart this work in \
        “\(match.targetProjectName)”.
        """
    }
}
