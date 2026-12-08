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

}
