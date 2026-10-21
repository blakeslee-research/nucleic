import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// C5 §8.16's trace ring: the grantor's bounded store of a lease's undelivered trace events. The
/// bounds, the explicit loss marker, acknowledgement, resend and the receiver's dedupe, with no
/// mesh in the way (the lease fake mesh drives the same ring end to end in HydrangeaNodeTests).
@Suite("C5 trace ring")
struct LeaseTraceRingTests {
    static let session = SessionID(rawValue: "ring-chat")

    static func event(_ n: Int, path: String? = nil) -> HydrangeaTraceEvent {
        HydrangeaTraceEvent(
            seq: 0, generation: 0, atMs: UInt64(1_000 + n), sessionID: session,
            attribution: HydrangeaTraceAttribution(
                turn: 1,
                step: HydrangeaTraceStepRef(
                    index: nil, phase: .known(.outsideTurn), basis: .known(.none)),
                host: "grantor-mac", environment: HydrangeaTraceEnvironmentRef(.linuxVM, id: "vm-1"),
                source: .known(.kernel), coverage: .unknown),
            body: .fileWrite(HydrangeaTraceFileWrite(
                path: path ?? "/work/file-\(n).txt", op: .known(.create), scope: .known(.worktree))))
    }

    static func events(_ range: ClosedRange<Int>) -> [HydrangeaTraceEvent] { range.map { event($0) } }

    struct NoChunk: Error {}

    /// The ring's next chunk (`#require` cannot wrap a mutating call).
    static func next(_ ring: inout LeaseTraceRing) throws -> [HydrangeaTraceEvent] {
        guard let chunk = ring.nextChunk() else { throw NoChunk() }
        return chunk
    }

    static func isMarker(_ event: HydrangeaTraceEvent) -> Bool { LeaseTraceRing.isLossMarker(event) }

    static func markerCount(_ event: HydrangeaTraceEvent) -> UInt64? {
        guard case .gap(let gap) = event.body else { return nil }
        return gap.count
    }

    @Test("events are numbered from 1 in seq, with generation 0, and sent in order")
    func numbering() throws {
        var ring = LeaseTraceRing()
        ring.append(Self.events(1...3))
        #expect(ring.tip == 3)
        #expect(ring.events.map(\.seq) == [1, 2, 3])
        #expect(ring.events.allSatisfy { $0.generation == 0 })
        #expect(ring.hasUnsent)
        let chunk = try Self.next(&ring)
        #expect(chunk.map(\.seq) == [1, 2, 3])
        #expect(!ring.hasUnsent)
        #expect(ring.nextChunk() == nil)
        ring.append(Self.events(4...4))
        #expect(try Self.next(&ring).map(\.seq) == [4])
    }

    @Test("a chunk is bounded in events and in bytes, and always holds at least one event")
    func chunks() throws {
        var ring = LeaseTraceRing(limits: .init(chunkEvents: 3))
        ring.append(Self.events(1...7))
        #expect(try Self.next(&ring).map(\.seq) == [1, 2, 3])
        #expect(try Self.next(&ring).map(\.seq) == [4, 5, 6])
        #expect(try Self.next(&ring).map(\.seq) == [7])

        var tiny = LeaseTraceRing(limits: .init(chunkEvents: 100, chunkBytes: 1))
        tiny.append(Self.events(1...3))
        #expect(try Self.next(&tiny).map(\.seq) == [1])
        #expect(try Self.next(&tiny).map(\.seq) == [2])
    }

    @Test("an acknowledgement discards what it covers; what it does not cover stays")
    func acknowledgement() throws {
        var ring = LeaseTraceRing()
        ring.append(Self.events(1...5))
        _ = ring.nextChunk()
        ring.acknowledge(through: 3)
        #expect(ring.events.map(\.seq) == [4, 5])
        #expect(ring.acknowledged == 3)
        // A stale or repeated ack changes nothing; one past the tip is clamped to it.
        ring.acknowledge(through: 2)
        #expect(ring.events.map(\.seq) == [4, 5])
        ring.acknowledge(through: 99)
        #expect(ring.isEmpty)
        #expect(ring.acknowledged == 5)
        ring.append(Self.events(6...6))
        #expect(try Self.next(&ring).map(\.seq) == [6])
    }

    @Test("a rewind makes everything unacknowledged unsent again")
    func rewind() throws {
        var ring = LeaseTraceRing()
        ring.append(Self.events(1...4))
        _ = ring.nextChunk()
        ring.acknowledge(through: 1)
        #expect(!ring.hasUnsent)
        ring.rewind()
        #expect(ring.hasUnsent)
        #expect(try Self.next(&ring).map(\.seq) == [2, 3, 4])
    }

    @Test("past the event cap the oldest are dropped and one loss marker says how many")
    func overflowByCount() throws {
        var ring = LeaseTraceRing(limits: .init(maxEvents: 5))
        ring.append(Self.events(1...12))
        let held = ring.events
        #expect(held.count == 5)
        // 12 events, room for 5: the marker takes one slot and stands for the 8 dropped.
        let marker = try #require(held.first)
        #expect(Self.isMarker(marker))
        #expect(Self.markerCount(marker) == 8)
        #expect(ring.holdsLossMarker)
        #expect(ring.droppedEvents == 8)
        // It keeps the position of the last event it stands for; the survivors follow it unbroken.
        #expect(held.map(\.seq) == [8, 9, 10, 11, 12])
        // The marker is first on the wire.
        #expect(Self.isMarker(try Self.next(&ring).first!))
    }

    @Test("a second overflow folds into the same marker; a marker is never itself dropped")
    func overflowFolds() throws {
        var ring = LeaseTraceRing(limits: .init(maxEvents: 4))
        ring.append(Self.events(1...8))
        ring.append(Self.events(9...20))
        let held = ring.events
        #expect(held.count == 4)
        #expect(held.filter(Self.isMarker).count == 1)
        let marker = try #require(held.first)
        #expect(Self.isMarker(marker))
        // 20 events and the marker plus three survivors: 17 events dropped in all.
        #expect(Self.markerCount(marker) == 17)
        #expect(ring.droppedEvents == 17)
        #expect(held.map(\.seq) == [17, 18, 19, 20])
        #expect(held.dropFirst().map(\.seq) == [18, 19, 20])
    }

    @Test("the byte cap drops the oldest the same way")
    func overflowByBytes() throws {
        let probe = try Self.event(1, path: "/" + String(repeating: "x", count: 600)).encodedLine().count
        var ring = LeaseTraceRing(limits: .init(maxEvents: 1_000, maxBytes: probe * 4))
        ring.append((1...10).map { Self.event($0, path: "/" + String(repeating: "x", count: 600) + "\($0)") })
        #expect(ring.holdsLossMarker)
        #expect(ring.count < 10)
        #expect(ring.droppedEvents > 0)
        let marker = try #require(ring.events.first)
        #expect(Self.markerCount(marker) == ring.droppedEvents)
        // Everything after the marker is the newest events, in order, ending at the tip.
        #expect(ring.events.last?.seq == 10)
        let rest = ring.events.dropFirst().map(\.seq)
        #expect(rest == Array(rest.first!...10))
    }

    @Test("an event larger than the whole byte cap is lost as a counted loss, not kept or ignored")
    func oversizeEvent() throws {
        var ring = LeaseTraceRing(limits: .init(maxEvents: 10, maxBytes: 1_024))
        ring.append([Self.event(1, path: "/" + String(repeating: "y", count: 4_000))])
        #expect(ring.holdsLossMarker)
        #expect(ring.droppedEvents == 1)
        #expect(ring.events.allSatisfy(Self.isMarker))
    }

    @Test("an acknowledgement past the marker clears it; the marker is delivered and counted once")
    func markerIsAcknowledgedLikeAnyEvent() throws {
        var ring = LeaseTraceRing(limits: .init(maxEvents: 3))
        ring.append(Self.events(1...6))
        let chunk = try Self.next(&ring)
        #expect(Self.isMarker(chunk[0]))
        ring.acknowledge(through: chunk.last!.seq)
        #expect(ring.isEmpty)
        #expect(!ring.holdsLossMarker)
        ring.append(Self.events(7...8))
        #expect(!ring.holdsLossMarker)
        #expect(ring.events.map(\.seq) == [7, 8])
    }

    @Test("the receiver drops what it already ingested and keeps the rest in order")
    func receiverDedupes() {
        var ring = LeaseTraceRing()
        ring.append(Self.events(1...6))
        let all = ring.events
        #expect(LeaseTraceRing.fresh(in: all, after: 0).map(\.seq) == [1, 2, 3, 4, 5, 6])
        #expect(LeaseTraceRing.fresh(in: all, after: 4).map(\.seq) == [5, 6])
        #expect(LeaseTraceRing.fresh(in: all, after: 6).isEmpty)
        #expect(LeaseTraceRing.fresh(in: all.reversed(), after: 2).map(\.seq) == [3, 4, 5, 6])
    }

    @Test("a hole in the run becomes an explicit loss marker; a leading ring marker is not doubled")
    func receiverMakesHolesExplicit() throws {
        var ring = LeaseTraceRing()
        ring.append(Self.events(1...6))
        // Chunk [1,2] never arrived: the run starts at 3 for a receiver that has ingested nothing.
        let withHole = LeaseTraceRing.fresh(in: Array(ring.events.dropFirst(2)), after: 0)
        #expect(withHole.map(\.seq) == [2, 3, 4, 5, 6])
        #expect(Self.isMarker(withHole[0]))
        #expect(Self.markerCount(withHole[0]) == 2)

        // A run that leads with the ring's own marker covers its gap: nothing is added.
        var overflowed = LeaseTraceRing(limits: .init(maxEvents: 3))
        overflowed.append(Self.events(1...8))
        let fresh = LeaseTraceRing.fresh(in: overflowed.events, after: 0)
        #expect(fresh.count == 3)
        #expect(Self.isMarker(fresh[0]))
        #expect(fresh.filter(Self.isMarker).count == 1)
    }

    @Test("an adopted ring is renumbered from 1 and unsent, loss marker first, and goes on from there")
    func renumbering() throws {
        var ring = LeaseTraceRing(limits: .init(maxEvents: 4))
        ring.append(Self.events(1...9))
        _ = try Self.next(&ring)
        ring.acknowledge(through: 1)
        let held = ring.events
        #expect(Self.isMarker(held[0]))
        ring.renumber()
        #expect(ring.events.map(\.seq) == Array(1...UInt64(held.count)))
        #expect(ring.acknowledged == 0)
        #expect(ring.tip == UInt64(held.count))
        #expect(ring.hasUnsent)
        // Markers survive the renumbering, and what they count is untouched.
        #expect(zip(held, ring.events).allSatisfy { Self.markerCount($0) == Self.markerCount($1) })
        #expect(try Self.next(&ring).map(\.seq) == Array(1...UInt64(held.count)))
        ring.append(Self.events(10...10))
        #expect(ring.events.last?.seq == UInt64(held.count) + 1)
    }

    // MARK: Wire

    @Test("the ack's trace positions and the grant's traceThrough are additive: absent, the bytes are unchanged")
    func wireIsAdditive() throws {
        let leaseID = UUID(uuidString: "1EA5E000-0000-4000-8000-0000000000C5")!
        let plain = LeaseChannelAck(outputs: [])
        let withTrace = LeaseChannelAck(trace: [LeaseTracePosition(leaseID: leaseID, through: 42)])
        let plainBytes = try ProtocolJSON.encode(plain)
        #expect(String(decoding: plainBytes, as: UTF8.self) == "{}")
        let traced = try ProtocolJSON.encode(withTrace)
        #expect(String(decoding: traced, as: UTF8.self)
            == #"{"trace":[{"leaseID":"1EA5E000-0000-4000-8000-0000000000C5","through":42}]}"#)
        #expect(try ProtocolJSON.decode(LeaseChannelAck.self, from: traced) == withTrace)
        // An older ack decodes with no trace positions.
        #expect(try ProtocolJSON.decode(LeaseChannelAck.self, from: plainBytes).trace.isEmpty)

        let hold = WorkspaceLeaseHold(
            id: leaseID, workspace: .init(name: "vm", workspaceClass: "linuxVM"), physicalName: "vm-1",
            generation: 1, owner: Self.session, ownerGeneration: 2, kind: "run",
            acquiredAt: Date(timeIntervalSince1970: 1_800_000_000))
        let grant = WorkspaceLeaseGrant(
            hold: hold, grantorDeviceID: "g", borrowerDeviceID: "b", grantorEpoch: "e",
            architecture: "arm64", grantedAt: Date(timeIntervalSince1970: 1_800_000_000))
        let adopted = WorkspaceLeaseGrant(
            hold: hold, grantorDeviceID: "g", borrowerDeviceID: "b", grantorEpoch: "e",
            architecture: "arm64", grantedAt: Date(timeIntervalSince1970: 1_800_000_000),
            traceThrough: 9)
        let plainGrant = try ProtocolJSON.encode(grant)
        let adoptedGrant = try ProtocolJSON.encode(adopted)
        #expect(!String(decoding: plainGrant, as: UTF8.self).contains("traceThrough"))
        #expect(String(decoding: adoptedGrant, as: UTF8.self).contains(#""traceThrough":9"#))
        #expect(try ProtocolJSON.decode(WorkspaceLeaseGrant.self, from: adoptedGrant) == adopted)
        #expect(try ProtocolJSON.decode(WorkspaceLeaseGrant.self, from: plainGrant).traceThrough == nil)
    }
}
