import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTrace
import Testing

@testable import HydrangeaNode

/// The query surface (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §4.1, N5): queries over the sealed
/// chain plus the open tail, paging that survives seals, a replica reading fetched segments, and
/// `stepSummary` agreeing with the pure summarizer.
@Suite("Hydrangea node trace queries", .serialized)
struct HydrangeaNodeTraceQueryTests {
    static let session = HydrangeaNodeTraceTests.session
    static let container = HydrangeaTraceEnvironmentRef(.container, id: "nucleic-ctr")

    static func started(_ index: Int) -> HydrangeaTraceAgentSignal {
        .stepStarted(StepStarted(stepIndex: index, toolCallID: "c\(index)", toolName: "Bash"))
    }

    static func completed(_ index: Int) -> HydrangeaTraceAgentSignal {
        .stepCompleted(StepCompleted(
            stepIndex: index, toolCallID: "c\(index)", toolName: "Bash",
            durability: StepDurabilityMarker(source: .claudeJSONL, byteOffset: nil)))
    }

    /// A hydrashell `exec` with no environment of its own, so it takes the observation's.
    static func exec(_ argv: [String]) -> JSONValue {
        .object([
            "kind": .string("exec"), "shellId": .string("sh-1"),
            "argv": .array(argv.map(JSONValue.string)), "cwd": .string("/wt"),
            "exitCode": .number(0),
        ])
    }

    /// Turn 0: step 0 writes in the worktree and connects out, step 1 is clean; sealed at turn end.
    static func firstTurn(_ rig: HydrangeaNodeTraceRig, _ trace: HydrangeaNodeTrace) async {
        let t0 = rig.nowMs
        await trace.process([
            .agent(sessionID: session, signal: .runStarted, atMs: t0),
            .environment(
                sessionID: session,
                environment: HydrangeaTraceEnvironment(
                    environment: container, coverage: .containerWithShell, gate: "active"),
                atMs: t0 + 1),
            .agent(sessionID: session, signal: started(0), atMs: t0 + 10),
            .shell(
                sessionID: session, environment: container,
                events: [Self.exec(["touch", "a"])], atMs: t0 + 11),
            .kernel(
                container: "nucleic-ctr", generation: "g1",
                records: [
                    HydrangeaNodeTraceTests.kernel(seq: 1, type: .write, path: "/wt/a"),
                    HydrangeaNodeTraceTests.kernel(
                        seq: 2, type: .connect, path: "tcp4 93.184.216.34:443", aux: 0),
                ],
                atMs: t0 + 12),
            .agent(sessionID: session, signal: completed(0), atMs: t0 + 20),
            .agent(sessionID: session, signal: started(1), atMs: t0 + 5_000),
            .agent(sessionID: session, signal: completed(1), atMs: t0 + 5_010),
            .agent(sessionID: session, signal: started(2), atMs: t0 + 10_000),
            .agent(sessionID: session, signal: .turnCompleted, atMs: t0 + 10_001),
        ])
        rig.advance(10_002)
    }

    static func secondTurn(_ rig: HydrangeaNodeTraceRig, _ trace: HydrangeaNodeTrace) async {
        let t0 = rig.nowMs
        await trace.process([
            .agent(sessionID: session, signal: .runStarted, atMs: t0),
            .agent(sessionID: session, signal: started(0), atMs: t0 + 1),
            .kernel(
                container: "nucleic-ctr", generation: "g1",
                records: [HydrangeaNodeTraceTests.kernel(seq: 3, type: .exec, path: "/usr/bin/curl")],
                atMs: t0 + 2),
            .agent(sessionID: session, signal: .turnCompleted, atMs: t0 + 3),
        ])
        rig.advance(10)
    }

    static func allIDs(_ trace: HydrangeaNodeTrace, limit: Int = 1_000) async throws -> [String] {
        try await trace.query(HydrangeaTraceQuery(sessionID: session, limit: limit)).events.map(\.id)
    }

    // MARK: Queries

    @Test func aQueryAnswersFromTheChainAndTheOpenTailWithoutDuplicates() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        await Self.firstTurn(rig, trace)
        let sealedOnly = try await Self.allIDs(trace)
        #expect(!sealedOnly.isEmpty)

        // A step boundary inside the seal interval leaves events in the open tail.
        await trace.process([.agent(sessionID: Self.session, signal: .runStarted, atMs: rig.nowMs)])
        await trace.process([
            .kernel(
                container: "nucleic-ctr", generation: "g1",
                records: [HydrangeaNodeTraceTests.kernel(seq: 9, type: .write, path: "/wt/tail")],
                atMs: rig.nowMs),
        ])
        let all = try await Self.allIDs(trace)
        #expect(all.count == sealedOnly.count + 2)
        #expect(Set(all).count == all.count)
        #expect(all == (try await trace.storedEvents(sessionID: Self.session)).map(\.id))
        #expect(all.starts(with: sealedOnly))
    }

    @Test func pagingContinuesAcrossASeal() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        await Self.firstTurn(rig, trace)
        let first = try await trace.query(HydrangeaTraceQuery(sessionID: Self.session, limit: 4))
        #expect(first.events.count == 4)
        let cursor = try #require(first.nextCursor)

        // More events arrive and seal between the two pages.
        await Self.secondTurn(rig, trace)
        let second = try await trace.query(
            HydrangeaTraceQuery(sessionID: Self.session, after: cursor, limit: 1_000))
        let all = try await Self.allIDs(trace)
        #expect(first.events.map(\.id) + second.events.map(\.id) == all)
        #expect(second.nextCursor == nil)
    }

    @Test func everyFilterReachesTheNodesAnswer() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        await Self.firstTurn(rig, trace)
        await Self.secondTurn(rig, trace)
        let session = Self.session
        func run(_ q: HydrangeaTraceQuery) async throws -> [HydrangeaTraceEvent] {
            try await trace.query(q).events
        }
        let all = try await trace.storedEvents(sessionID: session)
        #expect(try await run(HydrangeaTraceQuery(sessionID: session, turns: 1...1)).allSatisfy {
            $0.attribution.turn == 1 })
        #expect(try await run(HydrangeaTraceQuery(
            sessionID: session, step: .init(turn: 0, index: 0), kinds: ["fileWrite"])).count == 1)
        #expect(try await run(HydrangeaTraceQuery(
            sessionID: session, networkScopes: ["internet"])).count == 1)
        #expect(try await run(HydrangeaTraceQuery(
            sessionID: session, pathPrefix: "/wt")).count >= 1)
        // "touch" is the shell command's argv and the exec record's comm.
        let touched = try await run(HydrangeaTraceQuery(sessionID: session, text: "touch"))
        #expect(touched.map(\.body.type) == ["shellCommand", "processExec"])
        #expect(try await run(HydrangeaTraceQuery(
            sessionID: session, kinds: ["shellCommand"], text: "touch")).count == 1)
        #expect(try await run(HydrangeaTraceQuery(
            sessionID: session, environments: ["nucleic-ctr"])).count > 0)
        let window = try await run(HydrangeaTraceQuery(
            sessionID: session, fromMs: all[0].atMs, toMs: all[0].atMs + 12))
        #expect(window.allSatisfy { $0.atMs <= all[0].atMs + 12 })
        // Newest first.
        let newest = try await trace.query(HydrangeaTraceQuery(
            sessionID: session, limit: 2, order: .descending))
        #expect(newest.events.map(\.id) == all.suffix(2).reversed().map(\.id))
    }

    @Test func anUnknownSessionAnswersEmpty() async throws {
        let rig = try HydrangeaNodeTraceRig()
        let trace = rig.trace()
        let page = try await trace.query(HydrangeaTraceQuery(sessionID: Self.other))
        #expect(page.events.isEmpty && page.nextCursor == nil && page.gaps.isEmpty)
        #expect(try await trace.steps(sessionID: Self.other).isEmpty)
        #expect(try await trace.coverage(sessionID: Self.other).isEmpty)
    }

    static let other = HydrangeaNodeTraceTests.other

    // MARK: Steps and summaries

    @Test func stepsSlicesAndSummariesAgreeWithThePureSummarizer() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        await Self.firstTurn(rig, trace)
        await Self.secondTurn(rig, trace)
        rig.advance(5_000)  // past the late grace after the last step boundary
        let events = try await trace.storedEvents(sessionID: Self.session)
        let summarizer = HydrangeaTraceSummarizer()

        let steps = try await trace.steps(sessionID: Self.session)
        #expect(steps == summarizer.stepIndex(events))
        #expect(steps.map { [$0.turn, $0.index] } == [[0, 0], [0, 1], [0, 2], [1, 0]])
        #expect(try await trace.steps(sessionID: Self.session, turn: 1).map(\.index) == [0])
        let step0 = try #require(steps.first)
        #expect(step0.flags.network && step0.toolName == "Bash")

        for entry in steps {
            let slice = try await trace.stepSlice(
                sessionID: Self.session, turn: entry.turn, step: entry.index)
            #expect(slice == summarizer.slice(events, turn: entry.turn, step: entry.index))
            let summary = try await trace.stepSummary(
                sessionID: Self.session, turn: entry.turn, step: entry.index)
            // This host is producing the session, so what it received is vouched for.
            #expect(summary == summarizer.summary(
                events, turn: entry.turn, step: entry.index,
                completeness: .liveThrough(ms: rig.nowMs)))
        }
        let networked = try await trace.stepSummary(sessionID: Self.session, turn: 0, step: 0)
        #expect(networked.networkReach.isObserved)
        #expect(networked.outsideWorktreeWrite == .notObserved)
        let clean = try await trace.stepSummary(sessionID: Self.session, turn: 0, step: 1)
        #expect(clean.networkReach == .notObserved)
    }

    @Test func overviewAndCoverage() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        await Self.firstTurn(rig, trace)
        let coverage = try await trace.coverage(sessionID: Self.session)
        #expect(coverage.map(\.environment.id) == ["nucleic-ctr"])
        #expect(coverage[0].coverage == .containerWithShell)

        let overview = try await trace.overview(sessionID: Self.session)
        #expect(overview.live && !overview.legacyImportComplete)
        #expect(overview.coverage == coverage)
        #expect(overview.eventCount == (try await trace.storedEvents(sessionID: Self.session)).count)
        #expect(overview.steps.count == 3 && overview.gapCount == 0)
        #expect(overview.unreadableSegments == 0)
        guard case .liveThrough = overview.completeness else {
            Issue.record("a producing host is live")
            return
        }
    }

    // MARK: A replica

    private func replica(of rig: HydrangeaNodeTraceRig, keys: Bool, enabled: Bool = false)
        throws -> HydrangeaNodeTrace
    {
        let other = try HydrangeaNodeTraceRig()
        let source = rig.store().root
        let target = other.store().root
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.copyItem(at: source, to: target)
        return HydrangeaNodeTrace(
            configuration: .init(
                enabled: enabled, durabilityStoreRoot: other.durability, contextRefreshInterval: 0),
            store: other.store(),
            keyring: HydrangeaTraceKeyring(provider: keys ? { @Sendable _ in HydrangeaNodeTraceRig.key } : { @Sendable _ in nil }),
            dependencies: .init(
                resolveSession: { _ in nil }, ownerDeviceID: { "replica" },
                nowMs: { other.nowMs }, sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }))
    }

    @Test func aReplicaWithTheKeyAnswersFromItsFetchedSegments() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        await Self.firstTurn(rig, trace)
        await Self.secondTurn(rig, trace)
        // A third turn is interrupted mid-step: its slice is open.
        await trace.process([
            .agent(sessionID: Self.session, signal: .runStarted, atMs: rig.nowMs),
            .agent(sessionID: Self.session, signal: Self.started(0), atMs: rig.nowMs + 1),
        ])
        _ = try await trace.quiesce(sessionID: Self.session)
        let expected = try await trace.storedEvents(sessionID: Self.session)

        // Replication is off here (the node is disabled): a replica still reads what it holds.
        let replica = try replica(of: rig, keys: true, enabled: false)
        let page = try await replica.query(HydrangeaTraceQuery(sessionID: Self.session))
        #expect(page.events == expected)
        let overview = try await replica.overview(sessionID: Self.session)
        #expect(!overview.live)
        guard case .sealedThrough(let through) = overview.completeness else {
            Issue.record("a replica holds only what was sealed")
            return
        }
        #expect(through == expected.last?.cursor)

        // The interrupted step cannot be vouched for from a seal alone (§4.3).
        let open = try await replica.stepSummary(sessionID: Self.session, turn: 2, step: 0)
        if case .unknown(let reasons) = open.networkReach {
            #expect(reasons.contains(.openTail))
        } else {
            Issue.record("an interrupted step reads as unknown on a replica, got \(open.networkReach)")
        }
        // A closed step is covered by the seal.
        let closed = try await replica.stepSummary(sessionID: Self.session, turn: 0, step: 1)
        #expect(closed.networkReach == .notObserved)
    }

    @Test func aReplicaWithoutTheKeyAnswersKeyMissing() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        await Self.firstTurn(rig, trace)
        let replica = try replica(of: rig, keys: false)
        await #expect(throws: HydrangeaTraceQueryError.keyMissing(HydrangeaNodeTraceRig.project)) {
            try await replica.query(HydrangeaTraceQuery(sessionID: Self.session))
        }
        await #expect(throws: HydrangeaTraceQueryError.keyMissing(HydrangeaNodeTraceRig.project)) {
            try await replica.steps(sessionID: Self.session)
        }
    }

    @Test func aSegmentFromANewerFormatBecomesAGapInItsPlace() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        await Self.firstTurn(rig, trace)
        let before = try await Self.allIDs(trace)
        let head = try #require(await trace.store.head(
            projectUUID: HydrangeaNodeTraceRig.project, sessionID: Self.session))

        // A newer writer's segment, chained on top: header with traceFormat 99.
        let crypto = HydrangeaCrypto(projectKey: HydrangeaNodeTraceRig.key)
        let payload = Data(#"{"traceFormat":99,"future":true}"#.utf8) + Data("\n".utf8)
        let shards = try await HydrangeaSegmentSealing.storeShards(
            payload, projectUUID: HydrangeaNodeTraceRig.project, crypto: crypto,
            store: trace.store.shards)
        let manifest = HydrangeaManifest(
            project: .init(uuid: HydrangeaNodeTraceRig.project), stream: .trace,
            sessionID: Self.session.rawValue, ownerDeviceID: "owner-b", ownerGeneration: 1,
            snapshotSeq: 99, parentManifest: head.manifestID, payloadKind: .traceSegment,
            shards: shards, createdAtMs: rig.nowMs)
        let id = try await HydrangeaSegmentSealing.storeManifest(
            manifest, crypto: crypto, store: trace.store.shards)
        try await trace.store.shards.advanceHead(manifest.head(manifestID: id))

        let after = try await trace.query(HydrangeaTraceQuery(sessionID: Self.session)).events
        #expect(after.count == before.count + 1)
        let placeholder = try #require(after.first { $0.seq == 0 })
        guard case .gap(let gap) = placeholder.body else {
            Issue.record("expected a gap")
            return
        }
        #expect(gap.reason == .newerFormat)
        let overview = try await trace.overview(sessionID: Self.session)
        #expect(overview.unreadableSegments == 1 && overview.gapCount == 1)
        // The events the build can read are all still there.
        #expect(Set(before).isSubset(of: Set(after.map(\.id))))
    }

    // MARK: Live

    @Test func liveEventsDeliverWhatTheHostRecords() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let trace = rig.trace()
        let stream = await trace.liveEvents(sessionID: Self.session)
        var iterator = stream.makeAsyncIterator()
        await trace.process([
            .agent(sessionID: Self.session, signal: .runStarted, atMs: rig.nowMs),
            .agent(sessionID: Self.session, signal: Self.started(0), atMs: rig.nowMs + 1),
        ])
        let batch = try #require(await iterator.next())
        #expect(batch.map(\.body.type) == ["agentStep", "agentStep"])
        #expect(batch.map(\.seq) == [1, 2])
        // Another session's events do not reach this subscriber.
        rig.own(Self.other)
        await trace.process([
            .agent(sessionID: Self.other, signal: .runStarted, atMs: rig.nowMs),
            .agent(sessionID: Self.session, signal: .paused, atMs: rig.nowMs + 2),
        ])
        let next = try #require(await iterator.next())
        #expect(next.allSatisfy { $0.sessionID == Self.session } && next.count == 1)
    }
}
