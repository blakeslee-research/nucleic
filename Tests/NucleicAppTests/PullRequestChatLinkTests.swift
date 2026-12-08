import Foundation
import NucleicCore
import Testing

@testable import NucleicApp

/// Covers the two pure halves of linking a chat to a pull request: the draft the user is handed
/// when a chat is started *for* a PR (`PullRequestChatPrompt`) and the derived PR → chats join
/// the PR viewer renders (`PullRequestChatLinks`).
///
/// Both are pure by design — the prompt so what lands in a composer can be pinned rather than
/// eyeballed, the join because there is no link table to inspect: the relationship is re-derived
/// from `Session` fields on every read, and a rule that silently stops matching would quietly
/// empty the PR viewer's Chats section with nothing to notice it.
@Suite("Pull request ↔ chat linking")
struct PullRequestChatLinkTests {

    // MARK: - Fixtures

    /// `GitHubPullRequest` is decode-only (no memberwise init), so fixtures go through JSON — the
    /// same shape the REST list endpoint returns. Dates are omitted deliberately: they're optional,
    /// nothing here reads them, and including them would drag in the client's date strategy.
    static func pull(
        number: Int = 7,
        title: String = "Teach the router about Grok",
        body: String? = nil,
        head: String = "feature/router",
        base: String = "dev",
        author: String? = "octocat",
        htmlURL: String? = "https://github.com/o/r/pull/7"
    ) -> GitHubPullRequest {
        var fields: [String] = [
            "\"number\":\(number)",
            "\"title\":\(json(title))",
            "\"state\":\"open\"",
            "\"head\":{\"ref\":\(json(head)),\"sha\":\"headsha\",\"label\":\"o:\(head)\"}",
            "\"base\":{\"ref\":\(json(base)),\"sha\":\"basesha\",\"label\":\"o:\(base)\"}",
        ]
        if let body { fields.append("\"body\":\(json(body))") }
        if let author { fields.append("\"user\":{\"login\":\(json(author))}") }
        if let htmlURL { fields.append("\"html_url\":\(json(htmlURL))") }
        let data = Data("{\(fields.joined(separator: ","))}".utf8)
        return try! JSONDecoder().decode(GitHubPullRequest.self, from: data)
    }

    static func file(_ name: String, additions: Int = 3, deletions: Int = 1)
        -> GitHubPullRequestFile
    {
        let data = Data(
            """
            {"filename":\(json(name)),"status":"modified","additions":\(additions),\
            "deletions":\(deletions),"changes":\(additions + deletions)}
            """.utf8)
        return try! JSONDecoder().decode(GitHubPullRequestFile.self, from: data)
    }

    private static func json(_ string: String) -> String {
        String(data: try! JSONEncoder().encode(string), encoding: .utf8)!
    }

    static let project = ProjectID(rawValue: "project")

    static func session(
        _ name: String,
        branch: String? = nil,
        shipBranch: String? = nil,
        prNumber: Int? = nil,
        handoff: PullRequestHandoff? = nil,
        archived: Bool = false
    ) -> Session {
        Session(
            id: SessionID(rawValue: name),
            projectID: project,
            backend: .claudeCode,
            title: name,
            branch: branch,
            transcriptPath: "/tmp/\(name).jsonl",
            shipBranch: shipBranch,
            archived: archived,
            pullRequestNumber: prNumber,
            pullRequestHandoff: handoff,
            createdAt: Date(timeIntervalSince1970: 0),
            updatedAt: Date(timeIntervalSince1970: 0))
    }

    /// The marker a chat opened *for* a PR is born with — what `AppStore.createSession` decodes off
    /// the opening message and keeps on the session.
    static func handoff(
        _ kind: PullRequestHandoff.Kind = .reviewThread,
        number: Int = 7,
        head: String = "feature/router",
        url: String? = "https://github.com/o/r/pull/7"
    ) -> PullRequestHandoff {
        PullRequestHandoff(
            kind: kind, number: number, title: "Teach the router about Grok", headRef: head,
            baseRef: "dev", url: url)
    }

    // MARK: - The draft

    @Test("A sent prompt leads with a handoff the transcript card can decode")
    func draftCarriesADecodableHandoff() {
        for (intent, kind) in [
            (PullRequestChatPrompt.Intent.review, PullRequestHandoff.Kind.review),
            (.addressFeedback, .addressFeedback),
        ] {
            let draft = PullRequestChatPrompt.draft(intent: intent, pull: Self.pull())
            let split = PullRequestHandoff.split(draft)
            #expect(split?.handoff.kind == kind)
            #expect(split?.handoff.number == 7)
            #expect(split?.handoff.title == "Teach the router about Grok")
            #expect(split?.handoff.headRef == "feature/router")
            #expect(split?.handoff.baseRef == "dev")
            #expect(split?.handoff.author == "octocat")
            #expect(split?.handoff.url == "https://github.com/o/r/pull/7")
            // Whole-PR handoffs have no thread to point at.
            #expect(split?.handoff.location == nil)
            #expect(split?.handoff.participants.isEmpty == true)
        }

        // A PR with nothing optional filled in still decodes — the card just says less.
        let sparse = PullRequestChatPrompt.draft(
            intent: .review, pull: Self.pull(author: nil, htmlURL: nil))
        #expect(PullRequestHandoff.split(sparse)?.handoff.author == nil)
        #expect(PullRequestHandoff.split(sparse)?.handoff.url == nil)

        // Nothing is sent for a blank chat, so there is no handoff to mark.
        #expect(PullRequestChatPrompt.draft(intent: .blank, pull: Self.pull()).isEmpty)
    }

    // MARK: - The join

    @Test("A chat is linked by its persisted number or by the head branch")
    func joinUnionsBothRules() {
        let sessions = [
            Self.session("persisted", branch: "nucleic/random-name", prNumber: 7),
            Self.session("on-head", branch: "feature/router"),
            Self.session("ships-into-head", branch: "nucleic/other", shipBranch: "feature/router"),
            Self.session("unrelated", branch: "nucleic/elsewhere"),
            Self.session("other-pr", branch: "nucleic/third", prNumber: 8),
        ]

        let linked = PullRequestChatLinks.chats(
            in: sessions, number: 7, headRef: "feature/router")

        #expect(linked.map(\.title) == ["persisted", "on-head", "ships-into-head"])
    }

    // MARK: - The index (PR row → the one chat behind it)

    // MARK: - The reverse (chat → its PR)

}
