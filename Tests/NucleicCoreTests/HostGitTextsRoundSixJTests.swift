import Foundation
import Testing

@testable import NucleicCore

// Round 6j, writer 6j-W0 (plan `h3-6j-plan.md`, sections 3.2, 3.3 and 6 "6j-W0" (g); reviews T6i-1, T6i-2, T6i-6, T6i-7;
// decisions H3-D189, H3-D202): the text rules of the round, over round 6i's corpus (`HostGitTextsRoundSixITests.corpus()`,
// which this round widens), and the pins of the texts the round adds or rewrites that no older test owns.
// Pure functions; no folder is created.

@Suite("Host git texts, round 6j", .hostGitTestTrust)
struct HostGitTextsRoundSixJTests {
    /// The clauses that say the agent acts in a sandbox. Only a text built through `withAgentRoute` may say so (its agent
    /// command comes with `agentCommandLead`, which says "in its sandbox", and `agentSandboxReason`, M67): a project whose
    /// chats run on the Mac has none, and every other text is shown to it too.
    /// Round 6k (class T, RJ5-8): and "sandboxed chats" (the M8 banner said git is not run "for sandboxed chats", false
    /// for a project whose chats run on the Mac).
    static let sandboxClauses = [
        "in its sandbox", "in the sandbox", "in a sandbox", "inside the project's sandbox", "sandboxed chats",
    ]

    // MARK: The rules

    /// H3-D189 (T6i-1): no text outside the agent route speaks of the agent acting "in its sandbox". The corpus is
    /// round 6i's (every refusal, banner, recovery text and store static, plus this round's additions); a sample is a ROUTE
    /// text when it holds the agent lead, M67 or M68 (the withheld form says how to turn the sandbox on). The Settings
    /// and sheet captions are not texts of this corpus; M65' says "sandboxed chat" and is checked on its own below.
    /// Revert that fails it (row j-sandbox-words): HostGitNotices.swift, M73: `undo what the rebase left.` → `undo what
    /// the rebase left, in its sandbox.` (any one of the 19 sites of plan 3.3 back, or one of the four this round adds).
    /// Round 6k (class T, RJ5-8, RJ5-1): the clause "sandboxed chats" is checked too, and the route key's own text M96
    /// (`outsideAgentFoldersRouteText`) counts as a route text. The corpus gains the M8 banner (an `unsupportedLayout`
    /// notice through `AppStore.hostGitNoticeText`), M96's refusal form, M37' and M57''. Row k-m8 (AppStore+HostGit.swift,
    /// the M8 wording back to "for sandboxed chats") does NOT make this test fail: that wording
    /// (`HostGitNoticeWording.unsupportedLayout`) is unreachable, because `HostGitNoticeTexts.text` answers every
    /// `unsupportedLayout` notice first with the refusal's own M8 (HostGitNotices.swift, `case .unsupportedLayout`). For
    /// that row this is a pin.
    @Test func noTextOutsideTheRouteSpeaksOfASandbox() {
        var checked = 0
        var routeTexts = 0
        for sample in HostGitTextsRoundSixITests.corpus() + Self.roundSixKSamples() {
            let isRoute = sample.text.contains(HostGitRefusal.agentCommandLead)
                || sample.text.contains(HostGitRefusal.agentSandboxReason)
                || sample.text.contains(HostGitRefusal.agentRouteWithheld)
                || sample.text.contains(HostGitRefusal.outsideAgentFoldersRouteText)
            if isRoute { routeTexts += 1; continue }
            checked += 1
            let lower = sample.text.lowercased()
            for clause in Self.sandboxClauses {
                #expect(!lower.contains(clause), "\(sample.label): \(sample.text)")
            }
        }
        #expect(checked > 1_000 && routeTexts > 100, "checked \(checked), route texts \(routeTexts)")
        // The texts of `HostWriteTexts` that are not in that corpus (M62', M63', M92).
        for text in [
            HostWriteTexts.attachmentFolderNotPlain, HostWriteTexts.mcpFileNotPlain(folder: "/Users/u/project"),
            HostWriteTexts.attachmentWorktreeNotPlain, HostWriteTexts.editorNotARegularFile,
        ] {
            for clause in Self.sandboxClauses { #expect(!text.lowercased().contains(clause), "\(text)") }
        }
        // M65' is about sandboxed chats on purpose.
        #expect(HostWriteTexts.hostExecSettingsCopyNote.contains("from a sandboxed chat"))
    }

    /// T6i-6: no text names "the chat that works in that folder" (for M90 it named nobody when the folder is the project's
    /// own, and no way out). Round 6k (class T, RJ5-7): any "chat that works in" (M16 named "the agent of the chat that
    /// works in the folder “X”" for the project folder, the trunk or a control clone, where no one chat works).
    /// Revert that fails it (row k-m16): HostGitTypes.swift, `autostashText`'s rest back to "ask the agent of the chat
    /// that works in \(autostashPlace(folder)) …" (M16 is in the corpus as `autostashPresent` refusals, and in the round's
    /// own samples below). Also HostGitNotices.swift, `endRebaseNoChatSummary` back to M90's sentence.
    @Test func noTextNamesAChatThatMayNotExist() {
        for sample in HostGitTextsRoundSixITests.corpus() + Self.roundSixKSamples() {
            #expect(!sample.text.contains("chat that works in"), "\(sample.label)")
        }
        #expect(HostGitRecoveryTexts.endRebaseNoChatSummary(source: "b").contains("choose Acknowledge to remove the item"))
    }

    /// Round 6k (class T): the texts this round adds or changes, beside the round-6i corpus of the two rules above: M16''
    /// for each place (the repository's folder, a named folder), the M8 banner (an `unsupportedLayout` notice through
    /// `AppStore.hostGitNoticeText`, named and unnamed), M96 in its refusal form, M37' (refusal and banner), M90'' and
    /// M57''.
    static func roundSixKSamples() -> [HostGitTextsRoundSixITests.Sample] {
        typealias Sample = HostGitTextsRoundSixITests.Sample
        var samples: [Sample] = []
        for folder in [nil, "/tmp/6k/repo", "/tmp/6k/a b"] as [String?] {
            samples.append(Sample(label: "M16'' \(folder ?? "-")", text: HostGitRefusal.autostashText(
                verb: "merge", subject: "this repository", folder: folder)))
        }
        for name in ["Demo", ""] {
            samples.append(Sample(label: "M8b' \(name)", text: AppStore.hostGitNoticeText(
                HostGitNotice(kind: .unsupportedLayout, commonDirectory: "/nucleic-tests/6k/.git",
                              workTree: "/nucleic-tests/6k/w", redactedKeys: [], verb: "status", detail: nil),
                projectName: name, isNucleicControlled: false)))
            samples.append(Sample(label: "M37' banner \(name)", text: AppStore.hostGitNoticeText(
                HostGitNotice(kind: .locationRefused, commonDirectory: "/nucleic-tests/6k/.git",
                              workTree: "/nucleic-tests/6k/w", redactedKeys: [], verb: "status",
                              detail: HostGitLocationRefusal.unreadableState.detailCode),
                projectName: name, isNucleicControlled: false)))
        }
        samples.append(Sample(label: "M96", text: HostGitRefusal.location(
            .pointerMismatch, repositoryHash: HostGitRefusal.outsideAgentFoldersRouteKey).description))
        samples.append(Sample(label: "M37'", text: HostGitRefusal.location(
            .unreadableState, repositoryHash: nil).description))
        samples.append(Sample(label: "M90''", text: HostGitRecoveryTexts.endRebaseNoChatSummary(source: "nucleic/chat-6k")))
        samples.append(Sample(label: "M57''", text: HostWriteTexts.buildRunWarningText(commandLabel: "make build")))
        return samples
    }

    /// T6i-2 (H3-D202): `boundedData` shows control, format (bidirectional overrides, zero-width marks), private-use and
    /// unassigned code points, a backslash and the curly quotation marks as `\u{XXXX}`, flattens newlines and tabs, and keeps
    /// its contract of `limit` code points in all. Also through the texts that show agent-written data.
    /// Revert that fails it (row j-bounded-escape): HostWriteSafety.swift (the `HostWriteTexts` region), `boundedData`'s old
    /// body: `guard flat.count > limit else { return flat }; return String(flat.prefix(limit - 1)) + "\u{2026}"`.
    @Test func boundedDataEscapesControlAndBidiCharacters() {
        let shown = HostWriteTexts.boundedData("make a\u{202E}b\u{1B}", limit: 160)
        #expect(shown == "make a\\u{202E}b\\u{1B}")
        #expect(!shown.unicodeScalars.contains { $0.value == 0x202E || $0.value == 0x1B })
        for hostile in ["\u{200B}", "\u{2066}", "\u{E000}", "\u{7F}"] {
            let text = HostWriteTexts.boundedData("x" + hostile + "y", limit: 160)
            #expect(!text.unicodeScalars.contains { $0 == hostile.unicodeScalars.first! }, "\(text)")
            #expect(text.contains("\\u{"), "\(text)")
        }
        // A backslash and the curly quotes that frame a label are escapes too; newlines and tabs are one space.
        #expect(HostWriteTexts.boundedData("\u{201C}q\u{201D}\\", limit: 160) == "\\u{201C}q\\u{201D}\\u{5C}")
        #expect(HostWriteTexts.boundedData("a\nb\tc\r\nd", limit: 160) == "a b c d")
        // `limit` code points in all, with the cut marked.
        let long = HostWriteTexts.boundedData(String(repeating: "x", count: 300), limit: 160)
        #expect(long.unicodeScalars.count == 160 && long.hasSuffix("\u{2026}"))
        #expect(HostWriteTexts.boundedData("", limit: 160) == "" && HostWriteTexts.boundedData("abc", limit: 0) == "")
        // Through the texts of agent-written data: the End Rebase title, the Build/Run warning, the artifact card.
        let title = HostGitRecoveryTexts.endRebaseConfirmTitle(chat: "make a\u{202E}b\u{1B}")
        #expect(title == "End the stopped rebase in the chat \u{201C}make a\\u{202E}b\\u{1B}\u{201D}?")
        let warning = HostWriteTexts.buildRunWarningText(commandLabel: "make a\u{202E}b\u{1B}")
        #expect(warning.hasSuffix("Command (from the folder's own files): make a\\u{202E}b\\u{1B}"))
        #expect(!warning.unicodeScalars.contains { $0.value == 0x202E || $0.value == 0x1B })
        #expect(HostWriteTexts.copyArtifactCardTitle(name: "r\u{202E}pdf") == "Copy artifact: r\\u{202E}pdf")
    }

    /// T6i-7 (M75'): M75 shows an app refusal's text whole: with `tooManyPacks` (its command sits at characters 179-195)
    /// the agent command is not cut off from its reason (M67). Git's own words stay bounded by M83 before they get here.
    /// Revert that fails it (row j-m75-route): HostGitNotices.swift, `endRebaseHeadNotRestoredText`: `limit: 2000` →
    /// `limit: 200`.
    @Test func theM75TextKeepsTheAgentRouteWhole() {
        let refusal = HostGitRefusal.location(.tooManyPacks, repositoryHash: nil).description
        let text = HostGitRecoveryTexts.endRebaseHeadNotRestoredText(reason: refusal)
        let reason = " " + HostGitRefusal.agentSandboxReason
        #expect(text.contains(HostGitRefusal.agentCommandLead + "`git repack -a -d`"))
        #expect(!text.contains("\u{2026}"), "cut: \(text)")
        // The check of `everyAgentCommandIsFollowedByItsReason`: M67 after the last command.
        #expect(text.contains(reason))
        if let last = text.range(of: HostGitRefusal.agentCommandLead, options: .backwards),
           let said = text.range(of: reason, options: .backwards) {
            #expect(last.upperBound < said.lowerBound)
        } else {
            Issue.record("the command or its reason is missing: \(text)")
        }
        // A long hostile reason is still bounded and escaped.
        let hostile = HostGitRecoveryTexts.endRebaseHeadNotRestoredText(reason: "a\u{202E}" + String(repeating: "y", count: 5_000))
        #expect(hostile.unicodeScalars.count < 2_300 && hostile.contains("\\u{202E}") && hostile.contains("\u{2026}"))
        // M76b joins after M75' and is one "Nucleic ended the rebase" in all.
        let joined = HostGitRecoveryTexts.endRebaseHeadNotRestoredText(reason: "bad")
            + HostGitRecoveryTexts.endRebaseAlsoNotAcknowledgedText
        #expect(joined.components(separatedBy: "Nucleic ended the rebase").count == 2)
        #expect(joined.hasSuffix(" Nucleic also couldn't mark this item as settled: choose Acknowledge, or restart Nucleic."))
    }

    // MARK: The four texts H3-D189 reaches beyond plan 3.3 (supervisor's decision), word for word

    /// `verbRefusedInProfile`, `partialCloneWrite`, `stashWithGitlink`, and M13 and M14's banners lose "in its sandbox"
    /// (they are not built through `withAgentRoute`); each still tells the reader what to do next.
    /// Revert that fails it: HostGitTypes.swift / AppStore+HostGit.swift, any one of the four back.
    @Test func theFourExtraTextsDropTheSandboxClauseAndStillSayWhatToDo() {
        let hash = "0badc0de"
        #expect(HostGitRefusal.verbRefusedInProfile(argument: "worktree prune").description
            == "Nucleic didn't run git's `worktree prune`: Nucleic runs git with a private copy of the repository's "
                + "settings, and this command can't run faithfully that way. Ask the agent of one of this project's chats "
                + "to do it.")
        #expect(HostGitRefusal.partialCloneWrite(repositoryHash: hash).description
            == "Nucleic didn't change files in this repository: it is a partial clone, and the files it would need are "
                + "fetched from a remote Nucleic doesn't contact this way (a folder on this Mac, or one that needs this "
                + "repository's own network settings). Ask the agent of one of this project's chats to do it, or add a "
                + "full clone (made without `--filter`) as the project instead.")
        #expect(HostGitRefusal.stashWithGitlink(repositoryHash: hash).description
            == "Nucleic didn't merge into this repository: it would first have to set aside the project folder's "
                + "uncommitted changes, and doing that in a repository with a submodule would run git inside the "
                + "submodule with settings agents can change. Ask the agent of one of this project's chats to commit "
                + "those changes or set them aside, then try again.")
        func banner(_ kind: HostGitNotice.Kind, verb: String, detail: String? = nil) -> String {
            AppStore.hostGitNoticeText(
                HostGitNotice(kind: kind, commonDirectory: "/nucleic-tests/6j/.git", workTree: "/nucleic-tests/6j/w",
                              redactedKeys: [], verb: verb, detail: detail),
                projectName: "Demo", isNucleicControlled: false)
        }
        #expect(banner(.partialClone, verb: "checkout")
            == "Nucleic didn't check out files in \u{201C}Demo\u{201D}: it is a partial clone, and the files it would need "
                + "are fetched from a remote Nucleic doesn't contact this way (a folder on this Mac, or one that needs "
                + "this repository's own network settings). Ask the agent of one of this project's chats to do it, or add "
                + "a full clone (made without `--filter`) as the project instead.")
        #expect(banner(.stashGitlink, verb: "stash")
            == "Nucleic didn't merge into \u{201C}Demo\u{201D}: it would first have to set aside the project folder's "
                + "uncommitted changes, and doing that in a repository with a submodule would run git inside the "
                + "submodule with settings agents can change. Ask the agent of one of this project's chats to commit "
                + "those changes or set them aside, then try again.")
        // The plan's own sites that no older test pins: the index banner's default and M12.
        #expect(banner(.indexRefused, verb: "commit", detail: "no-such-code")
            == "Nucleic didn't commit or save changes in \u{201C}Demo\u{201D}: its git index lists a file outside the "
                + "project or is in a form Nucleic can't check, which agents can cause. Nothing was committed, saved or "
                + "pushed. Ask the agent of one of this project's chats to look at that index.")
        #expect(banner(.repositoryFilter, verb: "commit").contains(
            "Ask the agent of one of this project's chats to commit those files. If you wrote that filter yourself"))
    }

    // MARK: Pins of the texts of this round that no older test owns

    /// M3''s two branches, M22', M90', M95 and the End Rebase row for a long branch, word for word, in the refusal and in
    /// the banner (the banner arm of `pointer-mismatch` is the one with the same rest).
    @Test func theMovedFolderTextsSayWhatTheRepairFinds() {
        let lead = HostGitRefusal.agentCommandLead
        let tail = " If you moved or renamed the chat's own folder, move it back where it was: that repair doesn't find a "
            + "chat folder that moved."
        let rest = "If you moved the project's folder yourself, or the chat's `.git` file was changed, ask the agent of one "
            + "of this project's chats, working in the project's own folder, \(lead)`git worktree repair`."
            + " \(HostGitRefusal.agentSandboxReason)" + tail
        let refusal = HostGitRefusal.location(.pointerMismatch, repositoryHash: nil).description
        #expect(refusal.hasSuffix(rest), "\(refusal)")
        #expect(!refusal.contains("If you moved the folder yourself"))
        let banner = AppStore.hostGitNoticeText(
            HostGitNotice(kind: .locationRefused, commonDirectory: "/nucleic-tests/6j/.git", workTree: nil, redactedKeys: [],
                          verb: "status", detail: "pointer-mismatch"),
            projectName: "Demo", isNucleicControlled: false)
        #expect(banner.contains(rest), "\(banner)")
        // The tail names the way out for a moved chat folder (nothing the agent can run finds it).
        #expect(refusal.hasSuffix("that repair doesn't find a chat folder that moved."))
        // M22': no sandbox clause.
        #expect(HostGitRefusal.location(.separateGitDirectory, repositoryHash: nil).description.hasSuffix(
            "ask the agent of one of this project's chats to put the project's own git folder back."))
        // M95, the Terminal panel's own title (not the menu's).
        #expect(TerminalStartCaution.startConfirmTitle == "Start a terminal in this chat's folder?")
        #expect(TerminalStartCaution.startConfirmTitle != AppStore.hostGitOpenTerminalWarningTitle)
    }

    /// M16b-rebase', M73, M77', M80', and `newerBuildDiscardWarning`: the chat's agent "can" act, with no place named.
    @Test func theEndRebaseSentencesNameNoPlaceForTheAgent() {
        #expect(HostGitRecoveryTexts.rebaseAutostashKept(subject: "this repository").hasSuffix(
            "the chat's agent can resolve or undo them, and the chat can't ship until it has."))
        #expect(HostGitRecoveryTexts.endRebaseConfirmText(folder: "/x/y").hasSuffix(
            "the chat's agent can then resolve or undo what the rebase left."))
        #expect(HostGitRecoveryTexts.endRebaseNoBranchText.hasSuffix("The chat's agent can end the rebase."))
        #expect(GitRecoveryPresentation.acknowledgeEndRebaseConfirmationMessage
            == "Nucleic stops holding up git operations for this item and won't offer End Rebase for it again. The "
                + "rebase stays stopped in the chat's folder until the chat's agent ends it.")
        #expect(GitRecoveryPresentation.newerBuildDiscardWarning.hasSuffix(
            "and the agent of one of this project's chats can bring them back."))
    }

    /// M46c'': the shown titles are joined with commas when more are not shown ("“a”, “b”, “c” and 2 more").
    @Test func moreChatsThanAreNamedReadAsOneList() {
        let five = AppStore.moveWorktreesNotRelinkedText(
            newRoot: "/n/p", count: 5, chatTitles: ["a", "b", "c", "d", "e"])
        #expect(five.contains("the chats \u{201C}a\u{201D}, \u{201C}b\u{201D}, \u{201C}c\u{201D} and 2 more to the moved"))
        let three = AppStore.moveWorktreesNotRelinkedText(newRoot: "/n/p", count: 3, chatTitles: ["a", "b", "c"])
        #expect(three.contains("the chats \u{201C}a\u{201D}, \u{201C}b\u{201D} and \u{201C}c\u{201D} to the moved"))
        let more = AppStore.moveWorktreesNotRelinkedText(newRoot: "/n/p", count: 4, chatTitles: ["a", "b"])
        #expect(more.contains("the chats \u{201C}a\u{201D}, \u{201C}b\u{201D} and 2 more to the moved"))
    }

    /// The shared declarations the other writers call, by name and shape (compile-level proof that they exist as the plan
    /// declares them).
    @Test func theSharedDeclarationsExist() {
        let key: String = HostGitRefusal.outsideAgentFoldersRouteKey
        let route: String? = HostGitRefusal.routeKey(forWorkTree: "")
        #expect(key == "route:outside-agent-folders" && route == nil)
        let moved: any Error = HostGitChatBranchMoved()
        #expect("\(moved)" == HostGitChatBranchMoved.text)
        let joined: String = HostGitRecoveryTexts.endRebaseAlsoNotAcknowledgedText
        let refused: String = HostGitRecoveryTexts.endRebaseRefusedText
        let staging: String = AppStore.convertStagingFailedText(projectName: "p", reason: "r")
        let title: String = TerminalStartCaution.startConfirmTitle
        let texts: [String] = [
            HostWriteTexts.attachmentWorktreeNotPlain, HostWriteTexts.attachmentWorkingFolderMissing,
            HostWriteTexts.attachmentNameTaken, HostWriteTexts.attachmentNotCreated, HostWriteTexts.editorNotARegularFile,
        ]
        #expect(!joined.isEmpty && !refused.isEmpty && !staging.isEmpty && !title.isEmpty && texts.allSatisfy { !$0.isEmpty })
    }
}
