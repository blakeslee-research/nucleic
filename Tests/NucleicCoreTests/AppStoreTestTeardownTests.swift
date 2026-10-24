import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// Every `AppStore` a test builds is stopped automatically when the test ends, so a test that
/// forgets `stopForTesting()` can't leak controller descriptors into the shared test process
/// (`DarwinTestEMFILECascade`). `.isolatedContainerSettings` binds an `AppStoreTestScope` around
/// each test; `AppStore.init` registers with it.
@Suite("AppStore test teardown", .isolatedContainerSettings)
@MainActor
struct AppStoreTestTeardownTests {
    /// Built in the suite's `init`, which Swift Testing runs once per test, inside the trait scope.
    private let initBuiltStore: AppStore
    private let initBuiltTemp: URL

    init() throws {
        TestProcessGuards.install()
        initBuiltTemp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("teardown-init-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: initBuiltTemp, withIntermediateDirectories: true)
        initBuiltStore = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(),
            transcriptsDir: initBuiltTemp.appendingPathComponent("transcripts", isDirectory: true)
        ) { _ in ScriptedBackend { _, _ in } }
    }

    /// A store with one project and one live (idle) session controller, plus its knowledge graph
    /// opened through the shared manager. Returns what the assertions need to probe it.
    private func makeLiveStore(
        _ temp: URL, repo: GitTestRepo
    ) async throws -> (store: AppStore, project: Project, session: SessionID, graph: KnowledgeStore) {
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(),
            transcriptsDir: temp.appendingPathComponent("transcripts", isDirectory: true)
        ) { _ in ScriptedBackend { _, _ in } }
        let project = try #require(await store.addProject(
            name: "teardown", rootPath: repo.root, defaultBranch: "main"))
        let session = try await store.createSession(
            in: project, title: "live", useWorktree: false, startRun: false)
        let graph = try await KnowledgeStoreManager.shared.store(for: project.id)
        return (store, project, session, graph)
    }

    private func makeTemp() throws -> URL {
        let temp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("teardown-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        return temp
    }

    @Test func aScopeStopsTheStoresBuiltInsideIt() async throws {
        TestProcessGuards.install()
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let temp = try makeTemp()
        defer { try? FileManager.default.removeItem(at: temp) }

        var captured: (store: AppStore, project: Project, session: SessionID, graph: KnowledgeStore)?
        try await AppStoreTestScope.withScope {
            let made = try await makeLiveStore(temp, repo: repo)
            #expect(made.store.hasControllerForTesting(made.session))
            captured = made
        }
        let made = try #require(captured)

        // The controller was shut down and dropped…
        #expect(!made.store.hasControllerForTesting(made.session))
        // …and the shared manager evicted the project's graph: asking again opens a new handle.
        let reopened = try await KnowledgeStoreManager.shared.store(for: made.project.id)
        #expect(reopened !== made.graph)
        await KnowledgeStoreManager.shared.evictStores(for: [made.project.id])
    }

    @Test func aScopeDrainsOnTheErrorPathToo() async throws {
        TestProcessGuards.install()
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let temp = try makeTemp()
        defer { try? FileManager.default.removeItem(at: temp) }

        struct Boom: Error {}
        var captured: (store: AppStore, project: Project, session: SessionID, graph: KnowledgeStore)?
        do {
            try await AppStoreTestScope.withScope {
                captured = try await makeLiveStore(temp, repo: repo)
                throw Boom()
            }
            Issue.record("withScope swallowed the error")
        } catch is Boom {}
        let made = try #require(captured)
        #expect(!made.store.hasControllerForTesting(made.session))
        await KnowledgeStoreManager.shared.evictStores(for: [made.project.id])
    }

    @Test func theTraitBindsAScopeAroundEveryTestAndSuiteInitStoresRegisterWithIt() {
        // `init()` ran inside this test's scope, so the store it built is already registered.
        let scope = AppStoreTestScope.current
        #expect(scope != nil)
        #expect((scope?.registeredCount ?? 0) >= 1)
        _ = initBuiltStore
    }

    @Test func aStoreBuiltWithTheScopeUnboundIsNotRegistered() async throws {
        TestProcessGuards.install()
        let scope = try #require(AppStoreTestScope.current)
        let before = scope.registeredCount
        let temp = try makeTemp()
        defer { try? FileManager.default.removeItem(at: temp) }

        // Production never binds a scope; rebinding to nil is the same state.
        let database = try GRDBMetadataStore(path: nil)
        let store = await AppStoreTestScope.$current.withValue(nil) {
            AppStore(
                database: database, worktrees: GitWorktreeManager(),
                transcriptsDir: temp.appendingPathComponent("transcripts", isDirectory: true)
            ) { _ in ScriptedBackend { _, _ in } }
        }
        #expect(scope.registeredCount == before)
        _ = store
    }

    @Test func concurrentScopesEachDrainOnlyTheirOwnStore() async throws {
        TestProcessGuards.install()
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let temp = try makeTemp()
        defer { try? FileManager.default.removeItem(at: temp) }

        // Hold the first scope open until the second has finished, then check that draining the
        // second left the first's store untouched.
        let gate = AsyncGate()
        let tempA = temp.appendingPathComponent("a", isDirectory: true)
        let tempB = temp.appendingPathComponent("b", isDirectory: true)

        let first = Task { @MainActor in
            try await AppStoreTestScope.withScope {
                let made = try await makeLiveStore(tempA, repo: repo)
                await gate.wait()
                // The sibling scope has drained by now; this store must still be live.
                #expect(made.store.hasControllerForTesting(made.session))
                return made
            }
        }
        let second = Task { @MainActor in
            try await AppStoreTestScope.withScope {
                try await makeLiveStore(tempB, repo: repo)
            }
        }
        let b = try await second.value
        await gate.open()
        let a = try await first.value

        #expect(!a.store.hasControllerForTesting(a.session))
        #expect(!b.store.hasControllerForTesting(b.session))
        await KnowledgeStoreManager.shared.evictStores(for: [a.project.id, b.project.id])
    }

    @Test func aHungStopIsAbandonedAfterTheDrainTimeout() async throws {
        TestProcessGuards.install()
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let temp = try makeTemp()
        defer { try? FileManager.default.removeItem(at: temp) }

        // A zero-length timeout makes even a healthy stop lose the race; the drain must still
        // return rather than wait on it.
        let started = ContinuousClock.now
        try await AppStoreTestScope.withScope(drainTimeout: .zero) {
            _ = try await makeLiveStore(temp, repo: repo)
        }
        #expect(ContinuousClock.now - started < .seconds(20))
    }
}

/// One-shot async latch.
private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}
