import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaNode

/// The owner's open trace tail on a standby's lane, end to end over the lane fake mesh (B5 lane
/// tail): the owner's pump sends each standby what is new after its files and transcript, one
/// bounded frame per pump, sealed under the lane key; the standby opens it and hands it to its
/// trace, which joins it to what it holds.
@Suite(.serialized) struct HydrangeaNodeLanesTraceTailTests {
    /// The owner's trace as the lane reads it: pending events after `sealed`, vouched to `nowMs`.
    actor OwnerTrace {
        private(set) var events: [HydrangeaTraceEvent] = []
        private(set) var sealed: UInt64 = 0
        var nowMs: UInt64 = 10_000

        func record(_ count: Int) {
            let start = (events.last?.seq ?? 0) + 1
            for seq in start..<(start + UInt64(count)) {
                events.append(HydrangeaTraceEvent(
                    seq: seq, generation: 1, atMs: nowMs, sessionID: LaneTestMesh.session,
                    attribution: HydrangeaTraceAttribution(
                        turn: 1,
                        step: HydrangeaTraceStepRef(index: 1, phase: .known(.inStep), basis: .known(.window)),
                        host: LaneTestMesh.ownerID,
                        environment: HydrangeaTraceEnvironmentRef(.container, id: "ctr"),
                        source: .known(.kernel), coverage: .unknown),
                    body: .fileWrite(HydrangeaTraceFileWrite(
                        path: "/wt/f\(seq)", op: .known(.create), scope: .known(.worktree)))))
            }
        }

        func advance(_ ms: UInt64) { nowMs += ms }
        func seal() { sealed = events.last?.seq ?? sealed }

        func tail() -> HydrangeaTraceTail {
            HydrangeaTraceTail(
                sessionID: LaneTestMesh.session, generation: 1,
                events: events.filter { $0.seq > sealed }, liveThroughMs: nowMs, afterSeq: sealed)
        }
    }

    /// The standby's side: every tail it opened, and the store its trace would keep.
    actor StandbyTails {
        private(set) var received: [HydrangeaTraceTail] = []
        private(set) var store = HydrangeaTraceFollowedTails()

        func receive(_ tail: HydrangeaTraceTail, _ project: UUID) {
            received.append(tail)
            store.ingest(tail, projectUUID: project)
        }

        func read() -> HydrangeaTraceFollowedTails.Read? {
            store.read(LaneTestMesh.session, lastSealed: nil)
        }
    }

    static func mesh(_ owner: OwnerTrace, _ standby: StandbyTails) async throws -> LaneTestMesh {
        try await LaneTestMesh.make(
            ownerTraceTail: { _ in await owner.tail() },
            standbyTraceTail: { tail, project in await standby.receive(tail, project) })
    }

    @Test func theTailFollowsTheStandbyAsDeltasAndVouchesWhileQuiet() async throws {
        let owner = OwnerTrace()
        let tails = StandbyTails()
        let mesh = try await Self.mesh(owner, tails)
        defer { mesh.cleanup() }
        await owner.record(3)
        await mesh.advance(0)
        #expect(await mesh.standbyMatchesOwner())
        var received = await tails.received
        #expect(received.first?.afterSeq == 0)
        #expect(received.flatMap(\.events).map(\.seq) == [1, 2, 3])

        await owner.record(2)
        await owner.advance(1_000)
        await mesh.advance(1)
        received = await tails.received
        #expect(received.last?.afterSeq == 3)
        #expect(received.last?.events.map(\.seq) == [4, 5])

        // Sealed and quiet: a vouch with no events, once per interval.
        await owner.seal()
        await owner.advance(1_000)
        let before = received.count
        await mesh.advance(1)
        received = await tails.received
        #expect(received.count == before + 1)
        #expect(received.last?.events.isEmpty == true)
        #expect(received.last?.liveThroughMs == 12_000)

        let read = try #require(await tails.read())
        #expect(read.events.map(\.seq) == [1, 2, 3, 4, 5])
        #expect(read.completeness == .liveThrough(ms: 12_000))
        let standbyStats = await mesh.standby.stats
        #expect(standbyStats.traceTailFrames == received.count)
        let ownerStats = try #require(await mesh.owner.servedStats(LaneTestMesh.subject))
        #expect(ownerStats.traceTailFrames == received.count)
        #expect(ownerStats.traceTailEvents == 5)
    }

    @Test func aChattyStepDrainsInBoundedFramesWithoutHoldingUpFiles() async throws {
        let owner = OwnerTrace()
        let tails = StandbyTails()
        let mesh = try await Self.mesh(owner, tails)
        defer { mesh.cleanup() }
        await mesh.advance(0)
        let frames = await tails.received.count

        await owner.record(700)
        try mesh.write("busy.txt", "written while the step was chatty\n")
        await mesh.advance(2)
        // The file landed in the same pass that sent only the first bounded slice of the tail.
        #expect(await mesh.standbyMatchesOwner())
        var received = Array(await tails.received.dropFirst(frames))
        #expect(received.count == 1)
        #expect(received.first?.events.count == LaneTraceTail.maxEventsPerFrame)
        #expect(received.first?.partial == true)
        guard case .openTail? = await tails.read()?.completeness else {
            Issue.record("a partial tail vouches for nothing")
            return
        }

        await mesh.advance(1)
        await mesh.advance(1)
        received = Array(await tails.received.dropFirst(frames))
        #expect(received.flatMap(\.events).count == 700)
        #expect(received.last?.partial == false)
        let read = try #require(await tails.read())
        #expect(read.events.count == 700)
        #expect(read.completeness == .liveThrough(ms: 10_000))
    }

    @Test func noTailGoesOutWhenTheOwnerTracesNothing() async throws {
        let tails = StandbyTails()
        let mesh = try await LaneTestMesh.make(
            standbyTraceTail: { tail, project in await tails.receive(tail, project) })
        defer { mesh.cleanup() }
        await mesh.advance(0)
        await mesh.advance(1)
        #expect(await mesh.standbyMatchesOwner())
        #expect(await tails.received.isEmpty)
        #expect(await tails.read() == nil)
    }
}
