import Foundation
import HydrangeaProtocol

// Lossless output on a lossy-by-design primitive (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §2.1).
// The live-view mux may discard queued `append` frames and ask for a resync; a build log must not
// lose a byte. So the grantor keeps every unacknowledged byte of a command in its own ring, sends
// only while the view has credit, and after a resync re-sends from what the borrower last
// acknowledged. When the ring is full it stops reading the command's pipes, which back-pressures
// the command itself. The borrower deduplicates by offset.
//
// Every offset here is a byte offset into the stream exactly as the command wrote it (C5 §8.19):
// the ring knows nothing of lines. Chunks are cut at any byte, so a chunk may end mid-line or
// mid-codepoint, and a CR, a NUL or a missing final newline travels as it is; the borrower's
// assembler joins them back byte for byte.

/// One command's unacknowledged output, both streams, under one byte budget.
public struct LeaseExecRing: Sendable, Equatable {
    /// A run of bytes to send: `bytes` start at `offset` in `stream`.
    public struct Chunk: Sendable, Equatable {
        public let stream: LeaseExecStream
        public let offset: UInt64
        public let bytes: Data
        /// Whether these bytes were sent before (a re-send after ``rewind()``).
        public let isResend: Bool

        public init(stream: LeaseExecStream, offset: UInt64, bytes: Data, isResend: Bool) {
            self.stream = stream
            self.offset = offset
            self.bytes = bytes
            self.isResend = isResend
        }
    }

    private struct Buffer: Sendable, Equatable {
        /// Stream offset of the first live byte (`bytes` at `head`): everything before it is
        /// acknowledged.
        var acknowledged: UInt64 = 0
        /// Next offset to send; `acknowledged...written`.
        var sent: UInt64 = 0
        /// Highest offset ever sent, so a re-send can be told from a first send.
        var sentHighWater: UInt64 = 0
        /// Storage: the `head` leading bytes are acknowledged and dead, the rest are live. An
        /// acknowledgement moves `head` (O(1)); the dead prefix is dropped only once it is at least
        /// as large as what is live and past `compactionFloor`, so a byte is moved at most about
        /// once more on average (OPT-0.7.2: `removeFirst` moved the whole ring on every ack).
        var bytes = Data()
        var head = 0
        var written: UInt64 { acknowledged + UInt64(live) }
        /// Unacknowledged bytes held.
        var live: Int { bytes.count - head }
        /// Index of the first live byte.
        var liveStart: Data.Index { bytes.startIndex + head }

        static let compactionFloor = 64 * 1024

        mutating func dropAcknowledged(_ count: Int) {
            head += count
            if head == bytes.count {
                bytes.removeAll(keepingCapacity: true)
                head = 0
            } else if head >= Self.compactionFloor, head >= live {
                bytes.removeSubrange(bytes.startIndex..<liveStart)
                head = 0
            }
        }

        /// The same stream state: the positions and the live bytes, wherever storage compacted.
        static func == (lhs: Buffer, rhs: Buffer) -> Bool {
            lhs.acknowledged == rhs.acknowledged && lhs.sent == rhs.sent
                && lhs.sentHighWater == rhs.sentHighWater
                && lhs.bytes[lhs.liveStart...] == rhs.bytes[rhs.liveStart...]
        }
    }

    public let capacity: Int
    private var stdout = Buffer()
    private var stderr = Buffer()
    /// The order streams got unsent bytes in, so output interleaves the way it was produced.
    private var pendingOrder: [LeaseExecStream] = []

    public init(capacity: Int = WorkspaceLeaseConfiguration.default.outputRingBytes) {
        self.capacity = max(1, capacity)
    }

    /// Unacknowledged bytes held, both streams.
    public var bufferedBytes: Int { stdout.live + stderr.live }
    public var freeBytes: Int { max(capacity - bufferedBytes, 0) }
    /// Whether the command's pipes must not be read until an acknowledgement frees space.
    public var isFull: Bool { freeBytes == 0 }
    public var hasUnsent: Bool { stdout.sent < stdout.written || stderr.sent < stderr.written }
    /// Whether the borrower holds everything written.
    public var isFullyAcknowledged: Bool { bufferedBytes == 0 }

    /// Total bytes ever written to `stream`: its final length once the command exits.
    public func written(_ stream: LeaseExecStream) -> UInt64 { buffer(stream).written }
    public func acknowledged(_ stream: LeaseExecStream) -> UInt64 { buffer(stream).acknowledged }

    /// Buffer what the command wrote. Returns how many leading bytes of `data` were taken: fewer
    /// than offered when the ring is full, in which case the caller keeps the rest and stops
    /// reading the pipe until ``acknowledge(_:through:)`` frees space.
    @discardableResult
    public mutating func append(_ data: Data, to stream: LeaseExecStream) -> Int {
        let taken = min(data.count, freeBytes)
        guard taken > 0 else { return 0 }
        let hadUnsent = buffer(stream).sent < buffer(stream).written
        modify(stream) { $0.bytes.append(data.prefix(taken)) }
        if !hadUnsent { pendingOrder.append(stream) }
        return taken
    }

    /// The next unsent run, at most `maxBytes` long, advancing the send position. Call only while
    /// the view has credit; nil when everything written was sent.
    public mutating func nextChunk(maxBytes: Int) -> Chunk? {
        let limit = max(1, maxBytes)
        while let stream = pendingOrder.first {
            let state = buffer(stream)
            guard state.sent < state.written else {
                pendingOrder.removeFirst()
                continue
            }
            let start = Int(state.sent - state.acknowledged)
            let count = min(limit, state.live - start)
            let begin = state.liveStart + start
            let bytes = Data(state.bytes[begin..<(begin + count)])
            let chunk = Chunk(
                stream: stream, offset: state.sent, bytes: bytes,
                isResend: state.sent < state.sentHighWater)
            modify(stream) {
                $0.sent += UInt64(count)
                $0.sentHighWater = max($0.sentHighWater, $0.sent)
            }
            // Round-robin between streams with pending bytes.
            pendingOrder.removeFirst()
            if buffer(stream).sent < buffer(stream).written { pendingOrder.append(stream) }
            return chunk
        }
        return nil
    }

    /// The borrower holds `stream` up to `offset`: free those bytes. An offset beyond what was
    /// written is clamped; one below the current acknowledgement is ignored.
    public mutating func acknowledge(_ stream: LeaseExecStream, through offset: UInt64) {
        modify(stream) { state in
            let target = min(offset, state.written)
            guard target > state.acknowledged else { return }
            state.dropAcknowledged(Int(target - state.acknowledged))
            state.acknowledged = target
            state.sent = max(state.sent, target)
        }
    }

    /// Acknowledge both streams from the borrower's ``LeaseOutputPosition``.
    public mutating func acknowledge(_ position: LeaseOutputPosition) {
        acknowledge(.stdout, through: position.stdout)
        acknowledge(.stderr, through: position.stderr)
    }

    /// After a resync: everything unacknowledged is sent again, from the acknowledged offsets.
    public mutating func rewind() {
        stdout.sent = stdout.acknowledged
        stderr.sent = stderr.acknowledged
        pendingOrder = [LeaseExecStream.stdout, .stderr].filter {
            buffer($0).sent < buffer($0).written
        }
    }

    private func buffer(_ stream: LeaseExecStream) -> Buffer {
        stream == .stderr ? stderr : stdout
    }

    private mutating func modify(_ stream: LeaseExecStream, _ body: (inout Buffer) -> Void) {
        if stream == .stderr { body(&stderr) } else { body(&stdout) }
    }
}

/// The borrower's side: reassembles each stream from frames that may repeat (a re-send) and
/// reports a gap (frames lost without a resync), so the bytes handed to the tool are exactly the
/// command's output.
public struct LeaseOutputAssembler: Sendable, Equatable {
    public enum Accepted: Sendable, Equatable {
        /// New bytes, in order: deliver them.
        case bytes(Data)
        /// Nothing new: the range was delivered before.
        case duplicate
        /// The frame starts past what was received; `expected` is the next offset wanted. The
        /// frame is dropped; the grantor's next re-send fills the gap.
        case gap(expected: UInt64)
    }

    private var received: [LeaseExecStream: UInt64] = [:]

    public init() {}

    /// Bytes received in order so far on `stream`: what to acknowledge.
    public func received(_ stream: LeaseExecStream) -> UInt64 { received[stream] ?? 0 }

    public mutating func accept(_ stream: LeaseExecStream, offset: UInt64, bytes: Data) -> Accepted {
        let have = received(stream)
        guard offset <= have else { return .gap(expected: have) }
        let end = offset + UInt64(bytes.count)
        guard end > have else { return .duplicate }
        let skip = Int(have - offset)
        received[stream] = end
        return .bytes(Data(bytes.dropFirst(skip)))
    }

    /// The acknowledgement for one command.
    public func position(leaseID: UUID, execID: UUID) -> LeaseOutputPosition {
        LeaseOutputPosition(
            leaseID: leaseID, execID: execID, stdout: received(.stdout), stderr: received(.stderr))
    }
}

/// The grantor's producer core for one channel: every running command's ring, the frames to emit
/// while the view has credit, and the resync rule. Pure; the node's channel producer (C5 P3) owns
/// the sink and calls this.
///
/// The resync rule is the namespace's contract: the mux drops every queued non-event frame of the
/// view when it overflows *and* when a `replace` is queued, and ignores appends until the next
/// `replace`. So after a resync every ring rewinds to the borrower's acknowledgement, and the first
/// output frame after it is a `replace` (zero bytes when nothing is buffered); the rest follow as
/// `append`.
public struct LeaseOutputPump: Sendable, Equatable {
    /// One output frame to emit: its body header, its mode and its `blob`.
    public struct Frame: Sendable, Equatable {
        public let header: LeaseExecOutputHeader
        public let mode: LiveViewFrameMode
        public let bytes: Data

        public init(header: LeaseExecOutputHeader, mode: LiveViewFrameMode, bytes: Data) {
            self.header = header
            self.mode = mode
            self.bytes = bytes
        }
    }

    private struct Key: Hashable, Sendable { let leaseID: UUID; let execID: UUID }

    public let ringCapacity: Int
    public let maxFrameBytes: Int
    private var rings: [Key: LeaseExecRing] = [:]
    /// Commands in start order, so output is sent oldest command first.
    private var order: [Key] = []
    private var owesReplace = false

    public init(
        ringCapacity: Int = WorkspaceLeaseConfiguration.default.outputRingBytes,
        maxFrameBytes: Int = 256 * 1024
    ) {
        self.ringCapacity = ringCapacity
        self.maxFrameBytes = min(max(1, maxFrameBytes), LiveViewLimits.maxFrameBlobBytes)
    }

    /// Start buffering a command's output. Idempotent.
    public mutating func start(leaseID: UUID, execID: UUID) {
        let key = Key(leaseID: leaseID, execID: execID)
        guard rings[key] == nil else { return }
        rings[key] = LeaseExecRing(capacity: ringCapacity)
        order.append(key)
    }

    /// Buffer output; returns the bytes taken (see ``LeaseExecRing/append(_:to:)``). Output for an
    /// unknown command is not taken.
    @discardableResult
    public mutating func append(
        _ data: Data, to stream: LeaseExecStream, leaseID: UUID, execID: UUID
    ) -> Int {
        // In place: a copy out of the dictionary would share the ring's storage, and the append
        // would then copy every buffered byte (OPT-0.7.2).
        rings[Key(leaseID: leaseID, execID: execID)]?.append(data, to: stream) ?? 0
    }

    public func ring(leaseID: UUID, execID: UUID) -> LeaseExecRing? {
        rings[Key(leaseID: leaseID, execID: execID)]
    }

    /// Whether a command's pipes may be read (its ring has room).
    public func canRead(leaseID: UUID, execID: UUID) -> Bool {
        rings[Key(leaseID: leaseID, execID: execID)].map { !$0.isFull } ?? false
    }

    /// The next frame to emit, when the view has credit. Nil when nothing is owed. `maxBytes`
    /// lowers ``maxFrameBytes`` for this frame: a live-view mux discards a view's queued appends
    /// past its per-path cap, and a window's worth of frames can queue between its ticks, so the
    /// channel sizes frames to the path (C5 P3).
    public mutating func nextFrame(maxBytes: Int? = nil) -> Frame? {
        let limit = min(maxFrameBytes, max(1, maxBytes ?? maxFrameBytes))
        for key in order {
            guard var ring = rings[key], let chunk = ring.nextChunk(maxBytes: limit) else {
                continue
            }
            rings[key] = ring
            let mode: LiveViewFrameMode = owesReplace ? .replace : .append
            owesReplace = false
            return Frame(
                header: LeaseExecOutputHeader(
                    leaseID: key.leaseID, execID: key.execID, stream: chunk.stream,
                    offset: chunk.offset),
                mode: mode, bytes: chunk.bytes)
        }
        guard owesReplace, let key = order.first, let ring = rings[key] else { return nil }
        owesReplace = false
        return Frame(
            header: LeaseExecOutputHeader(
                leaseID: key.leaseID, execID: key.execID, stream: .stdout,
                offset: ring.written(.stdout)),
            mode: .replace, bytes: Data())
    }

    /// Apply the borrower's acknowledgement.
    public mutating func acknowledge(_ ack: LeaseChannelAck) {
        for position in ack.outputs {
            // In place, as `append`: no copy of the ring's storage per acknowledgement.
            rings[Key(leaseID: position.leaseID, execID: position.execID)]?.acknowledge(position)
        }
    }

    /// The mux discarded frames: re-send every ring from its acknowledgement, led by a `replace`.
    public mutating func resync() {
        for key in order {
            rings[key]?.rewind()
        }
        owesReplace = true
    }

    /// Whether the command's output is wholly acknowledged, so its ring can be dropped.
    public func isDrained(leaseID: UUID, execID: UUID) -> Bool {
        rings[Key(leaseID: leaseID, execID: execID)]?.isFullyAcknowledged ?? true
    }

    /// Drop a command's ring (after its exit, once drained) or every ring of a lease.
    public mutating func finish(leaseID: UUID, execID: UUID? = nil) {
        let doomed = order.filter { $0.leaseID == leaseID && (execID == nil || $0.execID == execID) }
        for key in doomed { rings[key] = nil }
        order.removeAll { doomed.contains($0) }
    }
}
