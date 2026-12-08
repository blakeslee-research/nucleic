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

    static let other = HydrangeaNodeTraceTests.other

    // MARK: Steps and summaries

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

}
