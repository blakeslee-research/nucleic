import Foundation

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// One Noise session, two byte paths (SYNC_PROTOCOL §3.3): wraps the relay `FrameChannel`
/// a session was established on and, when a hole-punched QUIC leg comes up, migrates the
/// session's frames onto it — keeping the relay leg open, idle, as the instant failback.
///
/// **Why this is delicate**: Noise nonces are implicit counters, so the receiver must
/// decrypt frames in exactly the order they were sealed, and no sealed frame may ever be
/// lost while the session lives (`FrameChannel.send` doc). The mux therefore:
///   - keeps ONE active outbound path per direction, flipped by a `SWITCH` marker sent as
///     the last frame on the old path (both legs are individually ordered, so releasing
///     "old path until the marker, then the new path" preserves total order);
///   - sequences every frame it sends on the direct leg (`[8-byte seq][frame]`) and holds
///     it in a retransmit buffer until the peer's cumulative `ACK`;
///   - on direct-path death, runs a `RESYNC` exchange over the relay leg: each side closes
///     QUIC, *drains what was already delivered*, reports the last direct seq it processed,
///     and the peer retransmits everything after that — raw, in order, on the relay. The
///     gap is filled exactly: no duplicate, no loss, no re-handshake.
///
/// **Locking discipline**: every underlying `send` and every `yield` to the outbound stream
/// happens *inside* the mux lock. That single rule is what makes the ordering guarantees
/// hold — a SWITCH marker can never overtake a data frame, and releases from the two pump
/// tasks can never interleave. Underlying sends are non-blocking enqueues and
/// `AsyncStream.Continuation.yield` never suspends, so holding the lock across them is safe.
///
/// **Passthrough until armed**: constructed around any channel it is a zero-cost forwarder;
/// only `arm(bindingKey:)` — called after hello/welcome, with a key derived from the Noise
/// handshake hash — turns on control-frame interpretation. Sessions that never upgrade
/// never change behavior. Control frames carry an HMAC under that binding key: the relay
/// (or any on-path party) can drop them (it can already drop anything) but cannot forge a
/// switch or a resync.
///
/// **If the relay leg dies**, upgraded or not, the mux finishes its stream and the session
/// tears down exactly like any dead connection today — the relay is the session's spine.
public final class MultipathFrameChannel: FrameChannel, @unchecked Sendable {
    // MARK: Control wire format

    /// `[16-byte magic][1 type][8 generation BE][8 value BE][32 HMAC-SHA256]` = 65 bytes.
    /// On the relay leg a control frame is any frame starting with the magic (a Noise
    /// ciphertext colliding is 2⁻¹²⁸ — accepted); on the direct leg control frames ride
    /// under the reserved seq sentinel instead.
    enum Control {
        static let magic = Data("NUCLEIC-MUX-0001".utf8) // exactly 16 bytes
        static let length = 16 + 1 + 8 + 8 + 32

        enum Kind: UInt8 {
            /// Relay leg, per direction: "my frames now continue on the direct leg,
            /// starting at seq `value`". The flip point for the receiver's release order.
            case switchToDirect = 0x01
            /// Direct leg: cumulative "I have processed direct frames through seq `value`" —
            /// lets the sender trim its retransmit buffer.
            case ack = 0x02
            /// Direct leg: liveness + peer-authentication probe (`value` = random nonce).
            case probe = 0x03
            case probeAck = 0x04
            /// Relay leg: "the direct leg is dead; I processed your direct frames through
            /// seq `value` — retransmit the rest on the relay and answer with your count."
            case resync = 0x05
            case resyncAck = 0x06
            /// Either leg: round-trip probe (`value` = nonce), answered with `rttEcho` on the
            /// same leg (bridged direct, HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3.5). A peer that
            /// predates it drops the frame (unknown kind), and the measurement times out.
            case rttProbe = 0x07
            case rttEcho = 0x08
        }

        static func encode(_ kind: Kind, generation: UInt64, value: UInt64, key: SymmetricKey) -> Data {
            var frame = Data(capacity: length)
            frame.append(magic)
            frame.append(kind.rawValue)
            frame.append(contentsOf: withUnsafeBytes(of: generation.bigEndian, Array.init))
            frame.append(contentsOf: withUnsafeBytes(of: value.bigEndian, Array.init))
            let mac = HMAC<SHA256>.authenticationCode(for: frame, using: key)
            frame.append(contentsOf: mac)
            return frame
        }

        static func decode(_ frame: Data, key: SymmetricKey) -> (kind: Kind, generation: UInt64, value: UInt64)? {
            guard frame.count == length, frame.prefix(16) == magic else { return nil }
            let body = frame.prefix(length - 32)
            let mac = frame.suffix(32)
            guard HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: body, using: key),
                  let kind = Kind(rawValue: frame[frame.startIndex + 16])
            else { return nil }
            let generation = frame.readUInt64(at: 17)
            let value = frame.readUInt64(at: 25)
            return (kind, generation, value)
        }

        static func isControl(_ frame: Data) -> Bool {
            frame.count == length && frame.prefix(16) == magic
        }
    }

    /// Direct-leg framing: `[8-byte seq BE][payload]`; `seq == .max` marks a control frame.
    static let controlSeqSentinel = UInt64.max

    // MARK: State (all mutable state behind `lock`)

    private enum OutboundPath {
        case relay
        case direct
        /// Mid-failback: new sends queue up until the RESYNC exchange finishes.
        case failingBack
    }

    private let primary: any FrameChannel
    private let lock = NSLock()

    private var bindingKey: SymmetricKey?
    private var direct: (any FrameChannel)?
    private var directPump: Task<Void, Never>?
    private var outbound: OutboundPath = .relay
    private var inboundDirectActive = false
    private var generation: UInt64 = 0
    private var closed = false

    // Outbound direct bookkeeping (our frames → peer).
    private var nextDirectSeq: UInt64 = 1
    private var retransmit: [(seq: UInt64, frame: Data)] = []
    private var retransmitBytes = 0
    private var pendingDuringFailback: [Data] = []
    private var pendingDuringFailbackBytes = 0
    private var lastAckProgress = ContinuousClock().now
    /// The mux's own copies: retransmit entries (until the peer's ack or the failback flush hands
    /// them to the relay leg) and sends parked mid-failback (until flushed). Frames the legs
    /// themselves hold are their backlogs' business; `outboundBacklogBytes` adds them up.
    private let backlog = OutboundBacklog()
    private var outboundAccount: OutboundByteAccount?

    // Inbound direct bookkeeping (peer's frames → us).
    private var lastDirectSeqReceived: UInt64 = 0
    private var directBuffer: [(seq: UInt64, frame: Data)] = []
    private var directInboundSinceAck = 0
    /// Payload bytes of the inbound direct frames not yet acknowledged to the peer.
    private var directInboundBytesSinceAck = 0
    /// The delayed-ACK timer: armed by the first unacknowledged inbound frame, so a short burst
    /// followed by silence is still acknowledged. `ackTimerEpoch` retires a timer that fires
    /// after an ACK already went out (or the leg was reset).
    private var ackTimer: Task<Void, Never>?
    private var ackTimerEpoch: UInt64 = 0

    /// ACK after this many inbound direct frames…
    static let ackFrameThreshold = 32
    /// …or this many unacknowledged inbound payload bytes (large frames must not fill the
    /// sender's retransmit buffer before the frame count is reached)…
    static let ackByteThreshold = 256 * 1024
    /// …or this long after the first unacknowledged frame, whichever comes first. Internal
    /// and mutable so tests can shorten the timers; set before the leg is attached.
    var delayedAckInterval: Duration = .milliseconds(200)
    /// The watchdog's poll period and how long unacked frames may sit before the leg is
    /// failed back (see `startWatchdog`). Same test hook as above.
    var watchdogPollInterval: Duration = .seconds(5)
    var ackStarvationLimit: Duration = .seconds(15)

    // Verify / resync rendezvous.
    private var probeNonce: UInt64?
    private var probeContinuation: CheckedContinuation<Bool, Never>?
    private var resyncContinuation: CheckedContinuation<UInt64?, Never>?
    /// A peer count that arrived before our own failback reached the waiting phase
    /// (simultaneous detection) — consumed instead of waiting.
    private var pendingPeerResync: UInt64?
    private var watchdog: Task<Void, Never>?
    /// Round-trip probes in flight, by nonce: resumed with the echo's arrival instant.
    private var rttWaiters: [UInt64: CheckedContinuation<ContinuousClock.Instant?, Never>] = [:]
    /// The leg generation on which this side follows the peer's SWITCH instead of deciding
    /// itself (`followPeerSwitch()`).
    private var followsPeerSwitchGeneration: UInt64?

    private var outContinuation: AsyncStream<Data>.Continuation?
    private let outStream: AsyncStream<Data>
    private var primaryPump: Task<Void, Never>?

    private var _onPathChanged: (@Sendable (SyncTransportHint) -> Void)?

    /// UI/presence hook: fires with `.direct` when frames start flowing directly and with
    /// the primary's transport again after a failback. Set before the upgrade starts.
    public var onPathChanged: (@Sendable (SyncTransportHint) -> Void)? {
        get { lock.withLock { _onPathChanged } }
        set { lock.withLock { _onPathChanged = newValue } }
    }

    /// Retransmit-buffer ceiling: past this the direct path isn't keeping up (or its acks
    /// are blackholed) and the mux proactively fails back — the buffer is the loss-proofing
    /// and must not grow unboundedly.
    private let retransmitCap: Int

    public init(primary: any FrameChannel, retransmitCap: Int = 8 * 1024 * 1024) {
        self.primary = primary
        self.retransmitCap = retransmitCap
        var continuation: AsyncStream<Data>.Continuation?
        self.outStream = AsyncStream { continuation = $0 }
        self.outContinuation = continuation
        startPrimaryPump()
    }

    // MARK: FrameChannel (the surface ConnectionHandler / SyncClient see)

    public var peerDescription: String { primary.peerDescription }

    /// Deliberately the *primary's* transport even while direct is active: host logic keys
    /// decisions off the accepted transport (`.relay`), and the session's spine is still the
    /// relay. The live data path surfaces via `activePath` / `onPathChanged` instead.
    public var transport: SyncTransportHint? { primary.transport }

    /// What's actually carrying frames right now — presence/UI truth.
    public var activePath: SyncTransportHint {
        lock.withLock { outbound == .direct ? .direct : (primary.transport ?? .relay) }
    }

    public func frames() -> AsyncStream<Data> { outStream }

    public func send(_ frame: Data) {
        var overCap = false
        lock.withLock {
            guard !closed else { return }
            switch outbound {
            case .relay:
                primary.send(frame)
            case .failingBack:
                pendingDuringFailback.append(frame)
                pendingDuringFailbackBytes += frame.count
                backlog.enqueued(frame.count)
            case .direct:
                let seq = nextDirectSeq
                nextDirectSeq += 1
                retransmit.append((seq, frame))
                retransmitBytes += frame.count
                backlog.enqueued(frame.count)
                overCap = retransmitBytes > retransmitCap
                direct?.send(Self.sequenced(seq: seq, frame: frame))
            }
        }
        if overCap { scheduleFailback() }
    }

    /// Own copies plus whatever each leg still holds — real bytes at every layer.
    public var outboundBacklogBytes: Int? {
        let (own, primary, direct) = (backlog.bytes, self.primary, lock.withLock { self.direct })
        return own + (primary.outboundBacklogBytes ?? 0) + (direct?.outboundBacklogBytes ?? 0)
    }

    /// Binds the mux's own backlog and both legs to `account`; a direct leg attached later is
    /// bound on adoption.
    public func bindOutboundAccount(_ account: OutboundByteAccount) {
        let leg: (any FrameChannel)? = lock.withLock {
            outboundAccount = account
            return direct
        }
        backlog.bind(account)
        primary.bindOutboundAccount(account)
        leg?.bindOutboundAccount(account)
    }

    public func close() {
        let waiters: [CheckedContinuation<ContinuousClock.Instant?, Never>] = lock.withLock {
            defer { rttWaiters.removeAll() }
            return Array(rttWaiters.values)
        }
        for waiter in waiters { waiter.resume(returning: nil) }
        let teardown: ((any FrameChannel)?, Task<Void, Never>?, Task<Void, Never>?)? = lock.withLock {
            guard !closed else { return nil }
            closed = true
            resetDirectAckStateLocked()
            retransmit.removeAll()
            retransmitBytes = 0
            pendingDuringFailback.removeAll()
            pendingDuringFailbackBytes = 0
            backlog.close()
            return (direct, directPump, watchdog)
        }
        guard let (directChannel, pump, wd) = teardown else { return }
        wd?.cancel()
        pump?.cancel()
        directChannel?.close()
        primary.close()
        resumeProbe(false)
        resumeResync(nil)
        outContinuation?.finish()
    }

    // MARK: Upgrade lifecycle (driven by the Direct coordinators)

    /// Turn on control-frame interpretation. `bindingKey` must be derived from the session's
    /// Noise handshake hash on both ends (`Self.bindingKey(handshakeHash:)`) — it is what
    /// makes SWITCH/RESYNC unforgeable by the relay.
    public func arm(bindingKey: SymmetricKey) {
        lock.withLock { self.bindingKey = bindingKey }
    }

    public static func bindingKey(handshakeHash: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: handshakeHash),
            info: Data("nucleic-direct-mux-v1".utf8), outputByteCount: 32)
    }

    /// The Mac the attached non-relay leg goes through, when that leg is a bridge stream
    /// (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3); nil for a punched leg or none.
    public var directLegBridgeDeviceID: String? {
        lock.withLock { (direct as? BridgedFrameChannel)?.bridgeDeviceID }
    }

    /// Whether the mux has closed (its relay spine is gone, or `close()` ran).
    public var isClosed: Bool {
        lock.withLock { closed }
    }

    /// Whether an upgrade can start: armed, open, no direct leg attached, riding the relay.
    public var canAttachDirect: Bool {
        lock.withLock { bindingKey != nil && !closed && direct == nil && outbound == .relay }
    }

    /// Adopt a freshly-punched direct leg. Frames it delivers are buffered (not released)
    /// until the peer's `SWITCH` marker arrives on the relay leg; our own outbound flips
    /// only after `verifyAndSwitch()`.
    public func attachDirect(_ channel: any FrameChannel) {
        let (accepted, account): (Bool, OutboundByteAccount?) = lock.withLock {
            guard bindingKey != nil, !closed, direct == nil, outbound == .relay else { return (false, nil) }
            direct = channel
            generation += 1
            return (true, outboundAccount)
        }
        guard accepted else {
            channel.close()
            return
        }
        if let account { channel.bindOutboundAccount(account) }
        watchdog?.cancel()
        startDirectPump(channel)
        startWatchdog()
    }

    /// Prove the attached direct leg carries our authenticated peer (PROBE/PROBE_ACK under
    /// the binding key), then flip our outbound onto it — emitting the SWITCH marker as the
    /// last frame we put on the relay leg. Returns false (and detaches the leg) on timeout.
    public func verifyAndSwitch(timeout: Duration = .seconds(5)) async -> Bool {
        guard await verifyAttachedLeg(timeout: timeout) else { return false }
        return switchToAttachedLeg()
    }

    /// The probe half of `verifyAndSwitch`: prove the attached leg carries our authenticated
    /// peer, without moving our outbound onto it. False (and the leg detached) on timeout.
    public func verifyAttachedLeg(timeout: Duration = .seconds(5)) async -> Bool {
        let nonce = UInt64.random(in: .min ... .max)
        let sent: Bool = lock.withLock {
            guard let key = bindingKey, let channel = direct, outbound == .relay, !closed,
                  probeContinuation == nil
            else { return false }
            probeNonce = nonce
            channel.send(
                Self.sequenced(
                    seq: Self.controlSeqSentinel,
                    frame: Control.encode(.probe, generation: generation, value: nonce, key: key)))
            return true
        }
        guard sent else { return false }

        let verified = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let alreadyDone: Bool = lock.withLock {
                // The ack could have raced in between send and here.
                guard probeNonce == nonce else { return true }
                probeContinuation = cont
                return false
            }
            if alreadyDone {
                cont.resume(returning: true)
                return
            }
            Task { [weak self] in
                try? await ContinuousClock().sleep(for: timeout)
                self?.resumeProbe(false)
            }
        }
        guard verified else {
            detachDirect()
            return false
        }
        return true
    }

    /// The flip half of `verifyAndSwitch`: move our outbound onto the attached leg. Call only
    /// after `verifyAttachedLeg()` (or when the peer has switched, see `followPeerSwitch()`).
    @discardableResult
    public func switchToAttachedLeg() -> Bool {
        // Flip: SWITCH is the last frame we put on the relay leg; everything after rides
        // direct. Marker + flag flip under one lock hold, so no send can slip between them.
        var notify: (@Sendable (SyncTransportHint) -> Void)?
        let flipped: Bool = lock.withLock {
            guard let key = bindingKey, outbound == .relay, direct != nil, !closed else {
                return false
            }
            primary.send(
                Control.encode(
                    .switchToDirect, generation: generation, value: nextDirectSeq, key: key))
            outbound = .direct
            lastAckProgress = ContinuousClock().now
            notify = _onPathChanged
            return true
        }
        if flipped { notify?(.direct) }
        return flipped
    }

    /// Coordinator-triggered failback (e.g. a network-path change): same lossless RESYNC
    /// exchange as an organic direct-leg death.
    public func failbackToRelay() {
        scheduleFailback()
    }

    /// Bridged direct: on the currently attached leg, move our outbound when the peer moves its
    /// own (its SWITCH marker), instead of deciding here. The target of a bridged leg follows the
    /// client, which chooses by round-trip time (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3.5).
    public func followPeerSwitch() {
        lock.withLock { followsPeerSwitchGeneration = direct != nil ? generation : nil }
    }

    /// Which leg a round-trip probe rides.
    public enum ProbeLeg: Sendable {
        case relay
        case attached
    }

    /// One round trip on `leg` (an HMAC'd `rttProbe` answered by the peer's `rttEcho` on the
    /// same leg), or nil when no echo comes back within `timeout` (no leg, an older peer, loss).
    public func measureRoundTrip(on leg: ProbeLeg, timeout: Duration = .seconds(2)) async -> Duration? {
        let nonce = UInt64.random(in: 1 ... .max)
        let clock = ContinuousClock()
        let start = clock.now
        let arrived: ContinuousClock.Instant? = await withCheckedContinuation { cont in
            let sent: Bool = lock.withLock {
                guard let key = bindingKey, !closed else { return false }
                let probe = Control.encode(.rttProbe, generation: generation, value: nonce, key: key)
                switch leg {
                case .relay:
                    rttWaiters[nonce] = cont
                    primary.send(probe)
                case .attached:
                    guard let channel = direct else { return false }
                    rttWaiters[nonce] = cont
                    channel.send(Self.sequenced(seq: Self.controlSeqSentinel, frame: probe))
                }
                return true
            }
            guard sent else {
                cont.resume(returning: nil)
                return
            }
            Task { [weak self] in
                try? await ContinuousClock().sleep(for: timeout)
                self?.expireRoundTrip(nonce)
            }
        }
        return arrived.map { $0 - start }
    }

    private func expireRoundTrip(_ nonce: UInt64) {
        let waiter = lock.withLock { rttWaiters.removeValue(forKey: nonce) }
        waiter?.resume(returning: nil)
    }

    // MARK: Pumps

    private func startPrimaryPump() {
        primaryPump = Task { [weak self] in
            guard let stream = self?.primary.frames() else { return }
            for await frame in stream {
                guard let self else { return }
                self.handlePrimaryFrame(frame)
            }
            // Relay leg finished ⇒ the session's spine is gone. Tear down like any dead
            // connection — even a live direct leg has lost its control plane.
            self?.close()
        }
    }

    private func handlePrimaryFrame(_ frame: Data) {
        let key = lock.withLock { bindingKey }
        if let key, Control.isControl(frame) {
            guard let control = Control.decode(frame, key: key) else { return } // bad HMAC: drop
            handleControl(control, fromDirect: false)
            return
        }
        lock.withLock {
            guard !closed else { return }
            outContinuation?.yield(frame)
        }
    }

    private func startDirectPump(_ channel: any FrameChannel) {
        directPump = Task { [weak self] in
            for await raw in channel.frames() {
                guard let self, let (seq, frame) = Self.desequence(raw) else { continue }
                self.handleDirectFrame(seq: seq, frame: frame)
            }
            // Drained: everything the leg delivered has been processed —
            // `lastDirectSeqReceived` is final, which is exactly what RESYNC reports.
            self?.directLegFinished()
        }
    }

    private func handleDirectFrame(seq: UInt64, frame: Data) {
        if seq == Self.controlSeqSentinel {
            let key = lock.withLock { bindingKey }
            guard let key, let control = Control.decode(frame, key: key) else { return }
            handleControl(control, fromDirect: true)
            return
        }

        var gap = false
        lock.withLock {
            guard !closed else { return }
            if inboundDirectActive {
                guard seq == lastDirectSeqReceived + 1 else {
                    // A gap on an ordered stream means the leg is corrupt — fail back.
                    gap = true
                    return
                }
                lastDirectSeqReceived = seq
                outContinuation?.yield(frame)
                noteDirectInboundLocked(frames: 1, bytes: frame.count)
            } else {
                // Peer already switched; our release point (its SWITCH marker) hasn't
                // arrived on the relay leg yet. Hold — releasing early would jump the relay
                // frames still ahead of the marker and desync the Noise nonce order.
                directBuffer.append((seq, frame))
            }
        }
        if gap { scheduleFailback() }
    }

    /// Account `frames` newly released inbound direct frames (`bytes` of payload) against the
    /// ACK triggers: the 32-frame count, the 256 KiB byte threshold, or the delayed-ACK timer.
    /// Caller holds `lock`.
    private func noteDirectInboundLocked(frames: Int, bytes: Int) {
        guard frames > 0 else { return }
        directInboundSinceAck += frames
        directInboundBytesSinceAck += bytes
        if directInboundSinceAck >= Self.ackFrameThreshold
            || directInboundBytesSinceAck >= Self.ackByteThreshold
        {
            sendDirectAckLocked()
        } else if ackTimer == nil, !closed, direct != nil {
            armAckTimerLocked()
        }
    }

    /// Sends the cumulative ACK for everything released so far and resets the three triggers.
    /// Caller holds `lock`.
    private func sendDirectAckLocked() {
        guard let key = bindingKey, let channel = direct else { return }
        resetDirectAckStateLocked()
        channel.send(
            Self.sequenced(
                seq: Self.controlSeqSentinel,
                frame: Control.encode(
                    .ack, generation: generation, value: lastDirectSeqReceived, key: key)))
    }

    /// Frame count, byte count and delayed-ACK timer back to idle. Caller holds `lock`.
    private func resetDirectAckStateLocked() {
        directInboundSinceAck = 0
        directInboundBytesSinceAck = 0
        ackTimerEpoch &+= 1
        ackTimer?.cancel()
        ackTimer = nil
    }

    /// Arms the delayed-ACK timer for the frames counted so far. Caller holds `lock`.
    private func armAckTimerLocked() {
        let epoch = ackTimerEpoch
        let delay = delayedAckInterval
        ackTimer = Task { [weak self] in
            try? await ContinuousClock().sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.lock.withLock {
                guard self.ackTimerEpoch == epoch, !self.closed,
                      self.directInboundSinceAck > 0
                else { return }
                self.sendDirectAckLocked()
            }
        }
    }

    // MARK: Control handling

    private func handleControl(
        _ control: (kind: Control.Kind, generation: UInt64, value: UInt64), fromDirect: Bool
    ) {
        switch control.kind {
        case .switchToDirect:
            // Peer's frames continue on the direct leg. Release anything the direct pump
            // already buffered, in order, then release live.
            let follow: Bool = lock.withLock {
                guard !closed else { return false }
                inboundDirectActive = true
                directBuffer.sort { $0.seq < $1.seq }
                var releasedFrames = 0
                var releasedBytes = 0
                for (seq, frame) in directBuffer where seq == lastDirectSeqReceived + 1 {
                    lastDirectSeqReceived = seq
                    outContinuation?.yield(frame)
                    releasedFrames += 1
                    releasedBytes += frame.count
                }
                directBuffer.removeAll()
                // Released frames are processed frames: they count toward the ACK like live ones.
                noteDirectInboundLocked(frames: releasedFrames, bytes: releasedBytes)
                // A follower (the target of a bridged leg) moves its own outbound onto the
                // leg the peer just switched to: the client decided, by round-trip time.
                return followsPeerSwitchGeneration == generation && direct != nil
                    && outbound == .relay
            }
            if follow { _ = switchToAttachedLeg() }

        case .rttProbe:
            lock.withLock {
                guard let key = bindingKey, !closed else { return }
                let echo = Control.encode(
                    .rttEcho, generation: control.generation, value: control.value, key: key)
                if fromDirect {
                    direct?.send(Self.sequenced(seq: Self.controlSeqSentinel, frame: echo))
                } else {
                    primary.send(echo)
                }
            }

        case .rttEcho:
            let waiter = lock.withLock { rttWaiters.removeValue(forKey: control.value) }
            waiter?.resume(returning: ContinuousClock.now)

        case .ack:
            lock.withLock {
                // One removal for the whole acked prefix: removing from the front per entry
                // shifts the rest each time, quadratic at the cap with small frames.
                var acked = 0
                while acked < retransmit.count, retransmit[acked].seq <= control.value {
                    let count = retransmit[acked].frame.count
                    retransmitBytes -= count
                    backlog.written(count)
                    acked += 1
                }
                if acked > 0 { retransmit.removeFirst(acked) }
                lastAckProgress = ContinuousClock().now
            }

        case .probe:
            lock.withLock {
                guard let key = bindingKey, let channel = direct else { return }
                channel.send(
                    Self.sequenced(
                        seq: Self.controlSeqSentinel,
                        frame: Control.encode(
                            .probeAck, generation: control.generation, value: control.value, key: key)))
            }

        case .probeAck:
            let matches = lock.withLock { probeNonce == control.value }
            if matches { resumeProbe(true) }

        case .resync:
            // Peer detected direct death. If we're mid-failback ourselves (simultaneous
            // detection) its RESYNC carries the same count its RESYNC_ACK would — feed the
            // waiter (or stash it if our failback hasn't reached the waiting phase yet).
            let respondAsFollower: Bool = lock.withLock {
                if outbound == .failingBack || closed {
                    if let cont = resyncContinuation {
                        resyncContinuation = nil
                        cont.resume(returning: control.value)
                    } else {
                        pendingPeerResync = control.value
                    }
                    return false
                }
                return true
            }
            if respondAsFollower {
                Task { [weak self] in await self?.performFailback(respondingTo: control.value) }
            }

        case .resyncAck:
            resumeResync(control.value)
        }
    }

    // MARK: Failback (the lossless RESYNC exchange)

    private func scheduleFailback() {
        Task { [weak self] in await self?.performFailback(respondingTo: nil) }
    }

    private func directLegFinished() {
        // Organic death (idle timeout, peer close, network drop). If we're already failing
        // back this is the expected drain completion; otherwise we detected it first.
        let shouldInitiate = lock.withLock {
            direct != nil && outbound != .failingBack && !closed
        }
        if shouldInitiate { scheduleFailback() }
    }

    /// Both roles of the RESYNC exchange. `peerReceived == nil` ⇒ we detected death and
    /// initiate (send RESYNC, await the answer); non-nil ⇒ the peer initiated and this is
    /// its received-count (we answer with RESYNC_ACK). Either way: close + drain our direct
    /// leg first, so both counts are final before anyone retransmits.
    private func performFailback(respondingTo peerReceived: UInt64?) async {
        // Phase 1: freeze outbound, close the direct leg.
        let setup: (key: SymmetricKey, gen: UInt64, channel: any FrameChannel, pump: Task<Void, Never>?)? =
            lock.withLock {
                guard let key = bindingKey, let channel = direct, !closed, outbound != .failingBack
                else { return nil }
                outbound = .failingBack
                return (key, generation, channel, directPump)
            }
        guard let setup else {
            guard let peerReceived else { return }
            // The peer started a failback for a leg this side already let go of (it detached
            // after a failed verify, or never switched): nothing of ours rode the leg past what
            // the peer has, so answer at once with our count. Without this the peer waits out
            // its RESYNC budget and closes the whole session.
            let answered: Bool = lock.withLock {
                guard let key = bindingKey, direct == nil, outbound == .relay, !closed else {
                    return false
                }
                for entry in retransmit where entry.seq > peerReceived { primary.send(entry.frame) }
                backlog.written(retransmitBytes)
                retransmit.removeAll()
                retransmitBytes = 0
                primary.send(Control.encode(
                    .resyncAck, generation: generation, value: lastDirectSeqReceived, key: key))
                return true
            }
            // Already failing back ourselves: hand the peer's count to the waiting exchange.
            if !answered { deliverPeerResync(peerReceived) }
            return
        }
        watchdog?.cancel()
        setup.channel.close()
        // Drain: the pump finishes once the closed channel's stream ends; after this,
        // `lastDirectSeqReceived` is final.
        await setup.pump?.value

        // Phase 2: exchange counts over the relay leg.
        var peerCount: UInt64? = peerReceived
        if peerReceived != nil {
            lock.withLock {
                primary.send(
                    Control.encode(
                        .resyncAck, generation: setup.gen, value: lastDirectSeqReceived, key: setup.key))
            }
        } else {
            peerCount = await withCheckedContinuation { (cont: CheckedContinuation<UInt64?, Never>) in
                let immediate: UInt64?? = lock.withLock {
                    if let stashed = pendingPeerResync {
                        pendingPeerResync = nil
                        return .some(stashed)
                    }
                    resyncContinuation = cont
                    primary.send(
                        Control.encode(
                            .resync, generation: setup.gen, value: lastDirectSeqReceived, key: setup.key))
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                    return
                }
                Task { [weak self] in
                    try? await ContinuousClock().sleep(for: .seconds(10))
                    self?.resumeResync(nil)
                }
            }
        }

        guard let peerCount else {
            // No answer on the relay leg within budget ⇒ the spine is effectively dead too.
            close()
            return
        }

        // Phase 3: fill the peer's gap — everything it hadn't processed, raw, in order —
        // then release the sends that queued during the exchange, then go live on relay.
        var notify: (@Sendable (SyncTransportHint) -> Void)?
        var restoredPath: SyncTransportHint = .relay
        lock.withLock {
            guard !closed else { return }
            for entry in retransmit where entry.seq > peerCount {
                primary.send(entry.frame)
            }
            // The relay leg now owns these copies (and charges them to its own backlog); ours go.
            backlog.written(retransmitBytes)
            retransmit.removeAll()
            retransmitBytes = 0
            for frame in pendingDuringFailback { primary.send(frame) }
            backlog.written(pendingDuringFailbackBytes)
            pendingDuringFailback.removeAll()
            pendingDuringFailbackBytes = 0
            direct = nil
            directPump = nil
            inboundDirectActive = false
            directBuffer.removeAll()
            resetDirectAckStateLocked()
            outbound = .relay
            notify = _onPathChanged
            restoredPath = primary.transport ?? .relay
        }
        notify?(restoredPath)
    }

    private func deliverPeerResync(_ value: UInt64) {
        let cont: CheckedContinuation<UInt64?, Never>? = lock.withLock {
            if let cont = resyncContinuation {
                resyncContinuation = nil
                return cont
            }
            pendingPeerResync = value
            return nil
        }
        cont?.resume(returning: value)
    }

    private func detachDirect() {
        let teardown: ((any FrameChannel)?, Task<Void, Never>?) = lock.withLock {
            let channel = direct
            let pump = directPump
            direct = nil
            directPump = nil
            inboundDirectActive = false
            directBuffer.removeAll()
            resetDirectAckStateLocked()
            return (channel, pump)
        }
        watchdog?.cancel()
        teardown.1?.cancel()
        teardown.0?.close()
    }

    /// ACK starvation guard: while our outbound rides the direct leg, unacked frames older
    /// than the threshold mean the leg (or its return path) is blackholed even though the
    /// transport still reports itself alive — fail back proactively.
    private func startWatchdog() {
        watchdog = Task { [weak self] in
            let clock = ContinuousClock()
            while !Task.isCancelled {
                // OPT-0.1a fix round 1 (1a-4): read under `lock`, like the other two settings (the delayed-ACK timer is
                // armed with `lock` held, the check below reads `ackStarvationLimit` inside `withLock`).
                guard let pollInterval = self?.lock.withLock({ self?.watchdogPollInterval }) else { return }
                try? await clock.sleep(for: pollInterval)
                guard let self else { return }
                let starving = self.lock.withLock {
                    self.outbound == .direct && !self.retransmit.isEmpty
                        && clock.now - self.lastAckProgress > self.ackStarvationLimit
                }
                if starving {
                    self.scheduleFailback()
                    return
                }
            }
        }
    }

    // MARK: Rendezvous plumbing

    private func resumeProbe(_ result: Bool) {
        let cont: CheckedContinuation<Bool, Never>? = lock.withLock {
            let cont = probeContinuation
            probeContinuation = nil
            probeNonce = nil
            return cont
        }
        cont?.resume(returning: result)
    }

    private func resumeResync(_ value: UInt64?) {
        let cont: CheckedContinuation<UInt64?, Never>? = lock.withLock {
            let cont = resyncContinuation
            resyncContinuation = nil
            return cont
        }
        cont?.resume(returning: value)
    }

    // MARK: Direct-leg sequencing

    static func sequenced(seq: UInt64, frame: Data) -> Data {
        var out = Data(capacity: 8 + frame.count)
        out.append(contentsOf: withUnsafeBytes(of: seq.bigEndian, Array.init))
        out.append(frame)
        return out
    }

    static func desequence(_ raw: Data) -> (seq: UInt64, frame: Data)? {
        guard raw.count >= 8 else { return nil }
        return (raw.readUInt64(at: 0), Data(raw.dropFirst(8)))
    }
}

extension Data {
    /// Big-endian UInt64 at a relative offset (Data slices keep their parent's indices).
    fileprivate func readUInt64(at offset: Int) -> UInt64 {
        let start = startIndex + offset
        return (0..<8).reduce(UInt64(0)) { acc, i in
            (acc << 8) | UInt64(self[start + i])
        }
    }
}
