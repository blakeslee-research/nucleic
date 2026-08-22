import Foundation
import NucleicCore
import Testing

@testable import NucleicApp

@Suite("Pull request mergeability presentation")
struct PullRequestPresentationTests {
    private static func pull(
        state: String = "open",
        merged: Bool? = nil,
        mergeableState: String? = nil
    ) -> GitHubPullRequest {
        var fields = [
            "\"number\":7",
            "\"title\":\"Ship it\"",
            "\"state\":\"\(state)\"",
            "\"head\":{\"ref\":\"feature\",\"sha\":\"headsha\"}",
            "\"base\":{\"ref\":\"main\",\"sha\":\"basesha\"}",
        ]
        if let merged { fields.append("\"merged\":\(merged)") }
        if let mergeableState {
            fields.append("\"mergeable_state\":\"\(mergeableState)\"")
        }
        return try! JSONDecoder().decode(
            GitHubPullRequest.self, from: Data("{\(fields.joined(separator: ","))}".utf8))
    }

    @Test func mergedPullDoesNotShowStaleMergeabilityState() {
        let pull = Self.pull(state: "closed", merged: true, mergeableState: "unknown")

        #expect(PullRequestPresentation.mergeabilityHeadline(pull: pull, checks: nil) == "Merged.")
        #expect(PullRequestPresentation.mergeableStateDescription(pull) == nil)
    }

    @Test func openPullStillShowsGitHubMergeabilityState() {
        let pull = Self.pull(mergeableState: "unknown")

        #expect(
            PullRequestPresentation.mergeableStateDescription(pull)
                == "GitHub is still working out whether this can merge.")
    }

    @Test func closedUnmergedPullDoesNotShowMergeabilityState() {
        let pull = Self.pull(state: "closed", merged: false, mergeableState: "dirty")

        #expect(PullRequestPresentation.mergeabilityHeadline(pull: pull, checks: nil)
                == "Closed without merging.")
        #expect(PullRequestPresentation.mergeableStateDescription(pull) == nil)
    }
}
