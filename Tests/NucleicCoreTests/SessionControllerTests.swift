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

    // MARK: Companion item E1: the order of turn setup (fix 3)

    #if !os(Windows)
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

    #if !os(Linux) && !os(Windows)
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

    #endif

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

    private func waitFor(timeoutMs: Int = 3000, _ predicate: @Sendable () async -> Bool) async {
        var elapsed = 0
        while await predicate() == false && elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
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

}

@Suite("SessionStatus — state machine")
struct SessionStatusTests {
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

@Suite("SessionController — sandbox .claude.json seed")
struct ClaudeConfigSeedTests {
    private func object(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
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

    #endif
}

@Suite("ContainerServiceSettings — control auth mode", .isolatedContainerSettings)
struct ControlAuthModeTests {
}

@Suite("SessionController — blank ANTHROPIC_API_KEY")
struct BlankAPIKeyTests {
}

/// Minimal thread-safe box for capturing a value across the test's concurrent tasks.
final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func set(_ newValue: T) { lock.lock(); value = newValue; lock.unlock() }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
}
