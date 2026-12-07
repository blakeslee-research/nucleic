import Foundation
import HydrangeaPluginACP
import HydrangeaPluginClaude
import HydrangeaPluginCodex
import Testing

@testable import NucleicCore

/// `NucleicBackendRegistry` (platform plan A2 P9a–e): each backend id resolves through its plugin's
/// manifest, an id no linked plugin claims answers `notInstalled` (never another backend), and the
/// session factories' `backend(_:)` logs that miss and answers nil for the store to surface.
@Suite struct BackendRegistryTests {
    private final class RecordingLog: HydrangeaLogSink, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [(HydrangeaLogLevel, String)] = []
        var lines: [(HydrangeaLogLevel, String)] { lock.withLock { stored } }
        func log(_ level: HydrangeaLogLevel, _ message: String) {
            lock.withLock { stored.append((level, message)) }
        }
    }

    private static let codex: NucleicBackendRegistry.Factory = { id in
        if id == .codexExec { return CodexExecBackend() }
        return CodexAppServerBackend()
    }

    @Test func codexResolvesToThePlugin() throws {
        #expect(CodexPlugin.manifest.backends == [.codex, .codexExec])
        let registry = NucleicBackendRegistry.linked(codex: Self.codex)
        #expect(registry.availability(.codex) == .installed(plugin: "codex"))
        #expect(registry.availability(.codexExec) == .installed(plugin: "codex"))
        #expect(type(of: try registry.makeBackend(.codex)).id == .codex)
        #expect(type(of: try registry.makeBackend(.codexExec)).id == .codexExec)
    }

    /// Ids whose plugin is not linked are not claimed.
    @Test func anIdNoPluginClaimsIsNotInstalled() {
        let registry = NucleicBackendRegistry.linked(codex: Self.codex)
        for id in [BackendID.claudeCode, .grok, .opencode, .acp] {
            #expect(registry.availability(id) == .notInstalled(id))
            #expect(throws: NucleicBackendRegistry.Error.notInstalled(id)) {
                _ = try registry.makeBackend(id)
            }
        }
    }

    @Test func aRemovedPluginAnswersNotInstalled() {
        let log = RecordingLog()
        let registry = NucleicBackendRegistry(log: log)
        #expect(registry.availability(.codex) == .notInstalled(.codex))
        #expect(throws: NucleicBackendRegistry.Error.notInstalled(.codexExec)) {
            _ = try registry.makeBackend(.codexExec)
        }
        #expect(
            NucleicBackendRegistry.Error.notInstalled(.codex).localizedDescription
                == "codex is not installed on this host")

        // The session factories' path (P9e): the miss is logged and answers nil, no fallback.
        #expect(registry.backend(.codex) == nil)
        #expect(log.lines.count == 1)
        #expect(log.lines.first?.0 == .error)
        #expect(log.lines.first?.1.hasPrefix("codex is not installed on this host") == true)
    }

    private static let grok: NucleicBackendRegistry.Factory = { _ in GrokBuildBackend() }

    private static let acp: NucleicBackendRegistry.Factory = { id in
        ACPBackend(configuration: .init(agent: ACPAgent.forBackend(id) ?? .opencode))
    }

    /// A2 P9b/c: Grok resolves under the Grok plugin, and the five ACP ids under the one ACP plugin.
    @Test func grokAndACPResolveToTheirPlugins() throws {
        let registry = NucleicBackendRegistry.linked(
            codex: Self.codex, grok: Self.grok, acp: Self.acp)
        #expect(registry.availability(.grok) == .installed(plugin: "grok"))
        #expect(type(of: try registry.makeBackend(.grok)).id == .grok)
        #expect(
            ACPPlugin.manifest.backends == [.opencode, .openclaw, .hermes, .cursorAgent, .antigravity, .acp])
        for id in ACPPlugin.manifest.backends {
            #expect(registry.availability(id) == .installed(plugin: "acp"))
            #expect(try registry.makeBackend(id) is ACPBackend)
        }
        #expect(registry.availability(.claudeCode) == .notInstalled(.claudeCode))
    }

    @Test func aRemovedGrokOrACPPluginAnswersNotInstalled() {
        let log = RecordingLog()
        let registry = NucleicBackendRegistry.linked(codex: Self.codex, log: log)
        for id in [BackendID.grok, .opencode, .openclaw, .hermes, .cursorAgent, .antigravity, .acp] {
            #expect(registry.availability(id) == .notInstalled(id))
            #expect(throws: NucleicBackendRegistry.Error.notInstalled(id)) {
                _ = try registry.makeBackend(id)
            }
        }
        #expect(
            NucleicBackendRegistry.Error.notInstalled(.hermes).localizedDescription
                == "hermes is not installed on this host")

        // The session factories' path: each miss is logged once and answers nil.
        #expect(registry.backend(.grok) == nil)
        #expect(registry.backend(.cursorAgent) == nil)
        #expect(log.lines.count == 2)
        #expect(log.lines.map(\.0) == [.error, .error])
        #expect(log.lines.first?.1.hasPrefix("grok is not installed on this host") == true)
    }

    @Test func anInstalledPluginIsNotLogged() {
        let log = RecordingLog()
        let registry = NucleicBackendRegistry.linked(codex: Self.codex, log: log)
        let backend = registry.backend(.codexExec)
        #expect(backend.map { type(of: $0).id } == .codexExec)
        #expect(log.lines.isEmpty)
    }

    private static let claude: NucleicBackendRegistry.Factory = { _ in ClaudeCodeBackend() }

    /// A2 P9d: Claude resolves under the Claude plugin, so every id the app serves has a plugin.
    @Test func claudeResolvesToThePlugin() throws {
        #expect(ClaudePlugin.manifest.name == "claude")
        #expect(ClaudePlugin.manifest.backends == [.claudeCode])
        let registry = NucleicBackendRegistry.linked(
            claude: Self.claude, codex: Self.codex, grok: Self.grok, acp: Self.acp)
        #expect(registry.availability(.claudeCode) == .installed(plugin: "claude"))
        #expect(type(of: try registry.makeBackend(.claudeCode)).id == .claudeCode)
        #expect(registry.installed.count == 10)
        #expect(Set(registry.installed) == [
            .claudeCode, .codex, .codexExec, .grok, .opencode, .openclaw, .hermes, .cursorAgent, .antigravity,
            .acp,
        ])
    }

    @Test func aRemovedClaudePluginAnswersNotInstalled() {
        let log = RecordingLog()
        let registry = NucleicBackendRegistry.linked(
            codex: Self.codex, grok: Self.grok, acp: Self.acp, log: log)
        #expect(registry.availability(.claudeCode) == .notInstalled(.claudeCode))
        #expect(throws: NucleicBackendRegistry.Error.notInstalled(.claudeCode)) {
            _ = try registry.makeBackend(.claudeCode)
        }
        #expect(registry.backend(.claudeCode) == nil)
        #expect(log.lines.map(\.1) == ["claudeCode is not installed on this host"])
    }
}

/// A2 P9e: `AppStore.BackendFactory` answers nil for a backend no linked plugin serves, and the store
/// surfaces that session as unavailable with the `notInstalled` text instead of building another
/// backend. The app links every plugin, so only a host missing one behaves differently.
@MainActor
@Suite("AppStore — unavailable backend", .serialized, .isolatedContainerSettings)
struct UnavailableBackendSessionTests {
    private static let now: @Sendable () -> Date = { Date(timeIntervalSince1970: 1_700_000_000) }

    private func waitFor(_ condition: @escaping () -> Bool, timeoutMs: Int = 3000) async {
        var elapsed = 0
        while !condition() && elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
    }

    /// No plugin linked: the factory the app builds answers nil for every id.
    private static func unlinkedFactory() -> AppStore.BackendFactory {
        let registry = NucleicBackendRegistry.linked(log: HydrangeaDiscardingLogSink())
        return { session in registry.backend(session.backend) }
    }

    @Test func aNewChatOnAnUnlinkedBackendIsRefusedWithTheNotInstalledText() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let store = AppStore(
            database: try GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: Self.now), transcriptsDir: transcriptsDir,
            now: Self.now, backendFactory: Self.unlinkedFactory())
        let project = try #require(
            await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))

        do {
            _ = try await store.createSession(in: project, title: "no plugin", prompt: "go")
            Issue.record("a session on an unlinked backend must not be created")
        } catch let error as AgentPluginRegistryError {
            guard case .notInstalled(let id) = error else { return }
            #expect("\(error)" == "\(id.rawValue) is not installed on this host")
        }
        #expect(store.summaries.isEmpty)
    }

    @Test func aRestoredSessionOnAnUnlinkedBackendKeepsItsRowAndSurfacesTheText() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let worktrees = GitWorktreeManager(now: Self.now)

        // First launch, every plugin linked: an ordinary chat that finishes its turn.
        let sessionID: SessionID
        let backendID: BackendID
        do {
            let store = AppStore(
                database: try GRDBMetadataStore(path: dbPath), worktrees: worktrees,
                transcriptsDir: transcriptsDir, now: Self.now
            ) { _ in
                ScriptedBackend { e, _ in
                    e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                    e.emit(.runFinished(RunFinished(outcome: .completed)))
                }
            }
            let project = try #require(
                await store.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
            sessionID = try await store.createSession(in: project, title: "linked", prompt: "go")
            store.openSessionID = sessionID
            await store.awaitOpenSessionSettled()
            backendID = try #require(store.openSession?.backend)
        }

        // Second launch without the plugin: the row stays, and opening it surfaces the text.
        let store2 = AppStore(
            database: try GRDBMetadataStore(path: dbPath), worktrees: worktrees,
            transcriptsDir: transcriptsDir, now: Self.now, backendFactory: Self.unlinkedFactory())
        await store2.loadProjects()
        await store2.loadSessions()
        store2.openSessionID = sessionID
        await waitFor { store2.lastError != nil }
        #expect(store2.lastError == "\(backendID.rawValue) is not installed on this host")
        #expect(store2.lastErrorSessionID == sessionID)
        #expect(store2.summaries.contains { $0.id == sessionID })
        #expect(!store2.hasControllerForTesting(sessionID))
    }
}
