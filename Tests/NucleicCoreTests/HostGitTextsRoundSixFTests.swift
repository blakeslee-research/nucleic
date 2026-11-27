import Foundation
import Testing

@testable import NucleicCore

// Round 6f, writer W0 (plan `.orchestra-notes/h3-6f-plan.md`, sections 2 and 6): the declarations the other writers build
// on and every text this round adds or changes: M26 (reworded), M16b and M16b-rebase (the commands written so that git
// runs none of the repository's programs), M36 (`signingSkipped` `conditional-include`), M37, M38 and M39. The suite reaches
// pure functions only.

@Suite("Host git texts, round 6f")
struct HostGitTextsRoundSixFTests {
    private let hash = "0badc0de"

    // MARK: M37, M38, M39 and the two new location refusals

    /// The two new location refusals have the detail codes posters and logs use, map back from them, and post as
    /// `locationRefused`. Protects `detailCode`, `init(detailCode:)` and `noticeKind` for them. Round 6g (RA6f-5): the
    /// include refusal is gone; its successor `readTimedOut` has LOG2's code `read-timed-out`.
    @Test func newLocationRefusalsHaveCodesAndTheLocationNoticeKind() {
        #expect(HostGitLocationRefusal.unreadableState.detailCode == "unreadable-state")
        #expect(HostGitLocationRefusal.readTimedOut.detailCode == "read-timed-out")
        #expect(HostGitLocationRefusal(detailCode: "unreadable-state") == .unreadableState)
        #expect(HostGitLocationRefusal(detailCode: "read-timed-out") == .readTimedOut)
        #expect(HostGitLocationRefusal(detailCode: "include-not-plain") == nil)
        #expect(HostGitLocationRefusal.unreadableState.noticeKind == .locationRefused)
        #expect(HostGitLocationRefusal.readTimedOut.noticeKind == .locationRefused)
        #expect(HostGitLocationRefusal.allCases.contains(.unreadableState))
        #expect(HostGitLocationRefusal.allCases.contains(.readTimedOut))
    }

    /// M37, M38 and M39 hold no path, hash or value, in the refusal's description (hash given, nil or not) and in the
    /// banner; they start with a capital, end with a full stop and are one line.
    @Test func newTextsHoldNoPathHashOrValue() {
        var texts: [String] = []
        for refusal in [HostGitLocationRefusal.unreadableState, .readTimedOut] {
            texts.append(HostGitRefusal.location(refusal, repositoryHash: hash).description)
            texts.append(HostGitRefusal.location(refusal, repositoryHash: nil).description)
            texts.append(refusal.text(subject: "this repository"))
            texts.append(HostGitNoticeTexts.location(refusal, subject: "\u{201C}Demo\u{201D}", ownTools: " OWN-TOOLS."))
        }
        texts.append(HostGitRefusal.cloneAcrossVolumes.description)
        for text in texts {
            #expect(!text.contains("/"), "\(text)")
            #expect(!text.contains(hash), "\(text)")
            #expect(!text.contains("OWN-TOOLS"), "\(text)")
            #expect(!text.contains("\n"), "\(text)")
            #expect(text.hasSuffix("."), "\(text)")
            #expect(text.first?.isUppercase == true, "\(text)")
            #expect(text.count > 40, "\(text)")
        }
        // The banner names the project; the refusal says "this repository".
        #expect(HostGitNoticeTexts.location(.unreadableState, subject: "\u{201C}Demo\u{201D}", ownTools: "")
            .contains("\u{201C}Demo\u{201D}"))
        #expect(HostGitNoticeTexts.location(.readTimedOut, subject: "\u{201C}Demo\u{201D}", ownTools: "")
            .contains("\u{201C}Demo\u{201D}"))
        #expect(HostGitRefusal.location(.unreadableState, repositoryHash: hash).description
            .hasPrefix("Nucleic didn't run git in this repository: a file in the repository's git folder that Nucleic checks"))
        #expect(HostGitRefusal.location(.readTimedOut, repositoryHash: hash).description
            .hasPrefix("Nucleic stopped a git read in this repository: git didn't answer within 30 seconds"))
        #expect(HostGitRefusal.cloneAcrossVolumes.description.hasPrefix("Nucleic didn't make the clone"))
        #expect(HostGitRefusal.cloneAcrossVolumes.errorDescription == HostGitRefusal.cloneAcrossVolumes.description)
        // The four texts of the family are distinct from each other and from the older ones.
        let unique = Set([HostGitLocationRefusal.unreadableState, .readTimedOut, .lfsStoreTooLarge, .linkBelowRoot]
            .map { $0.text(subject: "this repository") })
        #expect(unique.count == 4)
    }

    /// The read-timeout text (M38, round 6g: one cause, the read's bound) names the bound, the possible causes and the
    /// way out with no git command (a text editor); the unreadable text says what to check.
    @Test func newLocationTextsNameTheirWayOut() {
        let timedOut = HostGitLocationRefusal.readTimedOut.text(subject: "this repository")
        #expect(timedOut.contains("30 seconds"))
        #expect(timedOut.contains("an include of a file that never finishes reading") && timedOut.contains("the disk was slow"))
        #expect(timedOut.contains("Look at the `config` file in the repository's `.git` folder with a text editor"))
        #expect(!timedOut.contains("1 MiB") && !timedOut.contains("`include.path`") && !timedOut.contains("`git"))
        let unreadable = HostGitLocationRefusal.unreadableState.text(subject: "this repository")
        // Round 6k (class T, H3-D220; RJ1-4): M37' says how to check (Finder, Get Info) and what to look for.
        #expect(unreadable.contains("check with Get Info that you can read it and the files in it"))
        let clone = HostGitRefusal.cloneAcrossVolumes.description
        #expect(clone.contains("on another disk than Nucleic's data folder"))
        #expect(clone.contains("same disk as Nucleic's data folder"))
    }

    // MARK: M26

    /// M26 no longer says "the other copy": the lock is also held by another git call of this very copy. Protects the
    /// refusal's reason and the banner's closing sentence.
    @Test func busyTextDoesNotSayTheOtherCopy() {
        let refusal = HostGitRefusal.profileUnavailable(.repositoryBusy, repositoryHash: hash).description
        let reason = HostGitRefusal.reason(.repositoryBusy)
        let banner = HostGitNoticeTexts.profileUnavailable(detail: "busy", keys: [], subject: "\u{201C}Demo\u{201D}")
        for text in [refusal, reason, banner ?? ""] {
            #expect(!text.contains("the other copy"), "\(text)")
            #expect(!text.contains("another copy of Nucleic, such as"), "\(text)")
            // Round 6g (RC6f-8): no number of seconds; the call "was working" and "didn't finish" while Nucleic waited.
            #expect(text.contains("another git call of Nucleic was working in this repository"), "\(text)")
            #expect(text.contains("didn't finish while Nucleic waited for it"), "\(text)")
            #expect(!text.contains("seconds"), "\(text)")
            #expect(text.contains("in this copy of Nucleic or in another one, such as a release, canary or development build"),
                    "\(text)")
            #expect(!text.contains("/"), "\(text)")
        }
        #expect(banner?.contains("wait until it has finished; try again then.") == true)
        #expect(banner?.hasSuffix("Change counts, commits and new chats for this project wait until it has finished; "
            + "try again then.") == true)
    }

    // MARK: M16b and M16b-rebase

    /// M16b (merge). Round 6h (H3-D159, replacing round 6g's guarded commands): the one command, `git merge --quit`, is for
    /// the agent of one of the project's chats, right after the fixed lead, and the reason follows; no `stash show`, no
    /// `update-ref`, no `--continue` or `--abort`. FAILS on the round-6g text (guarded commands for the user's terminal).
    @Test func mergeAutostashTextGivesTheAgentsCommand() {
        let lead = HostGitRefusal.agentCommandLead
        for folder: String? in [nil, "\u{201C}repo\u{201D}"] {
            let text = HostGitRecoveryTexts.autostashKept(subject: "this repository", folder: folder)
            #expect(text.contains("\(lead)`git merge --quit`"))
            #expect(text.contains(" " + HostGitRefusal.agentSandboxReason + " Nucleic checks again on the next launch."))
            for gone in ["stash show", "update-ref", "--no-pager", "core.hooksPath", "--continue", "--abort"] {
                #expect(!text.contains(gone), "\(gone)")
            }
            #expect(!text.lowercased().contains("terminal"))
            #expect(!HostGitTypesTests.withoutAgentCommandSpans(text).contains("/"))
            #expect(text.hasSuffix("Nucleic checks again on the next launch."))
        }
        let placed = HostGitRecoveryTexts.autostashKept(subject: "this repository", folder: "\u{201C}repo\u{201D}")
        #expect(placed.contains("in this repository (the folder \u{201C}repo\u{201D}) by itself"))
        // Round 6i (class T, T6h-14): the agent of the chat that works there.
        #expect(placed.contains("ask the agent of the chat that works there, in that folder, \(lead)`git merge --quit`"))
        let unplaced = HostGitRecoveryTexts.autostashKept(subject: "this repository")
        #expect(unplaced.contains("ask the agent of the chat that works there \(lead)`git merge --quit`"))
    }

    /// M16b-rebase. Round 6h (H3-D159, H3-D170; was round 6g's guarded `rebase --quit` and `symbolic-ref`): no command;
    /// the way out is the app's action End Rebase, which ends the rebase without bringing the changes back and puts the
    /// folder back on its branch without changing any file; the files stay for the chat's agent. FAILS on the round-6g
    /// text (commands for the user's terminal).
    @Test func theRebaseTextReattachesWithoutTouchingFiles() {
        for folder: String? in [nil, "\u{201C}repo\u{201D}"] {
            let text = HostGitRecoveryTexts.rebaseAutostashKept(subject: "this repository", folder: folder)
            // Round 6i (class T): M16b-rebase' (the item, and when it appears).
            #expect(text.contains("Choose \(HostGitRecoveryTexts.endRebaseAction) on its item in the list of interrupted "
                + "git operations (the item appears there after Nucleic's next start if it isn't there yet): Nucleic then ends the rebase without bringing the changes back (they stay in the "
                + "repository's stash list) and puts the folder back on its branch without changing any file."))
            #expect(text.contains("The files stay as the stopped rebase left them: the chat's agent can resolve or undo "
                + "them, and the chat can't ship until it has."))   // round 6j (class T): M16b-rebase'' (H3-D189)
            #expect(!text.contains("`git") && !text.contains("--continue") && !text.contains("--abort"))
            #expect(!text.contains("switch") && !text.contains("discard-changes") && !text.contains("checkout"))
            #expect(!text.lowercased().contains("terminal"))
            #expect(!text.contains("/"))
            #expect(text.hasSuffix("and the chat can't ship until it has."))
        }
        #expect(HostGitRecoveryTexts.endRebaseAction == "End Rebase")
    }

    // MARK: M36

    /// M36: `signingSkipped` with detail `conditional-include` has its own text; it names both section kinds, says why the
    /// choice is the agents' and gives the `gitdir:` way out; it is not the general (default) text.
    @Test func conditionalIncludeSigningText() {
        let subject = "\u{201C}Demo\u{201D}"
        let text = HostGitNoticeTexts.signingSkipped(detail: "conditional-include", subject: subject)
        #expect(text.hasPrefix("Your global git config includes a file only for some repositories"))
        #expect(text.contains("`[includeIf \"hasconfig:\u{2026}\"]`") && text.contains("`[includeIf \"onbranch:\u{2026}\"]`"))
        // Round 6g (H3-D133 revised): Nucleic reads the user's settings without the repository's own there.
        #expect(text.contains("In \(subject), a repository agents can change, Nucleic reads your settings without the "
            + "repository's own"))
        #expect(text.contains("a `hasconfig:` section never matches this repository's remotes there"))
        #expect(text.contains("`[includeIf \"gitdir:\u{2026}\"]` section for this folder instead."))
        #expect(!text.contains("/"))
        #expect(text != HostGitNoticeTexts.signingSkipped(detail: "unsigned", subject: subject))
        // The notice route reaches it as well.
        let notice = HostGitNotice(
            kind: .signingSkipped, commonDirectory: "/nucleic-tests/f/.git", workTree: nil, redactedKeys: [],
            verb: "commit", detail: "conditional-include")
        #expect(HostGitNoticeTexts.text(notice, subject: subject, ownTools: "") == text)
    }

    // MARK: HostGitUserPrograms

    /// The four fields round 6f adds default to "nothing known": false, false, nil, false (`none` carries them too).
    @Test func newUserProgramFieldsDefaultToNothing() {
        let none = HostGitUserPrograms.none
        #expect(none.probeFailed == false)
        #expect(none.repositoryStateIncludes == false)
        #expect(none.userEmail == nil)
        #expect(none.otherFilterDrivers == false)
        let built = HostGitUserPrograms(
            credentialHelpers: [], sshCommand: nil, signing: [], lfsFilter: [], repositoryDefinesLFS: false,
            droppedEntries: 0, truncated: false)
        #expect(built == none)
        var changed = built
        changed.userEmail = "someone@example.invalid"
        #expect(changed != none)
        changed = built
        changed.probeFailed = true
        #expect(changed != none)
        changed = built
        changed.repositoryStateIncludes = true
        #expect(changed != none)
        changed = built
        changed.otherFilterDrivers = true
        #expect(changed != none)
    }
}
