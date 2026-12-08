import Foundation
import Testing

@testable import NucleicCore

@Suite("gh command summary")
struct GhCommandSummaryTests {

    @Test func classifiesPullRequestActions() {
        let create = GhCommandSummary.classify(argv: ["pr", "create", "--title", "Fix the bug"])
        #expect(create?.kind == "pr.create")
        #expect(create?.label == "Open PR: Fix the bug")
        #expect(create?.isMutating == true)
        #expect(create?.isMerge == false)

        // No title → a generic label.
        #expect(GhCommandSummary.classify(argv: ["pr", "create"])?.label == "Open a pull request")

        let merge = GhCommandSummary.classify(argv: ["pr", "merge", "42", "--squash"])
        #expect(merge?.kind == "pr.merge")
        #expect(merge?.label == "Merge pull request #42")
        #expect(merge?.isMerge == true)
        #expect(merge?.pullRequestNumber == 42)

        #expect(GhCommandSummary.classify(argv: ["pr", "close", "7"])?.label == "Close pull request #7")

        let comment = GhCommandSummary.classify(
            argv: ["pr", "comment", "139", "--body", "this is a suggestion"])
        #expect(comment?.pullRequestNumber == 139)
        #expect(comment?.issueCommentBody == "this is a suggestion")

        let bodyFile = GhCommandSummary.classify(
            argv: ["pr", "comment", "139", "--body-file", "/tmp/comment.md"])
        #expect(bodyFile?.pullRequestNumber == 139)
        #expect(bodyFile?.issueCommentBody == nil)
    }

    @Test func classifiesApiByMethod() {
        // A bare api call is a GET (read) → nil.
        #expect(GhCommandSummary.classify(argv: ["api", "/repos/me/x"]) == nil)

        // An explicit write method is mutating.
        let post = GhCommandSummary.classify(argv: ["api", "-X", "POST", "/repos/me/x/issues"])
        #expect(post?.kind == "api")
        #expect(post?.label == "GitHub API POST /repos/me/x/issues")
        #expect(post?.isMutating == true)

        // A field flag forces a POST even without -X.
        #expect(GhCommandSummary.classify(argv: ["api", "/x", "-f", "a=b"])?.kind == "api")
        #expect(GhCommandSummary.classify(argv: ["api", "/x", "-f", "a=b"])?.label == "GitHub API POST /x")
    }

}
