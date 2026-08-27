import Foundation
import Testing
@testable import NucleicApp

@Suite("Session problem reports")
struct SessionReportTests {
    private let client = SessionReportClient.ClientInfo(
        platform: "macos",
        osVersion: "27.0.0",
        channel: "beta",
        appVersion: "0.2.0",
        build: "1042",
        arch: "arm64")

    @Test func requestContainsOnlyTheExplicitReportPayload() throws {
        let request = try SessionReportClient.request(
            transcript: "# Nucleic session export\n\nhello",
            explanation: "  It stopped unexpectedly.  ",
            client: client,
            endpoint: URL(string: "https://example.test/v1/session-report")!)

        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = try #require(request.httpBody)
        let submission = try JSONDecoder().decode(SessionReportClient.Submission.self, from: body)
        #expect(submission.schemaVersion == 1)
        #expect(submission.explanation == "It stopped unexpectedly.")
        #expect(submission.client == client)

        let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(object["installId"] == nil)
        #expect(object["deviceId"] == nil)
        #expect(object["project"] == nil)
    }

    @Test func blankExplanationIsOmitted() throws {
        let request = try SessionReportClient.request(
            transcript: "transcript", explanation: " \n ", client: client)
        let body = try #require(request.httpBody)
        let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(object["explanation"] == nil)
    }

    @Test func requestRejectsOversizedContentWithoutTruncatingIt() throws {
        let transcript = String(repeating: "x", count: SessionReportClient.maxTranscriptBytes + 1)
        #expect(throws: SessionReportClient.Error.transcriptTooLarge) {
            try SessionReportClient.request(
                transcript: transcript, explanation: "", client: client)
        }
        let explanation = String(repeating: "x", count: SessionReportClient.maxExplanationBytes + 1)
        #expect(throws: SessionReportClient.Error.explanationTooLarge) {
            try SessionReportClient.request(
                transcript: "transcript", explanation: explanation, client: client)
        }
    }

    @Test func explanationLimitKeepsWholeCharacters() {
        let value = String(repeating: "🧪", count: 3_000)
        let limited = SessionReportClient.limitedExplanation(value)
        #expect(limited.utf8.count <= SessionReportClient.maxExplanationBytes)
        #expect(value.hasPrefix(limited))
        #expect(!limited.isEmpty)
    }
}
