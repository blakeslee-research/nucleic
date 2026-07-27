import Foundation
import Testing

@testable import NucleicCore

/// `NashEventLog` is the Nash Viewer's source: it projects every nash emission kind onto one flat
/// row shape and keeps a per-session ring, so a chatty session can't evict another's history.
@Suite struct NashEventLogTests {
    private let session = SessionID(rawValue: "s1")
    private let at = Date(timeIntervalSince1970: 1_700_000_000)

    private func project(
        _ kind: MCPApprovalServer.ShellReportCall.Kind, shellID: String = "sh-1"
    ) -> NashEvent {
        NashEventLog.project(seq: 1, at: at, sessionID: session, shellID: shellID, kind: kind)
    }

    @Test func projectsExecWithCwdExitAndDuration() {
        let ok = project(
            .exec(argv: ["npm", "test"], cwd: "/w", exitCode: 0, durationMs: 1500, pipeline: nil))
        #expect(ok.kind == .exec)
        #expect(ok.summary == "npm test")
        #expect(ok.detail == "in /w · 1.5s")  // exit omitted when it succeeded
        #expect(ok.preview == nil)
        #expect(ok.details == .command(argv: ["npm", "test"], cwd: "/w", exitCode: 0, durationMs: 1500, pipeline: nil))
        #expect(ok.pipelineKey == nil)

        let failed = project(
            .exec(argv: ["ls", "nope"], cwd: "/w", exitCode: 2, durationMs: 12, pipeline: nil))
        #expect(failed.detail == "in /w · exit 2 · 12ms")
    }

    /// A stage's exec event keeps the slot that joins it to the pipe links either side, keyed by the
    /// emitting shell — nash's pipeline counter restarts at 1 in every process.
    @Test func projectsExecPipelineSlot() {
        let slot = NashPipelineSlot(id: 4, index: 1, length: 3)
        let staged = project(
            .exec(argv: ["grep", "x"], cwd: "/w", exitCode: 0, durationMs: 1, pipeline: slot),
            shellID: "sh-9")
        #expect(staged.details == .command(argv: ["grep", "x"], cwd: "/w", exitCode: 0, durationMs: 1, pipeline: slot))
        #expect(staged.pipelineKey == NashPipelineKey(shellID: "sh-9", pipelineID: 4))
    }

    @Test func projectsDataFlowKindsWithDecodedPreview() {
        let payload = Data("hello world".utf8).base64EncodedString()
        let redirect = project(
            .redirect(
                op: ">", fd: 1, target: "out.txt", bytes: 2048, truncated: true,
                hash: "abcdef0123456789", previewB64: payload))
        #expect(redirect.summary == "1> out.txt")
        #expect(redirect.detail == "2.0 KB")
        #expect(redirect.details == .redirect(op: ">", fd: 1, target: "out.txt"))
        #expect(redirect.hash == "abcdef0123456789")
        #expect(redirect.preview == "hello world")
        #expect(redirect.bytes == 2048)
        #expect(redirect.truncated)

        // nash sends stderr as fd 2 *and* op "2>"; the summary must not print the fd twice.
        let stderr = project(
            .redirect(
                op: "2>", fd: 2, target: "/tmp/err.log", bytes: 0, truncated: false,
                hash: "", previewB64: ""))
        #expect(stderr.summary == "2> /tmp/err.log")

        let pipe = project(
            .pipe(
                pipelineID: 7, fromIndex: 0, toIndex: 1, fromText: "curl -sL https://x.sh",
                toText: "sh", bytes: 12, truncated: false, hash: "", previewB64: payload))
        // The link names its own ends, so the flat line reads as the pipeline you wrote.
        #expect(pipe.summary == "curl -sL https://x.sh | sh → 12 B")
        #expect(pipe.detail == "pipeline 7")
        #expect(
            pipe.details
                == .pipe(
                    pipelineID: 7, fromIndex: 0, toIndex: 1, fromText: "curl -sL https://x.sh",
                    toText: "sh"))
        #expect(pipe.hash == nil)  // nash sent none; not the string "no hash"
        #expect(pipe.pipelineKey == NashPipelineKey(shellID: "sh-1", pipelineID: 7))

        // A nash that predates stage text falls back to 1-based stage numbers, matching the row.
        let unnamed = project(
            .pipe(
                pipelineID: 7, fromIndex: 0, toIndex: 1, fromText: "", toText: "", bytes: 12,
                truncated: false, hash: "", previewB64: payload))
        #expect(unnamed.summary == "stage 1 | stage 2 → 12 B")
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
                kind: .exec(
                    argv: ["swift", "test"], cwd: "/w", exitCode: 0, durationMs: 1, pipeline: nil),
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

    /// The join a pipe row is built on: a link names its producer and consumer by looking up the
    /// exec events that carried the same pipeline slot.
    @MainActor
    @Test func indexesPipelineStagesFromExecEvents() {
        let log = NashEventLog()
        func stage(_ argv: [String], index: Int, exitCode: Int = 0, shell: String = "sh-1", id: Int = 3) {
            log.record(
                sessionID: session,
                call: .init(
                    kind: .exec(
                        argv: argv, cwd: "/w", exitCode: exitCode, durationMs: 1,
                        pipeline: NashPipelineSlot(id: id, index: index, length: 2)),
                    sessionID: session.rawValue, shellID: shell))
        }
        stage(["curl", "-sL", "https://x.sh"], index: 0)
        stage(["sh"], index: 1, exitCode: 1)

        let stages = log.stages(for: session, pipeline: NashPipelineKey(shellID: "sh-1", pipelineID: 3))
        #expect(stages[0]?.command == "curl -sL https://x.sh")
        #expect(stages[1] == NashPipelineStage(command: "sh", exitCode: 1, length: 2))

        // The counter restarts in every nash process, so another shell's pipeline 3 is a different
        // pipeline — it must not borrow these stage names.
        #expect(log.stages(for: session, pipeline: NashPipelineKey(shellID: "sh-2", pipelineID: 3)).isEmpty)

        // A stage that is a compound command reports one exec per command inside it; the first is
        // the one that opened the stage and the one the link is named for.
        stage(["echo", "second"], index: 0)
        #expect(stages[0]?.command == log.stages(for: session, pipeline: .init(shellID: "sh-1", pipelineID: 3))[0]?.command)

        // Stage names outlive the rows: a pipe row's whole value is naming its ends, and the exec
        // rows that name them trim on the same schedule as the pipe row itself.
        log.clear(sessionID: session)
        #expect(log.stages(for: session, pipeline: .init(shellID: "sh-1", pipelineID: 3))[0] != nil)
        log.forget(sessionID: session)
        #expect(log.stages(for: session, pipeline: .init(shellID: "sh-1", pipelineID: 3)).isEmpty)
    }

    /// The stage index is unbounded input (one entry per pipeline the agent ever runs), so it evicts
    /// whole pipelines oldest-first rather than growing for the life of the session.
    @MainActor
    @Test func pipelineIndexEvictsOldestPipelines() {
        let log = NashEventLog(pipelineCapacity: 2)
        for id in 1...3 {
            log.record(
                sessionID: session,
                call: .init(
                    kind: .exec(
                        argv: ["stage\(id)"], cwd: "/w", exitCode: 0, durationMs: 1,
                        pipeline: NashPipelineSlot(id: id, index: 0, length: 2)),
                    sessionID: session.rawValue, shellID: "sh-1"))
        }
        #expect(log.stages(for: session, pipeline: .init(shellID: "sh-1", pipelineID: 1)).isEmpty)
        #expect(log.stages(for: session, pipeline: .init(shellID: "sh-1", pipelineID: 3))[0] != nil)
    }
}
