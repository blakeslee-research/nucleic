import Foundation
import Testing

@testable import NucleicProtocol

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

    @Test("A marked message round-trips: every field back, prose untouched")
    func roundTrips() {
        let original = Self.handoff(
            kind: .reviewThread, location: "Sources/App/Store.swift:42",
            participants: ["octocat", "hubot"])
        let message = original.prefixed("#7 Teach the router about Grok\n\nAddress this.")

        let split = PullRequestHandoff.split(message)
        #expect(split?.handoff == original)
        #expect(split?.body == "#7 Teach the router about Grok\n\nAddress this.")
    }

    @Test("The marker is an HTML comment on its own first line, so rendered prose never shows it")
    func markerIsAnInvisibleFirstLine() {
        let message = Self.handoff().prefixed("Body.")
        let first = message.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
        #expect(first.hasPrefix("<!-- nucleic:pr-handoff "))
        #expect(first.hasSuffix(" -->"))
        // One line: a multi-line marker would break the first-line-only rule below.
        #expect(!first.dropFirst().contains("\n"))
    }

    @Test("Anything that isn't a first-line marker stays an ordinary message")
    func nonMarkersAreNotDetected() {
        // The common case: a message from before this existed, or one a person typed.
        #expect(PullRequestHandoff.split("Please review #7 on feature/router.") == nil)
        #expect(PullRequestHandoff.split("") == nil)

        // Quoted rather than emitted — a marker further down the message is prose, not a header.
        let quoted = "Here's what it emits:\n\n" + Self.handoff().markerLine()
        #expect(PullRequestHandoff.split(quoted) == nil)

        // Marker-shaped but not decodable.
        #expect(PullRequestHandoff.split("<!-- nucleic:pr-handoff {\"kind\":\"nope\"} -->") == nil)
        #expect(PullRequestHandoff.split("<!-- nucleic:pr-handoff not json -->") == nil)
        #expect(PullRequestHandoff.split("<!-- something else -->\nBody.") == nil)
    }

    @Test("The body comes back trimmed, so the card never opens on blank lines")
    func bodyIsTrimmed() {
        let message = Self.handoff().markerLine() + "\n\n\n  Body.\n\n"
        #expect(PullRequestHandoff.split(message)?.body == "Body.")
        // A marker with nothing under it is a valid, if empty, handoff.
        #expect(PullRequestHandoff.split(Self.handoff().markerLine())?.body == "")
    }

    @Test("strip removes the header and leaves every other message alone")
    func stripIsIdentityOnOrdinaryText() {
        #expect(PullRequestHandoff.strip(Self.handoff().prefixed("Body.")) == "Body.")
        let plain = "Review #7, please.\n\nIt's on feature/router."
        #expect(PullRequestHandoff.strip(plain) == plain)
    }
}
