import Foundation
import HydrangeaCore
import HydrangeaProtocol
import HydrangeaTrace
import Testing

@testable import HydrangeaNode

/// N6 on the node side (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §3.9): the source seals inside the
/// lease and answers the chain head; the destination's first manifest under the raised generation
/// names that head as its parent; without a head it opens with `gap(ownerChange)`.
@Suite("Hydrangea node trace transfer", .serialized)
struct HydrangeaNodeTraceTransferTests {
    static let session = HydrangeaNodeTraceTests.session

    static func someEvents(_ rig: HydrangeaNodeTraceRig, _ trace: HydrangeaNodeTrace, from: Int = 0) async {
        let t0 = rig.nowMs
        await trace.process([
            .agent(sessionID: session, signal: .runStarted, atMs: t0),
            .agent(sessionID: session, signal: HydrangeaNodeTraceQueryTests.started(from), atMs: t0 + 1),
            .kernel(
                container: "ctr", generation: "g1",
                records: [HydrangeaNodeTraceTests.kernel(seq: UInt64(from) + 1, type: .write, path: "/wt/a")],
                atMs: t0 + 2),
        ])
    }

    @Test func theSourceSealsWhatIsOpenAndAnswersTheChainHead() async throws {
        let rig = try HydrangeaNodeTraceRig()
        rig.own(Self.session)
        let source = rig.trace()
        await Self.someEvents(rig, source)
        // Events after the step boundary stay in the open tail until a trigger seals them.
        await source.process([
            .kernel(
                container: "ctr", generation: "g1",
                records: [HydrangeaNodeTraceTests.kernel(seq: 50, type: .write, path: "/wt/tail")],
                atMs: rig.nowMs + 5),
        ])
        #expect(await source.tail(sessionID: Self.session)?.events.isEmpty == false)

        let head = try #require(await source.handoffHead(sessionID: Self.session))
        #expect(head.key.stream == .trace && head.ownerGeneration == 1)
        #expect(await source.tail(sessionID: Self.session)?.events.isEmpty == true)
        let held = try #require(await source.store.head(
            projectUUID: HydrangeaNodeTraceRig.project, sessionID: Self.session))
        #expect(held == head)
        // Everything recorded is in the chain the head names.
        let producer = try #require(await source.producer)
        let sealed = try await producer.sealedEvents(
            sessionID: Self.session, project: .init(uuid: HydrangeaNodeTraceRig.project))
        #expect(sealed.count == (try await source.storedEvents(sessionID: Self.session)).count)
    }

    @Test func theDestinationChainsOntoTheOfferedHeadWithoutAGap() async throws {
        let sourceRig = try HydrangeaNodeTraceRig()
        sourceRig.own(Self.session)
        let source = sourceRig.trace()
        await Self.someEvents(sourceRig, source)
        let offered = try #require(await source.handoffHead(sessionID: Self.session))

        // The destination holds nothing of the chain yet; the move raised the generation to 2.
        let destinationRig = try HydrangeaNodeTraceRig()
        destinationRig.own(Self.session, generation: 2)
        let destination = destinationRig.trace()
        await destination.adoptTransferredHead(offered, sessionID: Self.session)
        await Self.someEvents(destinationRig, destination, from: 3)
        _ = try await destination.quiesce(sessionID: Self.session)
        let head = try #require(await destination.store.head(
            projectUUID: HydrangeaNodeTraceRig.project, sessionID: Self.session))
        #expect(head.ownerGeneration == 2)
        let manifest = try #require(await destination.store.shards.manifest(
            id: head.manifestID, projectUUID: HydrangeaNodeTraceRig.project))
        #expect(manifest.parentManifest == offered.manifestID)

        // The new owner's own events carry no ownerChange gap: the source sealed the head after the
        // agent paused, so nothing after it is missing.
        let events = try await destination.storedEvents(sessionID: Self.session)
        #expect(!events.contains { event in
            if case .gap(let gap) = event.body { return gap.reason == .ownerChange }
            return false
        })
        // The parent is not held here, so the chain reads as far as it goes, and a replica that
        // fetches the source's chain completes it.
        #expect(events.allSatisfy { $0.generation == 2 })
    }

}
