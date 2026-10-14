import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTrace
import Testing

@testable import HydrangeaNode

/// The per-session trace stream (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.1–3.5): the separate
/// `hydrangea-trace/` root, the journal, sealing on every trigger (virtual time), crash recovery,
/// takeover under `generation + 1`, the fence, and the 64 MiB cap's compaction.
@Suite("Hydrangea trace producer", .serialized)
struct HydrangeaTraceProducerTests {
    static let project = HydrangeaManifest.ProjectRef(
        uuid: UUID(uuidString: "C3C3C3C3-1111-4000-8000-00000000C3C3")!)
    static let session = SessionID(rawValue: "trace-session-1")
    static let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0 &* 7) }))

    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64 = 1_790_000_000_000
        var ms: UInt64 { lock.withLock { value } }
        func advance(_ by: UInt64) { lock.withLock { value += by } }
    }

    final class Fence: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64?
        var generation: UInt64? {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    struct Rig {
        let root: URL
        let shardRoot: URL
        let durability: URL
        let clock = Clock()
        let fence = Fence()

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-trace-\(UUID().uuidString)", isDirectory: true)
            shardRoot = root.appendingPathComponent("hydrangea", isDirectory: true)
            durability = root.appendingPathComponent("durability", isDirectory: true)
            try FileManager.default.createDirectory(at: shardRoot, withIntermediateDirectories: true)
        }

        var store: HydrangeaTraceStore {
            HydrangeaTraceStore(shardStoreRoot: shardRoot, keyProvider: { _ in HydrangeaTraceProducerTests.key })
        }

        func producer(
            device: String = "owner-a", limits: HydrangeaTraceProducer.Limits = .init(),
            store: HydrangeaTraceStore? = nil
        ) -> HydrangeaTraceProducer {
            let clock = self.clock
            let fence = self.fence
            return HydrangeaTraceProducer(
                store: store ?? self.store, durabilityStoreRoot: durability, ownerDeviceID: device,
                limits: limits, keyProvider: { _ in HydrangeaTraceProducerTests.key },
                currentGeneration: { _ in fence.generation }, nowMs: { clock.ms })
        }

        func chain(_ store: HydrangeaTraceStore) async throws -> [(HydrangeaManifest, HydrangeaTraceSegment)] {
            guard let head = await store.head(projectUUID: project.uuid, sessionID: session) else { return [] }
            var out: [(HydrangeaManifest, HydrangeaTraceSegment)] = []
            var cursor: String? = head.manifestID
            while let id = cursor, let manifest = try await store.shards.manifest(id: id, projectUUID: project.uuid) {
                let payload = try await HydrangeaSegmentSealing.payload(
                    of: manifest, crypto: HydrangeaCrypto(projectKey: key), store: store.shards)
                out.append((manifest, try HydrangeaTraceSegment.decode(payload)))
                cursor = manifest.parentManifest
            }
            return out.reversed()
        }
    }

    static func event(_ body: HydrangeaTraceBody, at: UInt64 = 0) -> HydrangeaTraceEvent {
        HydrangeaTraceEvent(
            seq: 0, generation: 0, atMs: at, sessionID: session,
            attribution: HydrangeaTraceAttribution(
                turn: 0, step: HydrangeaTraceStepRef(index: 0, phase: .known(.inStep), basis: .known(.window)),
                host: "owner-a", environment: HydrangeaTraceEnvironmentRef(.container, id: "ctr"),
                source: .known(.kernel), coverage: .containerWithShell),
            body: body)
    }

    static func write(_ path: String) -> HydrangeaTraceEvent {
        event(.fileWrite(HydrangeaTraceFileWrite(path: path, op: .known(.create), scope: .known(.worktree))))
    }

    static func agent(_ phase: HydrangeaTraceAgentStep.Phase, index: Int? = 0) -> HydrangeaTraceEvent {
        event(.agentStep(HydrangeaTraceAgentStep(phase: .known(phase), stepIndex: index)))
    }

    // MARK: Layout

    @Test func theTraceLivesInASiblingRootAndTheMainRootIsUntouched() async throws {
        let rig = try Rig()
        #expect(rig.store.root.lastPathComponent == "hydrangea-trace")
        #expect(rig.store.root.deletingLastPathComponent().standardizedFileURL == rig.root.standardizedFileURL)
        let producer = rig.producer()
        try await producer.open(sessionID: Self.session, project: Self.project, generation: 1)
        try await producer.record([Self.agent(.stepStarted)], sessionID: Self.session)
        let head = try #require(await rig.store.head(projectUUID: Self.project.uuid, sessionID: Self.session))
        #expect(head.key.stream == .trace && head.ownerGeneration == 1 && head.snapshotSeq == 1)
        // Nothing was written under the main store root: its heads.json is not the trace's.
        #expect(try FileManager.default.contentsOfDirectory(atPath: rig.shardRoot.path).isEmpty)
        let journal = try HydrangeaTraceJournal.directory(durabilityStoreRoot: rig.durability, sessionID: Self.session)
        #expect(journal.path.hasSuffix("hydrangea/trace/trace-session-1"))
    }

    // MARK: Seal triggers

    @Test func sealsOnEachTriggerOnVirtualTime() async throws {
        let rig = try Rig()
        let producer = rig.producer()
        try await producer.open(sessionID: Self.session, project: Self.project, generation: 1)

        // A plain event alone does not seal.
        try await producer.record([Self.write("/wt/a")], sessionID: Self.session)
        #expect(try await rig.chain(rig.store).isEmpty)
        // A step boundary seals at once…
        try await producer.record([Self.agent(.stepStarted)], sessionID: Self.session)
        #expect(try await rig.chain(rig.store).count == 1)
        // …but at most once per second: a second boundary waits for the interval.
        rig.clock.advance(200)
        try await producer.record([Self.agent(.stepCompleted)], sessionID: Self.session)
        #expect(try await rig.chain(rig.store).count == 1)
        rig.clock.advance(800)
        await producer.tick()
        #expect(try await rig.chain(rig.store).count == 2)
        // The turn's end seals regardless of the interval.
        rig.clock.advance(10)
        try await producer.record([Self.agent(.turnEnded, index: nil)], sessionID: Self.session)
        #expect(try await rig.chain(rig.store).count == 3)
        // Idle: 5 s after the last event.
        try await producer.record([Self.write("/wt/b")], sessionID: Self.session)
        rig.clock.advance(4_999)
        await producer.tick()
        #expect(try await rig.chain(rig.store).count == 3)
        rig.clock.advance(1)
        await producer.tick()
        #expect(try await rig.chain(rig.store).count == 4)
        // Quiesce seals what is pending now.
        try await producer.record([Self.write("/wt/c")], sessionID: Self.session)
        #expect(try await producer.quiesce(sessionID: Self.session) != nil)
        let chain = try await rig.chain(rig.store)
        #expect(chain.count == 5)
        // The chain is linked, monotonic, and every event appears once, in order.
        #expect(chain.map(\.0.snapshotSeq) == [1, 2, 3, 4, 5])
        #expect(chain.first?.0.parentManifest == nil)
        #expect(chain.allSatisfy { $0.0.payloadKind == .traceSegment && $0.0.stream == .trace })
        #expect(chain.flatMap { $0.1.events.map(\.seq) } == [1, 2, 3, 4, 5, 6])
        #expect(chain[0].1.header.firstSeq == 1 && chain[0].1.header.lastSeq == 2)
    }

    @Test func pendingBytesSeal() async throws {
        let rig = try Rig()
        let producer = rig.producer(limits: .init(sealBytes: 1_000))
        try await producer.open(sessionID: Self.session, project: Self.project, generation: 1)
        try await producer.record([Self.write("/wt/a")], sessionID: Self.session)
        #expect(try await rig.chain(rig.store).isEmpty)
        try await producer.record((0..<5).map { Self.write("/wt/f\($0)") }, sessionID: Self.session)
        #expect(try await rig.chain(rig.store).count == 1)
        #expect(await producer.pending(sessionID: Self.session).isEmpty)
    }

    @Test func sealingCoalescesRepeatedWrites() async throws {
        let rig = try Rig()
        let producer = rig.producer()
        try await producer.open(sessionID: Self.session, project: Self.project, generation: 1)
        try await producer.record((0..<3).map { _ in Self.write("/wt/same") }, sessionID: Self.session)
        try await producer.quiesce(sessionID: Self.session)
        let events = try await rig.chain(rig.store).flatMap(\.1.events)
        #expect(events.count == 1)
        guard case .fileWrite(let write) = events.first?.body else {
            Issue.record("expected a write")
            return
        }
        #expect(write.count == 3)
    }

    // MARK: Crash recovery

    @Test func aJournalSurvivesACrashAndIsSealedOnTheNextStart() async throws {
        let rig = try Rig()
        do {
            let producer = rig.producer()
            try await producer.open(sessionID: Self.session, project: Self.project, generation: 1)
            try await producer.record([Self.agent(.stepStarted)], sessionID: Self.session)  // sealed
            try await producer.record([Self.write("/wt/x"), Self.write("/wt/y")], sessionID: Self.session)
            // The producer goes away without sealing (a crash).
        }
        // A torn final line from a crash mid-append is cut off, not fatal.
        let journalURL = try HydrangeaTraceJournal.directory(
            durabilityStoreRoot: rig.durability, sessionID: Self.session
        ).appendingPathComponent("open-g1.jsonl")
        let handle = try FileHandle(forWritingTo: journalURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"atMs":1,"attrib"#.utf8))
        try handle.close()

        let restarted = rig.producer()
        try await restarted.open(sessionID: Self.session, project: Self.project, generation: 1)
        let chain = try await rig.chain(rig.store)
        #expect(chain.count == 2)
        #expect(chain.flatMap { $0.1.events.map(\.seq) } == [1, 2, 3])
        // Sequence numbers continue after the recovered ones.
        let next = try await restarted.record([Self.write("/wt/z")], sessionID: Self.session)
        #expect(next.map(\.seq) == [4])
    }

    // MARK: Fence and takeover

    @Test func aTakeoverContinuesTheChainUnderTheNextGenerationWithAGap() async throws {
        let rig = try Rig()
        let original = rig.producer(device: "owner-a")
        try await original.open(sessionID: Self.session, project: Self.project, generation: 1)
        try await original.record([Self.event(.agentStep(HydrangeaTraceAgentStep(phase: .known(.stepStarted), stepIndex: 0)), at: 42)], sessionID: Self.session)
        let firstHead = try #require(await rig.store.head(projectUUID: Self.project.uuid, sessionID: Self.session))

        // The new owner shares the store here (replication is N3's); it claims generation 2.
        rig.fence.generation = 2
        let successorRig = try Rig()
        let successor = HydrangeaTraceProducer(
            store: rig.store, durabilityStoreRoot: successorRig.durability, ownerDeviceID: "owner-b",
            keyProvider: { _ in Self.key }, currentGeneration: { _ in 2 }, nowMs: { rig.clock.ms })
        try await successor.open(sessionID: Self.session, project: Self.project, generation: 2)
        try await successor.quiesce(sessionID: Self.session)

        let chain = try await rig.chain(rig.store)
        #expect(chain.count == 2)
        let (manifest, segment) = chain[1]
        #expect(manifest.ownerGeneration == 2 && manifest.snapshotSeq == 1)
        #expect(manifest.parentManifest == firstHead.manifestID)
        #expect(manifest.ownerDeviceID == "owner-b")
        guard case .gap(let gap) = segment.events.first?.body else {
            Issue.record("the successor's first event must be the ownerChange gap")
            return
        }
        #expect(gap.reason == .ownerChange && gap.fromMs == 42)
        #expect(segment.events.first?.generation == 2 && segment.events.first?.seq == 1)
    }

    @Test func aSupersededWriterCannotAdvanceTheHead() async throws {
        let rig = try Rig()
        let producer = rig.producer()
        try await producer.open(sessionID: Self.session, project: Self.project, generation: 1)
        try await producer.record([Self.agent(.stepStarted)], sessionID: Self.session)
        let before = try #require(await rig.store.head(projectUUID: Self.project.uuid, sessionID: Self.session))

        rig.fence.generation = 2
        try await producer.record([Self.write("/wt/post-claim")], sessionID: Self.session)
        await #expect(throws: HydrangeaTraceProducer.ProducerError.superseded(current: 2, producer: 1)) {
            try await producer.quiesce(sessionID: Self.session)
        }
        #expect(await producer.isSuperseded(sessionID: Self.session))
        #expect(await rig.store.head(projectUUID: Self.project.uuid, sessionID: Self.session) == before)
        // The post-claim tail stays local, unsealed.
        #expect(await producer.pending(sessionID: Self.session).count == 1)

        // And the store itself refuses a head that does not raise (generation, seq).
        let stale = HydrangeaHead(
            key: before.key, manifestID: before.manifestID, ownerGeneration: 1, snapshotSeq: 1)
        await #expect(throws: (any Error).self) { try await rig.store.shards.advanceHead(stale) }

        // A producer opening under a generation below the held head's is refused outright.
        let newer = HydrangeaTraceProducer(
            store: rig.store, durabilityStoreRoot: rig.durability, ownerDeviceID: "owner-b",
            keyProvider: { _ in Self.key }, currentGeneration: { _ in 3 }, nowMs: { rig.clock.ms })
        try await newer.open(sessionID: Self.session, project: Self.project, generation: 3)
        try await newer.record([Self.agent(.stepStarted)], sessionID: Self.session)
        let late = rig.producer(device: "owner-c")
        await #expect(throws: HydrangeaTraceProducer.ProducerError.superseded(current: 3, producer: 2)) {
            try await late.open(sessionID: Self.session, project: Self.project, generation: 2)
        }
    }

    // MARK: The cap

    @Test func overTheCapTheChainIsRebasedOntoACompactionManifest() async throws {
        let rig = try Rig()
        let producer = rig.producer(limits: .init(capBytes: 2_500))
        try await producer.open(sessionID: Self.session, project: Self.project, generation: 1)
        let unknown = Self.event(.unknown(
            type: "futureKind", raw: ["type": .string("futureKind"), "n": .uint(UInt64.max)]))
        try await producer.record(
            [Self.agent(.stepStarted), Self.event(.networkConnect(HydrangeaTraceNetworkConnect(
                family: .known(.tcp4), address: "93.184.216.34", port: 443, scope: .known(.internet)))),
             unknown],
            sessionID: Self.session)
        for n in 0..<6 {
            rig.clock.advance(1_000)
            try await producer.record(
                [Self.write("/wt/src/f\(n).swift"), Self.agent(.stepStarted, index: n + 1)],
                sessionID: Self.session)
        }
        let chain = try await rig.chain(rig.store)
        let rebase = try #require(chain.first { $0.0.parentManifest == nil && $0.1.header.compaction != nil })
        #expect(rebase.1.header.compaction?.foldedManifests ?? 0 > 1)
        let events = chain.flatMap(\.1.events)
        // Every never-dropped kind survives, and the unknown kind re-encodes byte for byte.
        #expect(events.filter { if case .networkConnect = $0.body { true } else { false } }.count == 1)
        let kept = try #require(events.first { if case .unknown = $0.body { true } else { false } })
        #expect(try kept.encodedLine() == (try unknown.sequenced(seq: kept.seq, generation: 1).encodedLine()))
        #expect(events.filter { if case .agentStep = $0.body { true } else { false } }.count == 7)
    }

    @Test func stillOverTheCapAfterCompactionTruncatesToNeverDroppedKinds() async throws {
        let rig = try Rig()
        let producer = rig.producer(limits: .init(capBytes: 600))
        try await producer.open(sessionID: Self.session, project: Self.project, generation: 1)
        try await producer.record(
            (0..<4).map { Self.write("/wt/\($0)") } + [Self.agent(.stepStarted)], sessionID: Self.session)
        let chain = try await rig.chain(rig.store)
        #expect(chain.contains { $0.1.header.compaction?.truncated == true })
        // The truncation is recorded as a gap, and only never-dropped kinds are kept from now on.
        let pending = await producer.pending(sessionID: Self.session)
        guard case .gap(let gap) = pending.last?.body ?? chain.last?.1.events.last?.body else {
            Issue.record("expected the truncated gap")
            return
        }
        #expect(gap.reason == .truncated)
        let recorded = try await producer.record(
            [Self.write("/wt/dropped"), Self.agent(.stepCompleted)], sessionID: Self.session)
        #expect(recorded.count == 1)
    }

    // MARK: Journal

    @Test func journalStateRoundTripsAndRejectsUnsafeSessionIDs() throws {
        let rig = try Rig()
        let journal = try HydrangeaTraceJournal(
            durabilityStoreRoot: rig.durability, sessionID: Self.session, generation: 4)
        #expect(journal.fileURL.lastPathComponent == "open-g4.jsonl")
        let state = HydrangeaTraceJournal.State(
            generation: 4, sealedThroughSeq: 9, manifestID: "m", snapshotSeq: 2,
            chainBytes: 100, chainManifests: 2, truncated: false)
        try journal.writeState(state)
        #expect(journal.readState() == state)
        for bad in ["", "..", "a/b"] {
            #expect(throws: HydrangeaTraceJournal.JournalError.self) {
                try HydrangeaTraceJournal(
                    durabilityStoreRoot: rig.durability, sessionID: SessionID(rawValue: bad), generation: 1)
            }
        }
    }
}
