import Foundation
import HydrangeaProtocol   // `SessionID` (round 6i, `TerminalStartCaution`)

/// A project as the recovery list names it: what the view reads from `AppStore.projects`, so the presentation below
/// stays a pure function (H3 round 6e, E5).
public struct GitRecoveryProject: Sendable, Equatable {
    public var name: String
    public var rootPath: String

    public init(name: String, rootPath: String) {
        self.name = name
        self.rootPath = rootPath
    }
}

/// One row of the recovery list: which project, the text the model wrote for the item, and what the user may do.
public struct GitRecoveryRow: Identifiable, Sendable, Equatable {
    /// What a row offers: every action the store can perform for the item (round 6f, RC-11, H3-D136: every item has a
    /// way out).
    public enum Action: Sendable, Equatable {
        /// Remove the rejected record; `title` is the model's (`GitRecoveryItem.discardAction`)
        /// (`AppStore.discardRejectedGitRecoveryRecord(_:)`).
        case discard(title: String)
        /// The user has seen the item and dealt with it (`AppStore.acknowledgeGitRecoveryItem(_:)`): an interrupted
        /// operation that needs a decision, or a stash kept for the user.
        case acknowledge(title: String)
        /// Recreate the branch a worktree cleanup deleted (`AppStore.restoreReclaimedBranch(_:)`).
        case restoreBranch(title: String)
        /// Let the deleted branch go: release the refs that keep its commits (`AppStore.releaseReclaimedBranchRecovery(_:)`).
        case releaseBranch(title: String)
        /// Round 6h (H3-D170; M52): end a ship's rebase that was left stopped because git set changes aside there, without
        /// bringing them back: they stay in the repository's stash list (`AppStore.endGitRecoveryRebase(_:)`). An action
        /// the app itself carries out; the list never gives the user a command for it (H3-D159).
        case endRebase(title: String)
    }

    /// The item's id (`GitRecoveryItem.id`): what the store's actions take.
    public var id: String
    public var projectName: String
    /// `GitRecoveryItem.summary` exactly as the model wrote it. The model already escapes and labels any text that came
    /// from a record, so nothing here builds text from an item's raw fields.
    public var text: String
    public var actions: [Action]
    /// Round 6f (RC-11): set when the row's Discard removes a record a NEWER build of Nucleic wrote, which may still need
    /// it; Discard's confirmation then shows this text instead of the plain message. Nil for every other row.
    public var discardWarning: String? = nil

    /// The Discard title when the row offers it.
    public var discardTitle: String? {
        for case .discard(let title) in actions { return title }
        return nil
    }

    /// The Acknowledge title when the row offers it.
    public var acknowledgeTitle: String? {
        for case .acknowledge(let title) in actions { return title }
        return nil
    }

    /// The Restore Branch title when the row offers it.
    public var restoreBranchTitle: String? {
        for case .restoreBranch(let title) in actions { return title }
        return nil
    }

    /// The Release title when the row offers it.
    public var releaseBranchTitle: String? {
        for case .releaseBranch(let title) in actions { return title }
        return nil
    }

    /// The End Rebase title when the row offers it (round 6h, H3-D170).
    public var endRebaseTitle: String? {
        for case .endRebase(let title) in actions { return title }
        return nil
    }
}

/// What the recovery strip and list show, decided without a view (H3 round 6e, E5; review C-2).
public enum GitRecoveryPresentation {
    /// The longest project name the strip and the dialog quote.
    static let projectNameLimit = 60

    /// One row per item, in the store's order.
    public static func rows(items: [GitRecoveryItem], projects: [GitRecoveryProject]) -> [GitRecoveryRow] {
        items.map { item in
            var actions: [GitRecoveryRow.Action] = []
            // Round 6f (RC-11): an interrupted operation that needs a decision, or a kept stash, is acknowledged once the
            // user has dealt with it; a branch a cleanup deleted is restored or released. Nothing here builds text from the
            // item: the titles are the app's own.
            switch item.kind {
            case .needsDecision, .stashRetained:
                // Round 6h (H3-D170; M52): a ship's rebase left stopped because of an autostash is ended by the app, so
                // End Rebase comes first; Acknowledge stays after it (the way out when the user dealt with it otherwise).
                // Only a needs-decision item: the flag is set by the scanner's `.deferred` arm alone.
                if item.kind == .needsDecision, item.endsRebase {
                    actions.append(.endRebase(title: HostGitRecoveryTexts.endRebaseAction))
                }
                actions.append(.acknowledge(title: acknowledgeTitle))
            case .branchRetained:
                actions.append(.restoreBranch(title: restoreBranchTitle))
                actions.append(.releaseBranch(title: releaseBranchTitle))
            case .journalUnreadable:
                break
            }
            // The model decides which items offer Discard: exactly the ones whose `discardAction` it filled in.
            var warning: String?
            if let title = item.discardAction {
                actions.append(.discard(title: title))
                // A record from a newer build is discarded only behind a warning (its owner may still need it).
                if item.fromNewerBuild { warning = newerBuildDiscardWarning }
            }
            return GitRecoveryRow(
                id: item.id, projectName: projectName(forRepository: item.repository, in: projects),
                text: item.summary, actions: actions, discardWarning: warning)
        }
    }

    /// The strip's one line while items are listed; nil when there are none (no strip).
    public static func stripText(items: [GitRecoveryItem], projects: [GitRecoveryProject]) -> String? {
        guard !items.isEmpty else { return nil }
        let names = Set(items.map { projectName(forRepository: $0.repository, in: projects) })
        let count = items.count
        let subject = count == 1 ? "1 interrupted git operation" : "\(count) interrupted git operations"
        let verb = count == 1 ? "needs" : "need"
        if names.count == 1, let name = names.first {
            return "\(subject) in \u{201C}\(name)\u{201D} \(verb) your attention."
        }
        return "\(subject) in \(names.count) projects \(verb) your attention."
    }

    /// The project whose repository holds `repository` (a common git directory): the one whose folder is that
    /// directory's parent or contains it, the deepest folder when several do. A repository no project owns is called
    /// "Unknown project": never a path, never anything a record holds.
    public static func projectName(forRepository repository: String, in projects: [GitRecoveryProject]) -> String {
        let repo = normalized(repository)
        var best: (name: String, depth: Int)?
        for project in projects {
            let root = normalized(project.rootPath)
            guard !root.isEmpty else { continue }
            let prefix = root.hasSuffix("/") ? root : root + "/"
            guard repo == root || repo.hasPrefix(prefix) else { continue }
            let depth = root.count
            if let current = best, current.depth >= depth { continue }
            best = (shown(project.name), depth)
        }
        return best?.name ?? "Unknown project"
    }

    /// The title of Discard's confirmation: names the project, never the record.
    public static func discardConfirmationTitle(projectName: String) -> String {
        "Discard the record in \u{201C}\(shown(projectName))\u{201D}?"
    }

    /// The message of Discard's confirmation: the record is removed, and Nucleic will not finish that operation.
    public static let discardConfirmationMessage =
        "Nucleic removes the record of the interrupted git operation and won't try to finish that operation. "
        + "That changes no branch and no file of yours."

    /// Raised when Discard returned false: the item is not discardable, the entry was replaced since it was listed, or
    /// the removal failed (`AppStore.discardRejectedGitRecoveryRecord(_:)`).
    public static let discardFailedText =
        "Nucleic couldn't discard that record. It may have been replaced since it was listed, or it couldn't be "
        + "removed. Restart Nucleic to list it again."

    // MARK: Round 6f (RC-11, M40): the other actions' titles, confirmations and failure text

    public static let acknowledgeTitle = "Acknowledge"
    public static let restoreBranchTitle = "Restore Branch"
    public static let releaseBranchTitle = "Release"

    /// The title of Acknowledge's confirmation.
    public static let acknowledgeConfirmationTitle = "Mark this item as settled?"

    /// The message of Acknowledge's confirmation: nothing in the repository changes. Round 6i (M86, T6h-8): "check it
    /// yourself first" had no safe means; the agent shows the state.
    public static let acknowledgeConfirmationMessage =
        "Nucleic stops holding up git operations for this item and won't try to finish it. Nothing in the repository is "
        + "changed. To see the repository's state first, ask the agent of one of this project's chats to show it to you."

    /// Round 6i (M80, T6h-13): the message of Acknowledge's confirmation for a row that offers End Rebase
    /// (`GitRecoveryItem.endsRebase`): acknowledging leaves the rebase stopped.
    public static let acknowledgeEndRebaseConfirmationMessage =
        "Nucleic stops holding up git operations for this item and won't offer End Rebase for it again. The rebase stays "
        + "stopped in the chat's folder until the chat's agent ends it."

    /// Round 6i (T6h-13): Acknowledge's confirmation message for a row: M80 for an `endsRebase` row, M86 otherwise.
    public static func acknowledgeConfirmationText(endsRebase: Bool) -> String {
        endsRebase ? acknowledgeEndRebaseConfirmationMessage : acknowledgeConfirmationMessage
    }

    /// The title of Release's confirmation.
    public static let releaseConfirmationTitle = "Release the kept commits?"

    /// The message of Release's confirmation: the commits are no longer kept by anything.
    public static let releaseConfirmationMessage =
        "Nucleic releases the refs that keep this branch's commits. They are then commits no branch holds, which git "
        + "deletes in a later cleanup. Nothing else is changed."

    /// The message of Discard's confirmation for a record a newer build of Nucleic wrote (`GitRecoveryRow.discardWarning`).
    public static let newerBuildDiscardWarning =
        "This record was written by a newer version of Nucleic, which may still need it to finish its operation. "
        + "Discard it only if you no longer use that version: Nucleic removes the record and won't try to finish that "
        + "operation. That changes no branch and no file of yours; changes that operation set aside stay in the "
        + "repository's stash list, and the agent of one of this project's chats can bring them back."

    /// Raised when Acknowledge, Restore Branch or Release did not go through.
    public static let actionFailedText =
        "Nucleic couldn't do that. The item may have changed since it was listed; restart Nucleic to list it again."

    // MARK: Helpers

    /// A project name as a one-line quotation: line breaks and tabs as spaces, at most `projectNameLimit` code points
    /// (then `…`). Round 6i (T6h-21): through `GitRecoveryText.escaped`, so a control or format character (an escape, a
    /// bidirectional override), a backslash or a curly quotation mark is shown as `\u{XXXX}`.
    static func shown(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Untitled project" }
        return GitRecoveryText.escaped(trimmed, limit: projectNameLimit)
    }

    /// `path` with its final slashes dropped and the macOS `/private` spelling of `/var`, `/tmp` and `/etc` folded, so
    /// the two spellings of one folder compare equal. A text comparison only: touches no file.
    static func normalized(_ path: String) -> String {
        var text = path
        while text.count > 1, text.hasSuffix("/") { text.removeLast() }
        for folded in ["/var", "/tmp", "/etc"] where text == "/private" + folded || text.hasPrefix("/private" + folded + "/") {
            text.removeFirst("/private".count)
            break
        }
        return text
    }
}

/// Round 6h (H3-D171, as the supervisor decided it: ask first, do not hide): whether the chat menu's "Open in Terminal"
/// asks before it opens Terminal in a chat's worktree. A terminal whose prompt shows git information runs git in the
/// folder as soon as it opens, with the repository's own settings and hooks, which the chat's agent can write when the
/// folder lies inside an agent-writable root; the confirmation (`AppStore.hostGitOpenTerminalWarningTitle` and
/// `hostGitOpenTerminalWarningText`) says so before Terminal opens. A pure decision, so a test pins it.
///
/// Public only because the app target's view calls it (the rest of this file is the recovery list's).
public enum OpenInTerminalCaution {
    /// `insideAgentWritableRoot` is the answer of the store's check for the chat's worktree folder
    /// (`AppStore.hostGitIgnoresRepositoryRoutes(root:)`: true inside an agent-writable root, false for an exempt
    /// repository), or nil when there is no answer: the chat has no worktree folder, or the check could not be made. Asks
    /// when inside a root, and, failing towards asking, when there is no answer; does not ask for an exempt repository.
    public static func needsConfirmation(insideAgentWritableRoot: Bool?) -> Bool {
        insideAgentWritableRoot ?? true
    }
}

/// Round 6i (H3-D174; review T, T6h-1): whether the in-app Terminal panel asks before it starts its first shell for a chat.
/// The panel starts the user's login shell in the chat's worktree, and a prompt that shows git information runs git there
/// with the repository's own settings and hooks, which the chat's agent can write when the folder lies inside an
/// agent-writable root. So for such a chat the pane shows "Start Terminal" (`startTitle`, `startDetail`, `startButton`)
/// and, on the click, round 6h's warning (`AppStore.hostGitOpenTerminalWarningTitle` and `…Text`); once agreed, the
/// panel starts and re-attaches without asking until the app quits (in memory only, never saved). A chat whose shell
/// already runs (started earlier, or by a paired device) is attached without asking: attaching starts nothing.
///
/// Public: the app target's pane calls it.
public enum TerminalStartCaution {
    /// The ONE switch of H3-D174. `insideAgentWritableRoot` is the store's answer for the chat's worktree
    /// (`AppStore.hostGitIgnoresRepositoryRoutes(root:)`), nil when there is none (no folder, or no answer yet): asks
    /// when inside, and, failing towards asking, without an answer; not for an exempt repository.
    public static func needsConfirmation(insideAgentWritableRoot: Bool?) -> Bool {
        insideAgentWritableRoot ?? true
    }

    /// Whether the pane asks now: never for a chat whose shell already runs or that the user agreed for in this run;
    /// otherwise `needsConfirmation(insideAgentWritableRoot:)`.
    public static func shouldAsk(insideAgentWritableRoot: Bool?, hasRunningShell: Bool, agreed: Bool) -> Bool {
        if hasRunningShell || agreed { return false }
        return needsConfirmation(insideAgentWritableRoot: insideAgentWritableRoot)
    }

    /// True once `agree(_:)` was called for `session` in this run of the app.
    public static func isAgreed(_ session: SessionID) -> Bool {
        agreedSessions.contains(session)
    }

    /// Records that the user agreed to start the terminal of `session` (in memory, until the app quits).
    public static func agree(_ session: SessionID) {
        agreedSessions.insert(session)
    }

    /// M84a: the pane's title before the terminal starts.
    public static let startTitle = "This chat's terminal isn't started"
    /// M84b: the pane's detail line.
    public static let startDetail = "Agents can change this folder, including the git settings a shell prompt reads. "
        + "Start the terminal only when you need it."
    /// M84c: the pane's button.
    public static let startButton = "Start Terminal"
    /// M95 (round 6j, review T W-3, H3-D212): the title of the Terminal panel's start dialog (its message stays round 6h's
    /// `hostGitOpenTerminalWarningText`).
    public static let startConfirmTitle = "Start a terminal in this chat's folder?"

    private static let agreedSessions = AgreedTerminalSessions()
}

/// The sessions whose terminal the user agreed to start in this run (`TerminalStartCaution`): a lock-protected set, in
/// memory only.
private final class AgreedTerminalSessions: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions = Set<SessionID>()

    func contains(_ session: SessionID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return sessions.contains(session)
    }

    func insert(_ session: SessionID) {
        lock.lock()
        sessions.insert(session)
        lock.unlock()
    }
}
