import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTrace
import Testing

@testable import HydrangeaNode

/// B5 lane tail on the standby: the owner's open trace tail joined to the sealed segments the
/// standby holds. The store's joining and replacement rules, then a real owner trace's
/// `laneTail` delivered to a replica, which then reads an interrupted step as the owner did.
@Suite("Hydrangea followed trace tails", .serialized)
struct HydrangeaTraceFollowedTailTests {
    static let session = HydrangeaNodeTraceTests.session
    static let project = HydrangeaNodeTraceRig.project
    static let container = HydrangeaTraceEnvironmentRef(.container, id: "nucleic-ctr")

    static func event(_ seq: UInt64, generation: UInt64 = 1, atMs: UInt64? = nil) -> HydrangeaTraceEvent {
        HydrangeaTraceEvent(
            seq: seq, generation: generation, atMs: atMs ?? 1_000 + seq, sessionID: session,
            attribution: HydrangeaTraceAttribution(
                turn: 1, step: HydrangeaTraceStepRef(index: 1, phase: .known(.inStep), basis: .known(.window)),
                host: "owner-a", environment: container, source: .known(.kernel), coverage: .unknown),
            body: .fileWrite(HydrangeaTraceFileWrite(
                path: "/wt/f\(seq)", op: .known(.create), scope: .known(.worktree))))
    }

    static func tail(
        after: UInt64, through: UInt64, generation: UInt64 = 1, liveThroughMs: UInt64 = 5_000,
        partial: Bool = false
    ) -> HydrangeaTraceTail {
        HydrangeaTraceTail(
            sessionID: session, generation: generation,
            events: after < through ? (after + 1...through).map { event($0, generation: generation) } : [],
            liveThroughMs: liveThroughMs, afterSeq: after, partial: partial)
    }

    // MARK: The store

    @Test func framesThatContinueAppendAndAHoleStartsOverUnjoined() {
        var store = HydrangeaTraceFollowedTails()
        let first = store.ingest(Self.tail(after: 0, through: 3), projectUUID: Self.project)
        #expect(first.map(\.seq) == [1, 2, 3])
        // An overlap adds only what is new.
        let overlap = store.ingest(
            Self.tail(after: 2, through: 5, liveThroughMs: 6_000), projectUUID: Self.project)
        #expect(overlap.map(\.seq) == [4, 5])
        var entry = store.entry(Self.session)
        #expect(entry?.throughSeq == 5)
        #expect(entry?.liveThroughMs == 6_000)
        #expect(entry?.joined == true)   // it starts the generation

        // A hole (frames 6-8 never arrived): replaced from the frame, not joined to anything.
        store.ingest(Self.tail(after: 8, through: 9, liveThroughMs: 7_000), projectUUID: Self.project)
        entry = store.entry(Self.session)
        #expect(entry?.baseSeq == 8)
        #expect(entry?.events.map(\.seq) == [9])
        #expect(entry?.joined == false)
        let behind = store.read(Self.session, lastSealed: .init(generation: 1, seq: 5))
        #expect(behind != nil && behind?.completeness == nil)
        // The chain catches up past the base: joined from then on.
        let joined = store.read(Self.session, lastSealed: .init(generation: 1, seq: 8))
        #expect(joined?.completeness == .liveThrough(ms: 7_000))
        #expect(joined?.events.map(\.seq) == [9])

        // An older generation's frame is ignored; a newer one replaces the tail.
        let older = store.ingest(
            Self.tail(after: 0, through: 1, generation: 0), projectUUID: Self.project)
        #expect(older.isEmpty)
        store.ingest(Self.tail(after: 0, through: 2, generation: 2), projectUUID: Self.project)
        #expect(store.entry(Self.session)?.generation == 2)
        #expect(store.entry(Self.session)?.events.map(\.seq) == [1, 2])
    }

    // MARK: Owner to standby

    /// Every facet B7 reads.
    static let coverage = HydrangeaTraceCoverage(
        [.shellCommands, .processExec, .fileWrites, .network, .credentialReads])

    /// Turn 1 on the owner: step 1 writes in the worktree and completes, and is sealed; step 2
    /// starts, writes in the worktree (and connects out when `connect`), and is still open: the
    /// owner is about to die in it.
    static func ownerTurn(
        _ rig: HydrangeaNodeTraceRig, _ trace: HydrangeaNodeTrace, connect: Bool = false
    ) async throws {
        let t0 = rig.nowMs
        await trace.process([
            .agent(sessionID: session, signal: .turnStarted(turnIndex: 1), atMs: t0),
            .environment(
                sessionID: session,
                environment: HydrangeaTraceEnvironment(
                    environment: container, coverage: coverage, gate: "active"),
                atMs: t0 + 1),
            .agent(sessionID: session, signal: HydrangeaNodeTraceQueryTests.started(1), atMs: t0 + 10),
            .kernel(
                container: "nucleic-ctr", generation: "g1",
                records: [HydrangeaNodeTraceTests.kernel(seq: 1, type: .write, path: "/wt/one")],
                atMs: t0 + 11),
            .agent(sessionID: session, signal: HydrangeaNodeTraceQueryTests.completed(1), atMs: t0 + 20),
        ])
        _ = try await trace.quiesce(sessionID: session)
        var records = [HydrangeaNodeTraceTests.kernel(seq: 2, type: .write, path: "/wt/two")]
        if connect {
            records.append(HydrangeaNodeTraceTests.kernel(
                seq: 3, type: .connect, path: "tcp4 93.184.216.34:443", aux: 0))
        }
        await trace.process([
            .agent(sessionID: session, signal: HydrangeaNodeTraceQueryTests.started(2), atMs: t0 + 30),
            .kernel(container: "nucleic-ctr", generation: "g1", records: records, atMs: t0 + 31),
        ])
        rig.advance(40)
    }

    /// The owner's trace with seals only on demand, so step 2 stays in the open tail.
    static func owner(_ rig: HydrangeaNodeTraceRig) -> HydrangeaNodeTrace {
        rig.own(session)
        return rig.trace(limits: .init(idleSealMs: 600_000, stepSealIntervalMs: 600_000))
    }

    /// A standby holding what the owner sealed so far, and no producer of its own.
    static func standby(of rig: HydrangeaNodeTraceRig) throws -> HydrangeaNodeTrace {
        let other = try HydrangeaNodeTraceRig()
        try? FileManager.default.removeItem(at: other.store().root)
        try FileManager.default.copyItem(at: rig.store().root, to: other.store().root)
        return HydrangeaNodeTrace(
            configuration: .init(
                enabled: false, durabilityStoreRoot: other.durability, contextRefreshInterval: 0),
            store: other.store(),
            keyring: HydrangeaTraceKeyring(provider: { @Sendable _ in HydrangeaNodeTraceRig.key }),
            dependencies: .init(
                resolveSession: { _ in nil }, ownerDeviceID: { "standby" },
                nowMs: { other.nowMs + 999_999 },
                sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }))
    }

}
