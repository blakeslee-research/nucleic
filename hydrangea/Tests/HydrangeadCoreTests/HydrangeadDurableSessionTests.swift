import Foundation
import HydrangeaNode
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaWorkspaceRuntime
import HydrangeadControl
import Testing

@testable import HydrangeadCore

#if canImport(Glibc)
import Glibc
#endif

extension FakeAgents {
    /// `codexExec` plus a line per run in `env.log` with the provider key the run was started with
    /// (`unset` when the variable is absent from its environment).
    static let codexExecEnv = """
        #!/bin/sh
        d=$(dirname "$0")
        echo "$*" >> "$d/args.log"
        echo "key=${OPENAI_API_KEY-unset}" >> "$d/env.log"
        n=$(wc -l < "$d/args.log" | tr -d ' ')
        printf '%s\\n' '{"type":"thread.started","thread_id":"thread-fake-1"}' '{"type":"turn.started"}'
        printf '{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"pong %s"}}\\n' "$n"
        printf '%s\\n' '{"type":"turn.completed","usage":{"input_tokens":1,"cached_input_tokens":0,"output_tokens":1,"reasoning_output_tokens":0}}'
        """
}

/// D1 slice 5: a stored provider key reaches a cold run, sessions survive a daemon restart, the
/// node lists the daemon's sessions, and a session on rung 2 runs in its container.
@Suite(.serialized) struct HydrangeadDurableSessionTests {
    typealias Fixture = (
        daemon: HydrangeadDaemon, configuration: HydrangeadConfiguration, root: String
    )

    static func fixture(
        agents: FakeAgents.Directory, script: String = FakeAgents.codexExec,
        configure: (inout HydrangeadConfiguration) -> Void = { _ in }
    ) throws -> Fixture {
        let codex = try agents.install("codex", script: script)
        return HydrangeadSessionTests.daemon(
            agents: agents, executables: ["codexExec": codex], configure: configure)
    }

    static func texts(_ events: [ControlSessionEvent]) -> [String] {
        events.compactMap { entry in
            if case .assistantText(let chunk) = entry.event.kind { return chunk.text }
            return nil
        }
    }

    static func storeKey(_ configuration: HydrangeadConfiguration, _ key: String) throws {
        let directory = configuration.secretsDirectory
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent(
            "credential.\(CredentialKind.openAIAPIKey.rawValue)")
        try Data((key + "\n").utf8).write(to: file)
        chmod(file.path, 0o600)
    }

    // MARK: Credentials into a cold run

    @Test("a credential file under the rooted secrets lands in the fake CLI's environment, on every turn")
    func storedKeyReachesColdRuns() async throws {
        unsetenv("OPENAI_API_KEY")
        let agents = try FakeAgents.Directory()
        let (daemon, configuration, root) = try Self.fixture(
            agents: agents, script: FakeAgents.codexExecEnv)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try Self.storeKey(configuration, "sk-cold-run-1")
        let controller = daemon.sessionController
        let id = SessionID(rawValue: "S-key")
        _ = try await controller.start(
            ControlSessionStart(
                sessionID: id, backend: .codexExec, input: AgentInput(text: "first"),
                workdir: agents.url.path))
        _ = try await controller.readRuns(id, runs: 1)
        // The second turn is a resume: also a cold process, also carrying the key.
        try await controller.send(id, AgentInput(text: "second"))
        _ = try await controller.readRuns(id, runs: 2)
        #expect(
            agents.read("env.log").split(separator: "\n").map(String.init)
                == ["key=sk-cold-run-1", "key=sk-cold-run-1"])
        #expect(await controller.stop(id))
    }

    @Test("with no stored key the run keeps the daemon's own environment, and a backend's value wins")
    func noKeyChangesNothing() async throws {
        unsetenv("OPENAI_API_KEY")
        let agents = try FakeAgents.Directory()
        let (daemon, _, root) = try Self.fixture(agents: agents, script: FakeAgents.codexExecEnv)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let id = SessionID(rawValue: "S-nokey")
        _ = try await daemon.sessionController.start(
            ControlSessionStart(
                sessionID: id, backend: .codexExec, input: AgentInput(text: "x"),
                workdir: agents.url.path))
        _ = try await daemon.sessionController.readRuns(id, runs: 1)
        #expect(agents.read("env.log") == "key=unset\n")
        _ = await daemon.sessionController.stop(id)

        // The merge itself: what the spec sets stays, what it leaves out is filled, and a port
        // that holds nothing hands the spec back untouched.
        struct Keys: HydrangeaCredentialPort {
            func freshAccessToken(_ kind: CredentialKind) async -> String? { nil }
            func subscriptionPlan(_ kind: CredentialKind) async -> String? { nil }
            func agentEnvironment(for backend: BackendID, placement: WorkspacePlacement) async throws
                -> [String: String]
            { ["OPENAI_API_KEY": "from-port", "OTHER": "port"] }
        }
        let spec = ProcessSpec(
            executable: "x", args: ["a"], cwd: "/", env: ["OPENAI_API_KEY": "from-backend"],
            removeFromEnvironment: ["GONE"])
        let merged = try await HydrangeadCredentialEnvironment.merged(
            spec, credentials: Keys(), backend: .codexExec, placement: .host)
        #expect(merged.env == ["OPENAI_API_KEY": "from-backend", "OTHER": "port"])
        #expect(merged.args == ["a"] && merged.removeFromEnvironment == ["GONE"])
        let untouched = try await HydrangeadCredentialEnvironment.merged(
            spec, credentials: HydrangeadCredentialPort(), backend: .codexExec, placement: .host)
        #expect(untouched.env == spec.env)
    }

    /// A workspace port that records the specs it is asked to launch, then refuses.
    final class RecordingWorkspaces: HydrangeaWorkspaceExecPort, @unchecked Sendable {
        struct Refused: Error {}
        let lock = NSLock()
        var launches: [(ProcessSpec, WorkspacePlacement)] = []
        var serves = false

        func prepare(_ placement: WorkspacePlacement, session: SessionID, endpoint: ToolEndpointLease?)
            async throws -> PreparedWorkspace
        { PreparedWorkspace(placement: placement, workdir: "/w") }
        func launch(_ spec: ProcessSpec, in workspace: PreparedWorkspace, as user: WorkspaceUser?)
            async throws -> any ProcessHandle
        {
            lock.withLock { launches.append((spec, workspace.placement)) }
            throw Refused()
        }
        func attachRun(_ workspace: PreparedWorkspace, onLost: @escaping @Sendable () async -> Void)
            async -> WorkspaceRunAttachment?
        { nil }
        func release(_ workspace: PreparedWorkspace, attachment: WorkspaceRunAttachment?) async {}
        func diagnoseAbnormalExit(_ workspace: PreparedWorkspace) async -> WorkspaceExitDiagnosis? { nil }
        var servesContainers: Bool { serves }
    }

    @Test("a container launch carries the credential environment too, and the wrapper forwards the port's own answers")
    func containerLaunchCarriesKey() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hyd-keys-\(UUID().uuidString.prefix(8).lowercased())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("sk-box\n".utf8).write(
            to: directory.appendingPathComponent("credential.\(CredentialKind.openAIAPIKey.rawValue)"))
        let inner = RecordingWorkspaces()
        inner.serves = true
        let port = HydrangeadCredentialWorkspaces(
            inner: inner, credentials: HydrangeadCredentialPort(directory: directory),
            backend: .codexExec)
        #expect(port.servesContainers, "the wrapped port answers servesContainers as itself")
        let spec = ContainerSpec(
            name: "c", image: "i", mounts: [], workdir: "/w", env: [:], idleTimeout: 1,
            agentHomeStaging: "/s", agentHomeWritable: "/h")
        let workspace = try await port.prepare(
            .container(spec), session: SessionID(rawValue: "S-c"), endpoint: nil)
        await #expect(throws: RecordingWorkspaces.Refused.self) {
            _ = try await port.launch(
                ProcessSpec(executable: "codex", args: [], cwd: "/w"), in: workspace, as: nil)
        }
        let launched = try #require(inner.launches.first)
        #expect(launched.0.env == ["OPENAI_API_KEY": "sk-box"])
        guard case .container(let container) = launched.1 else {
            Issue.record("the launch was not placed in a container")
            return
        }
        #expect(container.name == "c")
    }

    // MARK: The session store

    @Test("the store keeps a session and the latest events, trims the file, skips a torn line and names files safely")
    func storeRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hyd-store-\(UUID().uuidString.prefix(8).lowercased())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = HydrangeadSessionStore(directory: directory, backlog: 3, onFailure: { _ in })
        // An id can never name a path.
        let awkward = SessionID(rawValue: "../etc/passwd")
        #expect(HydrangeadSessionStore.fileStem(awkward) == "%2E%2E%2Fetc%2Fpasswd")
        let id = SessionID(rawValue: "S-store")
        let started = Date(timeIntervalSince1970: 1_700_000_000.25)
        let session = HydrangeadStoredSession(
            sessionID: id, backend: .codexExec, worktree: "/w", model: "m", effort: "high",
            title: "hello", nativeSessionID: "native-1", startedAt: started)
        store.save(session)
        store.save(
            HydrangeadStoredSession(
                sessionID: awkward, backend: .grok, worktree: "/x", startedAt: started.addingTimeInterval(1)))
        for cursor in 1...10 {
            store.append(
                ControlSessionEvent(
                    cursor: UInt64(cursor),
                    event: AgentEvent(
                        sessionID: id, seq: UInt64(cursor), at: started, backend: .codexExec,
                        nativeType: nil, kind: .assistantText(
                            TextChunk(messageID: "m\(cursor)", text: "t\(cursor)", isPartial: false)))),
                for: id)
        }
        // Appending past twice the backlog trimmed the file already.
        let lines = try String(contentsOf: store.eventsURL(id), encoding: .utf8)
            .split(separator: "\n")
        #expect(lines.count <= 6)
        // A crash cut the last line short.
        let handle = try FileHandle(forWritingTo: store.eventsURL(id))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"cursor":11,"event":{"sess"#.utf8))
        try handle.close()

        let loaded = store.load()
        #expect(loaded.map(\.session.sessionID) == [id, awkward])
        let first = try #require(loaded.first)
        #expect(first.session == session)
        #expect(first.events.map(\.cursor) == [8, 9, 10], "the latest three events, in order")
        // The file was rewritten to what was kept.
        let again = HydrangeadSessionStore(directory: directory, backlog: 3, onFailure: { _ in })
        #expect(again.load().first?.events.map(\.cursor) == [8, 9, 10])
        #expect(try String(contentsOf: store.eventsURL(id), encoding: .utf8).split(separator: "\n").count == 3)
        // Private to the daemon.
        let mode = try FileManager.default.attributesOfItem(atPath: store.recordURL(id).path)[.posixPermissions]
            as? Int
        #expect(mode == 0o600)
        let directoryMode = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions]
            as? Int
        #expect(directoryMode == 0o700)
        store.remove(id)
        #expect(again.load().map(\.session.sessionID) == [awkward])
    }

    // MARK: Restart

    @Test("a daemon restart keeps the session resumable with its events, and the next input resumes the provider's session")
    func restartInProcess() async throws {
        let agents = try FakeAgents.Directory()
        let (first, configuration, root) = try Self.fixture(agents: agents)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await first.start()
        let id = SessionID(rawValue: "S-durable")
        _ = try await first.sessionController.start(
            ControlSessionStart(
                sessionID: id, backend: .codexExec, input: AgentInput(text: "first"),
                workdir: agents.url.path, model: "gpt-fake"))
        let before = try await first.sessionController.readRuns(id, runs: 1)
        let startedAt = try #require(await first.sessionController.list().first).startedAt
        await first.stop()
        // The daemon went down under the session: it is resumable, not finished.
        #expect(await first.sessionController.list().map(\.state) == [.resumable])

        // Restart: a new daemon over the same state directory.
        let second = HydrangeadDaemon(configuration: configuration)
        try await second.start()
        defer { Task { await second.stop() } }
        let controller = second.sessionController
        let listed = await controller.list()
        #expect(listed.map(\.sessionID) == [id])
        #expect(listed.map(\.state) == [.resumable])
        #expect(listed.first?.startedAt == startedAt)
        #expect(await second.sessions.activeCount == 1)
        // The events from before the restart, under the cursors they had.
        let page = try await controller.events(ControlSessionEventsRequest(sessionID: id))
        #expect(page.events == before)
        #expect(!page.finished && page.missed == nil)

        // The next input resumes the provider's session (with the model the session was started
        // with) and its events continue the cursors.
        try await controller.send(id, AgentInput(text: "second"))
        #expect(await controller.list().map(\.state) == [.running])
        let after = try await controller.readRuns(id, runs: 2)
        #expect(after.map(\.cursor) == Array(1...UInt64(after.count)))
        #expect(Array(after.prefix(before.count)) == before)
        #expect(Self.texts(after) == ["pong 1", "pong 2"])
        let lines = agents.read("args.log").split(separator: "\n").map(String.init)
        #expect(lines.count == 2)
        #expect(!lines[0].contains("resume"))
        #expect(lines[1].contains("resume thread-fake-1") && lines[1].contains("second"))
        #expect(lines[1].contains("-m gpt-fake"))

        // Stopping finishes it for good, and that survives another restart.
        #expect(await controller.stop(id))
        await second.stop()
        let third = HydrangeadDaemon(configuration: configuration)
        try await third.start()
        defer { Task { await third.stop() } }
        #expect(await third.sessionController.list().map(\.state) == [.finished])
        let last = try await third.sessionController.events(
            ControlSessionEventsRequest(sessionID: id))
        #expect(last.finished && last.events.map(\.cursor) == after.map(\.cursor))
        do {
            try await third.sessionController.send(id, AgentInput(text: "gone"))
            Issue.record("input to a stopped session succeeded")
        } catch let error as ControlError {
            #expect(error.code == .unknownSession)
        }
    }

    @Test("the stored files are private to the daemon, under the node's rooted persistence")
    func storedFilesAreRooted() async throws {
        let agents = try FakeAgents.Directory()
        let (daemon, configuration, root) = try Self.fixture(agents: agents)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let id = SessionID(rawValue: "S-files")
        _ = try await daemon.sessionController.start(
            ControlSessionStart(
                sessionID: id, backend: .codexExec, input: AgentInput(text: "hi"),
                workdir: agents.url.path))
        _ = try await daemon.sessionController.readRuns(id, runs: 1)
        #expect(
            configuration.sessionsDirectory.path
                == configuration.stateDirectory + "/node/hydrangea/sessions")
        let names = try FileManager.default.contentsOfDirectory(
            atPath: configuration.sessionsDirectory.path).sorted()
        #expect(names == ["S-files.events.jsonl", "S-files.session.json"])
        for name in names {
            let mode = try FileManager.default.attributesOfItem(
                atPath: configuration.sessionsDirectory.appendingPathComponent(name).path)[
                    .posixPermissions] as? Int
            #expect(mode == 0o600, "\(name) is \(String(describing: mode))")
        }
        let record = try ProtocolJSON.decode(
            HydrangeadStoredSession.self,
            from: Data(
                contentsOf: configuration.sessionsDirectory.appendingPathComponent("S-files.session.json")))
        #expect(record.nativeSessionID == "thread-fake-1" && record.title == "hi")
        #expect(record.finishedAt == nil)
        _ = await daemon.sessionController.stop(id)
    }

    @Test("a record a crash left behind (no stop, no shutdown) comes back resumable and resumes its native session")
    func crashLeftover() async throws {
        let agents = try FakeAgents.Directory()
        let (daemon, configuration, root) = try Self.fixture(agents: agents)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let id = SessionID(rawValue: "S-crashed")
        let store = HydrangeadSessionStore(
            directory: configuration.sessionsDirectory, backlog: configuration.sessions.eventBacklog)
        store.save(
            HydrangeadStoredSession(
                sessionID: id, backend: .codexExec, worktree: agents.url.path,
                nativeSessionID: "native-from-before", startedAt: Date(timeIntervalSince1970: 1_700_000_000)))
        store.append(
            ControlSessionEvent(
                cursor: 41,
                event: AgentEvent(
                    sessionID: id, seq: 7, at: Date(timeIntervalSince1970: 1_700_000_001),
                    backend: .codexExec, nativeType: nil,
                    kind: .assistantText(
                        TextChunk(messageID: "m1", text: "before the crash", isPartial: false)))),
            for: id)
        // A record for a backend this build no longer serves, and a corrupt file.
        store.save(
            HydrangeadStoredSession(
                sessionID: SessionID(rawValue: "S-gone"), backend: .grok, worktree: agents.url.path,
                startedAt: Date(timeIntervalSince1970: 1_700_000_100)))
        try Data("not json".utf8).write(
            to: configuration.sessionsDirectory.appendingPathComponent("junk.session.json"))

        try await daemon.start()
        defer { Task { await daemon.stop() } }
        let controller = daemon.sessionController
        #expect(await controller.list().map(\.state) == [.resumable, .resumable])
        let page = try await controller.events(ControlSessionEventsRequest(sessionID: id))
        #expect(page.events.map(\.cursor) == [41])
        try await controller.send(id, AgentInput(text: "carry on"))
        let after = try await controller.readRuns(id, runs: 1)
        #expect(after.first?.cursor == 41, "the cursors continue past the stored ones")
        #expect(after.dropFirst().first?.cursor == 42)
        let line = try #require(agents.read("args.log").split(separator: "\n").first)
        #expect(line.contains("resume native-from-before"))
        _ = await controller.stop(id)
    }

    @Test("over the real control socket: a client's session outlives the daemon's restart")
    func restartOverTheSocket() async throws {
        let agents = try FakeAgents.Directory()
        let (first, configuration, root) = try Self.fixture(agents: agents)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await first.start()
        var client = try await HydrangeadControlClient.connect(
            path: configuration.controlSocketPath, client: "tests")
        let id = try await client.startSession(
            ControlSessionStart(
                backend: .codexExec, input: AgentInput(text: "ping"), workdir: agents.url.path))
        var cursor: UInt64 = 0
        var tags: [String] = []
        for _ in 0..<20 where !tags.contains("runFinished") {
            let page = try await client.sessionEvents(id, after: cursor, waitSeconds: 2)
            tags += page.events.map(\.event.kind.tag)
            cursor = page.next
        }
        #expect(tags.contains("runFinished"))
        client.close()
        await first.stop()

        let second = HydrangeadDaemon(configuration: configuration)
        try await second.start()
        defer { Task { await second.stop() } }
        client = try await HydrangeadControlClient.connect(
            path: configuration.controlSocketPath, client: "tests")
        defer { client.close() }
        let sessions = try await client.sessions()
        #expect(sessions.map(\.sessionID) == [id])
        #expect(sessions.map(\.state) == [.resumable])
        // The old cursor still reads: nothing new yet, and nothing was missed.
        let quiet = try await client.sessionEvents(id, after: cursor)
        #expect(quiet.events.isEmpty && quiet.next == cursor && quiet.missed == nil && !quiet.finished)
        try await client.sendInput(id, AgentInput(text: "again"))
        var turns = 0
        for _ in 0..<20 where turns < 1 {
            let page = try await client.sessionEvents(id, after: cursor, waitSeconds: 2)
            turns += page.events.filter { $0.event.kind.tag == "runFinished" }.count
            cursor = page.next
        }
        #expect(turns == 1)
        let lines = agents.read("args.log").split(separator: "\n").map(String.init)
        #expect(lines.count == 2 && lines[1].contains("resume thread-fake-1"))
        #expect(try await client.sessions().map(\.state) == [.running])
        #expect(try await client.stopSession(id))
        #expect(try await client.sessions().map(\.state) == [.finished])
    }

    // MARK: The node's view

    @Test("the node's session summaries carry the daemon's sessions, before and after a restart")
    func nodeObservation() async throws {
        let agents = try FakeAgents.Directory()
        let (first, configuration, root) = try Self.fixture(agents: agents)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let controller = first.sessionController
        let observation = HydrangeadNodeObservation(
            hostInfo: HostInfo(hostID: "h", hostName: "test-host"), kind: .cloud,
            controller: controller)
        #expect(await observation.sessionSummaries().isEmpty)
        let id = SessionID(rawValue: "S-node-0001")
        _ = try await controller.start(
            ControlSessionStart(
                sessionID: id, backend: .codexExec, input: AgentInput(text: "Fix the build\nplease"),
                workdir: agents.url.path, model: "gpt-fake", effort: "low"))
        _ = try await controller.readRuns(id, runs: 1)
        var summaries = await observation.sessionSummaries()
        let summary = try #require(summaries.first)
        #expect(summaries.count == 1)
        #expect(summary.sessionID == id && summary.backend == .codexExec)
        #expect(summary.status == .awaitingInput && summary.disposition == .completed)
        #expect(summary.title == "Fix the build")
        #expect(summary.model == "gpt-fake" && summary.effort == "low")
        #expect(summary.worktreePath == agents.url.path)
        #expect(summary.projectName == agents.url.lastPathComponent)
        #expect(summary.lastSeq > 0 && summary.pendingApprovalCount == 0)
        let snapshot = try #require(await observation.sessionSnapshot(id, sinceSeq: nil))
        #expect(snapshot.summary == summary)
        #expect(snapshot.recentEvents.contains { $0.kind.tag == "runFinished" })
        #expect(snapshot.cursor == summary.lastSeq)
        let transcript = try #require(await observation.transcriptBatch(id, afterSeq: 0))
        #expect(transcript.events.count == snapshot.recentEvents.count)
        let tail = try #require(await observation.transcriptBatch(id, afterSeq: summary.lastSeq))
        #expect(tail.events.isEmpty)
        #expect(await observation.sessionSnapshot(SessionID(rawValue: "nope"), sinceSeq: nil) == nil)

        // The daemon goes down: the same session is listed after the restart, still usable.
        await first.stop()
        let second = HydrangeadDaemon(configuration: configuration)
        try await second.start()
        defer { Task { await second.stop() } }
        let restarted = HydrangeadNodeObservation(
            hostInfo: HostInfo(hostID: "h", hostName: "test-host"), kind: .cloud,
            controller: second.sessionController)
        summaries = await restarted.sessionSummaries()
        #expect(summaries.map(\.sessionID) == [id])
        #expect(summaries.first?.status == .awaitingInput)
        #expect(summaries.first?.lastSeq == summary.lastSeq)
        #expect(summaries.first?.title == "Fix the build")
        _ = await second.sessionController.stop(id)
        #expect(await restarted.sessionSummaries().first?.status == .finished)
        // A host with no controller describes none.
        #expect(
            await HydrangeadNodeObservation(
                hostInfo: HostInfo(hostID: "h", hostName: "x"), kind: .cloud, controller: nil)
                .sessionSummaries().isEmpty)
    }

    @Test("the started node serves the sessions through its host delegate")
    func nodeCarriesSessions() async throws {
        let agents = try FakeAgents.Directory()
        let (daemon, _, root) = try Self.fixture(agents: agents)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try await daemon.start()
        defer { Task { await daemon.stop() } }
        let id = SessionID(rawValue: "S-node-2")
        _ = try await daemon.sessionController.start(
            ControlSessionStart(sessionID: id, backend: .codexExec, workdir: agents.url.path))
        // The delegate the daemon handed its node is the one over its controller.
        let delegate = HydrangeadNodeObservation(
            hostInfo: HostInfo(hostID: "h", hostName: "x"), kind: .cloud,
            controller: daemon.sessionController)
        #expect(await delegate.sessionSummaries().map(\.status) == [.idle])
        #expect(daemon.startedNode != nil)
        _ = await daemon.sessionController.stop(id)
    }

    // MARK: Container placement

    @Test("the placement's spec names the session's container, mounts the worktree where it is, and keeps the socket path short")
    func placementSpec() {
        let configuration = HydrangeadConfiguration(
            stateDirectory: "/var/lib/hydrangead", runtimeDirectory: "/run/hydrangead",
            naming: .init(prefix: "hydtest"))
        let placement = HydrangeadSessionPlacement(configuration: configuration)
        let id = SessionID(rawValue: "AAAAAAAA-1111-2222-3333-444444444444")
        let spec = placement.containerSpec(for: id, worktree: "/srv/work/repo")
        #expect(spec.name == configuration.naming.workspaceNaming.sessionContainer(for: id))
        #expect(spec.name == "hydtest-aaaaaaaa")
        #expect(spec.image == configuration.workspaces.image)
        #expect(spec.role == .sessionContainer)
        #expect(spec.mounts == [.init(host: "/srv/work/repo", container: "/srv/work/repo", readOnly: false)])
        #expect(spec.workdir == "/srv/work/repo")
        #expect(spec.idleTimeout == configuration.policy.defaultIdleTimeoutSeconds)
        let socket = spec.relayedSocket(named: WorkspaceGuestContract.controlSocketName)
        #expect(socket?.hostPath == "/run/hydrangead/ws/hydtest-aaaaaaaa.sock")
        #expect((socket?.hostPath.utf8.count ?? 999) < 104, "sun_path")
        #expect(spec.relayedControlSocketPath == socket?.hostPath)
    }

    @Test("a shell-only daemon places no session in a container")
    func shellOnlyRunsOnTheHost() async throws {
        let agents = try FakeAgents.Directory()
        let (daemon, _, root) = try Self.fixture(agents: agents)
        defer { try? FileManager.default.removeItem(atPath: root) }
        #expect(daemon.containerProvider == nil)
        #expect(!daemon.sessionController.placesInContainers)
        let id = SessionID(rawValue: "S-host")
        _ = try await daemon.sessionController.start(
            ControlSessionStart(
                sessionID: id, backend: .codexExec, input: AgentInput(text: "x"),
                workdir: agents.url.path))
        _ = try await daemon.sessionController.readRuns(id, runs: 1)
        #expect(agents.read("args.log").isEmpty == false, "it ran on the host")
        #expect(await daemon.sessionController.stop(id))
    }
}

#if os(Linux)
extension HydrangeadDurableSessionTests {
    @Test("on rung 2 a session runs through the container provider, never on the host")
    func rungTwoPlacesSessions() async throws {
        let agents = try FakeAgents.Directory()
        let codex = try agents.install("codex", script: FakeAgents.codexExec)
        let base = "/tmp/hyd-\(UUID().uuidString.prefix(8).lowercased())"
        defer { try? FileManager.default.removeItem(atPath: base) }
        let host = try FakeHostRoot()
        defer { host.remove() }
        var configuration = host.configuration(under: base)
        configuration.plugins.executables = ["codexExec": codex]
        let daemon = HydrangeadDaemon(configuration: configuration)
        #expect(daemon.containerProvider != nil)
        #expect(daemon.sessionController.placesInContainers)
        let id = SessionID(rawValue: "BBBBBBBB-1111-0000-0000-000000000001")
        _ = try await daemon.sessionController.start(
            ControlSessionStart(
                sessionID: id, backend: .codexExec, input: AgentInput(text: "x"),
                workdir: agents.url.path))
        // The runtime here is /bin/sh, so the container cannot come up: the run fails where the
        // container is brought up, and the agent CLI was not run on the host instead.
        let events = try await daemon.sessionController.events(
            ControlSessionEventsRequest(sessionID: id, waitSeconds: 20)).events
        #expect(
            events.contains { $0.event.kind.tag == "error" || $0.event.kind.tag == "runFinished" },
            "events: \(events.map(\.event.kind.tag))")
        #expect(agents.read("args.log").isEmpty, "the agent never ran on the host")
        // The container belongs to the session in the table the gate and teardown read.
        let name = configuration.naming.workspaceNaming.sessionContainer(for: id)
        #expect(await daemon.sessions.record(id)?.workspaces.contains(name) == true)
        _ = await daemon.sessionController.stop(id)
        await daemon.toolServer.stop()
    }

    @Test(
        "under real crun, one session turn execs in its own container with the stored key, and stop removes the container",
        .enabled(if: RealContainers.available))
    func sessionExecInItsContainer() async throws {
        unsetenv("OPENAI_API_KEY")
        let base = "/tmp/hyd-\(UUID().uuidString.prefix(8).lowercased())"
        defer { try? FileManager.default.removeItem(atPath: base) }
        let host = try FakeHostRoot()
        defer { host.remove() }
        let busybox = try #require(RealContainers.busybox)
        let template = base + "/rootfs-busybox"
        let fm = FileManager.default
        for directory in ["/bin", "/usr/local/bin", "/tmp"] {
            try fm.createDirectory(atPath: template + directory, withIntermediateDirectories: true)
        }
        try fm.copyItem(atPath: busybox, toPath: template + "/bin/busybox")
        for applet in ["sh", "cat", "id", "wc", "tr", "echo", "dirname", "test", "mkdir", "ls", "sleep"] {
            try fm.createSymbolicLink(
                atPath: template + "/bin/" + applet, withDestinationPath: "busybox")
        }
        // The worktree is mounted at its own path, so the fake can log there for the test to read.
        let worktree = base + "/work"
        try fm.createDirectory(atPath: worktree, withIntermediateDirectories: true)
        let fake = """
            #!/bin/sh
            d="\(worktree)"
            echo "$*" >> "$d/args.log"
            echo "key=${OPENAI_API_KEY-unset}" >> "$d/env.log"
            id -u >> "$d/uid.log"
            cat /proc/self/cgroup >> "$d/cgroup.log"
            test -S /run/hydrangea/control.sock && echo socket >> "$d/socket.log"
            n=$(wc -l < "$d/args.log" | tr -d ' ')
            printf '%s\\n' '{"type":"thread.started","thread_id":"thread-box-1"}' '{"type":"turn.started"}'
            printf '{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"pong %s"}}\\n' "$n"
            printf '%s\\n' '{"type":"turn.completed","usage":{"input_tokens":1,"cached_input_tokens":0,"output_tokens":1,"reasoning_output_tokens":0}}'
            """
        let script = template + "/usr/local/bin/codex"
        try fake.write(toFile: script, atomically: true, encoding: .utf8)
        chmod(script, 0o755)

        let parent = "/d1s5-test-\(getpid())"
        defer { rmdir("/sys/fs/cgroup" + parent) }
        var configuration = host.configuration(under: base, cgroupParent: parent, runtime: "crun")
        configuration.workspaces.cgroupMount = "/sys/fs/cgroup"
        configuration.workspaces.image = "busybox"
        configuration.workspaces.rootfsDirectories = ["busybox": template]
        configuration.plugins.executables = ["codexExec": "/usr/local/bin/codex"]
        configuration.workdir = worktree
        try Self.storeKey(configuration, "sk-in-the-box")
        let daemon = HydrangeadDaemon(configuration: configuration)
        #expect(daemon.containerProvider != nil)
        try await daemon.start()

        let id = SessionID(rawValue: "CCCCCCCC-5555-0000-0000-000000000005")
        let name = configuration.naming.workspaceNaming.sessionContainer(for: id)
        let controller = daemon.sessionController
        _ = try await controller.start(
            ControlSessionStart(
                sessionID: id, backend: .codexExec, input: AgentInput(text: "in the box"),
                workdir: worktree))
        let events = try await controller.readRuns(id, runs: 1)
        func logged(_ file: String) -> String {
            (try? String(contentsOfFile: worktree + "/" + file, encoding: .utf8)) ?? ""
        }
        let failures = events.compactMap { entry -> String? in
            if case .error(let error) = entry.event.kind { return error.message }
            return nil
        }
        #expect(
            Self.texts(events) == ["pong 1"],
            "events: \(events.map(\.event.kind.tag)); errors: \(failures); \(logged("args.log"))")
        // It ran in the container, as the engine's exec, with the stored key and the control socket.
        #expect(logged("env.log") == "key=sk-in-the-box\n")
        #expect(logged("uid.log") == "0\n")
        #expect(logged("cgroup.log").hasPrefix("0::/exec-"), "\(logged("cgroup.log"))")
        #expect(logged("socket.log") == "socket\n")
        #expect(await daemon.hostKernel.engine.list() == [name])
        #expect(await daemon.gate?.status(container: name) != nil, "the gate holds the container")
        #expect(await daemon.sessions.record(id)?.workspaces.contains(name) == true)

        // A later turn resumes the provider's session in the same container.
        try await controller.send(id, AgentInput(text: "again"))
        let both = try await controller.readRuns(id, runs: 2)
        #expect(Self.texts(both) == ["pong 1", "pong 2"])
        #expect(logged("args.log").split(separator: "\n").last?.contains("resume thread-box-1") == true)

        // Stop removes the session's container with the session.
        #expect(await controller.stop(id))
        #expect(await daemon.hostKernel.engine.list().isEmpty)
        await daemon.stop()
        #expect(access("/sys/fs/cgroup\(parent)/\(name)", F_OK) != 0)
    }
}
#endif
