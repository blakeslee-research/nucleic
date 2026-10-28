import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// The Obsidian sync's base-snapshot directory follows the knowledge-store root, so a test AppStore
/// never writes `…/projects/<id>/obsidian` under the owner's real Application Support tree.
@Suite("Obsidian sync state root", .isolatedContainerSettings, .serialized)
@MainActor
struct ObsidianSyncRootTests {
    private actor MissingCLI: ObsidianCLITransport {
        func run(_ invocation: ObsidianCLIInvocation) async throws -> ObsidianCLIOutput {
            _ = invocation
            throw ObsidianError.binaryMissing("obsidian")
        }
    }

    private final class RejectingConnector: ObsidianEventStreamConnecting, @unchecked Sendable {
        func connect(info: ObsidianEventHubInfo) async throws -> any ObsidianEventConnection {
            _ = info
            throw ObsidianError.transport("events unavailable in file-tier fixture")
        }
    }

    private struct RejectingOpener: ObsidianURIOpening {
        func open(_ url: URL) async -> Bool { _ = url; return false }
    }

    @Test func syncStateLivesBesideTheKnowledgeGraphNotInTheRealTree() async throws {
        TestProcessGuards.install()
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let temp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("obsidian-sync-root-\(UUID().uuidString)", isDirectory: true)
        let vault = temp.appendingPathComponent("vault", isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let config = temp.appendingPathComponent("obsidian.json")
        try JSONSerialization.data(withJSONObject: [
            "vaults": ["vault-id": ["path": vault.path, "open": true]],
        ]).write(to: config)

        let suite = "ObsidianSyncRootTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let settings = ObsidianSettings(defaults: defaults)
        settings.enabled = true
        settings.defaultVaultID = "vault-id"
        let manager = ObsidianManager(
            settings: settings, cli: MissingCLI(), configurationURL: config,
            eventConnector: RejectingConnector(), uriOpener: RejectingOpener())

        let store = AppStore(
            database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(),
            transcriptsDir: temp.appendingPathComponent("transcripts", isDirectory: true),
            obsidianManager: manager
        ) { _ in ScriptedBackend { _, _ in } }
        var project = try #require(await store.addProject(
            name: "obsidian-root", rootPath: repo.root, defaultBranch: "main"))
        // The AppStore resolves its own ObsidianSettings() (the process defaults), so the vault
        // comes from the project's override.
        project.obsidian = ProjectObsidianConfiguration(vaultID: "vault-id", kgSyncFolder: "Nucleic")
        _ = try await store.knowledgeGraphSnapshot(for: project.id)

        await store.obsidianSyncNow(for: project)

        let beside = TestProcessGuards.knowledgeRoot
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(project.id.rawValue, isDirectory: true)
            .appendingPathComponent("obsidian", isDirectory: true)
        let real = NucleicPaths.projectDataDirectory(for: project.id.rawValue)
            .appendingPathComponent("obsidian", isDirectory: true)
        let stateDirectory = await KnowledgeStoreManager.shared.projectDirectory(for: project.id)
            .appendingPathComponent("obsidian", isDirectory: true)
        // `KnowledgeExposureTests` briefly redirects the shared manager, so compare against what
        // the manager itself resolves as well as the process root.
        #expect(FileManager.default.fileExists(atPath: stateDirectory.path))
        #expect(stateDirectory.standardizedFileURL.path == beside.standardizedFileURL.path
                || stateDirectory.path.hasPrefix(NSTemporaryDirectory()))
        #expect(!FileManager.default.fileExists(atPath: real.path))

        await store.stopForTesting()
    }
}
