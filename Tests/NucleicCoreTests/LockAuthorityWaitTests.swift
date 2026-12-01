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

    @Test func aChangedCauseReportsOnlyOncePerFifteenSeconds() {
        var wait = tracker()
        wait.recordAttempt(cause: "connection refused", authorityLabel: nil)
        wait.markReported(at: t0)
        wait.recordAttempt(cause: "timed out", authorityLabel: nil)
        #expect(!wait.shouldReport(at: t0.addingTimeInterval(14)))
        #expect(wait.shouldReport(at: t0.addingTimeInterval(15)))
        wait.markReported(at: t0.addingTimeInterval(15))
        #expect(!wait.shouldReport(at: t0.addingTimeInterval(40)))  // same cause as reported
    }

    @Test func cardDetailRefreshesAtMostEveryFifteenSeconds() {
        #expect(LockAuthorityWaitTracker.shouldPublish(lastPublishedAt: nil, at: t0))
        #expect(!LockAuthorityWaitTracker.shouldPublish(lastPublishedAt: t0, at: t0.addingTimeInterval(14)))
        #expect(LockAuthorityWaitTracker.shouldPublish(lastPublishedAt: t0, at: t0.addingTimeInterval(15)))
    }

    @Test func theChoiceIsOfferedAfterSixtySecondsAndKeepWaitingResetsTheBound() {
        var wait = tracker()
        #expect(!wait.decisionDue(at: t0.addingTimeInterval(59)))
        #expect(wait.decisionDue(at: t0.addingTimeInterval(60)))
        let announcedAt60 = wait.takeDecisionAnnouncement(at: t0.addingTimeInterval(60))
        #expect(announcedAt60)
        let announcedAt63 = wait.takeDecisionAnnouncement(at: t0.addingTimeInterval(63))
        #expect(!announcedAt63)  // once per bound

        wait.keepWaiting(at: t0.addingTimeInterval(66))
        #expect(!wait.decisionDue(at: t0.addingTimeInterval(125)))
        #expect(wait.decisionDue(at: t0.addingTimeInterval(126)))
        let announcedAt126 = wait.takeDecisionAnnouncement(at: t0.addingTimeInterval(126))
        #expect(announcedAt126)
    }

    @Test func theCauseNamesTheDialFailure() {
        let failure = PeerDialFailure(
            reason: .refused, endpoint: "192.168.1.4:43763", firstFailureAt: t0)
        let cause = LockAuthorityWaitTracker.cause(
            for: .notConnected(label: "atlas", dialFailure: failure))
        #expect(cause.contains("refused"))
        #expect(cause.contains("192.168.1.4:43763"))
        #expect(
            LockAuthorityWaitTracker.cause(for: .notConnected(label: nil, dialFailure: nil))
                == "not connected")
        #expect(LockAuthorityWaitTracker.cause(for: .connected(label: nil)).contains("dropped"))
        #expect(LockAuthorityWaitTracker.cause(for: .unknownPeer).contains("no connection"))
    }

    @Test func theTypedErrorNamesTheAuthorityAndIsNotAStopOrder() {
        let error = LockAuthorityUnavailable(
            authorityID: "a1b2c3d4-authority", authorityLabel: "atlas", files: ["a.swift", "b.swift"],
            waited: 75, lastCause: "connection refused")
        let notice = error.agentNotice
        #expect(notice.contains("atlas"))
        #expect(notice.contains("authorit"))
        #expect(notice.contains("1m 15s"))
        #expect(notice.contains("No lock was taken"))
        #expect(notice.contains("a.swift, b.swift"))
        #expect(stopDirective(in: notice) == nil)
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

    @Test func theWaitNamesTheAuthorityItsAgeAttemptsAndLastError() async throws {
        let f = try await makeFixture(unreachableFor: 6)
        defer { f.repo.cleanup() }
        var seen: [(AppStore.LockWaitInfo.AuthorityWait, Int64)] = []
        f.script.onPause = { _ in
            if let wait = f.store.lockWaits[f.sessionID]?.authorityWait,
                let facet = f.store.lockWaitFacet(for: f.sessionID)?.authorityWait
            {
                seen.append((wait, facet.sinceMs))
            }
        }
        _ = await run(f)

        let (first, sinceMs) = try #require(seen.first)
        #expect(first.hostLabel == "atlas")
        #expect(first.hostID == "a1b2c3d4-authority")
        #expect(first.attempts >= 1)
        #expect(first.lastError?.contains("refused") == true)
        #expect(first.lastError?.contains("10.0.0.2:43763") == true)
        #expect(sinceMs == 1_700_000_000_000)  // the card's elapsed clock starts at the first failure
        #expect(f.store.sessionsWaitingForAccess.contains(f.sessionID) == false)  // cleared on exit

        let line = try #require(await notes(f).first { $0.hasPrefix("Waiting for the lock authority") })
        #expect(line.contains("atlas"))
        #expect(line.contains("authority"))
        #expect(line.contains("refused"))
        #expect(line.contains("waited 0s"))
        #expect(line.contains("1 attempt"))
    }

    @Test func updatesAreThrottledAfterTheFirst() async throws {
        // 90 s of outage, one cause that changes once early (inside the 15 s window) and once later.
        let f = try await makeFixture(unreachableFor: 30)
        defer { f.repo.cleanup() }
        var attemptsSeen: [Int] = []
        f.script.onPause = { pause in
            if pause == 2 { f.script.cause = .notConnected(label: "atlas", dialFailure: nil) }
            if pause == 8 { f.script.cause = .unknownPeer }
            if let attempts = f.store.lockWaits[f.sessionID]?.authorityWait?.attempts,
                attemptsSeen.last != attempts
            {
                attemptsSeen.append(attempts)
            }
        }
        _ = await run(f)

        // The card's detail moved at most once per 15 s of the 90 s wait.
        #expect(attemptsSeen.count >= 2)
        #expect(attemptsSeen.count <= 7)
        // The transcript: the opening line, the cause change heard at 15 s (it moved at 3 s), and the
        // next one at 30 s (it moved at 21 s); an unchanged cause in between said nothing.
        let waiting = await notes(f).filter { $0.hasPrefix("Waiting for the lock authority") }
        #expect(waiting.count == 3)
        #expect(waiting[0].contains("refused"))
        #expect(waiting[1].contains("not connected"))
        #expect(waiting[2].contains("no connection"))
    }

    // MARK: The choice

    @Test func noChoiceKeepsWaitingAndAcquisitionLogsTheSummary() async throws {
        // Ten minutes unreachable, the choice offered and ignored, then the authority is back.
        let f = try await makeFixture(unreachableFor: 200)
        defer { f.repo.cleanup() }
        var offered = false
        f.script.onPause = { _ in
            if f.store.lockWaits[f.sessionID]?.authorityWait?.decisionDue == true { offered = true }
        }
        let outcome = await run(f)

        #expect(offered)  // the card offered Keep waiting / Cancel after the bound
        #expect(outcome?.resolution == .proceed)  // fail closed: ignoring the card only waited
        #expect(f.script.acquires == 201)
        let all = await notes(f)
        let offersChoice = all.contains { $0.contains("Choose Keep waiting or Cancel") }
        #expect(offersChoice)
        let summary = try #require(all.first { $0.hasPrefix("Lock acquired from atlas") })
        #expect(summary.contains("10m"))
        #expect(summary.contains("200 attempts"))
        #expect(f.store.lockWaits[f.sessionID] == nil)
    }

    @Test func keepWaitingResetsTheBound() async throws {
        let f = try await makeFixture(unreachableFor: 45)
        defer { f.repo.cleanup() }
        var dueAt: [Int] = []
        var wasDue = false
        f.script.onPause = { pause in
            let due = f.store.lockWaits[f.sessionID]?.authorityWait?.decisionDue == true
            if due && !wasDue {
                dueAt.append(pause)
                f.store.resolveLockAuthorityWait(sessionID: f.sessionID, .keepWaiting)
            }
            wasDue = due
        }
        _ = await run(f)

        // First offered once 60 s have passed (20 pauses of 3 s); after Keep waiting the card
        // withdraws the choice and offers it again a full bound later.
        #expect(dueAt.count == 2)
        let gap = try #require(dueAt.last) - dueAt[0]
        #expect(gap >= 20)
        #expect(gap <= 22)
    }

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

    @Test func aStaleAnswerWithNoWaitIsIgnored() async throws {
        let f = try await makeFixture(unreachableFor: 0)
        defer { f.repo.cleanup() }
        f.store.resolveLockAuthorityWait(sessionID: f.sessionID, .cancel)
        let outcome = await run(f)
        #expect(outcome?.resolution == .proceed)
    }

    // MARK: How the wait ends

    @Test func aSuccessionSaysWhoTheAuthorityBecame() async throws {
        let f = try await makeFixture(unreachableFor: 1_000)
        defer { f.repo.cleanup() }
        f.script.onPause = { pause in
            if pause == 3 { f.script.authority = "successor-device-2" }
        }
        let outcome = await run(f)

        #expect(outcome == nil)  // handed back so the caller re-resolves
        let summary = try #require(await notes(f).last)
        #expect(summary.hasPrefix("Lock authority changed from atlas to octopus"))
    }

    @Test func aRefusalAfterReconnectionIsSummarisedToo() async throws {
        let f = try await makeFixture(unreachableFor: 4, finalOutcome: .refused)
        defer { f.repo.cleanup() }
        let outcome = await run(f)
        #expect(outcome?.resolution == .cancelled)
        let summary = try #require(await notes(f).last)
        #expect(summary.contains("reconnected after"))
        #expect(summary.contains("did not grant"))
    }

    // MARK: The local reconcile pass

    @Test func aReconcilePassDoesNotDropAnAuthorityWait() async throws {
        let f = try await makeFixture(unreachableFor: 6)
        defer { f.repo.cleanup() }
        var survived = 0
        f.script.onPause = { _ in
            guard f.store.lockWaits[f.sessionID]?.authorityWait != nil else { return }
            // The local queue is empty: an authority wait is never in it.
            f.store.refreshLockWaits((holds: [], waits: []))
            if f.store.lockWaits[f.sessionID]?.authorityWait != nil { survived += 1 }
        }
        _ = await run(f)
        #expect(survived > 0)
        #expect(f.store.lockWaits[f.sessionID] == nil)  // the loop still clears it on exit
        // A queued wait that left the queue is still dropped by the same pass: see
        // `AppStoreTests.contendedEditParksWithAVisibleWaitingNote`.
    }
}
