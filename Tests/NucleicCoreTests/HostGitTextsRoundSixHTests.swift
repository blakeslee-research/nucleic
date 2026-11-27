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

// Round 6h, writer W0 (plan `.orchestra-notes/h3-6h-plan.md`, sections 3, 4 W0 and 7; review Z, Z6g-1 … Z6g-9; H3-D159,
// replacing H3-D142): an agent in a sandbox can write everything in its project's folders, `.git` included, so no option
// makes a terminal command safe there. No text the app shows gives the user a git or git-lfs command, a shell command, or
// sends the user to a terminal. A text names one way out instead: an app action, the agent of one of the project's chats
// in its sandbox (the only place a git command may appear: right after `HostGitRefusal.agentCommandLead`, followed by
// `agentSandboxReason`), or a Finder step on one named item. The centre of the suite is one generic walk over every text
// the app can show (the round-6g corpus, `HostGitTextsRoundSixGTests.corpus()`, extended with this round's texts). The
// suite reaches pure functions only.

@Suite("Host git texts, round 6h")
struct HostGitTextsRoundSixHTests {
    typealias Sample = HostGitTextsRoundSixGTests.Sample

    /// The two texts of the "Open in Terminal" confirmation (H3-D171 as decided by the supervisor: ask first, do not
    /// hide). They name Terminal on purpose: they warn about the one place the app itself opens a terminal. They are the
    /// ONE exception to "no text speaks of a terminal", named here by their identifiers, never by a pattern.
    static let openTerminalWarning: Set<String> = [
        AppStore.hostGitOpenTerminalWarningTitle, AppStore.hostGitOpenTerminalWarningText,
    ]

    // MARK: The corpus

    /// The round-6g corpus (every refusal, banner, recovery, presentation and store text, every parameter combination)
    /// and the list refusal, plus every text this round adds or whose parameters it extends.
    static func corpus() -> [Sample] {
        var samples = HostGitTextsRoundSixGTests.corpus() + HostGitTextsRoundSixGTests.otherTexts()
        func add(_ label: String, _ text: String) { samples.append(Sample(label: label, text: text)) }

        add("M44c", AppStore.moveRecordGoneText(newRoot: "/n/p", oldRoot: "/o/p"))
        add("M44d", AppStore.moveRecordElsewhereText(newRoot: "/n/p", oldRoot: "/o/p"))
        for count in [1, 2, 3] {
            add("M46c \(count)", AppStore.moveWorktreesNotRelinkedText(newRoot: "/n/p", count: count))
        }
        for name in ["Demo", "", " \u{201C}x\u{201D} "] {
            add("M46d \(name)", AppStore.moveFolderNotPlainText(projectName: name))
            add("M55 \(name)", AppStore.moveIntoAgentFolderText(projectName: name))
        }
        add("M49c", HostGitRecoveryTexts.journalEntryChangedNewerBuild)
        add("M51", HostGitRefusal.settingsChangeNotSaved(repositoryHash: "x").description)
        add("M52", HostGitRecoveryTexts.endRebaseAction)
        add("M53", AppStore.cloneDestinationExistsText(destination: "/tmp/a b"))
        for verb in HostGitSetupVerb.allCases {
            for code in [EACCES, EEXIST, ENOSPC] {
                add("M54 \(verb) \(code)", HostGitRefusal.setupReserveFailedStderr(verb: verb, code: code))
                add("set-up move \(verb) \(code)", HostGitRefusal.setupMoveFailedStderr(verb: verb, code: code))
            }
        }
        for occasion in HostGitCommitOccasion.allCases {
            for folder in [nil, HostGitRefusal.folderName(of: "/tmp/w"), HostGitRefusal.folderName(of: "/tmp/x\ny`z")]
                as [String?] {
                for state in [nil, "it is on \u{201C}x\u{201D}, where Nucleic expects the branch \u{201C}main\u{201D}"]
                    as [String?] {
                    for branchMoved in [false, true] {
                        for journaled in [false, true] {
                            add("M17c \(occasion) \(branchMoved) \(journaled)", HostGitRefusal.unexpectedHeadAfterCallText(
                                occasion: occasion, subject: "this repository", folder: folder, state: state,
                                branchMoved: branchMoved, journaled: journaled))
                        }
                    }
                }
            }
        }
        for step in HostGitLinkedFolderStep.allCases {
            for subject in ["this project", "\u{201C}Demo\u{201D}"] {
                add("M29 \(step)", HostGitRefusal.linkedFolderText(step, subject: subject))
            }
        }
        add("M20", HostGitNoticeTexts.globalConfigIgnored(subject: "\u{201C}Demo\u{201D}"))
        add("M40", GitRecoveryPresentation.newerBuildDiscardWarning)
        for entry in [nil, [0xFF], [0x61, 0xFF]] as [[UInt8]?] {
            for count in [1, 3] {
                add("NotUTF8", GitNameList.NotUTF8(command: "ls-files -z", entry: entry, count: count).description)
                add("NotUTF8 diff", GitNameList.NotUTF8(command: "diff --name-only", entry: entry, count: count)
                    .description)
            }
        }
        for name in ["Demo", ""] {
            for kind in HostGitNotice.Kind.allCases {
                for verb in ["init", "clone", "push", "commit", "stash", "merge", "branch-after", "branch-moved"] {
                    add("banner F3 \(kind) \(verb)", AppStore.hostGitNoticeText(
                        HostGitNotice(kind: kind, commonDirectory: "/nucleic-tests/6h/.git",
                                      workTree: "/nucleic-tests/6h/w", redactedKeys: [], verb: verb, detail: nil),
                        projectName: name, isNucleicControlled: false))
                }
            }
        }
        for text in openTerminalWarning { add("open terminal warning", text) }
        return samples
    }

    /// The closed backtick spans of `text`, each with the text right before its opening backtick.
    static func spans(in text: String) -> [(before: String, span: String)] {
        let pieces = text.components(separatedBy: "`")
        guard pieces.count >= 3 else { return [] }
        var result: [(before: String, span: String)] = []
        var before = pieces[0]
        for index in stride(from: 1, to: pieces.count - 1, by: 2) {
            result.append((before: before, span: pieces[index]))
            before += "`" + pieces[index] + "`" + pieces[index + 1]
        }
        return result
    }

    /// A span that holds a git or git-lfs command: `git`, `git …` or `git-lfs…`.
    static func isGitCommand(_ span: String) -> Bool {
        span == "git" || span.hasPrefix("git ") || span.hasPrefix("git-lfs")
    }

    /// The spans that come right after the agent lead (the commands for the agent).
    static func agentCommands(in text: String) -> [String] {
        spans(in: text).filter { $0.before.hasSuffix(HostGitRefusal.agentCommandLead) }.map(\.span)
    }

    // MARK: The generic walk (H3-D159)

    /// Every backticked git or git-lfs command in every text comes right after the agent lead. FAILS on round 6g's texts:
    /// every guarded command of M3 (refusal and both banners), M10 (`split-index`), M15, M16, M16b, M16b-rebase, M21, M23,
    /// M24, M25 and M34 was for the user.
    @Test func everyGitCommandIsForTheAgent() {
        var walked = 0
        for sample in Self.corpus() {
            for (before, span) in Self.spans(in: sample.text) where Self.isGitCommand(span) {
                walked += 1
                #expect(before.hasSuffix(HostGitRefusal.agentCommandLead), "\(sample.label): `\(span)`")
            }
        }
        // The walk saw the agent's commands (M3, M10, M15, M16, M16b, M21, M23, M24, M25, M34 at least).
        #expect(walked > 20)
    }

    /// No text speaks of a terminal, in any letter case. The one exception: the two texts of the "Open in Terminal"
    /// confirmation (`openTerminalWarning`, by identifier). FAILS on round 6g's texts: M15, M16, M16b, M16b-rebase, M34,
    /// every text M50 was appended to (M4, both M6, M12, M13, M14, M14b, M28, `gitLFSMissing`, `shallowWriteInProfile`,
    /// `verbRefusedInProfile`, `partialCloneWrite`, `general`, the `init` banner), F3, M10's default, `NotUTF8`.
    @Test func noTextSpeaksOfATerminal() {
        var excepted = 0
        for sample in Self.corpus() {
            if Self.openTerminalWarning.contains(sample.text) {
                excepted += 1
                continue
            }
            #expect(!sample.text.lowercased().contains("terminal"), "\(sample.label): \(sample.text)")
        }
        #expect(excepted == 2)
    }

    /// No span gives a shell command, and no text holds the guard prefix of round 6g. (`core.hooksPath` alone stays
    /// allowed: M18 names the user's own setting; the guard's form is `core.hooksPath=`.) FAILS on round 6g's texts (every
    /// guarded command held `--no-pager` and `core.hooksPath=/dev/null`).
    @Test func noTextGivesAShellCommand() {
        let shell = ["rm ", "mv ", "cp ", "ln ", "chmod", "chown", "sudo", "cd ", "touch ", "find "]
        for sample in Self.corpus() {
            for (_, span) in Self.spans(in: sample.text) {
                for command in shell {
                    #expect(!span.hasPrefix(command), "\(sample.label): `\(span)`")
                }
            }
            #expect(!sample.text.contains("--no-pager"), "\(sample.label)")
            #expect(!sample.text.contains("core.hooksPath="), "\(sample.label)")
            #expect(!sample.text.contains("core.fsmonitor=false"), "\(sample.label)")
        }
    }

    /// The agent's commands are plain and fixed: no name or path an agent could choose (no curly quotation mark, no
    /// backslash, no `/` but in exactly `refs/heads/`, M21), and no option of the old guard. Pin.
    @Test func agentCommandsCarryNoNameOrPath() {
        var seen: Set<String> = []
        for sample in Self.corpus() {
            for command in Self.agentCommands(in: sample.text) {
                seen.insert(command)
                #expect(Self.isGitCommand(command), "\(sample.label): `\(command)`")
                for banned in ["\u{201C}", "\u{201D}", "\\", " -c ", "--no-pager"] {
                    #expect(!command.contains(banned), "\(sample.label): `\(command)`")
                }
                #expect(!command.replacingOccurrences(of: "refs/heads/", with: "").contains("/"),
                        "\(sample.label): `\(command)`")
            }
        }
        #expect(seen == [
            "git worktree repair", "git repack -a -d", "git pack-refs --all", "git refs migrate --ref-format=files",
            "git symbolic-ref HEAD refs/heads/", "git lfs prune", "git merge --quit", "git rebase --quit",
            "git update-index --no-split-index",
        ])
    }

    /// Every text that gives the agent a command also says why that is safe. Pin.
    @Test func everyAgentCommandIsFollowedByItsReason() {
        for sample in Self.corpus() where sample.text.contains(HostGitRefusal.agentCommandLead) {
            let reason = " " + HostGitRefusal.agentSandboxReason
            #expect(sample.text.contains(reason), "\(sample.label)")
            // After the last command, not before it.
            if let last = sample.text.range(of: HostGitRefusal.agentCommandLead, options: .backwards),
               let said = sample.text.range(of: reason, options: .backwards) {
                #expect(last.upperBound < said.lowerBound, "\(sample.label)")
            }
        }
    }

    /// M50 is gone from every text. FAILS on round 6g's texts (M50 was appended to fifteen of them).
    @Test func theOldCautionIsGone() {
        for sample in Self.corpus() {
            #expect(!sample.text.contains("read the `config` file in the repository's `.git` folder with a text editor"),
                    "\(sample.label)")
            #expect(!sample.text.contains("Before you run git there"), "\(sample.label)")
        }
    }

    /// A Finder step acts on one named item only: M29 moves the one link (never the folder it points to), M49a the one
    /// item `nucleic-operations`, the `init` banner the one `.git` entry or link.
    @Test func everyFinderStepNamesOneItem() {
        func count(_ needle: String, in text: String) -> Int { text.components(separatedBy: needle).count - 1 }
        for step in [HostGitLinkedFolderStep.worktree, .chatStart, .removal, .restore, .trunk] {
            let text = HostGitRefusal.linkedFolderText(step, subject: "this project")
            #expect(count(HostGitRefusal.finderTrashLink, in: text) == 1, "\(step)")
            #expect(count(HostGitRefusal.finderShowHidden, in: text) == 1, "\(step)")
            // Round 6i (class T, T6h-10): `.trunk` and `.restore` say "Move that link to the Trash" before the Finder
            // step, which names the Trash again; both are about the one link.
            let linkSteps = step == .trunk || step == .restore
            #expect(count("to the Trash", in: text) == (linkSteps ? 2 : 1), "\(step)")
            if linkSteps { #expect(count("Move that link to the Trash", in: text) == 1, "\(step)") }
            #expect(!text.contains("move the folder it points to") && !text.contains("move that folder"), "\(step)")
        }
        // The removal text warns against the one move that would hand the agent a folder of its choosing.
        #expect(HostGitRefusal.linkedFolderText(.removal, subject: "this project")
            .contains("Don't move the folder the link points to into the project: an agent may have chosen it."))
        let m49a = HostGitRecoveryTexts.journalFolderUnreadable(reason: "R")
        #expect(Set(Self.spans(in: m49a).map(\.span)) == ["nucleic-operations", ".git"])
        #expect(m49a.contains("move that one item to the Trash"))
        #expect(m49a.contains("drag `nucleic-operations` to the Trash"))
        #expect(count("to the Trash", in: m49a) == 2)
        let initText = AppStore.hostGitNoticeText(
            HostGitNotice(kind: .locationRefused, commonDirectory: nil, workTree: nil, redactedKeys: [], verb: "init",
                          detail: nil),
            projectName: "", isNucleicControlled: true)
        #expect(initText.contains("move that `.git` entry or link to the Trash"))
        // Round 6i (class T, T6h-20): the second "to the Trash" is the sentence on what trashing `.git` removes.
        #expect(count("to the Trash", in: initText) == 2)
        #expect(initText.contains("Moving a `.git` folder to the Trash removes that repository's history"))
    }

    /// The new texts and constants hold no path, hash or value of their own: a path appears only where the caller passes
    /// one (the user's own destination and places, M44c, M44d, M46c, M47, M53), and the stderr lines are one line each.
    @Test func newTextsHoldNoPathHashOrValue() {
        let hash = "0badc0de"
        var plain = [
            AppStore.moveFolderNotPlainText(projectName: "Demo"), AppStore.moveIntoAgentFolderText(projectName: "Demo"),
            HostGitRecoveryTexts.journalEntryChangedNewerBuild,
            HostGitRefusal.settingsChangeNotSaved(repositoryHash: hash).description,
            HostGitRecoveryTexts.endRebaseAction, HostGitRefusal.agentCommandLead, HostGitRefusal.agentSandboxReason,
            HostGitRefusal.finderTrashLink, HostGitRefusal.finderShowHidden,
            AppStore.hostGitOpenTerminalWarningTitle, AppStore.hostGitOpenTerminalWarningText,
            HostGitRecoveryTexts.journalFolderUnreadable(reason: "permission denied"),
        ]
        for occasion in HostGitCommitOccasion.allCases {
            for branchMoved in [false, true] {
                for journaled in [false, true] {
                    plain.append(HostGitRefusal.unexpectedHeadAfterCallText(
                        occasion: occasion, subject: "\u{201C}Demo\u{201D}", branchMoved: branchMoved, journaled: journaled))
                }
            }
        }
        for text in plain {
            #expect(!text.contains("/"), "\(text)")
            #expect(!text.contains(hash), "\(text)")
            #expect(!text.contains("\n"), "\(text)")
        }
        let placed: [(String, [String])] = [
            (AppStore.moveRecordGoneText(newRoot: "/n/p", oldRoot: "/o/p"), ["/n/p", "/o/p"]),
            (AppStore.moveRecordElsewhereText(newRoot: "/n/p", oldRoot: "/o/p"), ["/n/p", "/o/p"]),
            (AppStore.moveWorktreesNotRelinkedText(newRoot: "/n/p", count: 1), ["/n/p"]),
            (AppStore.moveWorktreesNotRelinkedText(newRoot: "/n/p", count: 4), ["/n/p"]),
            (HostGitRefusal.setupLeftoverKeptText(path: "/tmp/copy"), ["/tmp/copy"]),
            (AppStore.cloneDestinationExistsText(destination: "/tmp/a b"), ["/tmp/a b"]),
        ]
        for (text, paths) in placed {
            var rest = text
            for path in paths { rest = rest.replacingOccurrences(of: path, with: "") }
            #expect(!rest.contains("/"), "\(text)")
            #expect(!text.contains("\n"), "\(text)")
            #expect(text.hasSuffix("."), "\(text)")
        }
        for verb in HostGitSetupVerb.allCases {
            for text in [HostGitRefusal.setupReserveFailedStderr(verb: verb, code: EACCES),
                         HostGitRefusal.setupMoveFailedStderr(verb: verb, code: EACCES)] {
                #expect(text.hasPrefix("fatal: ") && text.hasSuffix("\n"), "\(text)")
                #expect(text.dropLast().contains("\n") == false, "\(text)")
                #expect(!text.contains("/"), "\(text)")
            }
        }
    }

    // MARK: The texts word for word (section 7)

    /// Every text this round adds, and every changed text not pinned in another suite, word for word; through the banner
    /// where it has one.
    @Test func newAndChangedTextsArePinned() {
        let lead = "to run this in its sandbox: "
        // Round 6i (class T): M67.
        let reason = " The agent runs it inside the project's sandbox, not with your rights, so the repository's settings "
            + "and hooks can't start programs on your Mac; what it changes in the repository changes the project's folder "
            + "on your Mac too."
        let trash = "in Finder, move the link itself to the Trash (Finder moves a link, not the folder it points to)"
        let hidden = "in Finder, press Shift-Command-Period to see hidden items such as `.git`"
        let demo = "\u{201C}Demo\u{201D}"
        func banner(_ kind: HostGitNotice.Kind, detail: String? = nil, verb: String = "push", name: String = "Demo",
                    controlled: Bool = true) -> String {
            AppStore.hostGitNoticeText(
                HostGitNotice(kind: kind, commonDirectory: "/nucleic-tests/6h/.git", workTree: "/nucleic-tests/6h/w",
                              redactedKeys: [], verb: verb, detail: detail),
                projectName: name, isNucleicControlled: controlled)
        }

        // M44c, M44d, M46c, M46d, M55, M53 (the store's new texts).
        // Round 6i (class T): M44c', M44d', M46c' (count only).
        #expect(AppStore.moveRecordGoneText(newRoot: "/n/p", oldRoot: "/o/p")
            == "Moved to /n/p, but the project was removed from Nucleic while it moved, so Nucleic kept the original at /o/p "
                + "as well. Any of its chats still listed use the new copy. Move a folder to the Trash only when you no "
                + "longer need its chats' work.")
        #expect(AppStore.moveRecordElsewhereText(newRoot: "/n/p", oldRoot: "/o/p")
            == "Moved to /n/p, but the project's place was changed to another folder while it moved, so Nucleic kept the "
                + "original at /o/p as well and left the project's place as it is now. The project's chats use the new copy "
                + "at /n/p: don't move it to the Trash while you keep those chats. Check where the project points; once you "
                + "no longer need the original, move it to the Trash.")
        #expect(AppStore.moveWorktreesNotRelinkedText(newRoot: "/n/p", count: 1)
            == "Moved to /n/p, but Nucleic couldn't relink one of its chats' worktrees to the moved project: git's record "
                + "of it in the project's `.git` folder couldn't be found or read. That chat can't use git any more; its "
                + "files are still in its worktree folder, and removing that chat in Nucleic removes them too.")
        #expect(AppStore.moveWorktreesNotRelinkedText(newRoot: "/n/p", count: 2)
            == "Moved to /n/p, but Nucleic couldn't relink 2 of its chats' worktrees to the moved project: git's records "
                + "of them in the project's `.git` folder couldn't be found or read. Those chats can't use git any more; "
                + "their files are still in their worktree folders, and removing those chats in Nucleic removes them too.")
        #expect(AppStore.moveFolderNotPlainText(projectName: " Demo ")
            == "Nucleic didn't move \(demo): its folder couldn't be opened as a plain folder (it may be a link, or "
                + "something else may be in its place). Nothing was moved.")
        #expect(AppStore.moveIntoAgentFolderText(projectName: "")
            == "Nucleic didn't move this project: the destination lies inside a folder agents can change, and Nucleic "
                + "copies a project there by path, which an agent could redirect. Choose a destination outside the folders "
                + "agents work in.")
        #expect(AppStore.cloneDestinationExistsText(destination: "/tmp/a b")
            == "Can't clone: \u{201C}/tmp/a b\u{201D} already exists. If it is an empty folder that a clone which didn't "
                + "finish left behind, Nucleic removes it at its next start when it can confirm it made it; otherwise move "
                + "it to the Trash if you don't need it.")

        // M51, M52, M49c, M54, the set-up move's stderr.
        let m51 = "Nucleic didn't save this change to the repository's git settings, or saved only part of it: they "
            + "changed while git ran (an agent or another git program wrote the same setting), or Nucleic couldn't lock "
            + "them in time, so Nucleic kept what is there now. Ask the agent of one of this project's chats to show you "
            + "the setting, then try again. If the change renamed or removed a remote, git had already moved or removed "
            + "that remote's branches."   // round 6j (class T): M51''
        #expect(HostGitRefusal.settingsChangeNotSaved(repositoryHash: "0badc0de").description == m51)
        #expect(HostGitRefusal.settingsChangeNotSaved(repositoryHash: "0badc0de").errorDescription == m51)
        #expect(HostGitRecoveryTexts.endRebaseAction == "End Rebase")
        #expect(HostGitRecoveryTexts.journalEntryChangedNewerBuild
            == "A record of an interrupted git operation in this repository, written by a newer version of Nucleic, "
                + "changed after Nucleic listed it, so Nucleic offers no action for it now. Restart Nucleic to list it again.")
        for verb in HostGitSetupVerb.allCases {
            #expect(HostGitRefusal.setupReserveFailedStderr(verb: verb, code: EACCES)
                == "fatal: Nucleic couldn't create the destination folder for the \(verb.rawValue) "
                    + "(\(String(cString: strerror(EACCES)))); nothing was downloaded\n")
            #expect(HostGitRefusal.setupMoveFailedStderr(verb: verb, code: EACCES)
                == "fatal: Nucleic couldn't move the finished \(verb.rawValue) into place "
                    + "(\(String(cString: strerror(EACCES)))); its copy was removed\n")
        }

        // The banners of the wording (F3, M3, `init`, M4, M6, M10, M12, M13).
        let f3 = " Your own git tools would run programs that this repository's settings and hooks name, and agents can "
            + "change those; that includes a shell prompt that shows the git status of the folder it is in. Don't use "
            + "your own git in this repository."
        // Round 6i (class T): M3's banner route (in the project's own folder, no "Otherwise check …"), and F3 for Nucleic
        // Control too (T6h-24): the Control and the non-Control banner are now the same text, both pinned.
        let m3 = "Nucleic stopped running git in \(demo): this chat's worktree no longer points at the project's own git "
            + "folder, so its git settings could come from somewhere else. If you moved the project's folder yourself, or "
            + "the chat's `.git` file was changed, ask the agent of one of this project's chats, working in the project's "
            + "own folder, \(lead)`git worktree repair`.\(reason) If you moved or renamed the chat's own folder, move it "
            + "back where it was: that repair doesn't find a chat folder that moved."   // round 6j (class T): M3''
        #expect(banner(.locationRefused, detail: "pointer-mismatch", verb: "status") == m3 + f3)
        #expect(banner(.locationRefused, detail: "git-entry-not-regular", verb: "status", controlled: false)
            == banner(.locationRefused, detail: "git-entry-not-regular", verb: "status"))
        #expect(banner(.locationRefused, detail: "pointer-mismatch", verb: "status", controlled: false) == m3 + f3)
        #expect(banner(.locationRefused, verb: "status")
            == "Nucleic stopped running git in \(demo): either this chat's worktree no longer points at the project's own "
                + "git folder, or that git folder holds something Nucleic doesn't accept (a link, a shared object store, or "
                + "an unexpected file), so its git settings could come from somewhere else. If you moved the project's "
                + "folder yourself, or the chat's `.git` file was changed, ask the agent of one of this project's chats, "
                + "working in the project's own folder, \(lead)`git worktree repair`.\(reason) If you moved or renamed "
                + "the chat's own folder, move it back where it was: that repair doesn't find a chat folder that "
                + "moved." + f3)   // round 6j (class T): M3''
        #expect(banner(.locationRefused, verb: "init")
            == "Nucleic didn't set up a git repository in this folder: it lies inside a folder agents can change and isn't "
                + "as Nucleic left it (a `.git` entry Nucleic didn't make, or a link on the way to it), so git could take its "
                + "settings from somewhere else. If you put it there yourself, move that `.git` entry or link to the Trash "
                + "(\(hidden); Finder moves a link, not what it points to) and try again; otherwise ask the agent of one of "
                + "this project's chats what put it there. Moving a `.git` folder to the Trash removes that repository's "
                + "history from this folder (it stays in the Trash until you empty it).")
        #expect(banner(.localRemote, detail: "origin")
            == "Nucleic doesn't fetch from or push to a remote that is a folder on this Mac (origin): that folder's own git "
                + "settings and hooks would run. Use an https or ssh address for this remote.")
        #expect(banner(.lfsMissing)
            == "This repository uses Git LFS, but Nucleic couldn't find git-lfs on this Mac. Nucleic didn't push, so the "
                + "remote doesn't get files without their content. Install git-lfs on this Mac, outside the folders agents "
                + "work in, and try again.")
        #expect(banner(.lfsMissing, detail: "endpoint")
            == "This repository uses Git LFS, but its Git LFS server is not one Nucleic contacts (a folder on this Mac). "
                + "Nucleic didn't push, so the remote doesn't get files without their content. Give the repository a Git "
                + "LFS server with an https or ssh address, then try again.")
        #expect(banner(.indexRefused, detail: "split-index", verb: "commit")
            == "Nucleic didn't commit or save changes in \(demo): it uses a split index, which Nucleic can't check. Ask the "
                + "agent of one of this project's chats \(lead)`git update-index --no-split-index`.\(reason) Then try "
                + "again.")
        #expect(banner(.repositoryFilter, detail: "markerf", verb: "commit")
            == "Nucleic didn't commit or save \(demo): some changed files use the repository's own git filter (markerf), "
                + "and Nucleic doesn't run programs a repository's settings name, because agents can change them. Ask the "
                + "agent of one of this project's chats to commit those files. If you wrote that filter "
                + "yourself, define it in your global git config, and Nucleic runs it.")   // round 6j (class T, H3-D189)
        #expect(banner(.partialClone, verb: "checkout")
            == "Nucleic didn't check out files in \(demo): it is a partial clone, and the files it would need are fetched "
                + "from a remote Nucleic doesn't contact this way (a folder on this Mac, or one that needs this repository's "
                + "own network settings). Ask the agent of one of this project's chats to do it, or add a full clone "
                + "(made without `--filter`) as the project instead.")   // round 6j (class T, H3-D189)
        // M14 and M14b: the banner is the refusal's own text with the display name.
        #expect(banner(.stashGitlink, verb: "stash")
            == "Nucleic didn't merge into \(demo): it would first have to set aside the project folder's uncommitted "
                + "changes, and doing that in a repository with a submodule would run git inside the submodule with "
                + "settings agents can change. Ask the agent of one of this project's chats to commit those changes or set "
                + "them aside, then try again.")   // round 6j (class T, H3-D189)
        #expect(banner(.mergeGitlink, verb: "merge") == HostGitRefusal.mergeWithGitlinkText(subject: demo))

        // M16b and M16b-rebase.
        #expect(HostGitRecoveryTexts.autostashKept(subject: "this repository")
            == "Nucleic didn't abort the interrupted merge in this repository by itself: git set changes aside there (an "
                + "autostash), and aborting would bring them back in a repository agents can change. To end the merge "
                + "without bringing them back, ask the agent of the chat that works there \(lead)`git merge --quit`. The "
                + "changes then stay in the repository's stash list, where the agent can show them or bring them back."
                + "\(reason) Nucleic checks again on the next launch.")   // round 6i (class T): M16b' (T6h-14)
        #expect(HostGitRecoveryTexts.rebaseAutostashKept(subject: "this repository", folder: "\u{201C}chat\u{201D}")
            == "Nucleic didn't abort the interrupted rebase in this repository (the folder \u{201C}chat\u{201D}) by itself: "
                + "git set changes aside there (an autostash), and aborting would bring them back in a repository agents "
                + "can change. Choose End Rebase on its item in the list of interrupted git operations (the item appears "
                + "there after Nucleic's next start if it isn't there yet): Nucleic then ends the rebase without bringing "
                + "the changes back (they stay in the repository's stash list) and puts the folder back on its branch "
                + "without changing any file. The files stay as the stopped rebase left them: the chat's agent can resolve "
                + "or undo them, and the chat can't ship until it has.")   // round 6j (class T): M16b-rebase'' (H3-D189)

        // M17c through the banner's new verb.
        let moved = HostGitNotice(
            kind: .operationInProgress, commonDirectory: "/nucleic-tests/6h/.git", workTree: "/nucleic-tests/6h/w",
            redactedKeys: [], verb: "branch-moved", detail: "promote")
        #expect(HostGitNoticeTexts.text(moved, subject: demo, ownTools: "")
            == "Nucleic's git call in \(demo) finished, but the branch it worked on in the worktree (the folder "
                + "\u{201C}w\u{201D}) doesn't hold what Nucleic expected: the branch was moved while git ran, so Nucleic "
                + "can't confirm what git changed. Nucleic didn't undo anything, because undoing could discard work. Ask the "
                + "agent of one of this project's chats to show you that repository's branches, then promote again.")
            // round 6i (class T): M17c' (T6h-8)

        // M29 (the three that changed beyond the Finder sentence) and their banner.
        #expect(HostGitRefusal.linkedFolderText(.removal, subject: "this project")
            == "Nucleic didn't remove this chat's worktree: the folder where this project keeps its worktrees (by default "
                + "the `worktrees` folder inside `.nucleic` in the project) is reached through a link inside the project, "
                + "and Nucleic can't tell a link you made from one an agent made. To remove the chat, remove the link "
                + "(\(trash); \(hidden)), then remove the chat again. Don't move the folder the link points to into the "
                + "project: an agent may have chosen it.")
        // Round 6i (class T): M29 `.restore` and `.trunk` (T6h-10).
        #expect(HostGitRefusal.linkedFolderText(.restore, subject: "this project")
            == "Nucleic didn't restore this chat's worktree: the folder where this project keeps its worktrees (by default "
                + "the `worktrees` folder inside `.nucleic` in the project) is reached through a link inside the project, "
                + "so the worktree would land somewhere else. Move that link to the Trash (\(trash); \(hidden)), then open "
                + "the chat again: Nucleic makes the folder itself.")
        #expect(HostGitRefusal.linkedFolderText(.trunk, subject: "this project")
            == "Nucleic didn't set up the shared working copy of this project (the `trunk` folder inside `.nucleic` in the "
                + "project): the `.nucleic` folder is reached through a link inside the project, so the working copy would "
                + "land somewhere else. Move that link to the Trash (\(trash); \(hidden)), then try again: Nucleic makes a "
                + "new `.nucleic` folder itself.")
        for step in HostGitLinkedFolderStep.allCases {
            #expect(banner(.linkedFolder, detail: step.rawValue) == HostGitRefusal.linkedFolderText(step, subject: demo))
        }

        // `NotUTF8` (RA-6).
        #expect(GitNameList.NotUTF8(command: "ls-files -z").description
            == "Nucleic didn't use the list of files from git (`ls-files -z`): the name of a file in it is not valid "
                + "UTF-8, and Nucleic can't pass such a name back to git. Ask the agent of one of this project's chats to "
                + "rename or remove that file, then try again.")   // round 6j (class T, H3-D189)

        // The "Open in Terminal" confirmation (H3-D171 as decided by the supervisor).
        #expect(AppStore.hostGitOpenTerminalWarningTitle == "Open Terminal in this chat's folder?")
        #expect(AppStore.hostGitOpenTerminalWarningText
            == "The agent of this chat can change every file in this folder, including the repository's git settings and "
                + "hooks. A terminal whose prompt shows git information runs git here with those settings as soon as it "
                + "opens, and so does any git command you type; either can start programs the agent chose, with your "
                + "rights. Open it only if you need to, and don't run git in it.")
    }

    // MARK: The shared declarations (section 3)

    /// The four constants, the new fields and verb of `HostGitUnexpectedHead`, the recovery action and the de-duplication
    /// verb have their planned shapes.
    @Test func sharedDeclarationsHaveTheirPlannedShape() {
        #expect(HostGitRefusal.agentCommandLead == "to run this in its sandbox: ")
        #expect(HostGitRefusal.agentSandboxReason   // round 6i (class T): M67
            == "The agent runs it inside the project's sandbox, not with your rights, so the repository's settings and "
                + "hooks can't start programs on your Mac; what it changes in the repository changes the project's folder "
                + "on your Mac too.")
        #expect(HostGitRefusal.finderTrashLink
            == "in Finder, move the link itself to the Trash (Finder moves a link, not the folder it points to)")
        #expect(HostGitRefusal.finderShowHidden
            == "in Finder, press Shift-Command-Period to see hidden items such as `.git`")
        let head = HostGitUnexpectedHead(expected: .branch("main"), found: nil, occasion: .ship, workTree: "/tmp/w")
        #expect(!head.afterCall && !head.branchMoved && !head.journaled)
        #expect(HostGitUnexpectedHead.branchMovedNoticeVerb == "branch-moved")
        #expect(HostGitUnexpectedHead.branchMovedNoticeVerb != HostGitUnexpectedHead.afterCallNoticeVerb)
        var after = head
        after.afterCall = true
        after.branchMoved = true
        after.journaled = true
        #expect(after.description == HostGitRefusal.unexpectedHeadAfterCallText(
            occasion: .ship, subject: "this repository", folder: "\u{201C}w\u{201D}",
            state: "its HEAD is detached, where Nucleic expects the branch \u{201C}main\u{201D}",
            branchMoved: true, journaled: true))
        #expect(after.description.contains("This ship stays in the list of interrupted git operations until you "
            + "acknowledge it."))
        #expect(!HostGitRefusal.unexpectedHeadAfterCallText(occasion: .ship, subject: "x")
            .contains("list of interrupted git operations"))
        #expect(HostGitRecoveryTexts.endRebaseAction == "End Rebase")
        #expect(HostGitRecoveryTexts.journalEntryChangedNewerBuild != HostGitRecoveryTexts.journalEntryChanged)
        #expect(HostGitNotice.Kind.operationInProgress.textVerb("branch-moved") == "branch-moved")
        #expect(HostGitNotice.Kind.operationInProgress.textVerb("branch-after") == "branch-after")
        #expect(HostGitRefusal.settingsChangeNotSaved(repositoryHash: "a")
            != HostGitRefusal.settingsChangeNotSaved(repositoryHash: "b"))
    }
}
