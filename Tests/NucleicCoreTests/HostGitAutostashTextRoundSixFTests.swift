import Foundation
import Testing

@testable import NucleicCore

// Round 6f, writer W7: M16 (`HostGitRefusal.autostashText`, shown when Nucleic refuses a merge, rebase or pull because git
// left an autostash record in a repository agents can change) is written in the same command forms as its siblings M16b
// and M16b-rebase (`HostGitRecoveryTexts.autostashKept`, `rebaseAutostashKept`). The suite reaches pure functions only.
// Round 6h (H3-D159, replacing round 6g's guarded forms, H3-D142): no form is safe for the user; the `--quit` commands are
// for the agent of one of the project's chats, each right after `HostGitRefusal.agentCommandLead`, and the text says why
// with `agentSandboxReason`. `stash show` and `update-ref` are gone with the user's commands (class T).

@Suite("Host git autostash refusal text (M16), round 6f")
struct HostGitAutostashTextRoundSixFTests {
    private let hash = "0badc0de"
    private let verbs = ["merge", "pull", "commit", "rebase", "stash", "", "--upload-pack=/tmp/VALUE-MARKER-3"]
    private let folders: [String?] = [nil, "/r/project/repo", "/r/\u{201C}odd\u{201D}"]

    // Round 6h (H3-D159): the two commands, each right after the fixed lead.
    private let agentMergeQuit = HostGitRefusal.agentCommandLead + "`git merge --quit`"
    private let agentRebaseQuit = HostGitRefusal.agentCommandLead + "`git rebase --quit`"

    /// Every text M16 is built for: the function itself and the refusal's description.
    private var texts: [String] {
        var result: [String] = []
        for verb in verbs {
            for folder in folders {
                result.append(HostGitRefusal.autostashText(verb: verb, subject: "this repository", folder: folder))
                result.append(HostGitRefusal.autostashPresent(verb: verb, repositoryHash: hash, folder: folder).description)
            }
        }
        return result
    }

    /// The backtick spans of `text` that hold a git command (the spans that start with `git `).
    private func gitCommands(in text: String) -> [String] {
        let parts = text.components(separatedBy: "`")
        return stride(from: 1, to: parts.count, by: 2).map { parts[$0] }.filter { $0.hasPrefix("git ") }
    }

    /// Every command M16 gives is for the chat's agent, right after the fixed lead, and the reason follows. FAILS on the
    /// round-6g text, which gave the user guarded commands to run from the terminal.
    @Test func everyCommandIsForTheAgent() {
        for text in texts {
            #expect(text.contains(agentMergeQuit), "\(text)")
            #expect(text.contains(agentRebaseQuit), "\(text)")
            #expect(text.contains(" " + HostGitRefusal.agentSandboxReason + " Then try again."), "\(text)")
            #expect(!text.lowercased().contains("terminal"), "\(text)")
        }
    }

    /// The merge sibling (M16b) gives the same agent form; the rebase sibling (M16b-rebase) gives the app's action End
    /// Rebase and no command at all.
    @Test func theFormsAreTheSiblingsForms() {
        let merge = HostGitRecoveryTexts.autostashKept(subject: "this repository")
        let rebase = HostGitRecoveryTexts.rebaseAutostashKept(subject: "this repository")
        #expect(merge.contains(agentMergeQuit))
        // Round 6i (class T): M16b-rebase'.
        #expect(rebase.contains(
            "Choose \(HostGitRecoveryTexts.endRebaseAction) on its item in the list of interrupted git operations"))
        #expect(gitCommands(in: rebase).isEmpty)
    }

    /// No command for the user remains: no `stash show`, no `update-ref`, no guard prefix; exactly the two `--quit`
    /// commands, each right after the lead. FAILS on the round-6g text (four guarded commands).
    @Test func noUserCommandRemains() {
        for text in texts {
            for gone in ["stash show", "update-ref", "--no-pager", "core.hooksPath", "MERGE_AUTOSTASH"] {
                #expect(!text.contains(gone), "\(gone) in \(text)")
            }
            let commands = gitCommands(in: text)
            #expect(commands == ["git merge --quit", "git rebase --quit"], "\(text)")
            let parts = text.components(separatedBy: "`")
            for index in stride(from: 1, to: parts.count - 1, by: 2) where parts[index].hasPrefix("git") {
                #expect(parts[index - 1].hasSuffix(HostGitRefusal.agentCommandLead), "\(text)")
            }
        }
    }

    /// The order of the sentences, the folder, the fixed phrase of the verb, and no path.
    @Test func theTextIsInItsOrder() throws {
        for text in texts {
            let quit = try #require(text.range(of: agentMergeQuit))
            let stays = try #require(text.range(of: "The changes then stay in the repository's stash list"))
            let reason = try #require(text.range(of: HostGitRefusal.agentSandboxReason))
            #expect(quit.lowerBound < stays.lowerBound && stays.lowerBound < reason.lowerBound)
            #expect(text.hasSuffix("Then try again."))
            // Round 6h: every backticked span right after the agent lead is removed before looking for a `/`.
            #expect(!HostGitTypesTests.withoutAgentCommandSpans(text).contains("/"), "\(text)")
            #expect(!text.contains("\n"))
        }
        let plain = HostGitRefusal.autostashText(verb: "pull", subject: "this repository", folder: "/r/project/repo")
        #expect(plain.hasPrefix("Nucleic didn't merge in this repository: git set changes aside there"))
        // Round 6i (class T, T6h-14): the agent of the chat that works in that folder. Round 6k (class T, RJ5-7, M16''):
        // the agent of one of this project's chats, working in that folder.
        #expect(plain.contains("ask the agent of one of this project's chats, working in the folder \u{201C}repo\u{201D}, "
            + agentMergeQuit))
        let none = HostGitRefusal.autostashText(verb: "stash", subject: "this repository")
        #expect(none.hasPrefix("Nucleic didn't run git in this repository"))
        #expect(none.contains("in the repository's folder, " + agentMergeQuit))   // round 6k (class T): M16'' comma
    }
}
