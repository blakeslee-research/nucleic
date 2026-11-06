import Foundation

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// Shared project settings (Track S, S3: hydrangea/docs/HYDRANGEA_SHARED_STATE_S_PLAN.md §6). The
// owner's per-project settings are the same on every Mac. This file is the schema-blind part: a
// record per repo identity, holding a map from a field name to a value and the stamp it was written
// under. The SDK never learns what a field means; the host names the fields, decides which are safe
// to apply and which wait for a confirmation, and owns every local-only field by never putting it
// in a record.
//
// It rides the live-view mechanism under `org.hydrangea.project.settings` (no `ClientMsg`/`HostMsg`
// kind, so `protocol-abi` is untouched). Byte-exact vectors live in `fixtures/project-settings/v1/`.

// MARK: - Namespace and frames

public enum SharedProjectSettingsChannel {
    public static let namespace = "org.hydrangea.project.settings"
    public static let currentVersion = 1
    /// Records one `append` page carries at most, however small they are; a page is also bounded
    /// in bytes (`pageBytes(for:)`).
    public static let maxRecordsPerPage = 64
    /// The most records one snapshot carries. A Mac holds a handful of projects; the bound keeps a
    /// hostile or broken peer from making a receiver page without end. A consumer applies pages up
    /// to it and drops the rest of the snapshot.
    public static let maxRecords = 2048
    /// The most records a ledger holds. Past it the record seen least recently is evicted; one
    /// this Mac wrote never is.
    public static let maxHeldRecords = 4096
    /// The most fields a received record may carry. Excess entries are dropped on receipt.
    public static let maxFieldsPerRecord = 256
    /// The most UTF-8 bytes one string value may carry; a longer one is dropped on receipt.
    public static let maxStringValueBytes = 16 * 1024

    /// The bytes one page's blob may take on a path of this class: a tenth of the mux's append cap
    /// (256 KiB local, 64 KiB relayed), so a full credit window stays under it.
    public static func pageBytes(relayed: Bool) -> Int { relayed ? 64 * 1024 / 10 : 256 * 1024 / 10 }
}

/// The `viewOpen.params`. Additive keys are ignored by an older producer.
public struct SharedProjectSettingsParams: Sendable, Codable, Equatable {
    public let channelVersion: Int

    public init(channelVersion: Int = SharedProjectSettingsChannel.currentVersion) {
        self.channelVersion = channelVersion
    }
}

/// The `replace` frame body that starts (or restarts) a snapshot: how many records the pages carry
/// and their digest, so a consumer can tell a complete snapshot from a cut one.
public struct SharedProjectSettingsHeader: Sendable, Codable, Equatable {
    public let count: Int
    public let digest: String

    public init(count: Int, digest: String) {
        self.count = count
        self.digest = digest
    }
}

/// An `append` frame body: where the page's records (a JSON array in the frame's `blob`) start.
public struct SharedProjectSettingsPage: Sendable, Codable, Equatable {
    public let offset: Int

    public init(offset: Int) { self.offset = offset }
}

// MARK: - Clock and stamp

/// A hybrid logical clock reading: wall milliseconds and a counter that orders writes within one
/// millisecond. Ordered by `(ms, counter)`. Zero is the bootstrap clock of pre-existing state.
public struct SharedStateClock: Sendable, Codable, Hashable, Comparable {
    public var ms: Int64
    public var counter: Int

    public static let zero = SharedStateClock(ms: 0, counter: 0)
    /// How far ahead of the receiver's wall clock a received stamp may run: a day. A stamp further
    /// ahead is dropped, or a Mac whose clock is badly wrong would win every field it writes for as
    /// long as the error lasts, and drag every clock it reaches along with it.
    public static let maxSkewMS: Int64 = 86_400_000
    /// The largest counter a received stamp may carry. A counter orders the writes of one
    /// millisecond, so a larger one is malformed.
    public static let maxCounter = 1_000_000

    public init(ms: Int64, counter: Int = 0) {
        self.ms = ms
        self.counter = counter
    }

    public var isZero: Bool { ms == 0 && counter == 0 }

    /// Whether a stamp received at wall time `nowMS` is one to accept: nothing negative, a counter
    /// within `maxCounter`, and no more than `maxSkewMS` ahead of `nowMS`.
    public func isWithinBounds(nowMS: Int64) -> Bool {
        guard ms >= 0, counter >= 0, counter <= Self.maxCounter else { return false }
        let (limit, overflow) = nowMS.addingReportingOverflow(Self.maxSkewMS)
        return overflow || ms <= limit
    }

    public static func < (a: SharedStateClock, b: SharedStateClock) -> Bool {
        (a.ms, a.counter) < (b.ms, b.counter)
    }
}

/// The local clock source. A write takes `max(now, last.ms)` and bumps the counter when the
/// millisecond repeats, and receiving a clock advances `last`, so a write that has seen another
/// always beats it despite wall-clock skew. Persisted by the host.
public struct SharedStateClockSource: Sendable, Codable, Equatable {
    public private(set) var last: SharedStateClock

    public init(last: SharedStateClock = .zero) { self.last = last }

    /// The clock for a local write at wall time `nowMS`. It saturates rather than overflows: once
    /// a millisecond's counter reaches `SharedStateClock.maxCounter` the write takes the next
    /// millisecond, so it still orders after everything seen.
    public mutating func tick(nowMS: Int64) -> SharedStateClock {
        if nowMS > last.ms {
            last = SharedStateClock(ms: nowMS, counter: 0)
        } else if last.counter < SharedStateClock.maxCounter {
            last = SharedStateClock(ms: last.ms, counter: last.counter + 1)
        } else if last.ms < .max {
            last = SharedStateClock(ms: last.ms + 1, counter: 0)
        }
        return last
    }

    /// Fold in a clock received from a peer. The caller passes only a stamp within bounds
    /// (`SharedStateClock.isWithinBounds`), as `SharedProjectSettingsLedger.absorb` does.
    public mutating func observe(_ clock: SharedStateClock) {
        if clock > last { last = clock }
    }
}

// MARK: - Entry

/// One field's value and the stamp it was written under. `value` is a JSON string, number, bool,
/// array or object; `null` clears the field (a tombstone, so a clear reaches the other Mac).
///
/// The stamp orders by `(ms, counter, device, incarnation)`: the later wall clock wins, a tie goes
/// to the device ID, and two incarnations of one device (a reinstall whose counter restarted) tie
/// on the incarnation, so every Mac picks the same winner.
public struct SharedProjectSettingsEntry: Sendable, Codable, Hashable {
    public var value: JSONValue
    public var ms: Int64
    public var counter: Int
    /// The device that wrote the value. A Mac relaying an adopted field keeps the original.
    public var device: String
    /// An opaque ID of the writer's install, so a device that lost its clock state is not mistaken
    /// for its earlier self.
    public var incarnation: String

    public init(
        value: JSONValue, clock: SharedStateClock, device: String, incarnation: String = ""
    ) {
        self.value = value
        self.ms = clock.ms
        self.counter = clock.counter
        self.device = device
        self.incarnation = incarnation
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case value, ms, counter, device, incarnation
    }

    /// The keys an entry of this version has. The page codec does not fold an entry carrying any
    /// other (`SharedProjectSettingsCodec.decodePage`).
    static let knownKeys = Set(CodingKeys.allCases.map(\.rawValue))

    // Lenient: a missing counter or incarnation reads as zero or empty, a missing value as a clear,
    // and unknown keys are ignored, so a newer peer's additive keys never fail a record.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        value = try c.decodeIfPresent(JSONValue.self, forKey: .value) ?? .null
        ms = try c.decode(Int64.self, forKey: .ms)
        counter = try c.decodeIfPresent(Int.self, forKey: .counter) ?? 0
        device = try c.decode(String.self, forKey: .device)
        incarnation = try c.decodeIfPresent(String.self, forKey: .incarnation) ?? ""
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(value, forKey: .value)
        try c.encode(ms, forKey: .ms)
        try c.encode(counter, forKey: .counter)
        try c.encode(device, forKey: .device)
        try c.encode(incarnation, forKey: .incarnation)
    }

    public var clock: SharedStateClock { SharedStateClock(ms: ms, counter: counter) }

    /// Whether this entry's stamp orders after `other`'s.
    public func supersedes(_ other: SharedProjectSettingsEntry) -> Bool {
        if clock != other.clock { return clock > other.clock }
        if device != other.device { return device > other.device }
        return incarnation > other.incarnation
    }

    /// The value's UTF-8 size, summed over every string it holds, for the receive-side bound.
    var stringBytes: Int {
        func bytes(_ v: JSONValue) -> Int {
            switch v {
            case .string(let s): return s.utf8.count
            case .array(let a): return a.reduce(0) { $0 + bytes($1) }
            case .object(let o): return o.reduce(0) { $0 + $1.key.utf8.count + bytes($1.value) }
            default: return 0
            }
        }
        return bytes(value)
    }

    /// Whether every number in the value is finite. ProtocolJSON reads the strings `Infinity` and
    /// `NaN` as numbers, and a non-finite number cannot be written back out by a plain encoder.
    var isFinite: Bool {
        func finite(_ v: JSONValue) -> Bool {
            switch v {
            case .number(let n): return n.isFinite
            case .array(let a): return a.allSatisfy(finite)
            case .object(let o): return o.values.allSatisfy(finite)
            default: return true
            }
        }
        return finite(value)
    }
}

// MARK: - Identity

/// The facts a record is matched on: the repo's root commit and its normalized `origin`. The same
/// two facts `ProjectDescriptor` carries, compared by the same rule as
/// `materializationIdentityMatch`.
public struct SharedProjectIdentity: Sendable, Hashable {
    public var rootCommitSHA: String?
    public var normalizedRemote: String?

    public init(rootCommitSHA: String?, normalizedRemote: String?) {
        self.rootCommitSHA = Self.present(rootCommitSHA)
        self.normalizedRemote = Self.present(normalizedRemote)
    }

    /// The record key: `project.<rootCommitSHA>`, else `project.remote:<normalizedRemote>`, else
    /// nil (a repo that states neither shares nothing).
    public var key: String? {
        if let rootCommitSHA { return "project.\(rootCommitSHA)" }
        if let normalizedRemote { return "project.remote:\(normalizedRemote)" }
        return nil
    }

    public enum Match: Sendable, Equatable {
        case match
        case noMatch
        /// One fact agrees and another disagrees (a fork that shares upstream's root commit).
        /// Never applied.
        case conflict
    }

    /// One agreeing fact and no disagreeing one is a match; an agreeing fact next to a
    /// disagreeing one is a conflict; no agreeing fact is no match, however many facts disagree.
    public func match(_ other: SharedProjectIdentity) -> Match {
        var agreed = false
        var disagreed = false
        for (a, b) in [
            (rootCommitSHA, other.rootCommitSHA), (normalizedRemote, other.normalizedRemote),
        ] {
            guard let a, let b else { continue }
            if a == b { agreed = true } else { disagreed = true }
        }
        guard agreed else { return .noMatch }
        return disagreed ? .conflict : .match
    }

    private static func present(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}

// MARK: - Record

/// One repo's shared settings as one Mac holds them: the identity facts and a per-field map. A
/// Mac publishes every field it holds, adopted ones under their original stamps, so a third Mac
/// that missed the writer still converges. The key never changes once a Mac has published it.
public struct SharedProjectSettingsRecord: Sendable, Codable, Equatable {
    public static let currentVersion = 1

    public var v: Int
    public var key: String
    public var rootCommitSHA: String?
    public var normalizedRemote: String?
    public var fields: [String: SharedProjectSettingsEntry]

    public init(
        key: String, identity: SharedProjectIdentity,
        fields: [String: SharedProjectSettingsEntry] = [:],
        version: Int = SharedProjectSettingsRecord.currentVersion
    ) {
        self.v = version
        self.key = key
        self.rootCommitSHA = identity.rootCommitSHA
        self.normalizedRemote = identity.normalizedRemote
        self.fields = fields
    }

    private enum CodingKeys: String, CodingKey {
        case v, key, rootCommitSHA, normalizedRemote, fields
    }

    // Forward-compatible: a newer version's additive keys are ignored, and an entry that does not
    // decode is dropped on its own instead of failing the record. Reading is not folding: the
    // ledger leaves out a record of a newer `v`, and the page codec an entry carrying a key this
    // build lacks, so this Mac never relays under the writer's stamp a copy it cut.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decodeIfPresent(Int.self, forKey: .v) ?? Self.currentVersion
        key = try c.decode(String.self, forKey: .key)
        rootCommitSHA = try c.decodeIfPresent(String.self, forKey: .rootCommitSHA)
        normalizedRemote = try c.decodeIfPresent(String.self, forKey: .normalizedRemote)
        var kept: [String: SharedProjectSettingsEntry] = [:]
        if let raw = try c.decodeIfPresent([String: LossyEntry].self, forKey: .fields) {
            for (name, entry) in raw {
                if let entry = entry.entry { kept[name] = entry }
            }
        }
        fields = kept
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(v, forKey: .v)
        try c.encode(key, forKey: .key)
        try c.encodeIfPresent(rootCommitSHA, forKey: .rootCommitSHA)
        try c.encodeIfPresent(normalizedRemote, forKey: .normalizedRemote)
        try c.encode(fields, forKey: .fields)
    }

    private struct LossyEntry: Decodable {
        let entry: SharedProjectSettingsEntry?
        init(from decoder: Decoder) throws {
            entry = try? SharedProjectSettingsEntry(from: decoder)
        }
    }

    public var identity: SharedProjectIdentity {
        SharedProjectIdentity(rootCommitSHA: rootCommitSHA, normalizedRemote: normalizedRemote)
    }

    /// A copy with the receive-side bounds applied: fields past the cap, over-long strings and
    /// non-finite numbers are dropped. The producer's own records are never trimmed.
    func bounded() -> SharedProjectSettingsRecord {
        var copy = self
        copy.fields = Dictionary(
            uniqueKeysWithValues: fields.sorted { $0.key < $1.key }
                .prefix(SharedProjectSettingsChannel.maxFieldsPerRecord)
                .filter {
                    $0.value.stringBytes <= SharedProjectSettingsChannel.maxStringValueBytes
                        && $0.value.isFinite
                }
                .map { ($0.key, $0.value) })
        return copy
    }
}

// MARK: - Merge

/// The per-field merge the receiver applies.
public enum SharedProjectSettingsMerge {
    /// Whether `incoming` replaces `local` for a field.
    ///
    /// - A newer stamp wins; ties go to the device ID, then the incarnation.
    /// - Bootstrap: a clock-zero incoming value fills a field the receiver has never set and never
    ///   overrides one it has. Two different clock-zero values leave each Mac its own, and the
    ///   ledger leaves a field unset when they reach a Mac with none (`absorb`).
    /// - An equal stamp changes nothing, which is what stops a relayed entry from echoing.
    public static func takes(
        incoming: SharedProjectSettingsEntry, over local: SharedProjectSettingsEntry?
    ) -> Bool {
        guard let local else { return true }
        if incoming.clock.isZero { return false }
        return incoming.supersedes(local)
    }

    /// For each field, the newest stamped entry across `records` (the per-field fold over every
    /// record whose identity matched), with ties broken as `takes` does. A field no record stamps
    /// takes the clock-zero value the records agree on, and none when two propose different ones
    /// (the bootstrap rule: a Mac with no value of its own leaves the field unset).
    public static func newestPerField(
        _ records: [SharedProjectSettingsRecord]
    ) -> [String: SharedProjectSettingsEntry] {
        newestPerField(maps: records.map(\.fields))
    }

    /// `newestPerField(_:)` over bare per-field maps: the schema-blind fold the shared preferences
    /// ledger (`SharedPreferencesLedger`) reuses, one map per Mac.
    public static func newestPerField(
        maps: [[String: SharedProjectSettingsEntry]]
    ) -> [String: SharedProjectSettingsEntry] {
        var result: [String: SharedProjectSettingsEntry] = [:]
        var zero: [String: SharedProjectSettingsEntry] = [:]
        var contested: Set<String> = []
        for fields in maps {
            for (name, entry) in fields {
                if entry.clock.isZero {
                    if let held = zero[name] {
                        if held.value != entry.value {
                            contested.insert(name)
                        } else if entry.supersedes(held) {
                            zero[name] = entry
                        }
                    } else {
                        zero[name] = entry
                    }
                } else if let held = result[name] {
                    if entry.supersedes(held) { result[name] = entry }
                } else {
                    result[name] = entry
                }
            }
        }
        for (name, entry) in zero where result[name] == nil && !contested.contains(name) {
            result[name] = entry
        }
        return result
    }
}

// MARK: - Codec

/// The record codec and the snapshot digest. Records ride a page's blob as a JSON array.
public enum SharedProjectSettingsCodec {
    public static func encodeRecords(_ records: [SharedProjectSettingsRecord]) throws -> Data {
        try ProtocolJSON.encode(records)
    }

    /// Decodes a page: `decodePage(_:)`'s records.
    public static func decodeRecords(_ blob: Data) -> [SharedProjectSettingsRecord]? {
        decodePage(blob)?.records
    }

    /// Decodes a page. A record that does not decode, or names no key, is skipped; the rest are
    /// kept and bounded. An entry carrying a key this build does not know is left out: folded and
    /// relayed under its stamp without that key, a third Mac would take the cut copy for the
    /// writer's. Returns nil when the blob is not a JSON array at all.
    public static func decodePage(_ blob: Data) -> SharedProjectSettingsDecodedPage? {
        guard let raw = try? ProtocolJSON.decode([LossyRecord].self, from: blob) else { return nil }
        var page = SharedProjectSettingsDecodedPage(count: raw.count)
        for element in raw {
            guard var record = element.record, !record.key.isEmpty else {
                page.unreadable += 1
                continue
            }
            for name in element.unknownKeyFields { record.fields[name] = nil }
            record = record.bounded()
            page.dropped += max(0, element.fieldCount - record.fields.count)
            page.records.append(record)
        }
        return page
    }

    private struct LossyRecord: Decodable {
        let record: SharedProjectSettingsRecord?
        /// The entries the record's `fields` object held, readable or not.
        let fieldCount: Int
        /// The fields whose entry carries a key `SharedProjectSettingsEntry` does not have.
        let unknownKeyFields: [String]

        private enum Keys: String, CodingKey { case fields }

        init(from decoder: Decoder) throws {
            record = try? SharedProjectSettingsRecord(from: decoder)
            let raw = (try? decoder.container(keyedBy: Keys.self))
                .flatMap { try? $0.decodeIfPresent([String: JSONValue].self, forKey: .fields) }
                ?? [:]
            fieldCount = raw.count
            unknownKeyFields = raw.compactMap { name, value in
                guard case .object(let entry) = value,
                    !Set(entry.keys).isSubset(of: SharedProjectSettingsEntry.knownKeys)
                else { return nil }
                return name
            }
        }
    }

    /// Lowercase hex SHA-256 over `hydrangea-project-settings-v1\n` and each record's canonical
    /// JSON as a netstring, in key order.
    public static func digest(_ records: [SharedProjectSettingsRecord]) -> String {
        var bytes = Data("hydrangea-project-settings-v1\n".utf8)
        for record in records.sorted(by: { $0.key < $1.key }) {
            let encoded = (try? ProtocolJSON.encode(record)) ?? Data()
            bytes.append(Data("\(encoded.count):".utf8))
            bytes.append(encoded)
            bytes.append(Data(",".utf8))
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    public static func header(for records: [SharedProjectSettingsRecord]) -> SharedProjectSettingsHeader {
        SharedProjectSettingsHeader(count: records.count, digest: digest(records))
    }

    /// Splits `records` into pages whose encoded blob stays under `maxBytes` (a single record over
    /// it gets a page of its own), in key order.
    public static func pages(
        _ records: [SharedProjectSettingsRecord], maxBytes: Int
    ) -> [(offset: Int, blob: Data)] {
        let sorted = records.sorted { $0.key < $1.key }
        var pages: [(Int, Data)] = []
        var start = 0
        while start < sorted.count {
            var end = start + 1
            while end < sorted.count,
                end - start < SharedProjectSettingsChannel.maxRecordsPerPage,
                let blob = try? encodeRecords(Array(sorted[start...end])), blob.count <= maxBytes
            { end += 1 }
            if let blob = try? encodeRecords(Array(sorted[start..<end])) {
                pages.append((start, blob))
            }
            start = end
        }
        return pages
    }
}

/// One page as a consumer received it.
public struct SharedProjectSettingsDecodedPage: Sendable, Equatable {
    /// The records to fold: decoded, bounded, and without the entries this build cannot fold.
    public var records: [SharedProjectSettingsRecord] = []
    /// How many records the page's array held, unreadable ones included: the next page starts
    /// this far on, whatever this build could read.
    public var count: Int
    /// Records that did not decode, or named no key.
    public var unreadable = 0
    /// Entries left out of the records kept: unreadable, past the field cap, over the string
    /// bound, holding a non-finite number, or carrying a key this build does not know.
    public var dropped = 0

    public init(count: Int) { self.count = count }
}

// MARK: - Policy

/// What the host says about its fields. The SDK never learns what a field means: a field outside
/// `shared` is local-only and never enters a record this Mac publishes, a field in `executable`
/// runs code on the receiving Mac, so an incoming change is held until that Mac confirms it, and a
/// field in `widening` has changes that widen what agents may do there, held the same way.
public struct SharedProjectSettingsPolicy: Sendable, Equatable {
    public var shared: Set<String>
    public var executable: Set<String>
    /// Which incoming changes to a field widen agent authority on the receiving Mac. Such a change
    /// is held like an executable one; any other change to the field narrows, and applies at once.
    public var widening: [String: SharedProjectSettingsWidening]

    public init(
        shared: Set<String>, executable: Set<String> = [],
        widening: [String: SharedProjectSettingsWidening] = [:]
    ) {
        self.shared = shared
        self.executable = executable.intersection(shared)
        self.widening = widening.filter { shared.contains($0.key) }
    }

    /// Whether an incoming change from `current` to `incoming` is held for a confirmation on the
    /// receiving Mac.
    public func holds(_ field: String, from current: JSONValue, to incoming: JSONValue) -> Bool {
        executable.contains(field)
            || widening[field]?.widens(from: current, to: incoming) == true
    }
}

/// A rule naming which changes to a field widen agent authority, in JSON terms only: the host
/// says which field it guards and with which value.
public enum SharedProjectSettingsWidening: Sendable, Hashable {
    /// Any value but `null`: setting the field, or changing what it names. Clearing it narrows.
    case set
    /// Taking this value from any other.
    case becomes(JSONValue)
    /// Leaving this value for any other.
    case leaves(JSONValue)

    public func widens(from current: JSONValue, to incoming: JSONValue) -> Bool {
        guard current != incoming else { return false }
        switch self {
        case .set: return incoming != .null
        case .becomes(let value): return incoming == value
        case .leaves(let value): return current == value
        }
    }
}

/// The identity of one write of one field: what a host remembers as "applied" so a stamp is acted
/// on once.
public struct SharedProjectSettingsStamp: Sendable, Codable, Hashable {
    public var ms: Int64
    public var counter: Int
    public var device: String
    public var incarnation: String

    public init(ms: Int64, counter: Int, device: String, incarnation: String) {
        self.ms = ms
        self.counter = counter
        self.device = device
        self.incarnation = incarnation
    }
}

extension SharedProjectSettingsEntry {
    public var stamp: SharedProjectSettingsStamp {
        SharedProjectSettingsStamp(ms: ms, counter: counter, device: device, incarnation: incarnation)
    }
}

// MARK: - Ledger

/// This Mac's view of the shared project settings: one record per key, the entries it holds
/// (its own writes and the newest it has adopted, both under their original stamps), and the
/// clock. Pure and schema-blind; the host persists it and feeds it edits and incoming records.
///
/// A record keeps one repo's identity for good. A fork and its upstream share a root commit, so
/// their natural keys collide: an incoming record whose identity does not match the one held under
/// its key is never merged into it (`absorb`), and a repo whose natural key another repo holds
/// publishes and seeds nothing (`key(for:)` is nil), so neither writes or applies the other's
/// settings.
public struct SharedProjectSettingsLedger: Sendable, Codable, Equatable {
    public var records: [String: SharedProjectSettingsRecord]
    public var clock: SharedStateClockSource
    /// When each record was last written here or received (wall milliseconds): the order eviction
    /// past `maxHeldRecords` follows. A record this Mac wrote is pinned at `Int64.max`.
    public var lastSeen: [String: Int64]
    /// Fields left unset because two Macs proposed different clock-zero values for them, by record
    /// key (the bootstrap rule). A stamped value, or this Mac's own, takes the field back.
    public var contested: [String: Set<String>]

    public init(
        records: [String: SharedProjectSettingsRecord] = [:],
        clock: SharedStateClockSource = SharedStateClockSource(),
        lastSeen: [String: Int64] = [:], contested: [String: Set<String>] = [:]
    ) {
        self.records = records
        self.clock = clock
        self.lastSeen = lastSeen
        self.contested = contested
    }

    private enum CodingKeys: String, CodingKey {
        case records, clock, lastSeen, contested
    }

    // Lenient: a state written before a property existed still reads.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        records =
            try c.decodeIfPresent([String: SharedProjectSettingsRecord].self, forKey: .records) ?? [:]
        clock =
            try c.decodeIfPresent(SharedStateClockSource.self, forKey: .clock)
            ?? SharedStateClockSource()
        lastSeen = try c.decodeIfPresent([String: Int64].self, forKey: .lastSeen) ?? [:]
        contested = try c.decodeIfPresent([String: Set<String>].self, forKey: .contested) ?? [:]
    }

    /// The key a repo is published under: the key of a record already held for it (records never
    /// re-key), else the identity's own key. Nil when a record for another repo holds that key (a
    /// fork and its upstream), so the repo neither publishes nor seeds into the other's record,
    /// and nil for an identity that states no fact.
    public func key(for identity: SharedProjectIdentity) -> String? {
        if let held = records.values.sorted(by: { $0.key < $1.key })
            .first(where: { $0.identity.match(identity) == .match })
        {
            return held.key
        }
        guard let key = identity.key, records[key] == nil else { return nil }
        return key
    }

    /// The held records kept apart from `identity`, in key order: those sharing one of its facts
    /// and disagreeing on another (a fork and its upstream), and the record holding its own key
    /// when that names another repo.
    public func conflictingKeys(for identity: SharedProjectIdentity) -> [String] {
        var keys = Set(records.values.filter { $0.identity.match(identity) == .conflict }.map(\.key))
        if let key = identity.key, let held = records[key], held.identity.match(identity) != .match {
            keys.insert(key)
        }
        return keys.sorted()
    }

    /// A user-facing edit: stamp every field of `values` that the policy shares and whose value
    /// differs from the held entry. Fields outside `policy.shared` are ignored, so a local-only
    /// field never travels. Returns the fields that took a new stamp.
    @discardableResult
    public mutating func publish(
        identity: SharedProjectIdentity, values: [String: JSONValue],
        policy: SharedProjectSettingsPolicy, device: String, incarnation: String, nowMS: Int64
    ) -> [String] {
        guard let key = key(for: identity) else { return [] }
        var record = records[key] ?? SharedProjectSettingsRecord(key: key, identity: identity)
        record.fill(identity)
        var changed: [String] = []
        for name in values.keys.sorted() where policy.shared.contains(name) {
            let value = values[name] ?? .null
            if let held = record.fields[name], held.value == value { continue }
            record.fields[name] = SharedProjectSettingsEntry(
                value: value, clock: clock.tick(nowMS: nowMS), device: device,
                incarnation: incarnation)
            changed.append(name)
        }
        if !changed.isEmpty || records[key] == nil { write(record, fields: changed) }
        return changed
    }

    /// Pre-existing local state enters at clock zero, for the fields that hold no entry yet.
    @discardableResult
    public mutating func seed(
        identity: SharedProjectIdentity, values: [String: JSONValue],
        policy: SharedProjectSettingsPolicy, device: String, incarnation: String
    ) -> [String] {
        guard let key = key(for: identity) else { return [] }
        var record = records[key] ?? SharedProjectSettingsRecord(key: key, identity: identity)
        record.fill(identity)
        var seeded: [String] = []
        for name in values.keys.sorted()
        where policy.shared.contains(name) && record.fields[name] == nil {
            record.fields[name] = SharedProjectSettingsEntry(
                value: values[name] ?? .null, clock: .zero, device: device,
                incarnation: incarnation)
            seeded.append(name)
        }
        if !seeded.isEmpty { write(record, fields: seeded) }
        return seeded
    }

    /// Fold in records this Mac (`device`) received at wall time `nowMS`. Per field the entry that
    /// orders later wins, and a record for a key not held is adopted whole (dormant until a
    /// matching project is registered). Left out instead:
    ///
    /// - a record of a newer `v`: it may mean something this build cannot see in the keys it
    ///   reads, and it could not be relayed whole. It waits for a build that reads it.
    /// - a record whose identity does not match the one held under its key (a fork and its
    ///   upstream), whole: merging it would apply one repo's settings to the other.
    /// - an entry stamped past the clock bound (`SharedStateClock.isWithinBounds`). The clock
    ///   advances past every other stamp seen, so never past the bound.
    ///
    /// The bootstrap rule: a clock-zero value fills a field nothing holds; it never overrides a
    /// stamped value or this Mac's own; and when a second, different one reaches a field this Mac
    /// holds another Mac's clock-zero value for, the field is left unset (`contested`) instead of
    /// going to whichever arrived first. Past `maxHeldRecords` the records seen least recently are
    /// evicted, never one this Mac wrote.
    @discardableResult
    public mutating func absorb(
        _ incoming: [SharedProjectSettingsRecord], nowMS: Int64, device: String
    ) -> SharedProjectSettingsAbsorbReport {
        var report = SharedProjectSettingsAbsorbReport()
        for var record in incoming where !record.key.isEmpty {
            let key = record.key
            guard record.v <= SharedProjectSettingsRecord.currentVersion else {
                report.newer.append(key)
                continue
            }
            record = record.bounded()
            for (name, entry) in record.fields.sorted(by: { $0.key < $1.key })
            where !entry.clock.isWithinBounds(nowMS: nowMS) {
                record.fields[name] = nil
                report.outOfBounds.append(SharedProjectSettingsFieldRef(key: key, field: name))
            }
            if let held = records[key], held.identity.match(record.identity) != .match {
                report.conflicting.append(key)
                continue
            }
            for entry in record.fields.values { clock.observe(entry.clock) }
            see(key, nowMS: nowMS)
            guard var held = records[key] else {
                records[key] = record
                report.changed.append(key)
                continue
            }
            var changed = held.fill(record.identity)
            for (name, entry) in record.fields.sorted(by: { $0.key < $1.key }) {
                let local = held.fields[name]
                if entry.clock.isZero {
                    guard let local else {
                        if contested[key]?.contains(name) == true { continue }
                        held.fields[name] = entry
                        changed = true
                        continue
                    }
                    // A stamped value, the same value, or this Mac's own stays.
                    guard local.clock.isZero, local.value != entry.value, local.device != device
                    else { continue }
                    held.fields[name] = nil
                    contested[key, default: []].insert(name)
                    report.contested.append(SharedProjectSettingsFieldRef(key: key, field: name))
                    changed = true
                } else if SharedProjectSettingsMerge.takes(incoming: entry, over: local),
                    local != entry
                {
                    held.fields[name] = entry
                    uncontest(key, [name])
                    changed = true
                }
            }
            if changed {
                records[key] = held
                report.changed.append(key)
            }
        }
        report.evicted = evict()
        return report
    }

    /// The records this Mac publishes, in key order.
    public var published: [SharedProjectSettingsRecord] {
        records.values.sorted { $0.key < $1.key }
    }

    /// The newest entry per field across every held record whose identity matches `identity`,
    /// and the keys of records that conflict with it (a fork sharing a root commit), which are
    /// ignored. A field contested in a matching record has no clock-zero winner.
    public func winners(
        for identity: SharedProjectIdentity
    ) -> (fields: [String: SharedProjectSettingsEntry], conflictingKeys: [String]) {
        var matched: [SharedProjectSettingsRecord] = []
        var conflicts: [String] = []
        for record in published {
            switch record.identity.match(identity) {
            case .match: matched.append(record)
            case .conflict: conflicts.append(record.key)
            case .noMatch: break
            }
        }
        var fields = SharedProjectSettingsMerge.newestPerField(matched)
        for record in matched {
            for name in contested[record.key] ?? [] where fields[name]?.clock.isZero == true {
                fields[name] = nil
            }
        }
        return (fields, conflicts)
    }

    /// The fields left unset for `identity` by the bootstrap rule: no stamped value anywhere, and
    /// two different clock-zero values proposed, whether a matching record holds the field
    /// contested or two matching records disagree.
    public func contestedFields(for identity: SharedProjectIdentity) -> Set<String> {
        let matched = published.filter { $0.identity.match(identity) == .match }
        let fields = winners(for: identity).fields
        var proposed: [String: JSONValue] = [:]
        var result = Set<String>()
        for record in matched {
            result.formUnion(contested[record.key] ?? [])
            for (name, entry) in record.fields where entry.clock.isZero {
                if let value = proposed[name], value != entry.value {
                    result.insert(name)
                } else {
                    proposed[name] = entry.value
                }
            }
        }
        return result.filter { fields[$0] == nil }
    }

    /// Store a record this Mac wrote: pinned against eviction, and the fields it wrote no longer
    /// contested.
    private mutating func write(_ record: SharedProjectSettingsRecord, fields: [String]) {
        records[record.key] = record
        lastSeen[record.key] = Int64.max
        uncontest(record.key, fields)
    }

    private mutating func uncontest(_ key: String, _ fields: [String]) {
        guard var marked = contested[key] else { return }
        marked.subtract(fields)
        contested[key] = marked.isEmpty ? nil : marked
    }

    private mutating func see(_ key: String, nowMS: Int64) {
        guard lastSeen[key] != Int64.max else { return }
        lastSeen[key] = max(lastSeen[key] ?? 0, nowMS)
    }

    /// Evict past `maxHeldRecords`, the least recently seen first (ties by key). A record this
    /// Mac wrote is never evicted.
    private mutating func evict() -> [String] {
        let excess = records.count - SharedProjectSettingsChannel.maxHeldRecords
        guard excess > 0 else { return [] }
        let victims = records.keys.filter { lastSeen[$0] != Int64.max }
            .sorted { (lastSeen[$0] ?? 0, $0) < (lastSeen[$1] ?? 0, $1) }
            .prefix(excess)
        for key in victims {
            records[key] = nil
            lastSeen[key] = nil
            contested[key] = nil
        }
        return Array(victims)
    }
}

/// What one `SharedProjectSettingsLedger.absorb` did, for the host's log.
public struct SharedProjectSettingsAbsorbReport: Sendable, Equatable {
    /// The keys of records that changed.
    public var changed: [String] = []
    /// Keys whose incoming record names another repo than the record held under them (a fork and
    /// its upstream): skipped whole.
    public var conflicting: [String] = []
    /// Keys of records of a newer `v`: not folded.
    public var newer: [String] = []
    /// Entries dropped for a stamp past the clock bound.
    public var outOfBounds: [SharedProjectSettingsFieldRef] = []
    /// Fields left unset because two Macs proposed different clock-zero values for them.
    public var contested: [SharedProjectSettingsFieldRef] = []
    /// Keys evicted past `maxHeldRecords`.
    public var evicted: [String] = []

    public init() {}
}

/// One field of one record.
public struct SharedProjectSettingsFieldRef: Sendable, Hashable {
    public var key: String
    public var field: String

    public init(key: String, field: String) {
        self.key = key
        self.field = field
    }
}

extension SharedProjectSettingsRecord {
    /// Learn identity facts the record lacks, without re-keying. Whether anything changed.
    @discardableResult
    mutating func fill(_ identity: SharedProjectIdentity) -> Bool {
        var changed = false
        if rootCommitSHA == nil, let sha = identity.rootCommitSHA {
            rootCommitSHA = sha
            changed = true
        }
        if normalizedRemote == nil, let remote = identity.normalizedRemote {
            normalizedRemote = remote
            changed = true
        }
        return changed
    }
}

// MARK: - Apply plan

/// What a host does with the winners for one local project.
public struct SharedProjectSettingsApplyPlan: Sendable, Equatable {
    /// Fields to write now.
    public var apply: [String: SharedProjectSettingsEntry] = [:]
    /// Changes the policy holds (`SharedProjectSettingsPolicy.holds`: an executable field, or one
    /// that widens agent authority) whose incoming value differs from the local one: held until
    /// the user confirms on this Mac.
    public var held: [String: SharedProjectSettingsEntry] = [:]
    /// Fields this build does not share: kept in the ledger and never applied.
    public var unknown: [String: SharedProjectSettingsEntry] = [:]
    /// Fields a clock-zero value filled here that two Macs now propose differently: the host puts
    /// each back to its default, as though the fill had waited (the bootstrap rule leaves the
    /// field unset rather than taking whichever value arrived first).
    public var revert: Set<String> = []

    public init() {}

    /// - Parameters:
    ///   - winners: `SharedProjectSettingsLedger.winners(for:).fields`.
    ///   - applied: the stamp last acted on for each field (applied, or already held).
    ///   - contested: `SharedProjectSettingsLedger.contestedFields(for:)`.
    ///   - current: the local value of a field, and whether it still holds its default (a
    ///     clock-zero value only fills a field the user never changed).
    public static func make(
        winners: [String: SharedProjectSettingsEntry], policy: SharedProjectSettingsPolicy,
        applied: [String: SharedProjectSettingsStamp], contested: Set<String> = [],
        current: (String) -> (value: JSONValue, isDefault: Bool)
    ) -> SharedProjectSettingsApplyPlan {
        var plan = SharedProjectSettingsApplyPlan()
        // A user edit since the fill would have stamped the field, which ends the contest, so a
        // clock-zero stamp still on record means the value is the fill's.
        for name in contested where policy.shared.contains(name) && winners[name] == nil {
            guard let stamp = applied[name], stamp.ms == 0, stamp.counter == 0 else { continue }
            plan.revert.insert(name)
        }
        for name in winners.keys.sorted() {
            guard let entry = winners[name] else { continue }
            guard policy.shared.contains(name) else {
                plan.unknown[name] = entry
                continue
            }
            if applied[name] == entry.stamp { continue }
            let now = current(name)
            if now.value == entry.value { continue }
            if entry.clock.isZero, !now.isDefault { continue }
            if policy.holds(name, from: now.value, to: entry.value) {
                plan.held[name] = entry
            } else {
                plan.apply[name] = entry
            }
        }
        return plan
    }

    public var isEmpty: Bool { apply.isEmpty && held.isEmpty && revert.isEmpty }
}
