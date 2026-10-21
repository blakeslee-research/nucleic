import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTrace
import Testing

@testable import HydrangeaNode

/// Shared fixtures for the node-trace suites: a temp root (main shard root + durability root), a
/// fixed project key, virtual time, and a mutable session table standing in for the host's
/// capturable sessions.
final class HydrangeaNodeTraceRig: @unchecked Sendable {
    static let project = UUID(uuidString: "C3C3C3C3-2222-4000-8000-00000000C3C3")!
    static let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8(truncatingIfNeeded: $0 &* 11) }))

    let root: URL
    let shardRoot: URL
    let durability: URL
    private let lock = NSLock()
    private var ms: UInt64 = 1_790_000_000_000
    private var owned: [SessionID: HydrangeaNodeTrace.SessionContext] = [:]
    private var heads: [HydrangeaHead] = []

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-node-trace-\(UUID().uuidString)", isDirectory: true)
        shardRoot = root.appendingPathComponent("hydrangea", isDirectory: true)
        durability = shardRoot
        try FileManager.default.createDirectory(at: shardRoot, withIntermediateDirectories: true)
    }

    var nowMs: UInt64 { lock.withLock { ms } }
    func advance(_ by: UInt64) { lock.withLock { ms += by } }
    var announced: [HydrangeaHead] { lock.withLock { heads } }

    func own(_ sessionID: SessionID, generation: UInt64 = 1, worktree: String? = "/wt") {
        lock.withLock {
            owned[sessionID] = .init(
                sessionID: sessionID, projectUUID: Self.project, generation: generation,
                worktree: worktree)
        }
    }

    func disown(_ sessionID: SessionID) { lock.withLock { owned[sessionID] = nil } }

    func context(_ sessionID: SessionID) -> HydrangeaNodeTrace.SessionContext? {
        lock.withLock { owned[sessionID] }
    }

    func store() -> HydrangeaTraceStore {
        HydrangeaTraceStore(shardStoreRoot: shardRoot, keyProvider: { _ in Self.key })
    }

    func trace(
        enabled: Bool = true, store: HydrangeaTraceStore? = nil,
        legacy: (any HydrangeaTraceLegacyShellSource)? = nil,
        limits: HydrangeaTraceProducer.Limits = .init()
    ) -> HydrangeaNodeTrace {
        HydrangeaNodeTrace(
            configuration: .init(
                enabled: enabled, durabilityStoreRoot: durability, limits: limits,
                contextRefreshInterval: 0),
            store: store ?? self.store(),
            keyring: HydrangeaTraceKeyring(provider: { _ in Self.key }),
            dependencies: .init(
                resolveSession: { [self] in context($0) },
                ownerDeviceID: { "owner-a" },
                legacySource: legacy,
                onHeadAdvanced: { [self] head in lock.withLock { heads.append(head) } },
                nowMs: { [self] in nowMs },
                sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }))
    }
}

@Suite("Hydrangea node trace", .serialized)
struct HydrangeaNodeTraceTests {
    static let session = SessionID(rawValue: "node-trace-1")
    static let other = SessionID(rawValue: "node-trace-2")

    static func shell(_ fields: [String: JSONValue]) -> JSONValue {
        var event = fields
        event["shellId"] = event["shellId"] ?? .string("sh-1")
        event["environmentKind"] = .string("agent")
        event["environmentId"] = .string("agent")
        return .object(event)
    }

    static func exec(_ argv: [String], cwd: String = "/wt") -> JSONValue {
        shell([
            "kind": .string("exec"), "argv": .array(argv.map(JSONValue.string)),
            "cwd": .string(cwd), "exitCode": .number(0),
        ])
    }

    static func kernel(
        seq: UInt64, type: HydrangeaTraceKernelRecord.RecordType, path: String,
        sessions: [SessionID] = [session], dropped: UInt64 = 0, aux: UInt32 = 3,
        action: String = "observed"
    ) -> HydrangeaTraceKernelRecord {
        HydrangeaTraceKernelRecord(
            seq: seq, subjectID: 7, cgroupID: 70, dropped: dropped, pid: 4_242,
            type: .known(type), action: action, aux: aux, comm: "touch", path: path,
            sessions: sessions)
    }

    static func stored(_ trace: HydrangeaNodeTrace, _ session: SessionID = session) async throws
        -> [HydrangeaTraceEvent]
    {
        try await trace.storedEvents(sessionID: session)
    }

    // MARK: Ingest and correlation

    @Test func agentShellAndKernelObservationsArePlacedOnTheToolCallClock() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        await trace.process([
            .agent(sessionID: Self.session, signal: .runStarted, atMs: t0),
            .agent(
                sessionID: Self.session,
                signal: .toolCallStarted(toolCallID: "call-1", toolName: "Bash"), atMs: t0 + 1),
            .shell(
                sessionID: Self.session, environment: .init(.container, id: "agent"),
                events: [Self.exec(["touch", "a"])], atMs: t0 + 2),
            .kernel(
                container: "nucleic-ctr", generation: "g1",
                records: [
                    Self.kernel(seq: 1, type: .write, path: "/wt/a"),
                    Self.kernel(seq: 2, type: .write, path: "/home/agent/.cache/x"),
                    Self.kernel(seq: 3, type: .connect, path: "tcp4 93.184.216.34:443", aux: 0),
                ],
                atMs: t0 + 3),
            .agent(
                sessionID: Self.session, signal: .toolResult(toolCallID: "call-1", isError: false),
                atMs: t0 + 4),
            .agent(sessionID: Self.session, signal: .turnCompleted, atMs: t0 + 5),
        ])
        let events = try await Self.stored(trace)
        // The turn's end sealed everything; the chain is the trace store's, under generation 1.
        let head = try #require(await trace.store.head(projectUUID: HydrangeaNodeTraceRig.project, sessionID: Self.session))
        #expect(head.ownerGeneration == 1 && head.key.stream == .trace)
        #expect(rig.announced.last?.manifestID == head.manifestID)

        let command = try #require(events.first { $0.body.kind == .shellCommand })
        #expect(command.attribution.turn == 0 && command.attribution.step.index == 0)
        #expect(command.attribution.step.clock == .toolCall)
        let writes = events.compactMap { event -> (HydrangeaTraceFileWrite, HydrangeaTraceEvent)? in
            guard case .fileWrite(let write) = event.body else { return nil }
            return (write, event)
        }
        #expect(writes.map(\.0.path) == ["/wt/a", "/home/agent/.cache/x"])
        // Classified against the session's worktree: inside is `worktree`, outside is the
        // container's own rootfs (no shared mounts reported yet).
        #expect(writes.map(\.0.scope) == [.known(.worktree), .known(.containerLocal)])
        #expect(writes.allSatisfy { $0.1.attribution.step.index == 0 && $0.1.attribution.source == .kernel })
        #expect(writes[0].1.attribution.subject?.precision == .exact)
        #expect(writes[0].1.attribution.sourceSeq == 1 && writes[0].1.attribution.sourceGeneration == "g1")
        guard case .networkConnect(let connect)? = events.first(where: { $0.body.kind == .networkConnect })?.body
        else {
            Issue.record("expected a connect")
            return
        }
        #expect(connect.port == 443 && connect.scope == .internet)
        let phases = events.compactMap { event -> String? in
            guard case .agentStep(let step) = event.body else { return nil }
            return step.phase.rawValue
        }
        #expect(phases == ["turnStarted", "toolCall", "toolResult", "turnEnded"])
    }

    @Test func a4StepMarksTakeOverTheClock() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        await trace.process([
            .agent(sessionID: Self.session, signal: .runStarted, atMs: t0),
            .agent(
                sessionID: Self.session,
                signal: .stepStarted(StepStarted(stepIndex: 3, toolCallID: "c", toolName: "Edit")),
                atMs: t0 + 1),
            .kernel(
                container: "ctr", generation: "g", records: [Self.kernel(seq: 1, type: .exec, path: "/bin/sh")],
                atMs: t0 + 2),
            .agent(sessionID: Self.session, signal: .turnCompleted, atMs: t0 + 3),
        ])
        let exec = try #require(try await Self.stored(trace).first { $0.body.kind == .processExec })
        #expect(exec.attribution.step.index == 3 && exec.attribution.step.clock == .a4)
    }

    @Test func observationsForASessionThisHostDoesNotOwnAreDropped() async throws {
        let rig = try HydrangeaNodeTraceRig()
        let trace = rig.trace()
        await trace.process([
            .agent(sessionID: Self.other, signal: .runStarted, atMs: rig.nowMs),
        ])
        #expect(await trace.diagnostics.unattributedObservations == 1)
        #expect(await trace.store.head(projectUUID: HydrangeaNodeTraceRig.project, sessionID: Self.other) == nil)
    }

    @Test func aDisabledTraceIngestsNothing() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace(enabled: false)
        trace.ingest([.agent(sessionID: Self.session, signal: .runStarted, atMs: rig.nowMs)])
        try await Task.sleep(for: .milliseconds(50))
        #expect(await trace.diagnostics.processedBatches == 0)
    }

    @Test func ingestIsANonisolatedOrderedQueue() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        trace.ingest([.agent(sessionID: Self.session, signal: .runStarted, atMs: t0)])
        trace.ingest([.shell(
            sessionID: Self.session, environment: .init(.container, id: "agent"),
            events: [Self.exec(["ls"])], atMs: t0 + 1)])
        trace.ingest([.agent(sessionID: Self.session, signal: .turnCompleted, atMs: t0 + 2)])
        for _ in 0..<200 where await trace.diagnostics.processedBatches < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let kinds = try await Self.stored(trace).map(\.body.type)
        #expect(kinds == ["agentStep", "shellCommand", "agentStep"])
    }

    // MARK: Kernel processing

    @Test func kernelRecordsAreDeduplicatedAndRingLossIsAGapInEveryMember() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        rig.own(Self.other)
        let trace = rig.trace()
        let t0 = rig.nowMs
        let first = Self.kernel(seq: 1, type: .write, path: "/wt/a", sessions: [Self.session])
        await trace.process([
            .kernel(container: "ctr", generation: "g", records: [first], atMs: t0),
            .kernel(
                container: "ctr", generation: "g",
                records: [Self.kernel(seq: 2, type: .write, path: "/wt/b", sessions: [Self.other])],
                atMs: t0 + 1),
            // A re-subscribe redelivers seq 1, and the ring reports 5 records lost.
            .kernel(
                container: "ctr", generation: "g",
                records: [first, Self.kernel(seq: 9, type: .write, path: "/wt/c", sessions: [Self.session], dropped: 5)],
                atMs: t0 + 2),
        ])
        #expect(await trace.diagnostics.duplicateKernelRecords == 1)
        _ = try await trace.quiesce(sessionID: Self.session)
        _ = try await trace.quiesce(sessionID: Self.other)
        for member in [Self.session, Self.other] {
            let gaps = try await Self.stored(trace, member).compactMap { event -> HydrangeaTraceGap? in
                guard case .gap(let gap) = event.body else { return nil }
                return gap
            }
            #expect(gaps.count == 1 && gaps.first?.reason == .kernelRing && gaps.first?.count == 5)
        }
        let paths = try await Self.stored(trace).compactMap { event -> String? in
            guard case .fileWrite(let write) = event.body else { return nil }
            return write.path
        }
        #expect(paths == ["/wt/a", "/wt/c"])
    }

    @Test func aSharedSubjectMarksTheOtherMembersStepAsUnknown() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        rig.own(Self.other)
        let trace = rig.trace()
        let t0 = rig.nowMs
        await trace.process([
            .agent(sessionID: Self.other, signal: .runStarted, atMs: t0),
            .agent(
                sessionID: Self.other,
                signal: .toolCallStarted(toolCallID: "x", toolName: "Bash"), atMs: t0),
            .kernel(
                container: "ctr", generation: "g",
                records: [Self.kernel(seq: 1, type: .write, path: "/wt/a", sessions: [Self.session, Self.other])],
                atMs: t0 + 1),
        ])
        _ = try await trace.quiesce(sessionID: Self.session)
        _ = try await trace.quiesce(sessionID: Self.other)
        let write = try #require(try await Self.stored(trace).first { $0.body.kind == .fileWrite })
        #expect(write.attribution.subject?.precision == .lockIdentity)
        let gap = try #require(try await Self.stored(trace, Self.other).first { $0.body.kind == .gap })
        guard case .gap(let body) = gap.body else { return }
        #expect(body.reason == .sharedSubject && gap.attribution.step.index == 0)
    }

    @Test func environmentRootsClassifySharedMountWrites() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        let environment = HydrangeaTraceEnvironment(
            environment: .init(.container, id: "ctr"), coverage: .containerWithShell, gate: "active",
            roots: [.init(path: "/home/agent", scope: .known(.sharedMount))], agentPid: 4_242)
        await trace.process([
            .environment(sessionID: Self.session, environment: environment, atMs: t0),
            .kernel(
                container: "ctr", generation: "g",
                records: [Self.kernel(seq: 1, type: .write, path: "/home/agent/notes")], atMs: t0 + 1),
        ])
        _ = try await trace.quiesce(sessionID: Self.session)
        let write = try #require(try await Self.stored(trace).first { $0.body.kind == .fileWrite })
        guard case .fileWrite(let body) = write.body else { return }
        #expect(body.scope == .sharedMount)
        #expect(write.attribution.coverage == .containerWithShell)
        // The environment's agent pid marks the record's process as the agent runtime (§2.5).
        #expect(write.attribution.process?.role == .agentRuntime)
    }

    @Test func eachSessionsAgentPidInASharedContainerMarksItsRecordsUntilTheRunFinishes() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        rig.own(Self.other)
        let trace = rig.trace()
        let t0 = rig.nowMs
        func env(_ pid: UInt32) -> HydrangeaTraceEnvironment {
            HydrangeaTraceEnvironment(
                environment: .init(.container, id: "ctr"), coverage: .containerWithShell,
                gate: "gate: observe", agentPid: pid)
        }
        func record(_ seq: UInt64, pid: UInt32, session: SessionID) -> HydrangeaTraceKernelRecord {
            HydrangeaTraceKernelRecord(
                seq: seq, subjectID: 7, cgroupID: 70, dropped: 0, pid: pid, type: .known(.read),
                action: "observed", aux: 0, comm: "cat", path: "/home/agent/.netrc", sessions: [session])
        }
        await trace.process([
            .environment(sessionID: Self.session, environment: env(100), atMs: t0),
            .environment(sessionID: Self.other, environment: env(200), atMs: t0),
            .kernel(container: "ctr", generation: "g", records: [
                record(1, pid: 100, session: Self.session), record(2, pid: 200, session: Self.other),
                record(3, pid: 300, session: Self.session),
            ], atMs: t0 + 1),
            .agent(sessionID: Self.session, signal: .runFinished, atMs: t0 + 2),
            .kernel(container: "ctr", generation: "g", records: [
                record(4, pid: 100, session: Self.session), record(5, pid: 200, session: Self.other),
            ], atMs: t0 + 3),
        ])
        _ = try await trace.quiesce(sessionID: Self.session)
        _ = try await trace.quiesce(sessionID: Self.other)
        let mine = try await Self.stored(trace).filter { $0.body.kind == .credentialRead }
        #expect(mine.map(\.attribution.process?.role) == [.known(.agentRuntime), .known(.unknown), .known(.unknown)])
        let theirs = try await Self.stored(trace, Self.other).filter { $0.body.kind == .credentialRead }
        #expect(theirs.map(\.attribution.process?.role) == [.known(.agentRuntime), .known(.agentRuntime)])
    }

    @Test func aHostEnvironmentObservationKeepsTheContainersRoots() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let t0 = rig.nowMs
        await trace.process([
            .environment(sessionID: Self.session, environment: HydrangeaTraceEnvironment(
                environment: .init(.container, id: "ctr"), coverage: .containerWithShell, gate: "g",
                roots: [.init(path: "/home/agent", scope: .known(.sharedMount))]), atMs: t0),
            .environment(sessionID: Self.session, environment: HydrangeaTraceEnvironment(
                environment: .init(.host, id: "mac"), coverage: .shellOnly, gate: ""), atMs: t0 + 1),
            .kernel(
                container: "ctr", generation: "g",
                records: [Self.kernel(seq: 1, type: .write, path: "/home/agent/notes")], atMs: t0 + 2),
        ])
        _ = try await trace.quiesce(sessionID: Self.session)
        let write = try #require(try await Self.stored(trace).first { $0.body.kind == .fileWrite })
        guard case .fileWrite(let body) = write.body else { return }
        #expect(body.scope == .sharedMount)
    }

    // MARK: Sessions, the fence, recovery

    @Test func aRaisedGenerationReopensTheChainWithAnOwnerChangeGap() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session, generation: 1)
        let trace = rig.trace()
        await trace.process([.agent(sessionID: Self.session, signal: .runStarted, atMs: rig.nowMs)])
        _ = try await trace.quiesce(sessionID: Self.session)
        rig.own(Self.session, generation: 2)
        rig.advance(1_000)
        await trace.tick()
        await trace.process([.agent(sessionID: Self.session, signal: .turnCompleted, atMs: rig.nowMs)])
        let head = try #require(await trace.store.head(projectUUID: HydrangeaNodeTraceRig.project, sessionID: Self.session))
        #expect(head.ownerGeneration == 2)
        let events = try await Self.stored(trace)
        #expect(events.contains { event in
            if case .gap(let gap) = event.body { return gap.reason == .ownerChange }
            return false
        })
    }

    @Test func aSuccessorsReplicatedHeadFencesThisProducer() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session, generation: 1)
        let store = rig.store()
        let trace = rig.trace(store: store)
        await trace.process([.agent(sessionID: Self.session, signal: .runStarted, atMs: rig.nowMs)])
        _ = try await trace.quiesce(sessionID: Self.session)
        // A successor's generation-2 head replicates in.
        let successor = HydrangeaTraceProducer(
            store: store, durabilityStoreRoot: rig.root.appendingPathComponent("successor"),
            ownerDeviceID: "owner-b", keyProvider: { _ in HydrangeaNodeTraceRig.key },
            currentGeneration: { _ in 2 })
        try await successor.open(
            sessionID: Self.session, project: .init(uuid: HydrangeaNodeTraceRig.project), generation: 2)
        try await successor.quiesce(sessionID: Self.session)
        // This host still believes it holds generation 1: its seal is refused, the tail stays local.
        await trace.process([.agent(sessionID: Self.session, signal: .turnCompleted, atMs: rig.nowMs + 5)])
        let head = try #require(await store.head(projectUUID: HydrangeaNodeTraceRig.project, sessionID: Self.session))
        #expect(head.ownerGeneration == 2)
        #expect(await trace.tail(sessionID: Self.session)?.events.isEmpty == false)
    }

    @Test func aCrashedJournalIsSealedOnTheNextStart() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        do {
            let trace = rig.trace()
            await trace.process([.shell(
                sessionID: Self.session, environment: .init(.container, id: "agent"),
                events: [Self.exec(["make"])], atMs: rig.nowMs)])
            #expect(await trace.store.head(projectUUID: HydrangeaNodeTraceRig.project, sessionID: Self.session) == nil)
        }
        let restarted = rig.trace()
        await restarted.tick()
        let head = await restarted.store.head(projectUUID: HydrangeaNodeTraceRig.project, sessionID: Self.session)
        #expect(head != nil)
        #expect(try await Self.stored(restarted).map(\.body.type) == ["shellCommand"])
    }

    @Test func aSessionNoLongerOwnedIsClosedAndSealed() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        await trace.process([.shell(
            sessionID: Self.session, environment: .init(.container, id: "agent"),
            events: [Self.exec(["ls"])], atMs: rig.nowMs)])
        rig.disown(Self.session)
        rig.advance(10)
        await trace.tick()
        #expect(await trace.store.head(projectUUID: HydrangeaNodeTraceRig.project, sessionID: Self.session) != nil)
        await trace.process([.agent(sessionID: Self.session, signal: .runStarted, atMs: rig.nowMs)])
        #expect(await trace.diagnostics.unattributedObservations == 1)
    }

    /// C3 A6: a broker serve is one `credentialRead(via: broker)` in the named session's trace, with
    /// the consumer as the process and the label as the whole of what is named; no path, no value.
    @Test func aBrokerCredentialReadIsAttributedToItsSessionAlone() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        rig.own(Self.other)
        let trace = rig.trace()
        let t0 = rig.nowMs
        await trace.process([
            .agent(sessionID: Self.session, signal: .runStarted, atMs: t0),
            .brokerCredentialRead(
                sessionID: Self.session, label: "claude-oauth-token", consumer: "claude-token-proxy",
                atMs: t0 + 1),
        ])
        _ = try await trace.quiesce(sessionID: Self.session)
        _ = try await trace.quiesce(sessionID: Self.other)
        let mine = try await Self.stored(trace).filter { $0.body.kind == .credentialRead }
        #expect(mine.count == 1)
        let event = try #require(mine.first)
        #expect(event.attribution.source == .known(.broker))
        #expect(event.attribution.process?.comm == "claude-token-proxy")
        guard case .credentialRead(let read) = event.body else {
            Issue.record("expected a credentialRead body")
            return
        }
        #expect(read.label == "claude-oauth-token" && read.path == nil)
        #expect(read.via == .known(.broker))
        let theirs = try await Self.stored(trace, Self.other).filter { $0.body.kind == .credentialRead }
        #expect(theirs.isEmpty)
    }
}
