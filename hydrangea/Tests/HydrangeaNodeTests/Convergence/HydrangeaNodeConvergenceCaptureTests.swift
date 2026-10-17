import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol
@testable import HydrangeaNode

/// B5 phase 2 on virtual time: a watcher batch settles after 150 ms quiet or 1 s at most, then
/// captures at once; at most one capture per 2 s per stream; gitignored paths never wake capture.
@Suite(.serialized) struct HydrangeaNodeConvergenceCaptureTests {
    private static let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    private actor Captures {
        var log: [HydrangeaCaptureTarget.Stream] = []
        func append(_ stream: HydrangeaCaptureTarget.Stream) { log.append(stream) }
    }

    private struct Fixture {
        let clock: HydrangeaDrillVirtualClock
        let convergence: HydrangeaNodeConvergence
        let captures: Captures
        let root: String
        let uuid: UUID
        let source: HydrangeaPushedTreeChangeSource?

        func captureCount() async -> Int {
            await convergence.drainCaptures()
            return await captures.log.count
        }

        func advance(milliseconds: Int64) async {
            clock.advance(by: .milliseconds(milliseconds))
            await convergence.runDueCaptures()
        }

        func cleanup() {
            try? FileManager.default.removeItem(atPath: (root as NSString).deletingLastPathComponent)
        }
    }

    private func fixture(watcher: Bool = true) async throws -> Fixture {
        let container = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("capture-\(UUID().uuidString)")
        let root = (container as NSString).appendingPathComponent("repo")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let git = GitRunner()
        try await git.checked(["init", "-q", "-b", "main"], in: root)
        try "ignored/\n*.log\n".write(
            toFile: (root as NSString).appendingPathComponent(".gitignore"),
            atomically: true, encoding: .utf8)
        try "one\n".write(
            toFile: (root as NSString).appendingPathComponent("a.txt"),
            atomically: true, encoding: .utf8)

        let clock = HydrangeaDrillVirtualClock(start: Self.epoch)
        let uuid = UUID()
        let project = HydrangeaService.ProjectInput(
            uuid: uuid, displayName: "Project", rootPath: root, defaultBranch: "main")
        let source = watcher ? HydrangeaPushedTreeChangeSource() : nil
        let captures = Captures()
        let environment = HydrangeaNodeConvergenceEnvironment(
            clock: clock.nodeClock,
            delegate: ScriptedConvergenceDelegate(candidates: [], source: source),
            fence: HydrangeaProjectMutationFence(),
            followablePins: { _ in nil },
            applyFollowedPinObjects: { _, _ in nil },
            captureTargets: {
                [HydrangeaCaptureTarget(
                    stream: .project(uuid), path: root, project: project, session: nil)]
            },
            capture: { target in
                await captures.append(target.stream)
                return true
            },
            localDeviceID: { "host" },
            standbyDeviceID: { nil },
            connectedPeerIDs: { [] },
            coverageChanged: {},
            log: { _ in })
        let convergence = HydrangeaNodeConvergence(environment: environment)
        await convergence.refreshCaptureTargets()
        return Fixture(
            clock: clock, convergence: convergence, captures: captures, root: root, uuid: uuid,
            source: source)
    }

    private func edit(_ path: String) -> [HydrangeaTreeChange] {
        [HydrangeaTreeChange(path: path, kind: .modified)]
    }

    @Test func aBatchCapturesAfterOneHundredFiftyMillisecondsQuiet() async throws {
        let f = try await fixture()
        defer { f.cleanup() }
        await f.convergence.ingest(edit("a.txt"), under: f.root)
        await f.advance(milliseconds: 149)
        #expect(await f.captureCount() == 0)
        await f.advance(milliseconds: 1)
        #expect(await f.captureCount() == 1)
        #expect(await f.captures.log == [.project(f.uuid)])
    }

    @Test func aBusyTreeStillCapturesWithinOneSecond() async throws {
        let f = try await fixture()
        defer { f.cleanup() }
        // A change every 100 ms never goes quiet for 150 ms.
        for _ in 0..<9 {
            await f.convergence.ingest(edit("a.txt"), under: f.root)
            await f.advance(milliseconds: 100)
        }
        await f.convergence.ingest(edit("a.txt"), under: f.root)
        #expect(await f.captureCount() == 0)
        await f.advance(milliseconds: 100)
        #expect(await f.captureCount() == 1)
        #expect(f.clock.now().timeIntervalSince(Self.epoch) <= 1.0001)
    }

    @Test func aBurstCoalescesAndCapturesAtMostOncePerTwoSeconds() async throws {
        let f = try await fixture()
        defer { f.cleanup() }
        await f.convergence.ingest(edit("a.txt"), under: f.root)
        await f.advance(milliseconds: 150)
        #expect(await f.captureCount() == 1)
        // 5,000 files arrive right after: one more capture, and not before the 2 s window.
        for index in 0..<50 {
            await f.convergence.ingest(
                (0..<100).map { HydrangeaTreeChange(path: "dep/\(index)/\($0).js", kind: .created) },
                under: f.root)
        }
        await f.advance(milliseconds: 1999)
        #expect(await f.captureCount() == 1)
        await f.advance(milliseconds: 1)
        #expect(await f.captureCount() == 2)
        await f.advance(milliseconds: 5000)
        #expect(await f.captureCount() == 2)
    }

    @Test func gitignoredAndGitInternalChangesNeverWakeCapture() async throws {
        let f = try await fixture()
        defer { f.cleanup() }
        await f.convergence.ingest(
            [HydrangeaTreeChange(path: "ignored/x", kind: .created),
             HydrangeaTreeChange(path: "build.log", kind: .modified),
             HydrangeaTreeChange(path: ".git/index", kind: .modified)],
            under: f.root)
        await f.advance(milliseconds: 2000)
        #expect(await f.captureCount() == 0)
        // A rescan is everything, ignored or not.
        await f.convergence.ingest([.rescan], under: f.root)
        await f.advance(milliseconds: 150)
        #expect(await f.captureCount() == 1)
    }

    @Test func aSettledSessionCapturesWithoutWaitingOutTheQuiet() async throws {
        let f = try await fixture()
        defer { f.cleanup() }
        await f.convergence.noteIntegrationLanded(projectUUID: f.uuid)
        #expect(await f.captureCount() == 1)
    }

    @Test func theWatcherFeedsTheDebounceThroughItsStream() async throws {
        let f = try await fixture()
        defer { f.cleanup() }
        let source = try #require(f.source)
        #expect(source.watchCount(under: f.root) == 1)
        source.push(edit("a.txt"), under: f.root)
        // The stream hands the batch over asynchronously; give it real time to arrive.
        for _ in 0..<200 where await f.convergence.pendingStreams.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await f.convergence.pendingStreams == [.project(f.uuid)])
        await f.advance(milliseconds: 150)
        #expect(await f.captureCount() == 1)
        await f.convergence.stop()
    }

    @Test func withoutAWatcherAGitStatusScanFindsTheEdit() async throws {
        let f = try await fixture(watcher: false)
        defer { f.cleanup() }
        // The first scan only set the baseline.
        await f.advance(milliseconds: 2000)
        #expect(await f.captureCount() == 0)
        // A second edit to an already-dirty file changes no status line, only its size and mtime.
        try "one, two, three\n".write(
            toFile: (f.root as NSString).appendingPathComponent("a.txt"),
            atomically: true, encoding: .utf8)
        await f.convergence.refreshCaptureTargets()
        await f.advance(milliseconds: 150)
        #expect(await f.captureCount() == 1)
        // An ignored file is invisible to the scan.
        try "noise\n".write(
            toFile: (f.root as NSString).appendingPathComponent("build.log"),
            atomically: true, encoding: .utf8)
        await f.convergence.refreshCaptureTargets()
        await f.advance(milliseconds: 5000)
        #expect(await f.captureCount() == 1)
    }

    @Test func theDebounceStateMachine() {
        var debounce = HydrangeaCaptureDebounce()
        let t0 = Self.epoch
        #expect(debounce.dueAt == nil)
        debounce.record(at: t0)
        #expect(debounce.dueAt == t0 + 0.15)
        debounce.record(at: t0 + 0.9)
        #expect(debounce.dueAt == t0 + 1)
        let early = debounce.begin(at: t0 + 0.99)
        #expect(!early)
        let due = debounce.begin(at: t0 + 1)
        #expect(due)
        debounce.record(at: t0 + 1.1)
        // In flight: nothing starts until it finishes.
        #expect(debounce.dueAt == nil)
        debounce.finish()
        #expect(debounce.dueAt == t0 + 3)
    }
}
