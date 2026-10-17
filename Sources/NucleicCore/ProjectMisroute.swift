import Foundation
import HydrangeaProtocol

/// Detection for a prompt that was typed into the wrong project.
///
/// Nucleic keeps many projects open and a chat always starts *inside* one of them, so it is easy to
/// ask in the wrong window. The strongest signal is the agent's first move: if it reaches for a
/// file that belongs to *another* registered project, the prompt almost certainly belonged there
/// too. A relative file path in the prompt can also be strong evidence when exactly one other
/// project's knowledge graph anchors it. Both signals can halt before a single edit lands.
///
/// Everything here is pure and `AppStore`-free so the matching rules are unit-testable without a
/// repo on disk. The seam that calls it is `ConflictArbiter.projectMisrouteTarget`, and the UI it
/// feeds is `ProjectMisrouteBar`.

/// One project the agent reached into, plus the path that gave it away.
public struct ProjectMisrouteMatch: Sendable, Equatable, Hashable {
    public enum Evidence: Sendable, Equatable, Hashable {
        /// The agent named an absolute path below another registered project's root.
        case toolAccess
        /// The user's message named a repo-relative file anchored only in another project's graph.
        case promptKnowledge
    }

    public var targetProjectID: ProjectID
    public var targetProjectName: String
    /// The candidate root the evidence path fell under (the *most specific* one, when roots nest).
    public var targetRoot: String
    /// The path that supplied the evidence: either an absolute tool path or a prompt reference.
    public var evidencePath: String
    public var evidence: Evidence

    public init(
        targetProjectID: ProjectID, targetProjectName: String, targetRoot: String,
        evidencePath: String, evidence: Evidence = .toolAccess
    ) {
        self.targetProjectID = targetProjectID
        self.targetProjectName = targetProjectName
        self.targetRoot = targetRoot
        self.evidencePath = evidencePath
        self.evidence = evidence
    }
}

/// A project the detector may attribute a path to. Flattened from `Project` (plus that project's
/// worktree base and trunk) by the caller, so the matching rules never need the model type.
public struct ProjectMisrouteCandidate: Sendable, Equatable {
    public var id: ProjectID
    public var name: String
    public var roots: [String]
    /// Repo-relative file anchors from this project's knowledge graph.
    public var knowledgePaths: [String]

    public init(
        id: ProjectID, name: String, roots: [String], knowledgePaths: [String] = []
    ) {
        self.id = id
        self.name = name
        self.roots = roots
        self.knowledgePaths = knowledgePaths
    }
}

/// Prompt-side evidence for the wrong-project guard.
///
/// Knowledge anchors are deliberately used as an index rather than walking every registered repo.
/// A reference is evidence only when the current graph does not contain it and exactly one other
/// project's graph does. That makes a distinctive `Sources/Foo/Bar.swift` useful while keeping
/// shared names such as `README.md` and `package.json` fail-open.
public enum ProjectMisrouteMessageScope {
    /// Path-looking references in a user message. The extractor accepts ordinary prose, Markdown
    /// code spans and line suffixes (`Sources/App.swift:42`), but rejects URLs and dot-dot paths.
    public static func referencedPaths(in message: String) -> [String] {
        guard !message.isEmpty else { return [] }
        let searchable = message.replacingOccurrences(
            of: #"\b[A-Za-z][A-Za-z0-9+.-]*://\S+"#, with: " ", options: .regularExpression)
        let pattern = #"(?<![A-Za-z0-9_])(?:(?:~|\.?\.?)/)?[A-Za-z0-9_@+%.-]+(?:/[A-Za-z0-9_@+%.-]+)+(?::[0-9]+(?::[0-9]+)?)?|(?<![A-Za-z0-9_])[A-Za-z0-9_@+%-]+\.[A-Za-z0-9_@+%.-]+(?::[0-9]+(?::[0-9]+)?)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(searchable.startIndex..<searchable.endIndex, in: searchable)
        var seen = Set<String>()
        var result: [String] = []
        for match in regex.matches(in: searchable, range: range) {
            guard let swiftRange = Range(match.range, in: searchable),
                  let path = cleanReference(String(searchable[swiftRange])),
                  seen.insert(path).inserted
            else { continue }
            result.append(path)
        }
        return result
    }

    /// Match message references against graph anchors. Conflicting or shared ownership is not
    /// enough evidence: all unambiguous foreign hits must agree on one project.
    public static func match(
        message: String, ownKnowledgePaths: [String], candidates: [ProjectMisrouteCandidate]
    ) -> ProjectMisrouteMatch? {
        let references = referencedPaths(in: message).compactMap(normalize)
        guard !references.isEmpty else { return nil }
        let own = ownKnowledgePaths.compactMap(normalizeAnchor)
        let indexed = candidates.map { candidate in
            (candidate, candidate.knowledgePaths.compactMap(normalizeAnchor))
        }

        var winner: (candidate: ProjectMisrouteCandidate, evidence: String)?
        for reference in references {
            if own.contains(where: { anchor($0, matches: reference) }) { continue }
            let owners = indexed.filter { entry in
                entry.1.contains(where: { anchor($0, matches: reference) })
            }
            guard owners.count == 1, let owner = owners.first?.0 else { continue }
            if let winner, winner.candidate.id != owner.id { return nil }
            if winner == nil { winner = (owner, reference) }
        }
        guard let winner else { return nil }
        return ProjectMisrouteMatch(
            targetProjectID: winner.candidate.id,
            targetProjectName: winner.candidate.name,
            targetRoot: winner.candidate.roots.first ?? "",
            evidencePath: winner.evidence,
            evidence: .promptKnowledge)
    }

    private static func normalize(_ raw: String) -> String? {
        guard var path = cleanReference(raw), !path.hasPrefix("/") else { return nil }
        while path.hasPrefix("./") { path.removeFirst(2) }
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        guard !components.isEmpty, !components.contains("..") else { return nil }
        return components.joined(separator: "/")
    }

    private static func cleanReference(_ raw: String) -> String? {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Source locations are common in bug reports, but are not part of the file name.
        path = path.replacingOccurrences(
            of: #":[0-9]+(?::[0-9]+)?$"#, with: "", options: .regularExpression)
        while let last = path.last, ".,;!?".contains(last) { path.removeLast() }
        guard !path.isEmpty, !path.contains("://") else { return nil }
        return path
    }

    private static func normalizeAnchor(_ raw: String) -> String? {
        normalize(raw.trimmingCharacters(in: CharacterSet(charactersIn: "`'\"()[]{}<>.,;!?")))
    }

    private static func anchor(_ anchor: String, matches reference: String) -> Bool {
        if reference.contains("/") { return anchor == reference }
        return (anchor as NSString).lastPathComponent == reference
    }
}

/// The matching rules: which of `candidates`, if any, owns one of `paths`.
public enum ProjectMisrouteScope {
    private static let promptMarker = "/.nucleic/project-misroute-prompt/"

    /// Attribute a graph match through the existing absolute-path arbiter while preserving that
    /// the evidence came from the prompt. Only the AppStore prompt bridge produces this sentinel.
    static func attributedPromptPath(root: String, evidencePath: String) -> String {
        root.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .withLeadingSlash + promptMarker + evidencePath
    }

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
            let promptPrefix = hit.root + promptMarker
            if path.hasPrefix(promptPrefix) {
                return ProjectMisrouteMatch(
                    targetProjectID: hit.candidate.id, targetProjectName: hit.candidate.name,
                    targetRoot: hit.root, evidencePath: String(path.dropFirst(promptPrefix.count)),
                    evidence: .promptKnowledge)
            }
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

private extension String {
    var withLeadingSlash: String { hasPrefix("/") ? self : "/" + self }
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
        if match.evidence == .promptKnowledge {
            return """
            Stopped before this tool call: the prompt mentions `\(match.evidencePath)`, a file \
            uniquely anchored in another Nucleic project's knowledge graph \
            (“\(match.targetProjectName)”). This prompt was probably sent in the wrong project. \
            Do not continue or edit files in this chat — the user has been asked whether to \
            restart this work in “\(match.targetProjectName)”.
            """
        }
        return """
        Stopped: `\(match.evidencePath)` belongs to a different Nucleic project \
        (“\(match.targetProjectName)”), not the one this chat is running in. This prompt was \
        probably sent in the wrong project. Do not retry this or any other path outside this \
        chat's worktree — the user has been asked whether to restart this work in \
        “\(match.targetProjectName)”.
        """
    }

    /// The hidden continuation that resumes a halted chat after "Stay here". It has to retract the
    /// denial above — which told the agent to stay out of the other project — or the resumed turn
    /// would just report that it was stopped.
    public static func stayContinuation(
        match: ProjectMisrouteMatch, fromProjectName: String
    ) -> String {
        """
        The user confirmed this chat belongs in “\(fromProjectName)” and chose to stay here. The \
        earlier wrong-project stop is withdrawn: you may use `\(match.evidencePath)` and other \
        files in “\(match.targetProjectName)” as the task needs. Continue the task from where you \
        left off, retrying the tool call that was stopped if you still need it.
        """
    }
}
