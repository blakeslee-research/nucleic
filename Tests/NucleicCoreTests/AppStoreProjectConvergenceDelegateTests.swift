import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaNode

@testable import NucleicCore

/// Live project convergence moved into the node (B5 wave 1): the app only answers the node's
/// `HydrangeaConvergenceHostDelegate`, and the "Standby Mac" setting flows to the node.
@Suite("Project convergence delegate", .serialized, .serializedHydrangeaNodeOverride)
@MainActor
struct AppStoreProjectConvergenceDelegateTests {
    @Test("a bound copy follows its origin's root; an origin follows refs only")
    func projectsCarryTheirBindings() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let project = try #require(await store.addProject(
            name: "converge", rootPath: fixture.repo.root, defaultBranch: "main"))
        let origin = try #require(await store.convergenceProjects().first { $0.projectID == project.id.rawValue })
        #expect(origin.rootPath == fixture.repo.root)
        #expect(origin.sourceNamespaces.isEmpty)
        #expect(origin.rootSourceDeviceID == nil)
        #expect(origin.namespaces == [origin.projectUUID])

        let source = UUID()
        try await fixture.database.upsertHydrangeaNamespaceBinding(
            HydrangeaMaterializedNamespaceBinding(
                localProjectID: project.id, sourceProjectUUID: source,
                sourceDeviceID: "origin-mac", createdAt: Date()))
        let bound = try #require(await store.convergenceProjects().first { $0.projectID == project.id.rawValue })
        #expect(bound.sourceNamespaces == [source])
        #expect(bound.rootSourceDeviceID == "origin-mac")
        #expect(bound.namespaces == [bound.projectUUID, source])
    }

    @Test("the node runs the follow and an integration with nothing to follow proceeds")
    func integrationConvergesThroughTheNode() async throws {
        // Fake the node's dependencies by installing the seam with the live dependencies passed
        // through unchanged: the override is set, which is what `treeChangeSource()` reads as
        // "watch no real tree".
        AppStore.hydrangeaNodeServerDependenciesOverride = { _, live in live }
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let node = store.hydrangeaNodeForStart(additionalListeners: [])
        let project = try #require(await store.addProject(
            name: "converge", rootPath: fixture.repo.root, defaultBranch: "main"))
        // No producing runtime in the fixture: no pins, so nothing holds the merge.
        let pins = await node.convergeProjectNow(
            store.convergenceProject(project, bindings: []))
        #expect(pins.isEmpty)
        try await node.convergeBeforeIntegration(
            store.convergenceProject(project, bindings: []), branch: "main", timeout: 1)
        // Tests that fake the node's dependencies watch no real tree.
        #expect(await store.treeChangeSource() == nil)
    }

    @Test("the Standby Mac setting defaults to none and reaches the node")
    func standbySettingFlowsToTheNode() async throws {
        let key = AppStore.hydrangeaStandbyDeviceDefaultsKey
        let saved = UserDefaults.standard.string(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        #expect(store.hydrangeaStandbyDeviceID == nil)
        let node = store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await node.configuration.standbyDeviceID == nil)

        store.setHydrangeaStandbyDevice("standby-mac")
        #expect(store.hydrangeaStandbyDeviceID == "standby-mac")
        #expect(await hydrangeaEventually {
            await node.configuration.standbyDeviceID == "standby-mac"
        })
        store.setHydrangeaStandbyDevice(nil)
        #expect(store.hydrangeaStandbyDeviceID == nil)
        #expect(await hydrangeaEventually { await node.configuration.standbyDeviceID == nil })
    }
}

/// Canary 1036 soak: one batch hydrated 162 settled workers, each controller holding its transcript
/// open for writing for the rest of the launch. Neither the Workers panel's lock trail nor the
/// settled-mirror answer may create a controller for a settled chat, and on-demand hydration is
/// bounded by `AppStore.ControllerHydrationBudget`.
@Suite("Settled sessions are not hydrated", .serialized)
@MainActor
struct SettledSessionHydrationTests {
    /// A seeded store: one project, a settled (finished) supervisor and a settled worker of it
    /// whose transcript carries one lock note, loaded the way a relaunch loads them.
    private struct Seeded {
        let root: URL
        let store: AppStore
        let supervisor: SessionID
        let worker: SessionID
        let lock: NoteLock
    }

    private func seed() async throws -> Seeded {
        TestProcessGuards.install()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-settled-hydration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let project = Project(name: "Settled", rootPath: root.path, defaultBranch: "main")
        let supervisor = SessionID.generate()
        let worker = SessionID.generate()
        let lock = NoteLock(state: .acquired, paths: ["Worker.swift"])
        func transcript(_ id: SessionID, events: [AgentEvent.Kind]) async throws -> URL {
            let url = root.appendingPathComponent("sessions/\(id.rawValue)/transcript.jsonl")
            let writer = try TranscriptWriter.appOwned(
                url: url,
                header: SessionHeader(
                    sessionID: id, backend: .claudeCode, worktree: "/tmp/wt-\(id.rawValue)",
                    createdAt: date))
            for kind in events {
                _ = try await writer.append(AgentEvent(
                    sessionID: id, seq: 0, at: date, backend: .claudeCode, nativeType: "test",
                    kind: kind))
            }
            try await writer.close()
            return url
        }
        let supervisorTranscript = try await transcript(supervisor, events: [
            .assistantText(TextChunk(messageID: "s1", text: "dispatched", isPartial: false)),
        ])
        let workerTranscript = try await transcript(worker, events: [
            .assistantText(TextChunk(messageID: "w1", text: "editing", isPartial: false)),
            .note(NoteEvent(text: "Acquired Worker.swift", lockEvent: true, lock: lock)),
        ])
        let path = root.appendingPathComponent("nucleic.sqlite").path
        do {
            let db = try GRDBMetadataStore(path: path)
            try await db.saveProject(project)
            try await db.saveSession(Session(
                id: supervisor, projectID: project.id, backend: .claudeCode, title: "Supervisor",
                status: .finished, lastSeq: 1, transcriptPath: supervisorTranscript.path,
                createdAt: date, updatedAt: date))
            try await db.saveSession(Session(
                id: worker, projectID: project.id, backend: .claudeCode, title: "Worker",
                status: .finished, worktreePath: root.appendingPathComponent("wt").path,
                branch: "nucleic/worker", spawnedBySessionID: supervisor,
                rootSpawnedBySessionID: supervisor, lastSeq: 2,
                transcriptPath: workerTranscript.path, createdAt: date, updatedAt: date))
        }
        let store = AppStore(
            database: try GRDBMetadataStore(path: path), worktrees: GitWorktreeManager(),
            transcriptsDir: root.appendingPathComponent("sessions")
        ) { _ in ScriptedBackend { _, _ in } }
        await store.loadProjects()
        await store.loadSessions()
        return Seeded(root: root, store: store, supervisor: supervisor, worker: worker, lock: lock)
    }

    @Test("the Workers panel's lock trail reads a settled worker's transcript without hydrating it")
    func workerLockTrailDoesNotHydrate() async throws {
        let seeded = try await seed()
        defer { try? FileManager.default.removeItem(at: seeded.root) }
        let store = seeded.store
        #expect(!store.hasControllerForTesting(seeded.worker), "a settled worker loads lightweight")

        let locks = await store.workerLockEvents(for: seeded.worker)
        #expect(locks == [seeded.lock])
        #expect(!store.hasControllerForTesting(seeded.worker))

        // Asking again (a row's `.task` re-firing) still creates nothing.
        #expect(await store.workerLockEvents(for: seeded.worker) == [seeded.lock])
        #expect(!store.hasControllerForTesting(seeded.worker))
        // A non-worker answers empty, and is not hydrated either.
        #expect(await store.workerLockEvents(for: seeded.supervisor).isEmpty)
        #expect(!store.hasControllerForTesting(seeded.supervisor))
    }

    @Test("a live worker's lock trail still comes from its controller")
    func liveWorkerLockTrailUsesItsController() async throws {
        let seeded = try await seed()
        defer { try? FileManager.default.removeItem(at: seeded.root) }
        let store = seeded.store
        // An explicit demand edge (the popup's seed) hydrates the worker.
        #expect(await store.liveTranscript(seeded.worker).count >= 2)
        #expect(store.hasControllerForTesting(seeded.worker))
        #expect(await store.workerLockEvents(for: seeded.worker) == [seeded.lock])
    }

    @Test("mirrorWorktree creates no controller for a settled session")
    func mirrorWorktreeDoesNotHydrate() async throws {
        let seeded = try await seed()
        defer { try? FileManager.default.removeItem(at: seeded.root) }
        let store = seeded.store
        for id in [seeded.supervisor, seeded.worker] {
            #expect(await store.mirrorWorktree(id) == nil, "no live controller: not served")
            #expect(!store.hasControllerForTesting(id))
        }
    }

    @Test("background hydration is capped per minute and a large batch says how many")
    func hydrationBudgetCapsBackgroundAndNotices() {
        var budget = AppStore.ControllerHydrationBudget()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let cap = AppStore.ControllerHydrationBudget.backgroundPerWindow
        for index in 0..<cap {
            let verdict = budget.admit(
                reason: "sweep", background: true, now: t0.addingTimeInterval(Double(index)))
            #expect(verdict.admitted)
            #expect(verdict.notice == nil)
        }
        let refused = budget.admit(reason: "sweep", background: true, now: t0.addingTimeInterval(10))
        #expect(!refused.admitted)
        #expect(refused.notice?.hasPrefix("controllers: refused background hydration for sweep") == true)
        // The refusal is said once per window.
        let again = budget.admit(reason: "sweep", background: true, now: t0.addingTimeInterval(11))
        #expect(!again.admitted)
        #expect(again.notice == nil)

        // Prioritized hydrations always run; the ninth for one reason in a window says so, and
        // so does each doubling after it.
        var notices: [String] = []
        for index in 0..<32 {
            let verdict = budget.admit(
                reason: "on-demand", background: false,
                now: t0.addingTimeInterval(12 + Double(index) / 10))
            #expect(verdict.admitted)
            if let notice = verdict.notice { notices.append(notice) }
        }
        #expect(notices == [
            "controllers: hydrated 9 for on-demand",
            "controllers: hydrated 16 for on-demand",
            "controllers: hydrated 32 for on-demand",
        ])

        // A new window: background hydration is admitted again.
        let next = budget.admit(reason: "sweep", background: true, now: t0.addingTimeInterval(61))
        #expect(next.admitted)
    }
}
