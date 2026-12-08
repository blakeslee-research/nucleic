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

    // MARK: Kernel processing

    // MARK: Sessions, the fence, recovery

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
