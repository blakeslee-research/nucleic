import Foundation
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol
import Testing

@testable import NucleicCore

// MARK: - Tracker (pure)

/// The wait on an unreachable lock authority: what it reports, how often, and when the user is
/// owed a choice. All of it over an injected clock.
@Suite("Lock authority wait tracker", .hostGitTestTrust)
struct LockAuthorityWaitTrackerTests {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func tracker() -> LockAuthorityWaitTracker {
        LockAuthorityWaitTracker(authorityID: "a1b2c3d4-authority", authorityLabel: "atlas", startedAt: t0)
    }

    @Test func theFirstAttemptReportsAndAnIdenticalRetryNeverDoes() {
        var wait = tracker()
        #expect(!wait.shouldReport(at: t0))  // nothing attempted yet
        wait.recordAttempt(cause: "connection refused", authorityLabel: nil)
        #expect(wait.shouldReport(at: t0))
        wait.markReported(at: t0)
        for second in stride(from: 3, through: 120, by: 3) {
            wait.recordAttempt(cause: "connection refused", authorityLabel: nil)
            #expect(!wait.shouldReport(at: t0.addingTimeInterval(Double(second))))
        }
    }

}

// MARK: - The wait loop

/// `AppStore.proxyArbitrate` against a scripted authority: each retry pause advances a fake clock by
/// the real 3 s, so a minute-long outage runs in milliseconds and every assertion is about what the
/// loop published at that moment.
@MainActor
@Suite("Lock authority wait", .serialized, .isolatedContainerSettings, .hostGitTestTrust)
struct LockAuthorityWaitTests {
    private final class TestClock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    }

    /// The scripted authority: answers `nil` for `unreachableFor` acquires, then `finalOutcome`.
    @MainActor private final class Script {
        var unreachableFor: Int
        var finalOutcome: HydrangeaLockDecisionMsg.Outcome
        var acquires = 0
        var pauses = 0
        var cause: PeerClient.LockAuthorityConnection
        var authority: String?
        var onPause: (@MainActor (Int) -> Void)?
        init(
            unreachableFor: Int, finalOutcome: HydrangeaLockDecisionMsg.Outcome = .granted,
            authority: String
        ) {
            self.unreachableFor = unreachableFor
            self.finalOutcome = finalOutcome
            self.authority = authority
            self.cause = .notConnected(
                label: "atlas",
                dialFailure: PeerDialFailure(
                    reason: .refused, endpoint: "10.0.0.2:43763",
                    firstFailureAt: Date(timeIntervalSince1970: 1_700_000_000)))
        }
    }

    private struct Fixture {
        let store: AppStore
        let sessionID: SessionID
        let controller: SessionController
        let transcript: URL
        let clock: TestClock
        let script: Script
        let repo: GitTestRepo
        let projectUUID = UUID()
        let authority = "a1b2c3d4-authority"
    }

    private func makeFixture(unreachableFor: Int, finalOutcome: HydrangeaLockDecisionMsg.Outcome = .granted)
        async throws -> Fixture
    {
        let repo = try await GitTestRepo(controlled: true)
        let clock = TestClock()
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let store = AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { clock.now },
            backendFactory: { _ in ScriptedBackend { _, _ in } })
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        // A live chat the store knows (the loop reaps a waiter whose chat is gone), plus a
        // standalone controller with the same id to read the transcript notes back from.
        let sessionID = try await store.createSession(in: project, title: "editor", prompt: "")
        let url = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("authority-wait-transcript.jsonl"))
        let header = SessionHeader(
            sessionID: sessionID, backend: .claudeCode, worktree: "/tmp", createdAt: clock.now)
        let writer = try TranscriptWriter(url: url, header: header)
        let session = Session(
            id: sessionID, projectID: project.id, backend: .claudeCode,
            backendSessionID: "native-1", title: "editor", status: .idle,
            transcriptPath: url.path, createdAt: clock.now, updatedAt: clock.now)
        let controller = SessionController(
            session: session, backend: ScriptedBackend { _, _ in }, transcript: writer,
            conversational: true, now: { clock.now })

        let script = Script(
            unreachableFor: unreachableFor, finalOutcome: finalOutcome, authority: "a1b2c3d4-authority")
        store.lockAuthorityWire = AppStore.LockAuthorityWire(
            acquire: { _, _, _ in
                script.acquires += 1
                return script.acquires <= script.unreachableFor ? nil : script.finalOutcome
            },
            connection: { authority in
                if case .notConnected(_, let failure) = script.cause {
                    return .notConnected(label: authority == "a1b2c3d4-authority" ? "atlas" : "octopus", dialFailure: failure)
                }
                return script.cause
            },
            currentAuthority: { script.authority },
            pause: {
                clock.advance(3)
                script.pauses += 1
                script.onPause?(script.pauses)
            })
        return Fixture(
            store: store, sessionID: sessionID, controller: controller, transcript: url,
            clock: clock, script: script, repo: repo)
    }

    /// A file the edit gate would lock. A mesh ref lease path names no worktree file, so the grant
    /// path skips update-on-grant and the test needs no checkout.
    private var files: [String] { [AppStore.meshRefLeasePath(branch: "main")] }

    private func run(_ f: Fixture) async -> ArbitrationOutcome? {
        await f.store.proxyArbitrate(
            sessionID: f.sessionID, controller: f.controller, projectUUID: f.projectUUID,
            domain: LockDomain("main"), files: files, authority: f.authority,
            requesterID: f.sessionID, requester: f.controller, toolUseID: nil)
    }

    private func notes(_ f: Fixture) async -> [String] {
        await f.controller.transcriptSoFar().compactMap { event in
            guard case .note(let note) = event.kind else { return nil }
            return note.text
        }
    }

    // MARK: The wait event

    // MARK: The choice

    @Test func cancelEndsTheEditWithATypedFailureAndTakesNothing() async throws {
        let f = try await makeFixture(unreachableFor: 1_000)
        defer { f.repo.cleanup() }
        f.script.onPause = { _ in
            if f.store.lockWaits[f.sessionID]?.authorityWait?.decisionDue == true {
                f.store.resolveLockAuthorityWait(sessionID: f.sessionID, .cancel)
            }
        }
        let outcome = try #require(await run(f))

        #expect(outcome.resolution == .cancelled)
        let notice = try #require(outcome.denialNotice)
        #expect(notice.contains("atlas"))
        #expect(notice.contains("a1b2c3d4"))  // the host id, shortened
        #expect(notice.contains("refused"))
        #expect(notice.contains("No lock was taken"))
        #expect(stopDirective(in: notice) == nil)
        // It asked the authority no more once cancelled, and nothing was acquired or kept here.
        let acquires = f.script.acquires
        #expect(acquires <= 25)
        #expect(f.store.lockWaits[f.sessionID] == nil)
        #expect(f.store.sessionsWaitingForAccess.contains(f.sessionID) == false)
        let held = await f.store.lockQueueSnapshot()
        #expect(held.files.isEmpty)
        let summary = try #require(await notes(f).last)
        #expect(summary.hasPrefix("Cancelled the wait for lock authority atlas"))
    }

    // MARK: How the wait ends

    // MARK: The local reconcile pass

}
