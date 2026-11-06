import Foundation

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// Shared preferences (Track S, S2: hydrangea/docs/HYDRANGEA_SHARED_STATE_S_PLAN.md §5). The owner's
// app preferences are the same on every Mac. This file is the schema-blind part: one record per
// Mac, keyed by its device ID, holding a map from a preference key to a value and the stamp it was
// written under. The SDK never learns what a key means; the host names the keys, decides which
// travel, which of them widen agent authority and wait for a confirmation, and keeps every
// per-device key out of a record by never putting it in one.
//
// The per-key map is the engine of `SharedProjectSettings.swift` reused as it is: the same entry
// (value, hybrid clock, device, incarnation), the same merge rule and bootstrap rule, the same
// policy and apply plan. Only the shape around it differs: S3 holds one record per repo and
// matches it by identity; S2 holds one record per Mac, so there is no identity to match and the
// per-key fold runs across every record held.
//
// It rides the live-view mechanism under `org.hydrangea.shared.values` (no `ClientMsg`/`HostMsg`
// kind, so `protocol-abi` is untouched). Byte-exact vectors live in `fixtures/shared-values/v1/`.

// MARK: - Namespace and frames

public enum SharedPreferencesChannel {
    public static let namespace = "org.hydrangea.shared.values"
    public static let currentVersion = 1
    /// Records one `append` page carries at most, however small they are; a page is also bounded
    /// in bytes (`pageBytes(relayed:)`).
    public static let maxRecordsPerPage = 16
    /// The most records one snapshot carries. A Mac relays the records of the Macs it knows, a
    /// handful; the bound keeps a hostile or broken peer from making a receiver page without end.
    public static let maxRecords = 64
    /// The most records a ledger holds. Past it the record seen least recently is evicted; this
    /// Mac's own never is.
    public static let maxHeldRecords = 64
    /// The most keys a received record may carry. Excess entries are dropped on receipt.
    public static let maxKeysPerRecord = 512
    /// The most UTF-8 bytes one preference key may be.
    public static let maxKeyBytes = 256
    /// The most UTF-8 bytes one string value may carry; a longer one is dropped on receipt.
    public static let maxStringValueBytes = SharedProjectSettingsChannel.maxStringValueBytes

    /// The bytes one page's blob may take on a path of this class (`SharedProjectSettingsChannel`).
    public static func pageBytes(relayed: Bool) -> Int {
        SharedProjectSettingsChannel.pageBytes(relayed: relayed)
    }
}

/// The `viewOpen.params`. Additive keys are ignored by an older producer.
public struct SharedPreferencesParams: Sendable, Codable, Equatable {
    public let channelVersion: Int

    public init(channelVersion: Int = SharedPreferencesChannel.currentVersion) {
        self.channelVersion = channelVersion
    }
}

/// The `replace` frame body that starts (or restarts) a snapshot: how many records the pages carry
/// and their digest, so a consumer can tell a complete snapshot from a cut one.
public struct SharedPreferencesHeader: Sendable, Codable, Equatable {
    public let count: Int
    public let digest: String

    public init(count: Int, digest: String) {
        self.count = count
        self.digest = digest
    }
}

/// An `append` frame body: where the page's records (a JSON array in the frame's `blob`) start.
public struct SharedPreferencesPage: Sendable, Codable, Equatable {
    public let offset: Int

    public init(offset: Int) { self.offset = offset }
}

// MARK: - Record

/// One Mac's shared preferences: a per-key map under the entries' own stamps. A Mac publishes its
/// own record and relays the records it holds of other Macs, each under the writer's stamps, so a
/// third Mac that missed the writer still converges. The record key is the writer's device ID.
public struct SharedPreferencesRecord: Sendable, Codable, Equatable {
    public static let currentVersion = 1

    public var v: Int
    /// The Mac that wrote the entries (its device ID): the record's key.
    public var device: String
    public var values: [String: SharedProjectSettingsEntry]

    public init(
        device: String, values: [String: SharedProjectSettingsEntry] = [:],
        version: Int = SharedPreferencesRecord.currentVersion
    ) {
        self.v = version
        self.device = device
        self.values = values
    }

    public var key: String { device }

    private enum CodingKeys: String, CodingKey {
        case v, device, values
    }

    // Forward-compatible: a newer version's additive keys are ignored, and an entry that does not
    // decode is dropped on its own instead of failing the record. Reading is not folding: the
    // ledger leaves out a record of a newer `v`, and the page codec an entry carrying a key this
    // build lacks, so this Mac never relays under the writer's stamp a copy it cut.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decodeIfPresent(Int.self, forKey: .v) ?? Self.currentVersion
        device = try c.decode(String.self, forKey: .device)
        var kept: [String: SharedProjectSettingsEntry] = [:]
        if let raw = try c.decodeIfPresent([String: LossyEntry].self, forKey: .values) {
            for (name, entry) in raw {
                if let entry = entry.entry { kept[name] = entry }
            }
        }
        values = kept
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(v, forKey: .v)
        try c.encode(device, forKey: .device)
        try c.encode(values, forKey: .values)
    }

    private struct LossyEntry: Decodable {
        let entry: SharedProjectSettingsEntry?
        init(from decoder: Decoder) throws {
            entry = try? SharedProjectSettingsEntry(from: decoder)
        }
    }

    /// A copy with the receive-side bounds applied: keys past the cap or too long, over-long
    /// strings and non-finite numbers are dropped. The producer's own record is never trimmed.
    func bounded() -> SharedPreferencesRecord {
        var copy = self
        copy.values = Dictionary(
            uniqueKeysWithValues: values.sorted { $0.key < $1.key }
                .filter {
                    !$0.key.isEmpty && $0.key.utf8.count <= SharedPreferencesChannel.maxKeyBytes
                        && $0.value.stringBytes <= SharedPreferencesChannel.maxStringValueBytes
                        && $0.value.isFinite
                }
                .prefix(SharedPreferencesChannel.maxKeysPerRecord)
                .map { ($0.key, $0.value) })
        return copy
    }
}

// MARK: - Codec

/// The record codec and the snapshot digest. Records ride a page's blob as a JSON array.
public enum SharedPreferencesCodec {
    public static func encodeRecords(_ records: [SharedPreferencesRecord]) throws -> Data {
        try ProtocolJSON.encode(records)
    }

    /// Decodes a page: `decodePage(_:)`'s records.
    public static func decodeRecords(_ blob: Data) -> [SharedPreferencesRecord]? {
        decodePage(blob)?.records
    }

    /// Decodes a page. A record that does not decode, or names no device, is skipped; the rest are
    /// kept and bounded. An entry carrying a key this build does not know is left out: folded and
    /// relayed under its stamp without that key, a third Mac would take the cut copy for the
    /// writer's. Returns nil when the blob is not a JSON array at all.
    public static func decodePage(_ blob: Data) -> SharedPreferencesDecodedPage? {
        guard let raw = try? ProtocolJSON.decode([LossyRecord].self, from: blob) else { return nil }
        var page = SharedPreferencesDecodedPage(count: raw.count)
        for element in raw {
            guard var record = element.record, !record.device.isEmpty else {
                page.unreadable += 1
                continue
            }
            for name in element.unknownKeyEntries { record.values[name] = nil }
            record = record.bounded()
            page.dropped += max(0, element.entryCount - record.values.count)
            page.records.append(record)
        }
        return page
    }

    private struct LossyRecord: Decodable {
        let record: SharedPreferencesRecord?
        /// The entries the record's `values` object held, readable or not.
        let entryCount: Int
        /// The keys whose entry carries a field `SharedProjectSettingsEntry` does not have.
        let unknownKeyEntries: [String]

        private enum Keys: String, CodingKey { case values }

        init(from decoder: Decoder) throws {
            record = try? SharedPreferencesRecord(from: decoder)
            let raw = (try? decoder.container(keyedBy: Keys.self))
                .flatMap { try? $0.decodeIfPresent([String: JSONValue].self, forKey: .values) }
                ?? [:]
            entryCount = raw.count
            unknownKeyEntries = raw.compactMap { name, value in
                guard case .object(let entry) = value,
                    !Set(entry.keys).isSubset(of: SharedProjectSettingsEntry.knownKeys)
                else { return nil }
                return name
            }
        }
    }

    /// Lowercase hex SHA-256 over `hydrangea-shared-values-v1\n` and each record's canonical JSON
    /// as a netstring, in device order.
    public static func digest(_ records: [SharedPreferencesRecord]) -> String {
        var bytes = Data("hydrangea-shared-values-v1\n".utf8)
        for record in records.sorted(by: { $0.device < $1.device }) {
            let encoded = (try? ProtocolJSON.encode(record)) ?? Data()
            bytes.append(Data("\(encoded.count):".utf8))
            bytes.append(encoded)
            bytes.append(Data(",".utf8))
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    public static func header(for records: [SharedPreferencesRecord]) -> SharedPreferencesHeader {
        SharedPreferencesHeader(count: records.count, digest: digest(records))
    }

    /// Splits `records` into pages whose encoded blob stays under `maxBytes` (a single record over
    /// it gets a page of its own), in device order.
    public static func pages(
        _ records: [SharedPreferencesRecord], maxBytes: Int
    ) -> [(offset: Int, blob: Data)] {
        let sorted = records.sorted { $0.device < $1.device }
        var pages: [(Int, Data)] = []
        var start = 0
        while start < sorted.count {
            var end = start + 1
            while end < sorted.count,
                end - start < SharedPreferencesChannel.maxRecordsPerPage,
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
public struct SharedPreferencesDecodedPage: Sendable, Equatable {
    /// The records to fold: decoded, bounded, and without the entries this build cannot fold.
    public var records: [SharedPreferencesRecord] = []
    /// How many records the page's array held, unreadable ones included: the next page starts
    /// this far on, whatever this build could read.
    public var count: Int
    /// Records that did not decode, or named no device.
    public var unreadable = 0
    /// Entries left out of the records kept: unreadable, past the key cap, over the string bound,
    /// holding a non-finite number, or carrying a key this build does not know.
    public var dropped = 0

    public init(count: Int) { self.count = count }
}

// MARK: - Ledger

/// This Mac's view of the shared preferences: one record per Mac (its own writes, and the newest it
/// has adopted of every other Mac, under the writers' original stamps), and the clock. Pure and
/// schema-blind; the host persists it and feeds it edits and incoming records.
public struct SharedPreferencesLedger: Sendable, Codable, Equatable {
    public var records: [String: SharedPreferencesRecord]
    public var clock: SharedStateClockSource
    /// When each record was last written here or received (wall milliseconds): the order eviction
    /// past `maxHeldRecords` follows. The record this Mac wrote is pinned at `Int64.max`.
    public var lastSeen: [String: Int64]

    public init(
        records: [String: SharedPreferencesRecord] = [:],
        clock: SharedStateClockSource = SharedStateClockSource(), lastSeen: [String: Int64] = [:]
    ) {
        self.records = records
        self.clock = clock
        self.lastSeen = lastSeen
    }

    private enum CodingKeys: String, CodingKey {
        case records, clock, lastSeen
    }

    // Lenient: a state written before a property existed still reads.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        records = try c.decodeIfPresent([String: SharedPreferencesRecord].self, forKey: .records) ?? [:]
        clock = try c.decodeIfPresent(SharedStateClockSource.self, forKey: .clock) ?? SharedStateClockSource()
        lastSeen = try c.decodeIfPresent([String: Int64].self, forKey: .lastSeen) ?? [:]
    }

    /// A user-facing edit: stamp every key of `values` that the policy shares and whose value
    /// differs from this Mac's held entry (a `null` is a tombstone, so a reset reaches the other
    /// Mac). Keys outside `policy.shared` are ignored, so a per-device key never travels. Returns
    /// the keys that took a new stamp.
    @discardableResult
    public mutating func publish(
        values: [String: JSONValue], policy: SharedProjectSettingsPolicy, device: String,
        incarnation: String, nowMS: Int64
    ) -> [String] {
        var record = records[device] ?? SharedPreferencesRecord(device: device)
        var changed: [String] = []
        for name in values.keys.sorted() where policy.shared.contains(name) {
            let value = values[name] ?? .null
            if let held = record.values[name], held.value == value { continue }
            record.values[name] = SharedProjectSettingsEntry(
                value: value, clock: clock.tick(nowMS: nowMS), device: device,
                incarnation: incarnation)
            changed.append(name)
        }
        if !changed.isEmpty || records[device] == nil { write(record) }
        return changed
    }

    /// Pre-existing local state enters at clock zero, for the keys this Mac holds no entry for.
    @discardableResult
    public mutating func seed(
        values: [String: JSONValue], policy: SharedProjectSettingsPolicy, device: String,
        incarnation: String
    ) -> [String] {
        var record = records[device] ?? SharedPreferencesRecord(device: device)
        var seeded: [String] = []
        for name in values.keys.sorted()
        where policy.shared.contains(name) && record.values[name] == nil {
            record.values[name] = SharedProjectSettingsEntry(
                value: values[name] ?? .null, clock: .zero, device: device,
                incarnation: incarnation)
            seeded.append(name)
        }
        if !seeded.isEmpty { write(record) }
        return seeded
    }

    /// Fold in records this Mac (`device`, this install's `incarnation`) received at wall time
    /// `nowMS`. Per key the entry that orders later wins, and a record for a Mac not held is
    /// adopted whole. Left out instead:
    ///
    /// - a record of a newer `v`: it could not be relayed whole. It waits for a build that reads it.
    /// - from a record naming this Mac, the entries this install wrote: it holds them already, and
    ///   a stale copy coming back must not replace them. An entry an earlier install of this Mac
    ///   wrote (another incarnation: its state was reset, unreadable, or reinstalled under the
    ///   same device ID) is folded into this Mac's record by the same rule, so the Mac converges
    ///   with what the others hold of it. With no `incarnation` the whole record is left out.
    ///   Either way its clocks are observed, so this Mac's next write orders after what it wrote
    ///   before.
    /// - an entry stamped past the clock bound (`SharedStateClock.isWithinBounds`). The clock
    ///   advances past every other stamp seen, so never past the bound.
    ///
    /// The bootstrap rule is `SharedProjectSettingsMerge.takes`: a clock-zero entry fills a key its
    /// writer's record does not hold, and never replaces one. Which Mac's clock-zero value a key
    /// takes is decided across records (`winners`, `contestedKeys`), not here. Past
    /// `maxHeldRecords` the records seen least recently are evicted, never this Mac's own.
    @discardableResult
    public mutating func absorb(
        _ incoming: [SharedPreferencesRecord], nowMS: Int64, device: String,
        incarnation: String? = nil
    ) -> SharedPreferencesAbsorbReport {
        var report = SharedPreferencesAbsorbReport()
        for var record in incoming where !record.device.isEmpty {
            let key = record.device
            guard record.v <= SharedPreferencesRecord.currentVersion else {
                report.newer.append(key)
                continue
            }
            record = record.bounded()
            for (name, entry) in record.values.sorted(by: { $0.key < $1.key })
            where !entry.clock.isWithinBounds(nowMS: nowMS) {
                record.values[name] = nil
                report.outOfBounds.append(SharedPreferencesKeyRef(device: key, key: name))
            }
            for entry in record.values.values { clock.observe(entry.clock) }
            guard key != device else {
                report.own += 1
                // Only what an earlier install of this Mac wrote is folded.
                guard let incarnation else { continue }
                let earlier = record.values.filter {
                    $0.value.device == device && $0.value.incarnation != incarnation
                }
                var own = records[key] ?? SharedPreferencesRecord(device: key)
                if Self.fold(earlier, into: &own) {
                    write(own)
                    report.changed.append(key)
                }
                continue
            }
            see(key, nowMS: nowMS)
            guard var held = records[key] else {
                records[key] = record
                report.changed.append(key)
                continue
            }
            if Self.fold(record.values, into: &held) {
                records[key] = held
                report.changed.append(key)
            }
        }
        report.evicted = evict(keeping: device)
        return report
    }

    /// Fold `entries` into `record` per key (`SharedProjectSettingsMerge.takes`). True when any
    /// entry changed.
    private static func fold(
        _ entries: [String: SharedProjectSettingsEntry], into record: inout SharedPreferencesRecord
    ) -> Bool {
        var changed = false
        for (name, entry) in entries.sorted(by: { $0.key < $1.key }) {
            let local = record.values[name]
            if SharedProjectSettingsMerge.takes(incoming: entry, over: local), local != entry {
                record.values[name] = entry
                changed = true
            }
        }
        return changed
    }

    /// The records this Mac publishes, in device order: its own and the ones it relays.
    public var published: [SharedPreferencesRecord] {
        records.values.sorted { $0.device < $1.device }
    }

    /// The newest entry per key across every held record, with the bootstrap rule applied: a key
    /// no record stamps takes the clock-zero value the records agree on, and none when two
    /// propose different ones (`SharedProjectSettingsMerge.newestPerField`).
    public var winners: [String: SharedProjectSettingsEntry] {
        SharedProjectSettingsMerge.newestPerField(maps: published.map(\.values))
    }

    /// The keys left unset by the bootstrap rule: no stamped value anywhere, and two different
    /// clock-zero values proposed.
    public var contestedKeys: Set<String> {
        let held = winners
        var proposed: [String: JSONValue] = [:]
        var result = Set<String>()
        for record in published {
            for (name, entry) in record.values where entry.clock.isZero {
                if let value = proposed[name], value != entry.value {
                    result.insert(name)
                } else {
                    proposed[name] = entry.value
                }
            }
        }
        return result.filter { held[$0] == nil }
    }

    /// Store the record this Mac wrote: pinned against eviction.
    private mutating func write(_ record: SharedPreferencesRecord) {
        records[record.device] = record
        lastSeen[record.device] = Int64.max
    }

    private mutating func see(_ key: String, nowMS: Int64) {
        guard lastSeen[key] != Int64.max else { return }
        lastSeen[key] = max(lastSeen[key] ?? 0, nowMS)
    }

    /// Evict past `maxHeldRecords`, the least recently seen first (ties by key). The record of
    /// `device`, this Mac, is never evicted.
    private mutating func evict(keeping device: String) -> [String] {
        let excess = records.count - SharedPreferencesChannel.maxHeldRecords
        guard excess > 0 else { return [] }
        let victims = records.keys.filter { $0 != device && lastSeen[$0] != Int64.max }
            .sorted { (lastSeen[$0] ?? 0, $0) < (lastSeen[$1] ?? 0, $1) }
            .prefix(excess)
        for key in victims {
            records[key] = nil
            lastSeen[key] = nil
        }
        return Array(victims)
    }
}

/// What one `SharedPreferencesLedger.absorb` did, for the host's log.
public struct SharedPreferencesAbsorbReport: Sendable, Equatable {
    /// The device IDs of records that changed.
    public var changed: [String] = []
    /// Device IDs of records of a newer `v`: not folded.
    public var newer: [String] = []
    /// Records that named this Mac: left out, bar what an earlier install of it wrote.
    public var own = 0
    /// Entries dropped for a stamp past the clock bound.
    public var outOfBounds: [SharedPreferencesKeyRef] = []
    /// Device IDs evicted past `maxHeldRecords`.
    public var evicted: [String] = []

    public init() {}
}

/// One key of one Mac's record.
public struct SharedPreferencesKeyRef: Sendable, Hashable {
    public var device: String
    public var key: String

    public init(device: String, key: String) {
        self.device = device
        self.key = key
    }
}
