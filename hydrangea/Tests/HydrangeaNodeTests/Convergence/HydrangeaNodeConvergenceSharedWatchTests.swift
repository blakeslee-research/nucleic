import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaProtocol
@testable import HydrangeaNode

/// Convergence capture over the shared watcher registry (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md
/// §12): a project root and the session worktrees inside it are one platform stream, a worktree's
/// edit wakes only its session (never the root through check-ignore), and stopping leaves nothing.
@Suite(.serialized) struct HydrangeaNodeConvergenceSharedWatchTests {
    private static let epoch = Date(timeIntervalSince1970: 1_800_000_000)

    /// A platform that delivers what the test emits.
    private final class Backend: HydrangeaTreeWatchBackend, @unchecked Sendable {
        private final class Handle: HydrangeaTreeWatchHandle, @unchecked Sendable {
            let onCancel: @Sendable () -> Void
            init(_ onCancel: @escaping @Sendable () -> Void) { self.onCancel = onCancel }
            func cancel() { onCancel() }
        }

        private let lock = NSLock()
        private var live: [Int: (root: String, queue: DispatchQueue,
            deliver: @Sendable ([HydrangeaTreeWatchEvent]) -> Void)] = [:]
        private var opened = 0

        func watch(
            root: String, on queue: DispatchQueue,
            deliver: @escaping @Sendable ([HydrangeaTreeWatchEvent]) -> Void
        ) -> any HydrangeaTreeWatchHandle {
            let id = lock.withLock {
                opened += 1
                live[opened] = (root, queue, deliver)
                return opened
            }
            return Handle { [weak self] in
                guard let self else { return }
                _ = self.lock.withLock { self.live.removeValue(forKey: id) }
            }
        }

        var liveRoots: [String] { lock.withLock { live.values.map(\.root).sorted() } }

        func emit(_ paths: [String], from root: String) {
            guard let watch = lock.withLock({ live.values.first { $0.root == root } }) else {
                Issue.record("no live watch of \(root)")
                return
            }
            let events = paths.map { HydrangeaTreeWatchEvent(path: $0, hint: .kind(.modified)) }
            watch.queue.async { watch.deliver(events) }
        }
    }

    @Test func aRootAndItsWorktreesAreOneStreamAndAWorktreeEditWakesOnlyItsSession() async throws {
        let container = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("shared-watch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: container) }
        let root = (container as NSString).appendingPathComponent("repo")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try await GitRunner().checked(["init", "-q", "-b", "main"], in: root)

        let uuid = UUID()
        let project = HydrangeaService.ProjectInput(
            uuid: uuid, displayName: "Project", rootPath: root, defaultBranch: "main")
        // Worktrees inside the root, deliberately not gitignored: only the nested-watch
        // exclusion keeps their edits out of the root's stream.
        var targets = [HydrangeaCaptureTarget(
            stream: .project(uuid), path: root, project: project, session: nil)]
        for index in 0..<3 {
            let path = root + "/wt/s\(index)"
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            targets.append(HydrangeaCaptureTarget(
                stream: .session("s\(index)"), path: path, project: project,
                session: HydrangeaService.SessionInput(
                    sessionID: "s\(index)", worktreePath: path, branch: "b\(index)", baseSHA: nil,
                    project: project)))
        }

        let backend = Backend()
        let registry = HydrangeaTreeWatchRegistry(backend: backend)
        let clock = HydrangeaDrillVirtualClock(start: Self.epoch)
        let capturedTargets = targets
        let convergence = HydrangeaNodeConvergence(environment: HydrangeaNodeConvergenceEnvironment(
            clock: clock.nodeClock,
            delegate: ScriptedConvergenceDelegate(candidates: [], source: registry),
            fence: HydrangeaProjectMutationFence(),
            followablePins: { _ in nil },
            applyFollowedPinObjects: { _, _ in nil },
            captureTargets: { capturedTargets },
            capture: { _ in true },
            localDeviceID: { "host" },
            standbyDeviceID: { nil },
            connectedPeerIDs: { [] },
            coverageChanged: {},
            log: { _ in }))
        await convergence.refreshCaptureTargets()

        for _ in 0..<200 where registry.diagnostics.subscribers < 4 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(registry.diagnostics.subscribers == 4)
        #expect(registry.diagnostics.streams == 1)
        #expect(backend.liveRoots == [root])

        backend.emit(["wt/s1/edit.txt"], from: root)
        for _ in 0..<200 where await convergence.pendingStreams.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Give the root's subscription the same chance to (wrongly) wake.
        try await Task.sleep(for: .milliseconds(150))
        #expect(await convergence.pendingStreams == [.session("s1")])

        backend.emit(["src/main.swift"], from: root)
        for _ in 0..<200 where await convergence.pendingStreams.count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await convergence.pendingStreams == [.session("s1"), .project(uuid)])

        await convergence.stop()
        for _ in 0..<300 where registry.diagnostics.streams + registry.diagnostics.retiringStreams > 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(registry.diagnostics.subscribers == 0)
        #expect(registry.diagnostics.streams == 0)
        #expect(backend.liveRoots.isEmpty)
    }
}
