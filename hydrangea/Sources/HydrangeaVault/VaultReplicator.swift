import Foundation
import HydrangeaMesh
import HydrangeaProtocol

// The vault replicator (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §6.1.2, §6.1.3, §6.1.5 W4).
//
// It takes an arriving sealed record through open, check, classify, local state and audit, and decides what this device
// offers and sends to which holder. The node owns the wire; the replicator sees the mesh only through the two protocols
// below, which the node implements (`HydrangeaNode+Vault.swift`) and the unit tests fake.
//
// Nothing here logs a label, a username, a secret or an origin: log lines carry 8-character id prefixes, versions,
// author classes, change classes, `VaultPolicyField` names and reason codes only.

/// Which side of a connection a peer is on, as seen from this device.
package enum VaultLink: String, Sendable, Equatable {
    /// The peer dialled this device: it is a client of our `SyncHost`. Its records arrive as `credentialProvision`, and
    /// this device pushes to it with `credentialUpdate` and asks it with `credentialNeeded`.
    case client
    /// This device dialled the peer: it is a host of our `PeerClient`. Its records arrive as `credentialUpdate`, and this
    /// device pushes to it with `credentialProvision`; a client cannot ask its host for anything.
    case host
}

/// What the replicator asks of the mesh about devices.
package protocol VaultReplicatorDirectory: Sendable {
    /// A device's facts from its pin; nil when it has none (unpaired, tombstoned, never pinned).
    func facts(for deviceID: String) async -> VaultDeviceFacts?
    /// Whether the device advertised `canHoldVaultEntries` on its live connection over `link` (nil: over either).
    func advertisesVaultEntries(_ deviceID: String, over link: VaultLink?) async -> Bool
}

/// How the replicator sends. The node picks the verb from the connection: `credentialUpdate` to a client,
/// `credentialProvision` to a host.
package protocol VaultReplicatorTransport: Sendable {
    /// Pushes sealed vault records to one device. false when it is not connected or does not hold vault entries.
    @discardableResult
    func push(_ envelope: SealedCredentialEnvelope, to deviceID: String) async -> Bool
    /// Asks one connected client for vault kinds, telling it this device's sealing key. false when it is not a client
    /// connection or does not hold vault entries.
    @discardableResult
    func sendNeed(_ need: WireCredentialNeed, to deviceID: String) async -> Bool
}

package enum VaultLogLevel: String, Sendable, Equatable {
    case info, debug
}

package actor VaultReplicator {
    /// Identical refusals (sender, entry, reason) are audited once per this window and logged every time.
    package static let refusalRepeatWindowMS: Int64 = 600_000
    /// At most this many refusal events per sender per window, whatever the entry (critic: random entry ids).
    package static let refusalsPerSenderWindow = 10
    /// Refusals of rows S1 to S6, T2 to T4 and from a sender without a pin: audited at most once per sender and reason
    /// per this window.
    package static let quietRefusalWindowMS: Int64 = 3_600_000
    package static let defaultPurgeInterval: Duration = .seconds(3600)
    /// (Review fixes 2026-11-13, item 5) At most this many new entries by one author held here at once, awaiting a
    /// confirm; past it a further new entry by that author is refused `tooManyHeld` (rate limited like any refusal)
    /// and is offered again by its holders at the next manifest exchange.
    package static let maxPendingNewEntriesPerAuthor = 32
    /// (Review fixes 2026-11-13, item 5) At most this many `held`, `accepted` and `rotated` events per sender per
    /// `refusalRepeatWindowMS`; the excess is counted into the window's one `rateLimited` summary event. Equal to the
    /// held cap, so one author's full set of pending new entries is audited within one window.
    package static let outcomeEventsPerSenderWindow = 32
    /// (Review fixes 2026-11-13, item 5) The audit kinds the per-sender outcome window counts.
    package static let windowedOutcomeKinds: Set<VaultAuditKind> = [.held, .accepted, .rotated]

    package nonisolated let selfDeviceID: String
    private let selfFacts: VaultDeviceFacts
    private let sealingPublicKey: Data
    private let store: VaultLocalStore
    private let directory: any VaultReplicatorDirectory
    private let transport: any VaultReplicatorTransport
    private let open: @Sendable (SealedCredentialBox, Data) async -> Data?
    private let keepsRecentlyDeleted: Bool
    private let audit: @Sendable (VaultAuditDraft) async -> Void
    private let log: @Sendable (VaultLogLevel, String) -> Void
    private let nowMilliseconds: @Sendable () -> Int64
    /// (Review fixes 2026-11-14) This device's authoring (its identity key), for `confirmHeldRotation`, which re-signs
    /// the held record itself; nil for a replicator built without one, which then confirms nothing that way.
    private let authoring: VaultAuthoring?

    /// The sealing key last learned for each device, from its manifest or its need.
    private var sealingKeys: [String: Data] = [:]
    private var lastAuditedRefusal: [String: Int64] = [:]
    private var lastQuietRefusal: [String: Int64] = [:]
    private var senderWindows: [String: SenderWindow] = [:]
    private var purgeTask: Task<Void, Never>?
    /// (Review fixes 2026-11-13, item 11) Honoured deletions whose removals did not all land: retried at every purge
    /// and at the next deletion, and audited only once they have.
    private var pendingDeletions: [UUID: PendingDeletion] = [:]
    /// (V3, rule M) The list index: each entry's effective metadata, computed from metadata decodes only, dropped for an
    /// entry on every write the replicator performs for it and wholesale at a purge. A store failure is not cached.
    private var index: [UUID: IndexSlot] = [:]
    /// (V3, rule M) Told the id of every entry whose index was dropped by a write here (the broker's hook).
    private var indexObserver: (@Sendable (UUID) -> Void)?

    /// One cached index value: the effective metadata, or nil when `effectiveEntry` would be nil.
    private struct IndexSlot {
        let metadata: VaultEntryMetadata?
    }

    private struct SenderWindow {
        var startMS: Int64
        var count: Int
        var suppressed: Int
        /// Outcome events (`windowedOutcomeKinds`) audited and suppressed in this window, by kind.
        var outcomeCount = 0
        var outcomeSuppressed: [String: Int] = [:]
    }

    private struct PendingDeletion {
        var sender: String?
        var label: String?
        var version: UInt64?
        /// The newest order removed so far, for the floor.
        var order: VaultOrder?
    }

    package init(
        selfFacts: VaultDeviceFacts,
        sealingPublicKey: Data,
        store: VaultLocalStore,
        directory: any VaultReplicatorDirectory,
        transport: any VaultReplicatorTransport,
        open: @escaping @Sendable (SealedCredentialBox, Data) async -> Data?,
        keepsRecentlyDeleted: Bool,
        audit: @escaping @Sendable (VaultAuditDraft) async -> Void,
        log: @escaping @Sendable (VaultLogLevel, String) -> Void,
        nowMilliseconds: @escaping @Sendable () -> Int64 = VaultReplicator.wallMilliseconds,
        authoring: VaultAuthoring? = nil
    ) {
        self.selfDeviceID = selfFacts.deviceID
        self.selfFacts = selfFacts
        self.sealingPublicKey = sealingPublicKey
        self.store = store
        self.directory = directory
        self.transport = transport
        self.open = open
        self.keepsRecentlyDeleted = keepsRecentlyDeleted
        self.audit = audit
        self.log = log
        self.nowMilliseconds = nowMilliseconds
        self.authoring = authoring
    }

    package static let wallMilliseconds: @Sendable () -> Int64 = {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }

    // MARK: - Lifecycle

    /// Purges at once, then every `interval` until `stop()` (§6.1.5 W4 step 2: at start and hourly).
    package func start(purgeEvery interval: Duration = VaultReplicator.defaultPurgeInterval) async {
        purgeTask?.cancel()
        await purgeExpired()
        purgeTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                await self.purgeExpired()
            }
        }
    }

    package func stop() {
        purgeTask?.cancel()
        purgeTask = nil
    }

    package var isPurgeTimerRunning: Bool { purgeTask != nil }

    /// Removes expired conflict and recently-deleted copies and expired withdrawal stubs, keeps a live sibling's
    /// conflict item from expiring, and closes refusal windows whose suppressed count is due. Returns how many items
    /// the store removed.
    @discardableResult
    package func purgeExpired() async -> Int {
        let now = nowMilliseconds()
        await flushSenderWindows(now: now)
        await retryPendingDeletions()
        // A conflict item that is A's sibling does not expire while A keeps that version (O table note): restamp it.
        if let ids = try? store.entryIDs() {
            for id in ids {
                guard let view = try? store.view(id), view.sibling != nil,
                    let data = try? store.readItem(VaultLocalStateKey.conflict(id)),
                    var parked = try? ProtocolJSON.decode(VaultParkedRecord.self, from: data)
                else { continue }
                parked.expiresAtMilliseconds = now + VaultLocalStore.retentionMilliseconds
                if let encoded = try? ProtocolJSON.encode(parked) {
                    try? store.writeItem(VaultLocalStateKey.conflict(id), encoded)
                }
            }
        }
        // (V3, rule M) The purge removes items: the index is dropped wholesale, whatever the store answered, and rebuilt
        // on the next read.
        defer { index.removeAll() }
        do {
            return try store.purgeExpired(nowMilliseconds: now)
        } catch {
            log(.info, "vault: purge failed")
            return 0
        }
    }

    // MARK: - What this device offers

    /// The vault descriptors of this device's manifest: one per entry it holds (active or held), stamped with the newer
    /// record's clock in milliseconds and its author.
    package func descriptors() -> [CredentialRecordDescriptor] {
        guard let ids = try? store.entryIDs() else { return [] }
        return ids.compactMap { id -> CredentialRecordDescriptor? in
            guard let view = try? store.view(id), let newest = Self.newest(view) else { return nil }
            return Self.descriptor(of: newest)
        }
        .sorted { $0.kind.rawValue < $1.kind.rawValue }
    }

    /// The vault freshness a deletion absorbs before it is recorded (T6): the newer of A's and H's clocks.
    package func revisionStamps(for kinds: [CredentialKind]) -> [CredentialKind: Date] {
        var stamps: [CredentialKind: Date] = [:]
        for kind in kinds {
            guard let id = kind.vaultEntryID, let view = try? store.view(id), let newest = Self.newest(view)
            else { continue }
            stamps[kind] = VaultReplicationRecord.date(milliseconds: newest.entry.clock.ms)
        }
        return stamps
    }

    /// What a broker (V3) evaluates: the meet of A, H, the sibling and the kept narrowing. nil for a held-only, withdrawn
    /// or deleted entry, and (§6.1.3 choice 15; review fixes 2026-11-13, item 8) when any record in the meet carries
    /// top-level fields this build does not know: A, H, the sibling or the kept narrowing. A restriction a newer build
    /// expressed in a new field must not leave the entry fillable here.
    ///
    /// (V3, rule E) The held record lends its content (secret, username, TOTP, lineage, and version, clock, label,
    /// history and author) only when it is held for a new entry or a widening; held for a rotation, every one of those
    /// comes from A, so nothing of a version held under decision t is filled or reported as filled. A held item whose
    /// reasons cannot be read leaves the entry unfillable.
    ///
    /// (Review fix R2, 2026-11-14) And only when its author was a trusted Mac when it was held, or its content does not
    /// rotate against the A in force now (`heldLendsContent`): a hold reason is computed once, against the A of its
    /// arrival, and A can change under a surviving H. A kept recently-deleted copy is never read here.
    package func effectiveEntry(_ id: UUID) -> VaultEntry? {
        guard let view = try? store.view(id), let active = view.active, let facts = try? heldFacts(id)
        else { return nil }
        let meetParts: [VaultEntry?] = [active.entry, view.held?.entry, view.sibling?.entry, view.narrowing]
        guard !meetParts.contains(where: { $0?.hasUnknownFields == true }) else { return nil }
        return VaultEffectivePolicy.effective(
            active: active.entry, held: view.held?.entry, sibling: view.sibling?.entry, narrowing: view.narrowing,
            heldContent: Self.heldLendsContent(facts, active: active, held: view.held))
    }

    // MARK: - The list index (V3, rule M)

    /// Rule M: the effective entry's metadata, without decoding a secret. nil exactly when `effectiveEntry(id)` would
    /// be nil. Built from `VaultEntryCodec.decodeMetadata(wiping:)` of A, H, the sibling and the kept narrowing: the
    /// meet is not recomputed here, `VaultEffectivePolicy.effective` runs on copies of those records with the secret
    /// blanked and the TOTP seed cleared, with the same `heldContent` as `effectiveEntry`, so the list and the fill
    /// cannot disagree. Cached per entry until a write here drops it.
    package func effectiveMetadata(_ id: UUID) -> VaultEntryMetadata? {
        if let slot = index[id] { return slot.metadata }
        guard let slot = indexSlot(id) else { return nil }
        index[id] = slot
        return slot.metadata
    }

    /// Rule M: every entry with an effective record, metadata only, in the store's entry order; cached per entry.
    package func entryIndex() -> [VaultEntryMetadata] {
        guard let ids = try? store.entryIDs() else { return [] }
        return ids.compactMap { effectiveMetadata($0) }
    }

    /// Every change to an entry's index (apply, hold, conflict, confirm, dismiss, delete, withdraw, authoring) is reported
    /// here with the entry's id, for the broker. The observer runs on this actor and must not block.
    package func setIndexObserver(_ observer: (@Sendable (UUID) -> Void)?) {
        indexObserver = observer
    }

    /// Drops the entry's index value and tells the observer.
    private func indexChanged(_ id: UUID) {
        index[id] = nil
        indexObserver?(id)
    }

    /// The index value for one entry, read from the store with metadata decodes only. nil (not cached) when an item
    /// cannot be read or decoded, which is also when `effectiveEntry` is nil.
    private func indexSlot(_ id: UUID) -> IndexSlot? {
        do {
            guard var activeBytes = try store.readItem(VaultStorage.account(for: id)) else {
                return IndexSlot(metadata: nil)
            }
            var facts = HeldFacts()
            var heldBytes: Data?
            if let parked = try parkedItem(VaultLocalStateKey.held(id)) {
                facts = HeldFacts(parked)
                heldBytes = parked.canonicalBytes
            }
            // (Review fix R2) Whether H's secret, TOTP or history differ from the current A's: their values compared as
            // bytes in the two buffers before either is wiped, so no value is decoded (rule M).
            let valuesDiffer = heldBytes.map { Self.storedValuesDiffer(activeBytes, $0) } ?? false
            let active = try Self.blankedRecord(&activeBytes, id: id)
            var held: BlankedRecord?
            if var bytes = heldBytes {
                heldBytes = nil
                held = try Self.blankedRecord(&bytes, id: id)
            }
            var sibling: BlankedRecord?
            if let parked = try parkedItem(VaultLocalStateKey.conflict(id)) {
                var bytes = parked.canonicalBytes
                let conflict = try Self.blankedRecord(&bytes, id: id)
                // The conflict item joins the meet only while it holds A's version (as `VaultLocalStore.view`).
                if conflict.entry.version == active.entry.version { sibling = conflict }
            }
            var narrowing: BlankedRecord?
            if let parked = try parkedItem(VaultLocalStateKey.narrowing(id)) {
                var bytes = parked.canonicalBytes
                narrowing = try Self.blankedRecord(&bytes, id: id)
            }
            // Choice 15 and review item 8: unknown top-level fields anywhere in the meet leave the entry out.
            let meetParts: [BlankedRecord?] = [active, held, sibling, narrowing]
            if meetParts.contains(where: { $0?.hasUnknownFields == true }) {
                return IndexSlot(metadata: nil)
            }
            // The same decision `heldLendsContent(_:active:held:)` makes on the decoded records: the username and the
            // lineage are in the metadata, the rest was compared above as bytes.
            let rotatesNow = held.map { valuesDiffer || Self.metadataRotates(active.entry, $0.entry) } ?? false
            guard
                let effective = VaultEffectivePolicy.effective(
                    active: active.entry, held: held?.entry, sibling: sibling?.entry, narrowing: narrowing?.entry,
                    heldContent: Self.heldLendsContent(facts, rotatesAgainstActive: rotatesNow))
            else { return IndexSlot(metadata: nil) }
            return IndexSlot(metadata: VaultEntryMetadata(effectiveOf: effective))
        } catch {
            return nil
        }
    }

    /// A stored record as the index uses it: built from its metadata, with a blank secret and no TOTP seed, and whether
    /// it carries top-level fields this build does not know.
    private struct BlankedRecord {
        let entry: VaultEntry
        let hasUnknownFields: Bool
    }

    /// `data` read as a blanked record: its top-level key names (no value decoded) and its metadata through
    /// `VaultEntryCodec.decodeMetadata(wiping:)`, which overwrites `data` (best effort). Throws when the bytes do not
    /// decode or name another entry, as `VaultLocalStore.view` refuses them.
    private static func blankedRecord(_ data: inout Data, id: UUID) throws -> BlankedRecord {
        let keys = try ProtocolJSON.makeDecoder().decode(VaultTopLevelKeys.self, from: data)
        let metadata = try VaultEntryCodec.decodeMetadata(wiping: &data)
        guard metadata.id == id else { throw VaultLocalStateError.undecodable(account: VaultStorage.account(for: id)) }
        return BlankedRecord(entry: VaultEntry(blankedFrom: metadata), hasUnknownFields: !keys.unknownNames.isEmpty)
    }

    /// A parked item (held, conflict or kept narrowing); nil when absent. Throws when it cannot be read or decoded.
    private func parkedItem(_ account: String) throws -> VaultParkedRecord? {
        guard let data = try store.readItem(account) else { return nil }
        do {
            return try ProtocolJSON.decode(VaultParkedRecord.self, from: data)
        } catch {
            throw VaultLocalStateError.undecodable(account: account)
        }
    }

    /// What this device recorded about its held record when it held it: why (`heldFor`), and (review fix R2) whether
    /// its author was a trusted Mac then. Empty when nothing is held.
    struct HeldFacts {
        var reasons: [String] = []
        var trustedMac = false

        init() {}

        init(_ parked: VaultParkedRecord) {
            reasons = parked.heldFor ?? []
            trustedMac = parked.heldFromTrustedMac == true
        }
    }

    /// The held item's facts (`HeldFacts()` when nothing is held; no reasons and no marker for an item V2 wrote). Throws
    /// when the item cannot be read or decoded.
    private func heldFacts(_ id: UUID) throws -> HeldFacts {
        guard let parked = try parkedItem(VaultLocalStateKey.held(id)) else { return HeldFacts() }
        return HeldFacts(parked)
    }

    /// Rule E: whether a held record with `reasons` may lend its content. Held for a new entry or a widening (or with no
    /// reason, an item V2 wrote): yes. Held for a rotation, or for a reason this build does not know: no (fail closed).
    static func heldContentAllowed(_ reasons: [String]) -> Bool {
        reasons.allSatisfy { $0 == VaultHeldReason.newEntry.rawValue || $0 == VaultHeldReason.widening.rawValue }
    }

    /// Rule E with review fix R2 (2026-11-14): whether the held record lends its content to the fill, the list index and
    /// the authoring base, may be confirmed byte for byte (table L3), and may be carried by this device's next version
    /// (rule A). Its reasons must allow it (`heldContentAllowed`), and then either its author was a trusted Mac when it
    /// was held (`HeldFacts.trustedMac`) or its content does not rotate against the A in force now
    /// (`rotatesAgainstActive`). An item V2 wrote has no reasons and no marker, so it lends only while it does not rotate
    /// against the current A.
    static func heldLendsContent(_ facts: HeldFacts, rotatesAgainstActive: Bool) -> Bool {
        heldContentAllowed(facts.reasons) && (facts.trustedMac || !rotatesAgainstActive)
    }

    /// `heldLendsContent` for stored records. With no A (a held new entry) or no H, only the reasons decide. H rotates
    /// against A when `VaultArrivalPolicy.rotates(A, H)`, or when their stored secret, TOTP or history values differ
    /// byte for byte (`storedValuesDiffer`; the list index can only compare those as bytes, so this does too, and the
    /// two cannot disagree: for canonical records the byte comparison of the secret and TOTP is `rotates`' own).
    static func heldLendsContent(
        _ facts: HeldFacts, active: VaultStoredRecord?, held: VaultStoredRecord?
    ) -> Bool {
        guard let active, let held else { return heldContentAllowed(facts.reasons) }
        let rotates = VaultArrivalPolicy.rotates(active.entry, to: held.entry)
            || storedValuesDiffer(active.canonicalBytes, held.canonicalBytes)
        return heldLendsContent(facts, rotatesAgainstActive: rotates)
    }

    /// (Review fix R2; rule M) Whether two stored records' `secret`, `totp` or `history` values differ, compared as the
    /// bytes of the stored JSON without decoding any value. A record this cannot walk differs (fail closed).
    static func storedValuesDiffer(_ a: Data, _ b: Data) -> Bool {
        for field in [VaultEntryField.secret, .totp, .history] {
            guard VaultJSONMember.sameValue(field.rawValue, a, b) == true else { return true }
        }
        return false
    }

    /// (Review fix R2) The part of `VaultArrivalPolicy.rotates` the metadata carries: the username and the lineage.
    static func metadataRotates(_ a: VaultEntry, _ b: VaultEntry) -> Bool {
        !sameOptionalText(a.username, b.username)
            || VaultReplicationRecord.milliseconds(a.lineage) != VaultReplicationRecord.milliseconds(b.lineage)
    }

    // MARK: - Authoring base (V3, rule A)

    /// Rule A: what this device's next version of `id` is built on, the effective entry under rule E (so a record held
    /// for a rotation lends nothing: A's secret, username, TOTP, lineage and history), with `version` raised to the newer
    /// of A and H so the next version orders after both; and H's clock, for
    /// `VaultAuthoring.newVersion(of:heldClock:_:)`. nil when there is no active record (or its state cannot be read).
    /// Unlike `effectiveEntry` it is not withheld for unknown fields: an author may still narrow or disable such an
    /// entry. (Review fix R2) H lends here exactly when it lends to the fill (`heldLendsContent`).
    package func authoringBase(_ id: UUID) -> (base: VaultEntry, heldClock: VaultEntryClock?)? {
        guard let view = try? store.view(id), let active = view.active, let facts = try? heldFacts(id),
            var base = VaultEffectivePolicy.effective(
                active: active.entry, held: view.held?.entry, sibling: view.sibling?.entry,
                narrowing: view.narrowing, heldContent: Self.heldLendsContent(facts, active: active, held: view.held))
        else { return nil }
        if let held = view.held, held.entry.version > base.version { base.version = held.entry.version }
        return (base, view.held?.entry.clock)
    }

    /// Whether the held record's author has no pin any more (`directory.facts(for:) == nil`); nil when nothing is held.
    /// A held rotation whose author was removed stays held and a Mac may still confirm it; the confirm shows this.
    package func heldAuthorRemoved(_ id: UUID) async -> Bool? {
        guard let view = try? store.view(id), let held = view.held else { return nil }
        guard let author = held.entry.authoredBy?.deviceID else { return true }
        if author == selfDeviceID { return false }
        return await directory.facts(for: author) == nil
    }

    /// The local state of one entry, for tests and the V7 viewer.
    package func localView(_ id: UUID) -> VaultLocalView? {
        try? store.view(id)
    }

    package func knownSealingKey(for deviceID: String) -> Data? { sealingKeys[deviceID] }

    // MARK: - Arrivals

    /// Rows S1 to S8, tables R to H, then the writes, the audit and the log line, for each record. `sender` nil is an
    /// identity-free path (row S1). `tombstones` is the node's recorded table, for row S7.
    package func receive(
        _ records: [SealedCredentialRecord], from sender: String?, over link: VaultLink?,
        tombstones: [CredentialTombstone]
    ) async {
        for record in records where record.kind.isVaultEntry {
            await receiveOne(record, from: sender, over: link, tombstones: tombstones)
        }
    }

    private func receiveOne(
        _ record: SealedCredentialRecord, from sender: String?, over link: VaultLink?,
        tombstones: [CredentialTombstone]
    ) async {
        let now = nowMilliseconds()
        let kind = record.kind
        // S1: no authenticated sender.
        guard let sender else {
            await refuse(.unauthenticated, entryID: kind.vaultEntryID, version: nil, sender: nil,
                         authorClass: nil, authorID: nil, quiet: true, now: now)
            return
        }
        // S2: a malformed vault kind is refused here, never passed on as an ordinary kind.
        guard let id = kind.vaultEntryID else {
            await refuse(.malformedKind, entryID: nil, version: nil, sender: sender,
                         authorClass: nil, authorID: nil, quiet: true, now: now)
            return
        }
        // S3 to S6, before the box is opened.
        let senderFacts = await directory.facts(for: sender)
        let advertises = await directory.advertisesVaultEntries(sender, over: link)
        if let refusal = Self.senderRefusal(senderFacts, advertises: advertises) {
            await refuse(refusal, entryID: id, version: nil, sender: sender,
                         authorClass: nil, authorID: nil, quiet: true, now: now)
            return
        }
        // S7: a recorded tombstone suppresses it.
        if let stone = tombstones.first(where: { $0.kind == kind }),
            stone.suppresses(recordUpdatedAt: record.updatedAt)
        {
            log(.debug, line("ignored", id: id, version: nil, sender: sender, reason: VaultIgnoreReason.tombstoned.rawValue))
            return
        }
        // S8: open with this device's key, the kind as AAD.
        guard let plaintext = await open(record.box, record.additionalData) else {
            await refuse(.sealOpenFailed, entryID: id, version: nil, sender: sender,
                         authorClass: nil, authorID: nil, quiet: false, now: now)
            return
        }
        // Table R.
        let arrival: VaultArrival
        switch VaultReplicationRecord.check(record, plaintext: plaintext, nowMS: now) {
        case .success(let checked): arrival = checked
        case .failure(let refusal):
            await refuse(refusal, entryID: id, version: nil, sender: sender,
                         authorClass: nil, authorID: nil, quiet: false, now: now)
            return
        }
        // Table A's author: Self's own facts when Self is the author, else the author's pin.
        let authorID = arrival.entry.authoredBy?.deviceID
        var authorFacts: VaultDeviceFacts?
        if let authorID {
            if authorID == selfDeviceID {
                authorFacts = selfFacts
            } else {
                authorFacts = await directory.facts(for: authorID)
            }
        }
        var view: VaultLocalView
        do {
            view = try store.view(id)
            // (Review fix of 2026-11-14) Whether H came from a trusted Mac: it decides how a copy of a displaced H is
            // tagged. Unknown (an H stored before the marker) reads as not from one.
            if view.held != nil { view.heldFromTrustedMac = try heldFacts(id).trustedMac }
        } catch {
            log(.info, "vault: store failed entry \(Self.short(id))")
            return
        }
        let input = VaultArrivalInput(
            arrival: arrival, sender: senderFacts, senderAdvertisesVaultEntries: advertises,
            author: authorFacts, selfDeviceID: selfDeviceID, local: view)
        var decision = VaultArrivalPolicy.classify(input)
        // (Review fixes 2026-11-13, item 5) A new entry that would add a held item counts against its author's cap.
        if decision.outcome == .hold, decision.change == .newEntry, view.held == nil, let authorID,
            pendingNewEntries(by: authorID) >= Self.maxPendingNewEntriesPerAuthor
        {
            decision = VaultArrivalDecision(
                outcome: .refuse(.tooManyHeld), change: decision.change, authorClass: decision.authorClass,
                verifiedDomain: decision.verifiedDomain)
        }
        await act(on: decision, input: input, sender: sender, now: now)
    }

    /// How many entries hold a new entry (an H with no A) authored by `authorID`. A store that cannot be listed counts
    /// as full (fail closed).
    private func pendingNewEntries(by authorID: String) -> Int {
        guard let ids = try? store.entryIDs() else { return Int.max }
        var count = 0
        for id in ids {
            guard let view = try? store.view(id), view.active == nil, let held = view.held,
                held.entry.authoredBy?.deviceID == authorID
            else { continue }
            count += 1
        }
        return count
    }

    /// Performs W2's effects of `decision` in order (`VaultArrivalPolicy.effects`), then audits, logs and, after an apply,
    /// relays the new A. A refusal is rate limited before it is audited; an ignore writes and audits nothing.
    private func act(
        on decision: VaultArrivalDecision, input: VaultArrivalInput, sender: String, now: Int64
    ) async {
        let entry = input.arrival.entry
        let id = entry.id
        let authorID = entry.authoredBy?.deviceID
        switch decision.outcome {
        case .refuse(let refusal):
            await refuse(refusal, entryID: id, version: entry.version, sender: sender,
                         authorClass: decision.authorClass, authorID: authorID,
                         quiet: Self.quietRefusals.contains(refusal), now: now, label: entry.label)
            return
        case .ignore(let reason):
            log(.debug, line("ignored", id: id, version: entry.version, sender: sender,
                             authorID: authorID, authorClass: decision.authorClass, reason: reason.rawValue))
            return
        case .apply, .hold, .withdraw, .keepConflict:
            break
        }
        let effects = VaultArrivalPolicy.effects(
            of: decision, for: input, keepsRecentlyDeleted: keepsRecentlyDeleted, nowMilliseconds: now)
        var appliedActive: VaultStoredRecord?
        for write in effects.writes {
            do {
                switch write {
                case .putActive(let record):
                    try store.putActive(record)
                    appliedActive = record
                case .removeActive:
                    try store.removeActive(id)
                case .putHeld(let parked):
                    try store.putHeld(parked, for: id)
                case .removeHeld:
                    try store.removeHeld(id)
                case .putConflict(let parked):
                    try store.putConflict(parked, for: id)
                case .removeConflict:
                    try store.removeConflict(id)
                case .putFloor(let floor):
                    try store.putFloor(floor, for: id)
                case .putDeleted(let parked):
                    try keepDeleted(parked, for: id)
                case .putNarrowing(let policy):
                    try store.putNarrowing(policy, atMilliseconds: now)
                case .removeNarrowing:
                    try store.removeNarrowing(id)
                }
            } catch {
                // Nothing is audited for a decision whose writes did not all land. Some may have: the index goes.
                indexChanged(id)
                log(.info, "vault: store failed entry \(Self.short(id))")
                return
            }
        }
        if !effects.writes.isEmpty { indexChanged(id) }
        if let appliedActive { clearWithdrawalStubs(for: appliedActive) }
        // (V3, table P3) Why a hold holds: the log line's `for <reasons>` (L3-3) and, for a rotation, the `held` event's
        // reason (§6.2.6).
        let heldFor = decision.outcome == .hold ? decision.heldFor : []
        for kind in effects.audit {
            // (Review fixes 2026-11-13, item 5) Held, accepted and rotated events share the sender's audit window.
            if Self.windowedOutcomeKinds.contains(kind),
                !(await admitOutcomeAudit(kind: kind, sender: sender, now: now))
            {
                continue
            }
            var version = entry.version
            var author = authorID
            if kind == .conflict, let loser = decision.conflictLoser {
                version = loser.entry.version
                author = loser.entry.authoredBy?.deviceID
            } else if kind == .heldSuperseded, let held = input.local.held {
                version = held.entry.version
                author = held.entry.authoredBy?.deviceID
            }
            await audit(VaultAuditDraft(
                kind: kind, entryID: id, entryVersion: version, label: entry.label,
                peerDeviceID: sender, authorDeviceID: author,
                reason: kind == .held && heldFor.contains(.rotation) ? VaultHeldReason.rotation.rawValue : nil,
                fields: kind == .conflict || kind == .heldSuperseded || effects.fields.isEmpty
                    ? nil : effects.fields))
        }
        var change = decision.change
        if case .withdraw = decision.outcome { change = .withdrawal }
        if case .keepConflict = decision.outcome { change = nil }
        log(.info, line(effects.verb, id: id, version: entry.version, sender: sender, authorID: authorID,
                        authorClass: decision.authorClass, change: change, fields: effects.fields,
                        heldFor: heldFor))
        if let appliedActive {
            await forward(appliedActive, excluding: sender)
        }
    }

    // MARK: - Manifests and needs

    /// A client's manifest arrived at this host (§6.1.2): learn its key, push every entry it may receive whose
    /// descriptor is absent or differs from ours, re-send withdrawal stubs for entries it still lists, and ask it for
    /// every vault kind whose descriptor differs from ours (not below a floor, not tombstoned). The need always goes
    /// when the client holds vault entries, even with no kind in it, because it is how the client learns this
    /// device's sealing key for its own forwards.
    package func peerManifest(
        descriptors: [CredentialRecordDescriptor], sealingKey: Data?, from deviceID: String,
        tombstones: [CredentialTombstone]
    ) async {
        if let sealingKey { sealingKeys[deviceID] = sealingKey }
        guard await directory.advertisesVaultEntries(deviceID, over: .client),
            let facts = await directory.facts(for: deviceID), !facts.isGuest
        else { return }
        let now = nowMilliseconds()
        var theirs: [UUID: CredentialRecordDescriptor] = [:]
        for descriptor in descriptors {
            guard let id = descriptor.kind.vaultEntryID else { continue }
            theirs[id] = descriptor
        }
        var ours: [UUID: CredentialRecordDescriptor] = [:]
        for descriptor in self.descriptors() {
            if let id = descriptor.kind.vaultEntryID { ours[id] = descriptor }
        }
        // (Review fixes 2026-11-13, item 12) A stub for an entry the device no longer lists has done its work.
        if let stubbed = try? store.withdrawalEntryIDs(device: deviceID) {
            for id in stubbed where theirs[id] == nil {
                try? store.removeWithdrawal(id, device: deviceID)
            }
        }
        var outgoing: [SealedCredentialRecord] = []
        for (id, our) in ours.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            if let their = theirs[id], !Self.differs(their, our) { continue }
            if let sealed = await sealedActive(id, to: deviceID, facts: facts, link: .client) {
                outgoing.append(sealed)
            }
        }
        var asks: [CredentialKind] = []
        for (id, their) in theirs.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            if let stub = withdrawalStub(id, device: deviceID, now: now),
                let sealed = sealStub(stub, to: deviceID)
            {
                outgoing.append(sealed)
                continue
            }
            if let our = ours[id], !Self.differs(their, our) { continue }
            let kind = CredentialKind.vaultEntry(id)
            if let stone = tombstones.first(where: { $0.kind == kind }),
                stone.suppresses(recordUpdatedAt: their.updatedAt)
            {
                continue
            }
            if let floor = (try? store.view(id))?.floor {
                // The full order when the descriptor carries one (item 4), else the milliseconds alone.
                if let theirOrder = Self.order(of: their) {
                    if theirOrder <= floor.order { continue }
                } else if let theirMS = VaultReplicationRecord.milliseconds(their.updatedAt),
                    theirMS <= floor.order.clock.ms
                {
                    continue
                }
            }
            asks.append(kind)
        }
        if !outgoing.isEmpty {
            await transport.push(SealedCredentialEnvelope(records: outgoing), to: deviceID)
        }
        await transport.sendNeed(WireCredentialNeed(kinds: asks, sealingPublicKey: sealingPublicKey), to: deviceID)
    }

    /// A host's need arrived at this client (§6.1.2): learn its key and answer with each asked entry it may receive
    /// (and the withdrawal stub for an entry it was removed from). The node sends the answer as `credentialProvision`.
    package func peerNeed(
        _ kinds: [CredentialKind], sealingKey: Data, from deviceID: String
    ) async -> [SealedCredentialRecord] {
        sealingKeys[deviceID] = sealingKey
        guard let facts = await directory.facts(for: deviceID), !facts.isGuest else { return [] }
        let now = nowMilliseconds()
        var records: [SealedCredentialRecord] = []
        for kind in kinds {
            guard let id = kind.vaultEntryID else { continue }
            if let sealed = await sealedActive(id, to: deviceID, facts: facts, link: nil) {
                records.append(sealed)
            } else if let stub = withdrawalStub(id, device: deviceID, now: now),
                let sealed = sealStub(stub, to: deviceID)
            {
                records.append(sealed)
            }
        }
        return records
    }

    // MARK: - Tombstones (table T)

    /// Rows T2 to T5 for every vault tombstone in `tombstones`; returns those the node records. `sender` nil is a path
    /// with no authenticated sender and is refused; a local deletion goes through `deleteLocally`.
    package func receiveTombstones(
        _ tombstones: [CredentialTombstone], from sender: String?, over link: VaultLink?
    ) async -> [CredentialTombstone] {
        let now = nowMilliseconds()
        var honoured: [CredentialTombstone] = []
        for stone in tombstones where stone.kind.isVaultEntry {
            // T2: malformed.
            guard let id = stone.kind.vaultEntryID else {
                await refuseDeletion(.malformedKind, entryID: nil, sender: sender, quiet: true, now: now)
                continue
            }
            // T2a: far future, or a date that does not convert.
            guard VaultArrivalPolicy.tombstoneDateWithinBounds(stone.deletedAt, nowMS: now) else {
                await refuseDeletion(.clockOutOfBounds, entryID: id, sender: sender, quiet: false, now: now)
                continue
            }
            guard let sender else {
                await refuseDeletion(.unauthenticated, entryID: id, sender: nil, quiet: true, now: now)
                continue
            }
            // T3 to T5 (W2's overload runs T2 and T2a again, harmlessly, in their place).
            let facts = await directory.facts(for: sender)
            let advertises = await directory.advertisesVaultEntries(sender, over: link)
            switch VaultArrivalPolicy.classifyTombstone(
                kind: stone.kind, deletedAt: stone.deletedAt, nowMS: now, sender: facts,
                senderAdvertisesVaultEntries: advertises)
            {
            case .honour:
                honoured.append(stone)
            case .refuse(let refusal):
                await refuseDeletion(
                    refusal, entryID: id, sender: sender, quiet: refusal != .clockOutOfBounds, now: now)
            }
        }
        return honoured
    }

    /// Row T6, for tombstones the node has just recorded (fresh): A, H and the conflict item go, a Mac keeping A and H
    /// as recently-deleted copies first. `sender` nil is this device's own deletion (row T1).
    ///
    /// (Review fixes 2026-11-13, item 11) A deletion is audited only once every removal has landed: a copy that could
    /// not be kept, or an item that could not be read or removed, leaves the deletion pending, logged
    /// `vault: deletion pending entry <id8> reason storeFailed`, and it is retried at every purge and at the next
    /// deletion until it lands.
    package func applyDeletions(_ fresh: [CredentialTombstone], from sender: String?) async {
        for stone in fresh {
            guard let id = stone.kind.vaultEntryID else { continue }
            if pendingDeletions[id] == nil {
                pendingDeletions[id] = PendingDeletion(sender: sender)
            }
            await performDeletion(id)
        }
        await retryPendingDeletions()
    }

    /// (Review fixes 2026-11-13, item 11) At start, the node's recorded tombstones: an entry whose A or H is still
    /// here although a recorded tombstone covers it (a removal that failed before the process ended) is deleted again.
    /// A record newer than the tombstone (an edit after the deletion) is left alone.
    package func reconcileDeletions(_ tombstones: [CredentialTombstone]) async {
        for stone in tombstones where stone.kind.isVaultEntry {
            guard let id = stone.kind.vaultEntryID, pendingDeletions[id] == nil,
                let view = try? store.view(id)
            else { continue }
            let present = [view.active, view.held].compactMap { $0 }
            guard !present.isEmpty,
                present.allSatisfy({
                    stone.suppresses(recordUpdatedAt: VaultReplicationRecord.date(milliseconds: $0.entry.clock.ms))
                })
            else { continue }
            pendingDeletions[id] = PendingDeletion(sender: nil)
            await performDeletion(id)
        }
    }

    /// The deletions still pending, for tests.
    package var pendingDeletionIDs: [UUID] { pendingDeletions.keys.sorted { $0.uuidString < $1.uuidString } }

    private func retryPendingDeletions() async {
        for id in pendingDeletions.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            await performDeletion(id)
        }
    }

    /// Row T6 for one pending deletion. Removes what is still there, keeping copies first on a Mac; audits and forgets
    /// the deletion once every step has landed.
    private func performDeletion(_ id: UUID) async {
        guard var pending = pendingDeletions[id] else { return }
        let now = nowMilliseconds()
        let keptBy = pending.sender ?? selfDeviceID
        do {
            let view = try store.view(id)
            if let newest = Self.newest(view) {
                if pending.label == nil { pending.label = newest.entry.label }
                if pending.version == nil || newest.entry.version > (pending.version ?? 0) {
                    pending.version = newest.entry.version
                }
                if pending.order.map({ $0 < newest.order }) ?? true { pending.order = newest.order }
                pendingDeletions[id] = pending
            }
            if let active = view.active {
                if keepsRecentlyDeleted { try keepRecentlyDeleted(active, from: keptBy, now: now) }
                try store.removeActive(id)
            }
            if let held = view.held {
                if keepsRecentlyDeleted {
                    // A held record from a trusted Mac is kept as an ordinary copy (review fix of 2026-11-14).
                    let fromTrustedMac = try heldFacts(id).trustedMac
                    try keepRecentlyDeleted(held, from: keptBy, now: now, fromHeld: !fromTrustedMac)
                }
                try store.removeHeld(id)
            }
            try store.removeConflict(id)
            if view.narrowing != nil { try store.removeNarrowing(id) }
            if let order = pending.order {
                try store.putFloor(VaultFloor(order: order, reason: .deleted, atMilliseconds: now), for: id)
            }
        } catch {
            indexChanged(id)
            log(.info, "vault: deletion pending entry \(Self.short(id)) reason storeFailed")
            return
        }
        indexChanged(id)
        pendingDeletions[id] = nil
        await audit(VaultAuditDraft(
            kind: .deleted, entryID: id, entryVersion: pending.version, label: pending.label,
            peerDeviceID: keptBy))
        if let sender = pending.sender {
            log(.info, "vault: deleted entry \(Self.short(id)) by tombstone from \(sender.prefix(8))")
        } else {
            log(.info, "vault: deleted entry \(Self.short(id)) locally")
        }
    }

    // MARK: - Local actions (table L; no production caller in V2, V2-D4)

    /// A record this device authored (`VaultAuthoring`): applied as A at once, the held record removed when it is not
    /// newer, audited with `kind` (`confirmed` for a Mac's confirm re-sign), and forwarded to every holder that may
    /// receive it. Throws when the entry does not validate or encode.
    ///
    /// (V3, rule A) Throws `VaultCommitRefusal.heldContent`, writing nothing, logging
    /// `vault: not committed entry <id8> reason heldContent` (L3-16), when a record is held here for a rotation and the
    /// authored version carries its secret, username, TOTP or lineage where that differs from A's: a new version must
    /// start from A's content (`authoringBase`), so a narrowing or a "Disable now" never re-signs a rotation the user was
    /// not shown as this device's. The one exception is a Mac's confirm (`kind == .confirmed`, built by
    /// `VaultAuthoring.confirmed`); on a device that is not a Mac it is no exception (owner decision u: a rotation held
    /// under decision t waits for a Mac, whose confirmed version then applies here by itself).
    ///
    /// (Review fixes 2026-11-14) Rule A decides from `heldLendsContent` (R2), so a held record whose hold reason went
    /// stale under a newer A is protected too, and it also refuses a version carrying H's `history` where that differs
    /// from A's. A commit with `kind == .confirmed` must carry exactly the current H's content (secret, username, TOTP,
    /// lineage and history), on every device: a confirm of another record (an older H that was replaced, a kept copy, or
    /// anything else passed as confirmed) is refused `heldContent`. `confirmHeldRotation(_:expecting:)` is the
    /// documented way to confirm a held rotation; it builds the confirm and checks the order in one actor turn.
    ///
    /// (Review fix R1) On a Mac, an H this version removes is kept as a recently-deleted copy first when its content is
    /// neither A's nor this version's (`keepsDisplacedHeld`), and every removal of H other than a confirm's is audited
    /// `heldSuperseded`, as an arrival that catches up with H is.
    package func commitAuthored(_ entry: VaultEntry, audit kind: VaultAuditKind? = nil) async throws {
        let commit = try writeAuthored(entry, kind: kind)
        await finishAuthored(commit)
    }

    /// What `writeAuthored` committed, for `finishAuthored`.
    private struct AuthoredCommit {
        let record: VaultStoredRecord
        let auditKind: VaultAuditKind
        let fields: [String]
        /// The held record this commit removed, other than by confirming it: audited `heldSuperseded`.
        let superseded: VaultStoredRecord?
    }

    /// `commitAuthored`'s checks and writes, with no suspension point, so a caller that read the local state in the same
    /// actor turn (`confirmHeldRotation`) commits against exactly what it read.
    private func writeAuthored(_ entry: VaultEntry, kind: VaultAuditKind?) throws -> AuthoredCommit {
        try VaultEntryCodec.validate(entry)
        let bytes = try VaultEntryCodec.encodeCanonical(entry)
        let record = VaultStoredRecord(entry: entry, canonicalBytes: bytes)
        let id = entry.id
        let view = try store.view(id)
        let facts = try heldFacts(id)
        // A confirm names the current H: it carries exactly H's content.
        let confirmsHeld = kind == VaultAuditKind.confirmed
            && view.held.map { Self.carriesAllContent(entry, of: $0.entry) } == true
        if kind == VaultAuditKind.confirmed && !confirmsHeld {
            log(.info, "vault: not committed entry \(Self.short(id)) reason heldContent")
            throw VaultCommitRefusal.heldContent
        }
        if let active = view.active, let held = view.held,
            !Self.heldLendsContent(facts, active: active, held: held),
            !(confirmsHeld && selfFacts.authorClass == .memberMac),
            Self.carriesHeldContent(entry, held: held.entry, active: active.entry)
        {
            log(.info, "vault: not committed entry \(Self.short(id)) reason heldContent")
            throw VaultCommitRefusal.heldContent
        }
        // Whatever lands below (or fails half-way), the index goes (rule M).
        defer { indexChanged(id) }
        let now = nowMilliseconds()
        if keepsRecentlyDeleted, let old = view.active, VaultArrivalPolicy.rotates(old.entry, to: entry) {
            try keepRecentlyDeleted(old, from: selfDeviceID, now: now)
        }
        var removedHeld: VaultStoredRecord?
        if let held = view.held, held.order <= record.order {
            // (Review fix R1) Copies first: a held rotation this version displaces is kept on a Mac.
            if keepsDisplacedHeld(held, active: view.active, next: entry) {
                // A held record from a trusted Mac is kept as an ordinary copy, not a held-derived one (`facts` is
                // H's, read above; review fix of 2026-11-14).
                try keepRecentlyDeleted(
                    held, from: held.entry.authoredBy?.deviceID ?? "", now: now, fromHeld: !facts.trustedMac)
            }
            removedHeld = held
        }
        try store.putActive(record)
        if removedHeld != nil { try store.removeHeld(id) }
        // (Review fixes 2026-11-13, item 2) The user authored this version on this device: the kept narrowing is
        // superseded by their choice.
        if view.narrowing != nil { try store.removeNarrowing(id) }
        clearWithdrawalStubs(for: record)
        let auditKind: VaultAuditKind
        var fields: [String] = []
        if let kind {
            auditKind = kind
        } else if let old = view.active {
            let diff = VaultPolicyDiff.compare(from: old.entry, to: entry)
            fields = Self.fields(diff)
            auditKind = !diff.widened.isEmpty ? .accepted
                : !diff.narrowed.isEmpty ? .narrowed : diff.rotated ? .rotated : .accepted
        } else {
            auditKind = .accepted
        }
        return AuthoredCommit(
            record: record, auditKind: auditKind, fields: fields,
            superseded: confirmsHeld ? nil : removedHeld)
    }

    /// `commitAuthored`'s audit, log line and forward, after `writeAuthored`.
    private func finishAuthored(_ commit: AuthoredCommit) async {
        let entry = commit.record.entry
        let id = entry.id
        await audit(VaultAuditDraft(
            kind: commit.auditKind, entryID: id, entryVersion: entry.version, label: entry.label,
            peerDeviceID: selfDeviceID, authorDeviceID: selfDeviceID,
            fields: commit.fields.isEmpty ? nil : commit.fields))
        if let held = commit.superseded {
            await audit(VaultAuditDraft(
                kind: .heldSuperseded, entryID: id, entryVersion: held.entry.version, label: entry.label,
                peerDeviceID: selfDeviceID, authorDeviceID: held.entry.authoredBy?.deviceID))
        }
        log(.info, "vault: authored entry \(Self.short(id)) v\(entry.version) audit \(commit.auditKind.rawValue)")
        await forward(commit.record, excluding: nil)
    }

    /// (Review fixes 2026-11-14) Table L, a Mac's confirm of the held record, the documented way to confirm a held
    /// rotation: in one actor turn it reads H, checks that H is still the record at `order` (the one the person was
    /// shown), re-signs it with this device's identity through `VaultAuthoring.confirmed` (version `max(A, H) + 1`,
    /// `delivery` the meet of A's and H's unless `confirmingDelivery`), and commits it as `commitAuthored(_:audit:
    /// .confirmed)` does, so it applies here and is forwarded as this Mac's version, which every receiver applies (table
    /// P3). Returns the committed version.
    ///
    /// Decided from this device's own facts, never the caller's: only a Mac (`selfFacts.authorClass == .memberMac`)
    /// confirms this way; any other device throws `VaultConfirmRefusal.needsMac` (a guest `.guest`), logged `vault: not
    /// confirmed entry <id8> reason needsMac` and audited `refused` as `confirmHeld` refuses (owner decision u). Throws
    /// `VaultConfirmRefusal.nothingHeld` when nothing is held, `VaultAuthoringError.heldChanged` (logged `... reason
    /// heldChanged`) when the held record is no longer at `order`, `VaultConfirmRefusal.noAuthoring` when this
    /// replicator was built without `authoring`, and a store or signing failure as it comes.
    ///
    /// What the caller (V4's `vault confirm`, V7's confirm sheet) must have shown the person, at `order`, before calling
    /// this: the held version's summary (what changes against A: the secret is replaced, the username and the TOTP when
    /// they change, and the policy fields it widens or narrows; never the secret itself unless the person asks to reveal
    /// it), its author, and, when `heldAuthorRemoved(_:)` is true, that its author has been removed from the mesh.
    @discardableResult
    package func confirmHeldRotation(
        _ id: UUID, expecting order: VaultOrder, confirmingDelivery: Bool = false
    ) async throws -> VaultEntry {
        let view = try store.view(id)
        guard let held = view.held else { throw VaultConfirmRefusal.nothingHeld }
        guard held.order == order else {
            log(.info, "vault: not confirmed entry \(Self.short(id)) reason heldChanged")
            throw VaultAuthoringError.heldChanged
        }
        guard !selfFacts.isGuest, selfFacts.authorClass == .memberMac else {
            let reason = selfFacts.isGuest ? "guest" : "needsMac"
            log(.info, "vault: not confirmed entry \(Self.short(id)) reason \(reason)")
            await audit(VaultAuditDraft(
                kind: .refused, entryID: id, entryVersion: held.entry.version, label: held.entry.label,
                peerDeviceID: selfDeviceID, authorDeviceID: held.entry.authoredBy?.deviceID, reason: reason))
            throw selfFacts.isGuest ? VaultConfirmRefusal.guest : VaultConfirmRefusal.needsMac
        }
        guard let authoring else { throw VaultConfirmRefusal.noAuthoring }
        // No suspension point from the read above to the writes: the confirm is of exactly the H read.
        let confirmed = try authoring.confirmed(
            active: view.active?.entry, held: held.entry, expecting: order, confirmingDelivery: confirmingDelivery)
        let commit = try writeAuthored(confirmed, kind: .confirmed)
        await finishAuthored(commit)
        return confirmed
    }

    /// The author's withdrawal of `device` (§3.3, table D note): `newVersion` (delivery without the device) is committed
    /// and forwarded as usual, and `stub` (the same order, signed under the withdrawal domain) is kept for 30 days and
    /// sent to the removed device now and whenever it returns still listing the entry.
    package func commitWithdrawal(newVersion: VaultEntry, stub: VaultEntry, removing device: String) async throws {
        try await commitAuthored(newVersion)
        let bytes = try VaultEntryCodec.encodeCanonical(stub)
        let now = nowMilliseconds()
        let parked = VaultParkedRecord(
            canonicalBytes: bytes, fromDeviceID: selfDeviceID, atMilliseconds: now,
            expiresAtMilliseconds: now + VaultLocalStore.retentionMilliseconds, fields: [])
        try store.writeItem(VaultLocalStateKey.withdrawal(stub.id, device: device), try ProtocolJSON.encode(parked))
        let record = VaultStoredRecord(entry: stub, canonicalBytes: bytes)
        if await directory.advertisesVaultEntries(device, over: nil), let sealed = sealStub(record, to: device) {
            await transport.push(SealedCredentialEnvelope(records: [sealed]), to: device)
        }
    }

    /// Table L3 (§6.2.3, extending table L): a local confirm of the held record, decided from this device's own facts
    /// (`selfFacts`, set at construction), never from the caller. H held for a new entry or a widening only becomes A
    /// byte for byte, on a Mac and on a member daemon alike (a local confirm; nothing is re-signed or forwarded as a new
    /// version). H held for a rotation is refused: on a daemon, log `vault: not confirmed entry <id8> reason needsMac`
    /// (owner decision u: the rotation applies when a Mac's re-signed version arrives); on a Mac,
    /// `... reason useAuthoring` (a Mac's confirm of a rotation is re-signed through
    /// `VaultAuthoring.confirmed(active:held:expecting:confirmingDelivery:)` and `commitAuthored`, so every receiver
    /// applies it as a trusted Mac's). Both are L3-2 and audited `refused` with that reason; a guest is refused too.
    /// false when there is no held record, and (review fixes 2026-11-13, item 6) when the held record's order is not
    /// `order`, the one the user was shown: a newer held record that replaced it between display and confirm is not
    /// confirmed in its place (log `vault: not confirmed entry <id8> reason heldChanged`).
    ///
    /// (Review fix R2, 2026-11-14) "Held for a new entry or a widening" is judged against the A in force now
    /// (`heldLendsContent`): a held widening whose content rotates against the current A, by an author that was not a
    /// trusted Mac (or an item V2 wrote, with no reasons), is refused as a rotation is. A Mac confirms a held rotation
    /// with `confirmHeldRotation(_:expecting:)`.
    @discardableResult
    package func confirmHeld(_ id: UUID, expecting order: VaultOrder) async -> Bool {
        guard let view = try? store.view(id), let held = view.held, let facts = try? heldFacts(id)
        else { return false }
        guard held.order == order else {
            log(.info, "vault: not confirmed entry \(Self.short(id)) reason heldChanged")
            return false
        }
        if let refusal = confirmRefusal(lends: Self.heldLendsContent(facts, active: view.active, held: held)) {
            log(.info, "vault: not confirmed entry \(Self.short(id)) reason \(refusal)")
            await audit(VaultAuditDraft(
                kind: .refused, entryID: id, entryVersion: held.entry.version, label: held.entry.label,
                peerDeviceID: selfDeviceID, authorDeviceID: held.entry.authoredBy?.deviceID, reason: refusal))
            return false
        }
        defer { indexChanged(id) }
        do {
            if keepsRecentlyDeleted, let old = view.active, VaultArrivalPolicy.rotates(old.entry, to: held.entry) {
                try keepRecentlyDeleted(old, from: selfDeviceID, now: nowMilliseconds())
            }
            try store.putActive(held)
            try store.removeHeld(id)
            // The user confirmed on this device: the kept narrowing is superseded by their choice (item 2).
            if view.narrowing != nil { try store.removeNarrowing(id) }
        } catch {
            log(.info, "vault: store failed entry \(Self.short(id))")
            return false
        }
        clearWithdrawalStubs(for: held)
        await audit(VaultAuditDraft(
            kind: .confirmed, entryID: id, entryVersion: held.entry.version, label: held.entry.label,
            peerDeviceID: selfDeviceID, authorDeviceID: held.entry.authoredBy?.deviceID))
        log(.info, "vault: confirmed entry \(Self.short(id)) v\(held.entry.version)")
        return true
    }

    /// Table L, dismiss: H goes, and its order is remembered (Dm) so a holder's resend is not held again (H3).
    /// (Review fixes 2026-11-13, item 2) While A exists, H's policy is folded into the kept narrowing first: a field H
    /// narrowed was in force from its arrival (the meet), and dismissing the version's widening does not undo it.
    /// (Review fix R1, 2026-11-14) On a Mac, a dismissed H whose content is not A's is kept first as a recently-deleted
    /// copy (`keepsDisplacedHeld`), audited by the `dismissed` event; it is shown only to a person on this device.
    @discardableResult
    package func dismissHeld(_ id: UUID) async -> Bool {
        guard let view = try? store.view(id), let held = view.held else { return false }
        defer { indexChanged(id) }
        let now = nowMilliseconds()
        do {
            if let active = view.active, keepsDisplacedHeld(held, active: active, next: active.entry) {
                // A held record from a trusted Mac is kept as an ordinary copy (review fix of 2026-11-14).
                let fromTrustedMac = try heldFacts(id).trustedMac
                try keepRecentlyDeleted(
                    held, from: held.entry.authoredBy?.deviceID ?? "", now: now, fromHeld: !fromTrustedMac)
            }
            if let active = view.active, !VaultPolicyDiff.compare(from: active.entry, to: held.entry).narrowed.isEmpty {
                try store.putNarrowing(
                    VaultEffectivePolicy.foldNarrowing(
                        view.narrowing, VaultEffectivePolicy.heldPolicy(held.entry, under: active.entry)),
                    atMilliseconds: now)
            }
            try store.removeHeld(id)
            try store.putDismissed(VaultFloor(order: held.order, reason: .dismissed, atMilliseconds: now), for: id)
        } catch {
            log(.info, "vault: store failed entry \(Self.short(id))")
            return false
        }
        await audit(VaultAuditDraft(
            kind: .dismissed, entryID: id, entryVersion: held.entry.version, label: held.entry.label,
            peerDeviceID: selfDeviceID, authorDeviceID: held.entry.authoredBy?.deviceID))
        log(.info, "vault: dismissed entry \(Self.short(id)) v\(held.entry.version)")
        return true
    }

    // MARK: - Sending

    /// Relays a new A to every device in its delivery (and, while H is held, in H's) that may receive it, except the
    /// sender. Never a held record (§6.1.1 item 10), and never a record whose author this device no longer pins (V2-D7).
    private func forward(_ record: VaultStoredRecord, excluding sender: String?) async {
        let id = record.entry.id
        guard await authorStillPinned(record.entry) else {
            log(.info, "vault: not relayed entry \(Self.short(id)) reason authorUnknown")
            return
        }
        let view = try? store.view(id)
        for delivery in record.entry.delivery {
            let device = delivery.deviceID
            guard device != selfDeviceID, device != sender else { continue }
            guard let sealed = await sealedRecord(record, view: view, to: device, link: nil) else { continue }
            await transport.push(SealedCredentialEnvelope(records: [sealed]), to: device)
        }
    }

    /// A sealed to `device` when table D and the relay rule allow it; nil otherwise.
    private func sealedActive(
        _ id: UUID, to device: String, facts: VaultDeviceFacts, link: VaultLink?
    ) async -> SealedCredentialRecord? {
        guard let view = try? store.view(id), let active = view.active else { return nil }
        guard await authorStillPinned(active.entry) else { return nil }
        return await sealedRecord(active, view: view, to: device, link: link)
    }

    private func sealedRecord(
        _ record: VaultStoredRecord, view: VaultLocalView?, to device: String, link: VaultLink?
    ) async -> SealedCredentialRecord? {
        // A recipient with no pin is not sealed to (table D note).
        guard let facts = await directory.facts(for: device) else { return nil }
        let advertises = await directory.advertisesVaultEntries(device, over: link)
        if VaultAdmission.mayDeliver(
            record.entry, to: facts, selfDeviceID: selfDeviceID, recipientAdvertisesVaultEntries: advertises) != nil
        {
            return nil
        }
        // The recipient must be in the effective delivery (the meet row): in H's delivery while H is held, and in the
        // sibling's and the kept narrowing's (review fixes 2026-11-13, item 2), so a narrowed delivery holds for relays.
        let others = [view?.held?.entry, view?.sibling?.entry, view?.narrowing].compactMap { $0 }
        for other in others where !other.delivery.contains(where: { $0.deviceID == device }) { return nil }
        guard let key = sealingKeys[device] else {
            log(.info, "vault: not sealed entry \(Self.short(record.entry.id)) to \(device.prefix(8)) reason noSealingKey")
            return nil
        }
        return try? VaultReplicationRecord.seal(canonicalBytes: record.canonicalBytes, of: record.entry, to: key)
    }

    private func authorStillPinned(_ entry: VaultEntry) async -> Bool {
        guard let author = entry.authoredBy?.deviceID else { return false }
        if author == selfDeviceID { return true }
        return await directory.facts(for: author) != nil
    }

    private func withdrawalStub(_ id: UUID, device: String, now: Int64) -> VaultStoredRecord? {
        let key = VaultLocalStateKey.withdrawal(id, device: device)
        guard let data = try? store.readItem(key),
            let parked = try? ProtocolJSON.decode(VaultParkedRecord.self, from: data)
        else { return nil }
        if let expires = parked.expiresAtMilliseconds, expires <= now {
            // After 30 days the stub is no longer sent, and goes (item 12; the purge removes the rest).
            try? store.removeWithdrawal(id, device: device)
            return nil
        }
        guard let entry = try? VaultEntryCodec.decode(parked.canonicalBytes) else { return nil }
        return VaultStoredRecord(entry: entry, canonicalBytes: parked.canonicalBytes)
    }

    private func sealStub(_ stub: VaultStoredRecord, to device: String) -> SealedCredentialRecord? {
        guard let key = sealingKeys[device] else {
            log(.info, "vault: not sealed entry \(Self.short(stub.entry.id)) to \(device.prefix(8)) reason noSealingKey")
            return nil
        }
        return try? VaultReplicationRecord.seal(canonicalBytes: stub.canonicalBytes, of: stub.entry, to: key)
    }

    // MARK: - Local state helpers

    /// Keeps a recently-deleted copy (V2-D10). Throws when the store fails, so the caller removes or replaces nothing
    /// whose copy did not land (review fixes 2026-11-13, item 11); a full set of copies is logged and not an error.
    /// (Review fix of 2026-11-14) `fromHeld` is true for a displaced HELD record (every caller that keeps H) and false
    /// for an active record: held-derived copies are capped at two per entry and are the only ones ever evicted
    /// (`VaultLocalStore.putDeleted`).
    private func keepRecentlyDeleted(
        _ record: VaultStoredRecord, from sender: String, now: Int64, fromHeld: Bool = false
    ) throws(VaultLocalStateError) {
        let parked = VaultParkedRecord(
            canonicalBytes: record.canonicalBytes, fromDeviceID: sender, atMilliseconds: now,
            expiresAtMilliseconds: VaultArrivalPolicy.expiresAt(now), fields: [],
            fromHeld: fromHeld ? true : nil)
        try keepDeleted(parked, for: record.entry.id)
    }

    /// Stores one copy and logs what it cost: a refusal (every slot taken by copies a person needs) and an eviction of
    /// held-derived copies, each once, by the entry's shortened id and a count, never content.
    private func keepDeleted(_ parked: VaultParkedRecord, for id: UUID) throws(VaultLocalStateError) {
        let result = try store.keepDeleted(parked, for: id)
        if !result.kept {
            log(.info, "vault: not kept entry \(Self.short(id)) reason deletedFull")
        } else if result.evicted > 0 {
            log(.info, "vault: evicted entry \(Self.short(id)) copies \(result.evicted) reason heldCopyCap")
        }
        // (Review fix of 2026-11-14) The copy is kept; an old held-derived copy that could not be removed stays and
        // the next keep tries again. Once per keep, no content and no store error text.
        if result.kept, result.evictionsFailed > 0 {
            log(.info, "vault: eviction failed entry \(Self.short(id)) reason heldCopyCap")
        }
    }

    /// (Review fixes 2026-11-13, item 12) A device that `record` (now A) delivers to again needs no withdrawal stub.
    private func clearWithdrawalStubs(for record: VaultStoredRecord) {
        let id = record.entry.id
        for delivery in record.entry.delivery {
            let key = VaultLocalStateKey.withdrawal(id, device: delivery.deviceID)
            guard (try? store.readItem(key)) != nil else { continue }
            try? store.removeWithdrawal(id, device: delivery.deviceID)
        }
    }

    // MARK: - Refusals and their rate limit

    /// Refusals audited at most once per sender and reason per hour (S2 to S6, T2 to T4, no pin).
    private static let quietRefusals: Set<VaultArrivalRefusal> = [
        .unauthenticated, .malformedKind, .senderUnknown, .senderGuest, .senderMayNotHold, .senderMayNotAuthor,
        .senderNoCapability,
    ]

    private func refuse(
        _ refusal: VaultArrivalRefusal, entryID: UUID?, version: UInt64?, sender: String?,
        authorClass: VaultAuthorClass?, authorID: String?, quiet: Bool, now: Int64, label: String? = nil
    ) async {
        log(.info, line("refused", id: entryID, version: version, sender: sender,
                        authorID: authorID, authorClass: authorClass, reason: refusal.rawValue))
        guard await admitRefusalAudit(reason: refusal.rawValue, entryID: entryID, sender: sender, quiet: quiet, now: now)
        else { return }
        await audit(VaultAuditDraft(
            kind: .refused, entryID: entryID, entryVersion: version, label: label, peerDeviceID: sender,
            authorDeviceID: authorID, reason: refusal.rawValue))
    }

    private func refuseDeletion(
        _ refusal: VaultArrivalRefusal, entryID: UUID?, sender: String?, quiet: Bool, now: Int64
    ) async {
        let id8 = entryID.map(Self.short) ?? "-"
        log(.info, "vault: deletion refused entry \(id8) from \(Self.short(sender)) reason \(refusal.rawValue)")
        guard await admitRefusalAudit(reason: refusal.rawValue, entryID: entryID, sender: sender, quiet: quiet, now: now)
        else { return }
        await audit(VaultAuditDraft(
            kind: .deletionRefused, entryID: entryID, peerDeviceID: sender, reason: refusal.rawValue))
    }

    /// Whether a refusal is audited (it is always logged): quiet ones once per sender and reason per hour; the rest
    /// once per sender, entry and reason per 10 minutes, and at most `refusalsPerSenderWindow` per sender per 10
    /// minutes, the excess counted and reported as one `rateLimited` refusal when the window closes.
    private func admitRefusalAudit(
        reason: String, entryID: UUID?, sender: String?, quiet: Bool, now: Int64
    ) async -> Bool {
        let senderKey = sender ?? ""
        if quiet {
            let key = senderKey + "|" + reason
            if let last = lastQuietRefusal[key], now - last < Self.quietRefusalWindowMS { return false }
            lastQuietRefusal[key] = now
            return true
        }
        let key = senderKey + "|" + (entryID?.uuidString.lowercased() ?? "-") + "|" + reason
        if let last = lastAuditedRefusal[key], now - last < Self.refusalRepeatWindowMS { return false }
        await flushSenderWindows(now: now)
        var window = senderWindows[senderKey] ?? SenderWindow(startMS: now, count: 0, suppressed: 0)
        if window.count >= Self.refusalsPerSenderWindow {
            window.suppressed += 1
            senderWindows[senderKey] = window
            return false
        }
        window.count += 1
        senderWindows[senderKey] = window
        lastAuditedRefusal[key] = now
        return true
    }

    /// (Review fixes 2026-11-13, item 5) Whether a `held`, `accepted` or `rotated` event from `sender` is audited: at most
    /// `outcomeEventsPerSenderWindow` per sender per window; the excess is counted by kind into the window's summary.
    /// The state change itself and its log line happen either way.
    private func admitOutcomeAudit(kind: VaultAuditKind, sender: String, now: Int64) async -> Bool {
        await flushSenderWindows(now: now)
        var window = senderWindows[sender] ?? SenderWindow(startMS: now, count: 0, suppressed: 0)
        if window.outcomeCount >= Self.outcomeEventsPerSenderWindow {
            window.outcomeSuppressed[kind.rawValue, default: 0] += 1
            senderWindows[sender] = window
            return false
        }
        window.outcomeCount += 1
        senderWindows[sender] = window
        return true
    }

    /// Closes every sender window older than 10 minutes, auditing one `refused` event with reason `rateLimited` where
    /// anything was suppressed in it: `fields` `["suppressed=<n>"]`, `n` the total suppressed, plus `"<kind>=<n>"` for
    /// each outcome kind suppressed (`held`, `accepted`, `rotated`; review fixes 2026-11-13, item 5).
    private func flushSenderWindows(now: Int64) async {
        for (sender, window) in senderWindows where now - window.startMS >= Self.refusalRepeatWindowMS {
            senderWindows[sender] = nil
            let outcomes = window.outcomeSuppressed.values.reduce(0, +)
            let total = window.suppressed + outcomes
            guard total > 0 else { continue }
            log(.info, "vault: refused from \(Self.short(sender)) reason rateLimited suppressed \(total)")
            let breakdown = window.outcomeSuppressed.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
            await audit(VaultAuditDraft(
                kind: .refused, peerDeviceID: sender.isEmpty ? nil : sender, reason: "rateLimited",
                fields: ["suppressed=\(total)"] + breakdown))
        }
        lastAuditedRefusal = lastAuditedRefusal.filter { now - $0.value < Self.refusalRepeatWindowMS }
        lastQuietRefusal = lastQuietRefusal.filter { now - $0.value < Self.quietRefusalWindowMS }
    }

    // MARK: - Table L3 and rule A helpers

    /// Table L3 from `selfFacts`: nil when a byte-for-byte confirm of the held record is allowed here, else the refusal
    /// reason. A guest never confirms; a record that does not lend its content (`lends` is `heldLendsContent`: held for a
    /// rotation or a reason this build does not know, or, review fix R2, rotating against the current A with no
    /// trusted-Mac author) is `useAuthoring` on a Mac and `needsMac` on every other device.
    private func confirmRefusal(lends: Bool) -> String? {
        if selfFacts.isGuest { return "guest" }
        if lends { return nil }
        return selfFacts.authorClass == .memberMac ? "useAuthoring" : "needsMac"
    }

    /// Rule A: whether `entry` carries content of the held record `held` that A does not have: its secret (value and
    /// field), username, TOTP (seed and parameters), lineage or (review fixes 2026-11-14) history, each equal to H's and
    /// different from A's, byte for byte.
    static func carriesHeldContent(_ entry: VaultEntry, held: VaultEntry, active: VaultEntry) -> Bool {
        if sameSecret(entry.secret, held.secret) && !sameSecret(entry.secret, active.secret) { return true }
        if sameOptionalText(entry.username, held.username) && !sameOptionalText(entry.username, active.username) {
            return true
        }
        if sameTOTP(entry.totp, held.totp) && !sameTOTP(entry.totp, active.totp) { return true }
        let lineage = VaultReplicationRecord.milliseconds(entry.lineage)
        if lineage == VaultReplicationRecord.milliseconds(held.lineage)
            && lineage != VaultReplicationRecord.milliseconds(active.lineage)
        {
            return true
        }
        if sameHistory(entry.history, held.history) && !sameHistory(entry.history, active.history) { return true }
        return false
    }

    /// (Review fixes 2026-11-14) Whether `entry` carries all of `held`'s content: its secret, username, TOTP, lineage
    /// and history, byte for byte. What a confirm of `held` (`VaultAuthoring.confirmed`) carries.
    static func carriesAllContent(_ entry: VaultEntry, of held: VaultEntry) -> Bool {
        !VaultArrivalPolicy.rotates(held, to: entry) && sameHistory(entry.history, held.history)
    }

    /// Two histories item for item: the secret byte for byte, the lineage and the replacement time to the millisecond.
    static func sameHistory(_ a: [VaultHistoryItem], _ b: [VaultHistoryItem]) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).allSatisfy { x, y in
            sameSecret(x.secret, y.secret)
                && VaultReplicationRecord.milliseconds(x.lineage) == VaultReplicationRecord.milliseconds(y.lineage)
                && VaultReplicationRecord.milliseconds(x.replacedAt) == VaultReplicationRecord.milliseconds(y.replacedAt)
        }
    }

    /// (Review fix R1, 2026-11-14; V2-D10) Whether this device keeps the held record `held` that a write removes or
    /// replaces as a recently-deleted copy: on a device that keeps copies, when its content (secret, username, TOTP or
    /// lineage) differs from A's before the write (A stays, or A's own copy is kept) and from `next`, the record in force
    /// after it. The same rule as the one `VaultArrivalPolicy.effects` applies to arrivals. A copy is only ever shown to
    /// a person on this device: no fill, list or authoring base reads it.
    private func keepsDisplacedHeld(_ held: VaultStoredRecord, active: VaultStoredRecord?, next: VaultEntry) -> Bool {
        guard keepsRecentlyDeleted, let active else { return false }
        return VaultArrivalPolicy.rotates(active.entry, to: held.entry) && VaultArrivalPolicy.rotates(held.entry, to: next)
    }

    // MARK: - Pure helpers

    /// Rows S3 to S6.
    package static func senderRefusal(_ facts: VaultDeviceFacts?, advertises: Bool) -> VaultArrivalRefusal? {
        guard let facts else { return .senderUnknown }
        if facts.isGuest { return .senderGuest }
        if facts.authorClass == nil { return .senderMayNotHold }
        if !advertises { return .senderNoCapability }
        return nil
    }

    /// The newer of A and H.
    static func newest(_ view: VaultLocalView?) -> VaultStoredRecord? {
        switch (view?.active, view?.held) {
        case (let a?, let h?): return h.order > a.order ? h : a
        case (let a?, nil): return a
        case (nil, let h?): return h
        case (nil, nil): return nil
        }
    }

    /// (Review fixes 2026-11-13, item 4) `updatedAt` is the clock's milliseconds and `provenanceDeviceID` the rest of
    /// the full order, `<author>#<version>.<counter>` (`VaultOrder.descriptorProvenance`; the clock's device is the
    /// author, row A8). Vault descriptors never reach app code, so no wire field is added.
    static func descriptor(of record: VaultStoredRecord) -> CredentialRecordDescriptor {
        CredentialRecordDescriptor(
            kind: .vaultEntry(record.entry.id),
            updatedAt: VaultReplicationRecord.date(milliseconds: record.entry.clock.ms),
            provenanceDeviceID: record.order.descriptorProvenance)
    }

    /// The full order a vault descriptor names; nil when it does not parse (a peer chose the bytes).
    static func order(of descriptor: CredentialRecordDescriptor) -> VaultOrder? {
        VaultOrder.parseDescriptor(
            provenance: descriptor.provenanceDeviceID,
            milliseconds: VaultReplicationRecord.milliseconds(descriptor.updatedAt))
    }

    /// Descriptors compared for difference, not age (§6.1.5 W4 step 2, critic), and by the full order (version,
    /// milliseconds, counter, author; review fixes 2026-11-13, item 4), so two versions by one author in one millisecond
    /// differ. A descriptor that does not parse differs from everything: the record is offered and asked for, and the
    /// arrival rules decide (an old or equal record is ignored there).
    static func differs(_ a: CredentialRecordDescriptor, _ b: CredentialRecordDescriptor) -> Bool {
        guard let x = order(of: a), let y = order(of: b) else { return true }
        return x != y
    }

    /// The widened, else the narrowed, `VaultPolicyField` raw values, sorted.
    static func fields(_ diff: VaultPolicyDiff?) -> [String] {
        guard let diff else { return [] }
        let chosen = diff.widened.isEmpty ? diff.narrowed : diff.widened
        return chosen.map(\.rawValue).sorted()
    }

    static func short(_ id: UUID) -> String { String(id.uuidString.lowercased().prefix(8)) }
    static func short(_ device: String?) -> String { device.map { String($0.prefix(8)) } ?? "-" }

    /// `vault: <verb> entry <id8> v<version> from <sender8>[ author <author8> <class>][ <change>][ fields <f>][ for <reasons>]
    /// [ reason <code>]`. (V3, L3-3) A held line names why it is held: `for` and the `VaultHeldReason` raw values in
    /// table P3's order, comma-separated (`... memberDaemon rotation for rotation`).
    private func line(
        _ verb: String, id: UUID?, version: UInt64?, sender: String?, authorID: String? = nil,
        authorClass: VaultAuthorClass? = nil, change: VaultChangeClass? = nil, fields: [String] = [],
        heldFor: [VaultHeldReason] = [], reason: String? = nil
    ) -> String {
        var text = "vault: \(verb) entry \(id.map(Self.short) ?? "-")"
        if let version { text += " v\(version)" }
        text += " from \(Self.short(sender))"
        if let authorID, let authorClass { text += " author \(authorID.prefix(8)) \(authorClass.rawValue)" }
        if let change { text += " \(change.rawValue)" }
        if !fields.isEmpty { text += " fields \(fields.joined(separator: ","))" }
        if !heldFor.isEmpty { text += " for \(heldFor.map(\.rawValue).joined(separator: ","))" }
        if let reason { text += " reason \(reason)" }
        return text
    }
}

// MARK: - V3 types and conversions

/// (V3, rule A) Why `VaultReplicator.commitAuthored(_:audit:)` refused a version.
package enum VaultCommitRefusal: Error, Sendable, Equatable {
    /// The version carries the secret, username, TOTP or lineage of a record held here for a rotation, which the user
    /// was not shown (it did not come through `VaultAuthoring.confirmed` on a Mac). (Review fixes 2026-11-14) Also: its
    /// history; and a commit audited `confirmed` that does not carry exactly the current held record's content.
    case heldContent
}

/// (Review fixes 2026-11-14) Why `VaultReplicator.confirmHeldRotation(_:expecting:confirmingDelivery:)` refused. A
/// held record that changed since it was shown throws `VaultAuthoringError.heldChanged`.
package enum VaultConfirmRefusal: Error, Sendable, Equatable {
    /// Nothing is held for the entry.
    case nothingHeld
    /// This device is not a Mac (owner decision u): a rotation held under decision t waits for a Mac's confirm.
    case needsMac
    /// A guest never confirms.
    case guest
    /// The replicator was built without this device's `VaultAuthoring`.
    case noAuthoring
}

/// (Review fix R2; rule M) The bytes of one top-level member's value in a stored record's JSON, found by walking the
/// bytes without decoding any value, so the list index can compare two records' secrets, TOTPs and histories without
/// building a `VaultSecret` or a `String` from them. Stored records are canonical (table R3 and `encodeCanonical`), so
/// equal values have equal bytes.
///
/// (Review fix of 2026-11-14) Its use for equality rests on rule R3: the store only holds what the codec wrote, so a
/// stored record has one spelling per value (no duplicate names, no escaped spelling of a name, no stray bytes). It is
/// not a JSON validator and is not trusted to be one: a record that departs from that shape is answered `.malformed`
/// (`sameValue` nil, which the callers treat as "differs", so nothing is lent) rather than read by a rule that might
/// disagree with a decoder, and `.found` is only ever the bytes of the one top-level member of that name in an object
/// whose members were all walked to the closing brace. Specifically `.malformed` for: a name appearing twice, a name
/// holding a backslash (so no escaped spelling of `secret` reads as absent), brackets that do not pair, an unfinished
/// string or object, anything but whitespace after the object, and anything that is not an object.
enum VaultJSONMember {
    enum Lookup: Equatable {
        case absent
        case found(Range<Int>)
        /// Not a JSON object this walk understands.
        case malformed
    }

    /// Whether member `key` holds the same bytes in `a` and `b` (absent from both counts as the same); nil when either
    /// cannot be walked.
    static func sameValue(_ key: String, _ a: Data, _ b: Data) -> Bool? {
        let name = Array(key.utf8)
        return a.withUnsafeBytes { (left: UnsafeRawBufferPointer) -> Bool? in
            b.withUnsafeBytes { (right: UnsafeRawBufferPointer) -> Bool? in
                switch (lookup(name, in: left), lookup(name, in: right)) {
                case (.malformed, _), (_, .malformed): return nil
                case (.absent, .absent): return true
                case (.found(let x), .found(let y)): return left[x].elementsEqual(right[y])
                default: return false
                }
            }
        }
    }

    /// The value range of the top-level member named `key` (its UTF-8 bytes, compared with the member's raw name) in
    /// the JSON object `bytes`.
    static func lookup(_ key: [UInt8], in bytes: UnsafeRawBufferPointer) -> Lookup {
        var index = 0
        let count = bytes.count
        let quote = UInt8(ascii: "\""), backslash = UInt8(ascii: "\\")
        func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 }
        func skipSpace() { while index < count, isSpace(bytes[index]) { index += 1 } }
        // Past the string that starts at `index` (a quote); false when it does not end.
        func skipString() -> Bool {
            index += 1
            while index < count {
                let byte = bytes[index]
                if byte == backslash {
                    index += 2
                    continue
                }
                index += 1
                if byte == quote { return true }
            }
            return false
        }
        // Past the value that starts at `index`; false when it does not end.
        func skipValue() -> Bool {
            guard index < count else { return false }
            switch bytes[index] {
            case quote:
                return skipString()
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                // The closer each open bracket expects, so `{]` and `[}` do not pair. Walked in a loop, never by
                // recursion, so nesting of any depth cannot exhaust the stack.
                var closers: [UInt8] = []
                while index < count {
                    let byte = bytes[index]
                    if byte == quote {
                        guard skipString() else { return false }
                        continue
                    }
                    if byte == UInt8(ascii: "{") {
                        closers.append(UInt8(ascii: "}"))
                    } else if byte == UInt8(ascii: "[") {
                        closers.append(UInt8(ascii: "]"))
                    } else if byte == UInt8(ascii: "}") || byte == UInt8(ascii: "]") {
                        guard closers.popLast() == byte else { return false }
                        if closers.isEmpty {
                            index += 1
                            return true
                        }
                    }
                    index += 1
                }
                return false
            default:
                let start = index
                while index < count {
                    let byte = bytes[index]
                    if isSpace(byte) || byte == UInt8(ascii: ",") || byte == UInt8(ascii: "}")
                        || byte == UInt8(ascii: "]")
                    {
                        break
                    }
                    // A number or literal holds none of these; one that does is not read.
                    if byte == quote || byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[")
                        || byte == UInt8(ascii: ":")
                    {
                        return false
                    }
                    index += 1
                }
                return index > start
            }
        }

        skipSpace()
        guard index < count, bytes[index] == UInt8(ascii: "{") else { return .malformed }
        index += 1
        skipSpace()
        if index < count, bytes[index] == UInt8(ascii: "}") {
            index += 1
            skipSpace()
            return index == count ? .absent : .malformed
        }
        // Every member is walked to the closing brace, so a `.found` never stands on an object that was cut off, that has
        // the name twice, or that has anything after it.
        var found: Range<Int>? = nil
        while index < count {
            skipSpace()
            guard index < count, bytes[index] == quote else { return .malformed }
            let nameStart = index + 1
            guard skipString() else { return .malformed }
            let nameEnd = index - 1
            // A name written with an escape could spell `secret` another way: not read, so never "absent".
            if bytes[nameStart..<nameEnd].contains(backslash) { return .malformed }
            skipSpace()
            guard index < count, bytes[index] == UInt8(ascii: ":") else { return .malformed }
            index += 1
            skipSpace()
            let valueStart = index
            guard skipValue() else { return .malformed }
            if nameEnd - nameStart == key.count, bytes[nameStart..<nameEnd].elementsEqual(key) {
                if found != nil { return .malformed }
                found = valueStart..<index
            }
            skipSpace()
            guard index < count else { return .malformed }
            if bytes[index] == UInt8(ascii: ",") {
                index += 1
                continue
            }
            guard bytes[index] == UInt8(ascii: "}") else { return .malformed }
            index += 1
            skipSpace()
            guard index == count else { return .malformed }
            if let found { return .found(found) }
            return .absent
        }
        return .malformed
    }
}

/// A record's top-level key names that this build does not know, read without decoding any value (rule M: the index
/// learns whether a record carries unknown fields without building its secret).
private struct VaultTopLevelKeys: Decodable {
    let unknownNames: [String]

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: VaultAnyKey.self)
        unknownNames = container.allKeys.map(\.stringValue).filter { !VaultEntryField.names.contains($0) }
    }
}

extension VaultEntry {
    /// (V3, rule M) An entry with `metadata`'s fields, a blank secret (value `""`) and, when the record carries a TOTP,
    /// one whose seed is empty; no history and no unknown fields. Only for running `VaultEffectivePolicy.effective` in
    /// the list index; never validated, stored or sent. The secret's field is not in the metadata and is not read.
    package init(blankedFrom metadata: VaultEntryMetadata) {
        self.init(
            id: metadata.id, version: metadata.version, clock: metadata.clock, lineage: metadata.lineage,
            label: metadata.label, kind: metadata.kind, username: metadata.username,
            revealUsername: metadata.revealUsername, secret: VaultSecret(field: .password, value: ""),
            totp: metadata.hasTOTP ? VaultTOTP(seedBase32: "") : nil, bindings: metadata.bindings,
            ssoOrigins: metadata.ssoOrigins, delivery: metadata.delivery, grant: metadata.grant,
            limits: metadata.limits, grantLease: metadata.grantLease, authoredBy: metadata.authoredBy, history: [])
    }
}

extension VaultEntryMetadata {
    /// (V3, rule M) The metadata of an entry (in the index, an effective entry built from blanked records): every field
    /// but the secret, the TOTP seed and the history; `hasTOTP` when it carries a TOTP.
    package init(effectiveOf entry: VaultEntry) {
        self.init(
            id: entry.id, version: entry.version, clock: entry.clock, lineage: entry.lineage, label: entry.label,
            kind: entry.kind, username: entry.username, revealUsername: entry.revealUsername,
            hasTOTP: entry.totp != nil, bindings: entry.bindings, ssoOrigins: entry.ssoOrigins,
            delivery: entry.delivery, grant: entry.grant, limits: entry.limits, grantLease: entry.grantLease,
            authoredBy: entry.authoredBy)
    }
}
