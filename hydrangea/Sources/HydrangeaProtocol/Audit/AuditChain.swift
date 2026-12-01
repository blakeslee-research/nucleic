import Foundation

// A signed, hash-linked audit chain and its verifier (credential vault plan §6.1.4, W3). Generic so
// that the vault's `vault.audit` channel and, later, the external agent gateway's `gateway.audit`
// channel share one set of rules. Everything here is `package`: §8 approves no public audit-chain
// API, and every user is inside the `hydrangea` package.

/// One event of a per-origin audit chain.
///
/// An origin (the writing device) numbers its events `1, 2, 3, ...` within a chain, and each event
/// carries the hash of the one before it (`AuditChain.genesisPrevHash` at seq 1). A chain is named
/// by a random `chainID`; a writer that lost its saved head starts a new chain at seq 1. The hash
/// covers the event's canonical bytes, not its signature, and the signature covers those same bytes.
package protocol AuditChainEvent: Sendable {
    /// The writing device's ID. The verifier keeps one chain state per origin.
    var origin: String { get }
    /// 16 random bytes, new whenever the chain restarts.
    var chainID: Data { get }
    /// 1 for the first event of a chain, then +1 per event.
    var seq: UInt64 { get }
    /// `eventHash()` of the event at `seq - 1`; `AuditChain.genesisPrevHash` at seq 1.
    var prevHash: Data { get }
    /// When the writer wrote the event, in milliseconds since 1970, inside the signed bytes. (Review
    /// fixes 2026-11-13, item 7) The verifier accepts a new chain only from a first event newer than
    /// the head it holds, so a replayed first event of an older chain cannot displace the live one.
    var atMilliseconds: UInt64 { get }
    /// The hash the next event links to. Throws when the event is malformed.
    func eventHash() throws -> Data
    /// Whether the event is signed by `signingPublicKey`. Fails closed.
    func verify(signingPublicKey: Data) -> Bool
}

/// What `AuditChainVerifier.ingest` decided about one event.
package enum AuditChainVerdict: String, Sendable, Codable {
    /// Linked to the origin's head (or set the origin's baseline) and is now part of its chain.
    case appended
    /// Identical (same canonical bytes) to an event already appended or held.
    case duplicate
    /// Validly signed but not yet linkable: held until the events before it arrive.
    case heldGap
    /// The origin signed two different histories: a different event at a seq already appended or
    /// held, or an event that does not link to the event the verifier holds before it. Must be
    /// surfaced to the user (V7).
    case fork
    /// The origin started a new chain (a new `chainID` at seq 1). Must be surfaced to the user (V7):
    /// it is what a lost or wiped head looks like, and also what an attempt to hide history looks
    /// like.
    case restart
    /// Not accepted and not kept: a bad signature, a malformed event, an event on a chain the origin
    /// already left, one older than what the verifier remembers, or one over the held cap.
    case rejected
}

/// Constants shared by every audit chain.
package enum AuditChain {
    /// The byte length of an event hash (SHA-256).
    package static let hashByteCount = 32
    /// The byte length of a chain ID.
    package static let chainIDByteCount = 16
    /// The `prevHash` of every seq-1 event: 32 zero bytes.
    package static let genesisPrevHash = Data(repeating: 0, count: hashByteCount)
}

/// Evidence of a fork, kept by the verifier for the caller to show. The verifier remembers only the
/// hashes of appended events, so the earlier side is a hash; the later side is the event itself.
package struct AuditChainFork<Event: AuditChainEvent>: Sendable {
    package enum Shape: String, Sendable {
        /// `conflicting` sits at a seq where the verifier already had a different event
        /// (`knownHash`).
        case differentEvent
        /// `conflicting` follows seq - 1, but its `prevHash` is not the hash of the event the
        /// verifier has there (`knownHash`).
        case brokenLink
        /// (Review fixes 2026-11-13, item 7) `conflicting` is the first event (seq 1) of a chain the
        /// verifier never saw, written no later than the head it holds (`knownHash`): an older chain
        /// replayed, or a writer whose clock went back. Not a restart; the chain is refused from then on.
        case staleRestart
    }

    package let shape: Shape
    package let chainID: Data
    package let seq: UInt64
    package let knownHash: Data
    package let conflictingHash: Data
    package let conflicting: Event
}

/// Verifies the audit chains of any number of origins, one event at a time.
///
/// Rules, per origin (the caller supplies the origin's pinned signing key with each event):
/// 1. Every event must verify under the key and be well formed (`eventHash()` succeeds, `seq >= 1`,
///    a 32-byte `prevHash`, and the genesis `prevHash` at seq 1); otherwise `rejected`.
/// 2. The first event seen for an origin sets its baseline at any seq (catch-up may begin after the
///    channel's retention floor): `appended`.
/// 3. On the origin's current chain: an event at `through + 1` whose `prevHash` is the head's hash is
///    `appended`, and every held event that now follows is appended too; one that does not link is
///    a `fork`. An event at or below `through` is a `duplicate` when its hash is the remembered one
///    and a `fork` when it differs; below the remembered window or the baseline it is `rejected`
///    (it can be neither accepted nor compared). An event above `through + 1` is held (`heldGap`).
/// 4. On another chain: a chain the origin already left is `rejected`, so replaying an old chain
///    cannot move the origin back. A seq-1 event (genesis `prevHash`) whose `atMilliseconds` is
///    later than the head's is a `restart`: the origin's state moves to the new chain, held events of
///    the chain it left are dropped, and held events of the new chain that now follow are appended.
///    (Review fixes 2026-11-13, item 7) A seq-1 event no later than the head is a `fork` (shape
///    `staleRestart`, kept as evidence): the origin stays on its chain, and the other chain is
///    treated as one it left (its events are `rejected` from then on, its held events dropped), so a
///    replayed first event of an older chain the verifier never saw cannot displace the live one.
///    Any other event is held as a gap of that chain, which a later restart to that chain can drain.
/// 5. A held event identical to one already held is a `duplicate`; a different one at the same
///    chain and seq is a `fork`, the first kept held and the second kept as evidence. At most
///    `maximumHeld` events are held per origin; past that a gap event is `rejected`.
/// 6. When appending (directly or while draining) meets a held event that does not link, that event
///    moves to the fork evidence and the ingest's verdict is `fork`, even though the event passed in
///    was itself appended: the caller learns of the fork at the moment it becomes visible. A restart
///    that drains into a broken link stays `restart` and records the fork as evidence.
///
/// Every `restart` and `fork` is a verdict the caller must surface (V7), never fold silently.
///
/// Known limit: a fresh verifier has no history, so if the first event it is shown comes from an
/// old chain and the current chain arrives later, the current chain's events are held as gaps until
/// its seq 1 arrives (a restart, being newer). Catch-up delivers each origin's events in order, which
/// avoids this. The time test trusts the writer's signed clock: a writer whose clock jumps back
/// before restarting is reported as a fork, which the caller surfaces like any fork.
package struct AuditChainVerifier<Event: AuditChainEvent>: Sendable {
    /// Gap events held per origin.
    package static var maximumHeld: Int { 1000 }
    /// Appended hashes remembered per origin, for duplicate and fork detection below the head.
    package static var maximumRemembered: Int { 4096 }
    /// Chains an origin left that are remembered per origin (oldest forgotten first).
    package static var maximumLeftChains: Int { 256 }
    /// Fork records kept per origin (later ones are still reported as verdicts, but not kept).
    package static var maximumForks: Int { 64 }

    private var origins: [String: OriginState] = [:]

    package init() {}

    /// Decides one event. See the type's documentation for the rules.
    package mutating func ingest(_ event: Event, signingPublicKey: Data) -> AuditChainVerdict {
        guard event.verify(signingPublicKey: signingPublicKey),
              event.seq >= 1,
              event.prevHash.count == AuditChain.hashByteCount,
              event.chainID.count == AuditChain.chainIDByteCount,
              let hash = try? event.eventHash(),
              hash.count == AuditChain.hashByteCount
        else { return .rejected }
        if event.seq == 1, event.prevHash != AuditChain.genesisPrevHash { return .rejected }

        guard var state = origins[event.origin] else {
            origins[event.origin] = OriginState(baseline: event, hash: hash)
            return .appended
        }
        let verdict = state.ingest(event, hash: hash)
        origins[event.origin] = state
        return verdict
    }

    /// The highest seq appended without a gap on the origin's current chain; nil for an origin
    /// never seen.
    package func through(origin: String) -> UInt64? { origins[origin]?.through }

    /// The origin's current chain ID; nil for an origin never seen.
    package func chainID(origin: String) -> Data? { origins[origin]?.chainID }

    /// How many gap events the origin has held.
    package func heldCount(origin: String) -> Int { origins[origin]?.held.count ?? 0 }

    /// The fork evidence kept for the origin, oldest first.
    package func forks(origin: String) -> [AuditChainFork<Event>] { origins[origin]?.forks ?? [] }

    // MARK: Per-origin state

    private struct HeldKey: Hashable, Sendable {
        let chainID: Data
        let seq: UInt64
    }

    private struct HeldEvent: Sendable {
        let event: Event
        let hash: Data
    }

    private struct OriginState: Sendable {
        var chainID: Data
        var through: UInt64
        var headHash: Data
        /// `atMilliseconds` of the event at `through`.
        var headTime: UInt64
        /// The lowest seq of the current chain whose hash may be remembered (the baseline, or the
        /// restart's seq 1).
        var floor: UInt64
        var hashes: [UInt64: Data]
        var held: [HeldKey: HeldEvent] = [:]
        var leftChains: [Data] = []
        var forks: [AuditChainFork<Event>] = []

        init(baseline event: Event, hash: Data) {
            chainID = event.chainID
            through = event.seq
            headHash = hash
            headTime = event.atMilliseconds
            floor = event.seq
            hashes = [event.seq: hash]
        }

        mutating func ingest(_ event: Event, hash: Data) -> AuditChainVerdict {
            if event.chainID == chainID { return ingestOnCurrentChain(event, hash: hash) }
            if leftChains.contains(event.chainID) { return .rejected }
            if event.seq == 1 {
                guard event.atMilliseconds > headTime else { return refuseStaleRestart(event, hash: hash) }
                return restart(with: event, hash: hash)
            }
            return hold(event, hash: hash)
        }

        /// A first event no later than the head: reported as a fork, kept as evidence, and its
        /// chain refused from then on (item 7).
        private mutating func refuseStaleRestart(_ event: Event, hash: Data) -> AuditChainVerdict {
            leave(event.chainID)
            recordFork(.staleRestart, seq: event.seq, knownHash: headHash, event: event, hash: hash)
            return .fork
        }

        /// Remembers `chain` as left (bounded) and drops its held events.
        private mutating func leave(_ chain: Data) {
            leftChains.append(chain)
            let leftCap = AuditChainVerifier<Event>.maximumLeftChains
            if leftChains.count > leftCap {
                leftChains.removeFirst(leftChains.count - leftCap)
            }
            held = held.filter { $0.key.chainID != chain }
        }

        private mutating func ingestOnCurrentChain(_ event: Event, hash: Data) -> AuditChainVerdict {
            if event.seq <= through {
                guard event.seq >= floor, let known = hashes[event.seq] else { return .rejected }
                if known == hash { return .duplicate }
                recordFork(.differentEvent, seq: event.seq, knownHash: known, event: event, hash: hash)
                return .fork
            }
            if event.seq == through + 1 {
                guard event.prevHash == headHash else {
                    recordFork(.brokenLink, seq: event.seq, knownHash: headHash, event: event, hash: hash)
                    return .fork
                }
                append(seq: event.seq, hash: hash, time: event.atMilliseconds)
                return drain() ? .fork : .appended
            }
            return hold(event, hash: hash)
        }

        private mutating func restart(with event: Event, hash: Data) -> AuditChainVerdict {
            leave(chainID)
            chainID = event.chainID
            through = 1
            headHash = hash
            headTime = event.atMilliseconds
            floor = 1
            hashes = [1: hash]
            _ = drain()
            return .restart
        }

        private mutating func hold(_ event: Event, hash: Data) -> AuditChainVerdict {
            let key = HeldKey(chainID: event.chainID, seq: event.seq)
            if let existing = held[key] {
                if existing.hash == hash { return .duplicate }
                recordFork(
                    .differentEvent, seq: event.seq, knownHash: existing.hash, event: event, hash: hash)
                return .fork
            }
            guard held.count < AuditChainVerifier<Event>.maximumHeld else { return .rejected }
            held[key] = HeldEvent(event: event, hash: hash)
            return .heldGap
        }

        private mutating func append(seq: UInt64, hash: Data, time: UInt64) {
            through = seq
            headHash = hash
            headTime = time
            hashes[seq] = hash
            let window = UInt64(AuditChainVerifier<Event>.maximumRemembered)
            if seq > window {
                let forget = seq - window
                hashes.removeValue(forKey: forget)
                if floor <= forget { floor = forget + 1 }
            }
        }

        /// Appends every held event of the current chain that now follows the head. Returns true when
        /// it met a held event that does not link (moved to the fork evidence).
        private mutating func drain() -> Bool {
            while through < UInt64.max,
                  let next = held.removeValue(forKey: HeldKey(chainID: chainID, seq: through + 1)) {
                guard next.event.prevHash == headHash else {
                    recordFork(
                        .brokenLink, seq: next.event.seq, knownHash: headHash, event: next.event,
                        hash: next.hash)
                    return true
                }
                append(seq: next.event.seq, hash: next.hash, time: next.event.atMilliseconds)
            }
            return false
        }

        private mutating func recordFork(
            _ shape: AuditChainFork<Event>.Shape, seq: UInt64, knownHash: Data, event: Event, hash: Data
        ) {
            guard forks.count < AuditChainVerifier<Event>.maximumForks else { return }
            forks.append(AuditChainFork(
                shape: shape, chainID: event.chainID, seq: seq, knownHash: knownHash,
                conflictingHash: hash, conflicting: event))
        }
    }
}
