import Foundation
import Testing

@testable import NucleicCore

/// `NashEventLog` is the Nash Viewer's source: it projects every nash emission kind onto one flat
/// row shape and keeps a per-session ring, so a chatty session can't evict another's history.
@Suite struct NashEventLogTests {
    private let session = SessionID(rawValue: "s1")
    private let at = Date(timeIntervalSince1970: 1_700_000_000)

    private func project(_ kind: MCPApprovalServer.ShellReportCall.Kind) -> NashEvent {
        NashEventLog.project(seq: 1, at: at, sessionID: session, kind: kind)
    }

    @Test func projectsExecWithCwdExitAndDuration() {
        let ok = project(.exec(argv: ["npm", "test"], cwd: "/w", exitCode: 0, durationMs: 1500))
        #expect(ok.kind == .exec)
        #expect(ok.summary == "npm test")
        #expect(ok.detail == "in /w · 1.5s")  // exit omitted when it succeeded
        #expect(ok.preview == nil)

        let failed = project(.exec(argv: ["ls", "nope"], cwd: "/w", exitCode: 2, durationMs: 12))
        #expect(failed.detail == "in /w · exit 2 · 12ms")
    }

    @Test func projectsDataFlowKindsWithDecodedPreview() {
        let payload = Data("hello world".utf8).base64EncodedString()
        let redirect = project(
            .redirect(
                op: ">", fd: 1, target: "out.txt", bytes: 2048, truncated: true,
                hash: "abcdef0123456789", previewB64: payload))
        #expect(redirect.summary == "1> out.txt")
        #expect(redirect.detail == "2.0 KB · abcdef012345")
        #expect(redirect.preview == "hello world")
        #expect(redirect.bytes == 2048)
        #expect(redirect.truncated)

        let pipe = project(
            .pipe(
                pipelineID: 7, fromIndex: 0, toIndex: 1, bytes: 12, truncated: false,
                hash: "", previewB64: payload))
        #expect(pipe.summary == "stage 0 | stage 1 → 12 B")
        #expect(pipe.detail == "pipeline 7 · no hash")
    }

    /// A binary payload (or `/dev/null`'s empty preview) must not become mojibake — the row falls
    /// back to metadata only, and the viewer simply shows no disclosure.
    @Test func dropsUndecodablePreviews() {
        let binary = Data([0xff, 0xfe, 0xfd]).base64EncodedString()
        #expect(project(.cmdsub(bytes: 3, truncated: false, hash: "h", previewB64: binary)).preview == nil)
        #expect(project(.cmdsub(bytes: 0, truncated: false, hash: "h", previewB64: "")).preview == nil)
    }

    @Test func projectsMetadataKinds() {
        #expect(project(.cd(from: "/a", to: "/b")).summary == "cd /b")
        #expect(project(.export(op: "export", names: ["PATH", "HOME"])).summary == "export PATH HOME")
        #expect(project(.fallback(reason: "parse", input: "for x in")).kind == .fallback)
        #expect(project(.dropped(count: 1)).summary == "dropped 1 event under back-pressure")
        #expect(project(.dropped(count: 4)).summary == "dropped 4 events under back-pressure")
    }

    @MainActor
    @Test func ringIsPerSessionAndTotalsSurviveTrim() {
        let log = NashEventLog(capacity: 2)
        let other = SessionID(rawValue: "s2")
        for i in 0..<5 {
            log.record(
                sessionID: session,
                call: .init(kind: .cd(from: "/", to: "/\(i)"), sessionID: session.rawValue))
        }
        log.record(sessionID: other, call: .init(kind: .dropped(count: 3), sessionID: other.rawValue))

        // s1 trimmed to the newest 2; s2 untouched by s1's churn.
        #expect(log.events(for: session).map(\.summary) == ["cd /3", "cd /4"])
        #expect(log.events(for: other).count == 1)
        // Lifetime totals keep counting past the trim.
        #expect(log.total(for: session) == 5)
        #expect(log.total(for: session, kind: .cd) == 5)
        #expect(log.total(for: other, kind: .dropped) == 1)

        log.clear(sessionID: session)
        #expect(log.events(for: session).isEmpty)
        #expect(log.total(for: session) == 5)  // clear drops rows, not history

        log.forget(sessionID: session)
        #expect(log.total(for: session) == 0)
    }

    @MainActor
    @Test func retainsAndIndexesEmitterEnvironment() {
        let log = NashEventLog()
        let vm = NashEnvironment.linuxVM(name: "nucleic-lin-s1")
        let container = NashEnvironment.container(name: "scratch-build")
        log.record(
            sessionID: session,
            call: .init(
                kind: .exec(argv: ["swift", "test"], cwd: "/w", exitCode: 0, durationMs: 1),
                sessionID: session.rawValue, environment: vm))
        log.record(
            sessionID: session,
            call: .init(
                kind: .cd(from: "/w", to: "/tmp"), sessionID: session.rawValue),
            environment: container)

        #expect(log.events(for: session).map(\.environment) == [vm, container])
        #expect(log.environments(for: session) == [vm, container])
        log.clear(sessionID: session)
        #expect(log.environments(for: session) == [vm, container])
        log.forget(sessionID: session)
        #expect(log.environments(for: session).isEmpty)
    }
}
