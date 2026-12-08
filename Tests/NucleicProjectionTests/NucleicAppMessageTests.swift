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

}
