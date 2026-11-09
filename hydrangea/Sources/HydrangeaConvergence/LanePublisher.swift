import Foundation
import HydrangeaCore
import HydrangeaProtocol

/// Counters a publisher keeps for diagnostics and the drills.
public struct LanePublisherStats: Sendable, Equatable {
    public var resets = 0
    public var cursorResumes = 0
    public var framesSent = 0
    public var opsSent = 0
    /// Chunk payloads put in frames (one per chunk per frame).
    public var chunksSent = 0
    public var keepalives = 0
    public var fences = 0
    /// Trace tail frames sent to standbys (B5 lane tail), and the events they carried.
    public var traceTailFrames = 0
    public var traceTailEvents = 0
    /// Resets of a parked follower that fell behind what the ring can replay (counted in
    /// `resets` too).
    public var budgetResets = 0
    /// Frames the admission seam refused; the follower stayed parked where it was.
    public var admissionsRefused = 0
    /// `resets` by the role of the follower reset (B9): a mirror's reset restarts nothing on the
    /// owner, so the native tail goes out again only after `nativeTailResets`.
    public var resetsByRole: [LaneFollowRole: Int] = [:]
    /// B9 W2, the seeded first reset: resets whose first part went out without a listing, the
    /// follower having declared the owner's tree (`LaneResetSeed.tree`), and full listings marked
    /// `LaneResetSeed.base`, the follower having declared the owner's base (it fills from its git).
    public var seededListingOnly = 0
    public var seededFromGit = 0
    /// B9 W2: listing-only resets of a follower that holds the native file (a standby, a lease
    /// holder) whose attach brought a cursor of this epoch past the last native op: its native
    /// copy is the owner's, so the native tail goes on rather than start over.
    public var nativeTailKept = 0
    /// B9 W2, cross-lane dedupe: chunks sent as a reference (`LaneBatch.chunkRefs`, `ackedRefs`)
    /// because another lane to the same device carries them or it acked them lately, and their
    /// bytes (exact from the ring, else an even share of the owning entry's size).
    public var chunksDeduped = 0
    public var bytesDeduped = 0
    /// Canary 1036: times a reset's first part was held back because its follower's connection
    /// is backlogged (`LanePublisher.resetStartHeld`); the reset starts on a later catch-up.
    public var resetStartsHeld = 0

    public init() {}

    /// Resets of a follower that holds the native file (every role but `.mirror`): each starts
    /// the session's native tail over, but for a listing-only one that kept it (`nativeTailKept`).
    public var nativeTailResets: Int {
        resets - resetsByRole[.mirror, default: 0] - nativeTailKept
    }
}

/// A bounded "sent, not evicted" set of chunk IDs for one follower: the owner sends only chunks
/// outside it. Bounded so a long-lived follower cannot grow it without limit; a chunk aged out
/// is merely sent again.
struct LaneChunkLedger: Sendable {
    static let capacity = 65_536
    private var order: [String] = []
    private var members = Set<String>()

    func contains(_ id: String) -> Bool { members.contains(id) }

    mutating func insert(_ id: String) {
        guard members.insert(id).inserted else { return }
        order.append(id)
        if order.count > Self.capacity {
            let drop = order.count - Self.capacity
            for old in order.prefix(drop) { members.remove(old) }
            order.removeFirst(drop)
        }
    }

    mutating func removeAll() {
        order.removeAll()
        members.removeAll()
    }
}

/// What each follower device holds, or is about to, of this owner's chunks across every lane it
/// follows here (B9 W2): a device keeps one chunk cache for all its lanes, so a chunk one lane is
/// already carrying to it, or that it acked lately, needs no second copy from another lane. One per
/// owner node, shared by its publishers (`LanePublisher.sharedChunks`): a lane asks it before it
/// sends a chunk's bytes, and sends a reference instead (`LaneBatch.chunkRefs`, `ackedRefs`).
///
/// A chunk's holder is the lane that claimed it: queued for the device (a chunk the device named
/// missing), then in flight (in a frame produced for it), then acked (the device acked that frame,
/// so the chunk went into its cache). What a lane claimed or has in flight goes when its stream to
/// the device starts over or ends; acks stay, up to `ackedCapacity` per device, oldest first out.
///
/// Standby before mirrors (B9 §3.6): a mirror sends under its own ceilings and first-reset slots,
/// so a chunk a mirror has only queued holds back no lane of another role. A standby, lease or root
/// lane asking for it takes the claim and sends the bytes; one a mirror has in flight, or that
/// the device acked, is referenced whoever asks.
public final class LaneFollowerChunks: @unchecked Sendable {
    /// Acked chunks kept per device.
    public static let ackedCapacity = 65_536
    /// Chunk IDs one lane's frames in flight to a device may name; past it the oldest frames are
    /// forgotten (a hint lost, never a chunk), as `LanePublisher.ChunksInFlight` bounds its own.
    public static let inFlightCapacity = LanePublisher.maxQueuedMissingChunks
    /// How long after a device acked a chunk another lane still takes its ask for it as one that
    /// crossed the ack (and references the chunk) rather than a chunk the cache lost (and sends it).
    public static let recentAckWindow: TimeInterval = 30

    public enum State: Sendable, Equatable {
        case claimed
        case inFlight(frameSeq: UInt64)
        case acked(at: Date)
    }

    public struct Holder: Sendable, Equatable {
        public var lane: LaneSubject
        /// The role the lane is followed in on the device: a mirror's claim gives way.
        public var role: LaneFollowRole
        public var state: State
    }

    /// How a lane refers to a chunk another lane carries, rather than send its bytes.
    public enum Reference: Sendable, Equatable {
        /// Another lane queued it or has it in flight: the follower waits for it to land
        /// (`LaneBatch.chunkRefs`).
        case carried
        /// The device acked it lately: the follower takes it from its cache, or asks for it at
        /// once when its cache lost it (`LaneBatch.ackedRefs`).
        case acked
    }

    private struct Device {
        var holders: [String: Holder] = [:]
        /// Per lane, the chunks it claimed or has in flight.
        var held: [LaneSubject: Set<String>] = [:]
        /// Per lane, its frames in flight to the device and the chunks each carries, oldest first,
        /// and how many chunk IDs those frames name (at most `inFlightCapacity`).
        var frames: [LaneSubject: [(frameSeq: UInt64, ids: [String])]] = [:]
        var framedIDs: [LaneSubject: Int] = [:]
        /// Chunks as they were acked, oldest first (some since claimed again), for the bound.
        var ackedOrder: [String] = []
        var ackedHead = 0
        var ackedCount = 0
    }

    private let lock = NSLock()
    private var devices: [String: Device] = [:]

    public init() {}

    /// Who holds `id` for `peer`, if anyone.
    public func holder(_ id: String, peer: String) -> Holder? {
        lock.withLock { devices[peer]?.holders[id] }
    }

    /// How `lane`, followed in `role` on `peer`, refers to `id` rather than send it; nil: it sends
    /// the bytes. Another lane has it in a frame not yet acked, or queued it (a mirror's queue
    /// holds back only another mirror), or `peer` acked it within `recentAckWindow` of `now`.
    public func reference(
        _ id: String, peer: String, lane: LaneSubject, role: LaneFollowRole, now: Date
    ) -> Reference? {
        lock.withLock {
            Self.reference(devices[peer]?.holders[id], lane: lane, role: role, now: now)
        }
    }

    /// Whether `lane` refers to `id` rather than send it (`reference`).
    public func carriedElsewhere(
        _ id: String, peer: String, lane: LaneSubject, role: LaneFollowRole, now: Date
    ) -> Bool {
        reference(id, peer: peer, lane: lane, role: role, now: now) != nil
    }

    /// `lane` queued `id` for `peer`: it holds it from now on, unless it refers to it instead
    /// (`reference`) and `force` is not set (a chunk asked for again after a reference). True when
    /// `lane` holds it.
    @discardableResult
    public func claim(
        _ id: String, peer: String, lane: LaneSubject, role: LaneFollowRole, now: Date,
        force: Bool = false
    ) -> Bool {
        lock.withLock {
            var device = devices[peer] ?? Device()
            defer { devices[peer] = device }
            if !force, Self.reference(device.holders[id], lane: lane, role: role, now: now) != nil {
                return false
            }
            Self.replace(&device, id, Holder(lane: lane, role: role, state: .claimed))
            return true
        }
    }

    /// Every chunk `lane` claimed for `peer` and has not sent: its queue was dropped (a reset).
    public func releaseClaims(peer: String, lane: LaneSubject) {
        lock.withLock {
            guard var device = devices[peer], let held = device.held[lane] else { return }
            for id in held where Self.claimed(device.holders[id], by: lane) {
                device.holders[id] = nil
                device.held[lane]?.remove(id)
            }
            devices[peer] = device
        }
    }

    /// `lane` gave up one claim on `id` without sending it.
    public func release(_ id: String, peer: String, lane: LaneSubject) {
        lock.withLock {
            guard Self.claimed(devices[peer]?.holders[id], by: lane) else { return }
            devices[peer]?.holders[id] = nil
            devices[peer]?.held[lane]?.remove(id)
        }
    }

    /// `lane`, followed in `role`, produced frame `frameSeq` carrying the bytes of `ids` to `peer`.
    public func sent(
        _ ids: [String], peer: String, lane: LaneSubject, role: LaneFollowRole, frameSeq: UInt64
    ) {
        guard !ids.isEmpty else { return }
        lock.withLock {
            var device = devices[peer] ?? Device()
            let holder = Holder(lane: lane, role: role, state: .inFlight(frameSeq: frameSeq))
            for id in ids { Self.replace(&device, id, holder) }
            device.frames[lane, default: []].append((frameSeq, ids))
            device.framedIDs[lane, default: 0] += ids.count
            // A follower that stops acking: its oldest frames are forgotten, and their chunks go
            // as bytes again should another lane need them.
            while device.framedIDs[lane, default: 0] > Self.inFlightCapacity,
                let oldest = device.frames[lane]?.first
            {
                device.frames[lane]?.removeFirst()
                device.framedIDs[lane, default: 0] -= oldest.ids.count
                for id in oldest.ids {
                    guard let holder = device.holders[id], holder.lane == lane,
                        holder.state == .inFlight(frameSeq: oldest.frameSeq)
                    else { continue }
                    device.holders[id] = nil
                    device.held[lane]?.remove(id)
                }
            }
            devices[peer] = device
        }
    }

    /// `peer` acked `lane`'s frames through `frameSeq` at `now`: what they carried is in its cache.
    public func acked(peer: String, lane: LaneSubject, through frameSeq: UInt64, now: Date) {
        lock.withLock {
            guard var device = devices[peer], let frames = device.frames[lane] else { return }
            var done = 0
            var ids = 0
            for frame in frames {
                guard frame.frameSeq <= frameSeq else { break }
                done += 1
                ids += frame.ids.count
                for id in frame.ids {
                    guard var holder = device.holders[id], holder.lane == lane,
                        holder.state == .inFlight(frameSeq: frame.frameSeq)
                    else { continue }
                    holder.state = .acked(at: now)
                    device.holders[id] = holder
                    device.held[lane]?.remove(id)
                    device.ackedOrder.append(id)
                    device.ackedCount += 1
                }
            }
            if done == frames.count {
                device.frames[lane] = nil
                device.framedIDs[lane] = nil
            } else {
                device.frames[lane] = Array(frames.dropFirst(done))
                device.framedIDs[lane, default: 0] -= ids
            }
            Self.trimAcked(&device)
            devices[peer] = device
        }
    }

    /// `lane`'s stream to `peer` started over or ended: what it claimed or had in flight is not
    /// coming (a re-attach drops what its outbox held). What `peer` acked stays.
    public func forget(peer: String, lane: LaneSubject) {
        lock.withLock {
            guard var device = devices[peer] else { return }
            for id in device.held[lane] ?? [] where device.holders[id]?.lane == lane {
                if case .acked = device.holders[id]?.state { continue }
                device.holders[id] = nil
            }
            device.held[lane] = nil
            device.frames[lane] = nil
            device.framedIDs[lane] = nil
            devices[peer] = device
        }
    }

    /// `peer` is gone.
    public func forget(peer: String) {
        _ = lock.withLock { devices.removeValue(forKey: peer) }
    }

    /// `lane` is served no more: its stream to every device ended.
    public func forget(lane: LaneSubject) {
        let peers = lock.withLock { Array(devices.keys) }
        for peer in peers { forget(peer: peer, lane: lane) }
    }

    /// How many chunks each state holds for `peer` (diagnostics).
    public func counts(peer: String) -> (claimed: Int, inFlight: Int, acked: Int) {
        lock.withLock {
            var counts = (claimed: 0, inFlight: 0, acked: 0)
            for holder in devices[peer].map({ Array($0.holders.values) }) ?? [] {
                switch holder.state {
                case .claimed: counts.claimed += 1
                case .inFlight: counts.inFlight += 1
                case .acked: counts.acked += 1
                }
            }
            return counts
        }
    }

    private static func reference(
        _ holder: Holder?, lane: LaneSubject, role: LaneFollowRole, now: Date
    ) -> Reference? {
        guard let holder, holder.lane != lane else { return nil }
        switch holder.state {
        case .acked(let at):
            return now.timeIntervalSince(at) < recentAckWindow ? .acked : nil
        case .claimed:
            // Standby before mirrors: a mirror's queue holds back only another mirror.
            return holder.role == .mirror && role != .mirror ? nil : .carried
        case .inFlight:
            return .carried
        }
    }

    private static func claimed(_ holder: Holder?, by lane: LaneSubject) -> Bool {
        guard let holder, holder.lane == lane, case .claimed = holder.state else { return false }
        return true
    }

    private static func replace(_ device: inout Device, _ id: String, _ new: Holder) {
        if let old = device.holders[id] {
            if case .acked = old.state {
                device.ackedCount -= 1
            } else if old.lane != new.lane {
                device.held[old.lane]?.remove(id)
            }
        }
        device.holders[id] = new
        device.held[new.lane, default: []].insert(id)
    }

    /// Drops the oldest acks past `ackedCapacity` (a hint lost, never a chunk), and the places
    /// chunks acked again since left behind.
    private static func trimAcked(_ device: inout Device) {
        while device.ackedCount > ackedCapacity, device.ackedHead < device.ackedOrder.count {
            let id = device.ackedOrder[device.ackedHead]
            device.ackedHead += 1
            if case .acked = device.holders[id]?.state {
                device.holders[id] = nil
                device.ackedCount -= 1
            }
        }
        if device.ackedOrder.count - device.ackedHead > 2 * ackedCapacity {
            var seen = Set<String>()
            var kept: [String] = []
            for id in device.ackedOrder[device.ackedHead...].reversed() where seen.insert(id).inserted {
                if case .acked = device.holders[id]?.state { kept.append(id) }
            }
            device.ackedOrder = kept.reversed()
            device.ackedHead = 0
        } else if device.ackedHead >= 4_096, device.ackedHead * 2 >= device.ackedOrder.count {
            device.ackedOrder.removeFirst(device.ackedHead)
            device.ackedHead = 0
        }
    }
}

/// Why a publisher began a reset of a follower (diagnostics; nothing on the wire).
public enum LaneResetReason: String, Sendable, Equatable {
    /// The attach carried no cursor.
    case firstAttach = "first-attach"
    /// The attach's cursor is another epoch's, or fell out of what the ring replays.
    case staleCursor = "stale-cursor"
    /// A chunk a follower named missing exists nowhere any more.
    case missingChunks = "missing-chunks"
    /// A parked follower fell behind what the ring can replay.
    case budget
}

/// A reset whose first part went out to one follower: its listing's part count and estimated
/// plaintext bytes.
public struct LaneResetEvent: Sendable, Equatable {
    public var peer: String
    public var reason: LaneResetReason
    public var parts: Int
    public var bytes: Int
    /// B9 W2: how it was seeded from what the follower declared; nil for a full reset.
    public var seed: LaneResetSeed? = nil
}

/// The owner side of one lane (B5 §3.2, §3.5): the capturer's shadow, the op ring, and every
/// attached follower's position. Pure over what it is handed: the node supplies listings, acks
/// and the clock, and sends the frames this returns, in order, on each follower's connection.
///
/// Frame cadence, per follower:
/// - every capture with a real difference: its ops, and the chunks the follower lacks;
/// - a step fence (`fence`): first the ops captured up to it, then one frame with the
///   checkpoint (if the follower wants them), `checkpointLaneOpSeq` and the owner's tree ID;
/// - for a standby, the session's open trace tail since what it was last sent (`traceTailFrames`);
/// - a header-only keepalive once nothing else went out for `keepaliveInterval`.
public struct LanePublisher: Sendable {
    public static let keepaliveInterval: TimeInterval = 5

    /// Whether `peer` may be sent a frame of about `estimatedBytes` now; the node reserves the
    /// bytes on the peer's budget when it says yes. Asked once per frame, before the frame is
    /// sealed: a no produces nothing and moves nothing, and the follower stays parked where it
    /// was until a later `catchUp`.
    public typealias Admission = (_ peer: String, _ estimatedBytes: Int) -> Bool

    /// What a batch frame's estimate adds to its payload: envelope, frame header, JSON slack.
    public static let frameOverheadEstimate = 64 * 1024
    /// What a frame without sealed ops (events, a revert) adds to its measured payload.
    public static let unsealedFrameOverheadEstimate = 4 * 1024
    /// Missing chunk IDs one follower may have queued; more are dropped, and a later ack names
    /// them again.
    public static let maxQueuedMissingChunks = 262_144
    /// Fences owed to one follower that is not caught up; the oldest give way.
    public static let maxOwedFences = 64

    /// Per follower, everything not yet produced is derived on demand by `catchUp`, in this
    /// order: the parts of a reset, then the chunks its acks named missing, then the ring's ops
    /// after `producedOpSeq` with the fences owed to it at their cut. Captures made while it is
    /// parked are not queued for it: it takes them from the ring later, coalesced, in opSeq order.
    public struct Follower: Sendable {
        public let peer: String
        public var role: LaneFollowRole
        public var wantsCheckpoints: Bool
        public var frameSeq: UInt64 = 0
        /// Resets begun for this follower, across its re-attaches (an attach replaces the
        /// follower's other state but not this count): a climbing number on an idle lane is a
        /// reset loop (the 1033 soak's laneFrame every ~21 s).
        public internal(set) var resetsBegun = 0
        public var ackedOpSeq: UInt64 = 0
        public var lastFrameAt: Date
        /// Set while a reset listing is out and not yet acked as applied.
        public var resetOpSeq: UInt64?
        /// A standby's transcript position: the last event seq it holds, at the revert epoch it
        /// holds it at. Nil for a follower that asked for no transcript.
        public var transcript: LaneTranscriptCursor?
        /// What a standby was last sent of the session's open trace tail; nil before the first.
        public var traceTail: LaneTraceTail.Position?
        /// The last op produced for this follower (handed to the node to send). It trails the
        /// ring's tip while the follower is parked.
        public internal(set) var producedOpSeq: UInt64 = 0
        var sent = LaneChunkLedger()
        /// The reset whose parts are still to go out, one admitted frame at a time.
        var pendingReset: PendingReset?
        /// The frame that carried the newest reset's last part: an ack from before it speaks of
        /// the tree the reset replaced.
        var resetLastFrameSeq: UInt64?
        var missing = MissingChunks()
        var inFlight = ChunksInFlight()
        var owedFences: [OwedFence] = []
        /// B9 W2: it takes a chunk another of its lanes carries as a reference
        /// (`LaneFollowRequest.chunkRefs`), so this lane consults `sharedChunks` before sending one.
        public internal(set) var takesChunkRefs = false
        /// B9 W2: the tree and base it declared holding when it attached, for the reset that attach
        /// begins only (`LaneResetSeed`).
        var declaredTree: String?
        var declaredBase: String?
        /// B9 W2: that attach brought a cursor of this epoch past the last native op
        /// (`lastNativeOpSeq`): it holds the native file as the owner streamed it.
        var nativeCurrent = false
        /// B9 W2: chunks this lane sent it a reference for in place of the bytes; asked for again,
        /// they go as bytes.
        var referenced = ReferencedChunks()

        /// Whether a part of a reset is still to go out.
        public var isResetting: Bool { pendingReset != nil }
        /// Canary 1036: a reset none of whose parts went out yet (the one `resetStartHeld` holds).
        public var hasUnstartedReset: Bool { pendingReset.map { $0.next == 0 } ?? false }
        /// Chunks its acks named missing and that were not resent yet.
        public var queuedMissingChunks: Int { missing.count }
        /// Fences recorded for it and not yet produced.
        public var owedFenceCount: Int { owedFences.count }
    }

    /// A reset in progress: the shadow's listing as it stood at `reset.opSeq`, in parts under the
    /// frame cap (none until its first part is admitted). `next` is the first part not yet produced.
    struct PendingReset: Sendable {
        var reset: LaneReset
        var treeID: String
        var base: String?
        var parts: [[String: LaneEntry]]
        /// Each part's estimated plaintext size, for its admission.
        var sizes: [Int]
        /// Why it began, for the event its first part records.
        var reason: LaneResetReason
        var next = 0
        /// B9 W2: `.tree` is decided when it begins, and goes as it was then (no listing to take);
        /// `.base` is decided with the listing.
        var seed: LaneResetSeed? = nil
    }

    /// A step fence recorded for a follower that was not caught up when it was cut, produced
    /// when the follower's ops reach `laneOpSeq`.
    struct OwedFence: Sendable {
        var laneOpSeq: UInt64
        var transcriptSeq: UInt64?
        var checkpoint: AgentStepCheckpoint?
        var nativeCut: NativeCut?
        /// The owner's tree ID at the cut, not when the fence finally goes out.
        var treeID: String
    }

    /// The chunk IDs a follower named missing, oldest first, without repeats and bounded.
    struct MissingChunks: Sendable {
        private var order: [String] = []
        private var head = 0
        private var members = Set<String>()

        var isEmpty: Bool { members.isEmpty }
        var count: Int { members.count }
        var pending: ArraySlice<String> { order[head...] }

        func contains(_ id: String) -> Bool { members.contains(id) }

        /// False when the queue is full: the ID is dropped, for a later ack to name again.
        mutating func append(_ id: String) -> Bool {
            guard members.count < LanePublisher.maxQueuedMissingChunks else { return false }
            if members.insert(id).inserted { order.append(id) }
            return true
        }

        mutating func removeFirst(_ count: Int) {
            let end = min(head + count, order.count)
            for id in order[head..<end] { members.remove(id) }
            head = end
            if head >= 4_096, head * 2 >= order.count {
                order.removeFirst(head)
                head = 0
            }
        }

        mutating func removeAll() {
            order.removeAll()
            head = 0
            members.removeAll()
        }
    }

    /// The chunks of frames produced for a follower that its acks have not reached yet: an ack
    /// older than the frame that carries a chunk cannot mean that chunk was lost.
    struct ChunksInFlight: Sendable {
        private var frames: [(frameSeq: UInt64, ids: [String])] = []
        private var head = 0
        private var sentAt: [String: UInt64] = [:]

        func isInFlight(_ id: String, after frameSeq: UInt64) -> Bool {
            (sentAt[id] ?? 0) > frameSeq
        }

        mutating func note(_ ids: [String], frameSeq: UInt64) {
            guard !ids.isEmpty else { return }
            frames.append((frameSeq, ids))
            for id in ids { sentAt[id] = frameSeq }
            while sentAt.count > LanePublisher.maxQueuedMissingChunks, head < frames.count {
                dropFirst()
            }
        }

        mutating func acked(through frameSeq: UInt64) {
            while head < frames.count, frames[head].frameSeq <= frameSeq { dropFirst() }
            if head >= 1_024, head * 2 >= frames.count {
                frames.removeFirst(head)
                head = 0
            }
        }

        private mutating func dropFirst() {
            let frame = frames[head]
            head += 1
            for id in frame.ids where sentAt[id] == frame.frameSeq { sentAt[id] = nil }
        }
    }

    /// B9 W2: the chunks one lane referenced to a follower, bounded like `ChunksInFlight`: past
    /// `maxQueuedMissingChunks` the oldest are forgotten (a hint lost: one asked for again is
    /// referenced once more before it goes as bytes).
    struct ReferencedChunks: Sendable {
        private var order: [String] = []
        private var head = 0
        private var members = Set<String>()

        func contains(_ id: String) -> Bool { members.contains(id) }

        mutating func formUnion(_ ids: [String]) {
            for id in ids where members.insert(id).inserted { order.append(id) }
            while members.count > LanePublisher.maxQueuedMissingChunks, head < order.count {
                members.remove(order[head])
                head += 1
            }
            if order.count - head > 2 * LanePublisher.maxQueuedMissingChunks {
                // Chunks asked for again since left their places behind.
                var seen = Set<String>()
                order = Array(order[head...].reversed().filter {
                    members.contains($0) && seen.insert($0).inserted
                }.reversed())
                head = 0
            } else if head >= 4_096, head * 2 >= order.count {
                order.removeFirst(head)
                head = 0
            }
        }

        /// Whether `id` was referenced; it is not any more.
        mutating func remove(_ id: String) -> Bool { members.remove(id) != nil }

        mutating func removeAll() {
            order.removeAll()
            head = 0
            members.removeAll()
        }
    }

    /// Events per frame: bounds a frame however many events a busy turn appends at once.
    public static let maxEventsPerFrame = 256

    public let subject: LaneSubject
    public let writerDeviceID: String
    public let ownerGeneration: UInt64?
    public let sealer: LaneSealer
    public private(set) var capturer: LaneCapturer
    public private(set) var log: LaneOpLog
    public private(set) var followers: [String: Follower] = [:]
    public private(set) var stats = LanePublisherStats()
    /// Resets whose first part went out since `drainResetEvents`, oldest first; bounded, the
    /// oldest dropped. One whose follower is held back (admission refuses its first part) is
    /// recorded once it starts, not each time it begins again.
    public private(set) var resetEvents: [LaneResetEvent] = []
    static let maxResetEvents = 256
    /// B9 W2: what each follower device holds or is about to of this owner's chunks across all
    /// the lanes it follows here, shared by the node's publishers. Nil: every lane sends its own
    /// copy, as before.
    public var sharedChunks: LaneFollowerChunks?
    /// B9 W2: chunks sent as references since `drainDedupe`, and their bytes, per peer.
    public private(set) var dedupedByPeer: [String: DedupeCount] = [:]
    /// Canary 1036: the peers whose connection is backlogged now (the node sets this before each
    /// producing call). A reset none of whose parts went out yet does not start for them: its
    /// listing and the chunk fill behind it would queue megabytes behind a paused connection,
    /// where every other lane's keepalive already waits. A reset under way goes on, and a
    /// listing-only one (`LaneResetSeed.tree`, one small frame) is not held. Nothing else
    /// changes: the follower stays parked (`isParked`) and a later catch-up starts it.
    public var resetStartHeld: Set<String> = []
    /// B9 W2: the last op of the ring's epoch that may have touched the native file (one
    /// `publish(ops:)` logged; for a ring handed over, its tip, whose ops this publisher cannot
    /// tell): a follower whose cursor is past it holds the native file as the owner streamed it.
    private var lastNativeOpSeq: UInt64

    /// B9 W2: chunks one lane sent a peer as references, and their bytes.
    public struct DedupeCount: Sendable, Equatable {
        public var chunks = 0
        public var bytes = 0
    }

    /// The references sent per peer since the last call.
    public mutating func drainDedupe() -> [String: DedupeCount] {
        defer { dedupedByPeer.removeAll() }
        return dedupedByPeer
    }

    public init(
        subject: LaneSubject, writerDeviceID: String, ownerGeneration: UInt64?,
        sealer: LaneSealer, capturer: LaneCapturer, log: LaneOpLog
    ) {
        self.subject = subject
        self.writerDeviceID = writerDeviceID
        self.ownerGeneration = ownerGeneration
        self.sealer = sealer
        self.capturer = capturer
        self.log = log
        lastNativeOpSeq = log.lastOpSeq
    }

    public var isEmpty: Bool { followers.isEmpty }
    public var cursor: LaneCursor { log.cursor }

    /// The paths `publish(listing)` would send ops for (phase 4 asks the implicit locks first).
    public func changedPaths(_ listing: LaneListing) -> Set<String> {
        capturer.changedPaths(listing)
    }

    /// Whether every attached follower has applied the lane through `opSeq`, a listing it was
    /// reset to included: the "applied to checkout" fence of phase 4's lock release. No
    /// follower is vacuously true; one that detaches no longer counts, and holds a reset on
    /// re-attach that protects whatever it edited meanwhile.
    public func allFollowersApplied(through opSeq: UInt64) -> Bool {
        followers.values.allSatisfy { $0.resetOpSeq == nil && $0.ackedOpSeq >= opSeq }
    }
    public var treeID: String { capturer.treeID }

    /// Sets the shadow from the tree without emitting ops: a new epoch's starting point. A
    /// degraded listing is refused (`LaneCapturer.seed`), and the shadow left as it was.
    /// `retaining` names the paths whose edit is parked and the lane's entry for each (nil: a file
    /// only the edit created); see `LaneCapturer.seed`.
    @discardableResult
    public mutating func seed(
        _ listing: LaneListing, retaining: [String: LaneEntry?] = [:]
    ) -> LaneSeedOutcome {
        capturer.seed(listing, retaining: retaining)
    }

    /// Whether the owner cannot vouch for its whole tree: the last listing was degraded, or some
    /// path is uncertain. Nothing is removed on its account; the node logs and counts it.
    public var isDegraded: Bool { degradedReason != nil }

    /// Why `isDegraded`, or nil.
    public var degradedReason: String? {
        if let reason = capturer.degradedReason { return reason }
        guard let first = capturer.uncertain.min() else { return nil }
        return "\(capturer.uncertain.count) uncertain paths (first \(first))"
    }

    /// Paths this host's own lane follower just wrote (digest) or removed (nil) in the tree this
    /// publisher captures: apply echoes, never streamed back (B5 §3.2).
    public mutating func noteApplied(_ touched: [String: String?]) {
        for (path, digest) in touched {
            if let digest { capturer.noteApplied(path: path, digest: digest) }
            else { capturer.noteAppliedRemoval(path: path) }
        }
    }

    // MARK: - Attach

    /// A follower attached, or attached again. A cursor the ring still reaches resumes there:
    /// the follower is produced through its cursor, and the replay runs through `catchUp` under
    /// `admit` (a header alone when nothing was admitted or nothing is left). Anything else (no
    /// cursor, another epoch, fell out of the ring) is reset, its parts admitted the same way.
    public mutating func attach(
        peer: String, request: LaneFollowRequest, now: Date,
        admit: Admission = { _, _ in true }
    ) -> [LaneFrame] {
        // A mirror (B9) takes tree ops only: no checkpoint, whatever it asked.
        var follower = Follower(
            peer: peer, role: request.role.effective,
            wantsCheckpoints: request.wantsCheckpoints && request.role.effective != .mirror,
            lastFrameAt: now)
        // Frame numbering continues across re-attaches, so a follower can tell old from new.
        follower.frameSeq = followers[peer]?.frameSeq ?? 0
        follower.resetsBegun = followers[peer]?.resetsBegun ?? 0
        if follower.role == .standby { follower.transcript = request.transcript }
        // B9 W2: a re-attach drops what its outbox held, so what this lane claimed or had in
        // flight for the device is not coming; other lanes no longer count on it.
        sharedChunks?.forget(peer: peer, lane: subject)
        follower.takesChunkRefs = request.chunkRefs
        if let cursor = request.cursor, log.canReplay(from: cursor),
            let records = log.records(after: cursor.opSeq)
        {
            stats.cursorResumes += 1
            follower.ackedOpSeq = cursor.opSeq
            follower.producedOpSeq = cursor.opSeq
            // A follower at a replayable cursor applied every op before it, so it holds the
            // chunks of every path the replay does not touch; a lost one is named in an ack.
            let touched = Set(records.flatMap(\.op.paths))
            for (path, entry) in capturer.entries where !touched.contains(path) {
                for id in entry.chunks ?? [] { follower.sent.insert(id) }
            }
            followers[peer] = follower
            let frames = catchUp(peer: peer, now: now, admit: admit)
            return frames.isEmpty ? [header(for: peer, now: now)] : frames
        }
        // B9 W2: what it holds seeds the reset this attach begins (`beginReset`, `resetSnapshot`).
        follower.declaredTree = request.localTreeID
        follower.declaredBase = request.localBase
        // A cursor of this epoch past the last native op: no native byte went out since it.
        follower.nativeCurrent = request.cursor.map {
            $0.epoch == log.epoch && $0.opSeq >= lastNativeOpSeq && $0.opSeq <= log.lastOpSeq
        } ?? false
        followers[peer] = follower
        return reset(
            peer: peer, now: now, admit: admit,
            reason: request.cursor == nil ? .firstAttach : .staleCursor)
    }

    /// Why `attach(request)` would reset the follower, or nil when it resumes from the cursor.
    /// Mirrors `attach`'s decision; the node asks it before attaching to pace first resets.
    public func attachResetReason(for request: LaneFollowRequest) -> LaneResetReason? {
        guard let cursor = request.cursor else { return .firstAttach }
        if log.canReplay(from: cursor), log.records(after: cursor.opSeq) != nil { return nil }
        return .staleCursor
    }

    /// B9 W4: an attached follower switched its role in place (`LaneRoleSwitch`): its position,
    /// chunk ledger and outstanding reset stay as they are, so nothing is listed or replayed
    /// again; only what the role takes changes. A mirror takes no checkpoint, transcript or trace
    /// tail, and its owed fences go; a standby takes checkpoints (its transcript comes with its
    /// next attach, which names its position). The native file a mirror never held is not this
    /// publisher's to restart: the node restarts the session's native tail (`LaneNativeTail`),
    /// whose ops then reach every follower from the ring after its cursor. False when `peer` is
    /// not attached or already holds `role`.
    @discardableResult
    public mutating func switchRole(peer: String, to role: LaneFollowRole, now: Date) -> Bool {
        guard var follower = followers[peer] else { return false }
        let effective = role.effective
        guard follower.role != effective else { return false }
        follower.role = effective
        if effective == .mirror {
            follower.wantsCheckpoints = false
            follower.transcript = nil
            follower.traceTail = nil
            follower.owedFences.removeAll()
        } else if effective == .standby {
            follower.wantsCheckpoints = true
        }
        follower.lastFrameAt = now
        followers[peer] = follower
        return true
    }

    /// Whether `attach(request)` resets the follower without a listing (B9 W2,
    /// `LaneResetSeed.tree`): it brings no cursor the ring replays, and declares the tree this
    /// lane's shadow holds now (never an empty one). Mirrors `attach`'s decision; such a reset is
    /// one small frame and no chunk fill, so the node gives it no first-reset slot. A follower
    /// holding the native file still has it go out again after the reset, paced as any reset's
    /// is, unless its cursor is of this epoch and past the last native op (`nativeTailKept`).
    public func attachSeedsFromTree(_ request: LaneFollowRequest) -> Bool {
        guard attachResetReason(for: request) != nil, let declared = request.localTreeID,
            !capturer.shadow.isEmpty
        else { return false }
        return declared == capturer.treeID
    }

    /// The bytes of the chunks `ids` name, for a log line: exact for what the ring holds, else
    /// an even share of the owning entry's size. Reads no file.
    public func missingChunkBytes(_ ids: [String]) -> Int {
        var bytes = 0
        var unknown = Set<String>()
        for id in ids {
            if let data = log.chunk(id) { bytes += data.count } else { unknown.insert(id) }
        }
        guard !unknown.isEmpty else { return bytes }
        for entry in capturer.entries.values {
            guard let chunks = entry.chunks, !chunks.isEmpty else { continue }
            let share = Int(entry.size) / chunks.count
            for id in chunks where unknown.contains(id) { bytes += share }
        }
        return bytes
    }

    /// The resets started (first part out) since the last call, oldest first.
    public mutating func drainResetEvents() -> [LaneResetEvent] {
        defer { resetEvents.removeAll() }
        return resetEvents
    }

    public mutating func detach(peer: String) {
        followers[peer] = nil
        sharedChunks?.forget(peer: peer, lane: subject)
    }

    /// Resets `peer`: the shadow's listing at the ring's tip, split across frames under the cap
    /// and produced lazily, one admitted part at a time (`catchUp`); no op goes to it until the
    /// last part is out. No chunk bytes travel with it; the follower names what its cache lacks.
    /// An uncertain path goes without its chunk list (digest only), so the follower keeps the
    /// bytes it has rather than ask for ones the owner may not be able to read.
    public mutating func reset(
        peer: String, now: Date, admit: Admission = { _, _ in true },
        reason: LaneResetReason = .firstAttach
    ) -> [LaneFrame] {
        guard followers[peer] != nil else { return [] }
        beginReset(peer, reason: reason)
        return catchUp(peer: peer, now: now, admit: admit)
    }

    private mutating func beginReset(_ peer: String, reason: LaneResetReason) {
        stats.resets += 1
        stats.resetsByRole[followers[peer]?.role ?? .follower, default: 0] += 1
        followers[peer]?.resetsBegun += 1
        followers[peer]?.sent.removeAll()
        followers[peer]?.missing.removeAll()
        // B9 W2: what it had queued goes unsent, and what this lane referenced is asked afresh.
        followers[peer]?.referenced.removeAll()
        sharedChunks?.releaseClaims(peer: peer, lane: subject)
        // B9 W2: only the reset an attach begins is seeded from what that attach declared.
        let declared = Self.seedsFromDeclaration(reason) ? followers[peer]?.declaredTree : nil
        let nativeCurrent = Self.seedsFromDeclaration(reason)
            && followers[peer]?.nativeCurrent == true
        followers[peer]?.declaredTree = nil
        followers[peer]?.nativeCurrent = false
        if !Self.seedsFromDeclaration(reason) { followers[peer]?.declaredBase = nil }
        if let declared, !capturer.shadow.isEmpty, case let treeID = capturer.treeID,
            declared == treeID
        {
            // The follower holds this very tree: one empty part, taken as the tree stands now and
            // never listed again (the ops captured meanwhile replay from the ring after it). One
            // that holds the native file as the owner streamed it keeps the native tail going.
            if nativeCurrent, followers[peer]?.role != .mirror { stats.nativeTailKept += 1 }
            let pending = PendingReset(
                reset: LaneReset(
                    manifestID: treeID, writerDeviceID: writerDeviceID, opSeq: log.lastOpSeq,
                    base: capturer.base, seed: .tree),
                treeID: treeID, base: capturer.base, parts: [[:]],
                sizes: [Self.listingOnlyEstimate], reason: reason, seed: .tree)
            followers[peer]?.resetOpSeq = pending.reset.opSeq
            followers[peer]?.pendingReset = pending
            return
        }
        // Not listed yet: the listing is taken when its first part is admitted (`resetPart`), so
        // a follower held back meanwhile (a first reset waiting for its slot) holds no copy of it.
        let reset = LaneReset(
            manifestID: "", writerDeviceID: writerDeviceID, opSeq: log.lastOpSeq,
            base: capturer.base)
        let pending = PendingReset(
            reset: reset, treeID: "", base: capturer.base, parts: [],
            sizes: [firstPartEstimate()], reason: reason)
        followers[peer]?.resetOpSeq = reset.opSeq
        followers[peer]?.pendingReset = pending
    }

    /// What the first part of a reset listing weighs, read without taking the listing: the
    /// shadow's entries at `listingCost` each, up to one part's budget.
    private func firstPartEstimate() -> Int {
        var bytes = 0
        for (path, entry) in capturer.entries {
            bytes += Self.listingCost(path, entry)
            if bytes >= LaneSealer.plaintextBudget { return LaneSealer.plaintextBudget }
        }
        return bytes
    }

    /// One listed path's share of a reset part.
    private static func listingCost(_ path: String, _ entry: LaneEntry) -> Int {
        200 + path.utf8.count + (entry.chunks?.count ?? 0) * 70
    }

    /// What a listing-only reset's one part weighs (B9 W2): a header, a tree ID and a base.
    static let listingOnlyEstimate = 1024

    /// Whether a reset begun for `reason` is seeded from what the follower's attach declared:
    /// the one its attach began (B9 W2); a reset after a lost chunk or a fall behind the ring is
    /// of a tree that has moved since.
    private static func seedsFromDeclaration(_ reason: LaneResetReason) -> Bool {
        reason == .firstAttach || reason == .staleCursor
    }

    /// A reset's first part went out: the event the node logs (`drainResetEvents`).
    private mutating func noteResetStarted(_ peer: String, _ pending: PendingReset) {
        resetEvents.append(LaneResetEvent(
            peer: peer, reason: pending.reason, parts: pending.parts.count,
            bytes: pending.sizes.reduce(0, +), seed: pending.seed))
        if resetEvents.count > Self.maxResetEvents {
            resetEvents.removeFirst(resetEvents.count - Self.maxResetEvents)
        }
        if pending.seed == .tree { stats.seededListingOnly += 1 }
        if pending.seed == .base { stats.seededFromGit += 1 }
        // The listing is taken: what the attach declared has served.
        followers[peer]?.declaredBase = nil
    }

    /// The shadow's listing at the ring's tip, in parts. Marked `LaneResetSeed.base` when the
    /// follower declared the base this listing sits on (`declaredBase`, B9 W2).
    private func resetSnapshot(reason: LaneResetReason, declaredBase: String? = nil) -> PendingReset {
        var entries = capturer.entries
        for path in capturer.uncertain { entries[path]?.chunks = nil }
        let treeID = LaneEntry.treeID(entries)
        let seed: LaneResetSeed? = declaredBase != nil && declaredBase == capturer.base
            && Self.seedsFromDeclaration(reason) ? .base : nil
        let reset = LaneReset(
            manifestID: treeID, writerDeviceID: writerDeviceID, opSeq: log.lastOpSeq,
            base: capturer.base, seed: seed)
        var parts: [[String: LaneEntry]] = [[:]]
        var sizes = [0]
        for path in entries.keys.sorted() {
            let entry = entries[path]!
            let cost = Self.listingCost(path, entry)
            if sizes[sizes.count - 1] + cost > LaneSealer.plaintextBudget,
                !parts[parts.count - 1].isEmpty
            {
                parts.append([:])
                sizes.append(0)
            }
            parts[parts.count - 1][path] = entry
            sizes[sizes.count - 1] += cost
        }
        return PendingReset(
            reset: reset, treeID: treeID, base: capturer.base, parts: parts, sizes: sizes,
            reason: reason, seed: seed)
    }

    // MARK: - Publish

    /// Captures `listing`'s scope into the ring, then catches every follower up under `admit`.
    /// Returns the frames per peer (empty for a parked one); empty when nothing really changed.
    public mutating func publish(
        _ listing: LaneListing, withholding: Set<String> = [], now: Date,
        admit: Admission = { _, _ in true }
    ) -> [String: [LaneFrame]] {
        let capture = capturer.capture(listing, withholding: withholding)
        guard !capture.isEmpty else { return [:] }
        let records = log.append(capture.ops, newChunks: capture.newChunks)
        let fresh = Fresh(records: records, chunks: capture.chunks)
        var out: [String: [LaneFrame]] = [:]
        for peer in followers.keys.sorted() {
            out[peer] = catchUp(peer: peer, now: now, fresh: fresh, admit: admit)
        }
        return out
    }

    /// Ops that are not a tree diff (the native resume file's appends and resets): logged in the
    /// ring like any capture, so a cursor replay carries them, then every follower is caught up
    /// under `admit`. The node paces how much it reads for them across all followers alike
    /// (one native tail for all, restarted on a reset of a follower that holds the file,
    /// `LanePublisherStats.nativeTailResets`), so it should poll only when no such follower
    /// `isParked`. A mirror takes them hollow (`hollowed`).
    public mutating func publish(
        ops: [LaneOp], now: Date, admit: Admission = { _, _ in true }
    ) -> [String: [LaneFrame]] {
        guard !ops.isEmpty else { return [:] }
        let records = log.append(ops)
        if ops.contains(where: Self.isNative) { lastNativeOpSeq = log.lastOpSeq }
        let fresh = Fresh(records: records, chunks: [:])
        var out: [String: [LaneFrame]] = [:]
        for peer in followers.keys.sorted() {
            out[peer] = catchUp(peer: peer, now: now, fresh: fresh, admit: admit)
        }
        return out
    }

    /// Whether a follower takes the native file (B9): a standby or a lease holder. The node
    /// polls it only then; a lane only mirrors follow never reads it.
    public var wantsNative: Bool {
        followers.values.contains { $0.role == .standby || $0.role == .lease }
    }

    /// B9 W2: whether `op` touches the native file (`lastNativeOpSeq`).
    private static func isNative(_ op: LaneOp) -> Bool {
        switch op {
        case .nativeAppend, .nativeReset: return true
        default: return false
        }
    }

    /// A native append as a mirror takes it (B9 §3.3): the record and its opSeq, without the
    /// bytes, so the op costs the mirror's frame (and its admission) only its header, and the
    /// follower's opSeqs stay contiguous. Any other op is returned as it is.
    static func hollowed(_ record: LaneOpRecord) -> LaneOpRecord {
        guard case .nativeAppend(let id, let path, let offset, let bytes) = record.op, !bytes.isEmpty
        else { return record }
        return LaneOpRecord(
            opSeq: record.opSeq,
            op: .nativeAppend(backendSessionID: id, relativePath: path, offset: offset, bytes: Data()))
    }

    // MARK: - Transcript

    /// Every follower that streams the transcript, with the position it holds.
    public var transcriptCursors: [String: LaneTranscriptCursor] {
        followers.compactMapValues(\.transcript)
    }

    /// Transcript frames for `peer`: a revert first when the owner's revert epoch is not the one
    /// the follower holds (it truncates to `revert.throughSeq`, then takes the events after it),
    /// then `events` in frames of at most `maxEventsPerFrame`, each admitted at its measured size
    /// before it is produced; the first refusal ends the run. Moves the follower's position to
    /// the last event sent, so what was refused goes on a later call from there.
    public mutating func transcriptFrames(
        for peer: String, events: [AgentEvent], revert: LaneTranscriptRevert?, now: Date,
        admit: Admission = { _, _ in true }
    ) -> [LaneFrame] {
        guard let cursor = followers[peer]?.transcript else { return [] }
        var frames: [LaneFrame] = []
        var held = cursor.afterSeq
        var epoch = cursor.revertEpoch
        if let revert {
            let estimate = Self.unsealedFrameOverheadEstimate + Self.encodedSize(revert)
            guard admitted(peer, estimate, admit),
                let frame = frame(for: peer, batch: nil, revert: revert, now: now)
            else { return [] }
            frames.append(frame)
            held = min(held, revert.throughSeq)
            epoch = revert.revertEpoch
        }
        let fresh = events.filter { $0.seq > held }.sorted { $0.seq < $1.seq }
        var start = 0
        while start < fresh.count {
            let slice = Array(fresh[start..<min(start + Self.maxEventsPerFrame, fresh.count)])
            let estimate = Self.unsealedFrameOverheadEstimate + Self.encodedSize(slice)
            guard admitted(peer, estimate, admit),
                let frame = frame(for: peer, batch: nil, events: slice, now: now)
            else { break }
            start += slice.count
            frames.append(frame)
            held = slice.last?.seq ?? held
        }
        followers[peer]?.transcript = LaneTranscriptCursor(afterSeq: held, revertEpoch: epoch)
        return frames
    }

    // MARK: - Trace tail

    /// Whether any follower takes the session's trace tail (standbys do).
    public var wantsTraceTail: Bool {
        followers.values.contains { $0.role == .standby }
    }

    /// One trace tail frame per standby that has something new, or whose vouch is due
    /// (`LaneTraceTail.delta`): `tail` is the producer's whole unsealed tail. A follower re-attached
    /// starts from the tail's base again, since it may have missed frames. None for one whose
    /// reset has not sent its first part, as with `keepalives`: a frame in an epoch it does not
    /// hold would only make it attach again.
    public mutating func traceTailFrames(
        _ tail: HydrangeaTraceTail, now: Date
    ) -> [String: [LaneFrame]] {
        var out: [String: [LaneFrame]] = [:]
        for peer in followers.keys.sorted()
        where followers[peer]?.role == .standby && followers[peer]?.pendingReset?.next != 0 {
            guard let delta = LaneTraceTail.delta(
                of: tail, after: followers[peer]?.traceTail, now: now),
                let sealed = try? sealer.seal(delta),
                let frame = frame(for: peer, batch: nil, traceTail: sealed, now: now)
            else { continue }
            followers[peer]?.traceTail = LaneTraceTail.position(after: delta, now: now)
            stats.traceTailFrames += 1
            stats.traceTailEvents += delta.events.count
            out[peer] = [frame]
        }
        return out
    }

    /// A step fence (B5 §3.5): call after a `publish` that flushed the tree. One frame per
    /// follower carries the cut's lane position, the transcript position, the checkpoint or
    /// native cut (for followers that want them), and the owner's tree ID at the cut for the
    /// drift check. A caught-up follower gets it at once (if admitted); for any other it is owed,
    /// and produced exactly when its ops reach the cut (right after a reset's last part, for a
    /// cut at or below the reset). Only the newest `maxOwedFences` are kept owed.
    public mutating func fence(
        stepIndex: Int?, transcriptSeq: UInt64?, checkpoint: AgentStepCheckpoint?,
        nativeCut: NativeCut?, now: Date, admit: Admission = { _, _ in true }
    ) -> [String: [LaneFrame]] {
        stats.fences += 1
        let owed = OwedFence(
            laneOpSeq: log.lastOpSeq, transcriptSeq: transcriptSeq, checkpoint: checkpoint,
            nativeCut: nativeCut, treeID: capturer.treeID)
        var out: [String: [LaneFrame]] = [:]
        for peer in followers.keys.sorted() {
            followers[peer]?.owedFences.append(owed)
            if let count = followers[peer]?.owedFences.count, count > Self.maxOwedFences {
                followers[peer]?.owedFences.removeFirst(count - Self.maxOwedFences)
            }
            let frames = catchUp(peer: peer, now: now, admit: admit)
            if !frames.isEmpty { out[peer] = frames }
        }
        return out
    }

    // MARK: - Acks

    /// A follower's ack: its cursor, and chunks its cache lacks. A missing chunk is queued for
    /// resending (once: one already queued, or in a frame the ack predates, is not queued
    /// again), and goes out from `catchUp`, read from the ring or re-read from the tree one
    /// admitted batch at a time; one that no longer exists anywhere resets the follower. Returns
    /// what `catchUp` admits now, so an ack is also what moves a parked follower on.
    public mutating func receive(
        _ ack: LaneAck, from peer: String, now: Date, admit: Admission = { _, _ in true }
    ) -> [LaneFrame] {
        guard var follower = followers[peer], ack.epoch == log.epoch else { return [] }
        follower.ackedOpSeq = max(follower.ackedOpSeq, ack.appliedOpSeq)
        follower.inFlight.acked(through: ack.frameSeq)
        if follower.takesChunkRefs {
            sharedChunks?.acked(peer: peer, lane: subject, through: ack.frameSeq, now: now)
        }
        // An ack from before the newest reset's last part speaks of the tree it replaced.
        let current = follower.pendingReset == nil
            && follower.resetLastFrameSeq.map { ack.frameSeq >= $0 } ?? true
        if current, ack.missingChunks.isEmpty {
            if let resetOpSeq = follower.resetOpSeq, ack.appliedOpSeq >= resetOpSeq {
                // The listing applied: the follower holds every chunk it names.
                follower.resetOpSeq = nil
                for entry in capturer.entries.values {
                    for id in entry.chunks ?? [] { follower.sent.insert(id) }
                }
            }
        } else if current {
            for id in ack.missingChunks
            where !follower.missing.contains(id)
                && !follower.inFlight.isInFlight(id, after: ack.frameSeq)
            {
                // Full: the rest is dropped, and named again by a later ack.
                guard follower.missing.append(id) else { break }
                // B9 W2: queued here, so the device's other lanes reference it rather than send
                // it too. Asked for again after this lane referenced it, it is this lane's to send.
                if follower.takesChunkRefs {
                    let again = follower.referenced.remove(id)
                    sharedChunks?.claim(
                        id, peer: peer, lane: subject, role: follower.role, now: now, force: again)
                }
            }
        }
        followers[peer] = follower
        return catchUp(peer: peer, now: now, admit: admit)
    }

    // MARK: - Catch-up

    /// Whether `peer` has anything left to produce: a reset part, missing chunks, ops past
    /// `producedOpSeq`, or an owed fence. The node runs `catchUp` for it once its budget frees.
    public func isParked(_ peer: String) -> Bool {
        guard let follower = followers[peer] else { return false }
        return follower.pendingReset != nil || !follower.missing.isEmpty
            || follower.producedOpSeq < log.lastOpSeq || !follower.owedFences.isEmpty
    }

    /// Every follower that `isParked`, in peer order.
    public var parkedPeers: [String] { followers.keys.sorted().filter(isParked) }

    /// Produces what `peer` is owed, in order, for as long as `admit` says yes: the parts of a
    /// pending reset, then the chunks its acks named missing, then the ring's ops after
    /// `producedOpSeq`, with each owed fence right after the op at its cut. A follower behind
    /// what the ring can replay (evicted, or past an op too big to keep) is reset, explicitly
    /// (`stats.budgetResets`). The first refusal stops it, leaving everything else for a later
    /// call.
    public mutating func catchUp(
        peer: String, now: Date, admit: Admission = { _, _ in true }
    ) -> [LaneFrame] {
        catchUp(peer: peer, now: now, fresh: nil, admit: admit)
    }

    /// The records a `publish` just appended and the bytes its capture read: a follower caught up
    /// to just before them takes them from here even when the ring already evicted some.
    private struct Fresh {
        var records: [LaneOpRecord]
        var chunks: [String: Data]
    }

    private enum Step {
        /// Frames produced; there may be more.
        case frames([LaneFrame])
        /// State moved without a frame (a reset begun, unreadable chunks dropped).
        case progressed
        /// Admission refused (or nothing could be produced): stop, after these frames.
        case stopped([LaneFrame])
    }

    private mutating func catchUp(
        peer: String, now: Date, fresh: Fresh?, admit: Admission
    ) -> [LaneFrame] {
        var out: [LaneFrame] = []
        var window: [LaneOpRecord] = []
        while let follower = followers[peer] {
            let step: Step
            if follower.pendingReset != nil {
                step = resetPart(peer, now: now, admit: admit)
            } else if !follower.missing.isEmpty {
                step = missingChunks(peer, now: now, fresh: fresh, admit: admit)
            } else if let fence = follower.owedFences.first,
                fence.laneOpSeq <= follower.producedOpSeq
            {
                step = owedFence(peer, now: now, admit: admit)
            } else if follower.producedOpSeq < log.lastOpSeq {
                step = records(peer, now: now, fresh: fresh, window: &window, admit: admit)
            } else {
                break
            }
            switch step {
            case .frames(let frames): out += frames
            case .progressed: continue
            case .stopped(let frames):
                out += frames
                return out
            }
        }
        return out
    }

    /// The next part of `peer`'s pending reset. A reset none of whose parts went out yet starts
    /// over from the tip, so the ops captured since need no replay; admission is asked first, at
    /// the size of the listing it holds (`firstPartEstimate` before it is listed), so a follower
    /// held back (a first reset waiting for its slot) is never listed on a capture. The listing
    /// is taken once its first part is admitted. The first part out records the reset's event.
    private mutating func resetPart(_ peer: String, now: Date, admit: Admission) -> Step {
        guard var pending = followers[peer]?.pendingReset else { return .progressed }
        let index = pending.next
        // Canary 1036: no new bulk reset into a backlogged connection; asked before admission,
        // so nothing is reserved or listed for it meanwhile.
        if index == 0, pending.seed != .tree, resetStartHeld.contains(peer) {
            stats.resetStartsHeld += 1
            return .stopped([])
        }
        guard admitted(peer, pending.sizes[index] + Self.frameOverheadEstimate, admit) else {
            return .stopped([])
        }
        // A listing-only one (B9 W2) goes as it began: there is no listing to take afresh.
        if index == 0, pending.seed != .tree,
            pending.parts.isEmpty || pending.reset.opSeq != log.lastOpSeq
        {
            pending = resetSnapshot(
                reason: pending.reason, declaredBase: followers[peer]?.declaredBase)
            followers[peer]?.resetOpSeq = pending.reset.opSeq
            followers[peer]?.pendingReset = pending
        }
        let last = index == pending.parts.count - 1
        let batch = LaneBatch(snapshot: LaneSnapshotPart(
            entries: pending.parts[index], base: pending.base, part: index, last: last,
            treeID: pending.treeID))
        guard let frame = frame(
            for: peer, batch: batch, reset: index == 0 ? pending.reset : nil, now: now)
        else { return .stopped([]) }
        if index == 0 { noteResetStarted(peer, pending) }
        if last {
            followers[peer]?.pendingReset = nil
            followers[peer]?.producedOpSeq = pending.reset.opSeq
            followers[peer]?.resetLastFrameSeq = frame.frameSeq
        } else {
            pending.next += 1
            followers[peer]?.pendingReset = pending
        }
        return .frames([frame])
    }

    /// One admitted batch of the chunks `peer` named missing, oldest first. These go whatever
    /// the ledger says: the follower just said it lacks them. One another lane carries to the
    /// device goes as a reference (B9 W2, `LaneBatch.chunkRefs`): the follower takes it from its
    /// shared cache, and asks again only if it never lands; one the device acked lately goes as
    /// an acked reference (`ackedRefs`), which it asks for at once if its cache lost it.
    private mutating func missingChunks(
        _ peer: String, now: Date, fresh: Fresh?, admit: Admission
    ) -> Step {
        guard let follower = followers[peer] else { return .stopped([]) }
        var chunks: [String: Data] = [:]
        var refs: [String] = []
        var acked: [String] = []
        var bytes = 0
        var consumed = 0
        for id in follower.missing.pending {
            if let reference = reference(id, peer: peer, now: now) {
                let cost = Self.refCost(id)
                if bytes + cost > LaneSealer.plaintextBudget,
                    !chunks.isEmpty || !refs.isEmpty || !acked.isEmpty
                {
                    break
                }
                if reference == .acked { acked.append(id) } else { refs.append(id) }
                bytes += cost
                consumed += 1
                continue
            }
            guard let data = chunkData(id, fresh: fresh) else {
                // An uncertain path's chunk: a reset would leave it out again, and loop. The
                // follower keeps what it has until the path reads.
                if capturer.isUncertain(chunk: id) {
                    sharedChunks?.release(id, peer: peer, lane: subject)
                    consumed += 1
                    continue
                }
                beginReset(peer, reason: .missingChunks)
                return .progressed
            }
            let cost = Self.chunkCost(id, data)
            if bytes + cost > LaneSealer.plaintextBudget,
                !chunks.isEmpty || !refs.isEmpty || !acked.isEmpty
            {
                break
            }
            chunks[id] = data
            bytes += cost
            consumed += 1
        }
        guard !chunks.isEmpty || !refs.isEmpty || !acked.isEmpty else {
            followers[peer]?.missing.removeFirst(consumed)
            return .progressed
        }
        let batch = LaneBatch(chunks: chunks, chunkRefs: refs, ackedRefs: acked)
        guard admitted(peer, Self.estimate(batch), admit),
            let frame = emit(batch, to: peer, now: now)
        else { return .stopped([]) }
        followers[peer]?.missing.removeFirst(consumed)
        return .frames([frame])
    }

    /// The oldest fence owed to `peer`, its ops all produced.
    private mutating func owedFence(_ peer: String, now: Date, admit: Admission) -> Step {
        guard let follower = followers[peer], let fence = follower.owedFences.first else {
            return .progressed
        }
        let wants = follower.wantsCheckpoints
        let checkpoint = wants ? fence.checkpoint : nil
        let nativeCut = wants ? fence.nativeCut : nil
        let estimate = Self.frameOverheadEstimate + Self.encodedSize(checkpoint)
            + Self.encodedSize(nativeCut)
        guard admitted(peer, estimate, admit),
            let frame = frame(
                for: peer, batch: LaneBatch(treeID: fence.treeID), checkpoint: checkpoint,
                nativeCut: nativeCut, checkpointLaneOpSeq: fence.laneOpSeq,
                checkpointTranscriptSeq: fence.transcriptSeq, now: now)
        else { return .stopped([]) }
        followers[peer]?.owedFences.removeFirst()
        return .frames([frame])
    }

    /// The next run of the ring's ops after `peer`'s `producedOpSeq`, with the chunks it is not
    /// known to hold, bounded to one batch of bytes read and ending at the next owed fence's
    /// cut. An op whose chunks alone overflow a batch is preceded by chunk-only batches, one per
    /// call, so the bytes read stay bounded however big the file.
    private mutating func records(
        _ peer: String, now: Date, fresh: Fresh?, window: inout [LaneOpRecord],
        admit: Admission
    ) -> Step {
        guard let follower = followers[peer] else { return .stopped([]) }
        let produced = follower.producedOpSeq
        let next = produced + 1
        func covers(_ records: [LaneOpRecord]) -> Bool {
            guard let first = records.first?.opSeq, let last = records.last?.opSeq else {
                return false
            }
            return first <= next && last >= next
        }
        if let fresh, covers(fresh.records) {
            window = fresh.records
        } else if !covers(window) {
            guard let replay = log.records(after: produced) else {
                // Fell behind what the ring replays: a reset, explicitly, not a hole.
                stats.budgetResets += 1
                beginReset(peer, reason: .budget)
                return .progressed
            }
            window = replay
        }
        guard let first = window.first?.opSeq, covers(window) else { return .stopped([]) }
        let cut = follower.owedFences.first { $0.laneOpSeq > produced }?.laneOpSeq
        let budget = LaneSealer.plaintextBudget
        var run: [LaneOpRecord] = []
        var chunks: [String: Data] = [:]
        var bytes = 0
        // B9 W2: chunks another lane carries to the device, or that it acked lately, referenced
        // in the run's first batch.
        var refs: [String] = []
        var acked: [String] = []
        var refSet = Set<String>()
        // Alone an op overflows a batch: its chunks go ahead of it, in chunk-only batches.
        func ahead(_ mine: [String: Data], _ mineRefs: [String], _ mineAcked: [String]) -> Step {
            let batch = LaneBatch(chunks: mine, chunkRefs: mineRefs, ackedRefs: mineAcked)
            guard admitted(peer, Self.estimate(batch), admit),
                let frame = emit(batch, to: peer, now: now)
            else { return .stopped([]) }
            return .frames([frame])
        }
        // A mirror takes native ops hollow, stripped before they are sized and sealed.
        let hollow = follower.role == .mirror
        runLoop: for original in window[Int(next - first)...] {
            let record = hollow ? Self.hollowed(original) : original
            let opBytes = LaneSealer.approximateSize(of: record)
            // An op whose header alone is near the budget still leaves room for its chunks.
            let opShare = min(opBytes, budget / 2)
            var mine: [String: Data] = [:]
            var mineRefs: [String] = []
            var mineAcked: [String] = []
            var mineRefSet = Set<String>()
            var mineBytes = 0
            for id in record.op.chunkIDs
            where mine[id] == nil && chunks[id] == nil && !follower.sent.contains(id) {
                // B9 W2: carried to the device by another lane: referenced once, never sent here
                // unless the follower asks for it.
                if follower.referenced.contains(id) || refSet.contains(id)
                    || mineRefSet.contains(id)
                {
                    continue
                }
                if let reference = reference(id, peer: peer, now: now) {
                    mineRefSet.insert(id)
                    if reference == .acked { mineAcked.append(id) } else { mineRefs.append(id) }
                    mineBytes += Self.refCost(id)
                    continue
                }
                // A chunk no source holds is left out: the follower names it, and the ack
                // resets it if it is gone everywhere.
                guard let data = chunkData(id, fresh: fresh) else { continue }
                let cost = Self.chunkCost(id, data)
                if bytes + mineBytes + cost + opShare > budget {
                    if !run.isEmpty { break runLoop }
                    if mine.isEmpty { mine[id] = data }
                    return ahead(mine, mineRefs, mineAcked)
                }
                mine[id] = data
                mineBytes += cost
            }
            if !run.isEmpty, bytes + mineBytes + opBytes > budget { break }
            if run.isEmpty, !mine.isEmpty, mineBytes + opBytes > budget {
                return ahead(mine, mineRefs, mineAcked)
            }
            run.append(record)
            chunks.merge(mine) { kept, _ in kept }
            for id in mineRefs where refSet.insert(id).inserted { refs.append(id) }
            for id in mineAcked where refSet.insert(id).inserted { acked.append(id) }
            bytes += mineBytes + opBytes
            if record.opSeq == cut { break }
        }
        guard !run.isEmpty else { return .stopped([]) }
        var frames: [LaneFrame] = []
        var batches = LaneSealer.split(run, chunks: chunks)
        if !batches.isEmpty {
            batches[0].chunkRefs = refs
            batches[0].ackedRefs = acked
        }
        for batch in batches {
            guard admitted(peer, Self.estimate(batch), admit),
                let frame = emit(batch, to: peer, now: now)
            else { return .stopped(frames) }
            frames.append(frame)
        }
        return .frames(frames)
    }

    /// Seals `batch` into `peer`'s next frame and records what it carries.
    private mutating func emit(_ batch: LaneBatch, to peer: String, now: Date) -> LaneFrame? {
        guard let frame = frame(for: peer, batch: batch, now: now) else { return nil }
        let ids = batch.chunks.keys.sorted()
        for id in ids { followers[peer]?.sent.insert(id) }
        followers[peer]?.inFlight.note(ids, frameSeq: frame.frameSeq)
        if let follower = followers[peer], follower.takesChunkRefs {
            // B9 W2: the device's other lanes reference these now, until the follower acks them.
            sharedChunks?.sent(
                ids, peer: peer, lane: subject, role: follower.role, frameSeq: frame.frameSeq)
        }
        let referenced = batch.chunkRefs + batch.ackedRefs
        if !referenced.isEmpty {
            // An ask older than this frame predates the reference: not one made again after it.
            followers[peer]?.inFlight.note(referenced, frameSeq: frame.frameSeq)
            followers[peer]?.referenced.formUnion(referenced)
            let bytes = missingChunkBytes(referenced)
            stats.chunksDeduped += referenced.count
            stats.bytesDeduped += bytes
            dedupedByPeer[peer, default: DedupeCount()].chunks += referenced.count
            dedupedByPeer[peer, default: DedupeCount()].bytes += bytes
        }
        if let last = batch.ops.last?.opSeq, last > followers[peer]?.producedOpSeq ?? 0 {
            followers[peer]?.producedOpSeq = last
        }
        stats.opsSent += batch.ops.count
        stats.chunksSent += batch.chunks.count
        return frame
    }

    private func chunkData(_ id: String, fresh: Fresh?) -> Data? {
        fresh?.chunks[id] ?? log.chunk(id) ?? capturer.chunkBytes(id)
    }

    /// B9 W2: how `peer` takes `id` from another lane to its device rather than from this one
    /// (`LaneFollowerChunks.reference`); nil: the bytes go. Asked only for a follower that takes
    /// references.
    private func reference(
        _ id: String, peer: String, now: Date
    ) -> LaneFollowerChunks.Reference? {
        guard let sharedChunks, let follower = followers[peer], follower.takesChunkRefs else {
            return nil
        }
        return sharedChunks.reference(id, peer: peer, lane: subject, role: follower.role, now: now)
    }

    /// A chunk reference's share of a batch header.
    private static func refCost(_ id: String) -> Int { id.utf8.count + 8 }

    private mutating func admitted(_ peer: String, _ bytes: Int, _ admit: Admission) -> Bool {
        if admit(peer, bytes) { return true }
        stats.admissionsRefused += 1
        return false
    }

    /// A chunk's share of a batch: its bytes and its entry in the header.
    private static func chunkCost(_ id: String, _ data: Data) -> Int {
        data.count + id.utf8.count + 32
    }

    /// A batch frame's admission estimate: chunk bytes (with their header entries), each op's
    /// header share, and `frameOverheadEstimate`.
    static func estimate(_ batch: LaneBatch) -> Int {
        var bytes = frameOverheadEstimate
        for (id, data) in batch.chunks { bytes += chunkCost(id, data) }
        for record in batch.ops { bytes += LaneSealer.approximateSize(of: record) }
        for id in batch.chunkRefs + batch.ackedRefs { bytes += refCost(id) }
        return bytes
    }

    private static func encodedSize<T: Encodable>(_ value: T?) -> Int {
        guard let value, let data = try? JSONEncoder().encode(value) else { return 0 }
        return data.count
    }

    // MARK: - Keepalive

    /// A header-only frame for every follower nothing was sent to for `interval` and that
    /// `eligible` names (the node: those whose outbox is empty, so a keepalive never jumps a
    /// queued frame). None for one whose reset has not sent its first part: a header in an
    /// epoch it does not hold would only make it attach again.
    public mutating func keepalives(
        now: Date, interval: TimeInterval = keepaliveInterval,
        eligible: (_ peer: String) -> Bool = { _ in true }
    ) -> [String: [LaneFrame]] {
        var out: [String: [LaneFrame]] = [:]
        for (peer, follower) in followers.sorted(by: { $0.key < $1.key })
        where now.timeIntervalSince(follower.lastFrameAt) >= interval
            && follower.pendingReset?.next != 0 && eligible(peer)
        {
            stats.keepalives += 1
            out[peer] = [header(for: peer, now: now)]
        }
        return out
    }

    // MARK: - Frames

    private mutating func header(for peer: String, now: Date) -> LaneFrame {
        frame(for: peer, batch: nil, now: now)!
    }

    private mutating func frame(
        for peer: String, batch: LaneBatch?, reset: LaneReset? = nil,
        events: [AgentEvent]? = nil, revert: LaneTranscriptRevert? = nil,
        checkpoint: AgentStepCheckpoint? = nil, nativeCut: NativeCut? = nil,
        checkpointLaneOpSeq: UInt64? = nil, checkpointTranscriptSeq: UInt64? = nil,
        traceTail: Data? = nil, now: Date
    ) -> LaneFrame? {
        guard var follower = followers[peer] else { return nil }
        var sealed: Data?
        if let batch {
            guard let data = try? sealer.seal(batch) else { return nil }
            sealed = data
        }
        follower.frameSeq += 1
        follower.lastFrameAt = now
        followers[peer] = follower
        stats.framesSent += 1
        return LaneFrame(
            subject: subject, epoch: log.epoch, frameSeq: follower.frameSeq,
            ownerGeneration: ownerGeneration, sealedOps: sealed,
            keyGeneration: sealed == nil && traceTail == nil ? nil : sealer.wireKeyGeneration,
            opSeqRange: batch?.opSeqRange, events: events, revert: revert,
            checkpoint: checkpoint, nativeCut: nativeCut,
            checkpointLaneOpSeq: checkpointLaneOpSeq,
            checkpointTranscriptSeq: checkpointTranscriptSeq, reset: reset, traceTail: traceTail)
    }
}
