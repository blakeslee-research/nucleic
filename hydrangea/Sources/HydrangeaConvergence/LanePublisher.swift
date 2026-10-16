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

    public init() {}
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

    public struct Follower: Sendable {
        public let peer: String
        public var role: LaneFollowRole
        public var wantsCheckpoints: Bool
        public var frameSeq: UInt64 = 0
        public var ackedOpSeq: UInt64 = 0
        public var lastFrameAt: Date
        /// Set while a reset listing is out and not yet acked as applied.
        public var resetOpSeq: UInt64?
        /// A standby's transcript position: the last event seq it holds, at the revert epoch it
        /// holds it at. Nil for a follower that asked for no transcript.
        public var transcript: LaneTranscriptCursor?
        /// What a standby was last sent of the session's open trace tail; nil before the first.
        public var traceTail: LaneTraceTail.Position?
        var sent = LaneChunkLedger()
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

    /// Sets the shadow from the tree without emitting ops: a new epoch's starting point.
    public mutating func seed(_ listing: LaneListing) {
        capturer.seed(listing)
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

    /// A follower attached, or attached again. A cursor the ring still reaches is replayed;
    /// anything else (no cursor, another epoch, fell out of the ring) is reset.
    public mutating func attach(
        peer: String, request: LaneFollowRequest, now: Date
    ) -> [LaneFrame] {
        var follower = Follower(
            peer: peer, role: request.role.effective, wantsCheckpoints: request.wantsCheckpoints,
            lastFrameAt: now)
        // Frame numbering continues across re-attaches, so a follower can tell old from new.
        follower.frameSeq = followers[peer]?.frameSeq ?? 0
        if follower.role == .standby { follower.transcript = request.transcript }
        followers[peer] = follower
        if let cursor = request.cursor, log.canReplay(from: cursor),
            let records = log.records(after: cursor.opSeq)
        {
            stats.cursorResumes += 1
            followers[peer]?.ackedOpSeq = cursor.opSeq
            var chunks: [String: Data] = [:]
            for id in Set(records.flatMap(\.op.chunkIDs)) {
                if let bytes = log.chunk(id) ?? capturer.chunkBytes(id) { chunks[id] = bytes }
            }
            let frames = frames(for: peer, records: records, chunks: chunks, now: now)
            // A follower at a replayable cursor applied every op before it, so it holds the
            // chunks of every path the replay does not touch; a lost one is named in an ack.
            for entry in capturer.entries.values {
                for id in entry.chunks ?? [] { followers[peer]?.sent.insert(id) }
            }
            return frames.isEmpty ? [header(for: peer, now: now)] : frames
        }
        return reset(peer: peer, now: now)
    }

    public mutating func detach(peer: String) {
        followers[peer] = nil
    }

    /// Sends `peer` a reset: the shadow's listing at the ring's tip, split across frames under
    /// the cap. No chunk bytes travel with it; the follower names what its cache lacks.
    public mutating func reset(peer: String, now: Date) -> [LaneFrame] {
        guard followers[peer] != nil else { return [] }
        stats.resets += 1
        followers[peer]?.sent.removeAll()
        followers[peer]?.resetOpSeq = log.lastOpSeq
        let entries = capturer.entries
        let treeID = LaneEntry.treeID(entries)
        let reset = LaneReset(
            manifestID: treeID, writerDeviceID: writerDeviceID, opSeq: log.lastOpSeq,
            base: capturer.base)
        var parts: [[String: LaneEntry]] = [[:]]
        var size = 0
        for path in entries.keys.sorted() {
            let entry = entries[path]!
            let cost = 200 + path.utf8.count + (entry.chunks?.count ?? 0) * 70
            if size + cost > LaneSealer.plaintextBudget, !parts[parts.count - 1].isEmpty {
                parts.append([:])
                size = 0
            }
            parts[parts.count - 1][path] = entry
            size += cost
        }
        var frames: [LaneFrame] = []
        for (index, part) in parts.enumerated() {
            let batch = LaneBatch(snapshot: LaneSnapshotPart(
                entries: part, base: capturer.base, part: index, last: index == parts.count - 1,
                treeID: treeID))
            guard let frame = frame(
                for: peer, batch: batch, reset: index == 0 ? reset : nil, now: now)
            else { return [] }
            frames.append(frame)
        }
        return frames
    }

    // MARK: - Publish

    /// Captures `listing`'s scope and fans the ops out to every caught-up follower. Returns the
    /// frames per peer; empty when nothing really changed.
    public mutating func publish(
        _ listing: LaneListing, withholding: Set<String> = [], now: Date
    ) -> [String: [LaneFrame]] {
        let capture = capturer.capture(listing, withholding: withholding)
        guard !capture.isEmpty else { return [:] }
        let records = log.append(capture.ops, newChunks: capture.newChunks)
        var out: [String: [LaneFrame]] = [:]
        for peer in followers.keys.sorted() {
            out[peer] = frames(for: peer, records: records, chunks: capture.chunks, now: now)
        }
        return out
    }

    /// Ops that are not a tree diff (the native resume file's appends and resets): logged in the
    /// ring like any capture, so a cursor replay carries them, and fanned out to every follower.
    public mutating func publish(
        ops: [LaneOp], now: Date
    ) -> [String: [LaneFrame]] {
        guard !ops.isEmpty else { return [:] }
        let records = log.append(ops)
        var out: [String: [LaneFrame]] = [:]
        for peer in followers.keys.sorted() {
            out[peer] = frames(for: peer, records: records, chunks: [:], now: now)
        }
        return out
    }

    // MARK: - Transcript

    /// Every follower that streams the transcript, with the position it holds.
    public var transcriptCursors: [String: LaneTranscriptCursor] {
        followers.compactMapValues(\.transcript)
    }

    /// Transcript frames for `peer`: a revert first when the owner's revert epoch is not the one
    /// the follower holds (it truncates to `revert.throughSeq`, then takes the events after it),
    /// then `events` in frames of at most `maxEventsPerFrame`. Moves the follower's position to
    /// the last event sent.
    public mutating func transcriptFrames(
        for peer: String, events: [AgentEvent], revert: LaneTranscriptRevert?, now: Date
    ) -> [LaneFrame] {
        guard let cursor = followers[peer]?.transcript else { return [] }
        var frames: [LaneFrame] = []
        var held = cursor.afterSeq
        var epoch = cursor.revertEpoch
        if let revert {
            guard let frame = frame(for: peer, batch: nil, revert: revert, now: now) else { return [] }
            frames.append(frame)
            held = min(held, revert.throughSeq)
            epoch = revert.revertEpoch
        }
        let fresh = events.filter { $0.seq > held }.sorted { $0.seq < $1.seq }
        var start = 0
        while start < fresh.count {
            let slice = Array(fresh[start..<min(start + Self.maxEventsPerFrame, fresh.count)])
            start += slice.count
            guard let frame = frame(for: peer, batch: nil, events: slice, now: now) else { break }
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
    /// starts from the tail's base again, since it may have missed frames.
    public mutating func traceTailFrames(
        _ tail: HydrangeaTraceTail, now: Date
    ) -> [String: [LaneFrame]] {
        var out: [String: [LaneFrame]] = [:]
        for peer in followers.keys.sorted() where followers[peer]?.role == .standby {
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

    /// A step fence (B5 §3.5): call after a `publish` that flushed the tree, so every op up to the
    /// cut has already gone out. One frame per follower carries the cut's lane position, the
    /// transcript position, the checkpoint or native cut (for followers that want them), and the
    /// owner's tree ID for the drift check.
    public mutating func fence(
        stepIndex: Int?, transcriptSeq: UInt64?, checkpoint: AgentStepCheckpoint?,
        nativeCut: NativeCut?, now: Date
    ) -> [String: [LaneFrame]] {
        stats.fences += 1
        var out: [String: [LaneFrame]] = [:]
        let batch = LaneBatch(treeID: capturer.treeID)
        for peer in followers.keys.sorted() {
            let wants = followers[peer]!.wantsCheckpoints
            if let frame = frame(
                for: peer, batch: batch, checkpoint: wants ? checkpoint : nil,
                nativeCut: wants ? nativeCut : nil, checkpointLaneOpSeq: log.lastOpSeq,
                checkpointTranscriptSeq: transcriptSeq, now: now)
            {
                out[peer] = [frame]
            }
        }
        return out
    }

    // MARK: - Acks

    /// A follower's ack: its cursor, and chunks its cache lacks. Missing chunks are resent from
    /// the ring or re-read from the tree; one that no longer exists anywhere resets the follower.
    public mutating func receive(_ ack: LaneAck, from peer: String, now: Date) -> [LaneFrame] {
        guard var follower = followers[peer], ack.epoch == log.epoch else { return [] }
        follower.ackedOpSeq = max(follower.ackedOpSeq, ack.appliedOpSeq)
        followers[peer] = follower
        if ack.missingChunks.isEmpty {
            if let resetOpSeq = follower.resetOpSeq, ack.appliedOpSeq >= resetOpSeq {
                // The listing applied: the follower holds every chunk it names.
                followers[peer]?.resetOpSeq = nil
                for entry in capturer.entries.values {
                    for id in entry.chunks ?? [] { followers[peer]?.sent.insert(id) }
                }
            }
            return []
        }
        var chunks: [String: Data] = [:]
        for id in ack.missingChunks {
            guard let bytes = log.chunk(id) ?? capturer.chunkBytes(id) else {
                return reset(peer: peer, now: now)
            }
            chunks[id] = bytes
        }
        return frames(for: peer, records: [], chunks: chunks, now: now, force: true)
    }

    // MARK: - Keepalive

    /// A header-only frame for every follower nothing was sent to for `interval`.
    public mutating func keepalives(
        now: Date, interval: TimeInterval = keepaliveInterval
    ) -> [String: [LaneFrame]] {
        var out: [String: [LaneFrame]] = [:]
        for (peer, follower) in followers.sorted(by: { $0.key < $1.key })
        where now.timeIntervalSince(follower.lastFrameAt) >= interval {
            stats.keepalives += 1
            out[peer] = [header(for: peer, now: now)]
        }
        return out
    }

    // MARK: - Frames

    /// `records` for `peer`, with the chunks it is not known to hold (all of `chunks` when
    /// `force`), split under the cap.
    private mutating func frames(
        for peer: String, records: [LaneOpRecord], chunks: [String: Data], now: Date,
        force: Bool = false
    ) -> [LaneFrame] {
        guard let follower = followers[peer] else { return [] }
        var needed: [String: Data] = [:]
        let named = force ? Set(chunks.keys) : Set(records.flatMap(\.op.chunkIDs))
        for id in named where force || !follower.sent.contains(id) {
            if let bytes = chunks[id] ?? log.chunk(id) ?? capturer.chunkBytes(id) {
                needed[id] = bytes
            }
        }
        var frames: [LaneFrame] = []
        for batch in LaneSealer.split(records, chunks: needed) {
            guard let frame = frame(for: peer, batch: batch, now: now) else { break }
            for id in batch.chunks.keys { followers[peer]?.sent.insert(id) }
            stats.opsSent += batch.ops.count
            stats.chunksSent += batch.chunks.count
            frames.append(frame)
        }
        return frames
    }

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
