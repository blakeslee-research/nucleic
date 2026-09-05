import Foundation
import NucleicProjection
import NucleicProtocol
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
