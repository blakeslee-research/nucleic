import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaCore

#if os(macOS) || os(Linux)

/// OPT-1.2 W2: the metadata database (schema v1) and its equivalence with the JSON files it will
/// replace. Nothing here touches the real home, data root or control base: every test works in its
/// own folder under the system temporary directory (the large fixtures under
/// `HYDRANGEA_META_FIXTURE_DIR`) and removes it.
@Suite("HydrangeaShardMetaDatabase")
struct HydrangeaShardMetaDatabaseTests {
    typealias Meta = HydrangeaShardMetaDatabase
    typealias Heads = Meta.Heads

    // MARK: Support

    private final class Folder {
        let url: URL
        var path: String { url.path }

        init() throws {
            url = FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-meta-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }

        var database: String { url.appendingPathComponent(Meta.fileName).path }
        func cleanup() { try? FileManager.default.removeItem(at: url) }
    }

    /// A fresh database in its own folder. A connection that shares its file with readers must pass a
    /// busy-wait budget (W1's finding), so every test connection does.
    private func withDatabase<T>(_ body: (Meta, Folder) throws -> T) throws -> T {
        let folder = try Folder()
        defer { folder.cleanup() }
        let meta = try Meta.open(
            path: folder.database, options: .init(busyTimeoutMilliseconds: 5000))
        defer { meta.close() }
        return try body(meta, folder)
    }

    private let project = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
    private let otherProject = UUID(uuidString: "99999999-2222-4333-8444-555555555555")!

    private func hex(_ number: UInt64) -> String { String(format: "%064llx", number) }

    private func streamKey(
        _ stream: HydrangeaStreamKind, session: String? = nil, project: UUID? = nil
    ) -> HydrangeaStreamKey {
        HydrangeaStreamKey(projectUUID: project ?? self.project, stream: stream, sessionID: session)
    }

    private func head(
        _ stream: HydrangeaStreamKind, session: String? = nil, manifest: String, generation: UInt64 = 1,
        seq: UInt64 = 1, owner: String? = nil, keyGeneration: UInt64? = nil, keyMissing: Bool = false,
        retention: HydrangeaHeadRetention? = nil
    ) -> HydrangeaHead {
        HydrangeaHead(
            key: streamKey(stream, session: session), manifestID: manifest, ownerGeneration: generation,
            snapshotSeq: seq, keyMissing: keyMissing, retention: retention, ownerDeviceID: owner,
            keyGeneration: keyGeneration)
    }

    private func root(
        _ id: String, generation: UInt64 = 1, seq: UInt64 = 1, successor: String
    ) -> HydrangeaRetainedRestoreRoot {
        HydrangeaRetainedRestoreRoot(
            manifestID: id, ownerGeneration: generation, snapshotSeq: seq,
            successorCheckpointManifestID: successor)
    }

    private func headsMap(_ heads: [HydrangeaHead]) -> Heads {
        Dictionary(uniqueKeysWithValues: heads.map { (HydrangeaStoredHeadKey(head: $0), $0) })
    }

    private func record(
        _ id: String, generation: UInt64 = 1, seq: UInt64 = 1, successor: String,
        state: HydrangeaRetainedRootState = .active
    ) -> HydrangeaRetainedRootRecord {
        HydrangeaRetainedRootRecord(
            root: root(id, generation: generation, seq: seq, successor: successor), state: state)
    }

    // MARK: Schema

    @Test func theSchemaIsCreatedStampedAndReopened() throws {
        let folder = try Folder()
        defer { folder.cleanup() }
        let first = try Meta.open(path: folder.database)
        #expect(try first.connection.userVersion() == Meta.schemaVersion)
        #expect(
            try first.connection.scalar("PRAGMA application_id") == .integer(Int64(Meta.applicationID)))
        let names = Set(
            try first.connection.query("SELECT name FROM sqlite_master", []) { try $0.text(0) })
        for expected in Meta.expectedObjects { #expect(names.contains(expected), "\(expected)") }
        #expect(try first.connection.integrityCheck().isOK)
        first.close()
        let second = try Meta.open(path: folder.database)
        #expect(try second.connection.userVersion() == 1)
        second.close()
        // Read-only open of an existing database works and cannot write.
        let reader = try Meta.open(path: folder.database, options: .init(readOnly: true))
        #expect(try reader.knownProjects().isEmpty)
        #expect(throws: HydrangeaSQLiteError.self) { try reader.ensureProject(project) }
        reader.close()
    }

    @Test func aNewerSchemaIsRefusedAndNotTouched() throws {
        let folder = try Folder()
        defer { folder.cleanup() }
        let raw = try HydrangeaSQLiteDatabase.open(path: folder.database)
        try raw.run("CREATE TABLE something(x)")
        try raw.setUserVersion(2)
        raw.close()
        #expect(throws: HydrangeaShardMetaError.newerSchema(found: 2, supported: 1)) {
            _ = try Meta.open(path: folder.database)
        }
        let after = try HydrangeaSQLiteDatabase.open(path: folder.database)
        #expect(try after.userVersion() == 2)
        #expect(
            try after.query("SELECT name FROM sqlite_master", []) { try $0.text(0) } == ["something"])
        after.close()
    }

    @Test func aForeignDatabaseIsRefused() throws {
        // Tables but no version: not ours, and not given a schema.
        let folder = try Folder()
        defer { folder.cleanup() }
        let raw = try HydrangeaSQLiteDatabase.open(path: folder.database)
        try raw.run("CREATE TABLE heads(x)")
        raw.close()
        #expect(throws: HydrangeaShardMetaError.self) { _ = try Meta.open(path: folder.database) }
        // Version 1 but another application id.
        let other = try Folder()
        defer { other.cleanup() }
        let db = try HydrangeaSQLiteDatabase.open(path: other.database)
        try db.setUserVersion(1)
        db.close()
        #expect(throws: HydrangeaShardMetaError.self) { _ = try Meta.open(path: other.database) }
    }

    @Test func aMissingTableIsDamage() throws {
        let folder = try Folder()
        defer { folder.cleanup() }
        let meta = try Meta.open(path: folder.database)
        try meta.connection.run("DROP INDEX manifest_shards_shard")
        meta.close()
        #expect(throws: HydrangeaShardMetaError.schemaDamaged("missing manifest_shards_shard")) {
            _ = try Meta.open(path: folder.database)
        }
    }

    // MARK: Heads

    private func exerciseHeads(_ meta: Meta, _ value: Heads, evicting: Bool = false) throws {
        try meta.replaceHeads(project: project, evicting: evicting, with: value)
        #expect(try meta.readHeads(project: project, evicting: evicting) == value)
        // The JSON the database value encodes to equals the JSON of the original value, key by key.
        let original = try HydrangeaShardMetaJSON.canonicalHeads(value)
        let reencoded = try HydrangeaShardMetaJSON.canonicalHeads(
            try meta.readHeads(project: project, evicting: evicting))
        #expect(original == reencoded)
        #expect(try HydrangeaShardMetaJSON.differences(original: original, reencoded: reencoded).isEmpty)
    }

    @Test func headsRoundTripOnEdgeValues() throws {
        try withDatabase { meta, _ in
            // Empty.
            try exerciseHeads(meta, [:])
            let maxed = head(
                .worktreeSnapshot, manifest: hex(1), generation: .max, seq: .max, owner: "writer-a",
                keyGeneration: .max, keyMissing: true,
                retention: HydrangeaHeadRetention(
                    v: 2,
                    retainedRestoreRoots: [
                        root(hex(2), generation: .max, seq: .max, successor: hex(3)),
                        root("NOT-CANONICAL-ID", generation: 1, seq: 1, successor: hex(4)),
                    ], retainedRestoreRootCount: Int.max, retainedRestoreRootsDigest: "sha256:abc"))
            let value = headsMap([
                maxed,
                // Retention absent (unknown) vs present-and-empty (known-empty) are different values.
                head(.history, manifest: hex(5), owner: "writer-a", retention: nil),
                head(.history, manifest: hex(6), owner: "writer-b", retention: HydrangeaHeadRetention(retainedRestoreRoots: [])),
                // A writer-discriminated head with NO owner (the legacy keyless lane).
                head(.worktreeSnapshot, manifest: hex(7)),
                // A session head that carries an owner device: the owner is not part of its key.
                head(.nativeTranscript, session: "session-é-日本", manifest: hex(8), owner: "writer-a"),
                head(.nativeTranscript, session: "session-2", manifest: "UPPER-CASE-ID-ISH", owner: nil),
                head(.lock, manifest: hex(9)),
                head(.trace, session: "trace-1", manifest: hex(10), keyGeneration: 1),
                head(.nativeTranscript, session: "s-nul\u{0}-inside", manifest: hex(11)),
            ])
            #expect(value.count == 9)
            try exerciseHeads(meta, value)
            // Every UInt64 survived.
            let back = try meta.readHeads(project: project)
            let stored = try #require(back[HydrangeaStoredHeadKey(head: maxed)])
            #expect(stored.ownerGeneration == UInt64.max && stored.snapshotSeq == UInt64.max)
            #expect(stored.keyGeneration == UInt64.max)
            #expect(stored.retention?.retainedRestoreRoots.first?.ownerGeneration == UInt64.max)
            // The legacy projection of the key: stored key writer == head owner for lanes.
            #expect(back.keys.contains(HydrangeaStoredHeadKey(streamKey: streamKey(.worktreeSnapshot), writerDeviceID: "writer-a")))
        }
    }

    @Test func theEvictingSideIsSeparateAndPresenceIsRemembered() throws {
        try withDatabase { meta, _ in
            let live = headsMap([head(.nativeTranscript, session: "s", manifest: hex(1))])
            let parked = headsMap([head(.nativeTranscript, session: "s", manifest: hex(2))])
            try exerciseHeads(meta, live)
            #expect(try meta.evictingHeadsPresent(project: project) == false)
            try exerciseHeads(meta, parked, evicting: true)
            #expect(try meta.evictingHeadsPresent(project: project))
            #expect(try meta.readHeads(project: project) == live)
            // An EMPTY sidecar is present; a removed one is absent.
            try exerciseHeads(meta, [:], evicting: true)
            #expect(try meta.evictingHeadsPresent(project: project))
            try meta.removeEvictingHeads(project: project)
            #expect(try meta.evictingHeadsPresent(project: project) == false)
            #expect(try meta.readHeads(project: project, evicting: true).isEmpty)
            #expect(try meta.readHeads(project: project) == live)
            try meta.markEvictingHeadsPresent(project: project)
            #expect(try meta.evictingHeadsPresent(project: project))
        }
    }

    @Test func anotherProjectsRowsAreNeverRead() throws {
        try withDatabase { meta, _ in
            let mine = headsMap([head(.nativeTranscript, session: "s", manifest: hex(1))])
            try meta.replaceHeads(project: project, with: mine)
            let theirs = HydrangeaHead(
                key: streamKey(.nativeTranscript, session: "s", project: otherProject),
                manifestID: hex(2), ownerGeneration: 1, snapshotSeq: 1)
            try meta.replaceHeads(
                project: otherProject, with: [HydrangeaStoredHeadKey(head: theirs): theirs])
            #expect(try meta.readHeads(project: project) == mine)
            #expect(try meta.readHeads(project: otherProject).values.first == theirs)
            #expect(Set(try meta.knownProjects()) == [project, otherProject])
            #expect(try meta.readHeads(project: UUID()).isEmpty)
        }
    }

    // MARK: Retention ledger

    private func page(
        _ stream: HydrangeaStreamKind, session: String? = nil, writer: String? = nil,
        stamp: HydrangeaRetentionHeadStamp? = nil, advertised: [String] = [],
        records: [HydrangeaRetainedRootRecord] = [], gap: Bool = false
    ) -> HydrangeaRetentionStreamLedger {
        HydrangeaRetentionStreamLedger(
            key: streamKey(stream, session: session), head: stamp, advertisedRoots: advertised,
            ledger: records, legacyWriterGap: gap, writerDeviceID: writer)
    }

    private func exerciseLedger(_ meta: Meta, _ value: HydrangeaRetentionLedger?) throws {
        try meta.replaceRetentionLedger(project: project, with: value)
        let back = try meta.readRetentionLedger(project: project)
        #expect(back == value)
        if let value, let back {
            let original = try HydrangeaShardMetaJSON.canonicalLedger(value)
            let reencoded = try HydrangeaShardMetaJSON.canonicalLedger(back)
            #expect(original == reencoded)
            #expect(try HydrangeaShardMetaJSON.differences(original: original, reencoded: reencoded).isEmpty)
        }
    }

    @Test func aLedgerRoundTripsAbsentVersusEmptyAndInItsOwnOrder() throws {
        try withDatabase { meta, _ in
            // Absent is not empty.
            #expect(try meta.readRetentionLedger(project: project) == nil)
            try exerciseLedger(meta, nil)
            try exerciseLedger(meta, HydrangeaRetentionLedger(streams: []))
            #expect(try meta.readRetentionLedger(project: project) != nil)
            // Pages in a NON-canonical order, records in a non-canonical order, advertised in an order
            // and with a repeat: all kept exactly.
            let pageA = page(
                .worktreeSnapshot, writer: "writer-b",
                stamp: HydrangeaRetentionHeadStamp(manifestID: hex(1), ownerGeneration: .max, snapshotSeq: .max),
                advertised: [hex(9), hex(8), hex(9)],
                records: [
                    record(hex(9), generation: .max, seq: .max, successor: hex(30), state: .retired),
                    record(hex(8), generation: 1, seq: 1, successor: "exotic successor", state: .legacyPreserved),
                    record("UPPER-ID", generation: 0, seq: 0, successor: hex(31), state: .retirementEligible),
                    record(hex(7), successor: hex(32), state: .active),
                ], gap: true)
            let pageB = page(.worktreeSnapshot, writer: "writer-a")
            let pageC = page(.history, writer: nil)
            let pageD = page(.nativeTranscript, session: "session-ñ", advertised: [hex(1)])
            let pageE = page(.lock)
            let value = HydrangeaRetentionLedger(streams: [pageD, pageA, pageE, pageC, pageB])
            try exerciseLedger(meta, value)
            let back = try #require(try meta.readRetentionLedger(project: project))
            #expect(back.streams.map(\.storedHeadKey) == value.streams.map(\.storedHeadKey))
            // Single page read.
            let single = try meta.readRetentionPage(project: project, key: pageA.storedHeadKey)
            #expect(single == pageA)
            #expect(try meta.readRetentionPage(project: project, key: HydrangeaStoredHeadKey(streamKey: streamKey(.lock, session: "no"))) == nil)
            // A ledger removed.
            try exerciseLedger(meta, nil)
            #expect(try meta.readRetentionLedger(project: project) == nil)
        }
    }

    // MARK: Writer epochs, usage account, eviction journal

    @Test func writerEpochsRoundTrip() throws {
        try withDatabase { meta, _ in
            #expect(try meta.readWriterEpochs(project: project).isEmpty)
            let records: [String: HydrangeaWriterEpochRecord] = [
                "writer-a": .init(projectUUID: project, writerDeviceID: "writer-a", ownerGeneration: .max, updatedAtMs: .max),
                "writer-b": .init(projectUUID: project, writerDeviceID: "writer-b", ownerGeneration: 1, updatedAtMs: 0),
                "é": .init(projectUUID: project, writerDeviceID: "é", ownerGeneration: 7, updatedAtMs: 1_752_000_000_000),
            ]
            try meta.replaceWriterEpochs(project: project, with: records)
            #expect(try meta.readWriterEpochs(project: project) == records)
            let original = try HydrangeaShardMetaJSON.canonicalWriterEpochs(records)
            let reencoded = try HydrangeaShardMetaJSON.canonicalWriterEpochs(
                try meta.readWriterEpochs(project: project))
            #expect(original == reencoded)
            var changed = records
            changed["writer-b"] = .init(projectUUID: project, writerDeviceID: "writer-b", ownerGeneration: 2, updatedAtMs: 5)
            changed["writer-a"] = nil
            try meta.replaceWriterEpochs(project: project, with: changed)
            #expect(try meta.readWriterEpochs(project: project) == changed)
        }
    }

    private func usageAccount(project: UUID, measuredAt: Date) -> HydrangeaPersistedUsageAccount {
        HydrangeaPersistedUsageAccount(
            version: 1, project: project, measuredAt: measuredAt, files: Int.max, totalBytes: .max,
            blobBytes: .max - 1, shardCount: 3, manifestCount: 2, quarantinedCount: 0,
            fingerprint: HydrangeaUsageFingerprint(
                formatVersion: 1, rootEntries: 4,
                directories: [
                    .init(name: "manifests", present: true, mtime: 1_752_000_123.456789, entries: 12),
                    .init(name: "quarantine", present: false, mtime: 0, entries: 0),
                ]),
            unverifiedGenerations: nil)
    }

    @Test func theUsageAccountRoundTripsAsTheFileEncodesIt() throws {
        try withDatabase { meta, _ in
            #expect(try meta.readUsageAccount(project: project) == nil)
            // Whole seconds: the file's ISO-8601 dates carry no fraction, so that is what a value
            // loaded from the file has.
            let account = usageAccount(
                project: project, measuredAt: Date(timeIntervalSince1970: 1_752_000_000))
            try meta.writeUsageAccount(project: project, account)
            #expect(try meta.readUsageAccount(project: project) == account)
            let original = try HydrangeaShardMetaJSON.canonicalUsageAccount(account)
            let back = try #require(try meta.readUsageAccount(project: project))
            #expect(try HydrangeaShardMetaJSON.canonicalUsageAccount(back) == original)
            // `unverifiedGenerations` absent and 0 are different values and stay different.
            var withGeneration = account
            withGeneration.unverifiedGenerations = 0
            try meta.writeUsageAccount(project: project, withGeneration)
            #expect(try meta.readUsageAccount(project: project)?.unverifiedGenerations == 0)
            // A fraction of a second is dropped exactly as the file drops it: the database answers
            // what decoding the file's bytes answers.
            var fractional = account
            fractional.measuredAt = Date(timeIntervalSince1970: 1_752_000_000.75)
            try meta.writeUsageAccount(project: project, fractional)
            let viaFile = try Meta.usageDecoder().decode(
                HydrangeaPersistedUsageAccount.self,
                from: try HydrangeaShardMetaJSON.canonicalUsageAccount(fractional))
            #expect(try meta.readUsageAccount(project: project) == viaFile)
            // Another project's account is refused, and removal works.
            #expect(throws: HydrangeaShardMetaError.self) {
                try meta.writeUsageAccount(project: otherProject, account)
            }
            try meta.writeUsageAccount(project: project, nil)
            #expect(try meta.readUsageAccount(project: project) == nil)
        }
    }

    private func evictionRecord(
        _ state: HydrangeaEvictionRecord.State, project: UUID, preparedAt: Double,
        completedAt: Double? = nil, bytesFreed: UInt64? = nil, backfilledAt: Double? = nil
    ) -> HydrangeaEvictionRecord {
        HydrangeaEvictionRecord(
            id: UUID(), projectUUID: project, preparedAt: Date(timeIntervalSinceReferenceDate: preparedAt),
            completedAt: completedAt.map { Date(timeIntervalSinceReferenceDate: $0) }, bytesBefore: .max,
            bytesFreed: bytesFreed, state: state,
            backfilledAt: backfilledAt.map { Date(timeIntervalSinceReferenceDate: $0) })
    }

    @Test func theEvictionJournalRoundTripsAbsentVersusEmptyAndWithExactDates() throws {
        try withDatabase { meta, _ in
            #expect(try meta.readEvictionHistory() == nil)
            try meta.replaceEvictionHistory(with: HydrangeaEvictionHistory(v: 1, records: []))
            #expect(try meta.readEvictionHistory() == HydrangeaEvictionHistory(v: 1, records: []))
            var rng = SplitMix64(state: 77)
            var records: [HydrangeaEvictionRecord] = []
            for _ in 0..<40 {
                // Doubles with a full mantissa: the JSON text must round-trip them exactly.
                let prepared = Double(bitPattern: 0x4000_0000_0000_0000 | (rng.next() >> 14)) / 1e3
                let completed = prepared + Double(rng.next() % 100_000) / 7
                records.append(evictionRecord(.completed, project: UUID(), preparedAt: prepared,
                    completedAt: completed, bytesFreed: rng.next(), backfilledAt: rng.next() % 2 == 0 ? completed + 0.1 : nil))
            }
            records.append(evictionRecord(.prepared, project: UUID(), preparedAt: 12345.678901234))
            let history = HydrangeaEvictionHistory(v: 1, records: records)
            try meta.replaceEvictionHistory(with: history)
            let back = try #require(try meta.readEvictionHistory())
            #expect(back == history)
            #expect(try HydrangeaShardMetaJSON.canonicalEvictionHistory(back)
                == HydrangeaShardMetaJSON.canonicalEvictionHistory(history))
            // Dropping and editing records rewrites only what changed.
            var next = history
            next.records.removeFirst()
            next.records[0].backfilledAt = Date(timeIntervalSinceReferenceDate: 3)
            try meta.replaceEvictionHistory(with: next)
            #expect(try meta.readEvictionHistory() == next)
            try meta.replaceEvictionHistory(with: nil)
            #expect(try meta.readEvictionHistory() == nil)
        }
    }

    // MARK: Unsigned counters and ids

    @Test func everyUnsignedCounterSurvivesAsItsBitPattern() throws {
        try withDatabase { meta, _ in
            for value in [UInt64(0), 1, UInt64(Int64.max), UInt64(Int64.max) + 1, .max - 1, .max] {
                let row = HydrangeaShardMetaManifestRow(
                    id: hex(value &+ 1), held: true, indexed: true, stream: .history,
                    sessionID: nil, ownerDeviceID: "w", ownerGeneration: value, snapshotSeq: value,
                    keyGeneration: value, byteCount: value,
                    shards: [.init(id: hex(value &+ 100), declaredBytes: value)])
                try meta.recordManifest(project: project, row)
                #expect(try meta.readManifest(project: project, id: row.id) == row)
            }
            // Stored as the same bit pattern: .max reads as -1 in SQL.
            #expect(try meta.connection.scalar(
                "SELECT COUNT(*) FROM manifests WHERE owner_generation = -1") == .integer(1))
        }
    }

    @Test func idsAreBlobsWhenCanonicalAndTextOtherwiseAndNeverAlias() throws {
        #expect(Meta.Codec.id(hex(1)) == .blob(Data(repeating: 0, count: 31) + Data([1])))
        let upper = String(repeating: "A", count: 64)
        let lower = String(repeating: "a", count: 64)
        #expect(Meta.Codec.id(upper) == .text(upper))
        #expect(Meta.Codec.id(lower) == .blob(Data(repeating: 0xAA, count: 32)))
        // 64 characters that are not ASCII hex, a short id, an empty one, an id that is 33 bytes of
        // what a 0xFF-prefixed scheme would have used for it.
        for odd in [String(repeating: "٣", count: 64), "abc", "", String(repeating: "g", count: 64),
                    hex(1) + "0"] {
            #expect(Meta.Codec.id(odd) == .text(odd))
        }
        try withDatabase { meta, _ in
            let ids = [lower, upper, "ÀB", "", hex(5), hex(5) + " "]
            for (index, id) in ids.enumerated() {
                try meta.recordManifest(
                    project: project,
                    HydrangeaShardMetaManifestRow(id: id, held: true, shards: [.init(id: id, declaredBytes: UInt64(index))]))
            }
            let rows = try meta.readManifests(project: project)
            #expect(rows.map(\.id) == ids)
            #expect(rows.map { $0.shards.first?.id } == ids)
        }
    }

    /// The rule that decides an id's stored form (exactly 64 characters from `0-9a-f` -> 32-byte BLOB,
    /// anything else -> TEXT verbatim) is ONE pure function used for every write and lookup, it is
    /// injective, its reading is its inverse, and the other form of a canonical id is refused: so no
    /// id can ever be stored, or found, in two forms.
    @Test func theIdRuleIsOneFunctionBothWaysAndNoIdHasTwoForms() throws {
        var rng = SplitMix64(state: 4242)
        var storedForm: [String: String] = [:]  // stored form -> the string it stands for
        func note(_ value: HydrangeaSQLiteValue, for string: String) throws {
            let key: String
            switch value {
            case .blob(let bytes): key = "blob:" + Meta.Codec.hex(bytes)
            case .text(let text): key = "text:" + text
            default: key = "other"
            }
            #expect(key != "other")
            if let existing = storedForm[key] { #expect(existing == string, "two strings, one stored form") }
            storedForm[key] = string
        }
        func isCanonical(_ string: String) -> Bool {
            string.utf8.count == 64 && string.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
        }
        for round in 0..<3000 {
            var bytes = Data(count: 32)
            for index in 0..<32 { bytes[index] = UInt8(truncatingIfNeeded: rng.next()) }
            if round % 7 == 0 { bytes[0] = 0xFF }  // what the freeze's 0xFF-prefix scheme would have confused
            let canonical = Meta.Codec.hex(bytes)
            var strings = [canonical, canonical.uppercased(), canonical + "0", String(canonical.dropLast()),
                           " " + canonical, "0x" + String(canonical.dropLast(2)), String(canonical.prefix(31))]
            // A string whose UTF-8 form is 31 bytes (what 0xFF + it would have made 32 bytes of).
            strings.append(String(repeating: "é", count: 15) + "x")
            for string in strings {
                let value = Meta.Codec.id(string)
                if case .blob = value { #expect(isCanonical(string)) } else { #expect(!isCanonical(string)) }
                #expect(try Meta.Codec.idString(from: value) == string)  // reading is the inverse
                try note(value, for: string)
            }
            #expect(Meta.Codec.id(canonical) == .blob(bytes))
        }
        // The other form of a canonical id, and a blob of another length, are damage on read.
        let canonical = hex(77)
        #expect(throws: HydrangeaShardMetaError.self) {
            _ = try Meta.Codec.idString(from: .text(canonical))
        }
        #expect(throws: HydrangeaShardMetaError.self) {
            _ = try Meta.Codec.idString(from: .blob(Data(repeating: 1, count: 31)))
        }
        #expect(throws: HydrangeaShardMetaError.self) {
            _ = try Meta.Codec.idString(from: .integer(1))
        }
        try withDatabase { meta, _ in
            // One id, one row, however often it is recorded; a lookup finds it by the same rule.
            for _ in 0..<3 { try meta.recordManifest(project: project, HydrangeaShardMetaManifestRow(id: canonical)) }
            #expect(try meta.readManifests(project: project).count == 1)
            #expect(try meta.readManifest(project: project, id: canonical)?.id == canonical)
            // The upper-case spelling is another id (another String), with its own row and its own lookup.
            try meta.recordManifest(project: project, HydrangeaShardMetaManifestRow(id: canonical.uppercased()))
            #expect(try meta.readManifests(project: project).count == 2)
            #expect(try meta.readManifest(project: project, id: canonical.uppercased())?.id == canonical.uppercased())
            // A text twin of a canonical id put in by hand is not another id: the reader refuses it.
            try meta.connection.run(
                "INSERT INTO manifests(project, manifest_id, held, indexed) VALUES(1, ?, 0, 0)", [.text(hex(78))])
            #expect(throws: HydrangeaShardMetaError.self) { try meta.readManifests(project: project) }
        }
    }

    // MARK: Diff writes: only what changed, one commit, exact result

    @Test func aHeadAdvanceIsOneCommitAndOneRow() throws {
        try withDatabase { meta, _ in
            var heads = headsMap([
                head(.nativeTranscript, session: "a", manifest: hex(1)),
                head(.nativeTranscript, session: "b", manifest: hex(2)),
            ])
            try meta.replaceHeads(project: project, with: heads)
            let commits = meta.connection.commitCount
            let changes = meta.connection.totalChanges
            let advanced = head(.nativeTranscript, session: "a", manifest: hex(3), seq: 2)
            var next = heads
            next[HydrangeaStoredHeadKey(head: advanced)] = advanced
            try meta.writeHeads(project: project, from: heads, to: next)
            heads = next
            #expect(meta.connection.commitCount - commits == 1)
            #expect(meta.connection.totalChanges - changes == 1)
            #expect(try meta.readHeads(project: project) == heads)
            // No change at all: the transaction commits and writes no row.
            let before = meta.connection.totalChanges
            try meta.writeHeads(project: project, from: heads, to: heads)
            #expect(meta.connection.totalChanges == before)
        }
    }

    @Test func aCheckpointAddsOneRootRowToAListOfHundreds() throws {
        try withDatabase { meta, _ in
            var roots: [HydrangeaRetainedRestoreRoot] = []
            for index in 1...300 {
                roots.append(root(hex(UInt64(index)), generation: 1, seq: UInt64(index), successor: hex(UInt64(index + 1))))
            }
            var lane = head(
                .worktreeSnapshot, manifest: hex(301), seq: 301, owner: "w",
                retention: HydrangeaHeadRetention(retainedRestoreRoots: roots))
            var heads = headsMap([lane])
            try meta.replaceHeads(project: project, with: heads)
            let commits = meta.connection.commitCount
            let changes = meta.connection.totalChanges
            roots.append(root(hex(301), generation: 1, seq: 301, successor: hex(302)))
            lane = head(
                .worktreeSnapshot, manifest: hex(302), seq: 302, owner: "w",
                retention: HydrangeaHeadRetention(retainedRestoreRoots: roots))
            let next = headsMap([lane])
            try meta.writeHeads(project: project, from: heads, to: next)
            heads = next
            #expect(meta.connection.commitCount - commits == 1)
            // The head row and one root row.
            #expect(meta.connection.totalChanges - changes == 2)
            #expect(try meta.readHeads(project: project) == heads)
            // Truncating the list deletes the tail and nothing else.
            let shorter = head(
                .worktreeSnapshot, manifest: hex(303), seq: 303, owner: "w",
                retention: HydrangeaHeadRetention(retainedRestoreRoots: Array(roots.prefix(10))))
            try meta.writeHeads(project: project, from: heads, to: headsMap([shorter]))
            #expect(try meta.readHeads(project: project) == headsMap([shorter]))
            #expect(try meta.connection.scalar("SELECT COUNT(*) FROM head_retention_roots") == .integer(10))
            // Retention removed altogether (becomes unknown): the roots go, the head stays.
            let unknown = head(.worktreeSnapshot, manifest: hex(304), seq: 304, owner: "w")
            try meta.writeHeads(project: project, from: headsMap([shorter]), to: headsMap([unknown]))
            #expect(try meta.readHeads(project: project) == headsMap([unknown]))
            #expect(try meta.connection.scalar("SELECT COUNT(*) FROM head_retention_roots") == .integer(0))
        }
    }

    @Test func aLedgerCheckpointWritesTheNewRecordNotThePage() throws {
        try withDatabase { meta, _ in
            var records: [HydrangeaRetainedRootRecord] = []
            var advertised: [String] = []
            for index in 1...200 {
                records.append(record(hex(UInt64(index)), seq: UInt64(index), successor: hex(UInt64(index + 1))))
                advertised.append(hex(UInt64(index)))
            }
            let first = HydrangeaRetentionLedger(streams: [
                page(.worktreeSnapshot, writer: "w", stamp: .init(manifestID: hex(201), ownerGeneration: 1, snapshotSeq: 201),
                     advertised: advertised, records: records),
                page(.history, writer: "w"),
            ])
            try meta.replaceRetentionLedger(project: project, with: first)
            let commits = meta.connection.commitCount
            let changes = meta.connection.totalChanges
            var next = first
            next.streams[0].record(root(hex(201), seq: 201, successor: hex(202)), as: .active)
            next.streams[0].advertisedRoots.append(hex(201))
            next.streams[0].head = .init(manifestID: hex(202), ownerGeneration: 1, snapshotSeq: 202)
            try meta.writeRetentionLedger(project: project, from: first, to: next)
            #expect(meta.connection.commitCount - commits == 1)
            // The page's stamp row, one advertised row, one record row.
            #expect(meta.connection.totalChanges - changes == 3)
            #expect(try meta.readRetentionLedger(project: project) == next)
            // A state change touches one row.
            var retired = next
            retired.streams[0].record(root(hex(5), seq: 5, successor: hex(6)), as: .retired)
            let before = meta.connection.totalChanges
            try meta.writeRetentionLedger(project: project, from: next, to: retired)
            #expect(meta.connection.totalChanges - before == 1)
            #expect(try meta.readRetentionLedger(project: project) == retired)
        }
    }

    @Test func pagesKeepTheirOrderThroughInsertsRemovalsMovesAndRenumbering() throws {
        try withDatabase { meta, _ in
            func pageNamed(_ index: Int) -> HydrangeaRetentionStreamLedger {
                page(.nativeTranscript, session: "s-\(String(format: "%04d", index))", advertised: [hex(UInt64(index))])
            }
            var current = HydrangeaRetentionLedger(streams: [pageNamed(0), pageNamed(1000)])
            try meta.replaceRetentionLedger(project: project, with: current)
            // Many inserts between the same two neighbours exhaust the gap and force a renumber.
            for index in 1...80 {
                var next = current
                next.streams.insert(pageNamed(index), at: next.streams.count - 1 - (index % 3 == 0 ? 0 : 0))
                try meta.writeRetentionLedger(project: project, from: current, to: next)
                current = next
                #expect(try meta.readRetentionLedger(project: project)?.streams.map(\.key.sessionID) == current.streams.map(\.key.sessionID))
            }
            // Insert at the front and in the middle.
            var next = current
            next.streams.insert(pageNamed(5000), at: 0)
            next.streams.insert(pageNamed(5001), at: 40)
            try meta.writeRetentionLedger(project: project, from: current, to: next)
            current = next
            #expect(try meta.readRetentionLedger(project: project) == current)
            // Remove some, reverse the rest, edit one.
            next = current
            next.streams.removeAll { $0.key.sessionID?.hasSuffix("7") == true }
            next.streams.reverse()
            next.streams[3].legacyWriterGap = true
            try meta.writeRetentionLedger(project: project, from: current, to: next)
            current = next
            #expect(try meta.readRetentionLedger(project: project) == current)
            // Positions are unique and ascending in the stored order.
            let positions = try meta.connection.query(
                "SELECT ord FROM retention_pages ORDER BY ord", []) { try $0.int64(0) }
            #expect(positions == Array(Set(positions)).sorted())
            #expect(positions.count == current.streams.count)
            #expect(positions.allSatisfy { $0 > 0 })
        }
    }

    // MARK: A random walk of values: the database always equals the value written

    private struct Walk {
        var rng: SplitMix64
        let meta: HydrangeaShardMetaDatabaseTests
        var counter: UInt64 = 1000

        mutating func id() -> String {
            counter += 1
            // Mostly canonical, sometimes not.
            if rng.next() % 11 == 0 { return "Exotic-\(counter)" }
            return meta.hex(counter)
        }

        mutating func pick<T>(_ array: [T]) -> T { array[Int(rng.next() % UInt64(array.count))] }

        mutating func roots(_ count: Int) -> [HydrangeaRetainedRestoreRoot] {
            (0..<count).map { _ in
                meta.root(id(), generation: 1 + rng.next() % 5, seq: 1 + rng.next() % 5, successor: id())
            }
        }

        mutating func headValue(
            _ stream: HydrangeaStreamKind, session: String?, owner: String?
        ) -> HydrangeaHead {
            var retention: HydrangeaHeadRetention?
            switch rng.next() % 4 {
            case 0: retention = nil
            case 1: retention = HydrangeaHeadRetention(retainedRestoreRoots: [])
            default:
                let list = roots(Int(rng.next() % 6))
                retention = HydrangeaHeadRetention(
                    v: Int(1 + rng.next() % 2), retainedRestoreRoots: list,
                    retainedRestoreRootCount: rng.next() % 3 == 0 ? list.count + 5 : nil,
                    retainedRestoreRootsDigest: rng.next() % 3 == 0 ? "d\(rng.next() % 9)" : nil)
            }
            return HydrangeaHead(
                key: meta.streamKey(stream, session: session), manifestID: id(),
                ownerGeneration: 1 + rng.next() % 4, snapshotSeq: 1 + rng.next() % 50,
                keyMissing: rng.next() % 5 == 0, retention: retention, ownerDeviceID: owner,
                keyGeneration: rng.next() % 3 == 0 ? 1 + rng.next() % 3 : nil)
        }

        mutating func freshHeads() -> Heads {
            var map: Heads = [:]
            for _ in 0..<Int(1 + rng.next() % 8) {
                let owner = rng.next() % 4 == 0 ? nil : pick(["w1", "w2", "w3"])
                let head: HydrangeaHead
                switch rng.next() % 4 {
                case 0: head = headValue(.worktreeSnapshot, session: nil, owner: owner)
                case 1: head = headValue(.history, session: nil, owner: owner)
                case 2: head = headValue(.nativeTranscript, session: pick(["a", "b", "c", "é"]), owner: owner)
                default: head = headValue(.lock, session: nil, owner: nil)
                }
                map[HydrangeaStoredHeadKey(head: head)] = head
            }
            return map
        }

        mutating func freshLedger() -> HydrangeaRetentionLedger {
            var streams: [HydrangeaRetentionStreamLedger] = []
            var seen = Set<HydrangeaStoredHeadKey>()
            for _ in 0..<Int(rng.next() % 7) {
                let stream = pick([HydrangeaStreamKind.worktreeSnapshot, .history, .nativeTranscript])
                let session = stream == .nativeTranscript ? pick(["a", "b", "c", "d"]) : nil
                let writer = HydrangeaStoredHeadKey.isWriterDiscriminated(meta.streamKey(stream, session: session))
                    ? pick([nil, "w1", "w2"]) : nil
                var records: [HydrangeaRetainedRootRecord] = []
                for _ in 0..<Int(rng.next() % 6) {
                    records.append(HydrangeaRetainedRootRecord(
                        root: meta.root(id(), generation: 1 + rng.next() % 3, seq: 1 + rng.next() % 9, successor: id()),
                        state: pick([.active, .retirementEligible, .retired, .legacyPreserved])))
                }
                let page = HydrangeaRetentionStreamLedger(
                    key: meta.streamKey(stream, session: session),
                    head: rng.next() % 2 == 0 ? nil : HydrangeaRetentionHeadStamp(
                        manifestID: id(), ownerGeneration: 1 + rng.next() % 3, snapshotSeq: 1 + rng.next() % 9),
                    advertisedRoots: records.filter { _ in rng.next() % 2 == 0 }.map(\.root.manifestID),
                    ledger: records, legacyWriterGap: rng.next() % 4 == 0, writerDeviceID: writer)
                if seen.insert(page.storedHeadKey).inserted { streams.append(page) }
            }
            return HydrangeaRetentionLedger(streams: streams)
        }

        /// A small random edit of `heads`.
        mutating func edit(_ heads: Heads) -> Heads {
            var next = heads
            switch rng.next() % 5 {
            case 0:
                if let key = next.keys.sorted(by: { "\($0)" < "\($1)" }).first { next[key] = nil }
            case 1:
                for (key, value) in heads {
                    var list = value.retention?.retainedRestoreRoots ?? []
                    switch rng.next() % 3 {
                    case 0: list += roots(1)
                    case 1: if !list.isEmpty { list.removeLast() }
                    default: if !list.isEmpty { list[0] = roots(1)[0] }
                    }
                    next[key] = HydrangeaHead(
                        key: value.key, manifestID: id(), ownerGeneration: value.ownerGeneration,
                        snapshotSeq: value.snapshotSeq + 1, keyMissing: value.keyMissing,
                        retention: HydrangeaHeadRetention(retainedRestoreRoots: list),
                        ownerDeviceID: value.ownerDeviceID, keyGeneration: value.keyGeneration)
                    break
                }
            case 2:
                let added = headValue(.nativeTranscript, session: pick(["x", "y", "z"]), owner: nil)
                next[HydrangeaStoredHeadKey(head: added)] = added
            case 3: next = freshHeads()
            default: break
            }
            return next
        }

        mutating func edit(_ ledger: HydrangeaRetentionLedger) -> HydrangeaRetentionLedger {
            var next = ledger
            switch rng.next() % 7 {
            case 0: if !next.streams.isEmpty { next.streams.remove(at: Int(rng.next() % UInt64(next.streams.count))) }
            case 1: next.streams.reverse()
            case 2:
                let fresh = freshLedger().streams
                for page in fresh where !next.streams.contains(where: { $0.storedHeadKey == page.storedHeadKey }) {
                    next.streams.insert(page, at: Int(rng.next() % UInt64(next.streams.count + 1)))
                }
            case 3:
                if !next.streams.isEmpty {
                    let index = Int(rng.next() % UInt64(next.streams.count))
                    next.streams[index].record(roots(1)[0], as: pick([.active, .retired]))
                    next.streams[index].advertisedRoots.append(id())
                }
            case 4:
                if !next.streams.isEmpty {
                    let index = Int(rng.next() % UInt64(next.streams.count))
                    if !next.streams[index].ledger.isEmpty { next.streams[index].ledger.reverse() }
                    next.streams[index].advertisedRoots = Array(next.streams[index].advertisedRoots.dropLast())
                }
            case 5: next = freshLedger()
            default: break
            }
            return next
        }
    }

    @Test func aRandomWalkOfValuesAlwaysReadsBackEqual() throws {
        try withDatabase { meta, _ in
            for seed in UInt64(1)...UInt64(12) {
                var walk = Walk(rng: SplitMix64(state: seed), meta: self)
                var heads = walk.freshHeads()
                var ledger = walk.freshLedger()
                try meta.replaceHeads(project: project, with: heads)
                try meta.replaceRetentionLedger(project: project, with: ledger)
                for _ in 0..<40 {
                    let nextHeads = walk.edit(heads)
                    let nextLedger = walk.edit(ledger)
                    // The caller's snapshot is what it read: pass it as the base (the store's use).
                    try meta.transaction {
                        try meta.writeHeads(project: project, from: heads, to: nextHeads)
                        try meta.writeRetentionLedger(project: project, from: ledger, to: nextLedger)
                    }
                    heads = nextHeads
                    ledger = nextLedger
                    #expect(try meta.readHeads(project: project) == heads)
                    let back = try #require(try meta.readRetentionLedger(project: project))
                    #expect(back == ledger)
                    #expect(back.streams.map(\.storedHeadKey) == ledger.streams.map(\.storedHeadKey))
                }
                try meta.dropProject(project)
            }
        }
    }

    // MARK: Atomicity

    @Test func aFailedWriteLeavesNothingAndAReaderNeverSeesHalfAWrite() throws {
        try withDatabase { meta, folder in
            let big: [HydrangeaRetainedRootRecord] = (1...400).map {
                record(hex(UInt64($0)), seq: UInt64($0), successor: hex(UInt64($0 + 1)))
            }
            let stateA = HydrangeaRetentionLedger(streams: [page(.worktreeSnapshot, writer: "w", advertised: big.map(\.root.manifestID), records: big)])
            let stateB = HydrangeaRetentionLedger(streams: [
                page(.worktreeSnapshot, writer: "w", advertised: [], records: []),
                page(.history, writer: "w", advertised: big.map(\.root.manifestID), records: big.reversed()),
            ])
            try meta.replaceRetentionLedger(project: project, with: stateA)
            // An injected failure in the middle of a write: all of it rolls back.
            let counter = StepCounter()
            meta.connection.failureInjection = { operation in
                guard operation == "step" else { return nil }
                return counter.next() == 200 ? 13 /* SQLITE_FULL */ : nil
            }
            #expect(throws: HydrangeaSQLiteError.self) {
                try meta.writeRetentionLedger(project: project, from: stateA, to: stateB)
            }
            meta.connection.failureInjection = nil
            #expect(try meta.readRetentionLedger(project: project) == stateA)
            // A reader on its own connection, while a writer alternates A and B.
            let reader = try Meta.open(path: folder.database, options: .init(readOnly: true, busyTimeoutMilliseconds: 5000))
            defer { reader.close() }
            let stop = StopFlag()
            let torn = StopFlag()
            let thread = Thread {
                while !stop.isSet {
                    guard let seen = try? reader.readRetentionLedger(project: project) else { continue }
                    if seen != stateA && seen != stateB { torn.set() }
                }
            }
            thread.start()
            var current = stateA
            for round in 0..<40 {
                let next = round % 2 == 0 ? stateB : stateA
                try meta.writeRetentionLedger(project: project, from: current, to: next)
                current = next
            }
            stop.set()
            while !thread.isFinished { usleep(1000) }
            #expect(!torn.isSet)
        }
    }

    private final class StepCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.withLock { value += 1; return value } }
    }

    private final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false
        var isSet: Bool { lock.withLock { flag } }
        func set() { lock.withLock { flag = true } }
    }

    // MARK: Validation parity: what the JSON loaders refuse, the database refuses

    @Test func headRowsTheStrictLoaderWouldRefuseAreRefusedOnRead() throws {
        // Each case: one malformed head row (and what the JSON loader says about the same head).
        let bad: [(String, String)] = [
            ("owner generation 0", "owner_generation = 0"),
            ("snapshot seq 0", "snapshot_seq = 0"),
            ("key generation 0", "key_generation = 0"),
            ("empty owner device", "owner_device = ''"),
            ("empty manifest id", "manifest = ''"),
        ]
        for (label, set) in bad {
            try withDatabase { meta, _ in
                let value = head(.nativeTranscript, session: "s", manifest: hex(1), owner: "w", keyGeneration: 2)
                try meta.replaceHeads(project: project, with: headsMap([value]))
                // Constant SQL per case: the cases differ only in the SET clause, chosen from a fixed list.
                switch set {
                case "owner_generation = 0": try meta.connection.run("UPDATE heads SET owner_generation = 0")
                case "snapshot_seq = 0": try meta.connection.run("UPDATE heads SET snapshot_seq = 0")
                case "key_generation = 0": try meta.connection.run("UPDATE heads SET key_generation = 0")
                case "owner_device = ''": try meta.connection.run("UPDATE heads SET owner_device = ''")
                default: try meta.connection.run("UPDATE heads SET manifest = ''")
                }
                // (An empty id is stored as empty TEXT and refused by the same check as the loader.)
                #expect(throws: HydrangeaShardMetaError.self, "\(label)") { try meta.readHeads(project: project) }
            }
        }
    }

    @Test func malformedRetainedRootsAndLayoutsAreRefusedOnRead() throws {
        try withDatabase { meta, _ in
            let roots = [root(hex(2), successor: hex(3)), root(hex(4), successor: hex(5))]
            let value = head(
                .worktreeSnapshot, manifest: hex(1), owner: "w",
                retention: HydrangeaHeadRetention(retainedRestoreRoots: roots))
            try meta.replaceHeads(project: project, with: headsMap([value]))
            // A zero generation on a retained root.
            try meta.connection.run("UPDATE head_retention_roots SET owner_generation = 0 WHERE ord = 1")
            #expect(throws: HydrangeaShardMetaError.self) { try meta.readHeads(project: project) }
            try meta.connection.run("UPDATE head_retention_roots SET owner_generation = 1 WHERE ord = 1")
            #expect(try meta.readHeads(project: project) == headsMap([value]))
            // A duplicate root.
            try meta.connection.run("UPDATE head_retention_roots SET manifest = ? WHERE ord = 1", [Meta.Codec.id(hex(2))])
            #expect(throws: HydrangeaShardMetaError.self) { try meta.readHeads(project: project) }
            try meta.connection.run("UPDATE head_retention_roots SET manifest = ? WHERE ord = 1", [Meta.Codec.id(hex(4))])
            // A gap in the positions.
            try meta.connection.run("UPDATE head_retention_roots SET ord = 5 WHERE ord = 1")
            #expect(throws: HydrangeaShardMetaError.self) { try meta.readHeads(project: project) }
            try meta.connection.run("UPDATE head_retention_roots SET ord = 1 WHERE ord = 5")
            // Roots for a head without retention.
            try meta.connection.run("UPDATE heads SET retention_v = NULL")
            #expect(throws: HydrangeaShardMetaError.self) { try meta.readHeads(project: project) }
            try meta.connection.run("UPDATE heads SET retention_v = 1")
            // An unknown stream kind.
            try meta.connection.run("PRAGMA foreign_keys = OFF")
            try meta.connection.run("UPDATE heads SET stream = 9")
            #expect(throws: HydrangeaShardMetaError.self) { try meta.readHeads(project: project) }
        }
    }

    @Test func ledgerRowsTheStrictLoaderWouldRefuseAreRefusedOnRead() throws {
        let value = HydrangeaRetentionLedger(streams: [
            page(.worktreeSnapshot, writer: "w", advertised: [hex(1)], records: [record(hex(1), successor: hex(2)), record(hex(3), successor: hex(2))]),
            page(.nativeTranscript, session: "s"),
        ])
        func fresh(_ meta: Meta) throws { try meta.replaceRetentionLedger(project: project, with: value) }
        try withDatabase { meta, _ in
            try fresh(meta)
            try meta.connection.run("UPDATE retained_roots SET manifest = ? WHERE ord = 1", [Meta.Codec.id(hex(1))])
            #expect(throws: HydrangeaShardMetaError.self) { try meta.readRetentionLedger(project: project) }  // duplicate root
        }
        try withDatabase { meta, _ in
            try fresh(meta)
            try meta.connection.run("UPDATE retained_roots SET manifest = '' WHERE ord = 1")
            #expect(throws: HydrangeaShardMetaError.self) { try meta.readRetentionLedger(project: project) }  // empty root
        }
        try withDatabase { meta, _ in
            try fresh(meta)
            // A writer on a stream that has none (invalid writer discriminator).
            try meta.connection.run("PRAGMA foreign_keys = OFF")
            try meta.connection.run("UPDATE retention_pages SET writer = 'w' WHERE stream = 2")
            #expect(throws: HydrangeaShardMetaError.self) { try meta.readRetentionLedger(project: project) }
        }
        try withDatabase { meta, _ in
            try fresh(meta)
            try meta.connection.run("PRAGMA foreign_keys = OFF")
            try meta.connection.run("UPDATE retained_roots SET state = 3 WHERE ord = 0")
            try meta.connection.run("PRAGMA ignore_check_constraints = ON")
            try meta.connection.run("UPDATE retained_roots SET state = 7 WHERE ord = 1")
            #expect(throws: HydrangeaShardMetaError.self) { try meta.readRetentionLedger(project: project) }  // unknown state
        }
        try withDatabase { meta, _ in
            try fresh(meta)
            try meta.connection.run("UPDATE retained_roots SET ord = 4 WHERE ord = 1")
            #expect(throws: HydrangeaShardMetaError.self) { try meta.readRetentionLedger(project: project) }  // not contiguous
        }
    }

    @Test func epochRowsAndJournalRowsTheLoadersRefuseAreRefused() throws {
        try withDatabase { meta, _ in
            try meta.replaceWriterEpochs(project: project, with: [
                "w": .init(projectUUID: project, writerDeviceID: "w", ownerGeneration: 3, updatedAtMs: 1)])
            try meta.connection.run("UPDATE writer_epochs SET owner_generation = 0")
            #expect(throws: HydrangeaShardMetaError.self) { try meta.readWriterEpochs(project: project) }
        }
        try withDatabase { meta, _ in
            let id = UUID()
            let prepared = evictionRecord(.prepared, project: id, preparedAt: 10)
            try meta.replaceEvictionHistory(with: HydrangeaEvictionHistory(v: 1, records: [
                prepared, evictionRecord(.completed, project: UUID(), preparedAt: 1, completedAt: 2, bytesFreed: 3),
            ]))
            // Two prepared records of one project: refused on read as on load.
            let second = HydrangeaEvictionRecord(id: UUID(), projectUUID: id, preparedAt: prepared.preparedAt, completedAt: nil, bytesBefore: 1, bytesFreed: nil, state: .prepared, backfilledAt: nil)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try meta.connection.run(
                "INSERT INTO eviction_journal(seq, record) VALUES(3, ?)", [.blob(try encoder.encode(second))])
            #expect(throws: HydrangeaShardMetaError.self) { try meta.readEvictionHistory() }
            try meta.connection.run("DELETE FROM eviction_journal WHERE seq = 3")
            // A gap in the sequence, a record that does not decode.
            try meta.connection.run("UPDATE eviction_journal SET seq = 5 WHERE seq = 2")
            #expect(throws: HydrangeaShardMetaError.self) { try meta.readEvictionHistory() }
            try meta.connection.run("UPDATE eviction_journal SET seq = 2 WHERE seq = 5")
            try meta.connection.run("UPDATE eviction_journal SET record = ? WHERE seq = 2", [.blob(Data("{".utf8))])
            #expect(throws: HydrangeaShardMetaError.self) { try meta.readEvictionHistory() }
        }
        try withDatabase { meta, _ in
            let account = usageAccount(project: project, measuredAt: Date(timeIntervalSince1970: 1_752_000_000))
            try meta.writeUsageAccount(project: project, account)
            try meta.connection.run("UPDATE usage_accounts SET account = ?", [.blob(Data("not json".utf8))])
            #expect(throws: HydrangeaShardMetaError.self) { try meta.readUsageAccount(project: project) }
        }
    }

    @Test func valuesTheLoadersRefuseAreRefusedOnWriteAndLeaveNothing() throws {
        try withDatabase { meta, _ in
            func nothingWritten() throws {
                #expect(try meta.connection.scalar("SELECT COUNT(*) FROM heads") == .integer(0))
                #expect(try meta.connection.scalar("SELECT COUNT(*) FROM retention_pages") == .integer(0))
                #expect(try meta.connection.scalar("SELECT COUNT(*) FROM writer_epochs") == .integer(0))
            }
            let good = head(.nativeTranscript, session: "s", manifest: hex(1), owner: "w")
            let refused: [Heads] = [
                headsMap([head(.nativeTranscript, session: "s", manifest: "")]),
                headsMap([head(.nativeTranscript, session: "s", manifest: hex(1), generation: 0)]),
                headsMap([head(.nativeTranscript, session: "s", manifest: hex(1), seq: 0)]),
                headsMap([head(.nativeTranscript, session: "s", manifest: hex(1), keyGeneration: 0)]),
                headsMap([head(.nativeTranscript, session: "s", manifest: hex(1), owner: "")]),
                headsMap([head(.nativeTranscript, session: "", manifest: hex(1))]),
                headsMap([head(.history, manifest: hex(1), owner: "w", retention: HydrangeaHeadRetention(retainedRestoreRoots: [root(hex(2), generation: 0, successor: hex(3))]))]),
                headsMap([head(.history, manifest: hex(1), owner: "w", retention: HydrangeaHeadRetention(retainedRestoreRoots: [root(hex(2), successor: hex(3)), root(hex(2), seq: 2, successor: hex(3))]))]),
                // Another project's head.
                [HydrangeaStoredHeadKey(streamKey: streamKey(.lock, project: otherProject)): HydrangeaHead(key: streamKey(.lock, project: otherProject), manifestID: hex(1), ownerGeneration: 1, snapshotSeq: 1)],
            ]
            for value in refused {
                #expect(throws: HydrangeaShardMetaError.self) { try meta.replaceHeads(project: project, with: value) }
            }
            // A head filed under another key.
            #expect(throws: HydrangeaShardMetaError.self) {
                try meta.writeHeads(project: project, from: [:], to: [HydrangeaStoredHeadKey(streamKey: streamKey(.lock)): good])
            }
            // Ledger refusals: empty root, duplicate root, a page of another project, an empty session,
            // an unknown version, a duplicate stored key, a writer on a stream with none.
            let dup = record(hex(1), successor: hex(2))
            let ledgers: [HydrangeaRetentionLedger] = [
                HydrangeaRetentionLedger(streams: [page(.history, writer: "w", records: [record("", successor: hex(2))])]),
                HydrangeaRetentionLedger(streams: [page(.history, writer: "w", records: [dup, dup])]),
                HydrangeaRetentionLedger(streams: [page(.nativeTranscript, session: "")]),
                HydrangeaRetentionLedger(v: 2, streams: []),
                HydrangeaRetentionLedger(streams: [page(.history, writer: "w"), page(.history, writer: "w")]),
                HydrangeaRetentionLedger(streams: [HydrangeaRetentionStreamLedger(key: streamKey(.history, project: otherProject))]),
                HydrangeaRetentionLedger(streams: [page(.history, writer: "")]),
            ]
            for value in ledgers {
                #expect(throws: HydrangeaShardMetaError.self) { try meta.replaceRetentionLedger(project: project, with: value) }
            }
            #expect(throws: HydrangeaShardMetaError.self) {
                try meta.replaceWriterEpochs(project: project, with: ["w": .init(projectUUID: project, writerDeviceID: "w", ownerGeneration: 0, updatedAtMs: 1)])
            }
            #expect(throws: HydrangeaShardMetaError.self) {
                try meta.replaceWriterEpochs(project: project, with: ["x": .init(projectUUID: project, writerDeviceID: "w", ownerGeneration: 1, updatedAtMs: 1)])
            }
            #expect(throws: HydrangeaShardMetaError.self) {
                try meta.replaceWriterEpochs(project: project, with: ["": .init(projectUUID: project, writerDeviceID: "", ownerGeneration: 1, updatedAtMs: 1)])
            }
            #expect(throws: HydrangeaShardMetaError.self) {
                try meta.replaceWriterEpochs(project: project, with: ["w": .init(projectUUID: otherProject, writerDeviceID: "w", ownerGeneration: 1, updatedAtMs: 1)])
            }
            // An invalid eviction history.
            let prepared = evictionRecord(.prepared, project: project, preparedAt: 1)
            #expect(throws: HydrangeaShardMetaError.self) {
                try meta.replaceEvictionHistory(with: HydrangeaEvictionHistory(v: 2, records: []))
            }
            #expect(throws: HydrangeaShardMetaError.self) {
                try meta.replaceEvictionHistory(with: HydrangeaEvictionHistory(v: 1, records: [prepared, prepared]))
            }
            #expect(throws: HydrangeaShardMetaError.self) {
                try meta.replaceEvictionHistory(with: HydrangeaEvictionHistory(v: 1, records: [evictionRecord(.completed, project: project, preparedAt: 1)]))
            }
            #expect(throws: HydrangeaShardMetaError.self) {
                try meta.replaceEvictionHistory(with: HydrangeaEvictionHistory(v: 1, records: [evictionRecord(.prepared, project: project, preparedAt: .infinity)]))
            }
            try nothingWritten()
            #expect(try meta.readEvictionHistory() == nil)
        }
    }

    @Test func theStrictJSONLoadersRefuseTheSameInputs() async throws {
        // The other half of the parity: the JSON loader, on a hand-written file, answers a refusal for
        // the same head and ledger shapes that the database refuses above.
        let folder = try Folder()
        defer { folder.cleanup() }
        let key = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 7, count: 32))
        let keys = [project: key]
        let store = HydrangeaShardStore(root: folder.url, keyProvider: { keys[$0] })
        let dir = folder.url.appendingPathComponent(project.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let heads = dir.appendingPathComponent("heads.json")
        for bad in [
            head(.nativeTranscript, session: "s", manifest: hex(1), generation: 0),
            head(.nativeTranscript, session: "s", manifest: hex(1), seq: 0),
            head(.nativeTranscript, session: "s", manifest: hex(1), owner: ""),
            head(.nativeTranscript, session: "", manifest: hex(1)),
            head(.nativeTranscript, session: "s", manifest: ""),
        ] {
            try encoder.encode([bad]).write(to: heads)
            await #expect(throws: (any Error).self) { _ = try await store.strictWriterHeads(projectUUID: project) }
        }
        try encoder.encode([head(.nativeTranscript, session: "s", manifest: hex(1))]).write(to: heads)
        let loaded = try await store.strictWriterHeads(projectUUID: project)
        #expect(loaded.count == 1)
        // Ledger shapes.
        let ledgerFile = dir.appendingPathComponent("retention-roots.json")
        let dup = record(hex(1), successor: hex(2))
        for bad in [
            HydrangeaRetentionLedger(v: 2, streams: []),
            HydrangeaRetentionLedger(streams: [page(.history, writer: "w", records: [dup, dup])]),
            HydrangeaRetentionLedger(streams: [page(.history, writer: "w", records: [record("", successor: hex(2))])]),
            HydrangeaRetentionLedger(streams: [page(.history, writer: "w"), page(.history, writer: "w")]),
        ] {
            try encoder.encode(bad).write(to: ledgerFile)
            await #expect(throws: (any Error).self) { _ = try await store.readRetentionLedger(project: project) }
        }
    }

    // MARK: Unknown keys

    @Test func unknownKeysAreDroppedByTheDecodersAndListedByTheComparison() throws {
        // Today's decoders ignore a key they do not know; the store then re-encodes from the value, so
        // the next write drops it. The database keeps the value. The comparison is how the migration
        // learns that a file carried more than the value did.
        let json = """
            [{"key":{"projectUUID":"\(project.uuidString)","stream":"lock"},"manifestID":"\(hex(1))",
              "ownerGeneration":1,"snapshotSeq":1,"keyMissing":false,"newerField":{"a":[1,2]},
              "retention":{"v":1,"retainedRestoreRoots":[],"futureCounter":9}}]
            """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode([HydrangeaHead].self, from: json)
        #expect(decoded.count == 1)
        let reencoded = try HydrangeaShardMetaJSON.canonicalHeads(headsMap(decoded))
        let differences = try HydrangeaShardMetaJSON.differences(original: json, reencoded: reencoded)
        #expect(differences.contains("$[0].newerField (only in the original)"))
        #expect(differences.contains("$[0].retention.futureCounter (only in the original)"))
        #expect(differences.count == 2)
        // Order of keys and whitespace do not matter; a changed value, a missing key and another
        // array length do.
        let a = Data(#"{"x":1,"y":[1,2,{"z":"q"}]}"#.utf8)
        let b = Data(#"{ "y" : [1,2,{"z":"q"}], "x":1.0 }"#.utf8)
        #expect(try HydrangeaShardMetaJSON.differences(original: a, reencoded: b).isEmpty)
        #expect(try HydrangeaShardMetaJSON.differences(original: a, reencoded: Data(#"{"x":2,"y":[1,2]}"#.utf8)).count == 2)
        // Unicode normalisation: two keys that Swift compares equal are two rows here, and a read
        // that meets both refuses them.
        try withDatabase { meta, _ in
            let nfc = "caf\u{00E9}"
            let nfd = "cafe\u{0301}"
            #expect(nfc == nfd)
            try meta.replaceHeads(project: project, with: headsMap([head(.nativeTranscript, session: nfc, manifest: hex(1))]))
            try meta.connection.run(
                """
                INSERT INTO heads(project, evicting, stream, session, writer, manifest, owner_generation,
                    snapshot_seq, key_missing)
                SELECT project, evicting, stream, ?, writer, manifest, owner_generation, snapshot_seq,
                    key_missing FROM heads
                """, [.text(nfd)])
            #expect(throws: HydrangeaShardMetaError.self) { try meta.readHeads(project: project) }
        }
    }

    /// Unknown keys injected at every level of a file: the real decoder takes the value and ignores
    /// them, and the comparison names each one.
    @Test func everyMovedFilesDecoderIgnoresUnknownKeysAndTheComparisonNamesThem() throws {
        // The ledger: top, page, record, root.
        let ledger = HydrangeaRetentionLedger(streams: [
            page(.history, writer: "w", stamp: .init(manifestID: hex(3), ownerGeneration: 1, snapshotSeq: 2),
                 advertised: [hex(1)], records: [record(hex(1), successor: hex(2))])])
        let ledgerBytes = try HydrangeaShardMetaJSON.canonicalLedger(ledger)
        var top = try #require(try JSONSerialization.jsonObject(with: ledgerBytes) as? [String: Any])
        top["futureTop"] = 1
        var streams = try #require(top["streams"] as? [[String: Any]])
        streams[0]["futurePage"] = ["a": 1]
        var stamp = try #require(streams[0]["head"] as? [String: Any])
        stamp["futureStamp"] = "s"
        streams[0]["head"] = stamp
        var records = try #require(streams[0]["ledger"] as? [[String: Any]])
        records[0]["futureRecord"] = true
        var rootObject = try #require(records[0]["root"] as? [String: Any])
        rootObject["futureRoot"] = [1, 2]
        records[0]["root"] = rootObject
        streams[0]["ledger"] = records
        top["streams"] = streams
        let injected = try JSONSerialization.data(withJSONObject: top, options: [.sortedKeys])
        #expect(try JSONDecoder().decode(HydrangeaRetentionLedger.self, from: injected) == ledger)
        #expect(try HydrangeaShardMetaJSON.differences(original: injected, reencoded: ledgerBytes).count == 5)
        // Writer epochs.
        let epoch = HydrangeaWriterEpochRecord(projectUUID: project, writerDeviceID: "w", ownerGeneration: 2, updatedAtMs: 3)
        let epochBytes = try HydrangeaShardMetaJSON.canonicalWriterEpochs(["w": epoch])
        var epochList = try #require(try JSONSerialization.jsonObject(with: epochBytes) as? [[String: Any]])
        epochList[0]["future"] = 1
        let epochInjected = try JSONSerialization.data(withJSONObject: epochList, options: [.sortedKeys])
        #expect(try JSONDecoder().decode([HydrangeaWriterEpochRecord].self, from: epochInjected) == [epoch])
        #expect(try HydrangeaShardMetaJSON.differences(original: epochInjected, reencoded: epochBytes) == ["$[0].future (only in the original)"])
        // The eviction history.
        // (Small counters in this test: it re-serialises through JSONSerialization, whose handling of
        // numbers above 2^63 is not the subject here.)
        var small = evictionRecord(.prepared, project: project, preparedAt: 5)
        small = HydrangeaEvictionRecord(
            id: small.id, projectUUID: project, preparedAt: small.preparedAt, completedAt: nil,
            bytesBefore: 10, bytesFreed: nil, state: .prepared, backfilledAt: nil)
        let history = HydrangeaEvictionHistory(v: 1, records: [small])
        let historyBytes = try HydrangeaShardMetaJSON.canonicalEvictionHistory(history)
        var historyObject = try #require(try JSONSerialization.jsonObject(with: historyBytes) as? [String: Any])
        historyObject["future"] = 1
        var historyRecords = try #require(historyObject["records"] as? [[String: Any]])
        historyRecords[0]["futureRecord"] = 1
        historyObject["records"] = historyRecords
        let historyInjected = try JSONSerialization.data(withJSONObject: historyObject, options: [.sortedKeys])
        #expect(try JSONDecoder().decode(HydrangeaEvictionHistory.self, from: historyInjected) == history)
        #expect(try HydrangeaShardMetaJSON.differences(original: historyInjected, reencoded: historyBytes).count == 2)
        // The usage account (its decoder says so in a comment too: "a build that does not know the key ignores it").
        var account = usageAccount(project: project, measuredAt: Date(timeIntervalSince1970: 1_752_000_000))
        account.files = 5
        account.totalBytes = 100
        account.blobBytes = 50
        let accountBytes = try HydrangeaShardMetaJSON.canonicalUsageAccount(account)
        var accountObject = try #require(try JSONSerialization.jsonObject(with: accountBytes) as? [String: Any])
        accountObject["future"] = 1
        let accountInjected = try JSONSerialization.data(withJSONObject: accountObject, options: [.sortedKeys])
        #expect(try Meta.usageDecoder().decode(HydrangeaPersistedUsageAccount.self, from: accountInjected) == account)
        #expect(try HydrangeaShardMetaJSON.differences(original: accountInjected, reencoded: accountBytes).count == 1)
    }

    // MARK: Manifest graph rows, foreign keys, cascades

    private func chain(_ meta: Meta, length: Int) throws -> [String] {
        var ids: [String] = []
        var parent: String?
        for index in 1...length {
            let id = hex(UInt64(5000 + index))
            try meta.recordManifest(
                project: project,
                HydrangeaShardMetaManifestRow(
                    id: id, held: true, indexed: true, parentID: parent, stream: .nativeTranscript,
                    sessionID: "s", ownerDeviceID: "w", ownerGeneration: 1, snapshotSeq: UInt64(index),
                    keyGeneration: nil, byteCount: 100,
                    shards: [.init(id: hex(UInt64(9000 + index)), declaredBytes: 10)]))
            ids.append(id)
            parent = id
        }
        return ids
    }

    @Test func manifestRowsKeepParentsPlaceholdersShardOrderAndStamps() throws {
        try withDatabase { meta, _ in
            var stamp = HydrangeaManifestFileStamp.unknown
            stamp.device = .max; stamp.size = 77; stamp.modifiedNs = .min + 5; stamp.changedNs = .max
            // A child recorded BEFORE its parent: a placeholder is created and later filled in place.
            let child = HydrangeaShardMetaManifestRow(
                id: hex(2), held: true, indexed: true, parentID: hex(1), stream: .nativeTranscript,
                sessionID: nil, ownerDeviceID: "w", ownerGeneration: 3, snapshotSeq: 9, keyGeneration: 2,
                byteCount: 512, fileStamp: stamp,
                shards: [.init(id: hex(30), declaredBytes: 5), .init(id: hex(10), declaredBytes: 6), .init(id: hex(30), declaredBytes: 7)])
            let number = try meta.recordManifest(project: project, child)
            #expect(try meta.readManifest(project: project, id: hex(2)) == child)
            #expect(try meta.readManifest(project: project, id: hex(1)) == .placeholder(hex(1)))
            let placeholderNumber = try #require(try meta.connection.queryFirst(
                "SELECT id FROM manifests WHERE manifest_id = ?", [Meta.Codec.id(hex(1))]) { try $0.int64(0) })
            // The parent arrives: the same row, filled in; the child still points at it.
            let parent = HydrangeaShardMetaManifestRow(
                id: hex(1), held: true, indexed: false, byteCount: 64, shards: [])
            try meta.recordManifest(project: project, parent)
            #expect(try meta.connection.queryFirst(
                "SELECT id FROM manifests WHERE manifest_id = ?", [Meta.Codec.id(hex(1))]) { try $0.int64(0) } == placeholderNumber)
            #expect(try meta.readManifest(project: project, id: hex(2))?.parentID == hex(1))
            #expect(try meta.readManifest(project: project, id: hex(1)) == parent)
            // Re-recording the child with fewer shards replaces its references.
            var trimmed = child
            trimmed.shards = [.init(id: hex(10), declaredBytes: 6)]
            try meta.recordManifest(project: project, trimmed)
            #expect(try meta.readManifest(project: project, id: hex(2)) == trimmed)
            #expect(try meta.connection.queryFirst("SELECT id FROM manifests WHERE manifest_id = ?", [Meta.Codec.id(hex(2))]) { try $0.int64(0) } == number)
            // Forgetting the parent demotes it; the child keeps naming it.
            try meta.forgetManifest(project: project, id: hex(1))
            #expect(try meta.readManifest(project: project, id: hex(1)) == .placeholder(hex(1)))
            #expect(try meta.readManifest(project: project, id: hex(2))?.parentID == hex(1))
            // A malformed row is refused before anything is written.
            #expect(throws: HydrangeaShardMetaError.self) {
                try meta.recordManifest(project: project, HydrangeaShardMetaManifestRow(id: hex(3), held: true, indexed: true))
            }
            #expect(throws: HydrangeaShardMetaError.self) {
                try meta.recordManifest(project: project, HydrangeaShardMetaManifestRow(id: hex(3), held: false, parentID: hex(1)))
            }
        }
    }

    @Test func theGraphsForeignKeysFailClosedAndProjectsCascade() throws {
        try withDatabase { meta, _ in
            let ids = try chain(meta, length: 5)
            // Deleting a manifest that a child names as parent is refused at commit, and nothing of the
            // call survives.
            #expect(throws: HydrangeaSQLiteError.self) { try meta.removeManifests(project: project, ids: [ids[2]]) }
            #expect(try meta.readManifests(project: project).count == 5)
            // The whole dead set in one transaction is allowed (deferred check).
            try meta.removeManifests(project: project, ids: [ids[4], ids[3], ids[2], ids[1], ids[0]])
            #expect(try meta.readManifests(project: project).isEmpty)
            // A shard a manifest references cannot be deleted; an unreferenced one can.
            let more = try chain(meta, length: 2)
            #expect(throws: HydrangeaSQLiteError.self) { try meta.removeShards(project: project, ids: [hex(9001)]) }
            try meta.recordShard(project: project, id: hex(777), byteCount: 4, present: true)
            try meta.removeShards(project: project, ids: [hex(777)])
            _ = more
            // Dropping the project removes every row of every table.
            try meta.replaceHeads(project: project, with: headsMap([head(.history, manifest: hex(1), owner: "w", retention: HydrangeaHeadRetention(retainedRestoreRoots: [root(hex(2), successor: hex(3))]))]))
            try meta.replaceRetentionLedger(project: project, with: HydrangeaRetentionLedger(streams: [page(.history, writer: "w", advertised: [hex(1)], records: [record(hex(1), successor: hex(2))])]))
            try meta.replaceWriterEpochs(project: project, with: ["w": .init(projectUUID: project, writerDeviceID: "w", ownerGeneration: 1, updatedAtMs: 1)])
            try meta.writeUsageAccount(project: project, usageAccount(project: project, measuredAt: Date(timeIntervalSince1970: 5)))
            try meta.dropProject(project)
            for table in ["projects", "heads", "head_retention_roots", "retention_pages", "retention_advertised",
                          "retained_roots", "writer_epochs", "usage_accounts", "manifests", "shards", "manifest_shards"] {
                let count: HydrangeaSQLiteValue
                switch table {
                case "projects": count = try meta.connection.scalar("SELECT COUNT(*) FROM projects")
                case "heads": count = try meta.connection.scalar("SELECT COUNT(*) FROM heads")
                case "head_retention_roots": count = try meta.connection.scalar("SELECT COUNT(*) FROM head_retention_roots")
                case "retention_pages": count = try meta.connection.scalar("SELECT COUNT(*) FROM retention_pages")
                case "retention_advertised": count = try meta.connection.scalar("SELECT COUNT(*) FROM retention_advertised")
                case "retained_roots": count = try meta.connection.scalar("SELECT COUNT(*) FROM retained_roots")
                case "writer_epochs": count = try meta.connection.scalar("SELECT COUNT(*) FROM writer_epochs")
                case "usage_accounts": count = try meta.connection.scalar("SELECT COUNT(*) FROM usage_accounts")
                case "manifests": count = try meta.connection.scalar("SELECT COUNT(*) FROM manifests")
                case "shards": count = try meta.connection.scalar("SELECT COUNT(*) FROM shards")
                default: count = try meta.connection.scalar("SELECT COUNT(*) FROM manifest_shards")
                }
                #expect(count == .integer(0), "\(table)")
            }
        }
    }

    // MARK: Query plans for the garbage collection (step W6)

    @Test func theGarbageCollectionsQueriesUseTheIndexesTheyWereDesignedFor() throws {
        try withDatabase { meta, _ in
            let ids = try chain(meta, length: 30)
            try meta.replaceHeads(project: project, with: headsMap([
                head(.nativeTranscript, session: "s", manifest: ids[29], owner: "w")]))
            try meta.replaceRetentionLedger(project: project, with: HydrangeaRetentionLedger(streams: [
                page(.history, writer: "w", records: [record(hex(1), successor: hex(2), state: .retired), record(hex(3), successor: hex(4))])]))
            try meta.connection.run("ANALYZE")
            func plan(_ sql: String) throws -> String {
                try meta.connection.query("EXPLAIN QUERY PLAN " + sql, []) { try $0.text(3) }.joined(separator: " | ")
            }
            // 1. The parent scan: one covering scan of the project's manifests.
            let parents = try plan("SELECT id, parent FROM manifests WHERE project = 1")
            // 2. The roots: heads, live retained roots, head retention roots, each resolved to a manifest number.
            let headRoots = try plan("SELECT m.id FROM heads h JOIN manifests m ON m.project = h.project AND m.manifest_id = h.manifest WHERE h.project = 1")
            let liveRoots = try plan("SELECT manifest FROM retained_roots WHERE project = 1 AND state <> 2")
            let rootToManifest = try plan("SELECT m.id FROM retained_roots r JOIN manifests m ON m.project = r.project AND m.manifest_id = r.manifest WHERE r.project = 1 AND r.state <> 2")
            // 3. The shard references: one covering scan.
            let references = try plan("SELECT manifest, shard FROM manifest_shards")
            // 4. The sweep: candidates by project, and the checks a delete runs.
            let shardsOfProject = try plan("SELECT id FROM shards WHERE project = 1")
            let deleteManifest = try plan("DELETE FROM manifests WHERE id = 5")
            let deleteShard = try plan("DELETE FROM shards WHERE id = 5")
            let byID = try plan("SELECT id FROM manifests WHERE project = 1 AND manifest_id = x'00'")
            for (label, text) in [("parentScan", parents), ("headRoots", headRoots), ("liveRoots", liveRoots),
                                  ("rootToManifest", rootToManifest), ("shardReferences", references),
                                  ("shardsOfProject", shardsOfProject), ("deleteManifest", deleteManifest),
                                  ("deleteShard", deleteShard), ("manifestById", byID)] {
                print("META-PLAN \(label): \(text)")
            }
            #expect(parents.contains("COVERING INDEX manifests_graph"))
            #expect(headRoots.contains("manifests") && !headRoots.contains("SCAN m"))
            #expect(liveRoots.contains("retained_roots_live"))
            #expect(!rootToManifest.contains("SCAN"))
            #expect(references.contains("COVERING INDEX manifest_shards_shard"))
            #expect(shardsOfProject.contains("COVERING INDEX"))
            #expect(deleteManifest.contains("manifests_parent"))
            #expect(deleteShard.contains("manifest_shards_shard"))
            #expect(byID.contains("COVERING INDEX"))
            for text in [parents, headRoots, liveRoots, rootToManifest, references, shardsOfProject, deleteManifest, deleteShard, byID] {
                #expect(!text.contains("TEMP B-TREE"))
            }
        }
    }

    // MARK: The fixture: JSON written by the real store -> value -> database -> value

    private func read(_ url: URL) throws -> Data { try Data(contentsOf: url) }

    @Test func theFixtureStoreMovesIntoTheDatabaseAndBackWithoutLoss() async throws {
        let spec = MetaFixtureSpec.selectedByEnvironment
        let root = try MetaFixture.scratchRoot(for: spec)
        let fixture = try await MetaFixture.generate(spec: spec, root: root)
        defer { fixture.remove() }
        print("META-FIXTURE \(spec) shards=\(fixture.shardCount) generatedMs=\(fixture.milliseconds)")
        let store = try fixture.openStore()
        let projectDir = root.appendingPathComponent(spec.projectUUID.uuidString, isDirectory: true)
        let meta = try Meta.open(
            path: root.appendingPathComponent(Meta.fileName).path,
            options: .init(busyTimeoutMilliseconds: 5000))
        defer { meta.close() }
        let clock = ContinuousClock()
        func milliseconds(_ body: () async throws -> Void) async rethrows -> Int {
            let start = clock.now
            try await body()
            let parts = (clock.now - start).components
            return Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000)
        }

        // Heads (heads.json).
        var jsonHeads: Heads = [:]
        let headsReadMs = try await milliseconds { jsonHeads = try await store.strictWriterHeads(projectUUID: spec.projectUUID) }
        #expect(jsonHeads.count == spec.writers + spec.sessions)
        let headsFile = try read(projectDir.appendingPathComponent("heads.json"))
        try meta.replaceHeads(project: spec.projectUUID, with: jsonHeads)
        var dbHeads: Heads = [:]
        let dbHeadsMs = try await milliseconds { dbHeads = try meta.readHeads(project: spec.projectUUID) }
        #expect(dbHeads == jsonHeads)
        let reencodedHeads = try HydrangeaShardMetaJSON.canonicalHeads(dbHeads)
        #expect(reencodedHeads == headsFile)
        #expect(try HydrangeaShardMetaJSON.differences(original: headsFile, reencoded: reencodedHeads).isEmpty)

        // Retention ledger (retention-roots.json), in the file's own order.
        var jsonLedger: HydrangeaRetentionLedger?
        let ledgerReadMs = try await milliseconds { jsonLedger = try await store.readRetentionLedger(project: spec.projectUUID) }
        let ledger = try #require(jsonLedger)
        #expect(!ledger.streams.isEmpty)
        let ledgerFile = try read(projectDir.appendingPathComponent("retention-roots.json"))
        try meta.replaceRetentionLedger(project: spec.projectUUID, with: ledger)
        var dbLedger: HydrangeaRetentionLedger?
        let dbLedgerMs = try await milliseconds { dbLedger = try meta.readRetentionLedger(project: spec.projectUUID) }
        #expect(dbLedger == ledger)
        let reencodedLedger = try HydrangeaShardMetaJSON.canonicalLedger(try #require(dbLedger))
        #expect(reencodedLedger == ledgerFile)
        #expect(try HydrangeaShardMetaJSON.differences(original: ledgerFile, reencoded: reencodedLedger).isEmpty)

        // Writer epochs (writer-epochs.json).
        var epochs: [String: HydrangeaWriterEpochRecord] = [:]
        for writer in 0..<spec.writers {
            if let record = try await store.writerEpoch(projectUUID: spec.projectUUID, writerDeviceID: "writer-\(writer)") {
                epochs["writer-\(writer)"] = record
            }
        }
        #expect(epochs.count == spec.writers)
        try meta.replaceWriterEpochs(project: spec.projectUUID, with: epochs)
        #expect(try meta.readWriterEpochs(project: spec.projectUUID) == epochs)
        let epochsFile = try read(projectDir.appendingPathComponent("writer-epochs.json"))
        #expect(try HydrangeaShardMetaJSON.canonicalWriterEpochs(try meta.readWriterEpochs(project: spec.projectUUID)) == epochsFile)

        // Usage account (usage-account.json), when the store wrote one.
        let usageURL = projectDir.appendingPathComponent("usage-account.json")
        if FileManager.default.fileExists(atPath: usageURL.path) {
            let usageFile = try read(usageURL)
            let account = try Meta.usageDecoder().decode(HydrangeaPersistedUsageAccount.self, from: usageFile)
            try meta.writeUsageAccount(project: spec.projectUUID, account)
            let back = try #require(try meta.readUsageAccount(project: spec.projectUUID))
            #expect(back == account)
            let reencoded = try HydrangeaShardMetaJSON.canonicalUsageAccount(back)
            #expect(reencoded == usageFile)
            #expect(try HydrangeaShardMetaJSON.differences(original: usageFile, reencoded: reencoded).isEmpty)
        } else {
            print("META-FIXTURE no usage-account.json was written by the store; usage equivalence covered by the synthetic test")
        }

        // The evicting sidecar of the pending project, and the eviction journal (eviction-history.json).
        let pendingDir = root.appendingPathComponent(spec.pendingProjectUUID.uuidString, isDirectory: true)
        let sidecar = try read(pendingDir.appendingPathComponent("heads.evicting.json"))
        let parkedList = try JSONDecoder().decode([HydrangeaHead].self, from: sidecar)
        let parked = headsMap(parkedList)
        #expect(parked.count == 1)
        try meta.replaceHeads(project: spec.pendingProjectUUID, evicting: true, with: parked)
        try meta.markEvictingHeadsPresent(project: spec.pendingProjectUUID)
        #expect(try meta.readHeads(project: spec.pendingProjectUUID, evicting: true) == parked)
        #expect(try meta.evictingHeadsPresent(project: spec.pendingProjectUUID))
        #expect(try HydrangeaShardMetaJSON.canonicalHeads(parked) == sidecar)
        // heads.json of the pending project is the empty array: present, empty.
        let pendingHeads = try await store.strictWriterHeads(projectUUID: spec.pendingProjectUUID)
        #expect(pendingHeads.isEmpty)

        guard case .present(let history) = await store.evictionHistory() else {
            Issue.record("the fixture's eviction journal was not readable")
            return
        }
        #expect(history.records.count == 2)
        #expect(history.records.contains { $0.state == .prepared } && history.records.contains { $0.state == .completed })
        let historyFile = try read(root.appendingPathComponent("eviction-history.json"))
        try meta.replaceEvictionHistory(with: history)
        let dbHistory = try #require(try meta.readEvictionHistory())
        #expect(dbHistory == history)
        let reencodedHistory = try HydrangeaShardMetaJSON.canonicalEvictionHistory(dbHistory)
        #expect(reencodedHistory == historyFile)
        #expect(try HydrangeaShardMetaJSON.differences(original: historyFile, reencoded: reencodedHistory).isEmpty)

        // The manifest graph: every manifest file decoded with the project key, compared with the
        // garbage collector's own graph node and with the row read back.
        let crypto = HydrangeaCrypto(projectKey: try spec.projectKey())
        var graph = HydrangeaManifestGraph(key: try spec.projectKey())
        var expectedRows: [String: HydrangeaShardMetaManifestRow] = [:]
        let manifestsDir = projectDir.appendingPathComponent("manifests", isDirectory: true)
        for fanout in try FileManager.default.contentsOfDirectory(atPath: manifestsDir.path).sorted() where fanout.count == 2 {
            for name in try FileManager.default.contentsOfDirectory(atPath: manifestsDir.appendingPathComponent(fanout).path).sorted() {
                let blob = try read(manifestsDir.appendingPathComponent(fanout).appendingPathComponent(name))
                let manifest = try HydrangeaManifest.open(blob, with: crypto)
                graph.record(id: name, manifest: manifest, stamp: nil)
                expectedRows[name] = HydrangeaShardMetaManifestRow(id: name, manifest: manifest, byteCount: UInt64(blob.count))
            }
        }
        #expect(expectedRows.count == spec.totalManifests)
        let graphMs = try await milliseconds {
            try meta.transaction {
                for row in expectedRows.values { try meta.recordManifest(project: spec.projectUUID, row) }
            }
        }
        let rows = try meta.readManifests(project: spec.projectUUID)
        #expect(rows.count == expectedRows.count)
        for row in rows {
            #expect(row == expectedRows[row.id], "manifest row \(row.id.prefix(8))")
            let node = try #require(graph.presentNode(row.id))
            #expect(graph.parentID(node) == row.parentID)
            #expect(graph.ownerDeviceID(node) == row.ownerDeviceID)
            #expect(graph.sessionID(node) == row.sessionID)
            let entry = graph.nodes[Int(node)]
            #expect(entry.stream == row.stream)
            #expect(entry.ownerGeneration == row.ownerGeneration && entry.snapshotSeq == row.snapshotSeq)
            let references = graph.refRange(node).map { index -> HydrangeaShardMetaManifestRow.ShardRef in
                let ref = graph.shardRefs[Int(graph.refs[index])]
                return .init(id: graph.shardIDString(ref.shard), declaredBytes: ref.byteCount)
            }
            #expect(references == row.shards)
        }
        // Every manifest's parent that is held has a row; nothing else is a placeholder.
        #expect(rows.allSatisfy { $0.held && $0.indexed })

        // Sizes and read times (for the report; large sizes only matter).
        try meta.connection.checkpoint(.truncate)
        let pages = try meta.connection.scalar("PRAGMA page_count")
        let pageSize = try meta.connection.scalar("PRAGMA page_size")
        var tableBytes: [String: Int64] = [:]
        if let rowsOfStats = try? meta.connection.query(
            "SELECT name, SUM(pgsize) FROM dbstat GROUP BY name", [], { (try $0.text(0), try $0.int64(1)) })
        {
            for (name, bytes) in rowsOfStats { tableBytes[name] = bytes }
        }
        print("META-SIZE pages=\(pages) pageSize=\(pageSize) tables=\(tableBytes.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ","))")
        print("META-TIME jsonHeadsReadMs=\(headsReadMs) dbHeadsReadMs=\(dbHeadsMs) jsonLedgerReadMs=\(ledgerReadMs) dbLedgerReadMs=\(dbLedgerMs) manifestInsertMs=\(graphMs) heads=\(jsonHeads.count) ledgerPages=\(ledger.streams.count) manifests=\(rows.count)")
        #expect(try meta.connection.integrityCheck().isOK)
    }

    /// The cost of making ONE head durable, today's way (the store's `publishHeads`: whole-file
    /// replacement of `heads.json`, fsync of file and directory) and the database's (one commit, one
    /// WAL sync; on Darwin `F_FULLFSYNC`), on the same fixture store. MEASURED and printed, never
    /// asserted (a timing is not a test). The fixture is small; the comparison that matters is the
    /// number of drive flushes per head, and the `canary50k` run of the equivalence test above.
    @Test func theCostOfOneDurableHeadIsMeasuredNotAsserted() async throws {
        // `HYDRANGEA_META_COST_FIXTURE=mid5k` measures it on a larger store (a Mac generates that
        // one in minutes); the default is the tiny one.
        let spec = MetaFixtureSpec.named(
            ProcessInfo.processInfo.environment["HYDRANGEA_META_COST_FIXTURE"] ?? "tiny")
        let root = try MetaFixture.scratchRoot(for: spec)
        let fixture = try await MetaFixture.generate(spec: spec, root: root)
        defer { fixture.remove() }
        let store = try fixture.openStore()
        let key = try spec.projectKey()
        let crypto = HydrangeaCrypto(projectKey: key)
        let clock = ContinuousClock()
        func milliseconds(_ duration: Duration) -> Double {
            let parts = duration.components
            return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
        }
        let rounds = 15
        var heads: [HydrangeaHead] = []
        for round in 0..<rounds {
            var bytes = Data(count: 96)
            for index in 0..<96 { bytes[index] = UInt8(truncatingIfNeeded: round * 31 + index * 7 + 5) }
            let shardID = HydrangeaCrypto.blobID(bytes)
            try await store.putShard(ciphertext: bytes, expectedID: shardID, projectUUID: spec.projectUUID)
            let manifest = HydrangeaManifest(
                project: .init(uuid: spec.projectUUID), stream: .nativeTranscript,
                sessionID: "cost-\(round)", ownerDeviceID: "writer-0", ownerGeneration: 1, snapshotSeq: 1,
                parentManifest: nil, payloadKind: .jsonlSegment, segmentOffset: 0,
                shards: [.init(id: shardID, byteCount: 96)], createdAtMs: 1_752_000_000_000)
            let sealed = try manifest.sealed(with: crypto)
            try await store.putManifest(
                ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: spec.projectUUID)
            heads.append(manifest.head(manifestID: sealed.id))
        }
        let jsonStart = clock.now
        for head in heads {
            let results = await store.publishHeads([.advance(head)])
            let published = results.allSatisfy { $0.isPublished }
            #expect(published)
        }
        let jsonMs = milliseconds(clock.now - jsonStart) / Double(rounds)

        let folder = try Folder()
        defer { folder.cleanup() }
        let meta = try Meta.open(path: folder.database)
        defer { meta.close() }
        var current = try await store.strictWriterHeads(projectUUID: spec.projectUUID)
        try meta.replaceHeads(project: spec.projectUUID, with: current)
        let commits = meta.connection.commitCount
        let dbStart = clock.now
        for head in heads {
            var next = current
            let advanced = HydrangeaHead(
                key: head.key, manifestID: head.manifestID, ownerGeneration: head.ownerGeneration,
                snapshotSeq: head.snapshotSeq + 1, ownerDeviceID: head.ownerDeviceID)
            next[HydrangeaStoredHeadKey(head: advanced)] = advanced
            try meta.writeHeads(project: spec.projectUUID, from: current, to: next)
            current = next
        }
        let dbMs = milliseconds(clock.now - dbStart) / Double(rounds)
        #expect(meta.connection.commitCount - commits == rounds)
        let durability = try meta.connection.durabilitySettings()
        print("META-COMMIT headsInStore=\(current.count) jsonPublishHeadMs=\(String(format: "%.3f", jsonMs)) dbCommitHeadMs=\(String(format: "%.3f", dbMs)) durability=\(durability)")
    }
}

#endif
