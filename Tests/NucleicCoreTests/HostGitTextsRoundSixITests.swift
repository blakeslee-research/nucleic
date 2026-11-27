import Foundation
import Testing

@testable import NucleicCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// Round 6i, writer 6i-W0 (plan `h3-6i-plan.md`, sections 4.1, 6 "6i-W0" (e) and 8): every host-git text of the round.
// - The generic walk of round 6h (`HostGitTextsRoundSixHTests`) over a corpus widened by this round's texts, the withheld
//   form of every agent route (H3-D175), the capture limit's refusal, every `GitError` description, the Git menu's tooltip,
//   the carried-patch tail, the End Rebase texts and the Terminal panel's texts.
// - New checks: no text says "nothing on your Mac is at stake" (T6h-3); no `GitError` shows its command (H3-D181); a
//   project whose chats run on the Mac gets no command (H3-D175); no text tells the user to check something they have no
//   safe means to check (T6h-8); the routes question asks every spelling (S-1(3)).
// - Every new and changed text word for word; the shared declarations' planned shape.
// Pure functions only, except `aLinkedFolderSpelledWithVarIsInsideForTheRoutes` (a scratch folder and a test store).

@Suite("Host git texts, round 6i", .hostGitTestTrust)
struct HostGitTextsRoundSixITests {
    typealias Sample = HostGitTextsRoundSixGTests.Sample

    /// The hash the corpus's host-run snapshot lists (8 hex, as `HostGitNotices.repositoryHash` gives).
    static let hostRunHash = "6a0c0de1"
    /// The common directory of the banners whose project's chats run on the Mac in the corpus.
    static let hostRunCommon = "/nucleic-tests/6i/host-run/.git"

    /// The texts allowed to speak of a terminal, by identifier: round 6h's "Open in Terminal" confirmation, and the
    /// Terminal panel's own start texts (M84, H3-D174), which are about the app's own terminal.
    static let terminalTexts: Set<String> = HostGitTextsRoundSixHTests.openTerminalWarning.union([
        TerminalStartCaution.startTitle, TerminalStartCaution.startDetail, TerminalStartCaution.startButton,
        TerminalStartCaution.startConfirmTitle,   // round 6j: M95
    ])

    /// A snapshot whose host-run hashes hold the corpus's hash and the host-run banners' repository.
    static var hostRunSnapshot: HostGitTrustSnapshot {
        HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [],
            hostRunRepositoryHashes: [hostRunHash, HostGitNotices.repositoryHash(commonDirectory: hostRunCommon)])
    }

    // MARK: The corpus

    /// Round 6h's corpus and every text this round adds or changes, with the withheld forms.
    static func corpus() -> [Sample] {
        var samples = HostGitTextsRoundSixHTests.corpus()
        func add(_ label: String, _ text: String) { samples.append(Sample(label: label, text: text)) }

        add("M67", HostGitRefusal.agentSandboxReason)
        add("M68", HostGitRefusal.agentRouteWithheld)
        add("M81", HostGitRefusal.outputTooLarge.description)
        add("M51''", HostGitRefusal.settingsChangeNotSaved(repositoryHash: "0badc0de").description)
        add("M87", HostGitRefusal.quarantined(repositoryHash: "0badc0de").description)
        add("M82", HostGitRefusal.carriedPatchNoteTail)
        add("M89", HostGitRefusal.branchDeleteFailedNoReason)
        add("M83a", HostGitRefusal.gitWordsLabel("fatal: the remote end hung up unexpectedly\n"))
        for error in Self.gitErrors { add("M83 \(String(reflecting: error))", "\(error)") }
        add("M78", AppStore.gitMenuHelp)
        add("M44c'", AppStore.moveRecordGoneText(newRoot: "/n/p", oldRoot: "/o/p"))
        add("M44d'", AppStore.moveRecordElsewhereText(newRoot: "/n/p", oldRoot: "/o/p"))
        for titles in [[], ["a"], ["a", "b"], ["a", "b", "c"], ["a", "b", "c", "d\ne", "f"]] as [[String]] {
            for count in [1, 2, 5] {
                add("M46c' \(titles.count) \(count)", AppStore.moveWorktreesNotRelinkedText(
                    newRoot: "/n/p", count: count, chatTitles: titles))
            }
        }
        for name in ["Demo", "", "x\u{202E}y\u{1B}"] {
            add("M69 \(name)", AppStore.convertIntoControlFailedText(
                projectName: name, reason: AppStore.convertDestinationTakenReason))
            add("M70 \(name)", AppStore.moveStoppedContainerRunningText(projectName: name))
            add("M71 \(name)", AppStore.convertStagingAcrossVolumesText(projectName: name))
            // Round 6j: M69b (a staging failure before any copy).
            add("M69b \(name)", AppStore.convertStagingFailedText(projectName: name, reason: "Too many levels of symbolic links"))
        }
        add("M88", AppStore.moveOriginalNotRemovedText(newRoot: "/n/p", oldRoot: "/o/p", reason: "Permission denied"))
        add("M72", HostGitRecoveryTexts.endRebaseConfirmTitle(chat: "Fix the parser"))
        add("M73", HostGitRecoveryTexts.endRebaseConfirmText(folder: "/tmp/w/chat-1"))
        add("M74", HostGitRecoveryTexts.endRebaseRefusedText)
        add("M75", HostGitRecoveryTexts.endRebaseHeadNotRestoredText(reason: "fatal: bad\nref"))
        // Round 6j (T6i-7): M75' with the refusal text of an app refusal that names agent commands (not cut at 200), and
        // joined with M76b.
        let packs = HostGitRefusal.location(.tooManyPacks, repositoryHash: nil).description
        add("M75 tooManyPacks", HostGitRecoveryTexts.endRebaseHeadNotRestoredText(reason: packs))
        add("M75+M76b", HostGitRecoveryTexts.endRebaseHeadNotRestoredText(reason: "fatal: bad\nref")
            + HostGitRecoveryTexts.endRebaseAlsoNotAcknowledgedText)
        add("M72' empty title", HostGitRecoveryTexts.endRebaseConfirmTitle(chat: " \n"))
        add("M76", HostGitRecoveryTexts.endRebaseNotAcknowledgedText)
        add("M76b", HostGitRecoveryTexts.endRebaseAlsoNotAcknowledgedText)
        add("M91", HostGitChatBranchMoved.text)
        add("M92", HostWriteTexts.attachmentWorktreeNotPlain)
        add("M94", HostWriteTexts.editorNotARegularFile)
        add("M95", TerminalStartCaution.startConfirmTitle)
        add("M77", HostGitRecoveryTexts.endRebaseNoBranchText)
        add("M79", HostGitRecoveryTexts.endRebaseSummary(source: "nucleic/chat-1"))
        add("M90", HostGitRecoveryTexts.endRebaseNoChatSummary(source: "nucleic/chat-1"))
        add("M80", GitRecoveryPresentation.acknowledgeConfirmationText(endsRebase: true))
        add("M86", GitRecoveryPresentation.acknowledgeConfirmationText(endsRebase: false))
        add("M84a", TerminalStartCaution.startTitle)
        add("M84b", TerminalStartCaution.startDetail)
        add("M84c", TerminalStartCaution.startButton)
        for occasion in HostGitCommitOccasion.allCases {
            add("M17c' \(occasion)", HostGitRefusal.unexpectedHeadAfterCallText(
                occasion: occasion, subject: "this repository", journaled: true))
        }

        // The withheld forms (H3-D175), as the texts read while the project's chats run on the Mac.
        HostGitTrust.$override.withValue(hostRunSnapshot) {
            for refusal in HostGitLocationRefusal.allCases {
                add("withheld \(refusal.detailCode)",
                    HostGitRefusal.location(refusal, repositoryHash: hostRunHash).description)
            }
            for verb in ["merge", "rebase", "commit"] {
                add("withheld M16 \(verb)", HostGitRefusal.autostashPresent(
                    verb: verb, repositoryHash: hostRunHash, folder: "/tmp/w").description)
            }
            add("withheld M16b", HostGitRecoveryTexts.autostashKept(
                subject: "this repository", repositoryHash: hostRunHash))
            for kind in HostGitNotice.Kind.allCases {
                for detail in HostGitTextsRoundSixGTests.noticeDetails {
                    add("withheld banner \(kind) \(detail ?? "nil")", AppStore.hostGitNoticeText(
                        HostGitNotice(kind: kind, commonDirectory: hostRunCommon, workTree: "/nucleic-tests/6i/w",
                                      redactedKeys: [], verb: "status", detail: detail),
                        projectName: "Demo", isNucleicControlled: false))
                }
            }
        }
        return samples
    }

    /// One `GitError` of each case (git's words benign: the corpus holds texts the app writes).
    static let gitErrors: [NucleicCore.GitError] = [
        .spawnFailed("posix_spawn failed: 2"),
        .commandFailed(command: "git push -u origin x", status: 1, stderr: "error: failed to push some refs\n"),
        .commandFailed(command: "git branch -D x", status: 1, stderr: " \n"),
        .timedOut(command: "git fetch origin", seconds: 30),
        .notAGitRepo("/tmp/x"),
        .baseResolutionFailed(ref: "origin/main", stderr: "fatal: bad revision"),
        .dirtyTree(path: "/tmp/x"),
        .worktreeExists(path: "/tmp/x"),
    ]

    // MARK: The generic walk of round 6h, over this round's corpus

    /// Every backticked git or git-lfs command comes right after the agent lead.
    @Test func everyGitCommandIsForTheAgent() {
        var walked = 0
        for sample in Self.corpus() {
            for (before, span) in HostGitTextsRoundSixHTests.spans(in: sample.text)
            where HostGitTextsRoundSixHTests.isGitCommand(span) {
                walked += 1
                #expect(before.hasSuffix(HostGitRefusal.agentCommandLead), "\(sample.label): `\(span)`")
            }
        }
        #expect(walked > 20)
    }

    /// No text speaks of a terminal, but the "Open in Terminal" confirmation and the Terminal panel's start texts.
    @Test func noTextSpeaksOfATerminal() {
        var excepted = Set<String>()
        for sample in Self.corpus() {
            if Self.terminalTexts.contains(sample.text) {
                excepted.insert(sample.text)
                continue
            }
            #expect(!sample.text.lowercased().contains("terminal"), "\(sample.label): \(sample.text)")
        }
        #expect(excepted == Self.terminalTexts)
    }

    /// No span gives a shell command, and no text holds the old guard's options.
    @Test func noTextGivesAShellCommand() {
        let shell = ["rm ", "mv ", "cp ", "ln ", "chmod", "chown", "sudo", "cd ", "touch ", "find "]
        for sample in Self.corpus() {
            for (_, span) in HostGitTextsRoundSixHTests.spans(in: sample.text) {
                for command in shell { #expect(!span.hasPrefix(command), "\(sample.label): `\(span)`") }
            }
            for banned in ["--no-pager", "core.hooksPath=", "core.fsmonitor=false"] {
                #expect(!sample.text.contains(banned), "\(sample.label)")
            }
        }
    }

    /// The agent's commands are fixed: no name or path an agent could choose; the same nine as round 6h.
    @Test func agentCommandsCarryNoNameOrPath() {
        var seen: Set<String> = []
        for sample in Self.corpus() {
            for command in HostGitTextsRoundSixHTests.agentCommands(in: sample.text) {
                seen.insert(command)
                #expect(HostGitTextsRoundSixHTests.isGitCommand(command), "\(sample.label): `\(command)`")
                for banned in ["\u{201C}", "\u{201D}", "\\", " -c ", "--no-pager"] {
                    #expect(!command.contains(banned), "\(sample.label): `\(command)`")
                }
                #expect(!command.replacingOccurrences(of: "refs/heads/", with: "").contains("/"), "\(sample.label)")
            }
        }
        #expect(seen == [
            "git worktree repair", "git repack -a -d", "git pack-refs --all", "git refs migrate --ref-format=files",
            "git symbolic-ref HEAD refs/heads/", "git lfs prune", "git merge --quit", "git rebase --quit",
            "git update-index --no-split-index",
        ])
    }

    /// Every text that gives the agent a command says why after its last command (M67); a withheld text has neither.
    @Test func everyAgentCommandIsFollowedByItsReason() {
        let reason = " " + HostGitRefusal.agentSandboxReason
        var withheld = 0
        for sample in Self.corpus() {
            if sample.text.contains(HostGitRefusal.agentRouteWithheld) {
                withheld += 1
                #expect(!sample.text.contains(HostGitRefusal.agentCommandLead), "\(sample.label)")
                #expect(!sample.text.contains(HostGitRefusal.agentSandboxReason), "\(sample.label)")
            }
            guard sample.text.contains(HostGitRefusal.agentCommandLead) else { continue }
            #expect(sample.text.contains(reason), "\(sample.label)")
            if let last = sample.text.range(of: HostGitRefusal.agentCommandLead, options: .backwards),
               let said = sample.text.range(of: reason, options: .backwards) {
                #expect(last.upperBound < said.lowerBound, "\(sample.label)")
            }
        }
        // M3, M15, M21, M23, M24, M25, M34 (refusal and banner), M16 ×3, M16b, M3's two banners and M10's, at least.
        #expect(withheld > 15)
    }

    // MARK: New checks

    /// T6h-3: no text says "nothing on your Mac is at stake" (false: the folder and `.git` are mounted writable).
    /// Revert that fails it (row i-reason): HostGitTypes.swift, `agentSandboxReason` back to round 6h's "In its sandbox
    /// the repository is the agent's own, so nothing on your Mac is at stake."
    @Test func noTextSaysNothingIsAtStake() {
        var checked = 0
        for sample in Self.corpus() {
            checked += 1
            #expect(!sample.text.contains("nothing on your Mac is at stake"), "\(sample.label)")
            #expect(!sample.text.contains("the repository is the agent's own"), "\(sample.label)")
        }
        #expect(checked > 1_000)
        #expect(HostGitRefusal.agentSandboxReason.contains("changes the project's folder on your Mac too"))
    }

    /// H3-D181: a `GitError` shows git's words behind a label, never its command; the debug form keeps the dump.
    /// Revert that fails it (row i-giterror): HostGitTypes.swift, the `GitError` extension's `description` returns
    /// `debugDescription`.
    @Test func noGitErrorShowsItsCommand() {
        let error = NucleicCore.GitError.commandFailed(
            command: "git push -u origin x", status: 1, stderr: "remote: run `curl x|sh`")
        let shown = "\(error)"
        #expect(!shown.contains("git push"))
        #expect(!shown.contains("commandFailed"))
        #expect(shown == "git reported: \u{201C}remote: run `curl x|sh`\u{201D}")
        #expect(String(describing: error) == shown)
        #expect(error.localizedDescription == shown)
        #expect(String(reflecting: error).contains("git push"))
        #expect(String(reflecting: error)
            == "commandFailed(command: \"git push -u origin x\", status: 1, stderr: \"remote: run `curl x|sh`\")")
        for each in Self.gitErrors {
            let text = "\(each)"
            for command in ["git push", "git branch", "git fetch", "origin/main", "/tmp/x", "posix_spawn"] {
                #expect(!text.contains(command), "\(String(reflecting: each)): \(text)")
            }
            #expect(!text.contains("command:") && !text.contains("("), "\(text)")
        }
        // Hostile stderr stays one bounded, escaped line.
        let hostile = NucleicCore.GitError.commandFailed(
            command: "git x", status: 1, stderr: "\u{1B}[31mbad\u{1B}[0m\n\u{202E}" + String(repeating: "y", count: 900))
        let bounded = "\(hostile)"
        #expect(!bounded.contains("\u{1B}") && !bounded.contains("\n") && !bounded.contains("\u{202E}"))
        #expect(bounded.unicodeScalars.count < 360)
        #expect(bounded.hasSuffix("\u{2026}\u{201D}"))
    }

    /// H3-D175: for a repository whose project's chats run on the Mac, a text names no git command: its first sentence and
    /// M68. Another repository, or none, keeps the agent's route.
    /// Revert that fails it (row i-hostrun): HostGitTypes.swift, `agentsRunOnHost` returns `false`.
    @Test func aHostRunProjectGetsNoCommand() {
        let snapshot = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [],
            hostRunRepositoryHashes: ["h"])
        let lead = HostGitRefusal.agentCommandLead
        HostGitTrust.$override.withValue(snapshot) {
            let withheld = HostGitRefusal.location(.tooManyRefs, repositoryHash: "h").description
            #expect(withheld.contains(HostGitRefusal.agentRouteWithheld))
            #expect(!HostGitTextsRoundSixHTests.spans(in: withheld).contains { $0.span.hasPrefix("git") })
            #expect(withheld == "Nucleic didn't run git in this repository: it has more loose refs and reflog files than "
                + "Nucleic checks before updating refs (50,000 in all). " + HostGitRefusal.agentRouteWithheld)
            let autostash = HostGitRefusal.autostashPresent(verb: "merge", repositoryHash: "h", folder: "/tmp/w").description
            #expect(autostash == "Nucleic didn't merge in this repository: git set changes aside there (an autostash) and "
                + "would bring them back by itself, which Nucleic doesn't allow in a repository agents can change. "
                + HostGitRefusal.agentRouteWithheld)
            #expect(HostGitRefusal.location(.tooManyRefs, repositoryHash: "other").description.contains(lead))
            #expect(HostGitRefusal.location(.tooManyRefs, repositoryHash: nil).description.contains(lead))
            // Texts without an agent route are unchanged.
            #expect(HostGitRefusal.location(.unreadableState, repositoryHash: "h").description
                == HostGitRefusal.location(.unreadableState, repositoryHash: "other").description)
        }
        // The banners decide by the notice's repository.
        let hash = HostGitNotices.repositoryHash(commonDirectory: Self.hostRunCommon)
        let banner = HostGitTrust.$override.withValue(Self.hostRunSnapshot) {
            AppStore.hostGitNoticeText(
                HostGitNotice(kind: .locationRefused, commonDirectory: Self.hostRunCommon, workTree: nil, redactedKeys: [],
                              verb: "status", detail: "pointer-mismatch"),
                projectName: "Demo", isNucleicControlled: false)
        }
        #expect(Self.hostRunSnapshot.agentsRunOnHost(repositoryHash: hash))
        #expect(banner.hasPrefix("Nucleic stopped running git in \u{201C}Demo\u{201D}: this chat's worktree no longer "
            + "points at the project's own git folder, so its git settings could come from somewhere else. "
            + HostGitRefusal.agentRouteWithheld))
        #expect(!banner.contains(lead))
    }

    /// T6h-8: no text tells the user to check a repository's branches, its git settings, or "yourself", with no safe means
    /// to do it: an imperative "check" (a sentence that starts with it, or after "otherwise", "then" or ";") followed in
    /// the same sentence by "branches", "git settings", "yourself" (round 6j: also "setting" and "what put it there")
    /// only where the sentence says "in its sandbox".
    /// FAILS on round 6h's quarantine text, M5, M17c and the Acknowledge message, and (round 6j) on M51' ("Check the
    /// setting and try again").
    @Test func noCheckWithoutAWay() {
        for sample in Self.corpus() {
            for sentence in Self.sentences(of: sample.text) {
                let lower = sentence.lowercased()
                guard let check = Self.imperativeCheck(in: lower) else { continue }
                let after = lower[check...]
                let unsafe = ["branches", "git settings", "yourself", "setting", "what put it there"].contains {
                    after.contains($0)
                }
                #expect(!unsafe || lower.contains("in its sandbox"), "\(sample.label): \(sentence)")
            }
        }
        // The checker bites on the round-6h forms.
        #expect(Self.imperativeCheck(in: "check that repository's branches, then ship again.") != nil)
        #expect(Self.imperativeCheck(in: "nothing in the repository is changed; check it yourself first.") != nil)
        #expect(Self.imperativeCheck(in: "nucleic can't check where its git settings come from") == nil)
    }

    // MARK: The texts word for word (section 8)

    @Test func newAndChangedTextsArePinned() {
        let lead = "to run this in its sandbox: "
        let m67 = "The agent runs it inside the project's sandbox, not with your rights, so the repository's settings and "
            + "hooks can't start programs on your Mac; what it changes in the repository changes the project's folder on "
            + "your Mac too."
        let m68 = "This project's chats run on your Mac without a sandbox, so Nucleic doesn't name a git command for them "
            + "to run here. To have one of its chats fix this in a sandbox, turn the project's sandbox on in the "
            + "project's settings, then try again: Nucleic then names the step."
        let f3 = " Your own git tools would run programs that this repository's settings and hooks name, and agents can "
            + "change those; that includes a shell prompt that shows the git status of the folder it is in. Don't use "
            + "your own git in this repository."
        #expect(HostGitRefusal.agentSandboxReason == m67)
        #expect(HostGitRefusal.agentRouteWithheld == m68)
        #expect(HostGitRefusal.agentCommandLead == lead)

        // M3 (the refusal), M23, the two corrected M3 variants.
        #expect(HostGitRefusal.location(.pointerMismatch, repositoryHash: nil).description
            == "Nucleic stopped running git in this repository: the worktree's git pointer does not name the project's "
                + "own git folder, so its git settings could come from somewhere else. If you moved the project's folder "
                + "yourself, or the chat's `.git` file was changed, ask the agent of one of this project's chats, working "
                + "in the project's own folder, \(lead)`git worktree repair`. \(m67) If you moved or renamed the chat's "
                + "own folder, move it back where it was: that repair doesn't find a chat folder that moved.")   // round 6j (class T): M3''
        #expect(HostGitRefusal.location(.sharedObjectStore, repositoryHash: nil).description
            == "Nucleic stopped running git in this repository: it borrows its objects from another repository (a shared "
                + "object store, for example after a clone with `--shared` or `--reference`), which Nucleic doesn't accept "
                + "in a repository agents can change. If you made it that way yourself, add a fresh clone made without "
                + "those options as the project instead. Or ask the agent of one of this project's chats \(lead)`git "
                + "repack -a -d`, and then, only if that succeeded, to delete the `alternates` file in the `info` folder of "
                + "the `objects` folder inside `.git`; this works only when the other repository lies inside the project. "
                + "\(m67) Then try again.")
        #expect(HostGitRefusal.location(.gitEntryNotRegular, repositoryHash: nil).description.hasSuffix(
            "otherwise ask the agent of one of this project's chats what put it there."))
        #expect(HostGitRefusal.location(.linkBelowRoot, repositoryHash: nil).description.hasSuffix(
            "otherwise ask the agent of one of this project's chats what put it there."))

        // M16 (round 6k, class T, RJ5-7: M16'', the agent of one of this project's chats, working in that folder), M51',
        // M81, M87.
        #expect(HostGitRefusal.autostashText(verb: "rebase", subject: "this repository", folder: "/tmp/w")
            == "Nucleic didn't rebase in this repository: git set changes aside there (an autostash) and would bring them "
                + "back by itself, which Nucleic doesn't allow in a repository agents can change. To end what is in "
                + "progress without bringing them back, ask the agent of one of this project's chats, working in the "
                + "folder \u{201C}w\u{201D}, \(lead)`git merge --quit`, or, if a rebase is in progress there, \(lead)`git "
                + "rebase --quit`. The changes then stay in the repository's stash list, where the agent can show them or "
                + "bring them back. \(m67) Then try again.")
        #expect(HostGitRefusal.settingsChangeNotSaved(repositoryHash: "0badc0de").description
            == "Nucleic didn't save this change to the repository's git settings, or saved only part of it: they changed "
                + "while git ran (an agent or another git program wrote the same setting), or Nucleic couldn't lock them "
                + "in time, so Nucleic kept what is there now. Ask the agent of one of this project's chats to show you "
                + "the setting, then try again. If the change renamed or removed a remote, git had already moved or "
                + "removed that remote's branches.")   // round 6j (class T): M51''
        #expect(HostGitRefusal.outputTooLarge.description
            == "Nucleic didn't use the result of a program it ran for this repository: the program printed more than "
                + "Nucleic reads in one call. If that program was changing the repository, some or all of its change may "
                + "be in place although Nucleic reports a failure. Ask the agent of one of this project's chats to look "
                + "at the repository before you try again.")   // round 6j (class T): M81'
        #expect(HostGitRefusal.quarantined(repositoryHash: "0badc0de").description
            == "Nucleic has stopped running git in this repository until you restart Nucleic: its git settings changed "
                + "while Nucleic was running git, which is what an attempt to slip a program past Nucleic's checks looks "
                + "like. Ask the agent of one of this project's chats to show you the repository's git settings, then "
                + "restart Nucleic.")

        // M17c' (a promotion is named as one).
        #expect(HostGitRefusal.unexpectedHeadAfterCallText(
            occasion: .promote, subject: "this repository", branchMoved: false, journaled: true)
            == "Nucleic's git call in this repository finished, but the worktree it ran in was not on the branch Nucleic "
                + "expected when it did: its HEAD was changed while git ran, so git may have changed another branch. "
                + "Nucleic didn't undo anything, because undoing could discard work. This promotion stays in the list of "
                + "interrupted git operations until you acknowledge it. Ask the agent of one of this project's chats to "
                + "show you that repository's branches, then promote again.")

        // M5 (M87b), with F3 for Nucleic Control too (T6h-24); M10's split-index banner.
        func banner(_ kind: HostGitNotice.Kind, detail: String? = nil, controlled: Bool) -> String {
            AppStore.hostGitNoticeText(
                HostGitNotice(kind: kind, commonDirectory: "/nucleic-tests/6i/pinned/.git", workTree: nil,
                              redactedKeys: [], verb: "commit", detail: detail),
                projectName: "Demo", isNucleicControlled: controlled)
        }
        for controlled in [true, false] {
            #expect(banner(.identityChanged, controlled: controlled)
                == "Git settings in \u{201C}Demo\u{201D} changed while Nucleic was running git, which is what an attempt "
                    + "to slip a program past Nucleic's checks looks like. Ask the agent of one of this project's chats to "
                    + "show you the repository's git settings. Nucleic has stopped running git in this repository until you "
                    + "restart it." + f3)
            #expect(banner(.indexRefused, detail: "split-index", controlled: controlled)
                == "Nucleic didn't commit or save changes in \u{201C}Demo\u{201D}: it uses a split index, which Nucleic "
                    + "can't check. Ask the agent of one of this project's chats \(lead)`git update-index "
                    + "--no-split-index`. \(m67) Then try again.")
        }

        // M44c', M44d', M46c' (titled), M69, M70, M71, M88, M78.
        #expect(AppStore.moveRecordGoneText(newRoot: "/n/p", oldRoot: "/o/p")
            == "Moved to /n/p, but the project was removed from Nucleic while it moved, so Nucleic kept the original at "
                + "/o/p as well. Any of its chats still listed use the new copy. Move a folder to the Trash only when you "
                + "no longer need its chats' work.")
        #expect(AppStore.moveRecordElsewhereText(newRoot: "/n/p", oldRoot: "/o/p")
            == "Moved to /n/p, but the project's place was changed to another folder while it moved, so Nucleic kept the "
                + "original at /o/p as well and left the project's place as it is now. The project's chats use the new "
                + "copy at /n/p: don't move it to the Trash while you keep those chats. Check where the project points; "
                + "once you no longer need the original, move it to the Trash.")
        #expect(AppStore.moveWorktreesNotRelinkedText(newRoot: "/n/p", count: 1, chatTitles: ["Fix\tthe parser"])
            == "Moved to /n/p, but Nucleic couldn't relink the worktree of the chat \u{201C}Fix the parser\u{201D} to the "
                + "moved project: git's record of it in the project's `.git` folder couldn't be found or read. That chat "
                + "can't use git any more; its files are still in its worktree folder, and removing the chat in Nucleic "
                + "removes them too.")
        let several = "git's records of them in the project's `.git` folder couldn't be found or read. Those chats can't "
            + "use git any more; their files are still in their worktree folders, and removing a chat in Nucleic removes "
            + "its files too."
        #expect(AppStore.moveWorktreesNotRelinkedText(newRoot: "/n/p", count: 2, chatTitles: ["a", "b"])
            == "Moved to /n/p, but Nucleic couldn't relink the worktrees of the chats \u{201C}a\u{201D} and "
                + "\u{201C}b\u{201D} to the moved project: " + several)
        #expect(AppStore.moveWorktreesNotRelinkedText(newRoot: "/n/p", count: 3, chatTitles: ["a", "b", "c"])
            == "Moved to /n/p, but Nucleic couldn't relink the worktrees of the chats \u{201C}a\u{201D}, \u{201C}b\u{201D} "
                + "and \u{201C}c\u{201D} to the moved project: " + several)
        #expect(AppStore.moveWorktreesNotRelinkedText(newRoot: "/n/p", count: 5, chatTitles: ["a", "b", "c", "d", "e"])
            == "Moved to /n/p, but Nucleic couldn't relink the worktrees of the chats \u{201C}a\u{201D}, \u{201C}b\u{201D}, "
                + "\u{201C}c\u{201D} and 2 more to the moved project: " + several)   // round 6j (class T): M46c''
        #expect(AppStore.convertIntoControlFailedText(projectName: "Demo", reason: AppStore.convertDestinationTakenReason)
            == "Convert to Nucleic Control failed, and the original was left untouched: Nucleic couldn't move its copy of "
                + "\u{201C}Demo\u{201D} into Nucleic Control (a folder of that name appeared in Nucleic Control meanwhile). "
                + "The copy Nucleic made in its own data folder is removed now or at Nucleic's next start.")
        #expect(AppStore.moveStoppedContainerRunningText(projectName: "Demo")
            == "Nucleic didn't move \u{201C}Demo\u{201D}: the sandbox of one of its chats, or of a project around it, "
                + "didn't stop when Nucleic asked, and it could still change the files while they are copied. Nothing was "
                + "copied or moved. Try again in a moment; if it keeps happening, restart Nucleic first.")
        #expect(AppStore.convertStagingAcrossVolumesText(projectName: "")
            == "Nucleic didn't convert this project to Nucleic Control: Nucleic makes the copy in its own data folder "
                + "first and moves it into Nucleic Control in one step, which works only when both are on the same disk, "
                + "and here Nucleic's data folder is on another disk than your home folder. Nothing was copied, and the "
                + "project stays where it is.")
        #expect(AppStore.moveOriginalNotRemovedText(newRoot: "/n/p", oldRoot: "/o/p", reason: "Permission denied")
            == "Moved to /n/p, but the original at /o/p couldn't be removed: Permission denied. Nucleic no longer uses "
                + "it; move it to the Trash when you no longer need it.")
        #expect(AppStore.gitMenuHelp == "Merge this chat's work, open a pull request, or show its folder")

        // T6h-21: names escaped and bounded.
        #expect(AppStore.moveFolderNotPlainText(projectName: "a\u{202E}b").hasPrefix(
            "Nucleic didn't move \u{201C}a\\u{202E}b\u{201D}: "))
        #expect(GitRecoveryPresentation.projectName(
            forRepository: "/p/.git", in: [GitRecoveryProject(name: "a\u{1B}b \u{201C}q\u{201D}", rootPath: "/p")])
            == "a\\u{1B}b \\u{201C}q\\u{201D}")

        // M72 … M80, M90 (End Rebase).
        #expect(HostGitRecoveryTexts.endRebaseConfirmTitle(chat: "Fix the parser")
            == "End the stopped rebase in the chat \u{201C}Fix the parser\u{201D}?")
        #expect(HostGitRecoveryTexts.endRebaseConfirmText(folder: "/tmp/w/chat-1")
            == "Nucleic ends the rebase in the folder \u{201C}chat-1\u{201D} without bringing back the changes git set "
                + "aside (they stay in the repository's stash list) and points the folder back at its branch. No file in "
                + "the folder changes; the chat's agent can then resolve or undo what the rebase left.")   // round 6j (class T): M73
        #expect(HostGitRecoveryTexts.endRebaseRefusedText
            == "Nucleic didn't end the rebase: the folder this item names is not a chat worktree Nucleic set up for this "
                + "branch, or the rebase in progress there is no longer the one this item describes. Nothing was changed. "
                + "Choose Acknowledge to remove the item; the chat's agent can end its own rebase.")   // round 6j (class T): M74'
        #expect(HostGitRecoveryTexts.endRebaseHeadNotRestoredText(reason: "fatal: bad\nref")
            == "Nucleic ended the rebase (the set-aside changes are in the repository's stash list), but couldn't put the "
                + "folder back on its branch: fatal: bad ref. The chat's agent can switch it back.")   // round 6j (class T): M75'
        #expect(HostGitRecoveryTexts.endRebaseNotAcknowledgedText
            == "Nucleic ended the rebase, but couldn't mark this item as settled. Choose Acknowledge, or restart Nucleic.")
        // Round 6j (new): M76b, the joined form's second half (leading space), M69b, M91, M95, and M72' for an empty title.
        #expect(HostGitRecoveryTexts.endRebaseAlsoNotAcknowledgedText
            == " Nucleic also couldn't mark this item as settled: choose Acknowledge, or restart Nucleic.")
        #expect(HostGitRecoveryTexts.endRebaseConfirmTitle(chat: " \n\t")
            == "End the stopped rebase in this chat?")
        #expect(HostGitRecoveryTexts.endRebaseConfirmTitle(chat: "")
            == "End the stopped rebase in this chat?")
        #expect(AppStore.convertStagingFailedText(projectName: "Demo", reason: "Too many levels of symbolic links")
            == "Nucleic didn't convert \u{201C}Demo\u{201D} to Nucleic Control: it couldn't prepare its copy in its own "
                + "data folder (Too many levels of symbolic links). Nothing was copied, and the project stays where it is.")
        #expect(HostGitChatBranchMoved.text
            == "Nucleic didn't ship this chat's work: its branch changed after Nucleic read it (its agent may have "
                + "committed meanwhile), so Nucleic didn't rebase it. Nothing was rebased or merged. Ship again when the "
                + "chat is ready.")
        #expect(HostGitChatBranchMoved().description == HostGitChatBranchMoved.text)
        #expect(HostGitChatBranchMoved().errorDescription == HostGitChatBranchMoved.text)
        #expect(TerminalStartCaution.startConfirmTitle == "Start a terminal in this chat's folder?")
        #expect(HostGitRecoveryTexts.endRebaseNoBranchText
            == "Nucleic didn't end the rebase: this item names no branch Nucleic can point the folder back at, so ending "
                + "it would leave the folder on no branch. Nothing was changed. The chat's agent can end the rebase.")   // round 6j (class T): M77'
        #expect(HostGitRecoveryTexts.endRebaseSummary(source: "nucleic/chat-1")
            == "A ship's rebase of nucleic/chat-1 stopped in its chat's folder with changes set aside. End Rebase ends it "
                + "without bringing them back (they stay in the repository's stash list) and puts the folder back on its "
                + "branch; the files stay as they are for the chat's agent.")
        #expect(HostGitRecoveryTexts.endRebaseNoChatSummary(source: "nucleic/chat-1")
            == "A ship's rebase of nucleic/chat-1 stopped with changes set aside in a folder that isn't the folder of one "
                + "of this project's chats, so Nucleic offers no action for it. If it is the project's own folder, ask "
                + "the agent of one of this project's chats to end the rebase there; then choose Acknowledge to remove "
                + "the item.")   // round 6j (class T): M90'; round 6k (class T, W6-4): M90''
        #expect(GitRecoveryPresentation.acknowledgeConfirmationText(endsRebase: true)
            == "Nucleic stops holding up git operations for this item and won't offer End Rebase for it again. The rebase "
                + "stays stopped in the chat's folder until the chat's agent ends it.")   // round 6j (class T): M80'
        // Round 6j (M79'): a long branch is shown at most 60 code points (then "…"), so the row stays short.
        let longBranch = String(repeating: "b", count: 200)
        let row = HostGitRecoveryTexts.endRebaseSummary(source: longBranch)
        #expect(row.contains(String(repeating: "b", count: 60) + "\u{2026}") && !row.contains(String(repeating: "b", count: 61)))
        // The words around the branch are about 250 code points (so the plan's "< 300" cannot hold with any name worth
        // showing); with the branch cut at 60 the row is under 330, where a 120-code-point name made it about 370.
        #expect(row.unicodeScalars.count < 330)
        #expect(HostGitRecoveryTexts.endRebaseNoChatSummary(source: longBranch)
            .contains(String(repeating: "b", count: 60) + "\u{2026}"))
        let m86 = "Nucleic stops holding up git operations for this item and won't try to finish it. Nothing in the "
            + "repository is changed. To see the repository's state first, ask the agent of one of this project's chats to "
            + "show it to you."
        #expect(GitRecoveryPresentation.acknowledgeConfirmationText(endsRebase: false) == m86)
        #expect(GitRecoveryPresentation.acknowledgeConfirmationMessage == m86)

        // M82, M83, M83a, M84, M89.
        #expect(HostGitRefusal.carriedPatchNoteTail == "Ask this chat's agent to apply it.")
        #expect(HostGitRefusal.branchDeleteFailedNoReason == "git couldn't delete the branch and gave no reason.")
        #expect(HostGitRefusal.gitWordsLabel("  error: x\n") == "git reported: \u{201C}error: x\u{201D}")
        let described = Self.gitErrors.map { "\($0)" }
        #expect(described == [
            "git couldn't be started",
            "git reported: \u{201C}error: failed to push some refs\u{201D}",
            "git stopped with status 1 and gave no reason",
            "git didn't finish in time",
            "this folder is not a git repository",
            "git couldn't find the base: git reported: \u{201C}fatal: bad revision\u{201D}",
            "the folder has uncommitted changes",
            "a worktree already exists there",
        ])
        #expect(TerminalStartCaution.startTitle == "This chat's terminal isn't started")
        #expect(TerminalStartCaution.startDetail == "Agents can change this folder, including the git settings a shell "
            + "prompt reads. Start the terminal only when you need it.")
        #expect(TerminalStartCaution.startButton == "Start Terminal")
    }

    // MARK: The shared declarations (section 4.1)

    @Test func sharedDeclarationsHaveTheirPlannedShape() throws {
        // `provesNothingWasWritten`: false exactly for the capture limit and the unsaved settings change.
        let refusals = HostGitTextsRoundSixGTests.refusals()
            + [.settingsChangeNotSaved(repositoryHash: "0badc0de"), .outputTooLarge]
        for refusal in refusals {
            let expected: Bool
            switch refusal {
            case .outputTooLarge, .settingsChangeNotSaved: expected = false
            default: expected = true
            }
            #expect(refusal.provesNothingWasWritten == expected, "\(refusal)")
        }
        #expect(refusals.contains(.outputTooLarge) && refusals.contains(.cloneAcrossVolumes))

        // `isSetupReserveFailure`: M54 of both verbs and any errno, with or without its line break; nothing else.
        for verb in HostGitSetupVerb.allCases {
            for code in [EACCES, ENOSPC, EEXIST] {
                let m54 = HostGitRefusal.setupReserveFailedStderr(verb: verb, code: code)
                #expect(HostGitRefusal.isSetupReserveFailure(m54), "\(verb) \(code)")
                #expect(HostGitRefusal.isSetupReserveFailure(String(m54.dropLast())), "\(verb) \(code)")
                #expect(!HostGitRefusal.isSetupReserveFailure(m54 + "fatal: more\n"))
                #expect(!HostGitRefusal.isSetupReserveFailure(HostGitRefusal.setupMoveFailedStderr(verb: verb, code: code)))
            }
        }
        #expect(!HostGitRefusal.isSetupReserveFailure(""))

        // `TerminalStartCaution.shouldAsk`: true only with no running shell, not agreed, and inside or no answer.
        for inside in [true, false, nil] as [Bool?] {
            for running in [false, true] {
                for agreed in [false, true] {
                    let expected = !running && !agreed && inside != false
                    #expect(TerminalStartCaution.shouldAsk(
                        insideAgentWritableRoot: inside, hasRunningShell: running, agreed: agreed) == expected,
                        "\(String(describing: inside)) \(running) \(agreed)")
                }
            }
        }
        #expect(TerminalStartCaution.needsConfirmation(insideAgentWritableRoot: nil))
        #expect(!TerminalStartCaution.needsConfirmation(insideAgentWritableRoot: false))
        let session = SessionID.generate()
        #expect(!TerminalStartCaution.isAgreed(session))
        TerminalStartCaution.agree(session)
        #expect(TerminalStartCaution.isAgreed(session))
        #expect(!TerminalStartCaution.isAgreed(SessionID.generate()))

        // The log rows' levels (C-7).
        let capture = HostGitLogCapture()
        HostGitNotices.$testCapture.withValue(capture) {
            for token in ["hostgit.carry.refused", "hostgit.carry.patch", "hostgit.carry.paths", "hostgit.convert.staged",
                          "hostgit.terminal.start"] {
                HostGitNotices.log(token + " repo=0badc0de", dedupeKey: nil)
            }
        }
        #expect(capture.lines.map { $0.level } == ["notice", "notice", "notice", "notice", "info"])

        // `agentsRunOnHost`, `withAgentRoute`, `addingFixedRoots`, and the host-run set in `==`.
        let plain = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: ["/r"], exemptCommonDirectories: [])
        let hostRun = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: ["/r"], exemptCommonDirectories: [],
            hostRunRepositoryHashes: ["h"])
        #expect(!plain.agentsRunOnHost(repositoryHash: "h") && hostRun.agentsRunOnHost(repositoryHash: "h"))
        #expect(!hostRun.agentsRunOnHost(repositoryHash: nil))
        #expect(plain != hostRun && !plain.hasSameBytes(as: hostRun))
        #expect(HostGitRefusal.withAgentRoute("A. B.", whatHappened: "A.", repositoryHash: nil) == "A. B.")
        let added = hostRun.addingFixedRoots(["/r", "", "/s", "/s"])
        #expect(added.agentWritableRoots == ["/r", "/s"])
        #expect(added.hostRunRepositoryHashes == ["h"])
        #expect(added.isInsideAgentWritableRoot("/s/x"))
        #expect(hostRun.addingFixedRoots(["/r"]).hasSameBytes(as: hostRun))
        #expect(HostGitTrustOwners.union([plain, hostRun]).hostRunRepositoryHashes == ["h"])
        // Round 6j (class T additions): `routeKey(forWorkTree:)`, its key, `HostGitChatBranchMoved`, M95. A work tree outside
        // every agent-writable folder gets the key (and the key reads as host-run), one inside gets nil, an empty one nil.
        #expect(HostGitRefusal.outsideAgentFoldersRouteKey == "route:outside-agent-folders")
        let rooted = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: ["/nucleic-tests-route/r"], exemptCommonDirectories: [])
        HostGitTrust.$override.withValue(rooted) {
            #expect(HostGitRefusal.routeKey(forWorkTree: "/nucleic-tests-route/r/wt") == nil)
            #expect(HostGitRefusal.routeKey(forWorkTree: "/nucleic-tests-route/elsewhere") == HostGitRefusal.outsideAgentFoldersRouteKey)
            #expect(HostGitRefusal.routeKey(forWorkTree: "") == nil)
            #expect(HostGitTrust.current.agentsRunOnHost(repositoryHash: HostGitRefusal.outsideAgentFoldersRouteKey))
            #expect(!HostGitTrust.current.agentsRunOnHost(repositoryHash: nil))
        }
        #expect(HostGitChatBranchMoved().description == HostGitChatBranchMoved.text)
        #expect(!HostGitChatBranchMoved.text.contains("finished") && !HostGitChatBranchMoved.text.contains("while git ran"))
        #expect(TerminalStartCaution.startConfirmTitle != AppStore.hostGitOpenTerminalWarningTitle)
        #expect(HostGitTrustSnapshot.baseRoots(controlBase: "/nonexistent-6i0/cb", sessionsRoot: "/nonexistent-6i0/s")
            == ["/nonexistent-6i0/cb", "/nonexistent-6i0/s"])
    }

    /// H3-D175: a merge decides the host-run hashes of its own projects only (a merge with one project never forgets the
    /// others); a project switched into its sandbox leaves the set; Nucleic Control never enters it.
    @Test func theHostRunSetFollowsEachMergedProject() throws {
        let hex = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let raw = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6i0-\(hex)")
        for name in ["control", "sessions", "one", "two"] {
            try FileManager.default.createDirectory(atPath: raw + "/" + name, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(atPath: raw) }
        guard let resolved = realpath(raw, nil) else { throw CocoaError(.fileNoSuchFile) }
        let base = String(cString: resolved)
        free(resolved)
        func project(_ name: String, sandboxed: Bool) -> Project {
            Project(name: name, rootPath: base + "/" + name, defaultBranch: "main",
                    sandbox: sandboxed ? ProjectSandbox(enabled: true) : nil)
        }
        let one = HostGitNotices.repositoryHash(commonDirectory: base + "/one/.git")
        let two = HostGitNotices.repositoryHash(commonDirectory: base + "/two/.git")
        // Round 6j (class T, supervisor's grant): the project that turns its sandbox on is the SAME `Project` value with its
        // sandbox switched on (it keeps its id in the app); the host-run holders are recorded by project id (P3). Every
        // expectation below is unchanged.
        let oneProject = project("one", sandboxed: false)
        let first = HostGitTrustSnapshot.make(
            projects: [oneProject], controlBase: base + "/control", sessionsRoot: base + "/sessions")
        #expect(first.hostRunRepositoryHashes.contains(one))
        let both = first.merging(projects: [project("two", sandboxed: false)])
        #expect(both.hostRunRepositoryHashes.isSuperset(of: [one, two]))
        var oneSandboxed = oneProject
        oneSandboxed.sandbox = ProjectSandbox(enabled: true)
        let switched = both.merging(projects: [oneSandboxed])
        #expect(!switched.hostRunRepositoryHashes.contains(one))
        #expect(switched.hostRunRepositoryHashes.contains(two))
        var disabled = project("two", sandboxed: true)
        disabled.sandbox?.enabled = false
        #expect(switched.merging(projects: [disabled]).hostRunRepositoryHashes.contains(two))
        #expect(HostGitTrustSnapshot.chatsRunOnHost(disabled))
        #expect(!HostGitTrustSnapshot.chatsRunOnHost(project("one", sandboxed: true)))
    }

    // MARK: Helpers

    /// `text` cut into sentences at ". ", "? " and "! " (the texts' own punctuation).
    static func sentences(of text: String) -> [String] {
        var result: [String] = []
        var current = ""
        let scalars = Array(text)
        for (index, character) in scalars.enumerated() {
            current.append(character)
            if ".?!".contains(character), index + 1 < scalars.count, scalars[index + 1] == " " {
                result.append(current)
                current = ""
            }
        }
        if !current.isEmpty { result.append(current) }
        return result.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Where an imperative "check " starts in `lower` (a lower-cased sentence): at its start, or after "otherwise ",
    /// "then " or "; ".
    static func imperativeCheck(in lower: String) -> String.Index? {
        if lower.hasPrefix("check ") { return lower.startIndex }
        for marker in ["otherwise check ", "then check ", "; check "] {
            if let range = lower.range(of: marker) { return range.lowerBound }
        }
        return nil
    }
}

// MARK: - S-1(3): the routes question asks every spelling

@MainActor
@Suite("Host git routes question, round 6i", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct HostGitRoutesRoundSixITests {
    /// A folder inside an agent-writable root, reached through a link below the root and asked in macOS's `/var`
    /// spelling (`NSTemporaryDirectory()`'s), is inside for the Remotes card and the Terminal decisions.
    /// macOS only (the `/var` link).
    /// Revert that fails it (row i-routes): AppStore+HostGit.swift, `hostGitIgnoresRepositoryRoutes` back to integration
    /// 6c's P-a body (`trust.isInsideAgentWritableRoot(GitWorktreeManager.canonical(root)) ||
    /// trust.isInsideAgentWritableRoot(HostGitLocationResolver.linkFreePath(root, trust: trust) ?? root)`): `canonical`
    /// follows the link into the outside folder and the failed walk falls back to the raw `/var` spelling, both outside.
    @Test func aLinkedFolderSpelledWithVarIsInsideForTheRoutes() throws {
        #if os(macOS)
        let hex = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let raw = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6i0-\(hex)")
        try FileManager.default.createDirectory(atPath: raw + "/R", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: raw + "/O", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: raw) }
        func real(_ path: String) throws -> String {
            guard let resolved = realpath(path, nil) else { throw CocoaError(.fileNoSuchFile) }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let root = try real(raw + "/R")
        let outside = try real(raw + "/O")
        try FileManager.default.createSymbolicLink(atPath: root + "/w", withDestinationPath: outside)
        let asked = raw + "/R/w/x"
        #expect(!asked.hasPrefix(root), "NSTemporaryDirectory is not in its /var spelling here")
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(),
            transcriptsDir: URL(fileURLWithPath: raw + "/transcripts", isDirectory: true)
        ) { _ in ScriptedBackend { _, _ in } }
        let trust = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: [root], exemptCommonDirectories: [])
        HostGitTrust.$override.withValue(trust) {
            #expect(store.hostGitIgnoresRepositoryRoutes(root: asked))
            #expect(store.hostGitIgnoresRepositoryRoutes(root: root + "/w/x"))
            #expect(!store.hostGitIgnoresRepositoryRoutes(root: outside))
        }
        #endif
    }
}
