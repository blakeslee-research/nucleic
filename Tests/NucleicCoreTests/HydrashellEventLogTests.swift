import Foundation
import Observation
import Testing

@testable import NucleicCore
import NucleicLiveViews

/// `HydrashellEventLog` is the Hydrashell Viewer's source: it projects every hydrashell emission kind onto one flat
/// row shape and keeps a per-session ring, so a chatty session can't evict another's history.
@Suite struct HydrashellEventLogTests {
    private let session = SessionID(rawValue: "s1")
    private let at = Date(timeIntervalSince1970: 1_700_000_000)

    private func project(
        _ kind: MCPApprovalServer.ShellReportCall.Kind, shellID: String = "sh-1"
    ) -> HydrashellEvent {
        HydrashellEventLog.project(seq: 1, at: at, sessionID: session, shellID: shellID, kind: kind)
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

    @MainActor
    @Test func ringIsPerSessionAndTotalsSurviveTrim() {
        let log = HydrashellEventLog(capacity: 2)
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

    /// The lifecycle the panel is built on: an announced command shows as one row that *becomes*
    /// the finished row — same id, same place, same clock — rather than appearing twice.
    @MainActor
    @Test func completionRewritesTheRunningRowInPlace() throws {
        let log = HydrashellEventLog()
        func report(
            _ kind: MCPApprovalServer.ShellReportCall.Kind, token: Int?, shell: String = "sh-1",
            at: Date = self.at
        ) {
            log.record(
                sessionID: session,
                call: .init(
                    kind: kind, sessionID: session.rawValue, shellID: shell, execToken: token),
                at: at)
        }
        report(.execStart(argv: ["make"], cwd: "/w", elapsedMs: 450, pipeline: nil), token: 7)
        let started = try #require(log.events(for: session).last)
        #expect(started.isRunning)
        // The row counts elapsed time from its own clock, so that clock is the moment the command
        // started — not the moment we heard about it, 450ms of announce delay and batching later.
        #expect(started.at == at - 0.45)
        // While it runs it is a promise of a row, not an emission: the count is the completion's.
        #expect(log.total(for: session, kind: .exec) == 0)

        report(
            .exec(argv: ["make"], cwd: "/w", exitCode: 2, durationMs: 9000, pipeline: nil),
            token: 7, at: at + 9)
        let rows = log.events(for: session)
        #expect(rows.count == 1)
        #expect(rows[0].id == started.id)  // the row the panel is already showing, updated in place
        #expect(rows[0].at == started.at)  // stamped when it started, which is where it sits
        #expect(!rows[0].isRunning)
        #expect(rows[0].detail == "in /w · exit 2 · 9.0s")
        #expect(log.total(for: session, kind: .exec) == 1)
    }

    // MARK: Kernel gate events (G3)

    private func gate(
        _ kind: HydrangeaGateEvent.Kind = .write, target: String = "/w/a.txt",
        verdict: HydrangeaGateEvent.Verdict = .observed, session: SessionID? = nil,
        container: String = "nucleic-s1", seq: UInt64 = 1,
        operation: HydrangeaGateEvent.WriteOperation? = nil, port: UInt32? = nil
    ) -> HydrangeaGateEvent {
        HydrangeaGateEvent(
            containerID: container, sessionID: session ?? self.session, kind: kind, target: target,
            verdict: verdict, timestamp: at, seq: seq, pid: 42, command: "touch",
            writeOperation: operation, port: port)
    }

}

/// The durable half of the feed (docs/HYDRASHELL.md §9.4): rows written through `HydrashellEventPersisting`
/// and restored into a later launch's ring, so a chat opened after a relaunch shows the shell
/// history it recorded before it.
@MainActor
@Suite struct HydrashellEventPersistenceTests {
    private let session = SessionID(rawValue: "s1")

    private func store() throws -> GRDBMetadataStore { try GRDBMetadataStore(path: nil) }

    /// One launch's log, wired to `store`. Distinct `launchID`s are what make a second log stand
    /// in for the next run of the app.
    private func log(
        _ store: GRDBMetadataStore, launch: String, capacity: Int = 1000,
        retention: HydrashellRetention = HydrashellRetention()
    ) -> HydrashellEventLog {
        HydrashellEventLog(capacity: capacity, store: store, retention: retention, launchID: launch)
    }

    private func cd(_ log: HydrashellEventLog, _ to: String, session: SessionID? = nil) {
        let id = session ?? self.session
        log.record(
            sessionID: id, call: .init(kind: .cd(from: "/", to: to), sessionID: id.rawValue))
    }

    @Test func restoresPreviousLaunchesIntoTheRing() async throws {
        let db = try store()
        let first = log(db, launch: "run-1")
        cd(first, "/a")
        cd(first, "/b")
        await first.flush()

        let second = log(db, launch: "run-2")
        cd(second, "/c")  // this run's own event, recorded before the chat was opened
        await second.hydrate(sessionID: session)

        // History first, live after — the panel reads the ring chronologically.
        #expect(second.events(for: session).map(\.summary) == ["cd /a", "cd /b", "cd /c"])
        // And the ids stay unique and ascending, which is what the list and its expansion set need.
        let ids = second.events(for: session).map(\.id)
        #expect(ids == ids.sorted() && Set(ids).count == ids.count)
        // The header counts restored emissions alongside this run's.
        #expect(second.total(for: session) == 3)
        #expect(second.total(for: session, kind: .cd) == 3)
    }

    /// A command in flight is a fact about *this* run. It is written only once it returns, so a
    /// relaunch can never restore a row that claims to be running a process that died with the
    /// last launch — and the row that is finally stored is the whole command, from its start time.
    @Test func doesNotStoreCommandsThatHaveNotReturned() async throws {
        let db = try store()
        let first = log(db, launch: "run-1")
        first.record(
            sessionID: session,
            call: .init(
                kind: .execStart(argv: ["make"], cwd: "/w", elapsedMs: 450, pipeline: nil),
                sessionID: session.rawValue, shellID: "sh-1", execToken: 4))
        await first.flush()
        #expect(try await db.loadHydrashellEvents(
            sessionID: session, excludingLaunch: "run-2", limit: 10).isEmpty)

        first.record(
            sessionID: session,
            call: .init(
                kind: .exec(argv: ["make"], cwd: "/w", exitCode: 0, durationMs: 61_000, pipeline: nil),
                sessionID: session.rawValue, shellID: "sh-1", execToken: 4))
        await first.flush()

        let second = log(db, launch: "run-2")
        await second.hydrate(sessionID: session)
        let restored = try #require(second.events(for: session).last)
        #expect(restored.summary == "make")
        #expect(!restored.isRunning)
        #expect(restored.detail == "in /w · 61.0s")
        #expect(second.total(for: session, kind: .exec) == 1)  // counted once, not twice
    }

    /// Disk retention, both bounds: the per-session row cap and the global payload budget, each
    /// evicting oldest-first.
    @Test func retentionBoundsRowsAndPayloadBytes() async throws {
        let db = try store()
        let rows = (0..<5).map {
            HydrashellEventRecord(
                event: HydrashellEventLog.project(
                    seq: UInt64($0), at: Date(timeIntervalSince1970: 1_700_000_000),
                    sessionID: session, kind: .cd(from: "/", to: "/\($0)")),
                launchID: "run-1")
        }
        try await db.saveHydrashellEvents(
            rows, retention: HydrashellRetention(rowsPerSession: 3, previewByteBudget: nil))
        #expect(
            try await db.loadHydrashellEvents(sessionID: session, excludingLaunch: "x", limit: 10)
                .map(\.summary) == ["cd /2", "cd /3", "cd /4"])

        // Three 10-byte payloads against a 25-byte budget keeps the newest two.
        let payloads = (0..<3).map { i in
            HydrashellEventRecord(
                event: HydrashellEventLog.project(
                    seq: UInt64(100 + i), at: Date(timeIntervalSince1970: 1_700_000_000),
                    sessionID: session,
                    kind: .cmdsub(
                        bytes: 10, truncated: false, hash: "h",
                        previewB64: Data(String(repeating: "\(i)", count: 10).utf8)
                            .base64EncodedString())),
                launchID: "run-1")
        }
        try await db.saveHydrashellEvents(
            payloads, retention: HydrashellRetention(rowsPerSession: 100, previewByteBudget: 25))
        let kept = try await db.loadHydrashellEvents(sessionID: session, excludingLaunch: "x", limit: 10)
        #expect(kept.compactMap(\.preview) == ["1111111111", "2222222222"])
        // The payload sweep is a global budget, so it also took the payload-free rows below them.
        #expect(kept.count == 2)
    }

}
