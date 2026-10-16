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

    @Test func aQuietTailStillVouchesOncePerInterval() throws {
        let first = try #require(LaneTraceTail.delta(of: Self.tail(after: 3, through: 3, liveThroughMs: 5_000), after: nil, now: Self.start))
        #expect(first.events.isEmpty)
        #expect(first.afterSeq == 3)
        let position = LaneTraceTail.position(after: first, now: Self.start)
        #expect(LaneTraceTail.delta(
            of: Self.tail(after: 3, through: 3, liveThroughMs: 5_500), after: position,
            now: Self.start.addingTimeInterval(0.5)) == nil)
        let vouch = try #require(LaneTraceTail.delta(
            of: Self.tail(after: 3, through: 3, liveThroughMs: 6_000), after: position,
            now: Self.start.addingTimeInterval(LaneTraceTail.vouchInterval)))
        #expect(vouch.events.isEmpty)
        #expect(vouch.liveThroughMs == 6_000)
        #expect(vouch.afterSeq == 3)
    }

    @Test func aChattyTailGoesOutInBoundedPartialFramesThatVouchForNothingNew() throws {
        let busy = Self.tail(after: 0, through: 600, liveThroughMs: 20_000)
        let first = try #require(LaneTraceTail.delta(of: busy, after: nil, now: Self.start))
        #expect(first.events.count == LaneTraceTail.maxEventsPerFrame)
        #expect(first.partial)
        #expect(first.liveThroughMs == 0)
        var position = LaneTraceTail.position(after: first, now: Self.start)
        let second = try #require(LaneTraceTail.delta(of: busy, after: position, now: Self.start))
        #expect(second.afterSeq == UInt64(LaneTraceTail.maxEventsPerFrame))
        #expect(second.partial)
        position = LaneTraceTail.position(after: second, now: Self.start)
        let last = try #require(LaneTraceTail.delta(of: busy, after: position, now: Self.start))
        #expect(!last.partial)
        #expect(last.events.last?.seq == 600)
        #expect(last.liveThroughMs == 20_000)

        // The byte bound halves a frame of large events.
        let small = try #require(LaneTraceTail.delta(of: busy, after: nil, now: Self.start, maxBytes: 4_000))
        #expect(small.partial)
        #expect(small.events.count < LaneTraceTail.maxEventsPerFrame)
        let bytes = small.events.reduce(0) { $0 + (try! $1.encodedLine().count) + 1 }
        #expect(bytes <= 4_000)
    }

    @Test func aNewGenerationOrATailPastTheStandbyStartsItOverFromTheBase() throws {
        let position = LaneTraceTail.Position(
            through: HydrangeaTraceCursor(generation: 2, seq: 5), vouchMs: 9_000, sentAt: Self.start)
        // The owner sealed past a backlog the standby never got: from the tail's base again.
        let skipped = try #require(LaneTraceTail.delta(
            of: Self.tail(after: 8, through: 10), after: position, now: Self.start))
        #expect(skipped.afterSeq == 8)
        #expect(skipped.events.map(\.seq) == [9, 10])
        // A takeover's generation numbers its seqs afresh.
        let next = try #require(LaneTraceTail.delta(
            of: Self.tail(after: 0, through: 2, generation: 3), after: position, now: Self.start))
        #expect(next.generation == 3)
        #expect(next.afterSeq == 0)
        #expect(next.events.map(\.seq) == [1, 2])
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

    @Test func onlyStandbysGetTheTailAndOtherFramesStayAsTheyWere() throws {
        var publisher = Self.publisher()
        _ = publisher.attach(
            peer: "standby", request: LaneFollowRequest(
                subject: .session(sessionID: Self.session), role: .standby, ownerGeneration: 2),
            now: Self.start)
        _ = publisher.attach(
            peer: "lease", request: LaneFollowRequest(
                subject: .session(sessionID: Self.session), role: .lease, ownerGeneration: 2),
            now: Self.start)
        #expect(publisher.wantsTraceTail)

        let frames = publisher.traceTailFrames(Self.tail(after: 0, through: 2), now: Self.start)
        #expect(Array(frames.keys) == ["standby"])
        let frame = try #require(frames["standby"]?.first)
        #expect(frame.sealedOps == nil)
        #expect(frame.keyGeneration == nil)
        let opened = try LaneSealer(key: Self.key).openTail(
            try #require(frame.traceTail), keyGeneration: frame.keyGeneration)
        #expect(opened.events.map(\.seq) == [1, 2])
        #expect(publisher.stats.traceTailFrames == 1)
        #expect(publisher.stats.traceTailEvents == 2)
        // Nothing new and the vouch fresh: no frame.
        let again = publisher.traceTailFrames(Self.tail(after: 0, through: 2), now: Self.start)
        #expect(again.isEmpty)

        // The tail rides the frame as one more optional field: a frame without it encodes as
        // before, and one with it round-trips.
        let wire = try ProtocolJSON.encode(frame)
        #expect(try ProtocolJSON.decode(LaneFrame.self, from: wire) == frame)
        let keepalives = publisher.keepalives(
            now: Self.start.addingTimeInterval(LanePublisher.keepaliveInterval))
        let keepalive = try #require(keepalives["lease"]?.first)
        #expect(!String(decoding: try ProtocolJSON.encode(keepalive), as: UTF8.self).contains("traceTail"))
    }

    @Test func aReattachedStandbyStartsFromTheTailsBase() throws {
        var publisher = Self.publisher()
        let request = LaneFollowRequest(
            subject: .session(sessionID: Self.session), role: .standby, ownerGeneration: 2)
        _ = publisher.attach(peer: "standby", request: request, now: Self.start)
        _ = publisher.traceTailFrames(Self.tail(after: 0, through: 3), now: Self.start)
        _ = publisher.attach(peer: "standby", request: request, now: Self.start)
        let frames = publisher.traceTailFrames(Self.tail(after: 0, through: 4), now: Self.start)
        let frame = try #require(frames["standby"]?.first)
        let opened = try LaneSealer(key: Self.key).openTail(
            try #require(frame.traceTail), keyGeneration: nil)
        #expect(opened.afterSeq == 0)
        #expect(opened.events.map(\.seq) == [1, 2, 3, 4])
    }
}
