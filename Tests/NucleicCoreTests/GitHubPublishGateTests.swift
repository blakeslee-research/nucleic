import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// The gate that stands between an agent and anything the user's coworkers can read. Two things
/// have to hold for it to be worth having: it must recognize every way `gh` publishes (a miss is a
/// comment nobody approved), and it must never satisfy a publish from a *remembered* allow (a hit
/// on the cache is the same comment, one card later).
@Suite("GitHub publish gate")
struct GitHubPublishGateTests {

    // MARK: Classification

    @Test("Everything others would read is gated")
    func gatesPublishingCommands() {
        let publishing: [[String]] = [
            ["pr", "comment", "42", "--body", "looks good"],
            ["pr", "review", "42", "--approve"],
            ["pr", "create", "--title", "Fix", "--body", "…"],
            ["pr", "merge", "42", "--squash"],
            ["pr", "close", "42"],
            ["pr", "reopen", "42"],
            ["pr", "edit", "42", "--title", "Fix again"],
            ["pr", "ready", "42"],
            ["issue", "create", "--title", "Broken"],
            ["issue", "comment", "7", "--body", "same here"],
            ["issue", "close", "7"],
            ["release", "create", "v1.2.0"],
            ["release", "edit", "v1.2.0"],
            ["gist", "create", "notes.md"],
            ["api", "-X", "POST", "repos/o/r/issues/1/comments", "-f", "body=hi"],
            ["api", "repos/o/r/issues/1/comments", "-f", "body=hi"],  // a field forces a POST
            ["api", "-X", "PATCH", "repos/o/r/pulls/1"],
            ["api", "-X", "DELETE", "repos/o/r/issues/comments/9"],
            // A leading `gh` / absolute path is tolerated, as the shim may report either.
            ["gh", "pr", "comment", "42", "--body", "hi"],
            ["/usr/bin/gh", "pr", "comment", "42", "--body", "hi"],
        ]
        for argv in publishing {
            #expect(
                GitHubPublishGate.publishingAction(argv: argv) != nil,
                "should be gated: \(argv.joined(separator: " "))")
        }
    }

    @Test("Reads, local work, and settings run without a prompt")
    func allowsEverythingElse() {
        let allowed: [[String]] = [
            ["pr", "view", "42"],
            ["pr", "list"],
            ["pr", "diff", "42"],
            ["pr", "checkout", "42"],
            ["pr", "status"],
            ["pr", "checks", "42"],
            ["issue", "list"],
            ["issue", "view", "7"],
            ["release", "list"],
            ["release", "view", "v1.2.0"],
            ["repo", "view"],
            ["repo", "clone", "o/r"],
            ["run", "list"],
            ["api", "repos/o/r/pulls/1"],  // a bare `gh api` is a GET
            ["api", "-X", "GET", "repos/o/r/pulls/1"],
            ["auth", "status"],
            ["--version"],
            [],
            // Modelled and reported, but not prose a coworker reads: settings and CI.
            ["secret", "set", "TOKEN"],
            ["variable", "set", "FLAG", "--body", "1"],
            ["label", "create", "bug"],
            ["workflow", "run", "ci.yml"],
            ["run", "rerun", "12"],
            ["cache", "delete", "3"],
            ["repo", "sync"],
            ["ssh-key", "add", "id.pub"],
        ]
        for argv in allowed {
            #expect(
                GitHubPublishGate.publishingAction(argv: argv) == nil,
                "should not prompt: \(argv.joined(separator: " "))")
        }
    }

    /// The shim's coarse `gatedNouns` pre-filter decides what the host is even asked about, so a
    /// publishing kind whose noun is missing from it would never reach the gate at all.
    @Test("The shim's pre-filter covers every noun the host would gate")
    func preFilterCoversEveryGatedKind() {
        let mustReachTheGate: [[String]] = [
            ["pr", "comment", "1", "--body", "x"],
            ["issue", "comment", "1", "--body", "x"],
            ["release", "create", "v1"],
            ["gist", "create", "f.md"],
            ["api", "-X", "POST", "repos/o/r/issues/1/comments"],
        ]
        for argv in mustReachTheGate {
            let op = GitHubPublishGate.publishingAction(argv: argv)
            #expect(op != nil)
            let noun = op?.kind.split(separator: ".").first.map(String.init) ?? ""
            #expect(
                GitHubPublishGate.gatedNouns.contains(noun),
                "\(noun) is gated by the host but never asked about by the shim")
        }
    }

    @Test("The denial points the agent at the draft path instead of a retry")
    func denialNamesTheDraftPath() throws {
        let op = GitHubPublishGate.publishingAction(argv: ["pr", "review", "42", "--approve"])
        let message = GitHubPublishGate.denial(try #require(op))
        #expect(message.contains("nucleic_pull_request_review"))
        #expect(message.lowercased().contains("do not retry"))
        // The raw-HTTP end-run is named explicitly; an agent told only "don't use gh" reaches for it.
        #expect(message.contains("curl"))
    }

    @Test("The command line on the card reads like what the agent typed")
    func rendersTheCommand() {
        #expect(
            GitHubPublishGate.commandLine(["gh", "pr", "comment", "42", "--body", "looks good"])
                == "gh pr comment 42 --body 'looks good'")
        #expect(
            GitHubPublishGate.commandLine(["pr", "merge", "42", "--squash"])
                == "gh pr merge 42 --squash")
        #expect(GitHubPublishGate.commandLine(["issue", "create", "--title", "It's broken"])
            == #"gh issue create --title 'It'\''s broken'"#)
    }

    // MARK: Decision

    private func call(_ argv: [String], bodies: [String] = []) -> MCPApprovalServer.GhGateCall {
        MCPApprovalServer.GhGateCall(
            argv: argv, cwd: "/repo", bodies: bodies, sessionID: "s1")
    }

    private static let session = SessionID(rawValue: "s1")

    @Test("A read resolves immediately and never raises a card")
    func readsResolveWithoutAnApproval() async {
        let approvals = ApprovalCoordinator()
        let events = EventLog()
        let decision = await GitHubPublishGate.decide(
            call(["pr", "view", "42"]), sessionID: Self.session, approvals: approvals,
            emit: { events.append($0) })
        #expect(decision == .allow)
        #expect(events.kinds.isEmpty)
    }

    @Test("In an Auto chat a publish goes through without a card")
    func autoAllowsAPublishWithoutACard() async {
        let approvals = ApprovalCoordinator()
        let events = EventLog()
        let decision = await GitHubPublishGate.decide(
            call(["pr", "comment", "42", "--body", "ship it"], bodies: ["ship it"]),
            sessionID: Self.session, approvals: approvals, autoApprove: true,
            emit: { events.append($0) })
        #expect(decision == .allow)
        #expect(events.kinds.isEmpty)
    }

    @Test("A publish suspends on the user's answer, and a deny carries the hand-over message")
    func publishSuspendsAndDenyExplainsItself() async throws {
        let approvals = ApprovalCoordinator()
        let events = EventLog()

        async let decision = GitHubPublishGate.decide(
            call(["pr", "comment", "42", "--body", "ship it"], bodies: ["ship it"]),
            sessionID: Self.session, approvals: approvals,
            emit: { events.append($0) })

        // The card must be up — with the body on it — before anything is published.
        var request: ApprovalRequest?
        for _ in 0..<200 where request == nil {
            request = events.firstRequest
            if request == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        let pending = try #require(request)
        #expect(pending.toolName == GitHubPublishGate.qualifiedToolName)
        #expect(pending.risk == .network)  // isHigh ⇒ no one-tap allow from a phone notification
        #expect(pending.risk.isHigh)
        #expect(pending.input["bodies"]?.arrayValue?.first?.stringValue == "ship it")
        #expect(pending.input["command"]?.stringValue?.hasPrefix("gh pr comment 42") == true)

        await approvals.resolve(pending.id, .deny(reason: "no"), by: "test")
        let resolved = await decision
        guard case .deny(let reason) = resolved else {
            Issue.record("expected a deny, got \(resolved)")
            return
        }
        #expect(reason.contains("nucleic_pull_request_review"))
    }

    /// The point of the "no remembered allow" rule: an always-rule recorded for this tool (from an
    /// earlier post, or from anything else that shares the name) must not satisfy the next publish.
    @Test("A remembered allow does not wave the next publish through")
    func rememberedAllowDoesNotSatisfyTheNextPublish() async throws {
        let approvals = ApprovalCoordinator()
        let events = EventLog()

        // Record an always-rule the ordinary cached path would honour.
        let first = ApprovalRequest(
            id: .generate(), sessionID: Self.session, toolCallID: nil,
            toolName: GitHubPublishGate.qualifiedToolName,
            input: .object(["command": .string("gh pr comment 1 --body x")]),
            title: "Comment on pull request #1", risk: .network, createdAt: Date())
        async let firstDecision: Void = {
            _ = await approvals.waitForDecision(first)
        }()
        try await Task.sleep(for: .milliseconds(20))
        await approvals.resolve(first.id, .allowAlways(.toolName), by: "test")
        await firstDecision
        // Two independent reasons the next publish can't be answered from that rule: the cached
        // path refuses this tool outright, and the gate below never consults it in the first place.
        #expect(
            await approvals.cachedDecision(
                toolName: GitHubPublishGate.qualifiedToolName,
                input: .object(["command": .string("gh pr comment 2 --body y")])) == nil)
        // The same rule on an ordinary tool still works, so the refusal above is about *this* tool
        // and not a coordinator that stopped remembering anything.
        let ordinary = ApprovalRequest(
            id: .generate(), sessionID: Self.session, toolCallID: nil, toolName: "Bash",
            input: .object(["command": .string("ls")]), title: "ls", risk: .execute,
            createdAt: Date())
        async let ordinaryDecision: Void = {
            _ = await approvals.waitForDecision(ordinary)
        }()
        try await Task.sleep(for: .milliseconds(20))
        await approvals.resolve(ordinary.id, .allowAlways(.toolName), by: "test")
        await ordinaryDecision
        #expect(
            await approvals.cachedDecision(
                toolName: "Bash", input: .object(["command": .string("ls -l")])) != nil)

        // The next publish still stops.
        async let second = GitHubPublishGate.decide(
            call(["pr", "comment", "2", "--body", "y"], bodies: ["y"]),
            sessionID: Self.session, approvals: approvals,
            emit: { events.append($0) })

        var request: ApprovalRequest?
        for _ in 0..<200 where request == nil {
            request = events.firstRequest
            if request == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        let pending = try #require(request)
        await approvals.resolve(pending.id, .allow(), by: "test")
        #expect(await second == .allow)
    }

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
