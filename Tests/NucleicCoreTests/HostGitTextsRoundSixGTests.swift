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

// Round 6g, writer W0 (plan `.orchestra-notes/h3-6g-plan.md`, sections 2, 3 W0 and 6; review RD, RD6f-1; H3-D142): every
// git command any text of the app advises starts with the full guard prefix `git --no-pager -c core.hooksPath=/dev/null
// -c core.fsmonitor=false` (plus `--no-ext-diff --no-textconv` for a diff and `--no-deref` for `update-ref`); no text
// advises a command that checks files out or compares work-tree files; a text that sends the user to the terminal without
// a guarded command carries the caution M50. The centre of the suite is one generic walk over every text the app can show
// (every case, verb and parameter combination the text functions accept). The suite reaches pure functions only.
// Round 6h (H3-D159, replacing H3-D142): no text gives the user a git command at all; the five tests of the guarded form
// (`everyAdvisedGitCommandIsGuarded`, `noTextAdvisesAWorkTreeCommand`, `cautionFollowsEveryBareTerminalAdvice`,
// `theCautionIsAppendedWhereThePlanSays`, `changedCommandFormsArePinned`) are deleted; their successor is the generic
// walk of `HostGitTextsRoundSixHTests`, which reuses this file's corpus.

@Suite("Host git texts, round 6g")
struct HostGitTextsRoundSixGTests {
    // MARK: The corpus

    /// One text with where it came from.
    struct Sample {
        let label: String
        let text: String
    }

    /// Every `HostGitRefusal` the app can raise, each case built with every value of its enums and with hostile strings.
    static func refusals() -> [HostGitRefusal] {
        let hash = "0badc0de"
        var result: [HostGitRefusal] = [
            .gitLFSMissing, .quarantined(repositoryHash: hash), .cloneAcrossVolumes,
            .shallowWriteInProfile(flag: "--deepen"), .shallowWriteInProfile(flag: "--shallow-since=/x\nrm"),
            .verbRefusedInProfile(argument: "worktree prune"), .verbRefusedInProfile(argument: "switch"),
            .verbRefusedInProfile(argument: "/x"), .partialCloneWrite(repositoryHash: hash),
            .stashWithGitlink(repositoryHash: hash), .mergeWithGitlink(repositoryHash: hash),
            .unknownExtension(name: "worktreeConfig", repositoryHash: hash),
            .unknownExtension(name: "refstorage", repositoryHash: hash),
            .unknownExtension(name: "x/y", repositoryHash: hash),
            .gitProtocolRemote(remoteName: "origin"), .gitProtocolRemote(remoteName: nil),
        ]
        for refusal in HostGitLocationRefusal.allCases {
            result.append(.location(refusal, repositoryHash: hash))
            result.append(.location(refusal, repositoryHash: nil))
        }
        result += HostGitProfileFailure.allCases.map { HostGitRefusal.profileUnavailable($0, repositoryHash: hash) }
        for verb in ["merge", "pull", "commit", "rebase", "stash", "", "x\u{202E}y"] {
            for folder in [nil, "/tmp/a b", "/tmp/\u{201C}q\u{201D}"] as [String?] {
                result.append(.autostashPresent(verb: verb, repositoryHash: hash, folder: folder))
            }
        }
        for operation in HostGitPendingOperation.allCases {
            for occasion in HostGitCommitOccasion.allCases {
                result.append(.operationInProgress(operation, occasion: occasion, repositoryHash: hash))
            }
        }
        result += HostGitLinkedFolderStep.allCases.map { HostGitRefusal.linkedFolder($0) }
        for verb in HostGitSetupVerb.allCases {
            for beforeSpawn in [false, true] {
                result.append(.setupDestinationReplaced(verb, repositoryHash: nil, beforeSpawn: beforeSpawn))
                result.append(.setupDestinationReplaced(verb, repositoryHash: hash, beforeSpawn: beforeSpawn))
            }
        }
        return result
    }

    /// The details a notice may carry: every fixed code and a few others.
    static let noticeDetails: [String?] = {
        var details: [String?] = [
            nil, "", "split-index", "locked", "completed", "rolled-back", "global", "repository", "unsigned", "no-key",
            "no-program", "global-key", "conditional-include", "pinned-identity", "endpoint", "before-spawn", "origin",
            "merge-gitlink", "no-such-code",
        ]
        details += HostGitLocationRefusal.allCases.map(\.detailCode)
        details += HostGitProfileFailure.allCases.map(\.rawValue)
        details += HostGitCommitOccasion.allCases.map(\.rawValue)
        details += HostGitLinkedFolderStep.allCases.map(\.rawValue)
        return details
    }()

    /// The verbs a notice may carry.
    static let noticeVerbs = [
        "init", "clone", "merge", "push", "commit", "branch", "branch-after", "branch-moved", "rebase", "-",
    ]

    /// Every text the app can show for host git: refusals, banners (every kind × detail × verb × kind of project),
    /// recovery texts, the presentation's and the store's statics, the git-style stderr of a failed set-up move.
    static func corpus() -> [Sample] {
        var samples: [Sample] = []
        func add(_ label: String, _ text: String) { samples.append(Sample(label: label, text: text)) }

        for refusal in HostGitLocationRefusal.allCases {
            for subject in ["this repository", "\u{201C}Demo\u{201D}"] {
                add("location \(refusal) text", refusal.text(subject: subject))
                add("location \(refusal) banner", HostGitNoticeTexts.location(refusal, subject: subject, ownTools: ""))
            }
        }
        for refusal in refusals() { add("refusal \(refusal)", refusal.description) }

        for operation in HostGitPendingOperation.allCases {
            for occasion in HostGitCommitOccasion.allCases {
                for folder in [nil, "\u{201C}chat\u{201D}"] as [String?] {
                    add("M17 \(operation) \(occasion)", HostGitRefusal.operationInProgressText(
                        operation, occasion: occasion, subject: "this repository", folder: folder))
                }
            }
        }
        for occasion in HostGitCommitOccasion.allCases {
            for folder in [nil, "\u{201C}chat\u{201D}"] as [String?] {
                for state in [nil, "it is on \u{201C}x\u{201D}, where Nucleic expects the branch \u{201C}main\u{201D}"]
                    as [String?] {
                    add("M17b \(occasion)", HostGitRefusal.unexpectedHeadText(
                        occasion: occasion, subject: "this repository", folder: folder, state: state))
                    for branchMoved in [false, true] {
                        for journaled in [false, true] {
                            add("M17c \(occasion) \(branchMoved) \(journaled)", HostGitRefusal.unexpectedHeadAfterCallText(
                                occasion: occasion, subject: "this repository", folder: folder, state: state,
                                branchMoved: branchMoved, journaled: journaled))
                        }
                    }
                }
            }
            for afterCall in [false, true] {
                for branchMoved in [false, true] {
                    for journaled in [false, true] {
                        let head = HostGitUnexpectedHead(
                            expected: .branch("main"), found: "refs/heads/x", occasion: occasion, workTree: "/tmp/w",
                            afterCall: afterCall, branchMoved: branchMoved, journaled: journaled)
                        add("unexpected head \(occasion) \(afterCall) \(branchMoved) \(journaled)", head.description)
                    }
                }
            }
        }

        for folder in [nil, "\u{201C}chat\u{201D}"] as [String?] {
            add("M16b", HostGitRecoveryTexts.autostashKept(subject: "this repository", folder: folder))
            add("M16b-rebase", HostGitRecoveryTexts.rebaseAutostashKept(subject: "this repository", folder: folder))
        }
        add("M30", HostGitRecoveryTexts.rejectedRecord(subject: "this repository"))
        add("M49a", HostGitRecoveryTexts.journalFolderUnreadable(reason: "x"))
        add("M49b", HostGitRecoveryTexts.journalEntryChanged)

        for kind in HostGitNotice.Kind.allCases {
            for detail in noticeDetails {
                for verb in noticeVerbs {
                    for controlled in [true, false] {
                        let notice = HostGitNotice(
                            kind: kind, commonDirectory: "/nucleic-tests/6g/.git", workTree: "/nucleic-tests/6g/w",
                            redactedKeys: ["core.sshcommand"], verb: verb, detail: detail)
                        add("banner \(kind) \(detail ?? "nil") \(verb) \(controlled)", AppStore.hostGitNoticeText(
                            notice, projectName: "Demo", isNucleicControlled: controlled))
                    }
                }
            }
        }

        add("presentation discard title", GitRecoveryPresentation.discardConfirmationTitle(projectName: "Demo"))
        add("presentation discard", GitRecoveryPresentation.discardConfirmationMessage)
        add("presentation discard failed", GitRecoveryPresentation.discardFailedText)
        add("presentation acknowledge", GitRecoveryPresentation.acknowledgeConfirmationMessage)
        add("presentation release", GitRecoveryPresentation.releaseConfirmationMessage)
        add("M40", GitRecoveryPresentation.newerBuildDiscardWarning)
        add("presentation action failed", GitRecoveryPresentation.actionFailedText)

        for moving in [false, true] {
            add("M43", AppStore.hostGitRememberRefusedText(projectName: "Demo", moving: moving))
        }
        add("M46a", AppStore.moveListingFailedText(projectName: "Demo"))
        add("M46b", AppStore.moveWorktreeNotPlainText(projectName: "Demo"))
        for reverted in [false, true] {
            add("M44", AppStore.moveNotConfirmedText(newRoot: "/n/p", oldRoot: "/o/p", reverted: reverted))
        }
        add("M47", HostGitRefusal.setupLeftoverKeptText(path: "/tmp/copy"))
        add("M48", HostGitNoticeTexts.repositoryRoutesCaption)
        add("M33", HostGitNoticeTexts.sandboxSettingsCaption)
        add("remembered roots", HostGitNoticeTexts.rememberedRootsDamaged(folder: "/d/host-git", remove: ["x"]))
        for verb in HostGitSetupVerb.allCases {
            add("set-up move \(verb)", HostGitRefusal.setupMoveFailedStderr(verb: verb, code: EACCES))
        }
        return samples
    }

    /// The texts outside `corpus()` that name a git call: the list refusal (`GitNameList.NotUTF8`). Round 6h: walked by
    /// `HostGitTextsRoundSixHTests` with the corpus.
    static func otherTexts() -> [Sample] {
        [Sample(label: "NotUTF8", text: GitNameList.NotUTF8(command: "ls-files -z").description),
         Sample(label: "NotUTF8 entry", text: GitNameList.NotUTF8(command: "diff --name-only", entry: [0x61, 0xFF],
                                                                 count: 2).description)]
    }

    /// The closed backtick spans of `text`.
    static func spans(in text: String) -> [String] {
        let pieces = text.components(separatedBy: "`")
        guard pieces.count >= 3 else { return [] }
        return stride(from: 1, to: pieces.count - 1, by: 2).map { pieces[$0] }
    }

    /// The spans that hold a git command: the span is `git` or starts with `git `.
    static func gitSpans(in text: String) -> [String] {
        spans(in: text).filter { $0 == "git" || $0.hasPrefix("git ") }
    }

    /// The new texts M45, M48, M49b, M17c (folder nil), M46a, M46b and M49a (with a fixed reason) name no path, hash or
    /// value: no `/` once `/dev/null` is removed, no hash, no line break.
    @Test func newTextsHoldNoPathHashOrValue() {
        let subject = "\u{201C}Demo\u{201D}"
        var texts = [
            HostGitNoticeTexts.signingSkipped(detail: "pinned-identity", subject: subject),
            HostGitNoticeTexts.repositoryRoutesCaption,
            HostGitRecoveryTexts.journalEntryChanged,
            HostGitRecoveryTexts.journalFolderUnreadable(reason: "permission denied"),
            AppStore.moveListingFailedText(projectName: "Demo"),
            AppStore.moveWorktreeNotPlainText(projectName: "Demo"),
        ]
        // Round 6h: M50 (`terminalCaution`) is deleted; M17c in both causes, journaled or not.
        for occasion in HostGitCommitOccasion.allCases {
            for branchMoved in [false, true] {
                for journaled in [false, true] {
                    texts.append(HostGitRefusal.unexpectedHeadAfterCallText(
                        occasion: occasion, subject: subject, branchMoved: branchMoved, journaled: journaled))
                }
            }
        }
        for text in texts {
            #expect(!text.replacingOccurrences(of: "/dev/null", with: "").contains("/"), "\(text)")
            #expect(!text.contains("0badc0de"), "\(text)")
            #expect(!text.contains("\n"), "\(text)")
            #expect(text.hasSuffix("."), "\(text)")
            #expect(text.first?.isUppercase == true, "\(text)")
        }
    }

    // MARK: The renamed location refusal (RA6f-5, M38)

    /// `includeNotPlain` is now `readTimedOut`: LOG2's own code `read-timed-out` is its detail code and maps back; the old
    /// code maps to nothing; it posts as `locationRefused` and its banner is M38 itself.
    @Test func readTimedOutIsTheRenamedRefusal() {
        let refusal = HostGitLocationRefusal.readTimedOut
        #expect(refusal.rawValue == "a git read in the repository didn't answer in time")
        #expect(refusal.detailCode == "read-timed-out")
        #expect(HostGitLocationRefusal(detailCode: "read-timed-out") == .readTimedOut)
        #expect(HostGitLocationRefusal(detailCode: "include-not-plain") == nil)
        #expect(refusal.noticeKind == .locationRefused)
        #expect(HostGitLocationRefusal.allCases.count == 14)
        let subject = "\u{201C}Demo\u{201D}"
        #expect(HostGitNoticeTexts.location(refusal, subject: subject, ownTools: " OWN") == refusal.text(subject: subject))
        let notice = HostGitNotice(
            kind: .locationRefused, commonDirectory: "/nucleic-tests/6g/.git", workTree: nil, redactedKeys: [],
            verb: "status", detail: "read-timed-out")
        #expect(HostGitNoticeTexts.text(notice, subject: subject, ownTools: "") == refusal.text(subject: subject))
    }

    /// M38 claims only what the kill shows: the read's bound (the runner's own constant), a possible cause in the config or
    /// a slow disk, and a way out with a text editor (no git command). FAILS on the round-6f text, which listed include
    /// causes the look no longer checks.
    @Test func m38ClaimsOnlyTheReadsBound() {
        #expect(GitRunner.unprofiledReadTimeout == 30)
        #expect(HostGitLocationRefusal.readTimedOut.text(subject: "this repository")
            == "Nucleic stopped a git read in this repository: git didn't answer within 30 seconds, and in a repository "
                + "agents can change Nucleic doesn't wait longer. A setting in the repository's git config may be the cause "
                + "(for example an include of a file that never finishes reading), or the disk was slow. Look at the "
                + "`config` file in the repository's `.git` folder with a text editor, then try again.")
        let text = HostGitRefusal.location(.readTimedOut, repositoryHash: nil).description
        for gone in ["1 MiB", "named pipe", "`include.path`", "64 files", "Remove or fix"] {
            #expect(!text.contains(gone), "\(gone)")
        }
        #expect(Self.gitSpans(in: text).isEmpty)
    }

    // MARK: M17, M17b, M17c and HostGitUnexpectedHead

    /// Advice for the agent names no command (M17, M17b); M17c is the refusal after a porcelain call, word for word, with
    /// its own banner verb, de-duplication verb and journal reason.
    @Test func headTextsAndTheAfterCallRefusal() {
        let m17 = HostGitRefusal.operationInProgressText(.rebase, occasion: .ship, subject: "this repository")
        #expect(m17.hasSuffix("Ask the agent to finish or abort the rebase, then ship again."))   // round 6j (class T, H3-D189)
        #expect(!m17.contains("`"))
        let m17b = HostGitRefusal.unexpectedHeadText(occasion: .promote, subject: "this repository")
        #expect(m17b.hasSuffix("If an agent switched it, ask the agent to switch back to the expected branch, then promote "
            + "again."))
        #expect(!m17b.contains("`"))
        // Round 6h (Z6g-19): M17c's two causes; the recovery-list sentence only when journaled.
        #expect(HostGitRefusal.unexpectedHeadAfterCallText(
            occasion: .ship, subject: "\u{201C}Demo\u{201D}", folder: "\u{201C}chat\u{201D}", state: "STATE")
            == "Nucleic's git call in \u{201C}Demo\u{201D} finished, but the worktree it ran in (the folder "
                + "\u{201C}chat\u{201D}) was not on the branch Nucleic expected when it did: STATE: its HEAD was changed "
                + "while git ran, so git may have changed another branch. Nucleic didn't undo anything, because undoing "
                + "could discard work. Ask the agent of one of this project's chats to show you that repository's "
                + "branches, then ship again.")   // round 6i (class T): M17c'
        #expect(HostGitRefusal.unexpectedHeadAfterCallText(
            occasion: .ship, subject: "\u{201C}Demo\u{201D}", folder: "\u{201C}chat\u{201D}", state: "STATE",
            branchMoved: true, journaled: true)
            == "Nucleic's git call in \u{201C}Demo\u{201D} finished, but the branch it worked on in the worktree (the "
                + "folder \u{201C}chat\u{201D}) doesn't hold what Nucleic expected: STATE: the branch was moved while git "
                + "ran, so Nucleic can't confirm what git changed. Nucleic didn't undo anything, because undoing could "
                + "discard work. This ship stays in the list of interrupted git operations until you acknowledge it. "
                + "Ask the agent of one of this project's chats to show you that repository's branches, then ship "
                + "again.")   // round 6i (class T): M17c'
        #expect(HostGitUnexpectedHead.afterCallNoticeVerb == "branch-after")
        #expect(HostGitUnexpectedHead.attentionReason
            == "HEAD was changed while git ran, so git may have changed another branch than Nucleic expected")
        #expect(HostGitNotice.Kind.operationInProgress.textVerb("branch-after") == "branch-after")
        #expect(HostGitNotice.Kind.operationInProgress.textVerb("branch") == "branch")
        let before = HostGitUnexpectedHead(expected: .branch("main"), found: nil, occasion: .ship, workTree: "/tmp/w")
        #expect(!before.afterCall)
        #expect(before.description.hasPrefix("Nucleic didn't commit in this repository"))
        var after = before
        after.afterCall = true
        #expect(after.description == HostGitRefusal.unexpectedHeadAfterCallText(
            occasion: .ship, subject: "this repository", folder: "\u{201C}w\u{201D}",
            state: "its HEAD is detached, where Nucleic expects the branch \u{201C}main\u{201D}"))
        let notice = HostGitNotice(
            kind: .operationInProgress, commonDirectory: "/nucleic-tests/6g/.git", workTree: "/nucleic-tests/6g/w",
            redactedKeys: [], verb: "branch-after", detail: "ship")
        #expect(HostGitNoticeTexts.text(notice, subject: "\u{201C}Demo\u{201D}", ownTools: "")
            == HostGitRefusal.unexpectedHeadAfterCallText(
                occasion: .ship, subject: "\u{201C}Demo\u{201D}", folder: "\u{201C}w\u{201D}"))
    }

    // MARK: M45, M46, M44, M47, M48, M49, M36 and the set-up stderr

    /// The new texts word for word (section 6).
    @Test func newTextsArePinned() {
        let subject = "\u{201C}Demo\u{201D}"
        // Round 6h (Y6g-6, H3-D127 revised): the commit carries the project's own identity, signed with the user's key.
        let m45 = "Nucleic signs its commits in \(subject) with the key of the email address your own git config gives "
            + "for this folder, but each commit carries the name and email address this project's own git config names, "
            + "which agents can change in a project like this. So a commit can carry your signature next to an identity "
            + "you didn't choose, and if you have no key for that address of yours, the commit fails. To choose which of "
            + "your keys signs here, set `user.email` (and `user.signingKey`) for this folder in your own git config with "
            + "an `[includeIf \"gitdir:\u{2026}\"]` section; the identity the commits carry stays the project's own while "
            + "its git config names one."
        #expect(HostGitNoticeTexts.signingSkipped(detail: "pinned-identity", subject: subject) == m45)
        #expect(AppStore.hostGitNoticeText(
            HostGitNotice(kind: .signingSkipped, commonDirectory: "/nucleic-tests/6g/.git", workTree: nil,
                          redactedKeys: [], verb: "commit", detail: "pinned-identity"),
            projectName: "Demo", isNucleicControlled: true) == m45)
        #expect(HostGitNoticeTexts.signingSkipped(detail: "conditional-include", subject: subject)
            == "Your global git config includes a file only for some repositories (an `[includeIf "
                + "\"hasconfig:\u{2026}\"]` or `[includeIf \"onbranch:\u{2026}\"]` section). In \(subject), a repository "
                + "agents can change, Nucleic reads your settings without the repository's own: a `hasconfig:` section "
                + "never matches this repository's remotes there, and an `onbranch:` section follows the branch checked out "
                + "there, which agents can change. So that file's settings, such as a signing key, may not apply to "
                + "Nucleic's commits there as you intend. To make that choice yours, use an `[includeIf "
                + "\"gitdir:\u{2026}\"]` section for this folder instead.")
        #expect(AppStore.moveListingFailedText(projectName: " Demo ")
            == "Nucleic didn't move \u{201C}Demo\u{201D}: it couldn't read git's list of the project's worktrees in the "
                + "form it checks, so it couldn't repair their links after the move. Nothing was moved.")
        #expect(AppStore.moveWorktreeNotPlainText(projectName: "Demo")
            == "Nucleic didn't move \u{201C}Demo\u{201D}: one of its chats' worktree folders isn't a plain folder "
                + "Nucleic can open (a link, or something else in its place), so its link couldn't be repaired safely "
                + "after the move. Nothing was moved; check the project's worktree folders, then try again.")
        #expect(AppStore.moveNotConfirmedText(newRoot: "/n/p", oldRoot: "/o/p", reverted: false)
            == "Moved to /n/p, but Nucleic couldn't read the project's record afterwards, so it kept the original at "
                + "/o/p as well. The chats use the new copy. Once the project shows its new place, you can delete the "
                + "original.")
        #expect(AppStore.moveNotConfirmedText(newRoot: "/n/p", oldRoot: "/o/p", reverted: true)
            == "Moved to /n/p, but a settings change saved during the move put the project's old place back, and "
                + "Nucleic couldn't set the new place again, so it kept the original at /o/p as well. The chats use the "
                + "new copy; don't delete either folder until the project shows its new place.")
        #expect(HostGitRefusal.setupLeftoverKeptText(path: "/tmp/copy")
            == "Nucleic left \u{201C}/tmp/copy\u{201D} in place: it couldn't confirm that it holds only what this set-up "
                + "made, or couldn't remove it. Check it, and move it to the Trash if you don't need it.")
        // Round 6h (Z6g-14, Y6g-2): M48 says where Git LFS files can still go.
        let m48 = "In this project Nucleic's own git doesn't use the repository's own push URLs or URL rewrites "
            + "(`pushurl`, `insteadOf`, `pushInsteadOf`, `lfs.pushurl`), because agents can change them: it fetches and "
            + "pushes with the first URL shown here and the rules in your global git config. Git LFS files can still go "
            + "elsewhere: to the Git LFS server that the repository's settings or the project's `.lfsconfig` file name, "
            + "if they name one."
        #expect(HostGitNoticeTexts.repositoryRoutesCaption == m48)
        #expect(HostGitSettingsCaption.repositoryRoutes == m48)
        // Round 6h (Z6g-13): M49a gives a Finder step on the one item.
        #expect(HostGitRecoveryTexts.journalFolderUnreadable(reason: "R")
            == "Nucleic can't read the folder that holds its records of interrupted git operations in this repository "
                + "(R), so its git operations here wait. It is the item named `nucleic-operations` in the repository's "
                + "`.git` folder. If you didn't make it that way, move that one item to the Trash: in Finder choose Go "
                + "\u{25B8} Go to Folder\u{2026}, go to the repository's `.git` folder, and drag `nucleic-operations` to "
                + "the Trash (if it is a link, Finder moves the link, not the folder it points to). Then restart Nucleic. "
                + "Records of interrupted operations in it are then lost; changes they set aside stay in the repository's "
                + "stash list.")
        #expect(HostGitRecoveryTexts.journalEntryChanged
            == "A record of an interrupted git operation in this repository couldn't be read, and it changed after "
                + "Nucleic listed it, so Nucleic offers no action for it now. Restart Nucleic to list it again.")
        for verb in HostGitSetupVerb.allCases {
            #expect(HostGitRefusal.setupMoveFailedStderr(verb: verb, code: EACCES)
                == "fatal: Nucleic couldn't move the finished \(verb.rawValue) into place "
                    + "(\(String(cString: strerror(EACCES)))); its copy was removed\n")
        }
    }

    // MARK: The shared declarations

    /// `HostGitCommitVerbs` is the one list of commit-making verbs, compared by bytes; `repositoryCommitterEmail` defaults
    /// to nil (the notice field of RB6f-1); the two forwarders and the stubs exist with their planned shapes.
    @Test func sharedDeclarationsHaveTheirPlannedShape() {
        #expect(HostGitCommitVerbs.all
            == ["commit", "merge", "pull", "rebase", "cherry-pick", "revert", "am", "commit-tree"])
        for verb in HostGitCommitVerbs.all { #expect(HostGitCommitVerbs.contains(verb), "\(verb)") }
        for other in ["Commit", "status", "", "commit ", "cherry-pick\u{0301}"] {
            #expect(!HostGitCommitVerbs.contains(other), "\(other)")
        }
        #expect(HostGitUserPrograms.none.repositoryCommitterEmail == nil)
        var programs = HostGitUserPrograms.none
        programs.repositoryCommitterEmail = "someone@example.invalid"
        #expect(programs != HostGitUserPrograms.none)
        // The resolver's own `symbolic-ref` rule, through the forwarder: a read form does not write, a delete does.
        #expect(!HostGitLocationResolver.symbolicRefWrites(["HEAD"]))
        #expect(HostGitLocationResolver.symbolicRefWrites(["HEAD", "refs/heads/main"]))
        #expect(HostGitLFS.readTreeUpdatesTheWorkTree(["-u", "x"]))
    }
}
