import Foundation
import Testing

@testable import NucleicCore

/// The marker line that turns a generated pull-request prompt into a transcript card instead of a
/// user bubble. It rides *inside* the message the agent receives, so the parser has to be strict in
/// both directions: every ordinary message must stay a bubble (including every message written by
/// builds that predate the marker), and a real handoff must survive the round trip intact.
@Suite("Pull request handoff marker")
struct PullRequestHandoffTests {

    private static func handoff(
        kind: PullRequestHandoff.Kind = .review,
        location: String? = nil,
        participants: [String] = []
    ) -> PullRequestHandoff {
        PullRequestHandoff(
            kind: kind, number: 7, title: "Teach the router about Grok",
            headRef: "feature/router", baseRef: "dev",
            url: "https://github.com/o/r/pull/7", headSHA: "deadbee",
            author: "octocat",
            location: location, participants: participants)
    }

    @Test("The head SHA survives the round trip, and an older marker without one still decodes")
    func carriesTheHeadCommitThatDraftsArePinnedTo() {
        #expect(PullRequestHandoff.split(Self.handoff().prefixed("Body."))?.handoff.headSHA
            == "deadbee")

        // Written by a build that predates the field: absent, not null, and must still be a handoff.
        let older = "<!-- nucleic:pr-handoff {\"baseRef\":\"dev\",\"headRef\":\"f\","
            + "\"kind\":\"review\",\"number\":7,\"participants\":[],\"title\":\"T\"} -->\nBody."
        let split = PullRequestHandoff.split(older)
        #expect(split?.handoff.headSHA == nil)
        #expect(split?.body == "Body.")
    }

}
