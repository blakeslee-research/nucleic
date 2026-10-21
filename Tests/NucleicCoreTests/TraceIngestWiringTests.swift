import Foundation
import HydrangeaCore
import HydrangeaNode
import HydrangeaProtocol
import Testing

@testable import NucleicCore

/// The app's half of the C3 trace (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.7–3.8): the shell
/// log's batch observer and its mapping to `shell` observations, the gate batch mapping to `kernel`
/// observations, the trace flag, and the watermarked `nash_event` reader the node's import reads —
/// round-tripped through a real GRDB store into a node trace.
@MainActor
@Suite struct TraceIngestWiringTests {
    private let session = SessionID(rawValue: "trace-wiring")
    private let at = Date(timeIntervalSince1970: 1_790_000_000)

    // MARK: Shell

    @Test func theShellLogHandsEveryBatchToItsObserver() {
        let log = HydrashellEventLog()
        var heard: [(SessionID, Int, HydrashellEnvironment?)] = []
        log.shellBatchObserver = { sessionID, calls, environment, _ in
            heard.append((sessionID, calls.count, environment))
        }
        log.record(
            sessionID: session,
            calls: [
                .init(kind: .cd(from: "/", to: "/wt"), sessionID: session.rawValue),
                .init(
                    kind: .exec(argv: ["ls"], cwd: "/wt", exitCode: 0, durationMs: 3, pipeline: nil),
                    sessionID: session.rawValue),
            ],
            environment: .host, at: at)
        #expect(heard.count == 1)
        #expect(heard.first?.0 == session && heard.first?.1 == 2 && heard.first?.2 == .host)
        // The ring is unchanged by the observer.
        #expect(log.events(for: session).count == 2)
    }

    @Test func aShellBatchBecomesOneShellObservationInTheWireShape() throws {
        let calls: [MCPApprovalServer.ShellReportCall] = [
            .init(
                kind: .exec(argv: ["touch", "a"], cwd: "/wt", exitCode: 0, durationMs: 1, pipeline: nil),
                sessionID: session.rawValue, shellID: "sh-9"),
        ]
        let observation = try #require(AppStore.hydrangeaTraceShellObservation(
            sessionID: session, calls: calls, environment: nil, at: at))
        guard case .shell(let sessionID, let environment, let events, let atMs) = observation else {
            Issue.record("expected a shell observation")
            return
        }
        #expect(sessionID == session)
        #expect(environment == HydrangeaTraceEnvironmentRef(.container, id: "agent"))
        #expect(atMs == 1_790_000_000_000)
        guard case .object(let fields)? = events.first else {
            Issue.record("expected an object")
            return
        }
        #expect(fields["kind"] == .string("exec"))
        #expect(fields["shellId"] == .string("sh-9"))
        // The batch's environment rides on the event, which is where the node's decoder reads it.
        #expect(fields["environmentKind"] == .string("agent"))
        #expect(fields["environmentId"] == .string("agent"))
    }

    @Test func appScopedOriginsHaveNoTrace() {
        let calls: [MCPApprovalServer.ShellReportCall] = [
            .init(kind: .cd(from: "/", to: "/p"), sessionID: nil),
        ]
        #expect(AppStore.hydrangeaTraceShellObservation(
            sessionID: SessionID(rawValue: "buildrun:p"), calls: calls,
            environment: .app(origin: "buildrun:p", label: "Build & Run"), at: at) == nil)
        #expect(AppStore.hydrangeaTraceEnvironment(.macVM(name: "vm"))
            == HydrangeaTraceEnvironmentRef(.macVM, id: "mac-vm:vm"))
    }

    // MARK: Gate

    @Test func gateKindsMapToKernelRecordTypes() {
        #expect(AppStore.hydrangeaTraceRecordType(.exec) == .known(.exec))
        #expect(AppStore.hydrangeaTraceRecordType(.write) == .known(.write))
        #expect(AppStore.hydrangeaTraceRecordType(.credentialRead) == .known(.read))
        #expect(AppStore.hydrangeaTraceRecordType(.connect) == .known(.connect))
        #expect(AppStore.hydrangeaTraceRecordType(.mount) == .known(.mount))
        #expect(AppStore.hydrangeaTraceMs(at) == 1_790_000_000_000)
    }

    @Test func theSinksShedCountIsReportedOncePerIncrease() {
        _ = HydrangeaGateTraceFeed.takeShed(total: 10)
        #expect(HydrangeaGateTraceFeed.takeShed(total: 10) == 0)
        #expect(HydrangeaGateTraceFeed.takeShed(total: 13) == 3)
    }

    // MARK: Flag

    @Test func theTraceIsOffUnlessOptedIn() throws {
        let suite = "trace-wiring-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(!AppStore.hydrangeaTraceEnabled(defaults))
        defaults.set(true, forKey: AppStore.hydrangeaTraceEnabledKey)
        #expect(AppStore.hydrangeaTraceEnabled(defaults))
    }

    // MARK: Legacy rows

    @Test func theLegacyReaderIsWatermarkedAndExcludesAppScopedOrigins() async throws {
        let db = try GRDBMetadataStore(path: nil)
        let log = HydrashellEventLog(store: db, launchID: "run-1")
        for to in ["/a", "/b", "/c"] {
            log.record(sessionID: session, call: .init(kind: .cd(from: "/", to: to), sessionID: session.rawValue))
        }
        log.record(
            sessionID: SessionID(rawValue: "buildrun:p"),
            calls: [.init(kind: .cd(from: "/", to: "/p"), sessionID: nil)],
            environment: .app(origin: "buildrun:p", label: "Build & Run"))
        await log.flush()

        #expect(try await db.hydrashellLegacySessionIDs() == [session.rawValue])
        #expect(try await db.hydrashellLegacyMaxRowID() == 4)
        let all = try await db.hydrashellLegacyRows(sessionID: session.rawValue, afterRowID: 0, limit: 10)
        #expect(all.map(\.id) == [1, 2, 3])
        #expect(all.allSatisfy { $0.launchID == "run-1" && $0.envKind == "agent" })
        #expect(all.first?.details.contains("directory") == true)
        let page = try await db.hydrashellLegacyRows(sessionID: session.rawValue, afterRowID: 1, limit: 1)
        #expect(page.map(\.id) == [2])
        #expect(try await db.hydrashellLegacyRows(sessionID: "buildrun:p", afterRowID: 0, limit: 10).isEmpty)
        #expect(db.hydrashellLegacyFingerprint().hasPrefix("nash_event.v35@"))
    }

    @Test func aSeededNashEventTableImportsIntoTheNodeTraceAndReadsBack() async throws {
        let db = try GRDBMetadataStore(path: nil)
        let earlier = HydrashellEventLog(store: db, launchID: "pre-c3")
        for to in ["/a", "/b"] {
            earlier.record(sessionID: session, call: .init(kind: .cd(from: "/", to: to), sessionID: session.rawValue))
        }
        earlier.record(
            sessionID: SessionID(rawValue: "buildrun:p"),
            calls: [.init(kind: .cd(from: "/", to: "/p"), sessionID: nil)],
            environment: .app(origin: "buildrun:p", label: "Build & Run"))
        await earlier.flush()

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trace-wiring-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("hydrangea", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let key = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 7, count: 32))
        let project = UUID()
        let sessionID = session
        let trace = HydrangeaNodeTrace(
            configuration: .init(enabled: true, durabilityStoreRoot: root),
            store: HydrangeaTraceStore(shardStoreRoot: root, keyProvider: { _ in key }),
            keyring: HydrangeaTraceKeyring(provider: { _ in key }),
            dependencies: .init(
                resolveSession: { id in
                    id == sessionID
                        ? .init(sessionID: id, projectUUID: project, generation: 1, worktree: "/wt")
                        : nil
                },
                ownerDeviceID: { "this-mac" },
                legacySource: HydrangeaGRDBTraceLegacySource(store: db, launchID: "now"),
                sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }))
        let summary = try #require(await trace.runLegacyImport())
        #expect(summary.imported == 2 && summary.completedSessions == [session.rawValue])
        #expect(await trace.legacyImportComplete(sessionID: session))
        let events = try await trace.storedEvents(sessionID: session)
        #expect(events.map(\.seq) == [1, 2])
        #expect(events.allSatisfy { $0.body.type == "shellActivity" && $0.generation == 0 })
        // Build & Run rows stay in nash_event only, and nash_event keeps every row (copy, not move).
        #expect(try await db.hydrashellLegacyMaxRowID() == 3)
        #expect(try await db.loadHydrashellEvents(
            sessionID: SessionID(rawValue: "buildrun:p"), excludingLaunch: "x", limit: 10).count == 1)
    }

    // MARK: Engine sink (E1)

    private func engineSinkTrace(enabled: Bool) -> HydrangeaNodeTrace {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trace-engine-sink-\(UUID().uuidString)", isDirectory: true)
        let key = try! HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 9, count: 32))
        return HydrangeaNodeTrace(
            configuration: .init(enabled: enabled, durabilityStoreRoot: root),
            store: HydrangeaTraceStore(shardStoreRoot: root, keyProvider: { _ in key }),
            keyring: HydrangeaTraceKeyring(provider: { _ in key }),
            dependencies: .init(
                resolveSession: { _ in nil }, ownerDeviceID: { "this-mac" },
                sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }))
    }

    @Test func theEngineSinkIsReplacedPerNodeNotAdded() {
        let trace = engineSinkTrace(enabled: false)
        let installs = HydrangeaGateTraceFeed.engineSinkInstalls
        let first = AppStore.replaceHydrangeaTraceEngineSink(over: trace)
        let second = AppStore.replaceHydrangeaTraceEngineSink(over: trace)
        #expect(HydrangeaGateTraceFeed.engineSinkInstalls == installs + 2)
        #expect(HydrangeaGateTraceFeed.engineSink === second)
        // An engine still holding the first sink hands it nothing the node would see.
        let observation = HydrangeaTraceObservation.brokerCredentialRead(
            sessionID: session, label: "l", consumer: "c", atMs: 1)
        first.observe(observation)
        #expect(first.readout.rejectedAfterClose == 1)
        second.observe(observation)
        #expect(second.readout.rejectedAfterClose == 0)
    }

    @Test func theEngineSinkReadsDisabledWhileTheTraceIsOffAndActiveWhenItIsOn() {
        let off = AppStore.replaceHydrangeaTraceEngineSink(over: engineSinkTrace(enabled: false))
        off.observe(.brokerCredentialRead(sessionID: session, label: "l", consumer: "c", atMs: 1))
        #expect(off.status == .disabled && off.readout.ignoredWhileDisabled == 1)
        #expect(off.readout.delivered == 0)
        let on = AppStore.replaceHydrangeaTraceEngineSink(over: engineSinkTrace(enabled: true))
        #expect(on.status == .active)
    }

    // MARK: Gate fields (A1)

    @Test func aRawGateEventKeepsItsSubjectCgroupGenerationAndDropCounter() {
        let raw = HydrangeaGateRawEvent(
            seq: 9, subjectID: 77, cgroupID: 4_242, dropped: 5, pid: 31,
            kind: .write, action: .wouldDeny, aux: 3, comm: "touch", path: "/wt/a")
        let event = HydrangeaGateEvent(
            raw: raw, containerID: "nucleic-ctr", session: session, at: at, generationID: "vm-1")
        #expect(event.subjectID == 77 && event.cgroupID == 4_242)
        #expect(event.generationID == "vm-1" && event.guestDropped == 5)
        #expect(event.id == "nucleic-ctr#9")
        // A raw event with no cgroup reads nil, and the old initializer's defaults are inert.
        let bare = HydrangeaGateEvent(
            raw: HydrangeaGateRawEvent(
                seq: 1, subjectID: 2, pid: 3, kind: .exec, action: .observed, comm: "sh",
                path: "/bin/sh"),
            containerID: "c", session: nil, at: at)
        #expect(bare.cgroupID == nil && bare.generationID.isEmpty && bare.guestDropped == 0)
        #expect(HydrangeaGateEvent(
            containerID: "c", sessionID: nil, kind: .exec, target: "/x", verdict: .observed,
            timestamp: at, seq: 1, pid: 2, command: "x").subjectID == 0)
    }

    @Test func theKernelObservationCarriesTheGateFieldsAndSplitsAtAVMRestart() {
        func event(_ seq: UInt64, generation: String, dropped: UInt64) -> HydrangeaGateEvent {
            HydrangeaGateEvent(
                containerID: "nucleic-ctr", sessionID: session, kind: .write, target: "/wt/a",
                verdict: .observed, timestamp: at, seq: seq, pid: 7, command: "touch",
                writeOperation: .create, subjectID: 11, cgroupID: 99, generationID: generation,
                guestDropped: dropped)
        }
        let observations = AppStore.hydrangeaTraceKernelObservations(
            [event(1, generation: "vm-1", dropped: 0), event(2, generation: "vm-1", dropped: 4),
             event(1, generation: "vm-2", dropped: 0)],
            fallbackNow: at)
        #expect(observations.count == 2)
        guard case .kernel(let container, let generation, let records, _) = observations[0] else {
            Issue.record("expected a kernel observation")
            return
        }
        #expect(container == "nucleic-ctr" && generation == "vm-1" && records.count == 2)
        #expect(records[1].subjectID == 11 && records[1].cgroupID == 99 && records[1].dropped == 4)
        // A restart reuses `seq` 1: it is a different generation, not a redelivery.
        guard case .kernel(_, let second, _, _) = observations[1] else { return }
        #expect(second == "vm-2")
    }

    // MARK: Agent events (A1)

    @Test func theStepRelevantAgentEventsBecomeTraceSignals() {
        func signal(_ kind: AgentEvent.Kind) -> HydrangeaTraceAgentSignal? {
            SessionTraceTap.signal(for: kind)
        }
        #expect(signal(.toolCallStarted(ToolCall(toolCallID: "c1", name: "Bash", input: .null)))
            == .toolCallStarted(toolCallID: "c1", toolName: "Bash"))
        #expect(signal(.toolResult(ToolResult(toolCallID: "c1", content: .null, isError: true)))
            == .toolResult(toolCallID: "c1", isError: true))
        let started = StepStarted(stepIndex: 2, toolCallID: "c1", toolName: "Bash")
        #expect(signal(.stepStarted(started)) == .stepStarted(started))
        let completed = StepCompleted(
            stepIndex: 2, toolCallID: "c1", toolName: "Bash",
            durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: 9))
        #expect(signal(.stepCompleted(completed)) == .stepCompleted(completed))
        #expect(signal(.runFinished(RunFinished(outcome: .completed))) == .runFinished)
        // The run's end is the boundary; forwarding `turnCompleted` too would end the turn twice.
        #expect(signal(.turnCompleted(TurnCompleted(stopReason: nil, usage: nil))) == nil)
        #expect(signal(.assistantText(TextChunk(messageID: "m", text: "hi", isPartial: false))) == nil)
    }

    @Test func theTapDeliversToItsInstalledHandlerOnly() {
        defer { SessionTraceTap.install(nil) }
        SessionTraceTap.emit(session, .runStarted, at: at)  // none installed: a no-op
        let heard = HeardSignals()
        SessionTraceTap.install { sessionID, signal, date in heard.record(sessionID, signal, date) }
        SessionTraceTap.emit(session, .turnStarted(turnIndex: 4), at: at)
        #expect(heard.all.count == 1)
        #expect(heard.all.first?.0 == session)
        #expect(heard.all.first?.1 == .turnStarted(turnIndex: 4))
        SessionTraceTap.install(nil)
        SessionTraceTap.emit(session, .runFinished, at: at)
        #expect(heard.all.count == 1)
    }

    // MARK: Broker credential reads (A6)

    @Test func aBrokerServeBecomesOneBrokerCredentialReadInTheNamedSessionsTrace() async throws {
        let observation = AppStore.hydrangeaTraceBrokerObservation(
            sessionID: session, label: "claude-oauth-token", consumer: "claude-token-proxy", at: at)
        guard case .brokerCredentialRead(let sessionID, let label, let consumer, let atMs) = observation
        else {
            Issue.record("expected a brokerCredentialRead observation")
            return
        }
        #expect(sessionID == session && label == "claude-oauth-token")
        #expect(consumer == "claude-token-proxy" && atMs == 1_790_000_000_000)

        let trace = try makeTrace(db: try GRDBMetadataStore(path: nil))
        trace.ingest([observation])
        // `ingest` only queues the batch for the node's drain task, so wait for the read to land first.
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let landed = try await trace.storedEvents(sessionID: session)
                .contains { $0.body.kind == .credentialRead }
            if landed { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        _ = try await trace.quiesce(sessionID: session)
        let reads = try await trace.storedEvents(sessionID: session)
            .filter { $0.body.kind == .credentialRead }
        #expect(reads.count == 1)
        guard case .credentialRead(let read)? = reads.first?.body else {
            Issue.record("expected a credentialRead body")
            return
        }
        #expect(read.via == .known(.broker) && read.label == "claude-oauth-token" && read.path == nil)
        #expect(reads.first?.sessionID == session)
        #expect(reads.first?.attribution.process?.comm == "claude-token-proxy")
    }

    // MARK: Dual-read (A2)

    private func makeTrace(db: GRDBMetadataStore) throws -> HydrangeaNodeTrace {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trace-wiring-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("hydrangea", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let key = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 7, count: 32))
        let project = UUID()
        let sessionID = session
        return HydrangeaNodeTrace(
            configuration: .init(enabled: true, durabilityStoreRoot: root),
            store: HydrangeaTraceStore(shardStoreRoot: root, keyProvider: { _ in key }),
            keyring: HydrangeaTraceKeyring(provider: { _ in key }),
            dependencies: .init(
                resolveSession: { id in
                    id == sessionID
                        ? .init(sessionID: id, projectUUID: project, generation: 1, worktree: "/wt")
                        : nil
                },
                ownerDeviceID: { "this-mac" },
                legacySource: HydrangeaGRDBTraceLegacySource(store: db, launchID: "now"),
                sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }))
    }

    private func seed(_ db: GRDBMetadataStore) async {
        let earlier = HydrashellEventLog(store: db, launchID: "pre-c3")
        earlier.record(
            sessionID: session,
            call: .init(kind: .cd(from: "/", to: "/a"), sessionID: session.rawValue))
        earlier.record(
            sessionID: session,
            call: .init(
                kind: .exec(argv: ["git", "status"], cwd: "/a", exitCode: 1, durationMs: 40, pipeline: nil),
                sessionID: session.rawValue))
        earlier.record(
            sessionID: session,
            call: .init(
                kind: .redirect(
                    op: ">", fd: 1, target: "out.txt", bytes: 5, truncated: false, hash: "ab",
                    previewB64: Data("hello".utf8).base64EncodedString()),
                sessionID: session.rawValue))
        await earlier.flush()
    }

    @Test func withNoHydrationSourceHydrateReadsTheStoreAsBefore() async throws {
        let db = try GRDBMetadataStore(path: nil)
        await seed(db)
        let log = HydrashellEventLog(store: db, launchID: "now")
        #expect(log.hydrationSource == nil)
        await log.hydrate(sessionID: session)
        let stored = try await db.loadHydrashellEvents(
            sessionID: session, excludingLaunch: "now", limit: 100)
        #expect(log.events(for: session).map(\.summary) == stored.map(\.summary))
        #expect(log.events(for: session).map(\.summary) == ["cd /a", "git status", "1> out.txt"])
    }

    @Test func theDecoratorFallsBackToTheStoreWhileTheImportIsIncomplete() async throws {
        let db = try GRDBMetadataStore(path: nil)
        await seed(db)
        let trace = try makeTrace(db: db)
        #expect(await trace.legacyImportComplete(sessionID: session) == false)
        let decorated = HydrangeaTraceHydrationStore(
            fallback: db, trace: trace, launchStartMs: AppStore.hydrangeaTraceMs(Date()))
        let viaDecorator = try await decorated.loadHydrashellEvents(
            sessionID: session, excludingLaunch: "now", limit: 100)
        let direct = try await db.loadHydrashellEvents(
            sessionID: session, excludingLaunch: "now", limit: 100)
        #expect(viaDecorator == direct && viaDecorator.count == 3)
        let decoratedTotals = try await decorated.hydrashellEventTotals(
            sessionID: session, excludingLaunch: "now")
        let directTotals = try await db.hydrashellEventTotals(
            sessionID: session, excludingLaunch: "now")
        #expect(decoratedTotals == directTotals)
    }

    @Test func afterTheImportTheViewerHydratesFromTheTrace() async throws {
        let db = try GRDBMetadataStore(path: nil)
        await seed(db)
        let trace = try makeTrace(db: db)
        _ = try #require(await trace.runLegacyImport())
        #expect(await trace.legacyImportComplete(sessionID: session))

        let log = HydrashellEventLog(store: db, launchID: "now")
        log.hydrationSource = HydrangeaTraceHydrationStore(
            fallback: db, trace: trace, launchStartMs: AppStore.hydrangeaTraceMs(Date()))
        await log.hydrate(sessionID: session)
        let rows = log.events(for: session)
        // The same rows the store holds, rebuilt from the trace through the live projection.
        let stored = try await db.loadHydrashellEvents(
            sessionID: session, excludingLaunch: "now", limit: 100)
        #expect(rows.map(\.summary) == stored.map(\.summary))
        #expect(rows.map(\.kind) == stored.map(\.kind))
        #expect(rows.map(\.details) == stored.map(\.details))
        #expect(rows.last?.preview == "hello" && rows.last?.bytes == 5 && rows.last?.hash == "ab")

        // Rows this launch's trace already holds belong to the ring, not to hydration.
        let early = HydrangeaTraceHydrationStore(fallback: db, trace: trace, launchStartMs: 1)
        #expect(try await early.loadHydrashellEvents(
            sessionID: session, excludingLaunch: "now", limit: 100).isEmpty)
    }

    @Test func traceEventsMapBackToViewerRows() {
        func event(
            _ body: HydrangeaTraceBody, verdict: HydrangeaTraceAttribution.Verdict? = nil,
            sourceSeq: UInt64? = nil
        ) -> HydrangeaTraceEvent {
            HydrangeaTraceEvent(
                seq: 5, generation: 1, atMs: 1_790_000_000_000, sessionID: session,
                attribution: HydrangeaTraceAttribution(
                    turn: 0, step: .legacy, host: "h",
                    environment: HydrangeaTraceEnvironmentRef(.container, id: "nucleic-ctr"),
                    process: HydrangeaTraceProcess(pid: 31, comm: "touch", role: .known(.tool)),
                    source: .known(.kernel), sourceSeq: sourceSeq, coverage: .unknown,
                    verdict: verdict.map { .known($0) }),
                body: body)
        }
        let write = HydrangeaTraceHydration.record(from: event(
            .fileWrite(HydrangeaTraceFileWrite(
                path: "/wt/a", op: .known(.create), scope: .known(.worktree))),
            verdict: .wouldDeny, sourceSeq: 17))
        #expect(write?.kind == .kernel && write?.summary == "would deny write /wt/a")
        #expect(write?.environment == .container(name: "nucleic-ctr"))
        if case .kernel(let gate, _, let verdict, let command, let pid, let op, _, let seq)? =
            write?.details
        {
            #expect(gate == "write" && verdict == "wouldDeny" && command == "touch" && pid == 31)
            #expect(op == "create" && seq == 17)
        } else {
            Issue.record("expected a kernel row")
        }
        let connect = HydrangeaTraceHydration.record(from: event(
            .networkConnect(HydrangeaTraceNetworkConnect(
                family: .known(.tcp4), address: "1.2.3.4", port: 443, scope: .known(.internet)))))
        #expect(connect?.summary == "connect tcp4 1.2.3.4:443")
        #expect(HydrangeaTraceHydration.record(from: event(
            .gap(HydrangeaTraceGap(source: .known(.shell), reason: .known(.shellDropped), count: 3))))?
            .kind == .dropped)
        // Rows the viewer has no place for are skipped.
        #expect(HydrangeaTraceHydration.record(from: event(
            .agentStep(HydrangeaTraceAgentStep(phase: .known(.stepStarted))))) == nil)
        #expect(HydrangeaTraceHydration.record(from: event(
            .gap(HydrangeaTraceGap(source: .known(.kernel), reason: .known(.kernelRing), count: 1))))
            == nil)
        // The environment ids come back the way the live feed files them.
        #expect(HydrangeaTraceHydration.hydrashellEnvironment(.init(.container, id: "agent")) == .agent)
        #expect(HydrangeaTraceHydration.hydrashellEnvironment(.init(.macVM, id: "mac-vm:vm"))
            == .macVM(name: "vm"))
        #expect(HydrangeaTraceHydration.hydrashellEnvironment(.init(.container, id: "container:box"))
            == .container(name: "box"))
    }
}

/// Collects what the tap's handler hears (the handler is `@Sendable`).
private final class HeardSignals: @unchecked Sendable {
    private let lock = NSLock()
    private var heard: [(SessionID, HydrangeaTraceAgentSignal, Date)] = []
    var all: [(SessionID, HydrangeaTraceAgentSignal, Date)] { lock.withLock { heard } }
    func record(_ sessionID: SessionID, _ signal: HydrangeaTraceAgentSignal, _ date: Date) {
        lock.withLock { heard.append((sessionID, signal, date)) }
    }
}

/// C3 A3: the gate's status feed reaches the trace as `environment` observations, once per change.
@Suite struct TraceIngestEnvironmentTests {
    private let a = SessionID(rawValue: "AAAAAAAA-2222-0000-0000-000000000001")

    private struct Transport: HydrangeaGateTransport {
        let generationID = "g1"
        let result: HydrangeaGateApplyResult
        func apply(_ plan: HydrangeaGatePlan) async throws -> HydrangeaGateApplyResult { result }
        func events(onBatch: @Sendable @escaping ([HydrangeaGateRawEvent]) async -> Void) async throws {}
    }

    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [HydrangeaGateEnvironmentChange] = []
        var changes: [HydrangeaGateEnvironmentChange] { lock.withLock { all } }
        func add(_ change: HydrangeaGateEnvironmentChange) { lock.withLock { all.append(change) } }
    }

    @Test func aStatusChangeIsReportedWithRootsAndCredentialRulesAndNotRepeated() async {
        let a = self.a
        let heard = Heard()
        let gate = HydrangeaGateCoordinator(lockDebounce: .milliseconds(5), mode: { .observe })
        await gate.install(HydrangeaGateProviders(
            lockState: { [] },
            session: { sid in
                .init(sessionID: sid, lockIdentity: sid, worktree: "/ctl/wt/a", gitDir: nil, domain: nil)
            },
            scratchOwner: { _ in nil },
            credentialPaths: { _ in ["/home/agent/.netrc"] },
            sharedRoots: { $0.writableMounts },
            environmentChanged: { heard.add($0) }))
        let descriptor = HydrangeaGateContainerDescriptor(
            containerID: "phys", logicalName: "nucleic-control", kind: .session,
            writableMounts: ["/home/agent"])
        let transport = Transport(
            result: .init(supported: true, registeredSubjects: 1, mode: "observe"))
        await gate.containerRunning(descriptor, transport: transport)
        await gate.willStartExec(container: "phys", execID: "e1", session: a)
        await gate.repushAll()
        let changes = heard.changes
        // Start (no members yet) and the first exec (one member); the re-push changes nothing.
        #expect(changes.count == 2)
        #expect(changes.last?.members.map(\.sessionID) == [a])
        #expect(changes.last?.roots == ["/ctl/wt/a", "/home/agent"])
        #expect(changes.last?.credentialRules == 1)
        #expect(changes.last?.mode == "observe")
    }

    @Test func anUnavailableGateIsReportedAsSuch() async {
        let heard = Heard()
        let gate = HydrangeaGateCoordinator(lockDebounce: .milliseconds(5), mode: { .observe })
        await gate.install(HydrangeaGateProviders(
            lockState: { [] }, session: { _ in nil }, scratchOwner: { _ in nil },
            environmentChanged: { heard.add($0) }))
        await gate.containerRunning(
            .init(containerID: "p", logicalName: "n", kind: .session, writableMounts: []),
            transport: Transport(result: .init(supported: false, registeredSubjects: 0, mode: "unsupported")))
        #expect(heard.changes.count == 1)
        #expect(heard.changes.first?.status.isUnavailable == true)
        #expect(heard.changes.first?.roots.isEmpty == true)
    }
}
