import Foundation
import Testing

@testable import NucleicCore

/// docs/PROJECT_MISROUTE.md §3–§5: a suspected misroute *pauses* the run on the card instead of
/// stopping it. The gate that raised the card stays suspended until the user answers, and so does
/// every other tool call the chat makes meanwhile.
@MainActor
@Suite("Project misroute hold", .serialized, .isolatedContainerSettings)
struct ProjectMisrouteHoldTests {
    private func makeStore(repo: GitTestRepo) -> AppStore {
        let database = try! GRDBMetadataStore(path: nil)
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        return AppStore(
            database: database, worktrees: worktrees, transcriptsDir: transcriptsDir,
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            backendFactory: { _ in ScriptedBackend { _, _ in } })
    }

    private func waitFor(_ condition: @escaping () -> Bool, timeoutMs: Int = 3000) async {
        var elapsed = 0
        while !condition() && elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
    }

    /// A chat in Alpha, plus Beta registered alongside it, and a path that lives only in Beta.
    private func makeMisroutedChat() async throws
        -> (store: AppStore, id: SessionID, betaPath: String, cleanup: () -> Void)
    {
        let alpha = try await GitTestRepo()
        let beta = try await GitTestRepo()
        let store = makeStore(repo: alpha)
        let project = try #require(
            await store.addProject(name: "Alpha", rootPath: alpha.root, defaultBranch: "main"))
        _ = try #require(
            await store.addProject(name: "Beta", rootPath: beta.root, defaultBranch: "main"))
        let id = try await store.createSession(in: project, title: "misrouted", prompt: "")
        let betaPath = (beta.root as NSString).appendingPathComponent("README.md")
        return (store, id, betaPath, { alpha.cleanup(); beta.cleanup() })
    }

    @Test("The gate blocks on the card, and Stay here lets the held call through")
    func stayReleasesTheHeldCall() async throws {
        let (store, id, betaPath, cleanup) = try await makeMisroutedChat()
        defer { cleanup() }

        let gate = Task { await store.projectMisrouteTarget(sessionID: id, paths: [betaPath]) }
        await waitFor { store.projectMisrouteAlert(for: id) != nil }
        let alert = try #require(store.projectMisrouteAlert(for: id))
        #expect(alert.match.targetProjectName == "Beta")
        // Still parked: the run is paused, not stopped.
        #expect(await store.liveSnapshot(id)?.session.status != .interrupted)

        store.dismissProjectMisroute(id)
        #expect(await gate.value == nil)
        #expect(store.projectMisrouteAlert(for: id) == nil)
        // One card per chat: the next touch of Beta goes straight through.
        #expect(await store.projectMisrouteTarget(sessionID: id, paths: [betaPath]) == nil)
    }

    @Test("A sibling call waits on the same card, and a restart refuses every held call")
    func siblingCallsShareTheHold() async throws {
        let (store, id, betaPath, cleanup) = try await makeMisroutedChat()
        defer { cleanup() }

        let first = Task { await store.projectMisrouteTarget(sessionID: id, paths: [betaPath]) }
        await waitFor { store.projectMisrouteAlert(for: id) != nil }
        // Throttled as a *new* misroute, yet held: it must not slip past the open card.
        let sibling = Task { await store.projectMisrouteTarget(sessionID: id, paths: [betaPath]) }
        try? await Task.sleep(for: .milliseconds(50))

        let alert = try #require(store.projectMisrouteAlert(for: id))
        // The restart releases the hold before it builds anything, so both calls come back refused
        // regardless of how the new chat itself fares.
        let restart = Task { await store.restartInCorrectProject(alert, carryChanges: false) }
        #expect(await first.value?.targetProjectName == "Beta")
        #expect(await sibling.value?.targetProjectName == "Beta")
        await restart.value
    }

    @Test("A cancelled gate is refused on its own, leaving the card up")
    func cancelledGateIsRefused() async throws {
        let (store, id, betaPath, cleanup) = try await makeMisroutedChat()
        defer { cleanup() }

        let gate = Task { await store.projectMisrouteTarget(sessionID: id, paths: [betaPath]) }
        await waitFor { store.projectMisrouteAlert(for: id) != nil }
        gate.cancel()
        #expect(await gate.value?.targetProjectName == "Beta")
        #expect(store.projectMisrouteAlert(for: id) != nil)
    }
}
