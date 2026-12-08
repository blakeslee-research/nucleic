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

    // MARK: Behaviour: the app

    // MARK: Source

    private static let controllerPath = "Sources/NucleicCore/SessionController.swift"
    private static let backendCalls = ["backend.start(", "backend.resume(", "backend.send("]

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

    // MARK: Store rig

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
