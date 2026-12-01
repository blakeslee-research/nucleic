import Foundation
import Testing

@testable import NucleicCore

/// The shell feed's rows and stored details are built from the argv and previews hydrashell
/// reports, and an agent can put the model proxy's lease key there (`echo "$ANTHROPIC_CUSTOM_HEADERS"`,
/// a `curl -H` with the header, a command that prints its environment). Projection redacts them, so
/// neither a row nor the detail stored with it carries the key.
@Suite struct HydrashellEventLogRedactionTests {
    private let session = SessionID(rawValue: "s-redaction")
    private let at = Date(timeIntervalSince1970: 1_700_000_000)
    /// Shaped like an issued key: `hpl1_` and 43 base64url characters.
    private let key = "hpl1_" + String(repeating: "Ab3-_", count: 8) + "xyz"

    private func project(_ kind: MCPApprovalServer.ShellReportCall.Kind) -> HydrashellEvent {
        HydrashellEventLog.project(seq: 1, at: at, sessionID: session, shellID: "sh-1", kind: kind)
    }

    /// Every string the event carries: the row, its detail, its stored details and its preview.
    private func everything(_ event: HydrashellEvent) -> String {
        [
            event.summary, event.detail ?? "", event.preview ?? "",
            String(describing: event.details), String(reflecting: event),
        ].joined(separator: "\n")
    }

    private func expectNoKey(_ event: HydrashellEvent, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(!everything(event).contains("hpl1_"), sourceLocation: sourceLocation)
        #expect(!everything(event).contains(key), sourceLocation: sourceLocation)
    }

    @Test func aFinishedCommandCarryingTheKeyIsRedactedInRowAndDetails() {
        let header = "X-Hydrangea-Proxy-Lease: \(key)"
        let cases: [[String]] = [
            ["curl", "-H", header, "https://example.test"],
            ["echo", header],
            ["echo", key],
            ["env", "ANTHROPIC_CUSTOM_HEADERS=X-Trace: one\n\(header)"],
            ["printf", "%s\\n", "Authorization: Bearer \(key)"],
        ]
        for argv in cases {
            let event = project(
                .exec(argv: argv, cwd: "/w", exitCode: 0, durationMs: 3, pipeline: nil))
            expectNoKey(event)
            #expect(event.summary.contains(CommandLabelRedaction.placeholder))
            guard case .command(let stored, _, _, _, _) = event.details else {
                Issue.record("an exec row carries .command details")
                continue
            }
            #expect(stored.count == argv.count)
            #expect(!stored.joined(separator: " ").contains("hpl1_"))
        }
    }

    @Test func aRunningCommandCarryingTheKeyIsRedacted() {
        let event = project(
            .execStart(
                argv: ["curl", "-H", "x-hydrangea-proxy-lease: \(key)", "https://example.test"],
                cwd: "/w", elapsedMs: 4_000, pipeline: nil))
        #expect(event.isRunning)
        expectNoKey(event)
        guard case .command(let stored, _, _, _, _) = event.details else {
            Issue.record("an execStart row carries .command details")
            return
        }
        #expect(stored.first == "curl")
        #expect(stored.last == "https://example.test")
        #expect(!stored.joined(separator: " ").contains("hpl1_"))
    }

    @Test func aPreviewCarryingTheKeyIsRedacted() {
        func b64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }
        let environment = "PATH=/usr/bin\nANTHROPIC_CUSTOM_HEADERS=X-Hydrangea-Proxy-Lease: \(key)\n"
        let events = [
            project(
                .redirect(
                    op: ">", fd: 1, target: "out.txt", bytes: 80, truncated: false, hash: "",
                    previewB64: b64(environment))),
            project(
                .cmdsub(bytes: 80, truncated: false, hash: "", previewB64: b64("key is \(key)"))),
            project(
                .pipe(
                    pipelineID: 1, fromIndex: 0, toIndex: 1, fromText: "env", toText: "cat",
                    bytes: 80, truncated: false, hash: "",
                    previewB64: b64("x-hydrangea-proxy-lease: \(key)"))),
        ]
        for event in events {
            #expect(event.preview != nil)
            expectNoKey(event)
        }
        // What is not secret survives: the preview is still the preview.
        #expect(events[0].preview?.contains("PATH=/usr/bin") == true)
    }

    @Test func anOrdinaryCommandIsUnchanged() {
        let event = project(
            .exec(argv: ["npm", "test", "--", "--watch=false"], cwd: "/w", exitCode: 0, durationMs: 1_500, pipeline: nil))
        #expect(event.summary == "npm test -- --watch=false")
        #expect(
            event.details
                == .command(
                    argv: ["npm", "test", "--", "--watch=false"], cwd: "/w", exitCode: 0,
                    durationMs: 1_500, pipeline: nil))
    }
}
