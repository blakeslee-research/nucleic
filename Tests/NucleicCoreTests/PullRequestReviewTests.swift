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

}
