import Foundation
import Testing
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport

@testable import NucleicCore

/// H2-G0 (session storage hardening plan, section 3.3.15): a data root a newer build stamped starts
/// no turn and no container, by any path. The behaviour cases drive each kind of turn start on a
/// controller whose sessions root is registered read-only (and, to prove the gate refuses nothing
/// else, writable); the app cases drive the store's own event paths and the standby prewarm on a
/// root stamped newer; the source cases pin the gate's place so a new ungated entry point fails here.
@Suite("Read-only data root: no turn starts")
struct ReadOnlyTurnGateTests {
    private static let now = Date(timeIntervalSince1970: 1_700_000_000)
    private static let newer = DataRootFormatVersion.Verdict.readOnly(
        version: 999, writtenBy: "newer (1)")
    private static let refusalText =
        DataRootReadOnlyError(foundVersion: 999, writtenBy: "newer (1)").errorDescription

    /// Each kind of turn start the controller offers.
    enum Entry: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case start, resume, conversationalSend, nonConversationalSend, queueFlush
        case resumeAfterHandoff, prewarm
        /// The call `AppStore`'s Monitor and Obsidian sinks and the lock-wait recovery make: a
        /// silent send, today reached without any `requireWritable()` (section 3.3.13's table).
        case eventSinkSend

        var testDescription: String { rawValue }

        var conversational: Bool {
            switch self {
            case .conversationalSend, .queueFlush, .resumeAfterHandoff, .eventSinkSend: true
            case .start, .resume, .nonConversationalSend, .prewarm: false
            }
        }

        var backendSessionID: String? {
            switch self {
            case .resume, .resumeAfterHandoff: "native-1"
            default: nil
            }
        }

        /// What reaching the backend once looks like on a writable root.
        var writableCalls: [String] {
            switch self {
            case .start, .conversationalSend, .eventSinkSend: ["start"]
            case .resume: ["resume"]
            case .nonConversationalSend: ["send"]
            case .queueFlush: ["start", "start"]
            case .resumeAfterHandoff: ["resumeAt"]
            case .prewarm: []
            }
        }

        /// The calls a read-only root still shows: only the queue flush's first turn, which ran
        /// while the root was writable.
        var readOnlyCalls: [String] { self == .queueFlush ? ["start"] : [] }

        /// Whether the refusal is thrown to the caller (a send) rather than recorded as the turn's
        /// error event. (The handoff returns its refusal instead; the test treats it on its own.)
        var throwsRefusal: Bool {
            switch self {
            case .conversationalSend, .nonConversationalSend, .eventSinkSend: true
            default: false
            }
        }
    }

    // MARK: Behaviour

    @Test(arguments: Entry.allCases)
    func everyTurnStartRefusesOnANewerRoot(_ entry: Entry) async throws {
        let rig = try Self.makeRig(for: entry, verdict: Self.newer)
        defer { rig.cleanup() }
        let driven = try await Self.drive(entry, rig: rig, verdict: Self.newer)

        if entry == .prewarm {
            // The controller's own check only: this rig's transcript lies under the registered
            // sessions root. The production prewarm's transcript does not, and is covered by
            // `theStandbyPrewarmPreparesNothingOnlyOnAReadOnlyRoot`.
            #expect(driven.prewarmed == false)
        } else if entry == .resumeAfterHandoff {
            // Returned to the caller like a refused session home, so the transfer log does not
            // say the paused turn continued; nothing is recorded as an errored run.
            let refusal = try #require(driven.thrown)
            #expect(SessionController.refusesCheckpoint(refusal))
            // The caller words it as `(refusal as? LocalizedError)?.errorDescription
            // ?? String(describing: refusal)`.
            #expect((refusal as? LocalizedError)?.errorDescription ?? String(describing: refusal)
                == Self.refusalText)
            #expect(await Self.errorMessages(rig.controller).isEmpty)
            #expect(await Self.userTexts(rig.controller).isEmpty)
        } else if entry.throwsRefusal {
            let thrown = try #require(driven.thrown as? DataRootReadOnlyError)
            #expect(thrown == DataRootReadOnlyError(foundVersion: 999, writtenBy: "newer (1)"))
            #expect(thrown.errorDescription == Self.refusalText)
            // Refused before the echo and before the queue.
            #expect(await Self.userTexts(rig.controller).isEmpty)
            #expect(await rig.controller.snapshot.session.queuedMessages.isEmpty)
        } else {
            #expect(driven.thrown == nil)
            // The refused turn's own error event is the positive signal that it ran its course.
            #expect(await Self.until { await Self.errorMessages(rig.controller).contains(Self.refusalText ?? "") })
        }
        // Every path above has ended its turn (or never began one); the controller settling
        // between turns is the positive signal, after which a backend call that a refusal failed
        // to stop would show.
        #expect(await Self.until { await rig.controller.snapshot.isBetweenTurns })
        #expect(rig.backend.recorded == entry.readOnlyCalls)
        // No preparation got past the container spec: the MCP resolution that follows it never ran
        // for a refused turn (the queue flush's one is its first, writable, turn).
        #expect(rig.resolver.resolutions == (entry == .queueFlush ? 1 : 0))
    }

    @Test(arguments: Entry.allCases)
    func aWritableRootStartsEachExactlyOnce(_ entry: Entry) async throws {
        let rig = try Self.makeRig(for: entry, verdict: .writable)
        defer { rig.cleanup() }
        let driven = try await Self.drive(entry, rig: rig, verdict: .writable)

        #expect(driven.thrown == nil)
        if entry == .prewarm {
            #expect(driven.prewarmed == true)
        } else {
            #expect(await Self.until { rig.backend.recorded == entry.writableCalls })
        }
        // No signal says "nothing further happens"; the controller settling between turns is the
        // nearest one, and the count is read after it.
        #expect(await Self.until { await rig.controller.snapshot.isBetweenTurns })
        #expect(rig.backend.recorded == entry.writableCalls)
        #expect(await !Self.errorMessages(rig.controller).contains(Self.refusalText ?? ""))
    }

    // MARK: Behaviour: the app

    /// The production prewarm: its transcript is a temporary copy outside the registered sessions
    /// root, so the controller's check sees a writable folder and only the store's own verdict
    /// stops it. Without the guard in `prepareStandbyBackend` the read-only case yields a run spec.
    /// The writable case is the control: this fixture does prepare a standby.
    @Test(arguments: [true, false]) @MainActor
    func theStandbyPrewarmPreparesNothingOnlyOnAReadOnlyRoot(readOnly: Bool) async throws {
        let rig = try await Self.makeStoreRig(readOnly: readOnly)
        defer { rig.cleanup() }
        let identity = AgentPrewarmIdentity(
            sessionID: rig.peerSession, ownerGeneration: 1, workspaceGeneration: 1,
            transcriptCursor: 0, worktree: rig.repo.root, nativePath: "", nativeRevision: "",
            backendSessionID: "native-1")

        let prepared = try await rig.store.prepareStandbyBackend(identity)
        #expect((prepared != nil) == !readOnly)
        // Nothing prepared means nothing for `AgentPrewarmPolicy` to start; the backend saw no call.
        #expect(rig.backend.recorded.isEmpty)
    }

    /// Section 3.3.15's app-level case. The supervisor's launch recovery runs through
    /// `loadSessions` (its inline maintenance tail hands the interrupted worker back to the
    /// supervisor), and the Monitor and Obsidian sinks through their real closures; each ends in
    /// a silent `sendInput`, which a read-only root refuses.
    /// Not driven from here: `LockWaitRecoveryMonitor.finish` and `deliverMeshMessages` (each needs
    /// a running turn or a mesh peer). Both end in the same `sendInput`, which the controller-level
    /// `eventSinkSend` entry above covers.
    @Test @MainActor func aReadOnlyStoreStartsNoTurnFromItsEventPaths() async throws {
        let rig = try await Self.makeStoreRig(readOnly: true)
        defer { rig.cleanup() }
        let before = try Data(contentsOf: rig.supervisorTranscript)

        await Self.driveEventPaths(rig)

        // The recovery reached the supervisor (nothing else hydrates it) and the sinks found its
        // controller, yet no backend call of any kind was made. Every path above is awaited to its
        // end, so no pause is needed.
        #expect(rig.store.hasControllerForTesting(rig.supervisor))
        #expect(rig.backend.recorded.isEmpty)
        #expect(await rig.store.liveSnapshot(rig.supervisor)?.isBetweenTurns == true)
        #expect(try Data(contentsOf: rig.supervisorTranscript) == before)
    }

    /// The control for the test above: on a writable root the same paths do reach the backend.
    @Test @MainActor func aWritableStoreStartsTurnsFromItsEventPaths() async throws {
        let rig = try await Self.makeStoreRig(readOnly: false)
        defer { rig.cleanup() }
        let backend = rig.backend
        let store = rig.store
        let supervisor = rig.supervisor

        await Self.driveEventPaths(rig)

        #expect(await Self.until { !backend.recorded.isEmpty })
        // Settle before the temporary root goes.
        _ = await Self.until { await store.liveSnapshot(supervisor)?.isBetweenTurns == true }
    }

    // MARK: Source

    private static let controllerPath = "Sources/NucleicCore/SessionController.swift"
    private static let backendCalls = ["backend.start(", "backend.resume(", "backend.send("]

    @Test func theGateIsTheFirstStepOfPreparation() throws {
        let functions = try Self.memberFunctions(in: Self.source(Self.controllerPath))
        func body(_ name: String) throws -> String {
            let matches = functions.filter { $0.name == name }
            try #require(matches.count == 1, "expected one function named \(name)")
            return matches[0].body
        }
        func expectOrder(in name: String, _ first: String, before later: String) throws {
            let text = try body(name)
            let a = try #require(text.range(of: first)?.lowerBound, "\(name): missing \(first)")
            let b = try #require(text.range(of: later)?.lowerBound, "\(name): missing \(later)")
            #expect(a < b, "\(name): \(first) must come before \(later)")
        }
        let gate = "readOnlyDataRootRefusal()"
        try expectOrder(in: "prepareTurn", gate, before: "syncParentBeforeRestart(")
        try expectOrder(in: "prepareTurn", gate, before: "preparedContainerSpec(")
        try expectOrder(in: "preparedContainerSpec", gate, before: "cloudflaredSSHHost()")
        try expectOrder(in: "preparedContainerSpec", gate, before: "containerSpec(cloudflaredSSHHost:")
        try expectOrder(in: "sendInput", gate, before: "pendingQueue.append(")
        try expectOrder(in: "sendInput", gate, before: "startConversationalTurn(")
        try expectOrder(in: "sendInput", gate, before: "backend.send(")
        // The prewarm reaches the spec only through the gated builder.
        try expectOrder(in: "preparedPrewarmRunSpec", "preparedContainerSpec(", before: "preparedMCPLaunchSpec(")
        // Both refusal sites store the refusal the refused stream reports.
        #expect(try body("refusedTurnStream").contains("readOnlyRefusalForTurn"))
    }

    @Test func theRefusalIsReturnedByTheHandoffAndSkipsTheLoginReadBack() throws {
        let functions = try Self.memberFunctions(in: Self.source(Self.controllerPath))
        func body(_ name: String) throws -> String {
            let matches = functions.filter { $0.name == name }
            try #require(matches.count == 1, "expected one function named \(name)")
            return matches[0].body
        }
        // The handoff returns the refusal like a refused session home.
        #expect(try body("refusesCheckpoint").contains("ReadOnlyTurnRefusal"))
        // A refused prewarm spends its refusal here: no turn follows to clear the flag.
        #expect(try body("preparedPrewarmRunSpec").contains("readOnlyRefusalForTurn = nil"))
        // No agent ran on a read-only root, so no login is adopted from a session home.
        let finish = try body("finishRun")
        let gate = try #require(finish.range(of: "readOnlyDataRootRefusal()")?.lowerBound)
        for readBack in ["syncCodexLoginBack()", "syncGrokLoginBack()"] {
            let at = try #require(finish.range(of: readBack)?.lowerBound, "finishRun: missing \(readBack)")
            #expect(gate < at, "finishRun: \(readBack) must follow the read-only check")
        }
        // The four places the verdict is read; removing one fails here.
        #expect(try Self.callers(of: "readOnlyDataRootRefusal", in: functions)
            == ["prepareTurn", "preparedContainerSpec", "sendInput", "finishRun"])
    }

    @Test func everyBackendCallInTheControllerIsGated() throws {
        let functions = try Self.memberFunctions(in: Self.source(Self.controllerPath))
        func firstBackendCall(_ body: String) -> String.Index? {
            Self.backendCalls.compactMap { body.range(of: $0)?.lowerBound }.min()
        }
        let callers = functions.filter { firstBackendCall($0.body) != nil }
        // A new entry here must pass the gate and be added deliberately.
        #expect(Set(callers.map { $0.name })
            == ["start", "resume", "startConversationalTurn", "resumeAfterHandoff", "sendInput"])
        for function in callers where function.name != "sendInput" {
            let call = try #require(firstBackendCall(function.body))
            let prepare = try #require(
                function.body.range(of: "prepareTurn(")?.lowerBound,
                "\(function.name) reaches the backend without prepareTurn")
            #expect(prepare < call, "\(function.name) calls the backend before prepareTurn")
        }
        // The spec builder is reached only through the gated function, and that only from the turn
        // preparation and the prewarm.
        #expect(try Self.callers(of: "containerSpec", in: functions) == ["preparedContainerSpec"])
        #expect(try Self.callers(of: "preparedContainerSpec", in: functions)
            == ["prepareTurn", "preparedPrewarmRunSpec"])
        #expect(try Self.callers(of: "prepareTurn", in: functions)
            == ["start", "resume", "startConversationalTurn", "resumeAfterHandoff"])
    }

    @Test func containerStartsHappenOnlyBehindTheGate() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        let core = root.appendingPathComponent("Sources/NucleicCore")
        let declaration = try NSRegularExpression(
            pattern: #"^    (?:[a-z@][A-Za-z@ ]* )?func ([A-Za-z_]+)"#)
        var starts: [String] = []
        for relative in try FileManager.default.subpathsOfDirectory(atPath: core.path)
        where relative.hasSuffix(".swift") {
            let text = try String(
                contentsOf: core.appendingPathComponent(relative), encoding: .utf8)
            var enclosing = "<top level>"
            for line in text.components(separatedBy: "\n") {
                let range = NSRange(line.startIndex..., in: line)
                if let match = declaration.firstMatch(in: line, range: range),
                   let name = Range(match.range(at: 1), in: line)
                {
                    enclosing = String(line[name])
                } else if let first = line.first, first != " ", first != "#" {
                    enclosing = "<top level>"
                }
                if !line.trimmingCharacters(in: .whitespaces).hasPrefix("//"),
                   line.contains(".ensureRunning(")
                {
                    starts.append("\(relative):\(enclosing)")
                }
            }
        }
        // One entry per call, by file and enclosing function, so a new start in a file that
        // already has one (AppStore.swift above all) fails here too.
        // SessionController: the MCP preflight, reached only from a prepared turn's container.
        // ContainerControlPlane: the backend's bring-up from a RunSpec's container.
        // NucleicPlatformTools: the agent's own tools, inside a running turn.
        // The rest start no session container: the product manager's own forwarding
        // (ContainerManager+Product), macOS VMs (MacVM), the tailnet node (AppStore), and the
        // Antigravity login box, which mounts only Nucleic's sign-in store and runs no turn.
        #expect(starts.sorted() == [
            "Antigravity/AntigravityLogin.swift:bringUp",
            "AppStore.swift:bringUpTailnetNode",
            "Container/ContainerControlPlane.swift:bringUp",
            "Container/ContainerManager+Product.swift:ensureRunning",
            "MacVM/MacVMManager.swift:ensureRunning",
            "MacVM/MacVMWorkspaceExecProvider.swift:acquire",
            "Runtime/NucleicPlatformTools.swift:handleLinuxContainerCall",
            "Runtime/NucleicPlatformTools.swift:handleLinuxContainerCall",
            "Runtime/NucleicPlatformTools.swift:handleLinuxVMComputerCall",
            "Runtime/NucleicPlatformTools.swift:handleLinuxVMExecCall",
            "Runtime/NucleicPlatformTools.swift:handleMacVMClearNotificationsCall",
            "Runtime/NucleicPlatformTools.swift:handleMacVMComputerCall",
            "Runtime/NucleicPlatformTools.swift:handleMacVMExecCall",
            "Runtime/NucleicPlatformTools.swift:handleMacVMOperatorCall",
            "Runtime/NucleicPlatformTools.swift:handleMonitorCall",
            "Runtime/NucleicPlatformTools.swift:performComputerBatch",
            "SessionController.swift:preflightContainerMCP",
        ])
    }

    @Test func theEntryPointsOfTheTableStillReachTheController() throws {
        let reaches = [
            "controller.start(prompt:", "controller.sendInput(", "controller.sendInputAfterCurrentRun(",
            "controller.resumeAfterHandoff(at:", "controller.preparedPrewarmRunSpec(",
        ]
        let table: [String: [String]] = [
            "Sources/NucleicCore/AppStore.swift": [
                "briefOrchestraSupervisorOnRestart", "runOrchestraWorker", "runReboundOrchestraWorker",
                "runBlockingWorker", "ingestUI", "performContextSwitch", "resumeAfterProjectMisroute",
                "classifyDisposition", "prepareStandbyBackend", "monitorEventSink", "deliverMeshMessages",
                "activateChatAwaitingModelSelection", "obsidianEventSink",
                // Gated by their own requireWritable() too.
                "sendToSession", "sendToOpenSession", "sendInput", "createSession",
            ],
            "Sources/NucleicCore/AppStore+Transfer.swift": ["pauseForHandoff", "continueAfterHandoff"],
            "Sources/NucleicCore/AppStore+HydrangeaNode.swift": ["rerunResuscitatedStep"],
            // Not in the plan's table: the lock-wait recovery's continuation.
            "Sources/NucleicCore/LockWaitRecoveryMonitor.swift": ["finish"],
        ]
        for (path, names) in table {
            let functions = try Self.memberFunctions(in: Self.source(path))
            for name in names {
                let bodies = functions.filter { $0.name == name }.map { $0.body }
                #expect(!bodies.isEmpty, "\(path): \(name) is gone")
                #expect(bodies.contains { body in reaches.contains { body.contains($0) } },
                        "\(path): \(name) no longer reaches the controller")
            }
        }
    }

    // MARK: Store rig

    private struct StoreRig {
        let store: AppStore
        let backend: CountingBackend
        let repo: GitTestRepo
        let supervisor: SessionID
        let worker: SessionID
        let peerSession: SessionID
        let supervisorTranscript: URL
        let cleanup: @MainActor () -> Void
    }

    /// An `AppStore` on a data root of its own, stamped by a newer build (or not). Its database
    /// holds a supervisor chat and a worker the last quit interrupted, and it knows a peer's chat
    /// as a standby candidate whose transcript mirror is complete. One backend serves every chat.
    @MainActor private static func makeStoreRig(readOnly: Bool) async throws -> StoreRig {
        TestProcessGuards.install()
        let repo = try await GitTestRepo()
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("read-only-store-gate-\(UUID().uuidString)")
        let seedRoot = fileManager.temporaryDirectory
            .appendingPathComponent("read-only-store-seed-\(UUID().uuidString)")
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: seedRoot, withIntermediateDirectories: true)
        let sessionsDir = root.appendingPathComponent("sessions")
        let databasePath = root.appendingPathComponent("nucleic.sqlite").path
        let project = repo.project()
        let supervisor = SessionID.generate()
        let worker = SessionID.generate()
        let peerSession = SessionID(rawValue: "standby-peer-\(UUID().uuidString)")

        var transcripts: [SessionID: URL] = [:]
        for id in [supervisor, worker] {
            let url = sessionsDir.appendingPathComponent("\(id.rawValue)/transcript.jsonl")
            let writer = try TranscriptWriter(
                url: url,
                header: SessionHeader(
                    sessionID: id, backend: .claudeCode, worktree: repo.root, createdAt: now))
            try await writer.close()
            transcripts[id] = url
        }
        let supervisorTranscript = transcripts[supervisor] ?? root
        let workerTranscript = transcripts[worker] ?? root
        var peer = PeerClient.PeerPresence(
            deviceID: "dev-B", label: "dev-B", kind: .mac, connected: true,
            canAcknowledgeDispatch: true, sessionListReceived: true)
        peer.sessions = [WireSessionSummary(
            sessionID: peerSession, projectID: project.id.rawValue, projectName: project.name,
            backend: .claudeCode, status: .awaitingInput, title: "theirs", branch: "nucleic/theirs",
            lastSeq: 0, diffStat: nil, updatedAt: now,
            ownership: SessionOwnership(ownerDeviceID: "dev-B", generation: 1))]

        // Seed through a writable store on a root of its own (so this root's verdict is not
        // decided yet): the project, the two chats, and the peer's chat as a candidate.
        do {
            let seedDatabase = try GRDBMetadataStore(path: databasePath)
            try await seedDatabase.saveProject(project)
            try await seedDatabase.saveSession(Session(
                id: supervisor, projectID: project.id, backend: .claudeCode, title: "supervisor",
                status: .awaitingInput, transcriptPath: supervisorTranscript.path,
                createdAt: now, updatedAt: now))
            try await seedDatabase.saveSession(Session(
                id: worker, projectID: project.id, backend: .claudeCode, title: "worker",
                status: .running, spawnedBySessionID: supervisor,
                transcriptPath: workerTranscript.path, createdAt: now, updatedAt: now))
            let seed = AppStore(
                database: seedDatabase, worktrees: GitWorktreeManager(),
                transcriptsDir: seedRoot.appendingPathComponent("sessions")) { _ in
                ScriptedBackend { _, _ in }
            }
            await seed.reconcileResuscitationCandidates(in: [peer])
        }
        if readOnly {
            try DataRootFormatVersion.stamp(
                .init(version: 999, writtenBy: "newer (1)", writtenAt: now),
                to: root.appendingPathComponent(DataRootFormatVersion.markerFileName))
        }
        let backend = CountingBackend(holdsFirstTurn: false)
        let store = AppStore(
            database: try GRDBMetadataStore(path: databasePath, readOnly: readOnly),
            worktrees: GitWorktreeManager(), transcriptsDir: sessionsDir) { _ in backend }
        #expect(store.dataRootVerdict.isReadOnly == readOnly)
        await store.loadProjects()
        // Loads the candidate ledger; the peer is unchanged, so a read-only database is not written.
        await store.reconcileResuscitationCandidates(in: [peer])
        _ = try await store.mirrorStore.writeFull(
            peerSession, sourceDeviceID: "dev-B",
            header: SessionHeader(
                sessionID: peerSession, backend: .claudeCode, worktree: repo.root, createdAt: now),
            events: [])
        return StoreRig(
            store: store, backend: backend, repo: repo, supervisor: supervisor, worker: worker,
            peerSession: peerSession, supervisorTranscript: supervisorTranscript,
            cleanup: {
                KnowledgeStoreManager.shared.setDataRootVerdict(.writable)
                repo.cleanup()
                try? FileManager.default.removeItem(at: root)
                try? FileManager.default.removeItem(at: seedRoot)
            })
    }

    /// The supervisor's launch recovery (the inline maintenance tail of `loadSessions` hands the
    /// interrupted worker back to it), then the Monitor sink and the Obsidian sink.
    @MainActor private static func driveEventPaths(_ rig: StoreRig) async {
        await rig.store.loadSessions(deferringStartupMaintenance: false)
        await rig.store.monitorEventSink(for: rig.supervisor)("watch", "fired")
        await rig.store.obsidianEventSink(for: rig.supervisor)("[Obsidian watch: vault]", "changed")
    }

    // MARK: Rig

    private struct Rig {
        let controller: SessionController
        let backend: CountingBackend
        let resolver: CountingMCPResolver
        let sessions: URL
        let cleanup: @Sendable () -> Void
    }

    private struct Driven {
        var thrown: (any Error)?
        var prewarmed: Bool?
    }

    /// A data root of its own, with the sessions root registered under a unique path so parallel
    /// tests never share a verdict. The queue flush starts writable: its first turn must run.
    private static func makeRig(
        for entry: Entry, verdict: DataRootFormatVersion.Verdict
    ) throws -> Rig {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("read-only-turn-gate-\(UUID().uuidString)")
        let sessions = root.appendingPathComponent("sessions")
        let sessionID = SessionID.generate()
        let directory = sessions.appendingPathComponent(sessionID.rawValue)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        DataRootFormatVersion.registerSessionsRoot(
            sessions, verdict: entry == .queueFlush ? .writable : verdict)
        let url = directory.appendingPathComponent("transcript.jsonl")
        let header = SessionHeader(
            sessionID: sessionID, backend: .claudeCode, worktree: "/tmp", createdAt: now)
        let writer = try TranscriptWriter(url: url, header: header)
        let session = Session(
            id: sessionID, projectID: .generate(), backend: .claudeCode,
            backendSessionID: entry.backendSessionID, title: "read-only gate", status: .idle,
            transcriptPath: url.path, createdAt: now, updatedAt: now)
        let backend = CountingBackend(holdsFirstTurn: entry == .queueFlush)
        let resolver = CountingMCPResolver()
        let controller = SessionController(
            session: session, backend: backend, transcript: writer,
            conversational: entry.conversational, mcpLaunchResolver: resolver, now: { now })
        return Rig(
            controller: controller, backend: backend, resolver: resolver, sessions: sessions,
            cleanup: { try? FileManager.default.removeItem(at: root) })
    }

    private static func drive(
        _ entry: Entry, rig: Rig, verdict: DataRootFormatVersion.Verdict
    ) async throws -> Driven {
        let controller = rig.controller
        var driven = Driven()
        do {
            switch entry {
            case .start:
                await controller.start(prompt: AgentInput(text: "start"))
            case .resume:
                await controller.resume()
            case .conversationalSend, .nonConversationalSend:
                try await controller.sendInput(AgentInput(text: "send"))
            case .eventSinkSend:
                try await controller.sendInputAfterCurrentRun(
                    AgentInput(text: "[Monitor: watch]\nfired"), echoToTranscript: false)
            case .queueFlush:
                // The first turn runs on a writable root and is held open, so the follow-up queues;
                // then a newer build advances the root and the first turn ends.
                try await controller.sendInput(AgentInput(text: "first"))
                #expect(await until { rig.backend.recorded == ["start"] })
                try await controller.sendInput(AgentInput(text: "queued"))
                #expect(await controller.snapshot.session.queuedMessages.count == 1)
                DataRootFormatVersion.registerSessionsRoot(rig.sessions, verdict: verdict)
                rig.backend.releaseHeldTurn()
            case .resumeAfterHandoff:
                if let refusal = await controller.resumeAfterHandoff(at: StepRecordingBackend.checkpoint) {
                    driven.thrown = refusal
                }
            case .prewarm:
                driven.prewarmed = await controller.preparedPrewarmRunSpec() != nil
            }
        } catch {
            driven.thrown = error
        }
        return driven
    }

    private static func errorMessages(_ controller: SessionController) async -> [String] {
        await controller.transcriptSoFar().compactMap { event in
            if case .error(let error) = event.kind { return error.message }
            return nil
        }
    }

    private static func userTexts(_ controller: SessionController) async -> [AgentEvent] {
        await controller.transcriptSoFar().filter { event in
            if case .userText = event.kind { return true }
            return false
        }
    }

    /// Polls with a deadline (four seconds); never a bare sleep for the outcome itself.
    private static func until(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0..<2_000 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return false
    }

    // MARK: Source helpers

    private static func source(_ relativePath: String) throws -> String {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        return try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
    }

    /// The member functions at the top member indentation (four spaces), each with its body: the
    /// lines up to the next four-space member line or column-0 line, comment lines dropped.
    private static func memberFunctions(in text: String) throws -> [(name: String, body: String)] {
        let declaration = try NSRegularExpression(
            pattern: #"^    (?:[a-z@][A-Za-z@ ]* )?func ([A-Za-z_]+)"#)
        func isBoundary(_ line: String) -> Bool {
            guard let first = line.first else { return false }
            if first != " " { return first != "#" }
            guard line.hasPrefix("    "), line.count > 4 else { return false }
            let fifth = line[line.index(line.startIndex, offsetBy: 4)]
            return fifth.isLetter || fifth == "@"
        }
        var result: [(name: String, body: String)] = []
        var current: (name: String, lines: [String])?
        for line in text.components(separatedBy: "\n") {
            let range = NSRange(line.startIndex..., in: line)
            if let match = declaration.firstMatch(in: line, range: range),
                let nameRange = Range(match.range(at: 1), in: line)
            {
                if let current {
                    result.append((name: current.name, body: current.lines.joined(separator: "\n")))
                }
                current = (name: String(line[nameRange]), lines: [line])
                continue
            }
            if isBoundary(line) {
                if let current {
                    result.append((name: current.name, body: current.lines.joined(separator: "\n")))
                }
                current = nil
                continue
            }
            if !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                current?.lines.append(line)
            }
        }
        if let current {
            result.append((name: current.name, body: current.lines.joined(separator: "\n")))
        }
        return result
    }

    /// The names of the functions that call `name(` (not its declaration).
    private static func callers(
        of name: String, in functions: [(name: String, body: String)]
    ) throws -> Set<String> {
        let call = try NSRegularExpression(pattern: #"(?<!func )\b"# + name + #"\("#)
        return Set(functions.filter { function in
            call.firstMatch(
                in: function.body, range: NSRange(function.body.startIndex..., in: function.body)) != nil
        }.map { $0.name })
    }
}

/// Counts every backend call a turn can make. Each run finishes at once, unless the first is held
/// open (the queue flush) until `releaseHeldTurn()`. Also a prewarm-capable backend, so the
/// store's standby preparation accepts it.
private final class CountingBackend: AgentBackendPrewarm, @unchecked Sendable {
    static let id = BackendID.claudeCode
    let capabilities = BackendCapabilities(
        interactiveApprovals: true, allowAlwaysScopes: [.session], canModifyToolInput: false,
        partialMessageStreaming: false, emitsThinking: false, emitsFileChangeEvents: false,
        nativeResume: true, sandboxModes: [], followUpWhileRunning: false)

    private let lock = NSLock()
    private var calls: [String] = []
    private var holdsFirstTurn: Bool
    private var held: AsyncThrowingStream<AgentEvent, Error>.Continuation?

    init(holdsFirstTurn: Bool) { self.holdsFirstTurn = holdsFirstTurn }

    var recorded: [String] { lock.withLock { calls } }

    func releaseHeldTurn() {
        guard let continuation = lock.withLock({ held }) else { return }
        continuation.yield(Self.finished(seq: 1))
        continuation.finish()
    }

    private static func finished(seq: UInt64) -> AgentEvent {
        AgentEvent(
            sessionID: SessionID(rawValue: "s-read-only-gate"), seq: seq,
            at: Date(timeIntervalSince1970: 1_700_000_000), backend: id, nativeType: nil,
            kind: .runFinished(RunFinished(outcome: .completed)))
    }

    private func turn(_ call: String) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { continuation in
            let hold = lock.withLock {
                calls.append(call)
                guard holdsFirstTurn else { return false }
                holdsFirstTurn = false
                held = continuation
                return true
            }
            guard !hold else { return }
            continuation.yield(Self.finished(seq: 1))
            continuation.finish()
        }
    }

    func start(_ run: RunSpec) -> AsyncThrowingStream<AgentEvent, Error> { turn("start") }
    func resume(_ resume: ResumeSpec) -> AsyncThrowingStream<AgentEvent, Error> { turn("resume") }
    func resume(at checkpoint: AgentStepCheckpoint, spec: ResumeSpec)
        -> AsyncThrowingStream<AgentEvent, Error>
    {
        turn("resumeAt")
    }
    func send(_ input: AgentInput) async throws { lock.withLock { calls.append("send") } }
    func respond(to approvalID: ApprovalID, _ decision: Decision, by responder: String) async throws {}
    func interrupt() async {}
    func shutdown() async {}

    func prewarm(for request: AgentPrewarmRequest) async throws -> AgentPrewarmHandle {
        lock.withLock { calls.append("prewarm") }
        return AgentPrewarmHandle(identity: request.identity)
    }
    func promote(_ handle: AgentPrewarmHandle, claimedGeneration: UInt64) async throws {}
    func discard(_ handle: AgentPrewarmHandle) async {}
    func discardIfIdle(_ handle: AgentPrewarmHandle) async {}
}

/// Counts MCP resolutions: the step a turn's preparation takes right after its container spec.
private final class CountingMCPResolver: MCPLaunchResolving, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var resolutions: Int { lock.withLock { count } }

    func resolve(
        project: Project?, worktree: String?, sandboxed: Bool, environment: [String: String]
    ) async throws -> MCPLaunchResolution {
        lock.withLock { count += 1 }
        return MCPLaunchResolution(spec: .empty)
    }
}
