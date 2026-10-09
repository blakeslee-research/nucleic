import Foundation
import NucleicProjection
import HydrangeaProtocol
import Testing

@Suite("Nucleic app messages")
struct NucleicAppMessageTests {
    private let session = NucleicProjectionSessionKey(
        hostID: "host", sessionID: SessionID(rawValue: "session"))
    private let project = NucleicProjectionProjectKey(
        hostID: "host", projectID: ProjectID(rawValue: "project"))

    @Test("every command case round-trips through JSONValue")
    func commandRoundTrips() throws {
        let commands: [NucleicAppCommand] = [
            .acknowledgeAutoShipAlarm(session: session),
            .promoteTrunk(project: project),
            .promoteSession(session: session),
            .openPullRequest(session: session),
            .buildRun(project: project, kind: .build),
            .buildRun(project: project, kind: .run),
            .autoshipPRSuggestion(
                session: session, suggestionID: "suggestion", action: .openPullRequest),
            .autoshipPRSuggestion(session: session, suggestionID: "suggestion", action: .dismiss),
            .autoshipPRSuggestion(
                session: session, suggestionID: "suggestion", action: .doNotSuggestAgain),
            .contextSwitch(session: session, offerID: "offer", action: .accept),
            .contextSwitch(session: session, offerID: "offer", action: .dismiss),
            .contextSwitch(session: session, offerID: "offer", action: .doNotSuggestAgain),
            .projectMisroute(
                session: session, alertID: "alert", action: .restartInSuggestedProject),
            .projectMisroute(session: session, alertID: "alert", action: .dismiss),
            .projectMisroute(
                session: session, alertID: "alert", action: .doNotSuggestAgain),
            .note(session: session, text: "hello", icon: "spark"),
            .note(session: session, text: "plain", icon: nil),
            .export(session: session),
            .diagnosticReport(session: session),
        ]

        for (index, command) in commands.enumerated() {
            let request = NucleicAppRequest(requestID: "request-\(index)", command: command)
            let decoded = try NucleicAppRequest(jsonValue: request.jsonValue())
            #expect(decoded == request)
            #expect(command.destination.hostID == "host")
        }
    }

    @Test("card parameters round-trip, and an older viewer's payload reads them as absent")
    func cardParameterRoundTrips() throws {
        let pullRequest = NucleicPullRequestDraft(
            title: "Ship it", body: "Body", base: "dev", draft: true)
        let commands: [NucleicAppCommand] = [
            .openPullRequest(session: session, pullRequest: pullRequest),
            .autoshipPRSuggestion(
                session: session, suggestionID: "suggestion", action: .openPullRequest,
                pullRequest: pullRequest),
            .contextSwitch(
                session: session, offerID: "offer", action: .accept, pendingDraft: "draft"),
            .contextSwitch(
                session: session, offerID: "offer", action: .useDigest, pendingDraft: "draft"),
            .contextSwitch(session: session, offerID: "offer", action: .cancel),
            .projectMisroute(
                session: session, alertID: "alert", action: .restartInSuggestedProject,
                carryChanges: false),
        ]
        for (index, command) in commands.enumerated() {
            let request = NucleicAppRequest(requestID: "request-\(index)", command: command)
            #expect(try NucleicAppRequest(jsonValue: request.jsonValue()) == request)
        }

        // The v1 shape, as a viewer that predates the parameters sends it.
        let legacy = try NucleicAppRequest(
            requestID: "legacy",
            command: .projectMisroute(
                session: session, alertID: "alert", action: .restartInSuggestedProject))
            .jsonValue()
        let decoded = try NucleicAppRequest(jsonValue: legacy)
        guard case .projectMisroute(_, _, _, let carry) = decoded.command else {
            Issue.record("expected projectMisroute, got \(decoded.command)")
            return
        }
        #expect(carry == nil)
    }

    @Test("a PR draft's blank fields mean the owner's default")
    func pullRequestDraftNormalization() {
        let blank = NucleicPullRequestDraft(title: "  ", body: "\n", base: " ", draft: false)
        #expect(blank.titleOrNil == nil)
        #expect(blank.bodyOrNil == nil)
        #expect(blank.baseOrNil == nil)

        let filled = NucleicPullRequestDraft(
            title: " Ship it ", body: "Line\n", base: " dev ", draft: true)
        #expect(filled.titleOrNil == "Ship it")
        // The body is the user's Markdown: kept verbatim once it has any content.
        #expect(filled.bodyOrNil == "Line\n")
        #expect(filled.baseOrNil == "dev")
        #expect(NucleicPullRequestDraft(title: "t", body: "", base: nil, draft: false).baseOrNil == nil)
    }

    @Test("the opened-PR reply carries its URL and number")
    func pullRequestOpenedMessage() throws {
        let url = try #require(URL(string: "https://github.com/o/r/pull/42"))
        let message = NucleicPullRequestOpened.message(for: url)
        #expect(NucleicPullRequestOpened.url(from: message) == url)
        #expect(NucleicPullRequestOpened.number(from: url) == 42)

        #expect(NucleicPullRequestOpened.url(from: nil) == nil)
        #expect(NucleicPullRequestOpened.url(from: "Handover started.") == nil)
        #expect(NucleicPullRequestOpened.url(from: "Opened not-a-url") == nil)
        let bare = try #require(URL(string: "https://example.com/o/r/merge_requests/7"))
        #expect(NucleicPullRequestOpened.number(from: bare) == nil)
    }

    @Test("command JSON uses stable adjacent tags")
    func deterministicCommandJSON() throws {
        let request = NucleicAppRequest(
            requestID: "request",
            command: .note(session: session, text: "hello", icon: "spark"))
        #expect(try request.jsonValue().canonicalString() == #"{"command":{"payload":{"icon":"spark","session":{"hostID":"host","sessionID":"session"},"text":"hello"},"type":"note"},"requestID":"request","version":1}"#)
    }

    @Test("every event case round-trips through JSONValue")
    func eventRoundTrips() throws {
        let artifact = NucleicAppArtifact(
            artifactID: "opaque-token",
            name: "diagnostics.zip",
            kind: "diagnostic-report",
            byteCount: 42,
            expiresAt: Date(timeIntervalSinceReferenceDate: 1234))
        let events: [NucleicAppEvent] = [
            NucleicAppEvent(requestID: "request-1", event: .accepted),
            NucleicAppEvent(
                requestID: "request-2",
                event: .completed(message: "ready", artifact: artifact)),
            NucleicAppEvent(
                requestID: "request-3",
                event: .completed(message: nil, artifact: nil)),
            NucleicAppEvent(requestID: "request-4", event: .failed(message: "denied")),
            NucleicAppEvent(event: .projectionInvalidated),
            NucleicAppEvent(event: .materializationProgress(
                projectID: ProjectID(rawValue: "project"), fraction: 0.42)),
        ]

        for event in events {
            #expect(try NucleicAppEvent(jsonValue: event.jsonValue()) == event)
        }
    }

    @Test("event JSON is deterministic and omits absent correlation")
    func deterministicEventJSON() throws {
        let accepted = NucleicAppEvent(requestID: "request", event: .accepted)
        #expect(try accepted.jsonValue().canonicalString()
            == #"{"event":{"payload":{},"type":"accepted"},"requestID":"request","version":1}"#)

        let invalidated = NucleicAppEvent(event: .projectionInvalidated)
        #expect(try invalidated.jsonValue().canonicalString()
            == #"{"event":{"payload":{},"type":"projectionInvalidated"},"version":1}"#)

        let progress = NucleicAppEvent(event: .materializationProgress(
            projectID: ProjectID(rawValue: "project"), fraction: 0.5))
        #expect(try progress.jsonValue().canonicalString()
            == #"{"event":{"payload":{"fraction":0.5,"projectID":"project"},"type":"materializationProgress"},"version":1}"#)
    }

    @Test("an unknown event tag is rejected so an older viewer drops it")
    func unknownEventTag() {
        let body: JSONValue = [
            "version": 1,
            "event": ["type": "futureEvent", "payload": [:]],
        ]
        #expect(throws: (any Error).self) {
            try NucleicAppEvent(jsonValue: body)
        }
    }

    @Test("unknown adjacent tags are rejected at the product boundary")
    func unknownTag() {
        let body: JSONValue = [
            "version": 1,
            "requestID": "request",
            "command": ["type": "futureCommand", "payload": [:]],
        ]
        #expect(throws: (any Error).self) {
            try NucleicAppRequest(jsonValue: body)
        }
    }

    @Test("destination exposes the addressed key without nullable ownership")
    func destinations() {
        #expect(NucleicCommandDestination.host(hostID: "h").hostID == "h")
        #expect(NucleicCommandDestination.project(project).hostID == "host")
        #expect(NucleicCommandDestination.session(session).hostID == "host")
        #expect(NucleicAppCommand.promoteTrunk(project: project).destination == .project(project))
        #expect(NucleicAppCommand.export(session: session).destination == .session(session))
    }
}
