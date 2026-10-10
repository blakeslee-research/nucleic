import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

@Suite("Pull request review payload")
struct PullRequestReviewTests {
    private func input(_ json: String) -> JSONValue {
        try! JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
    }

    @Test func decodesAFullCall() {
        let review = PullRequestReview.review(from: input("""
            {
              "summary": "Read the diff end to end.",
              "verdict": "request_changes",
              "findings": [
                {"file": "a.swift", "line": 12, "severity": "blocker",
                 "title": "Force unwrap", "detail": "Crashes on an empty response."},
                {"severity": "praise", "title": "Nice test coverage"}
              ]
            }
            """))

        #expect(review?.summary == "Read the diff end to end.")
        #expect(review?.verdict == .requestChanges)
        #expect(review?.findings.count == 2)
        #expect(review?.findings[0].anchor?.path == "a.swift")
        #expect(review?.findings[0].anchor?.line == 12)
        #expect(review?.anchoredFindings.count == 1)
    }

    @Test func fallsBackRatherThanDroppingFindingsOnAnInventedWord() {
        let review = PullRequestReview.review(from: input("""
            {"summary": "s", "verdict": "looks-good",
             "findings": [{"title": "t", "severity": "critical"}]}
            """))

        #expect(review?.verdict == .comment)
        #expect(review?.findings.first?.severity == .concern)
    }

    @Test func toleratesAReviewWithNoFindingsAtAll() {
        let review = PullRequestReview.review(from: input("""
            {"summary": "Nothing to flag.", "verdict": "approve"}
            """))

        #expect(review?.verdict == .approve)
        #expect(review?.findings.isEmpty == true)
    }

    @Test func rejectsACallThatSaysNothing() {
        #expect(PullRequestReview.review(from: input(#"{"verdict": "approve"}"#)) == nil)
        #expect(PullRequestReview.review(from: input(#"{"summary": "   "}"#)) == nil)
        // A finding with no words in it is dropped, and a review of only those says nothing.
        #expect(PullRequestReview.review(
            from: input(#"{"findings": [{"file": "a.swift", "line": 2}]}"#)) == nil)
    }

    @Test func keepsAFindingThatCannotBePinnedAnywhere() {
        let review = PullRequestReview.review(from: input("""
            {"summary": "s", "verdict": "comment",
             "findings": [{"title": "About the change as a whole"},
                          {"file": "  ", "line": 0, "title": "Neither usable"}]}
            """))

        #expect(review?.findings.count == 2)
        #expect(review?.anchoredFindings.isEmpty == true)
    }

    @Test func promotesADetailOnlyFindingSoTheCardHasSomethingToShow() {
        let review = PullRequestReview.review(from: input("""
            {"summary": "s", "verdict": "comment", "findings": [{"detail": "Only a detail."}]}
            """))

        #expect(review?.findings.first?.title == "Only a detail.")
        #expect(review?.findings.first?.detail == "")
    }

    @Test func foldsTheSeverityIntoTheCommentTheUserWouldSend() {
        let blocker = PullRequestReview.Finding(severity: .blocker, title: "Leaks", detail: "why")
        let plain = PullRequestReview.Finding(severity: .concern, title: "Hmm")

        #expect(blocker.commentBody == "**Blocker: Leaks**\n\nwhy")
        // `concern` is the default, so it isn't announced — an unqualified comment reads as prose.
        #expect(plain.commentBody == "**Hmm**")
    }

    @Test func matchesBothTheBareAndQualifiedToolName() {
        #expect(PullRequestReview.isReviewTool("nucleic_pull_request_review"))
        #expect(PullRequestReview.isReviewTool("mcp__nucleic__nucleic_pull_request_review"))
        #expect(!PullRequestReview.isReviewTool("nucleic_review_plan"))
    }

    @Test func roundTripsThroughCodable() throws {
        let review = PullRequestReview(
            summary: "s", verdict: .approve,
            findings: [.init(file: "a.swift", line: 1, severity: .nit, title: "t", detail: "d")])
        let data = try JSONEncoder().encode(review)

        #expect(try JSONDecoder().decode(PullRequestReview.self, from: data) == review)
    }
}
