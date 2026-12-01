import Foundation
import Testing

@testable import NucleicCore

// Round 6k, writer 6k-W0 (plan `h3-6k-plan.md`, sections 3.2 and 4 "6k-W0" (g); reviews RJ5-1, RJ1-5, RJ1-4, RJ5-7, RJ5-8;
// decisions H3-D216, H3-D220; the owner's wording choices W6-4, W6-5): the route key's own text M96, M37', M16'', M8b',
// M90'' and M57'', word for word. Pure functions; no folder is created.

@Suite("Host git texts, round 6k", .hostGitTestTrust)
struct HostGitTextsRoundSixKTests {
    /// M96, verbatim (plan 3.2).
    static let m96 = "This folder lies outside every folder Nucleic shares with a chat's sandbox, so Nucleic doesn't name a "
        + "git command for an agent to run here. If the folder belongs to one of your projects, move it back inside that "
        + "project's folder, or add it to Nucleic as a project, then try again."

    /// H3-D216 (RJ5-1, RJ1-5): a refusal that carries the route key shows its first sentence and M96, never M68 (whose
    /// "This project's chats run on your Mac without a sandbox" is false for a sandboxed project's folder outside the agent
    /// folders) and no git command; a host-run project's hash keeps M68; another hash, or none, keeps the agent route.
    /// Revert that fails it (row k-route-text): HostGitTypes.swift `withAgentRoute`, the line
    /// `if repositoryHash == outsideAgentFoldersRouteKey { return whatHappened + " " + outsideAgentFoldersRouteText }`
    /// removed (the key then reads as host-run and M68 shows).
    @Test func theRouteKeyHasItsOwnText() {
        #expect(HostGitRefusal.outsideAgentFoldersRouteText == Self.m96)
        let key = HostGitRefusal.outsideAgentFoldersRouteKey
        let snapshot = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [],
            hostRunRepositoryHashes: ["h"])
        HostGitTrust.$override.withValue(snapshot) {
            // The refusals whose text names a git command for the agent (built through `withAgentRoute`).
            for refusal in [HostGitLocationRefusal.pointerMismatch, .tooManyRefs, .tooManyPacks] {
                let text = HostGitRefusal.location(refusal, repositoryHash: key).description
                #expect(text.hasSuffix(" " + HostGitRefusal.outsideAgentFoldersRouteText), "\(refusal): \(text)")
                #expect(!text.contains(HostGitRefusal.agentRouteWithheld), "\(refusal)")
                #expect(!text.contains("`git"), "\(refusal)")
                #expect(!text.contains(HostGitRefusal.agentCommandLead) && !text.contains(HostGitRefusal.agentSandboxReason))
            }
            // M16 with the key: its first sentence, then M96.
            let autostash = HostGitRefusal.autostashText(verb: "merge", subject: "this repository", repositoryHash: key)
            #expect(autostash == "Nucleic didn't merge in this repository: git set changes aside there (an autostash) and "
                + "would bring them back by itself, which Nucleic doesn't allow in a repository agents can change. " + Self.m96)
            // A host-run project's hash keeps M68; another hash, or none, keeps the route.
            let hostRun = HostGitRefusal.location(.pointerMismatch, repositoryHash: "h").description
            #expect(hostRun.contains(HostGitRefusal.agentRouteWithheld) && !hostRun.contains(Self.m96))
            #expect(HostGitRefusal.location(.pointerMismatch, repositoryHash: "other").description
                .contains("`git worktree repair`"))
            #expect(HostGitRefusal.location(.pointerMismatch, repositoryHash: nil).description
                .contains("`git worktree repair`"))
            // The snapshot still answers "withhold" for the key (callers that only ask that question).
            #expect(HostGitTrust.current.agentsRunOnHost(repositoryHash: key))
        }
        // M96 claims nothing about a project's sandbox setting and gives a way out.
        #expect(!Self.m96.contains("without a sandbox") && !Self.m96.contains("turn the project's sandbox on"))
        #expect(Self.m96.contains("move it back inside that project's folder, or add it to Nucleic as a project"))
    }

    /// H3-D220 (RJ1-4): M37' says what Nucleic could not read or found too large, where to look and how (Finder's
    /// hidden-items shortcut, Get Info), that `FETCH_HEAD` may be deleted, and names no git command; verbatim, in the
    /// refusal and in the banner. Pin (the text's own proof).
    @Test func theUnreadableStateTextSaysWhatToLookFor() {
        let m37 = "Nucleic didn't run git in this repository: a file in the repository's git folder that Nucleic checks "
            + "before running git couldn't be read, or is much larger than git makes it in normal use. Nucleic runs no git "
            + "there until that changes. In Finder, open the project's folder, press Shift-Command-Period to show hidden "
            + "items, and open the `.git` folder: check with Get Info that you can read it and the files in it, and look "
            + "for a very large file, such as `FETCH_HEAD`, a file in `logs`, or one in `rebase-merge`, `rebase-apply` or "
            + "`sequencer`. `FETCH_HEAD` can be deleted (git writes it again at the next fetch); for any other file, ask "
            + "the agent of one of this project's chats to remove it. Then try again."
        #expect(HostGitRefusal.location(.unreadableState, repositoryHash: nil).description == m37)
        #expect(HostGitRefusal.location(.unreadableState, repositoryHash: HostGitRefusal.outsideAgentFoldersRouteKey)
            .description == m37)   // not built through `withAgentRoute`: no route to withhold
        #expect(m37.contains("`FETCH_HEAD`") && m37.contains("Get Info") && !m37.contains("check the permissions"))
        #expect(!m37.contains("`git") && !m37.contains(HostGitRefusal.agentCommandLead))
        let banner = AppStore.hostGitNoticeText(
            HostGitNotice(kind: .locationRefused, commonDirectory: "/nucleic-tests/6k/.git", workTree: nil,
                          redactedKeys: [], verb: "status", detail: HostGitLocationRefusal.unreadableState.detailCode),
            projectName: "Demo", isNucleicControlled: false)
        #expect(banner == m37.replacingOccurrences(of: "in this repository:", with: "in \u{201C}Demo\u{201D}:"))
    }

    /// M16'' (RJ5-7), M90'' (W6-4), M57'' (W6-5) and the M8 banner M8b' (RJ5-8), word for word where they changed.
    /// Pin. (M8b' is the wording `HostGitNoticeWording.unsupportedLayout`, which `AppStore.hostGitNoticeText` never
    /// reaches: `HostGitNoticeTexts.text` answers an `unsupportedLayout` notice first with the refusal's M8, checked here.)
    @Test func theChangedSentencesReadAsPlanned() {
        let lead = HostGitRefusal.agentCommandLead
        #expect(HostGitRefusal.autostashText(verb: "merge", subject: "this repository", folder: "/tmp/6k/repo").contains(
            "ask the agent of one of this project's chats, working in the folder \u{201C}repo\u{201D}, \(lead)`git merge "
                + "--quit`, or, if a rebase is in progress there, \(lead)`git rebase --quit`."))
        #expect(HostGitRefusal.autostashText(verb: "merge", subject: "this repository").contains(
            "ask the agent of one of this project's chats, working in the repository's folder, \(lead)`git merge --quit`"))
        #expect(HostGitRecoveryTexts.endRebaseNoChatSummary(source: "b").contains(
            "in a folder that isn't the folder of one of this project's chats, so Nucleic offers no action for it."))
        #expect(!HostGitRecoveryTexts.endRebaseNoChatSummary(source: "b").contains("worktrees"))
        #expect(HostWriteTexts.buildRunWarningText(commandLabel: "make").contains(
            "Nucleic runs the command on your Mac, outside any sandbox, with your rights"))
        let banner = AppStore.hostGitNoticeText(
            HostGitNotice(kind: .unsupportedLayout, commonDirectory: "/nucleic-tests/6k/.git", workTree: nil,
                          redactedKeys: [], verb: "status", detail: nil),
            projectName: "Demo", isNucleicControlled: false)
        #expect(banner == HostGitLocationRefusal.unsupportedLayout.text(subject: "\u{201C}Demo\u{201D}"))
        #expect(!banner.contains("sandboxed chats"))
    }
}
