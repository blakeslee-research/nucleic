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
