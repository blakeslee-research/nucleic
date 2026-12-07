import Foundation
import Testing
import HydrangeaCore
import HydrangeaRuntime
import HydrangeaTestSupport

@testable import NucleicCore

private let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)

private func makeController(
    backend: any AgentBackend,
    worktreeManager: (any WorktreeManaging)? = nil,
    project: Project? = nil,
    worktree: Worktree? = nil,
    effort: String? = nil,
    conversational: Bool = false,
    metadataStore: (any SessionMetadataStore)? = nil,
    // Supplying this marks the run as a machine-spawned Orchestra worker — it is the sole
    // discriminator `SessionController.isOrchestraWorker` reads.
    orchestraAskSupervisorHandler: OrchestraAskSupervisorHandler? = nil,
    mcpLaunchResolver: (any MCPLaunchResolving)? = nil,
    now: @escaping @Sendable () -> Date = { fixedNow }
) throws -> (controller: SessionController, transcriptURL: URL, cleanup: @Sendable () -> Void) {
    let dir = (NSTemporaryDirectory() as NSString)
        .appendingPathComponent("nucleic-sc-\(UUID().uuidString)")
    let url = URL(fileURLWithPath: (dir as NSString).appendingPathComponent("transcript.jsonl"))
    let sessionID = SessionID.generate()
    let header = SessionHeader(
        sessionID: sessionID, backend: .claudeCode,
        worktree: worktree?.path ?? "/tmp", createdAt: fixedNow)
    let writer = try TranscriptWriter(url: url, header: header)
    let session = Session(
        id: sessionID, projectID: project?.id ?? .generate(), backend: .claudeCode,
        title: "test session", status: .idle,
        worktreePath: worktree?.path, branch: worktree?.branch, baseSHA: worktree?.baseSHA,
        effort: effort, transcriptPath: url.path, createdAt: fixedNow, updatedAt: fixedNow)
    let controller = SessionController(
        session: session, backend: backend, transcript: writer,
        worktreeManager: worktreeManager, project: project, worktree: worktree,
        metadataStore: metadataStore, conversational: conversational,
        orchestraAskSupervisorHandler: orchestraAskSupervisorHandler,
        mcpLaunchResolver: mcpLaunchResolver, now: now)
    return (controller, url, { try? FileManager.default.removeItem(atPath: dir) })
}

/// Behaves like the GRDB-backed resolver under cancellation: a read from a cancelled task throws
/// `CancellationError` instead of returning the configuration.
private struct CancellationSensitiveMCPResolver: MCPLaunchResolving {
    func resolve(
        project: Project?, worktree: String?, sandboxed: Bool, environment: [String: String]
    ) async throws -> MCPLaunchResolution {
        try Task.checkCancellation()
        return MCPLaunchResolution(spec: .empty, warnings: ["resolved"])
    }
}

/// A clock that ticks one second forward per read, so a restamp of any date field is
/// observable as a value change (the default `fixedNow` clock would hide it).
private final class TickingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(start: Date) { current = start }
    func next() -> Date {
        lock.lock()
        defer { lock.unlock() }
        current = current.addingTimeInterval(1)
        return current
    }
}

/// A lock-guarded tally a `@Sendable` callback can bump and the test body can poll — enough to
/// observe a background-wait callback firing without inventing a continuation handshake.
private final class TestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
    func bump() {
        lock.lock()
        count += 1
        lock.unlock()
    }
    func waitForAtLeast(_ target: Int, timeoutMs: Int = 3000) async {
        var elapsed = 0
        while value < target, elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
    }
}

private func waitForLastSeq(
    _ controller: SessionController, _ seq: UInt64, timeoutMs: Int = 3000
) async {
    var elapsed = 0
    while await controller.snapshot.session.lastSeq < seq && elapsed < timeoutMs {
        try? await Task.sleep(for: .milliseconds(10))
        elapsed += 10
    }
}

/// A Project whose rootPath sits under the Nucleic Control base, so `isNucleicControlled`
/// is true. `isControlled` is pure path math (canonical-prefix), so no filesystem is needed.
private func controlledProject() -> Project {
    Project(
        name: "ctl",
        rootPath: (ProjectCloner.controlBase as NSString).appendingPathComponent("repo"),
        defaultBranch: "main")
}

/// A Project outside the control base — `isNucleicControlled` is false.
private func uncontrolledProject() -> Project {
    Project(name: "plain", rootPath: "/tmp/nucleic-test-plain-repo", defaultBranch: "main")
}

private func waitForStatus(
    _ controller: SessionController, _ status: SessionStatus, timeoutMs: Int = 3000
) async {
    var elapsed = 0
    while await controller.snapshot.session.status != status && elapsed < timeoutMs {
        try? await Task.sleep(for: .milliseconds(10))
        elapsed += 10
    }
}

private func simpleTurn(_ e: ScriptedBackend.Emitter) {
    e.emit(.sessionStarted(SessionStarted(
        backendSessionID: "be-123", model: "claude-opus-4-8", cwd: "/tmp", toolNames: ["Read"])))
    e.emit(.assistantText(TextChunk(messageID: "m1", text: "Hello.", isPartial: false)))
    e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
    e.emit(.runFinished(RunFinished(outcome: .completed)))
}

// `.isolatedContainerSettings`: several tests use `controlledProject()`, whose `effectiveSandbox`
// is always enabled — a `nucleic.container.serviceEnabled = true` leaked into the process-global
// defaults by a concurrent (or killed) run would flip `SessionController.isSandboxed` on, and
// `containerSpec()` would then seed a claude-home from the developer's real `~/.claude` and block
// forever on the login-Keychain ACL prompt when run headless. The trait pins every test to a
// fresh task-local defaults suite (service off), so these always exercise the host-run path.
@Suite("SessionController — single-writer pipeline", .isolatedContainerSettings)
struct SessionControllerTests {

    @Test func codexHomeSeedExcludesNativeSessionsAndRegenerableRuntime() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-codex-seed-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hostHome = root.appendingPathComponent("host", isDirectory: true)
        let writableHome = root.appendingPathComponent("session-home", isDirectory: true)
        let codex = hostHome.appendingPathComponent(".codex", isDirectory: true)
        let files = [
            "auth.json", "config.toml", "sessions/native/thread.jsonl", ".tmp/bundle",
            "tmp/download", "computer-use/Codex Computer Use.app/payload",
            "plugins/.remote-plugin-install-staging/plugin", "plugins/.plugin-appserver/codex",
            "plugins/installed/plugin.json",
        ]
        for relativePath in files {
            let url = codex.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(relativePath.utf8).write(to: url)
        }

        SessionController.seedAgentHome(
            hostDir: ".codex", skipping: SessionController.codexSeedExclusions,
            into: writableHome.path, hostHome: hostHome.path)

        let seeded = writableHome.appendingPathComponent(".codex", isDirectory: true)
        #expect(FileManager.default.fileExists(atPath: seeded.appendingPathComponent("auth.json").path))
        #expect(FileManager.default.fileExists(atPath: seeded.appendingPathComponent("config.toml").path))
        #expect(FileManager.default.fileExists(
            atPath: seeded.appendingPathComponent("plugins/installed/plugin.json").path))
        for relativePath in SessionController.codexSeedExclusions {
            #expect(!FileManager.default.fileExists(
                atPath: seeded.appendingPathComponent(relativePath).path))
        }
    }

    @Test func codexHomeRefillsArchiveOmittedPluginsIntoExistingHome() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-codex-refill-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hostHome = root.appendingPathComponent("host", isDirectory: true)
        let writableHome = root.appendingPathComponent("session-home", isDirectory: true)
        for relativePath in [".codex/config.toml", ".codex/plugins/installed/plugin.json",
                             ".codex/plugins/.plugin-appserver/codex", ".codex/skills/s/SKILL.md"] {
            let url = hostHome.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(relativePath.utf8).write(to: url)
        }
        // A rehydrated home: `.codex` exists (with session-edited config) but the archive
        // dropped `plugins`.
        let seeded = writableHome.appendingPathComponent(".codex", isDirectory: true)
        try FileManager.default.createDirectory(at: seeded, withIntermediateDirectories: true)
        try Data("session".utf8).write(to: seeded.appendingPathComponent("config.toml"))

        SessionController.seedAgentHome(
            hostDir: ".codex", skipping: SessionController.codexSeedExclusions,
            refillingMissing: ["plugins"], into: writableHome.path, hostHome: hostHome.path)

        #expect(FileManager.default.fileExists(
            atPath: seeded.appendingPathComponent("plugins/installed/plugin.json").path))
        #expect(!FileManager.default.fileExists(
            atPath: seeded.appendingPathComponent("plugins/.plugin-appserver").path))
        // Only the named entries are refilled; existing files are never overwritten.
        #expect(!FileManager.default.fileExists(atPath: seeded.appendingPathComponent("skills").path))
        #expect(try String(contentsOf: seeded.appendingPathComponent("config.toml"), encoding: .utf8)
                == "session")
    }

    /// A host `~/.claude` holding both user config and the per-process state it accumulates.
    private func makeHostClaudeHome(in root: URL) throws -> URL {
        let hostHome = root.appendingPathComponent("host", isDirectory: true)
        let claude = hostHome.appendingPathComponent(".claude", isDirectory: true)
        let files = [
            // Config the sandbox inherits.
            "settings.json", "settings.local.json", "CLAUDE.md", "keybindings.json",
            "agents/reviewer.md", "commands/ship.md", "output-styles/terse.md", "hooks/pre.sh",
            "skills/deploy/SKILL.md",
            "plugins/installed_plugins.json", "plugins/known_marketplaces.json",
            "plugins/marketplaces/official/marketplace.json", "plugins/cache/official/p/1.0/big.bin",
            // State it must never copy.
            "file-history/sess/abc@v1", "debug/latest", "logs/x.log", "paste-cache/p.txt",
            "session-env/s/env", "cache/changelog.md", "history.jsonl", "projects/cwd/t.jsonl",
            "todos/t.json", "statsig/s.json", "shell-snapshots/snap.sh", "ide/1.lock",
            ".credentials.json",
        ]
        for relativePath in files {
            let url = claude.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(relativePath.utf8).write(to: url)
        }
        // The settings files are seeded through the home scrub (E1, table EH2/EH3), which drops a
        // file that is not a JSON object: these two are real documents, with nothing to scrub.
        for name in ["settings.json", "settings.local.json"] {
            try Data(#"{"model":"opus"}"#.utf8).write(to: claude.appendingPathComponent(name))
        }
        return hostHome
    }

    @Test func claudeHomeSeedCopiesOnlyAllowlistedConfig() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-claude-seed-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hostHome = try makeHostClaudeHome(in: root)
        let claudeHome = root.appendingPathComponent("claude-home", isDirectory: true)
        try FileManager.default.createDirectory(at: claudeHome, withIntermediateDirectories: true)

        SessionController.seedClaudeHomeTemplate(
            into: claudeHome.path, external: [.skills, .plugins], hostHome: hostHome.path)

        let seeded = Set(try FileManager.default.contentsOfDirectory(atPath: claudeHome.path))
        #expect(seeded == [
            "settings.json", "settings.local.json", "CLAUDE.md", "keybindings.json", "agents",
            "commands", "output-styles", "hooks", "skills", "plugins",
        ])
        #expect(!seeded.contains("file-history"))
        // Plugin configuration only — the payload trees are shared read-only, never copied.
        #expect(Set(try FileManager.default.contentsOfDirectory(
            atPath: claudeHome.appendingPathComponent("plugins").path))
            == ["installed_plugins.json", "known_marketplaces.json"])
        #expect(try String(contentsOf: claudeHome.appendingPathComponent("agents/reviewer.md"),
                           encoding: .utf8) == "agents/reviewer.md")
        #expect(SessionController.hostClaudePluginsDirectory(hostHome: hostHome.path)
                == hostHome.appendingPathComponent(".claude/plugins").path)

        // External skills/plugins off: neither is seeded.
        let gated = root.appendingPathComponent("gated-home", isDirectory: true)
        try FileManager.default.createDirectory(at: gated, withIntermediateDirectories: true)
        SessionController.seedClaudeHomeTemplate(into: gated.path, external: [], hostHome: hostHome.path)
        let gatedEntries = Set(try FileManager.default.contentsOfDirectory(atPath: gated.path))
        #expect(!gatedEntries.contains("skills"))
        #expect(!gatedEntries.contains("plugins"))
        #expect(gatedEntries.contains("settings.json"))
    }

    @Test func claudeHomeSeedRefillsMissingEntriesWithoutOverwriting() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-claude-reseed-\(UUID().uuidString)", isDirectory: true)
        defer { removeScratchRoot(root) }
        let hostHome = try makeHostClaudeHome(in: root)
        let sessionDir = root.appendingPathComponent("11111111-2222-3333-4444-555555555555", isDirectory: true)
        let claudeHome = sessionDir.appendingPathComponent("claude-home", isDirectory: true)
        try FileManager.default.createDirectory(at: claudeHome, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: sessionDir.appendingPathComponent("transcript.jsonl"))
        SessionController.seedClaudeHomeTemplate(
            into: claudeHome.path, external: [.plugins], hostHome: hostHome.path)
        // Session-local edits and resume state accumulated during turns.
        try Data("session edit".utf8).write(to: claudeHome.appendingPathComponent("settings.json"))
        try FileManager.default.createDirectory(
            at: claudeHome.appendingPathComponent("projects/cwd"), withIntermediateDirectories: true)
        try Data("resume".utf8).write(to: claudeHome.appendingPathComponent("projects/cwd/t.jsonl"))
        // An older build seeded the whole template, including payloads the archive now drops.
        try FileManager.default.createDirectory(
            at: claudeHome.appendingPathComponent("plugins/cache/p"), withIntermediateDirectories: true)
        try Data("payload".utf8).write(to: claudeHome.appendingPathComponent("plugins/cache/p/x"))
        try FileManager.default.removeItem(at: claudeHome.appendingPathComponent("CLAUDE.md"))

        // Archive → hydrate → next turn's seed.
        try SessionStorageArchiver.compress(sessionDir: sessionDir)
        #expect(SessionStorageArchiver.ensureUnpacked(sessionDir: sessionDir))
        #expect(!FileManager.default.fileExists(
            atPath: claudeHome.appendingPathComponent("plugins/cache").path))
        SessionController.seedClaudeHomeTemplate(
            into: claudeHome.path, external: [.plugins], hostHome: hostHome.path)

        #expect(try String(contentsOf: claudeHome.appendingPathComponent("CLAUDE.md"), encoding: .utf8)
                == "CLAUDE.md")
        #expect(try String(contentsOf: claudeHome.appendingPathComponent("settings.json"), encoding: .utf8)
                == "session edit")
        #expect(try String(contentsOf: claudeHome.appendingPathComponent("projects/cwd/t.jsonl"),
                           encoding: .utf8) == "resume")
        #expect(FileManager.default.fileExists(
            atPath: claudeHome.appendingPathComponent("plugins/installed_plugins.json").path))
    }

    // MARK: Companion item E1, table EH2 to EH4: the settings files are seeded scrubbed

    @Test("EH2: seedClaudeHomeTemplate seeds the settings files already scrubbed; no copy in the home holds a key, and the host files are untouched")
    func claudeHomeSeedScrubsTheSettingsFiles() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-claude-seed-scrub-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hostHome = try makeHostClaudeHome(in: root)
        let hostClaude = hostHome.appendingPathComponent(".claude", isDirectory: true)
        let apiKey = "SENT-key-\(UUID().uuidString)"
        let endpoint = "SENT-endpoint-\(UUID().uuidString)"
        let settings: [String: Any] = [
            "model": "opus", "apiKeyHelper": "echo \(apiKey)",
            "env": ["ANTHROPIC_API_KEY": apiKey, "KEEP_ME": "1"],
        ]
        let local: [String: Any] = ["env": ["ANTHROPIC_BASE_URL": endpoint, "ANTHROPIC_CUSTOM_HEADERS": endpoint]]
        try JSONSerialization.data(withJSONObject: settings)
            .write(to: hostClaude.appendingPathComponent("settings.json"))
        try JSONSerialization.data(withJSONObject: local)
            .write(to: hostClaude.appendingPathComponent("settings.local.json"))
        let hostBytes = try Data(contentsOf: hostClaude.appendingPathComponent("settings.json"))
        let claudeHome = root.appendingPathComponent("claude-home", isDirectory: true)
        try FileManager.default.createDirectory(at: claudeHome, withIntermediateDirectories: true)

        SessionController.seedClaudeHomeTemplate(
            into: claudeHome.path, external: [], hostHome: hostHome.path, loginProxied: true)

        let seeded = try #require(try JSONSerialization.jsonObject(
            with: Data(contentsOf: claudeHome.appendingPathComponent("settings.json"))) as? [String: Any])
        #expect(seeded["apiKeyHelper"] == nil)
        #expect(seeded["model"] as? String == "opus")
        #expect((seeded["env"] as? [String: Any])?["ANTHROPIC_API_KEY"] == nil)
        #expect((seeded["env"] as? [String: Any])?["KEEP_ME"] as? String == "1")
        let seededLocal = try #require(try JSONSerialization.jsonObject(
            with: Data(contentsOf: claudeHome.appendingPathComponent("settings.local.json"))) as? [String: Any])
        #expect((seededLocal["env"] as? [String: Any])?.isEmpty == true)
        var leaked = false
        for name in ["settings.json", "settings.local.json"] {
            let data = try Data(contentsOf: claudeHome.appendingPathComponent(name))
            if data.range(of: Data(apiKey.utf8)) != nil || data.range(of: Data(endpoint.utf8)) != nil {
                leaked = true
            }
        }
        #expect(!leaked)
        #expect(try Data(contentsOf: hostClaude.appendingPathComponent("settings.json")) == hostBytes)
        // The rest of the allowlist is still copied as before.
        #expect(FileManager.default.fileExists(atPath: claudeHome.appendingPathComponent("CLAUDE.md").path))
    }

    @Test("EH3: a host settings file that is not a JSON object is not seeded, and the rest of the allowlist still is")
    func claudeHomeSeedDropsAnUnparseableSettingsFile() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-claude-seed-junk-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hostHome = try makeHostClaudeHome(in: root)
        try Data("not json".utf8).write(
            to: hostHome.appendingPathComponent(".claude/settings.json"))
        let claudeHome = root.appendingPathComponent("claude-home", isDirectory: true)
        try FileManager.default.createDirectory(at: claudeHome, withIntermediateDirectories: true)

        SessionController.seedClaudeHomeTemplate(
            into: claudeHome.path, external: [], hostHome: hostHome.path, loginProxied: true)

        #expect(!FileManager.default.fileExists(atPath: claudeHome.appendingPathComponent("settings.json").path))
        #expect(FileManager.default.fileExists(atPath: claudeHome.appendingPathComponent("settings.local.json").path))
        #expect(FileManager.default.fileExists(atPath: claudeHome.appendingPathComponent("CLAUDE.md").path))
    }

    #if !os(Windows)
    @Test("EH4: a host settings file that is a symlink (dotfiles) is seeded as a regular scrubbed file; the link's target is untouched")
    func claudeHomeSeedReadsThroughTheHostsOwnLink() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-claude-seed-link-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hostHome = try makeHostClaudeHome(in: root)
        let key = "SENT-key-\(UUID().uuidString)"
        let dotfiles = root.appendingPathComponent("dotfiles", isDirectory: true)
        try FileManager.default.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        let target = dotfiles.appendingPathComponent("settings.json")
        try JSONSerialization.data(withJSONObject: ["env": ["ANTHROPIC_API_KEY": key], "model": "opus"])
            .write(to: target)
        let targetBytes = try Data(contentsOf: target)
        let hostSettings = hostHome.appendingPathComponent(".claude/settings.json")
        try FileManager.default.removeItem(at: hostSettings)
        try FileManager.default.createSymbolicLink(atPath: hostSettings.path, withDestinationPath: target.path)
        let claudeHome = root.appendingPathComponent("claude-home", isDirectory: true)
        try FileManager.default.createDirectory(at: claudeHome, withIntermediateDirectories: true)

        SessionController.seedClaudeHomeTemplate(
            into: claudeHome.path, external: [], hostHome: hostHome.path, loginProxied: true)

        let seededURL = claudeHome.appendingPathComponent("settings.json")
        let type = try FileManager.default.attributesOfItem(atPath: seededURL.path)[.type] as? FileAttributeType
        #expect(type == .typeRegular)
        let data = try Data(contentsOf: seededURL)
        #expect(data.range(of: Data(key.utf8)) == nil)
        #expect(try Data(contentsOf: target) == targetBytes)
    }
    #endif

    @Test("Lever off: seedClaudeHomeTemplate copies the settings files exactly as before E1, keys, helper and endpoint included")
    func claudeHomeSeedLeverOffCopiesTheSettingsAsTheyAre() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-claude-seed-lever-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hostHome = try makeHostClaudeHome(in: root)
        let hostClaude = hostHome.appendingPathComponent(".claude", isDirectory: true)
        let raw = Data(#"{ "apiKeyHelper": "echo", "env": { "ANTHROPIC_BASE_URL": "https://corp.example" } }"#.utf8)
        for name in ["settings.json", "settings.local.json"] {
            try raw.write(to: hostClaude.appendingPathComponent(name))
        }
        let claudeHome = root.appendingPathComponent("claude-home", isDirectory: true)
        try FileManager.default.createDirectory(at: claudeHome, withIntermediateDirectories: true)

        let removed = SessionController.seedClaudeHomeTemplate(
            into: claudeHome.path, external: [], hostHome: hostHome.path, loginProxied: false)

        #expect(removed.isEmpty)
        for name in ["settings.json", "settings.local.json"] {
            #expect(try Data(contentsOf: claudeHome.appendingPathComponent(name)) == raw)
        }
    }

    @Test("Proxied: seedClaudeHomeTemplate returns the names it removed from the seeded settings, for the session notice")
    func claudeHomeSeedReturnsTheRemovedNames() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-claude-seed-names-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hostHome = try makeHostClaudeHome(in: root)
        let hostClaude = hostHome.appendingPathComponent(".claude", isDirectory: true)
        try JSONSerialization.data(withJSONObject: [
            "apiKeyHelper": "echo", "env": ["ANTHROPIC_BASE_URL": "https://corp.example", "KEEP": "1"],
        ]).write(to: hostClaude.appendingPathComponent("settings.json"))
        let claudeHome = root.appendingPathComponent("claude-home", isDirectory: true)
        try FileManager.default.createDirectory(at: claudeHome, withIntermediateDirectories: true)

        let removed = SessionController.seedClaudeHomeTemplate(
            into: claudeHome.path, external: [], hostHome: hostHome.path, loginProxied: true)

        #expect(removed == ["ANTHROPIC_BASE_URL", "apiKeyHelper"])
        let text = try #require(ClaudeSessionHomeScrub.noticeText(removing: removed))
        #expect(text.contains("ANTHROPIC_BASE_URL, apiKeyHelper"))
    }

    @Test("Lever off: ensureClaudeConfigFile seeds the config as before E1 (projects dropped, primaryApiKey kept)")
    func ensureClaudeConfigFileLeverOff() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-config-lever-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hostHome = root.appendingPathComponent("host", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        for directory in [hostHome, home] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let key = "SENT-primary-\(UUID().uuidString)"
        try JSONSerialization.data(withJSONObject: [
            "primaryApiKey": key, "projects": ["/x": ["history": ["p"]]], "numStartups": 2,
        ]).write(to: hostHome.appendingPathComponent(".claude.json"))

        SessionController.ensureClaudeConfigFile(
            into: home.path, hostHome: hostHome.path, loginProxied: false)

        let seeded = try #require(try JSONSerialization.jsonObject(
            with: Data(contentsOf: home.appendingPathComponent(".claude.json"))) as? [String: Any])
        #expect(seeded["projects"] == nil)
        #expect(seeded["primaryApiKey"] as? String == key)
        #expect(seeded["numStartups"] as? Int == 2)
    }

    // MARK: Companion item E1: the order of turn setup (fix 3)

    /// `containerSpec` is private and runs the container machinery, so the order of its calls is
    /// pinned on its source: the hook passthrough (which reads and rewrites the two settings files,
    /// links and all) comes before the scrub, and the scrub comes after `ensureClaudeConfigFile` and
    /// the seeding, so it is the last host-side step that touches those files before the CLI starts.
    @Test("Turn setup order: seeding, ensureClaudeConfigFile, the hook passthrough, then the scrub")
    func turnSetupScrubsAfterTheHookPassthrough() throws {
        var source = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { source.deleteLastPathComponent() }
        let file = source.appendingPathComponent("Sources/NucleicCore/SessionController.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        func index(of needle: String) throws -> String.Index {
            try #require(text.range(of: needle)?.lowerBound, "missing: \(needle)")
        }
        let seeding = try index(of: "homeScrubbedNames = Self.seedClaudeHomeTemplate(")
        let config = try index(of: "Self.ensureClaudeConfigFile(")
        let passthrough = try index(of: "AgentHookPassthrough.stripUserHooks(")
        let scrub = try index(of: "ClaudeSessionHomeScrub.scrubHome(\n                    verifiedHome")
        let check = try index(of: "ClaudeSessionHomeScrub.verifiedHome(")
        #expect(check < seeding)
        #expect(seeding < config)
        #expect(config < passthrough)
        #expect(passthrough < scrub)
        // And there is exactly one scrub call in turn setup.
        #expect(text.components(separatedBy: "ClaudeSessionHomeScrub.scrubHome(").count == 2)
    }

    /// The identity re-check (W1) runs directly before each host-side step that acts under the
    /// home. `containerSpec` is private and synchronous, so the placement is pinned on its source:
    /// each call is immediately preceded by its own `refuseChangedHome(before:)`, and the calls that
    /// do several things (the config seed, the hook passthrough) are handed a confirm closure that
    /// re-checks and refuses the turn. The full sequence of re-check sites is pinned in order.
    @Test("Turn setup re-checks the home directly before each host-side call, in a pinned order; the config seed and the hook passthrough are handed a confirm; a refusal is read in one place")
    func turnSetupRechecksTheHomeBeforeEachStep() throws {
        var source = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { source.deleteLastPathComponent() }
        let file = source.appendingPathComponent("Sources/NucleicCore/SessionController.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        let lines = text.components(separatedBy: "\n")
        func trimmed(_ index: Int) -> String { lines[index].trimmingCharacters(in: .whitespaces) }
        func indexes(containing needle: String) -> [Int] {
            lines.indices.filter { !trimmed($0).hasPrefix("//") && lines[$0].contains(needle) }
        }
        func recheck(_ step: String) -> String { "if refuseChangedHome(before: \(step)) { return nil }" }

        // The call right after its re-check, nothing between them: the SSH config, the Codex and
        // Grok login removals and copies (S-a).
        for (step, call) in [
            (".sshConfig", "CloudflaredSSH.writeUserSSHConfig("),
            (".agentLogin", "AgentHomeLogin.removeLogin(.codex, inHome: writableHost, sessionTag: session.id.short)"),
            (".agentLogin", "AgentHomeLogin.removeLogin(.grok, inHome: writableHost, sessionTag: session.id.short)"),
        ] {
            let calls = indexes(containing: call)
            #expect(calls.count == 1, "expected exactly one: \(call)")
            for index in calls {
                #expect(index > 0 && trimmed(index - 1) == recheck(step),
                        "\(call) is not directly preceded by its re-check")
            }
        }
        // The Codex and Grok copies are multi-line calls: their first line is the one to look above.
        for firstLine in ["AgentHomeLogin.pushCodexLogin(", "AgentHomeLogin.pushGrokLogin("] {
            let copies = lines.indices.filter { trimmed($0) == firstLine }
            #expect(copies.count == 1, "expected exactly one: \(firstLine)")
            for index in copies {
                #expect(index > 0 && trimmed(index - 1) == recheck(".agentLogin"),
                        "\(firstLine) is not directly preceded by its re-check")
            }
        }
        // The Git credential provisioning is the argument of `env.merge(`, which follows the re-check.
        let provisioning = indexes(containing: "GitHubCredentialProvisioner.provision(")
        #expect(provisioning.count == 1)
        for index in provisioning {
            #expect(index > 1 && trimmed(index - 1) == "env.merge("
                    && trimmed(index - 2) == recheck(".gitCredentials"))
        }
        // Each ACP directory is re-checked at the top of its iteration.
        let acpLoops = indexes(containing: "for dir in agent.containerHomeDirs {")
        #expect(acpLoops.count == 1)
        for index in acpLoops {
            #expect(index + 1 < lines.count && trimmed(index + 1) == recheck(".agentSeeding"))
        }

        // The config seed and the hook passthrough are handed a confirm that re-checks with their
        // step, and their result is read (a false answer refuses the turn).
        for (call, step, count) in [
            ("Self.ensureClaudeConfigFile(", ".configSeed", 1),
            ("AgentHookPassthrough.stripUserHooks(", ".hookPassthrough", 2),
        ] {
            let calls = indexes(containing: call)
            #expect(calls.count == count, "expected \(count) of: \(call)")
            for index in calls {
                let window = lines[index...min(index + 4, lines.count - 1)].joined(separator: "\n")
                #expect(window.contains("confirm: { !refuseChangedHome(before: \(step)) }"),
                        "\(call) is not handed its confirm")
                #expect(window.contains("{ return nil }"), "\(call) result is not read")
            }
        }

        // Every re-check site of turn setup, in source order, with the step it guards.
        let steps: [String] = lines.indices.compactMap { index in
            guard !trimmed(index).hasPrefix("//"),
                  let range = lines[index].range(of: "refuseChangedHome(before: .")
            else { return nil }
            let rest = lines[index][range.upperBound...]
            return rest.firstIndex(of: ")").map { String(rest[..<$0]) }
        }
        // The fifth `agentLogin` is Antigravity's token link to the per-Mac sign-in store.
        #expect(steps == [
            "seeding", "configSeed", "agentLogin", "agentLogin", "agentLogin", "agentLogin",
            "agentLogin", "agentSeeding", "hookPassthrough", "hookPassthrough", "sshConfig",
            "gitCredentials",
        ])
        // …and the link is made directly after its re-check.
        let antigravityLink = indexes(containing: "AntigravitySessionLink.link(")
        #expect(antigravityLink.count == 1)
        for index in antigravityLink {
            #expect(index > 0 && trimmed(index - 1) == recheck(".agentLogin"))
        }

        // The seeding's re-check follows the check that verified the home.
        let recheckSeeding = try #require(indexes(containing: recheck(".seeding")).first)
        let seeding = try #require(indexes(containing: "homeScrubbedNames = Self.seedClaudeHomeTemplate(").first)
        let verified = try #require(indexes(containing: "ClaudeSessionHomeScrub.verifiedHome(").first)
        #expect(verified < recheckSeeding)
        #expect(recheckSeeding < seeding)

        // The scrub: the call is `try`, inside a do whose catch refuses the turn.
        let scrub = try #require(indexes(containing: "try ClaudeSessionHomeScrub.scrubHome(").first)
        #expect(lines[(scrub - 3)...(scrub + 8)].contains { $0.contains("sessionHomeRefusalForTurn = SessionHomeRefusal(") })
        // The SSH config and the Git credentials are written after the scrub.
        let sshRecheck = try #require(indexes(containing: recheck(".sshConfig")).first)
        #expect(scrub < sshRecheck)

        // One place decides `.refused` from the stored refusal.
        #expect(indexes(containing: "sessionHomeRefusalForTurn != nil").count == 1)
    }

    #if !os(Windows)
    @Test("Turn setup order, behaviour: a settings link to the host's file is skipped by the passthrough (never read through) and the scrub that follows replaces it with a scrubbed copy")
    func theScrubFollowingThePassthroughRemovesWhatItCarriedIn() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-order-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let hostHome = root.appendingPathComponent("host", isDirectory: true)
        let hostClaude = hostHome.appendingPathComponent(".claude", isDirectory: true)
        let sessionDirectory = root.appendingPathComponent("sessions/s1", isDirectory: true)
        let home = sessionDirectory.appendingPathComponent("claude-home", isDirectory: true)
        for directory in [hostClaude, home] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let verified = try ClaudeSessionHomeScrub.verifiedHome(
            transcriptPath: sessionDirectory.appendingPathComponent("transcript.jsonl").path,
            sessionTag: "abcd1234", log: HydrangeaDiscardingLogSink()
        ).get()
        let key = "SENT-host-\(UUID().uuidString)"
        let hostSettings = hostClaude.appendingPathComponent("settings.json")
        try JSONSerialization.data(withJSONObject: [
            "model": "opus", "hooks": ["Stop": []],
            "env": ["ANTHROPIC_API_KEY": key], "apiKeyHelper": "echo",
        ]).write(to: hostSettings)
        // The swap: the home's settings name is a link to the host's own file.
        let link = home.appendingPathComponent("settings.json")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: hostSettings.path)

        // The passthrough step, then the scrub, in the order turn setup now runs them.
        AgentHookPassthrough.stripUserHooks(fromSessionHome: home.path, agent: .claude)
        try ClaudeSessionHomeScrub.scrubHome(
            verified, sessionTag: "abcd1234", hostHome: hostHome.path,
            log: HydrangeaDiscardingLogSink())

        let data = try Data(contentsOf: link)
        #expect(data.range(of: Data(key.utf8)) == nil)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["apiKeyHelper"] == nil)
        // The passthrough no longer reads through a link (S-b): it skipped the planted link, the
        // host's own file was untouched, and the scrub replaced the link by a scrubbed copy, which
        // still carries `hooks` this turn; the next turn's passthrough strips them from the
        // now regular file.
        #expect(object["hooks"] != nil)
        #expect(object["model"] as? String == "opus")
        let type = try FileManager.default.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType
        #expect(type == .typeRegular)
        AgentHookPassthrough.stripUserHooks(fromSessionHome: home.path, agent: .claude)
        let next = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: link)) as? [String: Any])
        #expect(next["hooks"] == nil && next["model"] as? String == "opus")
        #expect(try Data(contentsOf: hostSettings).range(of: Data(key.utf8)) != nil)
    }
    #endif

    // MARK: Companion item E1: a refused session home is never a host run

    /// What the refused-home tests run on: a controller for a Nucleic Control project (a shared
    /// container, so the home is checked) whose `claude-home` is a regular file (a link at that
    /// name is replaced by a fresh directory and the turn goes on, so it is not a refusal; a file
    /// is).
    private struct RefusedHomeRig {
        let controller: SessionController
        let transcript: URL
        let planted: Data
        let cleanup: @Sendable () -> Void
        var home: URL {
            transcript.deletingLastPathComponent().appendingPathComponent("claude-home")
        }

        /// The planted file is still there, byte for byte, and nothing replaced it.
        func untouched() throws -> Bool {
            (try? Data(contentsOf: home)) == planted
        }
    }

    private func refusedHomeRig(
        backend: any AgentBackend, backendSessionID: String?, conversational: Bool = false
    ) throws -> RefusedHomeRig {
        // The container service on (on a host that has one): the refusal precedes the seeding, so
        // nothing of the developer's real `~/.claude` is read.
        ContainerServiceSettings.defaults.removeObject(
            forKey: ContainerServiceSettings.serviceDisabledForTestingKey)
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-refused-\(UUID().uuidString)")
        let url = URL(fileURLWithPath: (dir as NSString).appendingPathComponent("transcript.jsonl"))
        let project = controlledProject()
        let sessionID = SessionID.generate()
        let writer = try TranscriptWriter(
            url: url,
            header: SessionHeader(
                sessionID: sessionID, backend: .claudeCode, worktree: "/tmp", createdAt: fixedNow))
        let session = Session(
            id: sessionID, projectID: project.id, backend: .claudeCode,
            backendSessionID: backendSessionID, title: "refused home", status: .idle,
            transcriptPath: url.path, createdAt: fixedNow, updatedAt: fixedNow)
        let controller = SessionController(
            session: session, backend: backend, transcript: writer, project: project,
            conversational: conversational, now: { fixedNow })
        let planted = Data("SENT-planted-\(UUID().uuidString)".utf8)
        try planted.write(to: URL(fileURLWithPath: (dir as NSString).appendingPathComponent("claude-home")))
        return RefusedHomeRig(
            controller: controller, transcript: url, planted: planted,
            cleanup: { try? FileManager.default.removeItem(atPath: dir) })
    }

    private func transcriptErrors(_ url: URL) -> [String] {
        ((try? TranscriptReader(url: url).read().events) ?? []).compactMap { event in
            if case .error(let error) = event.kind { error.message } else { nil }
        }
    }

    /// Waits (bounded) for the refusal's error event to reach the transcript.
    private func awaitRefusalError(_ url: URL) async -> Bool {
        for _ in 0..<1_000 {
            if transcriptErrors(url).contains(where: { $0.contains("home is not a directory of this user") }) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    #if !os(Linux) && !os(Windows)
    @Test("A refused session home: start never reaches the backend, and the turn ends with the refusal")
    func startAfterARefusedHomeNeverReachesTheBackend() async throws {
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        let rig = try refusedHomeRig(backend: backend, backendSessionID: nil)
        defer { rig.cleanup() }
        await rig.controller.start(prompt: AgentInput(text: "hi"))
        #expect(await awaitRefusalError(rig.transcript))
        #expect(backend.lastRun == nil)
        #expect(backend.lastResume == nil)
        #expect(try rig.untouched())
    }

    @Test("A refused session home: resume never reaches the backend, and the turn ends with the refusal")
    func resumeAfterARefusedHomeNeverReachesTheBackend() async throws {
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        let rig = try refusedHomeRig(backend: backend, backendSessionID: "native-1")
        defer { rig.cleanup() }
        await rig.controller.resume()
        #expect(await awaitRefusalError(rig.transcript))
        #expect(backend.lastRun == nil)
        #expect(backend.lastResume == nil)
        #expect(try rig.untouched())
    }

    @Test("A refused session home: a conversational turn, fresh or resumed, never reaches the backend",
          arguments: [nil, "native-1"] as [String?])
    func aConversationalTurnAfterARefusedHomeNeverReachesTheBackend(
        backendSessionID: String?
    ) async throws {
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        let rig = try refusedHomeRig(
            backend: backend, backendSessionID: backendSessionID, conversational: true)
        defer { rig.cleanup() }
        try await rig.controller.sendInput(AgentInput(text: "hi"))
        #expect(await awaitRefusalError(rig.transcript))
        #expect(backend.lastRun == nil)
        #expect(backend.lastResume == nil)
        #expect(try rig.untouched())
    }

    @Test("A refused session home: a step handoff is refused before the backend, like a refused checkpoint")
    func aHandoffAfterARefusedHomeNeverReachesTheBackend() async throws {
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        // Conversational, as the sessions a handoff moves are: a refused continuation leaves the
        // session waiting for the user.
        let rig = try refusedHomeRig(
            backend: backend, backendSessionID: "native-1", conversational: true)
        defer { rig.cleanup() }
        let refusal = try #require(
            await rig.controller.resumeAfterHandoff(at: StepRecordingBackend.checkpoint))
        #expect(SessionController.refusesCheckpoint(refusal))
        let text = String(describing: refusal)
        #expect(text.contains("home is not a directory of this user"))
        let tag = await rig.controller.snapshot.session.id.short
        #expect(text.contains(tag))
        #expect(!text.contains("Claude folder"))
        #expect(!text.contains(rig.home.path))
        #expect(backend.lastRun == nil)
        #expect(backend.lastResume == nil)
        await waitForStatus(rig.controller, .awaitingInput)
        #expect(await rig.controller.snapshot.session.status == .awaitingInput)
        // Not an errored turn: the session waits for the user.
        #expect(transcriptErrors(rig.transcript).isEmpty)
        #expect(try rig.untouched())
    }

    @Test("A refused session home: a prewarm yields no spec, so no claude starts on the host")
    func aPrewarmAfterARefusedHomeYieldsNoSpec() async throws {
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        let rig = try refusedHomeRig(backend: backend, backendSessionID: "native-1")
        defer { rig.cleanup() }
        let spec = await rig.controller.preparedPrewarmRunSpec()
        #expect(spec == nil)
        #expect(backend.lastRun == nil)
        #expect(backend.lastResume == nil)
        #expect(try rig.untouched())
    }
    #endif

    @Test("A host session, one that has no container, still prewarms and runs on the host")
    func aHostSessionStillPrewarmsAndRunsOnTheHost() async throws {
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        let (controller, _, cleanup) = try makeController(
            backend: backend, project: uncontrolledProject())
        defer { cleanup() }
        let spec = try #require(await controller.preparedPrewarmRunSpec())
        #expect(spec.container == nil)
        // `start` hands the run to the backend before it returns.
        await controller.start(prompt: AgentInput(text: "hi"))
        let run = try #require(backend.lastRun)
        #expect(run.container == nil)
    }

    private func handoverTarget() -> ContextSwitchTarget {
        ContextSwitchTarget(
            fromPurpose: .backendImpl,
            level: .deep,
            backend: .codex,
            resolution: IntelligenceRouter.Resolution(
                model: "gpt-6.1-sol", effort: "xhigh",
                purpose: .frontendImpl, level: .deep,
                reason: "Frontend implementation · Deep"))
    }

    @Test func assignsCanonicalSeqAndReachesFinished() async throws {
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        let (controller, _, cleanup) = try makeController(backend: backend)
        defer { cleanup() }

        let stream = await controller.subscribe()
        let collected = Task { () -> [AgentEvent] in
            var events: [AgentEvent] = []
            for await event in stream { events.append(event) }
            return events
        }
        await controller.start(prompt: AgentInput(text: "hi"))
        let events = await collected.value

        // seq 1 is the injected user turn; then the 4 scripted events.
        #expect(events.map(\.seq) == [1, 2, 3, 4, 5])
        #expect(events.first.map { if case .userText(let c) = $0.kind { c.text == "hi" } else { false } } == true)
        let snap = await controller.snapshot
        #expect(snap.session.status == .finished)
        #expect(snap.session.lastSeq == 5)
        #expect(snap.session.backendSessionID == "be-123")
        #expect(snap.session.model == "claude-opus-4-8")
        #expect(snap.pendingApprovals.isEmpty)
    }

    /// A turn started from a cancelled task must still be prepared in full. The common caller is a
    /// `nucleic_monitor` pump: claiming the ended watch cancels the pump task, which then delivers
    /// the closing notice as a new turn. Before turn preparation was detached from the caller, the
    /// MCP resolve threw and the transcript read "MCP configuration could not be resolved:
    /// CancellationError()" while the turn ran without the user's MCP servers.
    @Test func turnPreparationIgnoresCallerCancellation() async throws {
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        let (controller, _, cleanup) = try makeController(
            backend: backend, mcpLaunchResolver: CancellationSensitiveMCPResolver())
        defer { cleanup() }

        let stream = await controller.subscribe()
        let collected = Task { () -> [AgentEvent] in
            var events: [AgentEvent] = []
            for await event in stream { events.append(event) }
            return events
        }
        let caller = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await controller.start(prompt: AgentInput(text: "hi"))
        }
        await caller.value
        let notes = await collected.value.compactMap { event -> String? in
            if case .note(let note) = event.kind { note.text } else { nil }
        }

        #expect(notes.contains("MCP: resolved"))
        #expect(!notes.contains { $0.hasPrefix("MCP configuration could not be resolved") })
    }

    /// Subscribing after a one-shot run has already ended must hand back a stream that
    /// *finishes*, not one that parks forever. `finishSubscribers()` closes the fan-out at the
    /// end of a one-shot run and nothing reopens it until the next run, so a stream created
    /// after that point can never yield an event and — before this — could never terminate
    /// either: `for await` on it simply never came back. That is how a lost subscribe race in
    /// `AppStore.observe` left a UI projector wedged, and `swift test` with it, for nine hours.
    /// The time limit is the backstop: a regression here hangs rather than fails.
    @Test(.timeLimit(.minutes(1))) func subscribingAfterTheRunEndedGetsAFinishedStream() async throws {
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        let (controller, _, cleanup) = try makeController(backend: backend)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "hi"))
        await controller.join()
        #expect(await controller.snapshot.session.status == .finished)

        // The late subscriber sees no events (it missed them all) but the loop still ends.
        var late: [AgentEvent] = []
        for await event in await controller.subscribe() { late.append(event) }
        #expect(late.isEmpty)
    }

    /// Streaming deltas advance `lastSeq` without restamping `updatedAt` (plan item 3):
    /// the sidebar, Recents, and dashboard key off `updatedAt`, so a token burst must not
    /// rewrite the session record every event — only real activity (here, the turn
    /// boundary) restamps it.
    @Test func streamingDeltasDoNotRestampUpdatedAt() async throws {
        let clock = TickingClock(start: fixedNow)
        let (gate, advance) = AsyncStream.makeStream(of: Void.self)
        let backend = ScriptedBackend { e, _ in
            var resume = gate.makeAsyncIterator()
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "be-1", model: "m", cwd: "/tmp", toolNames: [])))
            e.emit(.assistantText(TextChunk(messageID: "m1", text: "a", isPartial: true)))
            _ = await resume.next()
            e.emit(.assistantText(TextChunk(messageID: "m1", text: "b", isPartial: true)))
            e.emit(.assistantText(TextChunk(messageID: "m1", text: "c", isPartial: true)))
            _ = await resume.next()
            e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            e.emit(.runFinished(RunFinished(outcome: .completed)))
        }
        let (controller, _, cleanup) = try makeController(backend: backend, now: { clock.next() })
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "hi"))
        // seq 1 is the injected user turn, 2 sessionStarted, 3 the first delta.
        await waitForLastSeq(controller, 3)
        let afterFirstDelta = await controller.snapshot.session.updatedAt

        advance.yield()
        await waitForLastSeq(controller, 5)
        let midStream = await controller.snapshot.session
        #expect(midStream.lastSeq == 5)
        #expect(midStream.updatedAt == afterFirstDelta)

        advance.yield()
        await controller.join()
        #expect(await controller.snapshot.session.updatedAt > afterFirstDelta)
    }

    @Test func legacyHostRunReceivesNoNucleicPlatformSurface() async throws {
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        let (controller, _, cleanup) = try makeController(
            backend: backend, project: uncontrolledProject())
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "hi"))
        await controller.join()

        let run = backend.lastRun
        #expect(run?.allowHostExec == false)
        #expect(run?.allowMacVMExec == false)
        #expect(run?.allowMacVMComputer == false)
        #expect(run?.allowLinuxVMExec == false)
        #expect(run?.allowLinuxVMComputer == false)
        #expect(run?.allowAgentContainers == false)
        #expect(run?.appendSystemPrompt == nil)
    }

    @Test func orchestraConsentIsGatedOnNucleicControl() async throws {
        // Run one Orchestra turn against `project` and report the effort, appended prompt, and
        // whether the controller flagged the run Orchestra-active (which pre-allows the
        // subagent-spawn tools) to the backend.
        func orchestraRun(on project: Project) async throws
            -> (effort: String?, prompt: String?, orchestraActive: Bool)
        {
            let backend = ScriptedBackend { e, _ in simpleTurn(e) }
            let (controller, _, cleanup) = try makeController(
                backend: backend, project: project, effort: OrchestrationMode.effortSentinel)
            defer { cleanup() }
            await controller.start(prompt: AgentInput(text: "hi"))
            await controller.join()
            return (backend.lastRun?.effort, backend.lastRun?.appendSystemPrompt,
                    backend.lastRun?.orchestraActive ?? false)
        }

        // Control project → Orchestra honored: the sentinel resolves to xhigh, the standing-consent
        // text rides along on the appended system prompt, and the run is flagged Orchestra-active so
        // the backend pre-allows the subagent-spawn tools (no approval prompt on every spawn).
        let onControl = try await orchestraRun(on: controlledProject())
        #expect(onControl.effort == "xhigh")
        #expect(onControl.prompt?.lowercased().contains("standing consent") == true)
        #expect(onControl.orchestraActive)

        // Non-control project → consent withheld. The effort still resolves to xhigh (a valid
        // level), but neither the fan-out grant nor the Orchestra-active pre-allow flag may reach a
        // project that isn't Nucleic Control.
        let offControl = try await orchestraRun(on: uncontrolledProject())
        #expect(offControl.effort == "xhigh")
        #expect(offControl.prompt?.lowercased().contains("standing consent") != true)
        #expect(!offControl.orchestraActive)
    }

    @Test func nvrsionGuidanceRidesOnlyOnTrunkSessions() async throws {
        // Report the system prompt the controller appends for a run on `project` with `worktree`.
        func appendedPrompt(project: Project, worktree: Worktree?) async throws -> String? {
            let backend = ScriptedBackend { e, _ in simpleTurn(e) }
            let (controller, _, cleanup) = try makeController(
                backend: backend, project: project, worktree: worktree)
            defer { cleanup() }
            await controller.start(prompt: AgentInput(text: "hi"))
            await controller.join()
            return backend.lastRun?.appendSystemPrompt
        }

        let project = controlledProject()

        // An nvrsion chat's working dir IS the shared trunk (path == resolvedTrunkPath), so the
        // version-control guidance rides along — and names the project's own base branch.
        let trunk = Worktree(
            sessionID: .generate(), path: project.resolvedTrunkPath,
            branch: "nucleic/trunk", baseSHA: "", createdAt: fixedNow)
        let onTrunk = try await appendedPrompt(project: project, worktree: trunk)
        #expect(onTrunk?.contains("uses nvrsion") == true)
        #expect(onTrunk?.contains("Integrate trunk → main") == true)

        // A worktree chat in the same project edits a private worktree, not the trunk → the ordinary
        // git model holds, so the nvrsion guidance must NOT be injected (it'd be actively wrong).
        let wt = Worktree(
            sessionID: .generate(), path: "/tmp/nucleic-test-private-worktree",
            branch: "feature", baseSHA: "", createdAt: fixedNow)
        let offTrunk = try await appendedPrompt(project: project, worktree: wt)
        #expect(offTrunk?.contains("uses nvrsion") != true)
    }

    /// Orchestra is entered under Control and then holds: its workers, worktree and write scopes
    /// were granted for a fan-out, and its model is the supervisor configured in Settings rather
    /// than a per-chat pick. So the mode can't be dropped and the model can't be moved — the gate
    /// lives here, at the one chokepoint every surface (rail, menus, `/override:`, a phone, a peer
    /// Mac) writes through.
    @Test func orchestraIsEnteredUnderControlAndThenLocked() async throws {
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }

        let (controller, _, cleanup) = try makeController(
            backend: backend, project: controlledProject(), effort: "high")
        defer { cleanup() }
        await controller.enterOrchestra(model: "fable-5", effortSentinel: "orchestra:max")
        #expect(await controller.snapshot.session.model == "fable-5")
        #expect(await controller.snapshot.session.effort == "orchestra:max")

        // Neither half moves afterwards: an ordinary effort is ignored, and so is a model pick.
        await controller.setEffort("high")
        await controller.setModel("opus")
        #expect(await controller.snapshot.session.effort == "orchestra:max")
        #expect(await controller.snapshot.session.model == "fable-5")

        // Off-control, the mode is withheld entirely — `enterOrchestra` and the raw sentinel alike
        // leave the chat exactly as it was, and its model stays freely settable.
        let (offCtl, _, cleanOff) = try makeController(
            backend: backend, project: uncontrolledProject(), effort: "high")
        defer { cleanOff() }
        await offCtl.enterOrchestra(model: "fable-5", effortSentinel: "orchestra:max")
        await offCtl.setEffort(OrchestrationMode.effortSentinel)
        #expect(await offCtl.snapshot.session.effort == "high")
        #expect(await offCtl.snapshot.session.model == nil)
        await offCtl.setModel("opus")
        #expect(await offCtl.snapshot.session.model == "opus")
    }

    @Test func ordinaryEffortStaysFreelyChangeable() async throws {
        // Ordinary levels switch in both directions, and a session born with a stray Orchestra
        // effort on a non-Control project (where it never took effect) can still leave it.
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }

        let (onCtl, _, cleanCtl) = try makeController(backend: backend, project: controlledProject())
        defer { cleanCtl() }
        await onCtl.setEffort("high")
        await onCtl.setEffort("low")
        #expect(await onCtl.snapshot.session.effort == "low")

        let (offCtl, _, cleanOff) = try makeController(
            backend: backend, project: uncontrolledProject(),
            effort: OrchestrationMode.effortSentinel)
        defer { cleanOff() }
        await offCtl.setEffort("high")  // not active here, so not latched
        #expect(await offCtl.snapshot.session.effort == "high")
    }

    @Test func routingNoteRecordsAndClears() async throws {
        // The Intelligence router's provenance rides three optional session fields, set and
        // cleared through the one controller chokepoint. Pure transparency — it must never
        // touch the run's model/effort.
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        let (controller, _, cleanup) = try makeController(
            backend: backend, project: uncontrolledProject(), effort: "high")
        defer { cleanup() }

        let note = RoutingNote(
            purpose: .backendImpl, level: .deep, reason: "Backend implementation · Deep")
        await controller.setRoutingNote(note)
        var session = await controller.snapshot.session
        #expect(session.routedPurpose == PromptPurpose.backendImpl.rawValue)
        #expect(session.routedLevel == IntelligenceLevel.deep.rawValue)
        #expect(session.routedReason == "Backend implementation · Deep")
        #expect(session.effort == "high")  // untouched — the note is metadata only

        // A manual pick clears it (the UI's "suspend routing for this chat" path).
        await controller.setRoutingNote(nil)
        session = await controller.snapshot.session
        #expect(session.routedPurpose == nil)
        #expect(session.routedLevel == nil)
        #expect(session.routedReason == nil)
    }

    @Test func routedPromptCapturesImmutableDecisionInTranscript() async throws {
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        let (controller, _, cleanup) = try makeController(
            backend: backend, effort: "high", conversational: true)
        defer { cleanup() }

        await controller.setModel("gpt-6.1-sol")
        await controller.setRoutingNote(RoutingNote(
            purpose: .debugging, level: .deep,
            reason: "Debugging · Deep — strongest diagnosis route. Classified by: purpose-debugging score 0.9"))
        await controller.start(prompt: AgentInput(text: "Why does this crash?"))
        await controller.join()

        let events = await controller.transcriptSoFar()
        guard let first = events.first, case .userText(let chunk) = first.kind else {
            Issue.record("expected injected user transcript event")
            return
        }
        #expect(chunk.routing == PromptRoutingDecision(
            purpose: PromptPurpose.debugging.rawValue,
            level: IntelligenceLevel.deep.rawValue,
            model: "gpt-6.1-sol",
            effort: "high",
            reason: "Debugging · Deep — strongest diagnosis route. Classified by: purpose-debugging score 0.9"))

        // Routing/classification happens at chat creation. The session keeps that metadata to
        // explain its fixed backend, but a follow-up prompt must not claim it was classified.
        try await controller.sendInput(AgentInput(text: "Does the same fix cover retries?"))
        await controller.join()
        let userChunks = await controller.transcriptSoFar().compactMap { event -> TextChunk? in
            if case .userText(let chunk) = event.kind { return chunk }
            return nil
        }
        #expect(userChunks.count == 2)
        #expect(userChunks[0].routing != nil)
        #expect(userChunks[1].routing == nil)

        // Later session changes cannot alter the already-persisted event's explanation.
        await controller.setModel("claude-haiku-4-5")
        await controller.setRoutingNote(nil)
        let persistedEvents = await controller.transcriptSoFar()
        guard let firstPersisted = persistedEvents.first,
              case .userText(let persisted) = firstPersisted.kind
        else {
            Issue.record("expected persisted user transcript event")
            return
        }
        #expect(persisted.routing?.model == "gpt-6.1-sol")
        #expect(persisted.routing?.purpose == PromptPurpose.debugging.rawValue)
    }

    @Test func persistsCanonicalTranscriptJSONL() async throws {
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        let (controller, url, cleanup) = try makeController(backend: backend)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "hi"))
        await controller.join()
        await controller.shutdown()

        let (header, events) = try TranscriptReader(url: url).read()
        #expect(header.backend == .claudeCode)
        #expect(events.map(\.seq) == [1, 2, 3, 4, 5])  // injected userText + 4 scripted
        #expect(events.last.map { if case .runFinished = $0.kind { true } else { false } } == true)
    }

    @Test func approvalRoundTripDrivesStatus() async throws {
        let backend = ScriptedBackend { e, approvals in
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "be-1", model: "m", cwd: "/tmp", toolNames: [])))
            let req = ApprovalRequest(
                id: .generate(), sessionID: e.sessionID, toolCallID: "t1", toolName: "Write",
                input: .object(["path": .string("a.txt")]), title: "Write a.txt", risk: .write,
                createdAt: fixedNow)
            e.emit(.approvalRequested(req))
            let resolved = await approvals.waitForDecision(req)
            e.emit(.approvalResolved(resolved))
            if case .allow = resolved.decision {
                e.emit(.toolResult(ToolResult(toolCallID: "t1", content: .string("ok"), isError: false)))
            }
            e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            e.emit(.runFinished(RunFinished(outcome: .completed)))
        }
        let (controller, _, cleanup) = try makeController(backend: backend)
        defer { cleanup() }

        let statusAtApproval = LockedBox<SessionStatus?>(nil)
        let stream = await controller.subscribe()
        let collected = Task { () -> [AgentEvent] in
            var events: [AgentEvent] = []
            for await event in stream {
                events.append(event)
                if case .approvalRequested(let req) = event.kind {
                    statusAtApproval.set(await controller.snapshot.session.status)
                    try? await controller.respondToApproval(req.id, .allow(), by: "test-ui")
                }
            }
            return events
        }
        await controller.start(prompt: AgentInput(text: "edit"))
        let events = await collected.value

        #expect(statusAtApproval.get() == .awaitingApproval)
        #expect(events.contains { if case .approvalResolved = $0.kind { true } else { false } })
        #expect(events.contains { if case .toolResult = $0.kind { true } else { false } })
        let snap = await controller.snapshot
        #expect(snap.session.status == .finished)
        #expect(snap.pendingApprovals.isEmpty)
    }

    @Test func orphanedApprovalResolvedWhenRunEndsWithoutAnswer() async throws {
        // Models the Mac sleeping mid-approval (or any transport drop): the agent's
        // `approve` call is abandoned and the run ends WITHOUT ever emitting
        // `approvalResolved`, so the request card is orphaned — its Allow/Deny buttons
        // would resolve into a coordinator with no waiter and change nothing on screen.
        // `finishRun` must auto-resolve it so the card dismisses. Regression: the card
        // previously lingered forever with dead buttons.
        let reqID = ApprovalID.generate()
        let backend = ScriptedBackend { e, _ in
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "be-orphan", model: "m", cwd: "/tmp", toolNames: [])))
            e.emit(.approvalRequested(ApprovalRequest(
                id: reqID, sessionID: e.sessionID, toolCallID: "t1", toolName: "Write",
                input: .object(["path": .string("a.txt")]), title: "Write a.txt", risk: .write,
                createdAt: fixedNow)))
            // The run ends here — no `waitForDecision`, no `approvalResolved`. The waiter is gone.
            e.emit(.runFinished(RunFinished(outcome: .completed)))
        }
        let (controller, _, cleanup) = try makeController(backend: backend)
        defer { cleanup() }

        let stream = await controller.subscribe()
        let collected = Task { () -> [AgentEvent] in
            var events: [AgentEvent] = []
            for await event in stream { events.append(event) }
            return events
        }
        await controller.start(prompt: AgentInput(text: "edit"))
        let events = await collected.value

        // The orphaned card is gone…
        #expect(await controller.snapshot.pendingApprovals.isEmpty)
        // …because the run-end resolved it exactly once: a deny attributed to "system".
        let resolved = events.compactMap { event -> ApprovalResolved? in
            if case .approvalResolved(let r) = event.kind { return r } else { return nil }
        }
        #expect(resolved.count == 1)
        #expect(resolved.first?.id == reqID)
        #expect(resolved.first?.decidedBy == "system")
        if case .deny = resolved.first?.decision {} else {
            Issue.record("expected a deny decision, got \(String(describing: resolved.first?.decision))")
        }
    }

    @Test func multiTurnChatInjectsUserTextAndStaysAlive() async throws {
        // Turn 1, then await a follow-up turn, then end — modeling streaming Claude
        // where a success `result` is a turn boundary (awaitingInput), not run end.
        let backend = ScriptedBackend(multiTurn: { e, _, inputs in
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "be", model: "m", cwd: "/tmp", toolNames: [])))
            e.emit(.assistantText(TextChunk(messageID: "a1", text: "First answer.", isPartial: false)))
            e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            var iterator = inputs.makeAsyncIterator()
            if await iterator.next() != nil {
                e.emit(.assistantText(TextChunk(messageID: "a2", text: "Second answer.", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            }
        })
        let (controller, _, cleanup) = try makeController(backend: backend)
        defer { cleanup() }

        let stream = await controller.subscribe()
        let collected = Task { () -> [AgentEvent] in
            var events: [AgentEvent] = []
            for await event in stream { events.append(event) }
            return events
        }
        await controller.start(prompt: AgentInput(text: "First question"))

        // After turn 1 the session is awaiting input, not finished.
        await waitForStatus(controller, .awaitingInput)
        #expect(await controller.snapshot.session.status == .awaitingInput)

        try await controller.sendInput(AgentInput(text: "Second question"))
        await waitForStatus(controller, .awaitingInput)

        await controller.shutdown()
        let events = await collected.value

        let userTexts = events.compactMap { event -> String? in
            if case .userText(let chunk) = event.kind { return chunk.text }
            return nil
        }
        #expect(userTexts == ["First question", "Second question"])
        let assistantTexts = events.compactMap { event -> String? in
            if case .assistantText(let chunk) = event.kind { return chunk.text }
            return nil
        }
        #expect(assistantTexts == ["First answer.", "Second answer."])
    }

    @Test func workerJoinDoesNotSettleWhileABackgroundWatchIsArmed() async throws {
        // A worker that armed a `nucleic_monitor` watch ends its turn to be re-invoked when the
        // watch fires — it is monitoring, not done. `joinSettled` must follow it into that next
        // turn, or the supervisor reads a half-written report and a sequence starts its next step.
        // One turn per backend stream, as the real single-shot harness runs it: turn 1 ends with a
        // watch armed and the stream closed, turn 2 is the resume the fired watch drives.
        let turns = TestCounter()
        let backend = ScriptedBackend { e, _ in
            turns.bump()
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "be", model: "m", cwd: "/tmp", toolNames: [])))
            if turns.value == 1 {
                e.emit(.assistantText(TextChunk(
                    messageID: "a1", text: "Watching the build.", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed, waitingOnBackground: true)))
            } else {
                e.emit(.assistantText(TextChunk(
                    messageID: "a2", text: "The build failed on step 3.", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        let (controller, _, cleanup) = try makeController(
            backend: backend, conversational: true,
            orchestraAskSupervisorHandler: { _ in .unavailable(message: "no supervisor") })
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "watch the build"))

        let parked = TestCounter()
        let returned = TestCounter()
        let join = Task { () -> RunFinished? in
            let finished = await controller.joinSettled { parked.bump() }
            returned.bump()
            return finished
        }

        // The monitor-armed turn parks the join and reports the pause to the caller.
        await parked.waitForAtLeast(1)
        #expect(await controller.snapshot.session.status == .awaitingInput)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(returned.value == 0)

        // The watch fires: the injected event starts the turn that actually reports.
        try await controller.sendInput(AgentInput(text: "[Monitor] build FAILED"))
        let finished = await join.value
        #expect(finished?.outcome == .completed)
        #expect(finished?.waitingOnBackground == false)
        #expect(parked.value == 1)
        #expect(turns.value == 2)

        await controller.shutdown()
    }

    @Test func workerJoinIsReleasedWhenTheWatchIsTornDownWithNoTurnLeft() async throws {
        // The other exit from monitor mode: the run is cancelled from the outside (the supervisor's
        // own turn ended). There is no live turn to interrupt, so `cancelWorkerRun` stops the armed
        // watches and releases the parked join instead of leaving it waiting on a turn that will
        // never come.
        let backend = ScriptedBackend { e, _ in
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "be", model: "m", cwd: "/tmp", toolNames: [])))
            e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            e.emit(.runFinished(RunFinished(outcome: .completed, waitingOnBackground: true)))
        }
        let (controller, _, cleanup) = try makeController(
            backend: backend, conversational: true,
            orchestraAskSupervisorHandler: { _ in .unavailable(message: "no supervisor") })
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "watch forever"))

        let parked = TestCounter()
        let join = Task { await controller.joinSettled { parked.bump() } }
        await parked.waitForAtLeast(1)

        await controller.cancelWorkerRun()
        #expect(await join.value == nil)

        await controller.shutdown()
    }

    @Test func autoshipNoteIsMarkedLatestUntilSomethingElseHappens() async throws {
        // Drives the sidebar's autoship icon: an autoship merge-queue note becomes the
        // most recent event (flag set), and a later user message clears it.
        let backend = ScriptedBackend(multiTurn: { e, _, inputs in
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "be", model: "m", cwd: "/tmp", toolNames: [])))
            e.emit(.assistantText(TextChunk(messageID: "a1", text: "Shipped.", isPartial: false)))
            e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            var iterator = inputs.makeAsyncIterator()
            if await iterator.next() != nil {
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            }
        })
        let (controller, _, cleanup) = try makeController(backend: backend)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "do the work"))
        await waitForStatus(controller, .awaitingInput)
        #expect(await controller.snapshot.session.lastEventWasAutoship == false)

        // The merge queue logs a *successful* autoship note — now the newest event.
        await controller.note(
            "\(NoteEvent.autoshipPrefix) merged into dev · abc1234",
            icon: "checkmark.seal", autoshipShipped: true)
        #expect(await controller.snapshot.session.lastEventWasAutoship == true)

        // A later user message means autoship is no longer the most recent thing.
        try await controller.sendInput(AgentInput(text: "one more thing"))
        var elapsed = 0
        while await controller.snapshot.session.lastEventWasAutoship && elapsed < 3000 {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
        #expect(await controller.snapshot.session.lastEventWasAutoship == false)

        await controller.shutdown()
    }

    @Test func restartAfterAutoshipSyncsDistinctSessionBranchBeforeAgentRuns() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager(now: { fixedNow })
        let project = repo.project()
        let worktree = try await manager.create(
            for: .generate(), in: project, base: "main", slug: "autoship-restart")
        let worktreePath = worktree.path

        let turnCount = LockedBox(0)
        let parentChangeVisibleToAgent = LockedBox(false)
        let backend = ScriptedBackend { e, _ in
            let turn = turnCount.get() + 1
            turnCount.set(turn)
            if turn == 2 {
                let parentFile = (worktreePath as NSString).appendingPathComponent("parent.txt")
                parentChangeVisibleToAgent.set(
                    (try? String(contentsOfFile: parentFile, encoding: .utf8)) == "from parent\n")
            }
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "be-conv", model: "m", cwd: worktreePath, toolNames: [])))
            e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            e.emit(.runFinished(RunFinished(outcome: .completed)))
        }
        let (controller, _, cleanup) = try makeController(
            backend: backend, worktreeManager: manager, project: project,
            worktree: worktree, conversational: true)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "first turn"))
        await waitForStatus(controller, .awaitingInput)

        // The parent advances after this session's last run. A successful autoship note is the
        // persisted signal that restarting the session must refresh its separate branch first.
        try repo.write("parent.txt", "from parent\n")
        try await repo.run(["add", "-A"])
        try await repo.run(["commit", "-m", "parent advances after autoship"])
        await controller.note(
            "\(NoteEvent.autoshipPrefix) merged into main · abc1234",
            icon: "checkmark.seal", autoshipShipped: true)

        try await controller.sendInput(AgentInput(text: "second turn"))
        await controller.join()

        #expect(turnCount.get() == 2)
        #expect(parentChangeVisibleToAgent.get())
        #expect(repo.read("parent.txt", in: worktree.path) == "from parent\n")
        await controller.shutdown()
    }

    @Test func onlySuccessfulAutoshipLightsShippedMarker() async throws {
        // The sidebar's shipped-package marker must reflect the *most recent* autoship's
        // outcome. A failed/conflict autoship note shares the `Autoship:` prefix but is
        // not a ship — even when it follows an earlier success, it must leave the marker
        // dark (regression: any autoship note used to light it).
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        let (controller, _, cleanup) = try makeController(backend: backend)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "do the work"))
        await waitForStatus(controller, .awaitingInput)

        // An earlier autoship succeeded — marker lit.
        await controller.note(
            "\(NoteEvent.autoshipPrefix) merged into dev · abc1234",
            icon: "checkmark.seal", autoshipShipped: true)
        #expect(await controller.snapshot.session.lastEventWasAutoship == true)

        // The most recent autoship failed — newest event, but not a success, so the
        // marker goes dark rather than carrying over the earlier ship.
        await controller.note(
            "\(NoteEvent.autoshipPrefix) merge conflict in a.swift — branch left intact. "
                + "Autoship stays armed; resolve the conflict and it ships on the next merge.",
            icon: "exclamationmark.triangle")
        #expect(await controller.snapshot.session.lastEventWasAutoship == false)

        await controller.shutdown()
    }

    @Test func autoshipFailureSetsStickyFlagClearedOnReenable() async throws {
        // Drives the sidebar's "autoship needs attention" icon: a merge-queue abort
        // turns autoship off and sets a sticky failure marker, and re-enabling autoship
        // clears it. A clean user toggle-off must NOT set the marker.
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        // Autoship is Control-gated, so this session's project must be Nucleic-controlled.
        let (controller, _, cleanup) = try makeController(backend: backend, project: controlledProject())
        defer { cleanup() }
        await controller.setAutoShip(true)
        #expect(await controller.snapshot.session.autoShip == true)
        #expect(await controller.snapshot.session.autoShipFailed == false)

        // A clean toggle-off is not a failure.
        await controller.setAutoShip(false)
        #expect(await controller.snapshot.session.autoShipFailed == false)

        // A merge-queue abort: autoship off + sticky failure marker.
        await controller.markAutoShipFailed()
        #expect(await controller.snapshot.session.autoShip == false)
        #expect(await controller.snapshot.session.autoShipFailed == true)

        // Re-enabling autoship clears the marker (the user opted back in).
        await controller.setAutoShip(true)
        #expect(await controller.snapshot.session.autoShip == true)
        #expect(await controller.snapshot.session.autoShipFailed == false)
    }

    @Test func autoshipConflictKeepsAutoshipArmedAndClearsOnLanding() async throws {
        // A merge *conflict* must NOT disarm autoship (unlike a hard failure): it sets a sticky
        // "needs attention" marker while leaving autoship on, so the work re-ships on the next
        // clean merge. The marker clears when the work lands, and re-arming clears it too.
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        let (controller, _, cleanup) = try makeController(backend: backend, project: controlledProject())
        defer { cleanup() }
        await controller.setAutoShip(true)
        #expect(await controller.snapshot.session.autoShip == true)
        #expect(await controller.snapshot.session.autoShipConflict == false)

        // A merge-queue conflict: marker set, autoship STAYS armed (and the failure flag is
        // untouched — a conflict is not a hard failure).
        await controller.markAutoShipConflict()
        #expect(await controller.snapshot.session.autoShip == true)
        #expect(await controller.snapshot.session.autoShipConflict == true)
        #expect(await controller.snapshot.session.autoShipFailed == false)

        // The work lands (queue's next merge, or the agent's own): the marker clears, still armed.
        await controller.clearAutoShipConflict()
        #expect(await controller.snapshot.session.autoShipConflict == false)
        #expect(await controller.snapshot.session.autoShip == true)

        // Re-arming also clears a pending conflict (an explicit "I've handled it").
        await controller.markAutoShipConflict()
        #expect(await controller.snapshot.session.autoShipConflict == true)
        await controller.setAutoShip(true)
        #expect(await controller.snapshot.session.autoShipConflict == false)
    }

    @Test func autoshipEnableRequiresNucleicControl() async throws {
        // Autoship is a Nucleic Control capability: enabling it on a non-controlled project
        // is a no-op at the single runtime chokepoint (so the UI gate can't be bypassed).
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        let (controller, _, cleanup) = try makeController(backend: backend, project: uncontrolledProject())
        defer { cleanup() }
        await controller.setAutoShip(true)
        #expect(await controller.snapshot.session.autoShip == false)
        // And it did not flip `auto` on as a side effect of a blocked enable.
        #expect(await controller.snapshot.session.auto == false)
        // Disabling is always allowed (clears a flag persisted true under an older build).
        await controller.setAutoShip(false)
        #expect(await controller.snapshot.session.autoShip == false)
    }

    @Test func autoshipEnableAllowedUnderNucleicControl() async throws {
        // A Nucleic-controlled project may enable autoship, which implies Auto.
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        let (controller, _, cleanup) = try makeController(backend: backend, project: controlledProject())
        defer { cleanup() }
        await controller.setAutoShip(true)
        #expect(await controller.snapshot.session.autoShip == true)
        #expect(await controller.snapshot.session.auto == true)
    }

    @Test func openingChatClearsAutoshipFailureMarkerButLeavesAutoshipOff() async throws {
        // Opening the chat means the user saw the failure note, so the sticky marker (and
        // its sidebar icon) clears — but autoship stays off, since clearing the warning is
        // not the same as opting back in. `clearAutoShipFailed` is a no-op when unset.
        let backend = ScriptedBackend { e, _ in simpleTurn(e) }
        let (controller, _, cleanup) = try makeController(backend: backend)
        defer { cleanup() }

        // No-op when there's no failure to clear.
        await controller.clearAutoShipFailed()
        #expect(await controller.snapshot.session.autoShipFailed == false)

        await controller.markAutoShipFailed()
        #expect(await controller.snapshot.session.autoShip == false)
        #expect(await controller.snapshot.session.autoShipFailed == true)

        // Opening the chat retires the marker without re-enabling autoship.
        await controller.clearAutoShipFailed()
        #expect(await controller.snapshot.session.autoShipFailed == false)
        #expect(await controller.snapshot.session.autoShip == false)
    }

    @Test func conversationalModeResumesPerTurnAndStaysAlive() async throws {
        // Each turn is its own single-shot run that emits a terminal runFinished;
        // in conversational mode that means "awaiting input", and the next message
        // resumes — modeling per-turn `claude --resume`.
        let turnCount = LockedBox(0)
        let backend = ScriptedBackend { e, _ in
            let n = turnCount.get() + 1
            turnCount.set(n)
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "be-conv", model: "m", cwd: "/tmp", toolNames: [])))
            e.emit(.assistantText(TextChunk(messageID: "a\(n)", text: "answer \(n)", isPartial: false)))
            e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            e.emit(.runFinished(RunFinished(outcome: .completed)))
        }
        let (controller, _, cleanup) = try makeController(backend: backend, conversational: true)
        defer { cleanup() }

        let stream = await controller.subscribe()
        let collected = Task { () -> [AgentEvent] in
            var events: [AgentEvent] = []
            for await event in stream { events.append(event) }
            return events
        }

        await controller.start(prompt: AgentInput(text: "q1"))
        await waitForStatus(controller, .awaitingInput)
        // Terminal runFinished does NOT end a conversational session.
        #expect(await controller.snapshot.session.status == .awaitingInput)

        try await controller.sendInput(AgentInput(text: "q2"))
        await waitForStatus(controller, .awaitingInput)
        // Both turns' `runFinished` must be in the transcript and the run closed before shutdown,
        // else shutdown can race the second turn and drop its events from the collected stream.
        func finishCount() async -> Int {
            await controller.transcriptSoFar().filter {
                if case .runFinished = $0.kind { return true } else { return false }
            }.count
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while await finishCount() < 2, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try #require(await finishCount() >= 2, "timed out waiting for both turns to finish")
        try await waitUntilBetweenTurns(controller)

        await controller.shutdown()
        let events = await collected.value

        let userTexts = events.compactMap { e -> String? in
            if case .userText(let c) = e.kind { return c.text } else { return nil }
        }
        let answers = events.compactMap { e -> String? in
            if case .assistantText(let c) = e.kind { return c.text } else { return nil }
        }
        #expect(userTexts == ["q1", "q2"])
        #expect(answers == ["answer 1", "answer 2"])
        #expect(turnCount.get() == 2)  // two separate runs (start + resume)
    }

    @Test func switchEngineResetsNativeStateAndStartsWithPortableHandover() async throws {
        let oldBackend = ScriptedBackend { e, _ in
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "old-native", model: "claude-opus-4-8", cwd: "/tmp",
                toolNames: [], nativeTranscriptPath: "/tmp/old-native.jsonl")))
            e.emit(.assistantText(TextChunk(
                messageID: "old-answer", text: "Backend work is complete.", isPartial: false)))
            e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            e.emit(.runFinished(RunFinished(outcome: .completed)))
        }
        let newBackend = ScriptedBackend { e, _ in
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "new-native", model: "gpt-6.1-sol", cwd: "/tmp",
                toolNames: [])))
            e.emit(.assistantText(TextChunk(
                messageID: "new-answer", text: "Frontend work is underway.", isPartial: false)))
            e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            e.emit(.runFinished(RunFinished(outcome: .completed)))
        }
        let metadataStore = try GRDBMetadataStore(path: nil)
        let (controller, transcriptURL, cleanup) = try makeController(
            backend: oldBackend, conversational: true, metadataStore: metadataStore)
        defer { cleanup() }

        await controller.setRoutingNote(RoutingNote(
            purpose: .backendImpl, level: .deep, reason: "Backend implementation · Deep"))
        await controller.start(prompt: AgentInput(text: "Implement the API"))
        await controller.join()
        #expect(await controller.snapshot.session.backendSessionID == "old-native")
        #expect(await controller.snapshot.session.nativeTranscriptPath == "/tmp/old-native.jsonl")

        let newRouting = RoutingNote(
            purpose: .frontendImpl, level: .deep,
            reason: "context-switched from backendImpl: Frontend implementation · Deep")
        let divider = "⇄ Context switched — Backend implementation → Frontend implementation"
        try await controller.switchEngine(
            to: "gpt-6.1-sol", effort: "xhigh", backendID: .codex,
            backend: newBackend, routingNote: newRouting, dividerText: divider)

        let switched = await controller.snapshot.session
        #expect(oldBackend.shutdownCount == 1)
        #expect(switched.backend == .codex)
        #expect(switched.backendSessionID == nil)
        #expect(switched.nativeTranscriptPath == nil)
        #expect(switched.model == "gpt-6.1-sol")
        #expect(switched.effort == "xhigh")
        #expect(switched.routedPurpose == PromptPurpose.frontendImpl.rawValue)
        #expect(switched.routedLevel == IntelligenceLevel.deep.rawValue)
        #expect(switched.routedReason == newRouting.reason)
        let persistedSwitch = try #require(try await metadataStore.loadSession(id: switched.id))
        #expect(persistedSwitch.backend == .codex)
        #expect(persistedSwitch.backendSessionID == nil)
        #expect(persistedSwitch.nativeTranscriptPath == nil)
        #expect(persistedSwitch.model == "gpt-6.1-sol")
        #expect(persistedSwitch.effort == "xhigh")

        // An accepted switch starts nothing: the brief waits (durably) for the next message.
        let brief = "API complete. Next, build the settings screen."
        await controller.setPendingHandover(brief)
        #expect(newBackend.lastRun == nil)
        #expect(await controller.snapshot.session.pendingHandover == brief)
        #expect(try await metadataStore.loadSession(id: switched.id)?.pendingHandover == brief)

        try await controller.sendInput(AgentInput(text: "Build the settings UI"))
        await controller.join()

        let firstNewRun = try #require(newBackend.lastRun)
        #expect(newBackend.lastResume == nil)
        #expect(firstNewRun.model == "gpt-6.1-sol")
        #expect(firstNewRun.effort == "xhigh")
        #expect(firstNewRun.prompt.plainText?.contains("--- HANDOVER BRIEF ---\n\(brief)") == true)
        #expect(firstNewRun.prompt.plainText?.contains(
            "The user's next request:\nBuild the settings UI") == true)

        let events = await controller.transcriptSoFar()
        let visibleUserText = events.compactMap { event -> String? in
            if case .userText(let chunk) = event.kind { return chunk.text }
            return nil
        }
        #expect(visibleUserText == ["Implement the API", "Build the settings UI"])
        #expect(!visibleUserText.contains { $0.contains("HANDOVER BRIEF") })
        // Consumed exactly once — and the clear is persisted, so a relaunch can't re-send it.
        #expect(await controller.snapshot.session.pendingHandover == nil)
        #expect(try await metadataStore.loadSession(id: switched.id)?.pendingHandover == nil)
        #expect(events.contains { event in
            if case .note(let note) = event.kind {
                return note.text == divider && note.icon == "arrow.triangle.2.circlepath"
            }
            return false
        })

        try await controller.sendInput(AgentInput(text: "Polish the layout"))
        await controller.join()
        #expect(newBackend.lastResume?.backendSessionID == "new-native")
        #expect(newBackend.lastResume?.prompt?.plainText == "Polish the layout")

        await controller.setContextSwitchMuted(true)
        #expect(await controller.snapshot.session.contextSwitchMuted)
        #expect(try await metadataStore.loadSession(id: switched.id)?.contextSwitchMuted == true)
        await controller.shutdown()

        // The canonical transcript header remains creation-time history even though live session
        // state and every synthetic post-switch event use the new backend.
        let (header, _) = try TranscriptReader(url: transcriptURL).read()
        #expect(header.backend == .claudeCode)
    }

    @Test func outgoingAgentHandoverCapturesToolFreeBriefWithoutTouchingTranscript() async throws {
        let briefText = "# Current state\n\nAPI work is complete. Next, build the settings UI."
        let turn = LockedBox(0)
        let backend = ScriptedBackend { emitter, _ in
            let current = turn.get() + 1
            turn.set(current)
            emitter.emit(.sessionStarted(SessionStarted(
                backendSessionID: "old-native", model: "claude-opus-5-5", cwd: "/tmp",
                toolNames: [])))
            let reply = current == 1 ? "The API implementation is complete." : briefText
            emitter.emit(.thinking(TextChunk(
                messageID: "think-\(current)", text: "pondering \(current)", isPartial: false)))
            emitter.emit(.assistantText(TextChunk(
                messageID: "reply-\(current)", text: reply, isPartial: false)))
            emitter.emit(.usage(Usage(inputTokens: 100 * current, outputTokens: current)))
            emitter.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            emitter.emit(.runFinished(RunFinished(outcome: .completed, finalText: reply)))
        }
        let (controller, transcriptURL, cleanup) = try makeController(
            backend: backend, conversational: true)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "Implement the API"))
        await controller.join()
        let session = await controller.snapshot.session
        let before = await controller.transcriptSoFar()
        let brief = await OutgoingAgentHandover().compose(
            session: session, controller: controller, events: before,
            target: handoverTarget())

        #expect(brief.provenance == .outgoingAgent(model: "claude-opus-5-5"))
        #expect(brief.markdown.contains("Next, build the settings UI"))
        #expect(backend.lastResume?.prompt?.plainText?.contains(
            "Do not use any tools") == true)
        #expect(backend.lastResume?.prompt?.plainText?.contains("gpt-6.1-sol") == true)

        // Neither the machine prompt nor the brief it produced may reach the record: not the live
        // transcript, and not the on-disk JSONL the render index reads back.
        let after = await controller.transcriptSoFar()
        let visibleUserText = after.compactMap { event -> String? in
            if case .userText(let chunk) = event.kind { return chunk.text }
            return nil
        }
        #expect(visibleUserText == ["Implement the API"])
        #expect(after.allSatisfy { event in
            switch event.kind {
            case .assistantText(let chunk), .thinking(let chunk):
                return !chunk.text.contains("build the settings UI")
                    && chunk.text != "pondering 2"
            case .runFinished(let finished):
                return finished.finalText != briefText
            default:
                return true
            }
        })
        // The tokens were really spent, so usage and lifecycle stay canonical — dropping the whole
        // run would silently falsify cost accounting and the quota push.
        #expect(after.contains { event in
            if case .usage(let usage) = event.kind { return usage.inputTokens == 200 }
            return false
        })
        #expect(after.filter { if case .runFinished = $0.kind { return true } else { return false } }
            .count == 2)

        await controller.shutdown()
        let onDisk = try String(contentsOf: transcriptURL, encoding: .utf8)
        #expect(!onDisk.contains("build the settings UI"))
        #expect(!onDisk.contains("pondering 2"))
        #expect(onDisk.contains("The API implementation is complete."))
    }

    @Test func outgoingAgentHandoverAbortLadderUsesDigest() async throws {
        let modes = ["tool", "approval", "errored", "maxTurns"]
        for mode in modes {
            let turn = LockedBox(0)
            let backend = ScriptedBackend { emitter, _ in
                let current = turn.get() + 1
                turn.set(current)
                emitter.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "old-native", model: "claude-opus-5-5", cwd: "/tmp",
                    toolNames: [])))
                if current == 1 {
                    emitter.emit(.fileChange(FileChange(
                        path: "Sources/API.swift", kind: .update)))
                    emitter.emit(.assistantText(TextChunk(
                        messageID: "initial", text: "API work is complete.", isPartial: false)))
                    emitter.emit(.runFinished(RunFinished(outcome: .completed)))
                    return
                }
                switch mode {
                case "tool":
                    emitter.emit(.toolCallStarted(ToolCall(
                        toolCallID: "tool", name: "Read", input: .object([:]))))
                    emitter.emit(.runFinished(RunFinished(outcome: .completed)))
                case "approval":
                    emitter.emit(.approvalRequested(ApprovalRequest(
                        id: .generate(), sessionID: emitter.sessionID,
                        toolCallID: "tool", toolName: "Write", input: .object([:]),
                        title: "Write a file", risk: .write, createdAt: fixedNow)))
                    emitter.emit(.runFinished(RunFinished(outcome: .completed)))
                case "errored":
                    emitter.emit(.runFinished(RunFinished(outcome: .errored)))
                default:
                    emitter.emit(.runFinished(RunFinished(outcome: .maxTurns)))
                }
            }
            let (controller, _, cleanup) = try makeController(
                backend: backend, conversational: true)

            await controller.start(prompt: AgentInput(text: "Implement the API"))
            await controller.join()
            let brief = await OutgoingAgentHandover().compose(
                session: await controller.snapshot.session,
                controller: controller,
                events: await controller.transcriptSoFar(),
                target: handoverTarget())

            #expect(brief.provenance == .digest, "abort mode: \(mode)")
            #expect(brief.markdown.contains("Auto-generated digest"), "abort mode: \(mode)")
            #expect(brief.markdown.contains("Sources/API.swift"), "abort mode: \(mode)")
            await controller.shutdown()
            cleanup()
        }
    }

    @Test func outgoingAgentHandoverTimeoutUsesDigestWithoutWaitingForAgent() async throws {
        let turn = LockedBox(0)
        let backend = ScriptedBackend { emitter, _ in
            let current = turn.get() + 1
            turn.set(current)
            emitter.emit(.sessionStarted(SessionStarted(
                backendSessionID: "old-native", model: "claude-opus-5-5", cwd: "/tmp",
                toolNames: [])))
            if current == 1 {
                emitter.emit(.assistantText(TextChunk(
                    messageID: "initial", text: "API work is complete.", isPartial: false)))
                emitter.emit(.runFinished(RunFinished(outcome: .completed)))
            } else {
                try? await Task.sleep(for: .seconds(30))
            }
        }
        let (controller, _, cleanup) = try makeController(
            backend: backend, conversational: true)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "Implement the API"))
        await controller.join()
        let brief = await OutgoingAgentHandover(
            timeoutSeconds: 0.02, interruptGraceSeconds: 0.02
        ).compose(
            session: await controller.snapshot.session,
            controller: controller,
            events: await controller.transcriptSoFar(),
            target: handoverTarget())

        #expect(brief.provenance == .digest)
        #expect(brief.markdown.contains("Auto-generated digest"))
        await controller.shutdown()
    }

    @Test func digestHandoverIncludesStructuredSessionFacts() async throws {
        var session = Session(
            id: .generate(), projectID: .generate(), backend: .codex,
            title: "API migration", model: "gpt-6.1-sol", effort: "xhigh",
            transcriptPath: "/tmp/digest.jsonl", createdAt: fixedNow, updatedAt: fixedNow)
        session.diffStat = DiffStat(filesChanged: 2, added: 40, removed: 7)
        let events = [
            AgentEvent(
                sessionID: session.id, seq: 1, at: fixedNow, backend: .codex,
                nativeType: nil,
                kind: .userText(TextChunk(
                    messageID: "user", text: "Migrate the API", isPartial: false))),
            AgentEvent(
                sessionID: session.id, seq: 2, at: fixedNow, backend: .codex,
                nativeType: nil,
                kind: .fileChange(FileChange(path: "Sources/API.swift", kind: .update))),
            AgentEvent(
                sessionID: session.id, seq: 3, at: fixedNow, backend: .codex,
                nativeType: nil,
                kind: .assistantText(TextChunk(
                    messageID: "reply", text: "Migration is partly complete.", isPartial: false))),
        ]

        let brief = DigestHandover.brief(
            session: session, events: events, target: handoverTarget(),
            todoItems: ["Add migration coverage"])
        #expect(brief.provenance == .digest)
        #expect(brief.markdown.contains("Migrate the API"))
        #expect(brief.markdown.contains("`Sources/API.swift` — update"))
        #expect(brief.markdown.contains("2 files, +40/-7"))
        #expect(brief.markdown.contains("Add migration coverage"))
    }

    @Test func switchEngineRejectsAnUnsettledOrTerminalSession() async throws {
        let heldBackend = GatedTurnBackend()
        let replacement = ScriptedBackend { _, _ in }
        let (liveController, _, cleanupLive) = try makeController(
            backend: heldBackend, conversational: true)
        defer { cleanupLive() }

        await liveController.start(prompt: AgentInput(text: "still closing"))
        await waitForStatus(liveController, .awaitingInput)
        do {
            try await liveController.switchEngine(
                to: "gpt-6.1-sol", effort: "high", backendID: .codex,
                backend: replacement,
                routingNote: RoutingNote(
                    purpose: .frontendImpl, level: .balanced, reason: "frontend"),
                dividerText: "⇄ Context switched — test")
            Issue.record("expected an in-flight switch rejection")
        } catch let error as SessionController.EngineSwitchError {
            #expect(error == .runInFlight)
        }
        heldBackend.release(turn: 1)
        await liveController.join()
        await liveController.shutdown()

        let terminalBackend = ScriptedBackend { e, _ in simpleTurn(e) }
        let (terminalController, _, cleanupTerminal) = try makeController(backend: terminalBackend)
        defer { cleanupTerminal() }
        await terminalController.start(prompt: AgentInput(text: "finish"))
        await terminalController.join()
        do {
            try await terminalController.switchEngine(
                to: "gpt-6.1-sol", effort: "high", backendID: .codex,
                backend: replacement,
                routingNote: RoutingNote(
                    purpose: .frontendImpl, level: .balanced, reason: "frontend"),
                dividerText: "⇄ Context switched — test")
            Issue.record("expected a terminal-session switch rejection")
        } catch let error as SessionController.EngineSwitchError {
            #expect(error == .terminalSession)
        }
        await terminalController.shutdown()
    }

    @Test func revertCannotCrossLatestEngineSwitchDivider() async throws {
        let oldBackend = ScriptedBackend { e, _ in simpleTurn(e) }
        let newBackend = ScriptedBackend { e, _ in
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "new-native", model: "gpt-6.1-sol", cwd: "/tmp",
                toolNames: [])))
            e.emit(.assistantText(TextChunk(
                messageID: UUID().uuidString, text: "new answer", isPartial: false)))
            e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            e.emit(.runFinished(RunFinished(outcome: .completed)))
        }
        let (controller, _, cleanup) = try makeController(
            backend: oldBackend, conversational: true)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "old prompt"))
        await controller.join()
        try await controller.switchEngine(
            to: "gpt-6.1-sol", effort: "high", backendID: .codex,
            backend: newBackend,
            routingNote: RoutingNote(
                purpose: .frontendImpl, level: .balanced, reason: "frontend"),
            dividerText: "⇄ Context switched — Backend → Frontend")
        await controller.setPendingHandover("Backend complete.")
        try await controller.sendInput(AgentInput(text: "new prompt one"))
        await controller.join()
        try await controller.sendInput(AgentInput(text: "new prompt two"))
        await controller.join()

        let before = await controller.transcriptSoFar()
        let oldSeq = try #require(before.first { event in
            if case .userText(let chunk) = event.kind { return chunk.text == "old prompt" }
            return false
        }).seq
        let firstNewSeq = try #require(before.first { event in
            if case .userText(let chunk) = event.kind { return chunk.text == "new prompt one" }
            return false
        }).seq
        let secondNewSeq = try #require(before.first { event in
            if case .userText(let chunk) = event.kind { return chunk.text == "new prompt two" }
            return false
        }).seq

        #expect(await controller.revert(toSeq: oldSeq) == nil)
        #expect(await controller.revert(toSeq: secondNewSeq) == "new prompt two")
        #expect(await controller.snapshot.session.backendSessionID == "new-native")
        #expect(await controller.revert(toSeq: firstNewSeq) == "new prompt one")
        #expect(await controller.snapshot.session.backendSessionID == nil)
        let retained = await controller.transcriptSoFar()
        #expect(retained.contains { event in
            if case .note(let note) = event.kind { return note.text.hasPrefix("⇄ Context switched") }
            return false
        })
        #expect(retained.contains { event in
            if case .userText(let chunk) = event.kind { return chunk.text == "old prompt" }
            return false
        })
        #expect(!retained.contains { event in
            if case .userText(let chunk) = event.kind { return chunk.text.hasPrefix("new prompt") }
            return false
        })
        await controller.shutdown()
    }

    @Test func revertToUserMessageTruncatesTranscriptAndReturnsText() async throws {
        let turnCount = LockedBox(0)
        let backend = ScriptedBackend { e, _ in
            let n = turnCount.get() + 1
            turnCount.set(n)
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "be-conv", model: "m", cwd: "/tmp", toolNames: [])))
            e.emit(.assistantText(TextChunk(messageID: "a\(n)", text: "answer \(n)", isPartial: false)))
            e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            e.emit(.runFinished(RunFinished(outcome: .completed)))
        }
        let (controller, url, cleanup) = try makeController(backend: backend, conversational: true)
        defer { cleanup() }

        // Waiting on the *status* alone can't sequence this test. It is already `awaitingInput`
        // when the follow-up is sent, and a follow-up that lands while the finished run's stream is
        // still closing is queued rather than injected — its text enters the transcript only when
        // the queued turn actually starts (`sendInput`/`finishRun`). `waitForStatus` also returns
        // silently when its 3s deadline expires, so under bundle-wide load the reads below ran
        // against a turn that had not begun. Wait for the transcript fact each step needs, and fail
        // loudly on a timeout instead of continuing against a half-finished turn.
        func userTextsSoFar() async -> [String] {
            await controller.transcriptSoFar().compactMap { e in
                if case .userText(let c) = e.kind { return c.text } else { return nil }
            }
        }
        func settle(_ what: String, until condition: () async -> Bool) async throws {
            let deadline = Date().addingTimeInterval(30)
            while !(await condition()), Date() < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            try #require(await condition(), "timed out waiting for \(what)")
        }
        func awaitingInput() async -> Bool {
            await controller.snapshot.session.status == .awaitingInput
        }

        await controller.start(prompt: AgentInput(text: "q1"))
        try await settle("the first turn") { await awaitingInput() }
        try await controller.sendInput(AgentInput(text: "q2"))
        try await settle("q2 to enter the transcript") { await userTextsSoFar() == ["q1", "q2"] }
        try await settle("the second turn") { await awaitingInput() }

        // The seq of the second user message ("q2").
        let q2Seq = try #require(await controller.transcriptSoFar().first { e in
            if case .userText(let c) = e.kind { return c.text == "q2" } else { return false }
        }).seq

        try await settle("the run to close") { await controller.snapshot.isBetweenTurns }
        let reverted = await controller.revert(toSeq: q2Seq)
        #expect(reverted == "q2")

        // History now ends just before "q2" — the whole second turn is gone, the first kept.
        let history = await controller.transcriptSoFar()
        #expect(history.allSatisfy { $0.seq < q2Seq })
        let userTexts = history.compactMap { e -> String? in
            if case .userText(let c) = e.kind { return c.text } else { return nil }
        }
        #expect(userTexts == ["q1"])

        let snap = await controller.snapshot
        #expect(snap.session.status == .awaitingInput)
        #expect(snap.session.lastSeq == history.last?.seq)
        // A turn ran before the reverted one, so the native session is kept for resume.
        #expect(snap.session.backendSessionID == "be-conv")

        // The on-disk transcript was rewritten to match (header + retained events only).
        let (_, persisted) = try TranscriptReader(url: url).read()
        #expect(persisted.map(\.seq) == history.map(\.seq))

        // The next message reuses the freed turn id and runs as a normal resumed turn.
        try await controller.sendInput(AgentInput(text: "q2 edited"))
        try await settle("the edited message to enter the transcript") {
            await userTextsSoFar() == ["q1", "q2 edited"]
        }
        try await settle("the resumed turn") { await awaitingInput() }
        #expect(await userTextsSoFar() == ["q1", "q2 edited"])
    }

    @Test func revertToFirstUserMessageClearsNativeSession() async throws {
        let backend = ScriptedBackend { e, _ in
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "be-conv", model: "m", cwd: "/tmp", toolNames: [])))
            e.emit(.assistantText(TextChunk(messageID: "a1", text: "answer", isPartial: false)))
            e.emit(.runFinished(RunFinished(outcome: .completed)))
        }
        let (controller, _, cleanup) = try makeController(backend: backend, conversational: true)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "only"))
        await waitForStatus(controller, .awaitingInput)
        #expect(await controller.snapshot.session.backendSessionID == "be-conv")

        let firstSeq = try #require(await controller.transcriptSoFar().first { e in
            if case .userText = e.kind { return true } else { return false }
        }).seq

        try await waitUntilBetweenTurns(controller)
        let reverted = await controller.revert(toSeq: firstSeq)
        #expect(reverted == "only")
        #expect(await controller.transcriptSoFar().isEmpty)
        // Nothing left to resume from → the next turn starts a fresh native session.
        #expect(await controller.snapshot.session.backendSessionID == nil)
    }

    @Test func claudeProjectDirNameMatchesCLIEscaping() {
        #expect(SessionController.claudeProjectDirName("/Users/me/proj") == "-Users-me-proj")
        // Every non-alphanumeric (dots, tildes, spaces) collapses to a single `-` each.
        #expect(
            SessionController.claudeProjectDirName("/a/com~apple~CloudDocs/x.y")
                == "-a-com-apple-CloudDocs-x-y")
    }

    @Test func isRealUserPromptDistinguishesPromptsFromToolResults() {
        func line(_ s: String) -> Data { Data(s.utf8) }
        // A genuine text prompt.
        #expect(SessionController.isRealUserPrompt(
            line(#"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"hi"}]}}"#)))
        // Plain-string content is also a prompt.
        #expect(SessionController.isRealUserPrompt(
            line(#"{"type":"user","message":{"role":"user","content":"hi"}}"#)))
        // A tool-result echo is stored as a user record but is NOT a prompt.
        #expect(!SessionController.isRealUserPrompt(
            line(#"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"ok"}]}}"#)))
        // Injected meta messages don't count.
        #expect(!SessionController.isRealUserPrompt(
            line(#"{"type":"user","isMeta":true,"message":{"role":"user","content":[{"type":"text","text":"x"}]}}"#)))
        // Assistant records aren't prompts.
        #expect(!SessionController.isRealUserPrompt(
            line(#"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"hi"}]}}"#)))
    }

    @Test func truncateNativeTranscriptCutsAtTheNextPromptBoundary() throws {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-native-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = (dir as NSString).appendingPathComponent("native.jsonl")

        // Two turns: prompt → assistant → tool_result → assistant, twice.
        let lines = [
            #"{"type":"summary","summary":"s"}"#,
            #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"q1"}]}}"#,
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"a1"}]}}"#,
            #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"r"}]}}"#,
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"a1b"}]}}"#,
            #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"q2"}]}}"#,
            #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"a2"}]}}"#,
        ]
        try lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)

        // Keep one real prompt → cut at the second one ("q2"), dropping it and after.
        #expect(SessionController.truncateNativeTranscript(at: path, keepingRealUserPrompts: 1))
        let kept = try String(contentsOfFile: path, encoding: .utf8)
            .split(separator: "\n").map(String.init)
        #expect(kept.count == 5)  // summary + q1 turn (4 lines), q2 onward gone
        #expect(kept.last?.contains("a1b") == true)
        #expect(!kept.contains { $0.contains("q2") })

        // Asking to keep more prompts than exist leaves the file untouched (degrade, not corrupt).
        let before = try String(contentsOfFile: path, encoding: .utf8)
        #expect(!SessionController.truncateNativeTranscript(at: path, keepingRealUserPrompts: 5))
        #expect(try String(contentsOfFile: path, encoding: .utf8) == before)
    }

    @Test func revertRejectsNonUserSeqAndRunningTurn() async throws {
        let backend = ScriptedBackend { e, _ in
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "be-conv", model: "m", cwd: "/tmp", toolNames: [])))
            e.emit(.assistantText(TextChunk(messageID: "a1", text: "hi", isPartial: false)))
            e.emit(.runFinished(RunFinished(outcome: .completed)))
        }
        let (controller, _, cleanup) = try makeController(backend: backend, conversational: true)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "q1"))
        await waitForStatus(controller, .awaitingInput)

        // An assistant-text seq isn't a user message → no revert.
        let assistantSeq = try #require(await controller.transcriptSoFar().first { e in
            if case .assistantText = e.kind { return true } else { return false }
        }).seq
        #expect(await controller.revert(toSeq: assistantSeq) == nil)
    }

    @Test func conversationalFollowUpSentDuringRunCloseIsNotDropped() async throws {
        // Regression: the real backend emits a turn's terminal `runFinished` (→ the UI
        // flips to awaitingInput and re-enables the composer) BEFORE its event stream
        // actually closes and `runTask` clears. A follow-up sent in that window used to
        // hit `guard runTask == nil` and be silently dropped — the message landed in the
        // transcript with no turn ever started, leaving the chat stuck with no reply.
        let backend = GatedTurnBackend()
        let (controller, _, cleanup) = try makeController(backend: backend, conversational: true)
        defer { cleanup() }

        let stream = await controller.subscribe()
        let collected = Task { () -> [AgentEvent] in
            var events: [AgentEvent] = []
            for await event in stream { events.append(event) }
            return events
        }

        await controller.start(prompt: AgentInput(text: "q1"))
        // Turn 1's runFinished has been ingested → awaitingInput, but the stream is held
        // open, so `runTask` is still set: precisely the drop window.
        await waitForStatus(controller, .awaitingInput)

        try await controller.sendInput(AgentInput(text: "q2"))
        // The follow-up must be queued and keep the session live, not dropped.
        #expect(await controller.snapshot.session.status == .running)

        // Release turn 1; the queued q2 must now run as a real (resumed) turn.
        backend.release(turn: 1)
        await waitFor { await self.assistantTexts(controller).contains("answer 2") }
        backend.release(turn: 2)

        await controller.shutdown()
        let events = await collected.value
        let userTexts = events.compactMap { e -> String? in
            if case .userText(let c) = e.kind { return c.text } else { return nil }
        }
        let answers = events.compactMap { e -> String? in
            if case .assistantText(let c) = e.kind { return c.text } else { return nil }
        }
        #expect(userTexts == ["q1", "q2"])
        #expect(answers == ["answer 1", "answer 2"])
    }

    private func assistantTexts(_ controller: SessionController) async -> [String] {
        await controller.transcriptSoFar().compactMap { e -> String? in
            if case .assistantText(let c) = e.kind { return c.text } else { return nil }
        }
    }

    private func userTexts(_ controller: SessionController) async -> [String] {
        await controller.transcriptSoFar().compactMap { e -> String? in
            if case .userText(let c) = e.kind { return c.text } else { return nil }
        }
    }

    @Test func queuedFollowUpIsHeldOutOfTranscriptUntilItSends() async throws {
        // A follow-up sent while a turn is still in flight is held — surfaced via
        // `session.queuedMessage` for the composer's "queued" indicator — but kept OUT of
        // the transcript until it actually sends, so it never interleaves with the in-flight
        // turn's streaming output.
        let backend = GatedTurnBackend()
        let (controller, _, cleanup) = try makeController(backend: backend, conversational: true)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "q1"))
        await waitForStatus(controller, .awaitingInput)  // turn 1 done, stream held open

        try await controller.sendInput(AgentInput(text: "q2"))
        var snap = await controller.snapshot
        #expect(snap.session.status == .running)
        #expect(snap.session.queuedMessage == "q2")
        #expect(await self.userTexts(controller) == ["q1"])  // q2 not in transcript yet

        // A second follow-up coalesces into the held one.
        try await controller.sendInput(AgentInput(text: "q3"))
        #expect(await controller.snapshot.session.queuedMessage == "q2\nq3")

        // Release turn 1 → the queued message is injected and runs; the indicator clears.
        backend.release(turn: 1)
        await waitFor { await self.assistantTexts(controller).contains("answer 2") }
        snap = await controller.snapshot
        #expect(snap.session.queuedMessage == nil)
        #expect(await self.userTexts(controller) == ["q1", "q2\nq3"])
        backend.release(turn: 2)

        await controller.shutdown()
    }

    @Test func cancelQueuedInputRemovesItAndReturnsTheText() async throws {
        let backend = GatedTurnBackend()
        let (controller, _, cleanup) = try makeController(backend: backend, conversational: true)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "q1"))
        await waitForStatus(controller, .awaitingInput)
        try await controller.sendInput(AgentInput(text: "draft"))
        #expect(await controller.snapshot.session.queuedMessage == "draft")

        // Cancel hands the text back (so the composer can refill it) and clears the queue.
        let restored = await controller.cancelQueuedInput()
        #expect(restored == "draft")
        #expect(await controller.snapshot.session.queuedMessage == nil)

        // Releasing the held turn settles to awaitingInput with nothing queued to run, and
        // the cancelled draft never reached the transcript.
        backend.release(turn: 1)
        await waitForStatus(controller, .awaitingInput)
        #expect(await self.userTexts(controller) == ["q1"])

        await controller.shutdown()
    }

    @Test func queuedMessagesAreTrackedIndividuallyWithTheirAttachments() async throws {
        // Follow-ups queued mid-turn are held as discrete items (each with its own attachments)
        // so the composer can show and cancel them individually — but they still coalesce into a
        // single combined turn when the current one finishes.
        let backend = GatedTurnBackend()
        let (controller, _, cleanup) = try makeController(backend: backend, conversational: true)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "q1"))
        await waitForStatus(controller, .awaitingInput)  // turn 1 done, stream held open

        try await controller.sendInput(
            AgentInput(text: "look at this"),
            display: QueuedMessage(
                text: "look at this",
                attachments: [QueuedAttachment(
                    filename: "shot.png", relativePath: ".nucleic/attachments/ab-shot.png")]))
        try await controller.sendInput(
            AgentInput(text: "and this"), display: QueuedMessage(text: "and this"))

        let snap = await controller.snapshot
        #expect(snap.session.queuedMessages.count == 2)
        #expect(snap.session.queuedMessages.first?.text == "look at this")
        #expect(snap.session.queuedMessages.first?.attachments.first?.filename == "shot.png")
        #expect(snap.session.queuedMessages.last?.text == "and this")
        // The wire summary still exposes the queue as one joined string for the iOS remote.
        #expect(snap.session.queuedMessage == "look at this\nand this")

        // Release turn 1 → both queued messages coalesce into the single follow-up turn.
        backend.release(turn: 1)
        await waitFor { await self.assistantTexts(controller).contains("answer 2") }
        #expect(await self.userTexts(controller) == ["q1", "look at this\nand this"])
        #expect(await controller.snapshot.session.queuedMessages.isEmpty)
        #expect(await controller.snapshot.session.queuedMessage == nil)
        backend.release(turn: 2)

        await controller.shutdown()
    }

    @Test func cancelQueuedMessageByIdRemovesOnlyThatOne() async throws {
        let backend = GatedTurnBackend()
        let (controller, _, cleanup) = try makeController(backend: backend, conversational: true)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "q1"))
        await waitForStatus(controller, .awaitingInput)

        try await controller.sendInput(AgentInput(text: "a"), display: QueuedMessage(text: "a"))
        try await controller.sendInput(AgentInput(text: "b"), display: QueuedMessage(text: "b"))
        try await controller.sendInput(AgentInput(text: "c"), display: QueuedMessage(text: "c"))

        let queued = await controller.snapshot.session.queuedMessages
        #expect(queued.map(\.text) == ["a", "b", "c"])

        // Cancel just the middle one; it's returned, and the others stay in order.
        let removed = await controller.cancelQueuedMessage(id: queued[1].id)
        #expect(removed?.text == "b")
        #expect(await controller.snapshot.session.queuedMessages.map(\.text) == ["a", "c"])
        #expect(await controller.snapshot.session.queuedMessage == "a\nc")

        // The surviving two still coalesce into the follow-up turn.
        backend.release(turn: 1)
        await waitFor { await self.assistantTexts(controller).contains("answer 2") }
        #expect(await self.userTexts(controller) == ["q1", "a\nc"])
        backend.release(turn: 2)

        await controller.shutdown()
    }

    @Test func interruptQueueActionStopsCurrentTurnAndSendsQueuedMessages() async throws {
        let backend = QueueInterruptBackend()
        let (controller, _, cleanup) = try makeController(backend: backend, conversational: true)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "q1"))
        await waitForStatus(controller, .running)
        try await controller.sendInput(AgentInput(text: "q2"))
        #expect(await controller.snapshot.session.queuedMessages.map(\.text) == ["q2"])

        await controller.interruptAndSendQueuedMessages()
        // `awaitingInput` flashes after the interrupted run's `runFinished`, before the queued
        // turn has started, so settle on the second `runFinished` and then the between-turn window.
        func finishCount() async -> Int {
            await controller.transcriptSoFar().filter {
                if case .runFinished = $0.kind { return true } else { return false }
            }.count
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while await finishCount() < 2, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try #require(await finishCount() >= 2, "timed out waiting for both runs to finish")
        #expect(await self.userTexts(controller) == ["q1", "q2"])
        try await waitUntilBetweenTurns(controller)

        let finishes = await controller.transcriptSoFar().compactMap { event -> RunFinished? in
            if case .runFinished(let finished) = event.kind { return finished }
            return nil
        }
        #expect(finishes.map(\.outcome) == [.interrupted, .completed])
        #expect(finishes.first?.interruptionReason == .sendQueuedMessages)
        #expect(finishes.last?.interruptionReason == nil)
        #expect(await controller.snapshot.session.queuedMessages.isEmpty)

        await controller.shutdown()
    }

    private func waitFor(timeoutMs: Int = 3000, _ predicate: @Sendable () async -> Bool) async {
        var elapsed = 0
        while await predicate() == false && elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
    }

    /// Waits for the controller's safe between-turn window (`revert`'s precondition). `awaitingInput`
    /// alone is not it: a terminal event sets that status while the finished run's stream is still
    /// unwinding, and a queued follow-up can already be preparing its next run. Fails loudly on
    /// expiry rather than continuing against a half-finished turn.
    private func waitUntilBetweenTurns(_ controller: SessionController) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while !(await controller.snapshot.isBetweenTurns), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try #require(
            await controller.snapshot.isBetweenTurns,
            "timed out waiting for the controller to reach between-turns")
    }

    @Test func streamErrorSynthesizesTerminalStatus() async throws {
        struct Boom: Error {}
        let backend = ScriptedBackend { e, _ in
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "be", model: "m", cwd: "/tmp", toolNames: [])))
            e.fail(Boom())
        }
        let (controller, _, cleanup) = try makeController(backend: backend)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "x"))
        await controller.join()
        let snap = await controller.snapshot
        #expect(snap.session.status == .error)
        #expect(snap.session.lastSeq >= 1)
    }

    @Test func integrateThroughControllerLandsBranch() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager(now: { fixedNow })
        let project = repo.project()
        let worktree = try await manager.create(
            for: .generate(), in: project, base: "main", slug: "agent-work")

        // The agent "edits" a file in its worktree, then the turn completes.
        let wtPath = worktree.path
        let backend = ScriptedBackend { e, _ in
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "be", model: "m", cwd: wtPath, toolNames: ["Write"])))
            let file = (wtPath as NSString).appendingPathComponent("agent.txt")
            try? "from agent\n".write(toFile: file, atomically: true, encoding: .utf8)
            e.emit(.fileChange(FileChange(path: "agent.txt", kind: .add)))
            e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            e.emit(.runFinished(RunFinished(outcome: .completed)))
        }
        let (controller, _, cleanup) = try makeController(
            backend: backend, worktreeManager: manager, project: project, worktree: worktree)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "write a file"))
        await controller.join()

        // Live diff reflects the uncommitted agent edit.
        let diff = try await controller.diff()
        #expect(diff.files.contains { $0.path == "agent.txt" })

        // Integrate squashes the work onto main.
        let result = try await controller.integrate(strategy: .squash)
        guard case .clean = result else {
            Issue.record("expected clean integration, got \(result)")
            return
        }
        #expect(repo.read("agent.txt") == "from agent\n")
    }

    /// A turn that only talks — no file edits — leaves the worktree clean, so its ship
    /// footprint is empty. This is the exact signal the autoship gate
    /// (`AppStore.hasShippableChanges` → `unmergedFiles`) keys off to skip a conversational
    /// turn: autoship only runs when files were actually changed in the chat.
    @Test func conversationalTurnHasNoShippableFootprint() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager(now: { fixedNow })
        let project = repo.project()
        let worktree = try await manager.create(
            for: .generate(), in: project, base: "main", slug: "chat")

        let wtPath = worktree.path
        let backend = ScriptedBackend { e, _ in
            e.emit(.sessionStarted(SessionStarted(
                backendSessionID: "be", model: "m", cwd: wtPath, toolNames: ["Read"])))
            e.emit(.assistantText(TextChunk(messageID: "m", text: "Here's how it works.", isPartial: false)))
            e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            e.emit(.runFinished(RunFinished(outcome: .completed)))
        }
        let (controller, _, cleanup) = try makeController(
            backend: backend, worktreeManager: manager, project: project, worktree: worktree)
        defer { cleanup() }

        await controller.start(prompt: AgentInput(text: "explain this code"))
        await controller.join()

        // Nothing was edited, so there is nothing to ship — the gate skips this turn.
        #expect(try await controller.unmergedFiles().isEmpty)
    }

    /// Update-on-grant reconciles against the ship destination too (LOCKING §4.5). When a session's
    /// `shipTarget` (here the project's `autoShipBranch`) diverges from its `parentTarget` (the fork
    /// base), a grant pulls BOTH in: the parent branch's own advances *and* a sibling's work that
    /// landed on the ship branch — so the just-granted session is not left stale on the fork base.
    @Test func updateFromParentReconcilesShipTargetWhenDivergent() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager(now: { fixedNow })

        // A sibling's work lives on a separate ship branch ("staging"), forked from main's initial
        // commit — main itself never gets `sibling.txt`.
        try await repo.run(["checkout", "-b", "staging"])
        try repo.write("sibling.txt", "sibling work\n")
        try await repo.run(["add", "-A"])
        try await repo.run(["commit", "-m", "sibling ships to staging"])
        try await repo.run(["checkout", "main"])

        // This session forks from main (parentTarget = main) but ships to staging (shipTarget).
        let project = Project(
            name: "test", rootPath: repo.root, defaultBranch: "main", autoShipBranch: "staging")
        let worktree = try await manager.create(
            for: .generate(), in: project, base: "main", slug: "granted")

        // The parent (main) also advances after the fork with an unrelated file.
        try repo.write("parent.txt", "parent work\n")
        try await repo.run(["add", "-A"])
        try await repo.run(["commit", "-m", "parent advances main"])

        let (controller, _, cleanup) = try makeController(
            backend: ScriptedBackend { _, _ in },
            worktreeManager: manager, project: project, worktree: worktree)
        defer { cleanup() }

        let result = await controller.updateFromParent(requestedFiles: [])
        #expect(result == .clean)
        #expect(repo.read("parent.txt", in: worktree.path) == "parent work\n")   // from parentTarget (main)
        #expect(repo.read("sibling.txt", in: worktree.path) == "sibling work\n") // from shipTarget (staging)
    }

    /// A conflict against the *ship* target (the second reconciled ref) surfaces as `.conflicted`
    /// holding the lock, while the clean `parentTarget` merge already applied stays in place — the
    /// first-conflict-wins, monotonic-progress contract of `updateOnGrantSources` (LOCKING §4.5).
    @Test func updateFromParentShipTargetConflictSurfacesAndKeepsParentMerge() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager(now: { fixedNow })

        // Seed a shared base for the contended file on main (the fork base), plus a separate ship
        // branch that diverges that file — so a later worktree edit collides with staging, not main.
        try repo.write("hot.txt", "base\n")
        try await repo.run(["add", "-A"])
        try await repo.run(["commit", "-m", "seed hot.txt on main"])
        try await repo.run(["checkout", "-b", "staging"])
        try repo.write("hot.txt", "staging change\n")
        try await repo.run(["add", "-A"])
        try await repo.run(["commit", "-m", "staging diverges hot.txt"])
        try await repo.run(["checkout", "main"])

        let project = Project(
            name: "test", rootPath: repo.root, defaultBranch: "main", autoShipBranch: "staging")
        // Fork the worktree from main BEFORE main advances, so the parentTarget merge actually
        // brings `parent.txt` in (rather than it already being present at the fork point).
        let worktree = try await manager.create(
            for: .generate(), in: project, base: "main", slug: "granted")

        // main advances an unrelated file (its own clean parentTarget merge, to verify it sticks).
        try repo.write("parent.txt", "parent work\n")
        try await repo.run(["add", "-A"])
        try await repo.run(["commit", "-m", "parent advances main"])

        // The session commits its own conflicting edit to hot.txt (committed, so the merge reaches a
        // real content conflict rather than a dirty-tree refusal).
        try repo.write("hot.txt", "local change\n", in: worktree.path)
        try await repo.run(["add", "-A"], in: worktree.path)
        try await repo.run(["commit", "-m", "local edits hot.txt"], in: worktree.path)

        let (controller, _, cleanup) = try makeController(
            backend: ScriptedBackend { _, _ in },
            worktreeManager: manager, project: project, worktree: worktree)
        defer { cleanup() }

        let result = await controller.updateFromParent(requestedFiles: [])
        #expect(result == .conflicted(["hot.txt"]))                              // ship-target merge conflicted
        #expect(repo.read("parent.txt", in: worktree.path) == "parent work\n")   // parentTarget merge stuck
        #expect(repo.read("hot.txt", in: worktree.path) == "local change\n")     // conflict aborted, edit intact
    }

    /// Regression for the re-ground livelock (LOCKING §4.5 "at most once per file per session").
    /// The §4.4 reconcile loop can release the lock between a re-ground and the agent's re-issue,
    /// so the retried acquire re-runs update-on-grant from scratch. With the agent's uncommitted
    /// edit dirty-refusing the merge, `HEAD` never advances and the stateless commit-to-commit
    /// detection re-reported the same divergence forever — re-ground, release, re-ground, … The
    /// per-session parent-blob memory must make the second call `.clean` for the same parent
    /// content, and re-fire only when the parent moves the file *again*.
    @Test func updateFromParentRegroundsOncePerParentContent() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager(now: { fixedNow })

        try repo.write("hot.txt", "v1\n")
        try await repo.run(["add", "-A"])
        try await repo.run(["commit", "-m", "seed hot.txt"])
        let project = repo.project()
        let worktree = try await manager.create(
            for: .generate(), in: project, base: "main", slug: "reground")

        // The parent advances the file the agent is editing; the agent's own uncommitted edit to
        // it makes every `git merge` dirty-refuse, so HEAD never absorbs the parent commit.
        try repo.write("hot.txt", "v2\n")
        try await repo.run(["add", "-A"])
        try await repo.run(["commit", "-m", "parent advances hot.txt"])
        try repo.write("hot.txt", "agent edit\n", in: worktree.path)

        let (controller, _, cleanup) = try makeController(
            backend: ScriptedBackend { _, _ in },
            worktreeManager: manager, project: project, worktree: worktree)
        defer { cleanup() }

        // First acquire: the parent moved the requested file → re-ground once.
        let first = await controller.updateFromParent(requestedFiles: ["hot.txt"])
        guard case .changed(let files, _) = first else {
            Issue.record("expected .changed, got \(first)"); return
        }
        #expect(files == ["hot.txt"])

        // The re-issue (after any lock release/re-acquire): same parent content → clean. This is
        // the call that used to re-ground forever.
        #expect(await controller.updateFromParent(requestedFiles: ["hot.txt"]) == .clean)
        #expect(await controller.updateFromParent(requestedFiles: ["hot.txt"]) == .clean)

        // The parent moves the file again — new content the agent hasn't seen → re-fires.
        try repo.write("hot.txt", "v3\n")
        try await repo.run(["add", "-A"])
        try await repo.run(["commit", "-m", "parent advances hot.txt again"])
        let after = await controller.updateFromParent(requestedFiles: ["hot.txt"])
        guard case .changed(let filesAfter, _) = after else {
            Issue.record("expected .changed after a fresh parent move, got \(after)"); return
        }
        #expect(filesAfter == ["hot.txt"])
        #expect(repo.read("hot.txt", in: worktree.path) == "agent edit\n")  // dirty edit never clobbered
    }
}

@Suite("SessionStatus — state machine")
struct SessionStatusTests {
    @Test func terminalStatesAreSticky() {
        let after = SessionStatus.transition(.finished, on: .assistantText(
            TextChunk(messageID: "m", text: "x", isPartial: false)))
        #expect(after == .finished)
    }

    @Test func approvalCycleReturnsToRunning() {
        var s = SessionStatus.idle
        s = SessionStatus.transition(s, on: .sessionStarted(SessionStarted(
            backendSessionID: "b", model: "m", cwd: "/", toolNames: [])))
        #expect(s == .running)
        let req = ApprovalRequest(
            id: .generate(), sessionID: .generate(), toolCallID: nil, toolName: "Write",
            input: .null, title: "t", risk: .write, createdAt: fixedNow)
        s = SessionStatus.transition(s, on: .approvalRequested(req))
        #expect(s == .awaitingApproval)
        s = SessionStatus.transition(s, on: .approvalResolved(ApprovalResolved(
            id: req.id, decision: .allow(), decidedBy: "ui", decidedAt: fixedNow)))
        #expect(s == .running)
    }

    @Test func recoverableErrorDoesNotTerminate() {
        let s = SessionStatus.transition(.running, on: .error(
            AgentError(recoverable: true, message: "retry")))
        #expect(s == .running)
        let fatal = SessionStatus.transition(.running, on: .error(
            AgentError(recoverable: false, message: "boom")))
        #expect(fatal == .error)
    }

    @Test func turnCompletedAwaitsInput() {
        let s = SessionStatus.transition(.running, on: .turnCompleted(
            TurnCompleted(stopReason: "end_turn", usage: nil)))
        #expect(s == .awaitingInput)
    }
}

/// A backend that emits a turn's terminal `runFinished` and then HOLDS its event stream
/// open until `release(turn:)` — reproducing the real `ClaudeCodeBackend` window where the
/// turn already looks finished (status → awaitingInput) but the stream hasn't closed and
/// `runTask` hasn't cleared. Each `start`/`resume` is the next turn, answering "answer N".
private final class GatedTurnBackend: AgentBackend, @unchecked Sendable {
    static let id = BackendID.claudeCode

    let capabilities = BackendCapabilities(
        interactiveApprovals: true, allowAlwaysScopes: [.session], canModifyToolInput: false,
        partialMessageStreaming: false, emitsThinking: false, emitsFileChangeEvents: false,
        nativeResume: true, sandboxModes: [], followUpWhileRunning: false)

    private let turnCount = LockedBox(0)
    private let gates = LockedBox<[Int: AsyncThrowingStream<AgentEvent, Error>.Continuation]>([:])

    /// Finish the held stream of turn `n`, letting the controller's run loop complete.
    func release(turn n: Int) {
        var g = gates.get()
        let cont = g.removeValue(forKey: n)
        gates.set(g)
        cont?.finish()
    }

    private func run(_ sessionID: SessionID) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { continuation in
            let n = turnCount.get() + 1
            turnCount.set(n)
            var seq: UInt64 = 0
            func emit(_ kind: AgentEvent.Kind) {
                seq += 1
                continuation.yield(AgentEvent(
                    sessionID: sessionID, seq: seq, at: Date(timeIntervalSince1970: 1_700_000_000),
                    backend: Self.id, nativeType: nil, kind: kind))
            }
            emit(.sessionStarted(SessionStarted(
                backendSessionID: "be", model: "m", cwd: "/tmp", toolNames: [])))
            emit(.assistantText(TextChunk(messageID: "a\(n)", text: "answer \(n)", isPartial: false)))
            emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
            emit(.runFinished(RunFinished(outcome: .completed)))
            // Hold the stream open until the test releases this turn.
            var g = gates.get()
            g[n] = continuation
            gates.set(g)
        }
    }

    func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> { self.run(run.sessionID) }
    func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> { run(resume.sessionID) }
    func send(_ input: AgentInput) async throws {}
    func respond(to approvalID: ApprovalID, _ decision: Decision, by responder: String) async throws {}
    func interrupt() async {}
    func shutdown() async {
        let g = gates.get()
        gates.set([:])
        for cont in g.values { cont.finish() }
    }
}

/// Holds its opening turn until interrupted, then completes the queued resume immediately. This
/// isolates the queue-Interrupt contract from the normal end-of-turn close race above.
private final class QueueInterruptBackend: AgentBackend, @unchecked Sendable {
    static let id = BackendID.claudeCode

    let capabilities = BackendCapabilities(
        interactiveApprovals: true, allowAlwaysScopes: [.session], canModifyToolInput: false,
        partialMessageStreaming: false, emitsThinking: false, emitsFileChangeEvents: false,
        nativeResume: true, sandboxModes: [], followUpWhileRunning: false)

    private let active = LockedBox<(
        sessionID: SessionID,
        continuation: AsyncThrowingStream<AgentEvent, Error>.Continuation
    )?>(nil)

    private func event(_ kind: AgentEvent.Kind, sessionID: SessionID) -> AgentEvent {
        AgentEvent(
            sessionID: sessionID, seq: 1, at: fixedNow, backend: Self.id,
            nativeType: nil, kind: kind)
    }

    func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { continuation in
            active.set((run.sessionID, continuation))
            continuation.yield(event(.sessionStarted(SessionStarted(
                backendSessionID: "be", model: "m", cwd: "/tmp", toolNames: [])),
                sessionID: run.sessionID))
        }
    }

    func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(event(.assistantText(TextChunk(
                messageID: "queued-answer", text: "answer 2", isPartial: false)),
                sessionID: resume.sessionID))
            continuation.yield(event(.turnCompleted(TurnCompleted(
                stopReason: "end_turn", usage: nil)), sessionID: resume.sessionID))
            continuation.yield(event(.runFinished(RunFinished(outcome: .completed)),
                sessionID: resume.sessionID))
            continuation.finish()
        }
    }

    func send(_ input: AgentInput) async throws {}
    func respond(to approvalID: ApprovalID, _ decision: Decision, by responder: String) async throws {}
    func interrupt() async {
        guard let running = active.get() else { return }
        active.set(nil)
        running.continuation.yield(event(.turnCompleted(TurnCompleted(
            stopReason: "interrupted", usage: nil)), sessionID: running.sessionID))
        running.continuation.yield(event(.runFinished(RunFinished(outcome: .interrupted)),
            sessionID: running.sessionID))
        running.continuation.finish()
    }
    func shutdown() async {
        active.get()?.continuation.finish()
        active.set(nil)
    }
}

@Suite("SessionController — sandbox .claude.json seed")
struct ClaudeConfigSeedTests {
    private func object(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func dropsProjectsButKeepsTheRestOfTheHostConfig() throws {
        // A control session points claude at the per-session home via CLAUDE_CONFIG_DIR, which
        // needs a `.claude.json`. The seed carries the host config (onboarding/account) but drops
        // the per-cwd `projects` map (large + would leak other projects' prompt history).
        let host = try JSONSerialization.data(withJSONObject: [
            "hasCompletedOnboarding": true,
            "oauthAccount": ["emailAddress": "user@example.com"],
            "numStartups": 42,
            "projects": ["/Users/x/secret-repo": ["history": ["my private prompt"]]],
        ])
        let seed = try object(SessionController.claudeConfigSeed(fromHostConfig: host))
        #expect(seed["projects"] == nil)
        #expect(seed["hasCompletedOnboarding"] as? Bool == true)
        #expect(seed["numStartups"] as? Int == 42)
        #expect((seed["oauthAccount"] as? [String: Any])?["emailAddress"] as? String == "user@example.com")
    }

    @Test func fallsBackToAMinimalValidConfigWhenHostFileIsUnreadable() throws {
        // No host file (nil) or unparseable bytes → a minimal valid config that still satisfies
        // claude and skips onboarding, rather than a missing/garbage file.
        for data in [Data?.none, Data("not json".utf8)] {
            let seed = try object(SessionController.claudeConfigSeed(fromHostConfig: data))
            #expect(seed["hasCompletedOnboarding"] as? Bool == true)
        }
    }

    // MARK: Companion item E1, table EH5 and the never-follow-a-link rule

    @Test("EH5: the seed drops primaryApiKey with projects and keeps mcpServers (E1-Q4)")
    func dropsThePrimaryApiKeyButKeepsMcpServers() throws {
        let key = "SENT-primary-\(UUID().uuidString)"
        let host = try JSONSerialization.data(withJSONObject: [
            "primaryApiKey": key,
            "mcpServers": ["tool": ["command": "run"]],
            "hasCompletedOnboarding": true,
            "projects": ["/x": ["history": ["prompt"]]],
        ])
        let seed = try object(
            SessionController.claudeConfigSeed(fromHostConfig: host, loginProxied: true))
        #expect(seed["primaryApiKey"] == nil)
        #expect(seed["customApiKeyResponses"] == nil)
        #expect(seed["projects"] == nil)
        #expect((seed["mcpServers"] as? [String: Any])?["tool"] != nil)
        #expect(seed["hasCompletedOnboarding"] as? Bool == true)
    }

    @Test("EH5, lever off: the seed is what it was before E1 (projects dropped, primaryApiKey and the rest kept)")
    func leverOffTheConfigSeedKeepsTheKeys() throws {
        let key = "SENT-primary-\(UUID().uuidString)"
        let host = try JSONSerialization.data(withJSONObject: [
            "primaryApiKey": key, "customApiKeyResponses": ["approved": ["x"]],
            "mcpServers": ["tool": ["command": "run"]],
            "projects": ["/x": ["history": ["prompt"]]],
        ])
        let seed = try object(
            SessionController.claudeConfigSeed(fromHostConfig: host, loginProxied: false))
        #expect(seed["projects"] == nil)
        #expect(seed["primaryApiKey"] as? String == key)
        #expect(seed["customApiKeyResponses"] != nil)
        #expect(seed["mcpServers"] != nil)
    }

    /// A temp host home (with a `~/.claude.json`) and a session home next to it, plus a place for
    /// files a container might point a link at.
    private struct ConfigRig {
        let root: URL
        let hostHome: URL
        let home: URL
        let elsewhere: URL
        let hostKey = "SENT-host-config-\(UUID().uuidString)"

        init() throws {
            let fm = FileManager.default
            root = fm.temporaryDirectory.appendingPathComponent(
                "nucleic-config-seed-\(UUID().uuidString)", isDirectory: true)
            hostHome = root.appendingPathComponent("host", isDirectory: true)
            home = root.appendingPathComponent("home", isDirectory: true)
            elsewhere = root.appendingPathComponent("elsewhere", isDirectory: true)
            for directory in [hostHome, home, elsewhere] {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            let document: [String: Any] = [
                "hasCompletedOnboarding": true, "numStartups": 3, "primaryApiKey": hostKey,
                "projects": ["/x": ["history": ["prompt"]]],
            ]
            try JSONSerialization.data(withJSONObject: document)
                .write(to: hostHome.appendingPathComponent(".claude.json"))
        }

        var dest: URL { home.appendingPathComponent(".claude.json") }
        func cleanup() { try? FileManager.default.removeItem(at: root) }
        func ensure(loginProxied: Bool = true) {
            SessionController.ensureClaudeConfigFile(
                into: home.path, hostHome: hostHome.path, loginProxied: loginProxied)
        }
        var isRegularFile: Bool {
            (try? FileManager.default.attributesOfItem(atPath: dest.path))?[.type]
                as? FileAttributeType == .typeRegular
        }
        var permissions: Int? {
            ((try? FileManager.default.attributesOfItem(atPath: dest.path))?[.posixPermissions]
                as? NSNumber)?.intValue
        }
    }

    @Test("ensureClaudeConfigFile, dest absent: the seed is written as a 0600 regular file, without projects or primaryApiKey")
    func ensureConfigWritesTheSeedWhenAbsent() throws {
        let rig = try ConfigRig()
        defer { rig.cleanup() }

        rig.ensure()

        #expect(rig.isRegularFile)
        #expect(rig.permissions == 0o600)
        let seeded = try object(Data(contentsOf: rig.dest))
        #expect(seeded["hasCompletedOnboarding"] as? Bool == true)
        #expect(seeded["numStartups"] as? Int == 3)
        #expect(seeded["projects"] == nil)
        #expect(seeded["primaryApiKey"] == nil)
        let leaked = (try Data(contentsOf: rig.dest)).range(of: Data(rig.hostKey.utf8)) != nil
        #expect(!leaked)
    }

    @Test("ensureClaudeConfigFile, dest a regular file: left exactly as it is (today's behaviour)")
    func ensureConfigLeavesARegularFile() throws {
        let rig = try ConfigRig()
        defer { rig.cleanup() }
        let existing = Data(#"{"sessionState":1}"#.utf8)
        try existing.write(to: rig.dest)

        rig.ensure()

        #expect(try Data(contentsOf: rig.dest) == existing)
    }

    #if !os(Windows)
    @Test("ensureClaudeConfigFile, dest a live symlink: replaced by a regular seed file; the link's target is neither read nor written")
    func ensureConfigReplacesALiveLinkWithoutWritingThroughIt() throws {
        let rig = try ConfigRig()
        defer { rig.cleanup() }
        let target = rig.elsewhere.appendingPathComponent("victim.txt")
        let victim = Data("SENT-victim-\(UUID().uuidString)".utf8)
        try victim.write(to: target)
        try FileManager.default.createSymbolicLink(atPath: rig.dest.path, withDestinationPath: target.path)

        rig.ensure()

        #expect(rig.isRegularFile)
        #expect(rig.permissions == 0o600)
        #expect(try Data(contentsOf: target) == victim)
        #expect((try object(Data(contentsOf: rig.dest)))["hasCompletedOnboarding"] as? Bool == true)
    }

    @Test("ensureClaudeConfigFile, dest a dangling symlink: replaced by a regular seed file; nothing is created at the link's target")
    func ensureConfigReplacesADanglingLinkWithoutCreatingItsTarget() throws {
        let rig = try ConfigRig()
        defer { rig.cleanup() }
        let target = rig.elsewhere.appendingPathComponent("not-created.json")
        try FileManager.default.createSymbolicLink(atPath: rig.dest.path, withDestinationPath: target.path)

        rig.ensure()

        #expect(rig.isRegularFile)
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    @Test("ensureClaudeConfigFile, dest a directory: removed, then the seed is written as a regular file")
    func ensureConfigReplacesANonRegularEntry() throws {
        let rig = try ConfigRig()
        defer { rig.cleanup() }
        try FileManager.default.createDirectory(
            at: rig.dest.appendingPathComponent("inner", isDirectory: true),
            withIntermediateDirectories: true)

        rig.ensure()

        #expect(rig.isRegularFile)
        #expect((try object(Data(contentsOf: rig.dest)))["numStartups"] as? Int == 3)
    }

    /// A confirm closure that answers true except at its `failing`-th call (1-based; nil: never
    /// fails), counting its calls.
    private final class ConfirmCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        private let failing: Int?
        init(failing: Int?) { self.failing = failing }
        func confirm() -> Bool {
            lock.withLock {
                calls += 1
                return calls != failing
            }
        }
        var count: Int { lock.withLock { calls } }
    }

    private func plantConfig(_ shape: String, in rig: ConfigRig, victim: URL) throws {
        switch shape {
        case "directory":
            try FileManager.default.createDirectory(
                at: rig.dest.appendingPathComponent("inner", isDirectory: true),
                withIntermediateDirectories: true)
        case "link":
            try FileManager.default.createSymbolicLink(
                atPath: rig.dest.path, withDestinationPath: victim.path)
        default:
            break
        }
    }

    @Test("ensureClaudeConfigFile: with a confirm that fails at any one of its checks (before the lstat, before the removal, before the write) nothing after that check happens: no write, no removal before the removal's check",
          .timeLimit(.minutes(1)))
    func ensureConfigStopsAtAFailedConfirm() throws {
        // The checks of a run that is never refused: before the lstat, [before the removal of a
        // special entry,] before the write.
        for (shape, checks) in [("absent", 2), ("link", 2), ("directory", 3)] {
            let counted = try ConfigRig()
            defer { counted.cleanup() }
            let countedVictim = counted.elsewhere.appendingPathComponent("victim.txt")
            try Data("SENT-victim-\(UUID().uuidString)".utf8).write(to: countedVictim)
            try plantConfig(shape, in: counted, victim: countedVictim)
            let counter = ConfirmCounter(failing: nil)
            #expect(SessionController.ensureClaudeConfigFile(
                into: counted.home.path, hostHome: counted.hostHome.path, loginProxied: true,
                confirm: counter.confirm))
            #expect(counter.count == checks, "\(shape)")
            #expect(counted.isRegularFile)

            for failing in 1...checks {
                let rig = try ConfigRig()
                defer { rig.cleanup() }
                let victim = rig.elsewhere.appendingPathComponent("victim.txt")
                let victimBytes = Data("SENT-victim-\(UUID().uuidString)".utf8)
                try victimBytes.write(to: victim)
                try plantConfig(shape, in: rig, victim: victim)
                let stopper = ConfirmCounter(failing: failing)

                let completed = SessionController.ensureClaudeConfigFile(
                    into: rig.home.path, hostHome: rig.hostHome.path, loginProxied: true,
                    confirm: stopper.confirm)

                #expect(!completed, "\(shape) failing at \(failing)")
                // No check ran after the failing one, and nothing was written.
                #expect(stopper.count == failing, "\(shape) failing at \(failing)")
                #expect(!rig.isRegularFile, "\(shape) failing at \(failing)")
                #expect(try Data(contentsOf: victim) == victimBytes)
                let kind = ClaudeSessionHomeScrub.entryKind(atPath: rig.dest.path)
                switch shape {
                case "absent":
                    #expect(kind == .absent)
                case "link":
                    #expect(kind == .symlink)
                default:
                    // The directory goes only after its own check (the second); the write's check
                    // (the third) comes after the removal.
                    let expected: ClaudeSessionHomeScrub.EntryKind = failing == 3 ? .absent : .other
                    #expect(kind == expected, "failing at \(failing)")
                }
            }
        }
    }

    @Test("ensureClaudeConfigFile, dest a regular file: nothing is confirmed, read or written")
    func ensureConfigConfirmsNothingForARegularFile() throws {
        let rig = try ConfigRig()
        defer { rig.cleanup() }
        let existing = Data(#"{"sessionState":1}"#.utf8)
        try existing.write(to: rig.dest)
        let counter = ConfirmCounter(failing: 1)

        let completed = SessionController.ensureClaudeConfigFile(
            into: rig.home.path, hostHome: rig.hostHome.path, loginProxied: true,
            confirm: counter.confirm)

        #expect(completed)
        #expect(counter.count == 0)
        #expect(try Data(contentsOf: rig.dest) == existing)
    }
    #endif
}

@Suite("ContainerServiceSettings — control auth mode", .isolatedContainerSettings)
struct ControlAuthModeTests {
    @Test func defaultsToOAuthAndParsesStoredValue() {
        // The trait binds a fresh, task-local defaults suite — no save/restore, no global writes.
        let key = ContainerServiceSettings.controlAuthModeKey
        let defaults = ContainerServiceSettings.defaults

        #expect(ContainerServiceSettings.controlAuthMode == .oauth)  // unset → OAuth

        defaults.set(ControlAuthMode.apiKey.rawValue, forKey: key)
        #expect(ContainerServiceSettings.controlAuthMode == .apiKey)

        defaults.set("nonsense", forKey: key)
        #expect(ContainerServiceSettings.controlAuthMode == .oauth)  // unknown → OAuth
    }
}

@Suite("SessionController — blank ANTHROPIC_API_KEY")
struct BlankAPIKeyTests {
    @Test func treatsEmptyOrWhitespaceAsBlankButKeepsRealKeys() {
        // A present-but-blank key (e.g. inherited empty from launchd) must be dropped — claude
        // prefers ANTHROPIC_API_KEY over OAuth and would 401 on an empty one.
        #expect(SessionController.isBlankAPIKey(""))
        #expect(SessionController.isBlankAPIKey("   "))
        #expect(SessionController.isBlankAPIKey("\n\t "))
        // Unset (nil) isn't blank — there's nothing to forward — and a real key is kept.
        #expect(!SessionController.isBlankAPIKey(nil))
        #expect(!SessionController.isBlankAPIKey("sk-ant-api03-xyz"))
    }
}

/// Minimal thread-safe box for capturing a value across the test's concurrent tasks.
final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func set(_ newValue: T) { lock.lock(); value = newValue; lock.unlock() }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
}
