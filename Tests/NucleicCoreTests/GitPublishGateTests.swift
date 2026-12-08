import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// The gate that stands between an agent and the user's git history. The same two things have to
/// hold as for ``GitHubPublishGate``: it must recognize every way git commits or pushes (a miss is
/// a commit authored under the user's name that nobody approved), and it must never be satisfied by
/// a *remembered* allow — including one remembered from the ordinary `Bash` request the command
/// arrives inside, which is the hole this gate exists to close.
@Suite("Git publish gate")
struct GitPublishGateTests {

    // MARK: Classification

    @Test("Everything that writes under the user's name is gated")
    func gatesWrites() {
        let gated: [[String]] = [
            ["commit", "-m", "Fix the thing"],
            ["commit", "-am", "Fix the thing"],
            ["commit", "--amend", "--no-edit"],
            ["commit", "-F", "/tmp/msg"],
            ["push"],
            ["push", "origin", "HEAD"],
            ["push", "--force", "origin", "feature"],
            ["push", "-u", "origin", "feature"],
            ["push", "--delete", "origin", "old-branch"],
            // A leading `git` / absolute path is tolerated, as a caller may report either.
            ["git", "commit", "-m", "x"],
            ["/usr/bin/git", "push"],
            // Global options ahead of the subcommand don't hide it.
            ["-C", "/repo", "commit", "-m", "x"],
        ]
        for argv in gated {
            #expect(
                GitPublishGate.gatedAction(argv: argv) != nil,
                "should be gated: \(argv.joined(separator: " "))")
        }
    }

    @Test("Reads and ordinary working-tree work run without a prompt")
    func allowsEverythingElse() {
        let allowed: [[String]] = [
            ["status"],
            ["log", "--oneline", "-10"],
            ["diff", "--cached"],
            ["show", "HEAD"],
            ["add", "-A"],
            ["restore", "--staged", "file.swift"],
            ["checkout", "-b", "work/x"],
            ["switch", "main"],
            ["merge", "origin/main"],
            ["rebase", "-i", "HEAD~3"],
            ["stash", "push", "-u"],
            ["fetch", "--all"],
            ["pull", "--rebase"],
            ["worktree", "add", "/tmp/wt", "HEAD"],
            ["rev-parse", "HEAD"],
            ["--version"],
            [],
            // A dry run writes nothing and publishes nothing.
            ["push", "--dry-run"],
            ["push", "--dry-run", "origin", "HEAD"],
        ]
        for argv in allowed {
            #expect(
                GitPublishGate.gatedAction(argv: argv) == nil,
                "should not prompt: \(argv.joined(separator: " "))")
        }
    }

    @Test("A force push is flagged, an ordinary one is not")
    func spotsAForcePush() {
        for argv in [
            ["push", "--force"], ["push", "-f", "origin", "main"],
            ["push", "--force-with-lease=main"], ["push", "--force-if-includes"],
            ["push", "--delete", "origin", "old"], ["push", "-fu", "origin", "main"],
        ] {
            #expect(
                GitPublishGate.isDestructivePush(argv: argv),
                "should read as destructive: \(argv.joined(separator: " "))")
        }
        for argv in [
            ["push"], ["push", "origin", "HEAD"], ["push", "-u", "origin", "feature"],
            ["push", "--tags"],
            // `-f` after `--` is a refspec, not a flag.
            ["push", "origin", "--", "-f"],
            // Not a push at all.
            ["commit", "-m", "force"],
        ] {
            #expect(
                !GitPublishGate.isDestructivePush(argv: argv),
                "should not read as destructive: \(argv.joined(separator: " "))")
        }
    }

    // MARK: Shell commands

    /// The second lock on the same door: the `Bash` request that *contains* a commit or a push is
    /// held to the gate's rule too, so no remembered allow and no auto mode answers it.
    @Test("A commit or push hiding in a shell pipeline is recognized")
    func recognizesPublishesInShellCommands() {
        for command in [
            "git commit -m 'x'",
            "cd /repo && git add -A && git commit -m 'x' && git push",
            "git push origin HEAD",
            "sudo git push",
            "if true; then git commit -am wip; fi",
            "/usr/bin/git push --force",
            // A heredoc message is data, and the commit around it is still a commit.
            "git commit -F - <<'EOF'\nSubject\nEOF",
        ] {
            #expect(GitPublishGate.commandPublishes(command), "should be recognized: \(command)")
        }
        for command in [
            "git status", "git add -A && git diff --cached", "ls -l", "",
            "git push --dry-run",
            // Prose that merely mentions the words, inside a message body.
            "git add -A && echo 'remember to commit and push later'",
        ] {
            #expect(!GitPublishGate.commandPublishes(command), "should not be flagged: \(command)")
        }
    }

    /// The hole this closes: before it, an "Allow Always" remembered from any harmless `Bash` call
    /// answered the next one silently, and Auto mode allowed `.execute`/`.network` outright — so a
    /// commit and a push could both land without a card.
    @Test("Neither a remembered Bash allow nor auto mode answers a commit or push")
    func bashApprovalIsNeverRememberedForAPublish() async throws {
        let approvals = ApprovalCoordinator()
        let harmless = ApprovalRequest(
            id: .generate(), sessionID: SessionID(rawValue: "s1"), toolCallID: nil,
            toolName: "Bash", input: .object(["command": .string("ls -l")]),
            title: "ls -l", risk: .execute, createdAt: Date())
        async let decided: Void = {
            _ = await approvals.waitForDecision(harmless)
        }()
        try await Task.sleep(for: .milliseconds(20))
        await approvals.resolve(harmless.id, .allowAlways(.toolName), by: "test")
        await decided

        // The rule is live for ordinary commands…
        #expect(
            await approvals.cachedDecision(
                toolName: "Bash", input: .object(["command": .string("cat README.md")])) != nil)
        // …and refuses to cover the writes the user is accountable for.
        for command in ["git commit -m 'x'", "git push", "gh pr comment 1 --body hi"] {
            let input = JSONValue.object(["command": .string(command)])
            #expect(
                await approvals.cachedDecision(toolName: "Bash", input: input) == nil,
                "remembered allow must not cover: \(command)")
            // Auto is the user's standing decision to allow everything, so it does cover them.
            #expect(
                NucleicApprovalPolicy.shouldAutoApprove(
                    autoApprove: true,
                    risk: RiskClassifier.classify(toolName: "Bash", input: input),
                    requiresExplicitUserDecision: NucleicApprovalPolicy
                        .requiresExplicitUserDecision(toolName: "Bash", input: input)),
                "auto mode covers: \(command)")
            #expect(
                ApprovalCoordinator.forbidsRememberedAllow(toolName: "Bash", input: input),
                "the card must not offer a remembered allow for: \(command)")
        }
        // An allow remembered from a publish *card itself* is no better: approving one commit is
        // not approving the next one.
        let publish = ApprovalRequest(
            id: .generate(), sessionID: SessionID(rawValue: "s1"), toolCallID: nil,
            toolName: GitPublishGate.qualifiedToolName,
            input: .object(["command": .string("git commit -m 'first'")]),
            title: "Commit: first", risk: .network, createdAt: Date())
        async let published: Void = {
            _ = await approvals.waitForDecision(publish)
        }()
        try await Task.sleep(for: .milliseconds(20))
        await approvals.resolve(publish.id, .allowAlways(.toolName), by: "test")
        await published
        #expect(
            await approvals.cachedDecision(
                toolName: GitPublishGate.qualifiedToolName,
                input: .object(["command": .string("git commit -m 'second'")])) == nil)

        // The three tools whose every call is a different thing to consent to — so the card never
        // offers a remembered allow for any of them.
        for tool in [
            GitPublishGate.qualifiedToolName, GitHubPublishGate.qualifiedToolName,
            MCPApprovalServer.qualifiedCopyArtifactToolName,
        ] {
            #expect(
                ApprovalCoordinator.forbidsRememberedAllow(toolName: tool, input: .object([:])),
                "\(tool) must never be remembered")
        }

        // Ordinary work is untouched: auto mode still runs it, and the card still offers the button.
        let read = JSONValue.object(["command": .string("git status")])
        #expect(
            NucleicApprovalPolicy.shouldAutoApprove(
                autoApprove: true, risk: RiskClassifier.classify(toolName: "Bash", input: read),
                requiresExplicitUserDecision: NucleicApprovalPolicy.requiresExplicitUserDecision(
                    toolName: "Bash", input: read)))
        #expect(!ApprovalCoordinator.forbidsRememberedAllow(toolName: "Bash", input: read))
    }

    // MARK: Decision

    private func call(
        _ argv: [String], message: String? = nil, context: String? = nil
    ) -> MCPApprovalServer.GitGateCall {
        MCPApprovalServer.GitGateCall(
            argv: argv, cwd: "/repo", message: message, context: context, sessionID: "s1")
    }

    private static let session = SessionID(rawValue: "s1")

    /// Session teardown denies everything still suspended, so an interrupted run can't commit on
    /// its way out.
    @Test("A cancelled session denies the commit it was holding")
    func teardownDeniesAHeldCommit() async throws {
        let approvals = ApprovalCoordinator()
        let events = EventLog()
        async let decision = GitPublishGate.decide(
            call(["commit", "-m", "x"]), sessionID: Self.session, approvals: approvals,
            emit: { events.append($0) })

        var request: ApprovalRequest?
        for _ in 0..<200 where request == nil {
            request = events.firstRequest
            if request == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        _ = try #require(request)
        await approvals.cancelOutstanding(reason: "session ended")
        guard case .deny = await decision else {
            Issue.record("teardown must deny a held commit")
            return
        }
    }

    // MARK: Briefing

    /// Collects the events `decide` emits. A plain class behind a lock: `decide` runs on the
    /// caller's isolation, so the test's own actor context is the only writer.
    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [AgentEvent.Kind] = []

        func append(_ kind: AgentEvent.Kind) {
            lock.lock(); defer { lock.unlock() }
            storage.append(kind)
        }

        var kinds: [AgentEvent.Kind] {
            lock.lock(); defer { lock.unlock() }
            return storage
        }

        var firstRequest: ApprovalRequest? {
            kinds.compactMap { kind -> ApprovalRequest? in
                if case .approvalRequested(let request) = kind { return request }
                return nil
            }.first
        }
    }
}
