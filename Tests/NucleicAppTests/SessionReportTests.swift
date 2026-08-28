import Foundation
import NucleicCore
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

    private func diagnostic() -> SessionDiagnosticReport {
        let capturedAt = Date(timeIntervalSince1970: 1_787_836_200)
        let sessionID = SessionID(rawValue: "session-1")
        let projectID = ProjectID(rawValue: "project-1")
        let session = Session(
            id: sessionID,
            projectID: projectID,
            backend: .claudeCode,
            backendSessionID: "native-session-1",
            title: "Investigate failure",
            status: .error,
            worktreePath: "/work/project/.nucleic/worktrees/session-1",
            branch: "nucleic/session-1",
            baseSHA: "abc123",
            lastSeq: 1,
            transcriptPath: "/data/session-1.jsonl",
            nativeTranscriptPath: "/native/session-1.jsonl",
            createdAt: capturedAt,
            updatedAt: capturedAt)
        let project = Project(
            id: projectID,
            name: "Nucleic",
            rootPath: "/work/project",
            defaultBranch: GitRef("main"),
            setupScript: "make bootstrap",
            createdAt: capturedAt)
        let event = AgentEvent(
            sessionID: sessionID,
            seq: 1,
            at: capturedAt,
            backend: .claudeCode,
            nativeType: "result",
            kind: .error(AgentError(recoverable: false, message: "backend exited")))
        return SessionDiagnosticReport(
            capturedAt: capturedAt,
            session: session,
            project: project,
            application: .init(
                lastError: "backend exited",
                lastErrorBelongsToSession: true,
                lastErrorIsBenign: false,
                sessionOwnedLocally: true),
            controller: .init(
                pendingApprovals: [],
                activeProcessStalls: [],
                isBetweenTurns: true,
                userTurnCount: 1),
            transcript: .init(
                header: nil,
                normalizedEvents: [event],
                canonicalJSONL: .init(
                    path: session.transcriptPath,
                    byteCount: 14,
                    modifiedAt: capturedAt,
                    contents: "{\"version\":1}\n"),
                providerNativeJSONL: .init(
                    path: "/native/session-1.jsonl",
                    byteCount: 18,
                    modifiedAt: capturedAt,
                    contents: "{\"type\":\"result\"}\n")),
            workingTree: .init(
                status: .captured,
                stat: DiffStat(filesChanged: 1, added: 1, removed: 1),
                files: [FileDiff(
                    path: "Sources/App.swift",
                    oldPath: nil,
                    status: .modified,
                    added: 1,
                    removed: 1)],
                patch: "diff --git a/Sources/App.swift b/Sources/App.swift"),
            captureIssues: [])
    }

    @Test func requestContainsTheCompleteStructuredDiagnosticAndNoUsageIdentity() throws {
        let diagnostic = diagnostic()
        let request = try SessionReportClient.request(
            diagnostics: diagnostic,
            explanation: "  It stopped unexpectedly.  ",
            client: client,
            endpoint: URL(string: "https://example.test/v1/session-report")!)

        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = try #require(request.httpBody)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let submission = try decoder.decode(SessionReportClient.Submission.self, from: body)
        #expect(submission.schemaVersion == 2)
        #expect(submission.kind == "nucleic.session-problem-report")
        #expect(submission.explanation == "It stopped unexpectedly.")
        #expect(submission.client == client)
        #expect(submission.diagnostics == diagnostic)

        let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(object["installId"] == nil)
        #expect(object["deviceId"] == nil)
        #expect(object["account"] == nil)
        #expect(object["transcript"] == nil)
        let diagnostics = try #require(object["diagnostics"] as? [String: Any])
        #expect(diagnostics["session"] != nil)
        #expect(diagnostics["project"] != nil)
        #expect(diagnostics["workingTree"] != nil)
    }

    @Test func blankExplanationIsOmitted() throws {
        let request = try SessionReportClient.request(
            diagnostics: diagnostic(), explanation: " \n ", client: client)
        let body = try #require(request.httpBody)
        let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(object["explanation"] == nil)
    }

    @Test func requestRejectsOversizedEnvelopeWithoutTruncatingComponents() throws {
        #expect(throws: SessionReportClient.Error.reportTooLarge) {
            try SessionReportClient.request(
                diagnostics: diagnostic(),
                explanation: "",
                client: client,
                maximumBytes: 64)
        }
        let explanation = String(repeating: "x", count: SessionReportClient.maxExplanationBytes + 1)
        #expect(throws: SessionReportClient.Error.explanationTooLarge) {
            try SessionReportClient.request(
                diagnostics: diagnostic(), explanation: explanation, client: client)
        }
    }

    @Test func explanationLimitKeepsWholeCharacters() {
        let value = String(repeating: "🧪", count: 3_000)
        let limited = SessionReportClient.limitedExplanation(value)
        #expect(limited.utf8.count <= SessionReportClient.maxExplanationBytes)
        #expect(value.hasPrefix(limited))
        #expect(!limited.isEmpty)
    }

    @Test func resolveDeepLinkStagesAndAutomaticallySendsTheReportWithDiagnosticRouting() async throws {
        let reportID = "report-123"
        let reportURL = URL(string:
            "https://api.nucleic.blakeslee.xyz/v1/session-report/\(reportID)"
            + "?expires=1800000000&token=\(String(repeating: "a", count: 64))")!
        var components = URLComponents()
        components.scheme = "nucleic"
        components.host = "resolve-report"
        components.queryItems = [
            URLQueryItem(name: "id", value: reportID),
            URLQueryItem(name: "report", value: reportURL.absoluteString),
        ]
        let deepLink = try #require(components.url)
        let data = try JSONSerialization.data(withJSONObject: [
            "id": reportID,
            "kind": "nucleic.session-problem-report",
            "diagnostics": ["schemaVersion": 1],
        ])

        let seed = try await SessionReportDeepLink.prepare(deepLink) { request in
            #expect(request.url == reportURL)
            #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
            let response = try #require(HTTPURLResponse(
                url: reportURL, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "application/json; charset=utf-8",
                    "Content-Length": String(data.count),
                ]))
            return (data, response)
        }

        #expect(seed.prompt == SessionReportDeepLink.basePrompt)
        #expect(seed.sendImmediately)
        #expect(seed.purposeOverride == .debugging)
        #expect(seed.intelligenceLevelOverride == .deep)
        #expect(seed.attachments.count == 1)
        #expect(seed.attachments[0].filename == "nucleic-session-report-report-123.json")
        #expect(seed.attachments[0].data == data)
    }

    @Test func resolveDeepLinkRejectsAnArbitraryAttachmentHost() throws {
        var components = URLComponents()
        components.scheme = "nucleic"
        components.host = "resolve-report"
        components.queryItems = [
            URLQueryItem(name: "id", value: "report-123"),
            URLQueryItem(
                name: "report",
                value: "https://example.com/report-123?expires=1800000000&token=fake"),
        ]
        let deepLink = try #require(components.url)
        #expect(throws: SessionReportDeepLink.LinkError.untrustedReportURL) {
            try SessionReportDeepLink.target(from: deepLink)
        }
    }
}
