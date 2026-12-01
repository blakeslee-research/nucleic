import Foundation
import Testing
import HydrangeaProtocol

@testable import NucleicCore

/// The accepting half: `startChatAcknowledged` adopts the dispatching device's "SSH over
/// cloudflared" setting onto this host's own project row before the session is built, so the
/// sandbox it makes gets the same `ProxyCommand` stanza (see `CloudflaredSSH`).
@MainActor
@Suite("Mesh dispatch adopts SSH over cloudflared", .serialized, .isolatedContainerSettings)
struct MeshDispatchCloudflaredAdoptionTests {
    /// An `AppStore` on a scratch repo, plus one project — the "accepting host".
    @MainActor
    private struct Host {
        let repo: GitTestRepo
        let database: GRDBMetadataStore
        let store: AppStore
        let project: Project

        /// This host's own copy of the project, as it stands in memory now.
        var current: Project? { store.projects.first { $0.id == project.id } }
    }

    private func acceptingHost() async throws -> Host {
        let repo = try await GitTestRepo()
        let database = try GRDBMetadataStore(path: nil)
        let store = AppStore(
            database: database,
            worktrees: GitWorktreeManager(),
            transcriptsDir: URL(fileURLWithPath: repo.container)
                .appendingPathComponent("transcripts", isDirectory: true)
        ) { _ in
            ScriptedBackend { emitter, _ in
                emitter.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        let project = try #require(await store.addProject(
            name: "accepted", rootPath: repo.root, defaultBranch: "main"))
        return Host(repo: repo, database: database, store: store, project: project)
    }

    private func start(_ host: Host, _ flag: Bool?, requestID: String) async -> WireChatStarted {
        await host.store.startChatAcknowledged(
            StartChatRequest(
                projectID: host.project.id, message: "go", useWorktree: false,
                requestID: requestID, sshOverCloudflared: flag),
            requestID: requestID)
    }

    @Test("`true` from the dispatcher turns the tunnel on here, and sticks")
    func adoptsOn() async throws {
        let host = try await acceptingHost()
        defer { host.repo.cleanup() }
        // H3 round 6h (class T; a stale set-up since round 6d, H1-5 / delta review 9 F4): a dispatch adopts the flag only
        // onto a project that has a stored sandbox value (or a Nucleic Control project); it creates none for a project
        // that has none. So this host's project carries one, with the tunnel off, as the two tests below do.
        var off = host.project
        off.sandbox = ProjectSandbox(enabled: true)
        await host.store.updateProject(off)
        #expect(host.current?.sandbox?.sshOverCloudflared == false)
        #expect(host.current?.effectiveSandbox?.sshOverCloudflared != true)

        #expect(await start(host, true, requestID: "req-on").error == nil)
        #expect(host.current?.sandbox?.sshOverCloudflared == true)

        // Persisted, not a per-session override: a fresh read of the row still has it, so it
        // survives container restarts and later turns.
        let reloaded = try #require(
            try await host.database.loadProjects().first { $0.id == host.project.id })
        #expect(reloaded.sandbox?.sshOverCloudflared == true)
    }

    @Test("`nil` — a pre-field peer, or a phone — leaves this host's setting alone")
    func silenceLeavesItAlone() async throws {
        let host = try await acceptingHost()
        defer { host.repo.cleanup() }
        var on = host.project
        on.sandbox = ProjectSandbox(enabled: true, sshOverCloudflared: true)
        await host.store.updateProject(on)

        #expect(await start(host, nil, requestID: "req-silent").error == nil)
        #expect(host.current?.sandbox?.sshOverCloudflared == true)
    }

    @Test("`false` is an instruction, not silence: it turns the tunnel back off")
    func adoptsOff() async throws {
        let host = try await acceptingHost()
        defer { host.repo.cleanup() }
        var on = host.project
        on.sandbox = ProjectSandbox(enabled: true, sshOverCloudflared: true)
        await host.store.updateProject(on)

        #expect(await start(host, false, requestID: "req-off").error == nil)
        #expect(host.current?.sandbox?.sshOverCloudflared == false)
        // Only this one field moved — the rest of the accepting host's sandbox is untouched.
        #expect(host.current?.sandbox?.enabled == true)
    }
}
