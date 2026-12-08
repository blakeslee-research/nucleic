import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaProtocol

/// B5 lane tail: the owner's open trace tail on a standby's lane. The delta each standby gets
/// (what it was last sent, bounded, a fresh vouch while quiet), its sealing under the lane key,
/// and the publisher sending it to standbys only, without changing any other frame.
@Suite struct LaneTraceTailTests {
    static let session = SessionID(rawValue: "tail-chat")
    static let key = HydrangeaLaneKey(projectKey: try! .init(bytes: Data(repeating: 7, count: 32)))
    static let start = Date(timeIntervalSince1970: 1_800_000_000)

    static func event(_ seq: UInt64, generation: UInt64 = 2, atMs: UInt64? = nil) -> HydrangeaTraceEvent {
        HydrangeaTraceEvent(
            seq: seq, generation: generation, atMs: atMs ?? 1_000 + seq, sessionID: session,
            attribution: HydrangeaTraceAttribution(
                turn: 1, step: HydrangeaTraceStepRef(index: 1, phase: .known(.inStep), basis: .known(.window)),
                host: "owner", environment: HydrangeaTraceEnvironmentRef(.container, id: "ctr"),
                source: .known(.kernel), coverage: .unknown),
            body: .fileWrite(HydrangeaTraceFileWrite(
                path: "/wt/f\(seq)", op: .known(.create), scope: .known(.worktree))))
    }

    /// The producer's whole unsealed tail: seqs `after+1...through` of generation 2.
    static func tail(
        after: UInt64, through: UInt64, liveThroughMs: UInt64 = 9_000, generation: UInt64 = 2
    ) -> HydrangeaTraceTail {
        HydrangeaTraceTail(
            sessionID: session, generation: generation,
            events: after < through ? (after + 1...through).map { event($0, generation: generation) } : [],
            liveThroughMs: liveThroughMs, afterSeq: after)
    }

    // MARK: The delta

    @Test func theFirstFrameIsTheWholeTailThenOnlyWhatIsNew() throws {
        let first = try #require(LaneTraceTail.delta(of: Self.tail(after: 4, through: 7), after: nil, now: Self.start))
        #expect(first.afterSeq == 4)
        #expect(first.events.map(\.seq) == [5, 6, 7])
        #expect(!first.partial)
        #expect(first.liveThroughMs == 9_000)
        var position = LaneTraceTail.position(after: first, now: Self.start)
        #expect(position.through == HydrangeaTraceCursor(generation: 2, seq: 7))

        let second = try #require(LaneTraceTail.delta(
            of: Self.tail(after: 4, through: 9, liveThroughMs: 9_100), after: position,
            now: Self.start.addingTimeInterval(0.05)))
        #expect(second.afterSeq == 7)
        #expect(second.events.map(\.seq) == [8, 9])
        position = LaneTraceTail.position(after: second, now: Self.start.addingTimeInterval(0.05))

        // The owner sealed through 9: its tail is empty past it, and the standby has it all.
        #expect(LaneTraceTail.delta(
            of: Self.tail(after: 9, through: 9, liveThroughMs: 9_200), after: position,
            now: Self.start.addingTimeInterval(0.1)) == nil)
    }

    // MARK: Sealing

    @Test func aTailIsSealedUnderTheLaneKeyAndOpenedByTheGenerationTheFrameNames() throws {
        let sealer = LaneSealer(key: Self.key)
        let tail = Self.tail(after: 1, through: 3)
        let sealed = try sealer.seal(tail)
        #expect(!sealed.isEmpty)
        #expect(String(decoding: sealed, as: UTF8.self).contains("/wt/f2") == false)
        #expect(try sealer.openTail(sealed, keyGeneration: nil) == tail)
        #expect(throws: LaneBatchError.self) { try sealer.openTail(sealed, keyGeneration: 2) }

        let rotated = HydrangeaLaneKey(
            projectKey: try .init(bytes: Data(repeating: 8, count: 32)), generation: 2)
        let owner = LaneSealer(key: rotated)
        let follower = LaneSealer(key: Self.key).adding(rotated)
        #expect(try follower.openTail(owner.seal(tail), keyGeneration: 2) == tail)
    }

    // MARK: The publisher

    static func publisher() -> LanePublisher {
        LanePublisher(
            subject: .session(sessionID: session), writerDeviceID: "owner", ownerGeneration: 2,
            sealer: LaneSealer(key: key), capturer: LaneCapturer(root: "/nonexistent", key: key),
            log: LaneOpLog(epoch: 1))
    }

}
