import Foundation
import HydrangeaProtocol

// The vault's audit writer (credential vault plan §6.1.4, W3). It builds, signs and chains one
// `VaultAuditEvent` per outcome the replicator reports, saves the chain's head, and then hands the
// event to a sink (W4's node glue publishes it on `vault.audit` on a Mac and logs it on
// `hydrangead`). Everything here is `package`: only the node and the replicator use it.
//
// The writer does not rate-limit: the refusal limits of §6.1.3 live in W4's replicator, which
// decides what to hand the writer. Every draft the writer is given becomes one event, in order.

/// The saved head of this device's audit chain, stored as `ProtocolJSON` at
/// `VaultLocalStateKey.auditHead`.
package struct VaultAuditHead: Sendable, Codable, Equatable {
    package var chainID: Data
    package var seq: UInt64
    package var hash: Data
    /// (critic) The signed head event's cast payload, so a crash between saving the head and the
    /// sink running does not leave a permanent gap at `seq` (its signature is randomized and cannot
    /// be remade). The writer hands it to the sink again on its first `append` after a start, before
    /// the new event; a verifier sees the repeat as `duplicate`.
    package var lastEvent: Data?

    package init(chainID: Data, seq: UInt64, hash: Data, lastEvent: Data? = nil) {
        self.chainID = chainID
        self.seq = seq
        self.hash = hash
        self.lastEvent = lastEvent
    }

    /// Whether the head can be continued: a 16-byte chain ID, a seq of at least 1 that can still
    /// grow, and a 32-byte hash.
    package var isUsable: Bool {
        chainID.count == AuditChain.chainIDByteCount && seq >= 1 && seq < UInt64.max
            && hash.count == AuditChain.hashByteCount
    }
}

/// (Review fixes 2026-11-13, item 11) What reading the saved head found: nothing, the head's bytes,
/// or a store failure, which is never taken for absence.
package enum VaultAuditHeadRead: Sendable, Equatable {
    case absent
    case present(Data)
    case unreadable
}

/// What the replicator (or a local action) asks the writer to record. The writer fills in origin,
/// chain, seq, link and time, digests the label and signs.
package struct VaultAuditDraft: Sendable, Equatable {
    package var kind: VaultAuditKind
    package var entryID: UUID?
    package var entryVersion: UInt64?
    package var label: String?                    // digested by the writer; never stored or logged
    package var peerDeviceID: String?
    package var authorDeviceID: String?
    package var reason: String?
    package var fields: [String]?
    package var requesterDeviceID: String?
    package var executorHostDeviceID: String?
    package var sessionID: String?

    package init(kind: VaultAuditKind, entryID: UUID? = nil, entryVersion: UInt64? = nil, label: String? = nil,
                 peerDeviceID: String? = nil, authorDeviceID: String? = nil, reason: String? = nil, fields: [String]? = nil,
                 requesterDeviceID: String? = nil, executorHostDeviceID: String? = nil, sessionID: String? = nil) {
        self.kind = kind
        self.entryID = entryID
        self.entryVersion = entryVersion
        self.label = label
        self.peerDeviceID = peerDeviceID
        self.authorDeviceID = authorDeviceID
        self.reason = reason
        self.fields = fields
        self.requesterDeviceID = requesterDeviceID
        self.executorHostDeviceID = executorHostDeviceID
        self.sessionID = sessionID
    }
}

/// Writes this device's audit chain.
///
/// **Order of effects, per event:** build, sign, save the new head (carrying the signed event's
/// cast payload), and only then hand the event to the sink. A crash before the save leaves no
/// trace (the next event reuses the seq, and nothing was published at it); a crash after the save
/// and before the sink is repaired on the next start, when the first `append` re-sends the saved
/// event before its own. So no event is ever published that a later one would fork, and no gap is
/// permanent.
///
/// **New chains.** A missing, undecodable or unusable head starts a new chain (a fresh random
/// `chainID`) with a `chainStarted` event at seq 1, before the draft's event at seq 2. A verifier
/// that knew the old chain reports `restart`. (Review fixes 2026-11-13, item 11) A head the store
/// could not *read* (`VaultAuditHeadRead.unreadable`) is not absence: nothing is appended, the draft
/// waits (at most `maximumPendingDrafts`, in order), and the next `append` reads the head again, so a
/// passing store failure never starts a new chain that a verifier would report as a restart.
///
/// **Failure.** `append` returns nil, writing nothing for the draft, when the draft breaks an event
/// cap (a too-long `fields` list is clamped instead, see `clampedFields`), when signing fails, when the payload cannot be encoded, or when `saveHead` returns false.
/// The in-memory head then stays where it was, so the next `append` retries the same seq. A
/// `chainStarted` event whose head was saved is still published even if the draft's own save then
/// fails.
///
/// **Publishing.** (Review fixes 2026-11-13, item 11) The publish closure answers whether the host
/// took the event. An event it did not take stays at the front of the outbox, signed as it is, and is
/// offered again (never re-signed) before any newer event, on the next `append` or `flush()`. At most
/// `maximumUnpublished` events wait; past that the oldest waiting event is dropped and logged
/// `vault audit: unpublished seq <n> dropped reason outboxFull`, and a verifier sees the gap. After a
/// restart only the head's own event (`lastEvent`) can be offered again.
///
/// **Ordering.** Events reach the sink one at a time in seq order (a FIFO drained by one caller at
/// a time), even when `append` is called concurrently; an `append` that finds the outbox already
/// being drained returns once its event is queued.
package actor VaultAuditWriter {
    /// Drafts that wait for an unreadable head, at most (later ones are dropped and logged).
    package static let maximumPendingDrafts = 256
    /// Signed events that wait for a publish to succeed, at most.
    package static let maximumUnpublished = 1024

    private let origin: String
    private let sign: @Sendable (Data) throws -> Data
    private let readHead: @Sendable () -> VaultAuditHeadRead
    private let saveHead: @Sendable (Data) -> Bool
    private let nowMilliseconds: @Sendable () -> UInt64
    private let publish: @Sendable (VaultAuditEvent) async -> Bool
    private let log: @Sendable (String) -> Void

    private var started = false
    private var head: VaultAuditHead?
    private var outbox: [VaultAuditEvent] = []
    private var draining = false
    private var pendingDrafts: [VaultAuditDraft] = []

    /// The frozen form (§6.1.4 W3): `loadHead` nil is an absent head, and the sink always takes the event.
    package init(origin: String,
                 sign: @escaping @Sendable (Data) throws -> Data,
                 loadHead: @escaping @Sendable () -> Data?,          // ProtocolJSON of VaultAuditHead
                 saveHead: @escaping @Sendable (Data) -> Bool,
                 nowMilliseconds: @escaping @Sendable () -> UInt64,
                 sink: @escaping @Sendable (VaultAuditEvent) async -> Void) {
        self.init(
            origin: origin, sign: sign,
            readHead: { () -> VaultAuditHeadRead in
                guard let data = loadHead() else { return .absent }
                return .present(data)
            },
            saveHead: saveHead, nowMilliseconds: nowMilliseconds,
            publish: { event in
                await sink(event)
                return true
            })
    }

    /// (Review fixes 2026-11-13, item 11) `readHead` tells a store failure from an absent head, and `publish` answers
    /// whether the host took the event (false: it is kept and offered again). `log` receives the writer's own lines.
    package init(origin: String,
                 sign: @escaping @Sendable (Data) throws -> Data,
                 readHead: @escaping @Sendable () -> VaultAuditHeadRead,
                 saveHead: @escaping @Sendable (Data) -> Bool,
                 nowMilliseconds: @escaping @Sendable () -> UInt64,
                 publish: @escaping @Sendable (VaultAuditEvent) async -> Bool,
                 log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.origin = origin
        self.sign = sign
        self.readHead = readHead
        self.saveHead = saveHead
        self.nowMilliseconds = nowMilliseconds
        self.publish = publish
        self.log = log
    }

    /// Builds, signs and chains one event, saves the new head, then hands the event to the sink. A
    /// missing or undecodable head starts a new chain with a `chainStarted` event first. Returns nil,
    /// writing nothing, when signing or saving fails, and when the head cannot be read (the draft then
    /// waits for the next `append`).
    @discardableResult package func append(_ draft: VaultAuditDraft) async -> VaultAuditEvent? {
        if !started {
            switch readHead() {
            case .unreadable:
                if pendingDrafts.count < Self.maximumPendingDrafts {
                    pendingDrafts.append(draft)
                    log("vault audit: head unreadable, event waits")
                } else {
                    log("vault audit: head unreadable, event dropped reason pendingFull")
                }
                return nil
            case .absent:
                break
            case .present(let json):
                startFromSavedHead(json)
            }
            started = true
        }
        // Drafts that waited for the head go first, in order.
        let waiting = pendingDrafts
        pendingDrafts = []
        for earlier in waiting {
            _ = writeAndQueue(earlier)
        }
        let event = writeAndQueue(draft)
        await drainOutbox()
        return event
    }

    /// Offers every event still waiting for a publish again, in order. Returns whether none is left.
    @discardableResult package func flush() async -> Bool {
        await drainOutbox()
        return outbox.isEmpty
    }

    /// How many signed events wait for a publish, for tests and diagnostics.
    package var unpublishedCount: Int { outbox.count }

    // MARK: Internals

    private static let chainStartedDraft = VaultAuditDraft(kind: .chainStarted)

    /// Writes `draft` after the head (a new chain's `chainStarted` first when there is none) and queues what was
    /// written. nil when the draft's own event was not written.
    private func writeAndQueue(_ draft: VaultAuditDraft) -> VaultAuditEvent? {
        if head == nil {
            guard let first = write(Self.chainStartedDraft, after: nil) else { return nil }
            head = first.head
            enqueue(first.event)
        }
        guard let next = write(draft, after: head) else { return nil }
        head = next.head
        enqueue(next.event)
        return next.event
    }

    /// Queues an event for the publish, dropping (and logging) the oldest waiting one past
    /// `maximumUnpublished`. While a drain is in flight its first event is being offered and stays.
    private func enqueue(_ event: VaultAuditEvent) {
        let protected = draining ? 1 : 0
        while outbox.count >= Self.maximumUnpublished, outbox.count > protected {
            let dropped = outbox.remove(at: protected)
            log("vault audit: unpublished seq \(dropped.seq) dropped reason outboxFull")
        }
        outbox.append(event)
    }

    /// Continues the saved head read once at start. A usable head is continued, and the event it
    /// carries is queued to be re-sent when it matches the head; anything else leaves `head` nil, so a
    /// new chain starts.
    private func startFromSavedHead(_ json: Data) {
        guard let saved = try? ProtocolJSON.decode(VaultAuditHead.self, from: json),
              saved.isUsable
        else { return }
        head = saved
        if let payload = saved.lastEvent,
           let event = VaultAuditEvent.decode(payload: payload),
           event.origin == origin,
           event.chainID == saved.chainID,
           event.seq == saved.seq,
           (try? event.eventHash()) == saved.hash {
            enqueue(event)
        }
    }

    /// Builds and signs the event that follows `previous` (a new chain's seq 1 when nil), and saves
    /// the head it makes. nil, with nothing saved, on any failure.
    private func write(
        _ draft: VaultAuditDraft, after previous: VaultAuditHead?
    ) -> (event: VaultAuditEvent, head: VaultAuditHead)? {
        let chainID: Data
        let seq: UInt64
        let prevHash: Data
        if let previous {
            guard previous.seq < UInt64.max else { return nil }
            chainID = previous.chainID
            seq = previous.seq + 1
            prevHash = previous.hash
        } else {
            chainID = Self.newChainID()
            seq = 1
            prevHash = AuditChain.genesisPrevHash
        }
        let unsigned = VaultAuditEvent(
            origin: origin, chainID: chainID, seq: seq, prevHash: prevHash,
            atMilliseconds: nowMilliseconds(), kind: draft.kind,
            entryID: draft.entryID?.uuidString.lowercased(), entryVersion: draft.entryVersion,
            // Salted with the entry ID (item 10); a label without an entry ID is not recorded at all.
            labelDigest: draft.label.flatMap { label in
                draft.entryID.map { VaultAuditEvent.labelDigest(of: label, entryID: $0.uuidString.lowercased()) }
            },
            peerDeviceID: draft.peerDeviceID, authorDeviceID: draft.authorDeviceID,
            reason: draft.reason, fields: Self.clampedFields(draft.fields),
            requesterDeviceID: draft.requesterDeviceID,
            executorHostDeviceID: draft.executorHostDeviceID, sessionID: draft.sessionID)
        guard let event = try? unsigned.signed(with: sign),
              let hash = try? event.eventHash(),
              let payload = event.encodedCastPayload(),
              payload.count <= VaultAuditEvent.maximumPayloadBytes
        else { return nil }
        let newHead = VaultAuditHead(chainID: chainID, seq: seq, hash: hash, lastEvent: payload)
        guard let json = try? ProtocolJSON.encode(newHead), saveHead(json) else { return nil }
        return (event, newHead)
    }

    /// Hands queued events to the publish in order. Only one caller drains at a time; the others
    /// return once their event is queued. An event the host did not take stays first and stops the
    /// drain, so nothing newer overtakes it.
    private func drainOutbox() async {
        guard !draining else { return }
        draining = true
        while let event = outbox.first {
            if await publish(event) {
                outbox.removeFirst()
            } else {
                log("vault audit: publish failed seq \(event.seq), kept to send again")
                break
            }
        }
        draining = false
    }

    /// `fields` normalised, and kept within the event's 16-entry cap instead of losing the event:
    /// `VaultPolicyField` has 17 cases, so a version that widens every policy field would otherwise
    /// go unaudited. Over the cap, the first 15 names (in canonical order) are kept and the 16th entry
    /// is `truncated=<n>`, `n` being how many were left out.
    package static func clampedFields(_ values: [String]?) -> [String]? {
        guard let normalized = VaultAuditEvent.normalizedFields(values) else { return nil }
        let cap = VaultAuditEvent.maximumFieldCount
        guard normalized.count > cap else { return normalized }
        let kept = Array(normalized.prefix(cap - 1))
        return kept + ["truncated=\(normalized.count - kept.count)"]
    }

    private static func newChainID() -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<AuditChain.chainIDByteCount).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}
