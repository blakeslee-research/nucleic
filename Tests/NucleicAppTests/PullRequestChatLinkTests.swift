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
            createdAt: Date(timeIntervalSince1970: 0),
            updatedAt: Date(timeIntervalSince1970: 0))
    }

    // MARK: - The draft

    @Test("Every intent but blank names the PR, its branches, and what to do")
    func draftCarriesTheFacts() {
        let pull = Self.pull(body: "Adds a routing table.")
        for intent in [PullRequestChatPrompt.Intent.review, .addressFeedback] {
            // The prompt is sent, not typed, so it leads with the marker the transcript card
            // decodes; the prose the agent reads starts under it.
            let draft = PullRequestHandoff.strip(
                PullRequestChatPrompt.draft(intent: intent, pull: pull))
            #expect(draft.hasPrefix("#7 Teach the router about Grok"))
            #expect(draft.contains("`feature/router` → `dev`"))
            #expect(draft.contains("Author: @octocat"))
            #expect(draft.contains("https://github.com/o/r/pull/7"))
            #expect(draft.contains("Adds a routing table."))
            // Whatever the instruction says, it has to name the branch the work is on — the agent
            // is standing on it and nothing else in the draft tells it which one matters.
            #expect(draft.contains("`feature/router`"))
        }
    }

    @Test("The intent picks the instruction, and only the instruction")
    func intentPicksTheInstruction() {
        let pull = Self.pull()
        let review = PullRequestHandoff.strip(
            PullRequestChatPrompt.draft(intent: .review, pull: pull))
        let feedback = PullRequestHandoff.strip(
            PullRequestChatPrompt.draft(intent: .addressFeedback, pull: pull))

        #expect(review.contains("Review this pull request"))
        #expect(review.contains("Don't change anything unless I ask"))
        #expect(!review.contains("Address the review feedback"))

        #expect(feedback.contains("Address the review feedback"))
        #expect(!feedback.contains("Don't change anything"))

        // Same facts, different closing line: everything up to the instruction is identical.
        let sharedPrefix = review.commonPrefix(with: feedback)
        #expect(sharedPrefix.contains("#7 Teach the router about Grok"))
        #expect(sharedPrefix.contains("`feature/router` → `dev`"))
    }

    @Test("A blank chat is blank — nothing is parked in the composer")
    func blankIntentDraftsNothing() {
        #expect(PullRequestChatPrompt.draft(intent: .blank, pull: Self.pull()).isEmpty)
        #expect(
            PullRequestChatPrompt.draft(
                intent: .blank, pull: Self.pull(), files: [Self.file("a.swift")],
                headAvailableLocally: false
            ).isEmpty)
    }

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

    @Test("The changed-file manifest is capped, and says how much it left out")
    func fileListIsCapped() {
        let limit = PullRequestChatPrompt.fileListLimit
        let many = (0..<(limit + 5)).map { Self.file("Sources/File\($0).swift") }
        let draft = PullRequestChatPrompt.draft(intent: .review, pull: Self.pull(), files: many)

        #expect(draft.contains("- `Sources/File0.swift` (+3/-1)"))
        #expect(draft.contains("- `Sources/File\(limit - 1).swift`"))
        #expect(!draft.contains("- `Sources/File\(limit).swift`"))
        #expect(draft.contains("…and 5 more"))

        // Under the cap there is nothing to apologize for.
        let few = PullRequestChatPrompt.draft(
            intent: .review, pull: Self.pull(), files: [Self.file("only.swift")])
        #expect(few.contains("- `only.swift`"))
        #expect(!few.contains("more"))
    }

    @Test("An unreachable head branch is said out loud, naming the base it stood on instead")
    func forkFallbackIsDisclosed() {
        let pull = Self.pull(head: "contributor:patch-1", base: "dev")
        let onHead = PullRequestChatPrompt.draft(intent: .review, pull: pull)
        let onBase = PullRequestChatPrompt.draft(
            intent: .review, pull: pull, headAvailableLocally: false)

        #expect(!onHead.contains("isn't available in this checkout"))
        #expect(onBase.contains("`contributor:patch-1` isn't available in this checkout"))
        #expect(onBase.contains("standing on `dev` instead"))
        // The note is appended, not substituted: the instruction above it still stands.
        #expect(onBase.contains("Review this pull request"))
    }

    @Test("A PR with no body, author, or URL still drafts something usable")
    func sparsePullStillDrafts() {
        let draft = PullRequestHandoff.strip(
            PullRequestChatPrompt.draft(
                intent: .review, pull: Self.pull(body: nil, author: nil, htmlURL: nil)))
        #expect(draft.hasPrefix("#7 Teach the router about Grok"))
        #expect(!draft.contains("Author:"))
        #expect(!draft.contains("Link:"))
        #expect(!draft.contains("## Description"))
        #expect(draft.contains("Review this pull request"))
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

    @Test("Input order is preserved, so a newest-first list stays newest-first")
    func joinPreservesOrder() {
        let sessions = [
            Self.session("newest", branch: "feature/router"),
            Self.session("older", prNumber: 7),
        ]
        #expect(
            PullRequestChatLinks.chats(in: sessions, number: 7, headRef: "feature/router")
                .map(\.title) == ["newest", "older"])
    }

    @Test("Archived chats are excluded unless asked for")
    func archivedExcludedByDefault() {
        let sessions = [
            Self.session("live", prNumber: 7),
            Self.session("archived", prNumber: 7, archived: true),
        ]
        #expect(
            PullRequestChatLinks.chats(in: sessions, number: 7, headRef: nil).map(\.title)
                == ["live"])
        #expect(
            PullRequestChatLinks.chats(
                in: sessions, number: 7, headRef: nil, includeArchived: true
            ).map(\.title) == ["live", "archived"])
    }

    @Test("Without a head ref the join falls back to the persisted number rather than guessing")
    func unknownHeadRefNarrowsToPersistedNumber() {
        let sessions = [
            Self.session("persisted", branch: "feature/router", prNumber: 7),
            Self.session("branch-only", branch: "feature/router"),
        ]
        #expect(
            PullRequestChatLinks.chats(in: sessions, number: 7, headRef: nil).map(\.title)
                == ["persisted"])
        // An empty ref is the same non-answer as a missing one — it must never match the many
        // sessions that have no branch at all.
        #expect(
            PullRequestChatLinks.chats(in: sessions, number: 7, headRef: "").map(\.title)
                == ["persisted"])
    }

    @Test("A chat linked to a different PR on the same branch is still that PR's chat")
    func persistedNumberDoesNotExcludeBranchMatches() {
        // Reopening a PR gives it a new number while the branch stays put. The union means the
        // chat shows up under both, which is the honest answer — it worked on that branch.
        let session = Self.session("reopened", branch: "feature/router", prNumber: 6)
        #expect(
            !PullRequestChatLinks.chats(in: [session], number: 7, headRef: "feature/router")
                .isEmpty)
        #expect(
            !PullRequestChatLinks.chats(in: [session], number: 6, headRef: "feature/router")
                .isEmpty)
    }
}
