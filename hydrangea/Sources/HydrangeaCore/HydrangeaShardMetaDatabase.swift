import Foundation
import HydrangeaProtocol

#if canImport(SQLite3) || canImport(CHydrangeaSQLite)

// The durability store's metadata database, schema version 1 (OPT-1.2, step W2). NOT WIRED: the
// store still keeps its bookkeeping in `heads.json`, `retention-roots.json`, `writer-epochs.json`,
// `usage-account.json`, `heads.evicting.json` and `eviction-history.json`; nothing in the product
// opens this database yet. This file defines what "the same data" means for each of those files,
// so the equivalence between a JSON value and its rows is exact and testable:
//
//     JSON file --(the store's own loader)--> value --(write)--> rows --(read)--> value
//
// and the value that comes out equals the value that went in. The readers and writers consume and
// produce the store's EXISTING value types (`HydrangeaHead` maps, `HydrangeaRetentionLedger`,
// `HydrangeaWriterEpochRecord`, `HydrangeaPersistedUsageAccount`, `HydrangeaEvictionHistory`) and
// run the same validations as the strict JSON loaders, on the way in and on the way out: a value or a
// row that today's loader refuses is refused here, never repaired, never stored.
//
// THE FILE: `hydrangea-meta.sqlite` (+ `-wal`, `-shm`), one per store root, opened through
// `HydrangeaSQLiteDatabase` (WAL, `synchronous=FULL`, owner-only). `PRAGMA application_id` is
// 0x48594D31 ('HYM1'), `PRAGMA user_version` is the schema version (1). A NEWER user_version is
// refused (`.newerSchema`), never guessed at; a file with another application_id, or a version-0
// file that already holds tables, is not ours (`.notAMetadataDatabase`).
//
// COLUMN ENCODINGS (the rules every table below follows):
// - UInt64 counters (generations, sequence numbers, byte counts, `updatedAtMs`): stored as the
//   Int64 with the SAME BIT PATTERN (`Int64(bitPattern:)`). Every value 0...UInt64.max survives;
//   values below 2^63 (every real one) read as themselves, values from 2^63 read negative in a
//   shell. SQL ordering on these columns is therefore NOT numeric above 2^63: no query orders or
//   compares them (the GC walks parent links; every order the value types depend on is a stored
//   position `ord`).
// - `Int` fields inside JSON blobs stay in the blob (JSON numbers).
// - Ids (manifest and shard ids): a canonical id (exactly 64 lowercase hex characters, the form
//   `HydrangeaCrypto.blobID` makes) is a 32-byte BLOB; ANY other string (uppercase hex, another
//   length, empty: an id a decryptable manifest merely claims) is stored as TEXT, verbatim. The two
//   storage classes never compare equal, so no exotic id can alias a canonical one (the freeze's
//   0xFF-prefix scheme could collide with a raw id that starts with 0xFF). Such columns are declared
//   without a type so SQLite applies no affinity and keeps the class it was given.
// - Text: UTF-8, compared by SQLite byte for byte (BINARY collation). Swift compares Strings by
//   canonical equivalence, so two keys that differ only in Unicode normalisation are one key to the
//   store's dictionaries and two rows here; a read that meets such a pair refuses it as a duplicate.
// - Absent optional text/ints are SQL NULL, except inside a PRIMARY KEY (which cannot hold NULL):
//   `session` and `writer` use '' for "none". A value whose real session or writer is the empty
//   string is refused on write (the heads loader refuses empty ones already; the ledger loader does
//   not check sessions: such a page is refused here, which makes a migration leave that project on
//   JSON rather than alter a key).
// - Booleans are 0/1 with CHECKs. Enumerations are small integer codes fixed by an exhaustive
//   `switch` below (a new case is a compile error until it is given a code); an unknown code on
//   read is a refusal, exactly as an unknown raw value fails the JSON decode of the whole file.
// - Lists that belong to a value (a head's retained roots, a page's advertised roots and records,
//   the manifest's shard references) are rows with a position `ord` (0...n-1, contiguous, checked
//   on read), not blobs: a checkpoint then writes one new row, not the whole list.
// - The usage account and each eviction record stay canonical JSON blobs (the very encoders of the
//   files they replace): they are written whole, are small, and carry floating-point dates.
//
// UNKNOWN KEYS. Every decoder of these files ignores keys it does not know (synthesized or
// hand-written `Decodable`), and the store re-encodes from values at its next write, so an unknown key
// in a JSON file is already dropped by today's store the first time it writes that file. The database
// keeps exactly the value the decoder produced, so it drops the same keys. Nothing is lost
// SILENTLY: `HydrangeaShardMetaJSON.differences(original:reencoded:)` lists every key path of the
// original file the re-encoded value does not carry; the migration (W3) must run it on every file
// and treat a non-empty answer as "refuse this project" (or log it), per the owner's decision.

/// Why a metadata-database call refused (SQLite's own failures propagate as `HydrangeaSQLiteError`).
enum HydrangeaShardMetaError: Error, Equatable, CustomStringConvertible {
    /// The file's `user_version` is newer than this build understands.
    case newerSchema(found: Int32, supported: Int32)
    /// Another application's database, a half-created file, or a negative version.
    case notAMetadataDatabase(String)
    /// A table or index the schema needs is missing.
    case schemaDamaged(String)
    /// A value or a row that today's strict JSON loader refuses. Never quotes row content.
    case invalid(String)

    var description: String {
        switch self {
        case .newerSchema(let found, let supported):
            return "metadata database speaks schema \(found); this build understands up to \(supported)"
        case .notAMetadataDatabase(let why): return "not a metadata database: \(why)"
        case .schemaDamaged(let what): return "metadata database schema is damaged: \(what)"
        case .invalid(let what): return "metadata database: \(what)"
        }
    }
}

/// One manifest of the graph, as the garbage collector's compact graph holds it
/// (`HydrangeaManifestGraph.Node` + its shard references) plus the key generation start-up checks.
struct HydrangeaShardMetaManifestRow: Equatable {
    struct ShardRef: Equatable {
        var id: String
        var declaredBytes: UInt64
    }

    var id: String
    /// The manifest's file is held. False is a PLACEHOLDER: an id some held manifest names as its
    /// parent, kept so a walk reports the id it hit.
    var held: Bool
    /// The manifest was decoded: the optional scalars below are set. Implies `held`.
    var indexed: Bool
    var parentID: String?
    var stream: HydrangeaStreamKind?
    var sessionID: String?
    var ownerDeviceID: String?
    var ownerGeneration: UInt64?
    var snapshotSeq: UInt64?
    var keyGeneration: UInt64?
    /// The manifest file's size.
    var byteCount: UInt64?
    /// nil = no stamp (`HydrangeaManifestFileStamp.unknown`).
    var fileStamp: HydrangeaManifestFileStamp?
    /// In the manifest's order. Empty for a placeholder or an undecoded row.
    var shards: [ShardRef]

    init(
        id: String, held: Bool = true, indexed: Bool = false, parentID: String? = nil,
        stream: HydrangeaStreamKind? = nil, sessionID: String? = nil, ownerDeviceID: String? = nil,
        ownerGeneration: UInt64? = nil, snapshotSeq: UInt64? = nil, keyGeneration: UInt64? = nil,
        byteCount: UInt64? = nil, fileStamp: HydrangeaManifestFileStamp? = nil,
        shards: [ShardRef] = []
    ) {
        self.id = id
        self.held = held
        self.indexed = indexed
        self.parentID = parentID
        self.stream = stream
        self.sessionID = sessionID
        self.ownerDeviceID = ownerDeviceID
        self.ownerGeneration = ownerGeneration
        self.snapshotSeq = snapshotSeq
        self.keyGeneration = keyGeneration
        self.byteCount = byteCount
        self.fileStamp = fileStamp
        self.shards = shards
    }

    /// The row of a decoded manifest (what `HydrangeaManifestGraph.record` keeps, plus the key
    /// generation).
    init(
        id: String, manifest: HydrangeaManifest, byteCount: UInt64? = nil,
        fileStamp: HydrangeaManifestFileStamp? = nil
    ) {
        self.init(
            id: id, held: true, indexed: true, parentID: manifest.parentManifest,
            stream: manifest.stream, sessionID: manifest.sessionID,
            ownerDeviceID: manifest.ownerDeviceID, ownerGeneration: manifest.ownerGeneration,
            snapshotSeq: manifest.snapshotSeq, keyGeneration: manifest.keyGeneration,
            byteCount: byteCount, fileStamp: fileStamp,
            shards: manifest.shards.map { ShardRef(id: $0.id, declaredBytes: $0.byteCount) })
    }

    /// A placeholder row: an id known only as somebody's parent.
    static func placeholder(_ id: String) -> HydrangeaShardMetaManifestRow {
        HydrangeaShardMetaManifestRow(id: id, held: false)
    }
}

/// The metadata database. One connection, one owner (the store actor); every method is atomic
/// (one transaction, or the caller's when called inside `transaction(_:_:)`).
final class HydrangeaShardMetaDatabase: @unchecked Sendable {
    typealias Heads = [HydrangeaStoredHeadKey: HydrangeaHead]

    static let schemaVersion: Int32 = 1
    static let applicationID: Int32 = 0x4859_4D31
    static let fileName = "hydrangea-meta.sqlite"

    /// The connection, for tests (query plans, counters) and the migration's own statements.
    let connection: HydrangeaSQLiteDatabase
    private let gate = NSRecursiveLock()
    private var transactionOpen = false

    private init(connection: HydrangeaSQLiteDatabase) {
        self.connection = connection
    }

    deinit { connection.close() }

    func close() { connection.close() }

    // MARK: - Open, create, verify

    /// Opens (creating it for a writer) the database at an absolute path. A brand-new file gets the
    /// schema in ONE transaction together with its version stamp, so a crash leaves no half schema.
    static func open(
        path: String, options: HydrangeaSQLiteDatabase.Options = HydrangeaSQLiteDatabase.Options()
    ) throws -> HydrangeaShardMetaDatabase {
        let connection = try HydrangeaSQLiteDatabase.open(path: path, options: options)
        do {
            try prepare(connection, readOnly: options.readOnly)
        } catch {
            connection.close()
            throw error
        }
        return HydrangeaShardMetaDatabase(connection: connection)
    }

    private static func prepare(_ db: HydrangeaSQLiteDatabase, readOnly: Bool) throws {
        func objectCount() throws -> Int64 {
            guard case .integer(let count) = try db.scalar(
                "SELECT COUNT(*) FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'")
            else { return 0 }
            return count
        }
        func storedApplicationID() throws -> Int64 {
            guard case .integer(let id) = try db.scalar("PRAGMA application_id") else { return 0 }
            return id
        }
        var version = try db.userVersion()
        if version < 0 { throw HydrangeaShardMetaError.notAMetadataDatabase("negative version") }
        if version > schemaVersion {
            throw HydrangeaShardMetaError.newerSchema(found: version, supported: schemaVersion)
        }
        if version == 0 {
            guard !readOnly else {
                throw HydrangeaShardMetaError.notAMetadataDatabase("no schema in a read-only file")
            }
            try db.transaction(.immediate) { tx in
                // Re-read under the write lock: another opener may have created it a moment ago.
                version = try tx.userVersion()
                guard version == 0 else { return }
                guard try objectCount() == 0 else {
                    throw HydrangeaShardMetaError.notAMetadataDatabase(
                        "a file with tables and no version")
                }
                try tx.executeScript(schemaSQL)
                try tx.run("PRAGMA application_id = 1213812017")  // 0x48594D31, 'HYM1'
                try tx.setUserVersion(schemaVersion)
                try tx.run(
                    "INSERT INTO meta(key, value) VALUES('schema_created_version', ?)",
                    [.blob(Data("1".utf8))])
            }
            version = try db.userVersion()
            if version > schemaVersion {
                throw HydrangeaShardMetaError.newerSchema(found: version, supported: schemaVersion)
            }
        }
        guard try storedApplicationID() == Int64(Self.applicationID) else {
            throw HydrangeaShardMetaError.notAMetadataDatabase("another application id")
        }
        let present = Set(
            try db.query(
                "SELECT name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'", []
            ) { try $0.text(0) })
        for name in expectedObjects where !present.contains(name) {
            throw HydrangeaShardMetaError.schemaDamaged("missing \(name)")
        }
    }

    /// Every table and index the schema creates (the `sqlite_autoindex_*` ones excluded).
    static let expectedObjects: [String] = [
        "meta", "projects", "heads", "head_retention_roots", "retention_pages", "retention_pages_ord",
        "retention_advertised", "retained_roots", "retained_roots_live", "writer_epochs",
        "usage_accounts", "eviction_journal", "manifests", "manifests_graph", "manifests_parent",
        "shards", "manifest_shards", "manifest_shards_shard",
    ]

    /// Schema version 1. Plain words:
    ///  - `projects`: one row per project (its UUID, whether a retention ledger / an evicting-heads
    ///    sidecar EXISTS, the migration's bookkeeping columns). Every other per-project row hangs
    ///    off it and goes with it (`ON DELETE CASCADE`): dropping a project is one statement.
    ///  - `heads`: one row per stored head key (stream, session, writer) and per `evicting` side
    ///    (0 = `heads.json`, 1 = the parked `heads.evicting.json`). `head_retention_roots`: the
    ///    roots of that head's retention assertion, in order.
    ///  - `retention_pages`: one row per page of the retention ledger, at a stored position `ord`;
    ///    `retention_advertised` the page's advertised roots in order; `retained_roots` its records
    ///    in order, with their state.
    ///  - `writer_epochs`, `usage_accounts`, `eviction_journal`: as their files.
    ///  - `manifests` (the graph's nodes; a placeholder is `held = 0`), `shards`, `manifest_shards`
    ///    (a manifest's shard references in order).
    /// Foreign keys: children cascade from their parent project / head / page / manifest. The two
    /// that point INTO the graph are fail-closed and deferred to commit: a manifest row cannot be
    /// deleted while another row names it as parent, and a shard row cannot be deleted while a
    /// manifest still references it (the sweep demotes to a placeholder or deletes the whole dead
    /// set in one transaction; a dangling parent would silently shorten a reachability walk).
    static let schemaSQL = """
        CREATE TABLE meta(key TEXT PRIMARY KEY, value BLOB NOT NULL) WITHOUT ROWID;
        CREATE TABLE projects(
          id INTEGER PRIMARY KEY,
          uuid BLOB NOT NULL UNIQUE CHECK(length(uuid) = 16),
          state INTEGER NOT NULL DEFAULT 0 CHECK(state IN (0, 1, 2)),
          ledger_present INTEGER NOT NULL DEFAULT 0 CHECK(ledger_present IN (0, 1)),
          evicting_present INTEGER NOT NULL DEFAULT 0 CHECK(evicting_present IN (0, 1)),
          imported_from TEXT,
          import_digest BLOB);
        CREATE TABLE heads(
          project INTEGER NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
          evicting INTEGER NOT NULL CHECK(evicting IN (0, 1)),
          stream INTEGER NOT NULL, session TEXT NOT NULL, writer TEXT NOT NULL,
          manifest NOT NULL,
          owner_generation INTEGER NOT NULL, snapshot_seq INTEGER NOT NULL,
          owner_device TEXT, key_generation INTEGER,
          key_missing INTEGER NOT NULL CHECK(key_missing IN (0, 1)),
          retention_v INTEGER, retention_count INTEGER, retention_digest TEXT,
          PRIMARY KEY(project, evicting, stream, session, writer)) WITHOUT ROWID;
        CREATE TABLE head_retention_roots(
          project INTEGER NOT NULL, evicting INTEGER NOT NULL, stream INTEGER NOT NULL,
          session TEXT NOT NULL, writer TEXT NOT NULL,
          ord INTEGER NOT NULL, manifest NOT NULL,
          owner_generation INTEGER NOT NULL, snapshot_seq INTEGER NOT NULL, successor NOT NULL,
          PRIMARY KEY(project, evicting, stream, session, writer, ord),
          FOREIGN KEY(project, evicting, stream, session, writer)
            REFERENCES heads(project, evicting, stream, session, writer) ON DELETE CASCADE
        ) WITHOUT ROWID;
        CREATE TABLE retention_pages(
          project INTEGER NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
          stream INTEGER NOT NULL, session TEXT NOT NULL, writer TEXT NOT NULL,
          ord INTEGER NOT NULL,
          stamp_manifest, stamp_owner_generation INTEGER, stamp_snapshot_seq INTEGER,
          legacy_writer_gap INTEGER NOT NULL CHECK(legacy_writer_gap IN (0, 1)),
          CHECK((stamp_manifest IS NULL) = (stamp_owner_generation IS NULL)
            AND (stamp_manifest IS NULL) = (stamp_snapshot_seq IS NULL)),
          PRIMARY KEY(project, stream, session, writer)) WITHOUT ROWID;
        CREATE UNIQUE INDEX retention_pages_ord ON retention_pages(project, ord);
        CREATE TABLE retention_advertised(
          project INTEGER NOT NULL, stream INTEGER NOT NULL, session TEXT NOT NULL,
          writer TEXT NOT NULL, ord INTEGER NOT NULL, manifest NOT NULL,
          PRIMARY KEY(project, stream, session, writer, ord),
          FOREIGN KEY(project, stream, session, writer)
            REFERENCES retention_pages(project, stream, session, writer) ON DELETE CASCADE
        ) WITHOUT ROWID;
        CREATE TABLE retained_roots(
          project INTEGER NOT NULL, stream INTEGER NOT NULL, session TEXT NOT NULL,
          writer TEXT NOT NULL, ord INTEGER NOT NULL, manifest NOT NULL,
          owner_generation INTEGER NOT NULL, snapshot_seq INTEGER NOT NULL, successor NOT NULL,
          state INTEGER NOT NULL CHECK(state IN (0, 1, 2, 3)),
          PRIMARY KEY(project, stream, session, writer, ord),
          FOREIGN KEY(project, stream, session, writer)
            REFERENCES retention_pages(project, stream, session, writer) ON DELETE CASCADE
        ) WITHOUT ROWID;
        CREATE INDEX retained_roots_live ON retained_roots(project, manifest, state) WHERE state <> 2;
        CREATE TABLE writer_epochs(
          project INTEGER NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
          writer TEXT NOT NULL CHECK(writer <> ''),
          owner_generation INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL,
          PRIMARY KEY(project, writer)) WITHOUT ROWID;
        CREATE TABLE usage_accounts(
          project INTEGER PRIMARY KEY REFERENCES projects(id) ON DELETE CASCADE,
          account BLOB NOT NULL);
        CREATE TABLE eviction_journal(seq INTEGER PRIMARY KEY, record BLOB NOT NULL);
        CREATE TABLE manifests(
          id INTEGER PRIMARY KEY,
          project INTEGER NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
          manifest_id NOT NULL,
          held INTEGER NOT NULL CHECK(held IN (0, 1)),
          indexed INTEGER NOT NULL CHECK(indexed IN (0, 1)),
          parent INTEGER REFERENCES manifests(id) DEFERRABLE INITIALLY DEFERRED,
          stream INTEGER, session TEXT, owner_device TEXT, owner_generation INTEGER,
          snapshot_seq INTEGER, key_generation INTEGER, byte_count INTEGER, file_stamp BLOB,
          CHECK(indexed = 0 OR (held = 1 AND stream IS NOT NULL AND owner_device IS NOT NULL
            AND owner_generation IS NOT NULL AND snapshot_seq IS NOT NULL)),
          UNIQUE(project, manifest_id));
        CREATE INDEX manifests_graph ON manifests(project, parent);
        CREATE INDEX manifests_parent ON manifests(parent);
        CREATE TABLE shards(
          id INTEGER PRIMARY KEY,
          project INTEGER NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
          shard_id NOT NULL, byte_count INTEGER NOT NULL,
          present INTEGER NOT NULL CHECK(present IN (0, 1)),
          UNIQUE(project, shard_id));
        CREATE TABLE manifest_shards(
          manifest INTEGER NOT NULL REFERENCES manifests(id) ON DELETE CASCADE,
          ord INTEGER NOT NULL,
          shard INTEGER NOT NULL REFERENCES shards(id) DEFERRABLE INITIALLY DEFERRED,
          declared_bytes INTEGER NOT NULL,
          PRIMARY KEY(manifest, ord)) WITHOUT ROWID;
        CREATE INDEX manifest_shards_shard ON manifest_shards(shard);
        """

    // MARK: - Transactions

    /// Runs `body` in one transaction. Inside an open transaction of this object the body simply
    /// joins it (an error then rolls the OUTER transaction back).
    @discardableResult
    func transaction<T>(
        _ mode: HydrangeaSQLiteTransactionMode = .immediate, _ body: () throws -> T
    ) throws -> T {
        gate.lock()
        defer { gate.unlock() }
        if transactionOpen { return try body() }
        return try connection.transaction(mode) { _ in
            transactionOpen = true
            defer { transactionOpen = false }
            return try body()
        }
    }

    private func read<T>(_ body: () throws -> T) throws -> T {
        try transaction(.deferred, body)
    }

    @discardableResult
    private func write<T>(_ body: () throws -> T) throws -> T {
        try transaction(.immediate, body)
    }

    // MARK: - Meta, projects

    func metaValue(_ key: String) throws -> Data? {
        try connection.queryFirst("SELECT value FROM meta WHERE key = ?", [.text(key)]) {
            try $0.blob(0)
        }
    }

    func setMetaValue(_ key: String, _ value: Data) throws {
        try connection.run(
            """
            INSERT INTO meta(key, value) VALUES(?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value
            """, [.text(key), .blob(value)])
    }

    /// The project's row number, or nil when it has no row.
    func projectRowID(_ uuid: UUID) throws -> Int64? {
        try connection.queryFirst(
            "SELECT id FROM projects WHERE uuid = ?", [.blob(Self.uuidBytes(uuid))]
        ) { try $0.int64(0) }
    }

    /// The project's row number, creating the row when it has none. Call inside a write.
    @discardableResult
    func ensureProject(_ uuid: UUID) throws -> Int64 {
        try write {
            if let id = try projectRowID(uuid) { return id }
            try connection.run(
                "INSERT INTO projects(uuid) VALUES(?)", [.blob(Self.uuidBytes(uuid))])
            return connection.lastInsertRowID
        }
    }

    func knownProjects() throws -> [UUID] {
        try read {
            try connection.query("SELECT uuid FROM projects ORDER BY id", []) {
                try Self.uuid(from: try $0.blob(0))
            }
        }
    }

    /// Removes the project and everything that hangs off it, in one statement.
    func dropProject(_ uuid: UUID) throws {
        try write {
            try connection.run(
                "DELETE FROM projects WHERE uuid = ?", [.blob(Self.uuidBytes(uuid))])
        }
    }

    private func requireProject(_ uuid: UUID) throws -> Int64 {
        guard let id = try projectRowID(uuid) else {
            throw HydrangeaShardMetaError.invalid("unknown project")
        }
        return id
    }

    // MARK: - Heads

    /// The project's heads (`evicting: false` = `heads.json`, `true` = the parked sidecar), exactly
    /// the map `loadHeadsStrict` / `decodeHeads` would return for the same data, with the same
    /// validations. A project with no rows answers `[:]`; whether the sidecar EXISTS is
    /// `evictingHeadsPresent(_:)`.
    func readHeads(project uuid: UUID, evicting: Bool = false) throws -> Heads {
        try read {
            guard let project = try projectRowID(uuid) else { return [:] }
            var roots: [Lane: [HydrangeaRetainedRestoreRoot]] = [:]
            try connection.forEachRow(
                """
                SELECT stream, session, writer, ord, manifest, owner_generation, snapshot_seq,
                       successor
                FROM head_retention_roots WHERE project = ? AND evicting = ?
                ORDER BY stream, session, writer, ord
                """, [.integer(project), .integer(evicting ? 1 : 0)]
            ) { row in
                let lane = Lane(
                    stream: try row.int64(0), session: try row.text(1), writer: try row.text(2))
                let position = try row.int64(3)
                guard position == Int64(roots[lane]?.count ?? 0) else {
                    throw HydrangeaShardMetaError.invalid("head retained roots are not contiguous")
                }
                roots[lane, default: []].append(
                    HydrangeaRetainedRestoreRoot(
                        manifestID: try Codec.id(row, 4),
                        ownerGeneration: try Codec.unsigned(row, 5),
                        snapshotSeq: try Codec.unsigned(row, 6),
                        successorCheckpointManifestID: try Codec.id(row, 7)))
                return true
            }
            var heads: Heads = [:]
            try connection.forEachRow(
                """
                SELECT stream, session, writer, manifest, owner_generation, snapshot_seq,
                       owner_device, key_generation, key_missing, retention_v, retention_count,
                       retention_digest
                FROM heads WHERE project = ? AND evicting = ?
                ORDER BY stream, session, writer
                """, [.integer(project), .integer(evicting ? 1 : 0)]
            ) { row in
                let lane = Lane(
                    stream: try row.int64(0), session: try row.text(1), writer: try row.text(2))
                var retention: HydrangeaHeadRetention?
                if let version = try row.optionalInt64(9) {
                    guard let versionValue = Int(exactly: version) else {
                        throw HydrangeaShardMetaError.invalid("retention version out of range")
                    }
                    var count: Int?
                    if let raw = try row.optionalInt64(10) {
                        guard let exact = Int(exactly: raw) else {
                            throw HydrangeaShardMetaError.invalid("retained root count out of range")
                        }
                        count = exact
                    }
                    retention = HydrangeaHeadRetention(
                        v: versionValue, retainedRestoreRoots: roots[lane] ?? [],
                        retainedRestoreRootCount: count,
                        retainedRestoreRootsDigest: try row.optionalText(11))
                } else if roots[lane] != nil {
                    throw HydrangeaShardMetaError.invalid("retained roots of a head without retention")
                }
                let head = HydrangeaHead(
                    key: HydrangeaStreamKey(
                        projectUUID: uuid, stream: try Codec.stream(try row.int64(0)),
                        sessionID: lane.session.isEmpty ? nil : lane.session),
                    manifestID: try Codec.id(row, 3),
                    ownerGeneration: try Codec.unsigned(row, 4),
                    snapshotSeq: try Codec.unsigned(row, 5),
                    keyMissing: try Codec.flag(row, 8), retention: retention,
                    ownerDeviceID: try row.optionalText(6),
                    keyGeneration: try row.optionalInt64(7).map { UInt64(bitPattern: $0) })
                let key = HydrangeaStoredHeadKey(head: head)
                guard Codec.writerColumn(key) == lane.writer else {
                    throw HydrangeaShardMetaError.invalid("head filed under another writer")
                }
                try Self.validate(head)
                guard heads[key] == nil else {
                    throw HydrangeaShardMetaError.invalid("duplicate stored head key")
                }
                heads[key] = head
                return true
            }
            return heads
        }
    }

    /// Replaces the project's heads by `new`, writing only the rows that differ from `base`.
    /// `base` MUST be what `readHeads` returned for the same project and side inside the same
    /// transaction (the diff is computed in memory; a stale base writes a wrong diff).
    func writeHeads(project uuid: UUID, evicting: Bool = false, from base: Heads, to new: Heads) throws {
        // Validate everything that will be written, before the first statement.
        for (key, head) in new where base[key] != head {
            try Self.validate(head, key: key, project: uuid)
        }
        try write {
            let project = try ensureProject(uuid)
            let side = Int64(evicting ? 1 : 0)
            for key in base.keys where new[key] == nil {
                try connection.run(
                    "DELETE FROM heads WHERE project = ? AND evicting = ? AND stream = ? AND session = ? AND writer = ?",
                    [.integer(project), .integer(side), .integer(Codec.streamCode(key.streamKey.stream)),
                     .text(key.streamKey.sessionID ?? ""), .text(Codec.writerColumn(key))])
            }
            for (key, head) in new where base[key] != head {
                let session = key.streamKey.sessionID ?? ""
                let writer = Codec.writerColumn(key)
                let stream = Codec.streamCode(key.streamKey.stream)
                let retention = head.retention
                var headParameters: [HydrangeaSQLiteValue] = [
                    .integer(project), .integer(side), .integer(stream), .text(session), .text(writer),
                ]
                headParameters.append(Codec.id(head.manifestID))
                headParameters.append(Codec.unsigned(head.ownerGeneration))
                headParameters.append(Codec.unsigned(head.snapshotSeq))
                headParameters.append(Codec.optionalText(head.ownerDeviceID))
                headParameters.append(Codec.optionalUnsigned(head.keyGeneration))
                headParameters.append(.integer(head.keyMissing ? 1 : 0))
                headParameters.append(Codec.optionalInteger(retention.map { Int64($0.v) }))
                headParameters.append(
                    Codec.optionalInteger(retention?.retainedRestoreRootCount.map { Int64($0) }))
                headParameters.append(Codec.optionalText(retention?.retainedRestoreRootsDigest))
                try connection.run(
                    """
                    INSERT INTO heads(project, evicting, stream, session, writer, manifest,
                        owner_generation, snapshot_seq, owner_device, key_generation, key_missing,
                        retention_v, retention_count, retention_digest)
                    VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(project, evicting, stream, session, writer) DO UPDATE SET
                        manifest = excluded.manifest,
                        owner_generation = excluded.owner_generation,
                        snapshot_seq = excluded.snapshot_seq,
                        owner_device = excluded.owner_device,
                        key_generation = excluded.key_generation,
                        key_missing = excluded.key_missing,
                        retention_v = excluded.retention_v,
                        retention_count = excluded.retention_count,
                        retention_digest = excluded.retention_digest
                    """,
                    headParameters)
                try diffRoots(
                    old: base[key]?.retention?.retainedRestoreRoots ?? [],
                    new: retention?.retainedRestoreRoots ?? [],
                    insert: { position, root in
                        try connection.run(
                            """
                            INSERT INTO head_retention_roots(project, evicting, stream, session,
                                writer, ord, manifest, owner_generation, snapshot_seq, successor)
                            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                            ON CONFLICT(project, evicting, stream, session, writer, ord) DO UPDATE SET
                                manifest = excluded.manifest,
                                owner_generation = excluded.owner_generation,
                                snapshot_seq = excluded.snapshot_seq,
                                successor = excluded.successor
                            """,
                            [.integer(project), .integer(side), .integer(stream), .text(session),
                             .text(writer), .integer(Int64(position)), Codec.id(root.manifestID),
                             Codec.unsigned(root.ownerGeneration), Codec.unsigned(root.snapshotSeq),
                             Codec.id(root.successorCheckpointManifestID)])
                    },
                    truncate: { keep in
                        try connection.run(
                            """
                            DELETE FROM head_retention_roots WHERE project = ? AND evicting = ?
                                AND stream = ? AND session = ? AND writer = ? AND ord >= ?
                            """,
                            [.integer(project), .integer(side), .integer(stream), .text(session),
                             .text(writer), .integer(Int64(keep))])
                    })
            }
            if evicting {
                try connection.run(
                    "UPDATE projects SET evicting_present = 1 WHERE id = ?", [.integer(project)])
            }
        }
    }

    /// Reads the heads and replaces them by `new` in one transaction (the diff against what is
    /// stored). For the migration and tests; the store passes its own snapshot to `writeHeads`.
    func replaceHeads(project uuid: UUID, evicting: Bool = false, with new: Heads) throws {
        try write {
            let base = try readHeads(project: uuid, evicting: evicting)
            try writeHeads(project: uuid, evicting: evicting, from: base, to: new)
        }
    }

    /// Whether the parked-heads sidecar (`heads.evicting.json`) exists, empty or not: an absent
    /// sidecar and an empty one are different answers (`restoreOrFinalize`).
    func evictingHeadsPresent(project uuid: UUID) throws -> Bool {
        try read {
            try connection.queryFirst(
                "SELECT evicting_present FROM projects WHERE uuid = ?", [.blob(Self.uuidBytes(uuid))]
            ) { try $0.int64(0) } == 1
        }
    }

    /// Removes the sidecar: its heads and its presence mark.
    func removeEvictingHeads(project uuid: UUID) throws {
        try write {
            guard let project = try projectRowID(uuid) else { return }
            try connection.run(
                "DELETE FROM heads WHERE project = ? AND evicting = 1", [.integer(project)])
            try connection.run(
                "UPDATE projects SET evicting_present = 0 WHERE id = ?", [.integer(project)])
        }
    }

    /// Marks the sidecar present (even when it holds no heads).
    func markEvictingHeadsPresent(project uuid: UUID) throws {
        try write {
            let project = try ensureProject(uuid)
            try connection.run(
                "UPDATE projects SET evicting_present = 1 WHERE id = ?", [.integer(project)])
        }
    }

    // MARK: - Retention ledger

    /// The project's ledger, or nil when it has none (the `.absent` of `loadRetentionLedgerStrict`;
    /// a ledger with no pages is `present` and is NOT nil). Same validations as the strict loader.
    func readRetentionLedger(project uuid: UUID) throws -> HydrangeaRetentionLedger? {
        try read {
            guard let project = try projectRowID(uuid), try ledgerPresent(project) else { return nil }
            var advertised: [Lane: [String]] = [:]
            try connection.forEachRow(
                """
                SELECT stream, session, writer, ord, manifest FROM retention_advertised
                WHERE project = ? ORDER BY stream, session, writer, ord
                """, [.integer(project)]
            ) { row in
                let lane = Lane(
                    stream: try row.int64(0), session: try row.text(1), writer: try row.text(2))
                guard try row.int64(3) == Int64(advertised[lane]?.count ?? 0) else {
                    throw HydrangeaShardMetaError.invalid("advertised roots are not contiguous")
                }
                advertised[lane, default: []].append(try Codec.id(row, 4))
                return true
            }
            var records: [Lane: [HydrangeaRetainedRootRecord]] = [:]
            try connection.forEachRow(
                """
                SELECT stream, session, writer, ord, manifest, owner_generation, snapshot_seq,
                       successor, state
                FROM retained_roots WHERE project = ? ORDER BY stream, session, writer, ord
                """, [.integer(project)]
            ) { row in
                let lane = Lane(
                    stream: try row.int64(0), session: try row.text(1), writer: try row.text(2))
                guard try row.int64(3) == Int64(records[lane]?.count ?? 0) else {
                    throw HydrangeaShardMetaError.invalid("retained roots are not contiguous")
                }
                records[lane, default: []].append(
                    HydrangeaRetainedRootRecord(
                        root: HydrangeaRetainedRestoreRoot(
                            manifestID: try Codec.id(row, 4),
                            ownerGeneration: try Codec.unsigned(row, 5),
                            snapshotSeq: try Codec.unsigned(row, 6),
                            successorCheckpointManifestID: try Codec.id(row, 7)),
                        state: try Codec.rootState(try row.int64(8))))
                return true
            }
            var streams: [HydrangeaRetentionStreamLedger] = []
            var seen = Set<HydrangeaStoredHeadKey>()
            var pages = 0
            try connection.forEachRow(
                """
                SELECT stream, session, writer, stamp_manifest, stamp_owner_generation,
                       stamp_snapshot_seq, legacy_writer_gap
                FROM retention_pages WHERE project = ? ORDER BY ord
                """, [.integer(project)]
            ) { row in
                let lane = Lane(
                    stream: try row.int64(0), session: try row.text(1), writer: try row.text(2))
                var stamp: HydrangeaRetentionHeadStamp?
                if try !row.isNull(3) {
                    stamp = HydrangeaRetentionHeadStamp(
                        manifestID: try Codec.id(row, 3),
                        ownerGeneration: try Codec.unsigned(row, 4),
                        snapshotSeq: try Codec.unsigned(row, 5))
                }
                let streamKey = HydrangeaStreamKey(
                    projectUUID: uuid, stream: try Codec.stream(lane.stream),
                    sessionID: lane.session.isEmpty ? nil : lane.session)
                let page = HydrangeaRetentionStreamLedger(
                    key: streamKey, head: stamp, advertisedRoots: advertised[lane] ?? [],
                    ledger: records[lane] ?? [], legacyWriterGap: try Codec.flag(row, 6),
                    writerDeviceID: lane.writer.isEmpty ? nil : lane.writer)
                // The initializer drops a writer on a stream that has none; a row that carries
                // one is the loader's "invalid writer discriminator".
                guard page.storedHeadKey == HydrangeaStoredHeadKey(
                    streamKey: streamKey, writerDeviceID: lane.writer.isEmpty ? nil : lane.writer),
                    page.writerDeviceID == (lane.writer.isEmpty ? nil : lane.writer)
                else { throw HydrangeaShardMetaError.invalid("invalid writer discriminator") }
                try Self.validate(page, project: uuid)
                guard seen.insert(page.storedHeadKey).inserted else {
                    throw HydrangeaShardMetaError.invalid("duplicate stored head key")
                }
                streams.append(page)
                pages += 1
                return true
            }
            guard advertised.count <= pages, records.count <= pages else {
                throw HydrangeaShardMetaError.invalid("ledger rows of an unknown page")
            }
            return HydrangeaRetentionLedger(v: HydrangeaRetentionLedger.version, streams: streams)
        }
    }

    /// One page of the ledger, or nil.
    func readRetentionPage(
        project uuid: UUID, key: HydrangeaStoredHeadKey
    ) throws -> HydrangeaRetentionStreamLedger? {
        try read {
            guard let project = try projectRowID(uuid) else { return nil }
            let stream = Codec.streamCode(key.streamKey.stream)
            let session = key.streamKey.sessionID ?? ""
            let writer = Codec.writerColumn(key)
            let lane = [
                HydrangeaSQLiteValue.integer(project), .integer(stream), .text(session), .text(writer),
            ]
            let advertised = try connection.query(
                """
                SELECT ord, manifest FROM retention_advertised
                WHERE project = ? AND stream = ? AND session = ? AND writer = ? ORDER BY ord
                """, lane
            ) { row -> (Int64, String) in (try row.int64(0), try Codec.id(row, 1)) }
            let records = try connection.query(
                """
                SELECT ord, manifest, owner_generation, snapshot_seq, successor, state
                FROM retained_roots
                WHERE project = ? AND stream = ? AND session = ? AND writer = ? ORDER BY ord
                """, lane
            ) { row -> (Int64, HydrangeaRetainedRootRecord) in
                (
                    try row.int64(0),
                    HydrangeaRetainedRootRecord(
                        root: HydrangeaRetainedRestoreRoot(
                            manifestID: try Codec.id(row, 1),
                            ownerGeneration: try Codec.unsigned(row, 2),
                            snapshotSeq: try Codec.unsigned(row, 3),
                            successorCheckpointManifestID: try Codec.id(row, 4)),
                        state: try Codec.rootState(try row.int64(5)))
                )
            }
            for (index, entry) in advertised.enumerated() where entry.0 != Int64(index) {
                throw HydrangeaShardMetaError.invalid("advertised roots are not contiguous")
            }
            for (index, entry) in records.enumerated() where entry.0 != Int64(index) {
                throw HydrangeaShardMetaError.invalid("retained roots are not contiguous")
            }
            return try connection.queryFirst(
                """
                SELECT stamp_manifest, stamp_owner_generation, stamp_snapshot_seq, legacy_writer_gap
                FROM retention_pages
                WHERE project = ? AND stream = ? AND session = ? AND writer = ?
                """, lane
            ) { row in
                var stamp: HydrangeaRetentionHeadStamp?
                if try !row.isNull(0) {
                    stamp = HydrangeaRetentionHeadStamp(
                        manifestID: try Codec.id(row, 0), ownerGeneration: try Codec.unsigned(row, 1),
                        snapshotSeq: try Codec.unsigned(row, 2))
                }
                let page = HydrangeaRetentionStreamLedger(
                    key: key.streamKey, head: stamp, advertisedRoots: advertised.map(\.1),
                    ledger: records.map(\.1), legacyWriterGap: try Codec.flag(row, 3),
                    writerDeviceID: writer.isEmpty ? nil : writer)
                try Self.validate(page, project: uuid)
                return page
            }
        }
    }

    private func ledgerPresent(_ project: Int64) throws -> Bool {
        try connection.queryFirst(
            "SELECT ledger_present FROM projects WHERE id = ?", [.integer(project)]
        ) { try $0.int64(0) } == 1
    }

    /// Replaces the project's ledger by `new` (nil = no ledger file), writing only the rows that
    /// differ from `base`. As for heads, `base` must be what `readRetentionLedger` returned inside
    /// the same transaction. The page order of `new` is preserved exactly (a stored position per
    /// page, sparse so that inserting a page rewrites one row).
    func writeRetentionLedger(
        project uuid: UUID, from base: HydrangeaRetentionLedger?, to new: HydrangeaRetentionLedger?
    ) throws {
        if let new {
            guard new.v == HydrangeaRetentionLedger.version else {
                throw HydrangeaShardMetaError.invalid("ledger speaks unknown version")
            }
            var seen = Set<HydrangeaStoredHeadKey>()
            let baseByKey = Dictionary(
                (base?.streams ?? []).map { ($0.storedHeadKey, $0) }, uniquingKeysWith: { first, _ in first })
            for page in new.streams {
                guard seen.insert(page.storedHeadKey).inserted else {
                    throw HydrangeaShardMetaError.invalid("duplicate stored head key")
                }
                if baseByKey[page.storedHeadKey] != page { try Self.validate(page, project: uuid) }
            }
        }
        try write {
            let project = try ensureProject(uuid)
            guard let new else {
                if try base != nil || ledgerPresent(project) {
                    try connection.run(
                        "DELETE FROM retention_pages WHERE project = ?", [.integer(project)])
                    try connection.run(
                        "UPDATE projects SET ledger_present = 0 WHERE id = ?", [.integer(project)])
                }
                return
            }
            let basePages = Dictionary(
                (base?.streams ?? []).map { ($0.storedHeadKey, $0) }, uniquingKeysWith: { first, _ in first })
            let newKeys = new.streams.map(\.storedHeadKey)
            let newKeySet = Set(newKeys)
            for key in basePages.keys where !newKeySet.contains(key) {
                try connection.run(
                    "DELETE FROM retention_pages WHERE project = ? AND stream = ? AND session = ? AND writer = ?",
                    [.integer(project), .integer(Codec.streamCode(key.streamKey.stream)),
                     .text(key.streamKey.sessionID ?? ""), .text(Codec.writerColumn(key))])
            }
            // Positions: the pages' order is unchanged (no page added, removed or moved) -> every
            // stored position stays and nothing is read; otherwise they are assigned afresh.
            let baseKeys = (base?.streams ?? []).map(\.storedHeadKey)
            var assigned: PagePositions?
            if base == nil || baseKeys != newKeys {
                assigned = try assignPositions(project: project, keys: newKeys, readStored: base != nil)
            }
            for (index, page) in new.streams.enumerated() {
                let previous = basePages[page.storedHeadKey]
                let position = assigned.flatMap { $0.rewrite[index] ? $0.positions[index] : nil }
                if previous == page && position == nil { continue }
                try writePage(project: project, page: page, previous: previous, position: position)
            }
            // The presence mark moves only when the ledger comes into being.
            if base == nil {
                try connection.run(
                    "UPDATE projects SET ledger_present = 1 WHERE id = ?", [.integer(project)])
            }
        }
    }

    /// Reads the ledger and replaces it by `new` in one transaction.
    func replaceRetentionLedger(project uuid: UUID, with new: HydrangeaRetentionLedger?) throws {
        try write {
            let base = try readRetentionLedger(project: uuid)
            try writeRetentionLedger(project: uuid, from: base, to: new)
        }
    }

    /// The stored positions chosen for a ledger's pages, one per page in order, and which pages must
    /// be (re)written with theirs.
    private struct PagePositions {
        var positions: [Int64]
        var rewrite: [Bool]
    }

    private static func lane(of key: HydrangeaStoredHeadKey) -> Lane {
        Lane(
            stream: Codec.streamCode(key.streamKey.stream), session: key.streamKey.sessionID ?? "",
            writer: Codec.writerColumn(key))
    }

    /// Chooses a stored position for every page of `keys` (in that order). A stored page keeps its
    /// position while the stored positions still increase along the new order; the others (new,
    /// moved) get positions in the gaps between their neighbours; when a gap is too small every page
    /// is renumbered. A stored page whose position changes is first PARKED on a negative position
    /// (the unique index on `(project, ord)` never sees a transient duplicate); the caller then
    /// writes it with its final position (`rewrite`).
    private func assignPositions(
        project: Int64, keys: [HydrangeaStoredHeadKey], readStored: Bool
    ) throws -> PagePositions {
        var stored: [Lane: Int64] = [:]
        if readStored {
            try connection.forEachRow(
                "SELECT stream, session, writer, ord FROM retention_pages WHERE project = ?",
                [.integer(project)]
            ) { row in
                stored[Lane(stream: try row.int64(0), session: try row.text(1), writer: try row.text(2))] =
                    try row.int64(3)
                return true
            }
        }
        let spacing: Int64 = 1 << 24
        let lanes = keys.map(Self.lane(of:))
        var kept = [Int64?](repeating: nil, count: keys.count)
        var last: Int64 = 0
        for (index, lane) in lanes.enumerated() {
            if let position = stored[lane], position > last {
                kept[index] = position
                last = position
            }
        }
        var result = [Int64](repeating: 0, count: keys.count)
        var renumber = false
        var index = 0
        var lower: Int64 = 0
        while index < keys.count {
            if let position = kept[index] {
                result[index] = position
                lower = position
                index += 1
                continue
            }
            var end = index
            while end < keys.count, kept[end] == nil { end += 1 }
            let count = Int64(end - index)
            let upper: Int64 = end < keys.count ? kept[end]! : lower + (count + 1) * spacing
            let gap = upper - lower
            if gap <= count {
                renumber = true
                break
            }
            let step = gap / (count + 1)
            for offset in 0..<(end - index) { result[index + offset] = lower + step * Int64(offset + 1) }
            index = end
        }
        if renumber {
            for position in keys.indices { result[position] = Int64(position + 1) * spacing }
        }
        var rewrite = [Bool](repeating: false, count: keys.count)
        var parked: Int64 = 0
        for (position, lane) in lanes.enumerated() {
            if let old = stored[lane] {
                guard old != result[position] else { continue }
                parked -= 1
                try connection.run(
                    "UPDATE retention_pages SET ord = ? WHERE project = ? AND stream = ? AND session = ? AND writer = ?",
                    [.integer(parked), .integer(project), .integer(lane.stream), .text(lane.session),
                     .text(lane.writer)])
            }
            rewrite[position] = true
        }
        return PagePositions(positions: result, rewrite: rewrite)
    }

    /// Writes one page: its scalar row (only when a scalar or its position changed) and the
    /// differences of its two lists. `position` is nil for a page that is stored already and keeps
    /// its position; a page that is not stored yet must come with one.
    func writePage(
        project: Int64, page: HydrangeaRetentionStreamLedger,
        previous: HydrangeaRetentionStreamLedger?, position: Int64?
    ) throws {
        let key = page.storedHeadKey
        let stream = Codec.streamCode(key.streamKey.stream)
        let session = key.streamKey.sessionID ?? ""
        let writer = Codec.writerColumn(key)
        let stamp = page.head
        let lane: [HydrangeaSQLiteValue] = [
            .integer(project), .integer(stream), .text(session), .text(writer),
        ]
        let stampValues: [HydrangeaSQLiteValue] = [
            stamp.map { Codec.id($0.manifestID) } ?? .null,
            stamp.map { Codec.unsigned($0.ownerGeneration) } ?? .null,
            stamp.map { Codec.unsigned($0.snapshotSeq) } ?? .null,
            .integer(page.legacyWriterGap ? 1 : 0),
        ]
        if let position {
            try connection.run(
                """
                INSERT INTO retention_pages(project, stream, session, writer, ord, stamp_manifest,
                    stamp_owner_generation, stamp_snapshot_seq, legacy_writer_gap)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(project, stream, session, writer) DO UPDATE SET
                    ord = excluded.ord,
                    stamp_manifest = excluded.stamp_manifest,
                    stamp_owner_generation = excluded.stamp_owner_generation,
                    stamp_snapshot_seq = excluded.stamp_snapshot_seq,
                    legacy_writer_gap = excluded.legacy_writer_gap
                """, lane + [.integer(position)] + stampValues)
        } else if previous?.head != page.head || previous?.legacyWriterGap != page.legacyWriterGap {
            let changed = try connection.run(
                """
                UPDATE retention_pages SET stamp_manifest = ?, stamp_owner_generation = ?,
                    stamp_snapshot_seq = ?, legacy_writer_gap = ?
                WHERE project = ? AND stream = ? AND session = ? AND writer = ?
                """, stampValues + lane)
            guard changed == 1 else {
                throw HydrangeaShardMetaError.invalid("a page the diff expected is not stored")
            }
        } else if previous == nil {
            throw HydrangeaShardMetaError.invalid("a new page needs a position")
        }
        try diffList(
            old: previous?.advertisedRoots ?? [], new: page.advertisedRoots,
            insert: { position, id in
                try connection.run(
                    """
                    INSERT INTO retention_advertised(project, stream, session, writer, ord, manifest)
                    VALUES(?, ?, ?, ?, ?, ?)
                    ON CONFLICT(project, stream, session, writer, ord) DO UPDATE SET
                        manifest = excluded.manifest
                    """, lane + [.integer(Int64(position)), Codec.id(id)])
            },
            truncate: { keep in
                try connection.run(
                    """
                    DELETE FROM retention_advertised
                    WHERE project = ? AND stream = ? AND session = ? AND writer = ? AND ord >= ?
                    """, lane + [.integer(Int64(keep))])
            })
        try diffList(
            old: previous?.ledger ?? [], new: page.ledger,
            insert: { position, record in
                try connection.run(
                    """
                    INSERT INTO retained_roots(project, stream, session, writer, ord, manifest,
                        owner_generation, snapshot_seq, successor, state)
                    VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(project, stream, session, writer, ord) DO UPDATE SET
                        manifest = excluded.manifest,
                        owner_generation = excluded.owner_generation,
                        snapshot_seq = excluded.snapshot_seq,
                        successor = excluded.successor,
                        state = excluded.state
                    """,
                    lane + [.integer(Int64(position)), Codec.id(record.root.manifestID),
                            Codec.unsigned(record.root.ownerGeneration),
                            Codec.unsigned(record.root.snapshotSeq),
                            Codec.id(record.root.successorCheckpointManifestID),
                            .integer(Codec.stateCode(record.state))])
            },
            truncate: { keep in
                try connection.run(
                    """
                    DELETE FROM retained_roots
                    WHERE project = ? AND stream = ? AND session = ? AND writer = ? AND ord >= ?
                    """, lane + [.integer(Int64(keep))])
            })
    }

    // MARK: - Writer epochs

    func readWriterEpochs(project uuid: UUID) throws -> [String: HydrangeaWriterEpochRecord] {
        try read {
            guard let project = try projectRowID(uuid) else { return [:] }
            var records: [String: HydrangeaWriterEpochRecord] = [:]
            try connection.forEachRow(
                "SELECT writer, owner_generation, updated_at_ms FROM writer_epochs WHERE project = ? ORDER BY writer",
                [.integer(project)]
            ) { row in
                let record = HydrangeaWriterEpochRecord(
                    projectUUID: uuid, writerDeviceID: try row.text(0),
                    ownerGeneration: try Codec.unsigned(row, 1), updatedAtMs: try Codec.unsigned(row, 2))
                try Self.validate(record, project: uuid)
                guard records[record.writerDeviceID] == nil else {
                    throw HydrangeaShardMetaError.invalid("duplicate writer")
                }
                records[record.writerDeviceID] = record
                return true
            }
            return records
        }
    }

    func writeWriterEpochs(
        project uuid: UUID, from base: [String: HydrangeaWriterEpochRecord],
        to new: [String: HydrangeaWriterEpochRecord]
    ) throws {
        for (writer, record) in new where base[writer] != record {
            guard record.writerDeviceID == writer else {
                throw HydrangeaShardMetaError.invalid("writer epoch filed under another writer")
            }
            try Self.validate(record, project: uuid)
        }
        try write {
            let project = try ensureProject(uuid)
            for writer in base.keys where new[writer] == nil {
                try connection.run(
                    "DELETE FROM writer_epochs WHERE project = ? AND writer = ?",
                    [.integer(project), .text(writer)])
            }
            for (writer, record) in new where base[writer] != record {
                try connection.run(
                    """
                    INSERT INTO writer_epochs(project, writer, owner_generation, updated_at_ms)
                    VALUES(?, ?, ?, ?)
                    ON CONFLICT(project, writer) DO UPDATE SET
                        owner_generation = excluded.owner_generation,
                        updated_at_ms = excluded.updated_at_ms
                    """,
                    [.integer(project), .text(writer), Codec.unsigned(record.ownerGeneration),
                     Codec.unsigned(record.updatedAtMs)])
            }
        }
    }

    func replaceWriterEpochs(project uuid: UUID, with new: [String: HydrangeaWriterEpochRecord]) throws {
        try write {
            try writeWriterEpochs(
                project: uuid, from: try readWriterEpochs(project: uuid), to: new)
        }
    }

    // MARK: - Usage account

    /// The encoder of `usage-account.json`: sorted keys, ISO-8601 dates (whole seconds, as the file).
    static func usageEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static func usageDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    func readUsageAccount(project uuid: UUID) throws -> HydrangeaPersistedUsageAccount? {
        try read {
            guard let project = try projectRowID(uuid) else { return nil }
            let stored: Data? = try connection.queryFirst(
                "SELECT account FROM usage_accounts WHERE project = ?", [.integer(project)]
            ) { try $0.blob(0) }
            guard let data = stored else { return nil }
            let account: HydrangeaPersistedUsageAccount
            do {
                account = try Self.usageDecoder().decode(HydrangeaPersistedUsageAccount.self, from: data)
            } catch {
                throw HydrangeaShardMetaError.invalid("usage account does not decode")
            }
            guard account.project == uuid else {
                throw HydrangeaShardMetaError.invalid("usage account of another project")
            }
            return account
        }
    }

    /// nil removes the account. The account is a CACHE: its figures are not validated here (the
    /// store's `restoreUsageAccount` does that against the disk).
    func writeUsageAccount(project uuid: UUID, _ account: HydrangeaPersistedUsageAccount?) throws {
        if let account, account.project != uuid {
            throw HydrangeaShardMetaError.invalid("usage account of another project")
        }
        let data = try account.map { try Self.usageEncoder().encode($0) }
        try write {
            guard let account = data else {
                if let project = try projectRowID(uuid) {
                    try connection.run(
                        "DELETE FROM usage_accounts WHERE project = ?", [.integer(project)])
                }
                return
            }
            let project = try ensureProject(uuid)
            try connection.run(
                """
                INSERT INTO usage_accounts(project, account) VALUES(?, ?)
                ON CONFLICT(project) DO UPDATE SET account = excluded.account
                """, [.integer(project), .blob(account)])
        }
    }

    // MARK: - Eviction journal

    private static let evictionPresentKey = "eviction_history_present"

    /// `eviction-history.json`: nil = no file; present with no records is `[]` records.
    func readEvictionHistory() throws -> HydrangeaEvictionHistory? {
        try read {
            guard try metaValue(Self.evictionPresentKey) != nil else { return nil }
            let decoder = JSONDecoder()
            var records: [HydrangeaEvictionRecord] = []
            var expected: Int64 = 1
            try connection.forEachRow("SELECT seq, record FROM eviction_journal ORDER BY seq", []) { row in
                guard try row.int64(0) == expected else {
                    throw HydrangeaShardMetaError.invalid("eviction journal is not contiguous")
                }
                expected += 1
                do {
                    records.append(try decoder.decode(HydrangeaEvictionRecord.self, from: try row.blob(1)))
                } catch let error as HydrangeaShardMetaError {
                    throw error
                } catch is DecodingError {
                    throw HydrangeaShardMetaError.invalid("an eviction record does not decode")
                }
                return true
            }
            let history = HydrangeaEvictionHistory(v: HydrangeaEvictionHistory.version, records: records)
            try Self.validate(history)
            return history
        }
    }

    /// Replaces the journal by `new` (nil = no file), writing only the records that differ from `base`.
    func writeEvictionHistory(from base: HydrangeaEvictionHistory?, to new: HydrangeaEvictionHistory?) throws {
        if let new { try Self.validate(new) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try write {
            guard let new else {
                try connection.run("DELETE FROM eviction_journal", [])
                try connection.run("DELETE FROM meta WHERE key = ?", [.text(Self.evictionPresentKey)])
                return
            }
            try diffList(
                old: base?.records ?? [], new: new.records,
                insert: { position, record in
                    try connection.run(
                        """
                        INSERT INTO eviction_journal(seq, record) VALUES(?, ?)
                        ON CONFLICT(seq) DO UPDATE SET record = excluded.record
                        """, [.integer(Int64(position) + 1), .blob(try encoder.encode(record))])
                },
                truncate: { _ in })
            // Whatever `base` said, nothing past the new end may stay.
            try connection.run(
                "DELETE FROM eviction_journal WHERE seq > ?", [.integer(Int64(new.records.count))])
            try setMetaValue(Self.evictionPresentKey, Data("1".utf8))
        }
    }

    func replaceEvictionHistory(with new: HydrangeaEvictionHistory?) throws {
        try write { try writeEvictionHistory(from: try readEvictionHistory(), to: new) }
    }

    // MARK: - Manifest graph

    /// Records one manifest row: its scalars, its parent link (a placeholder row is created for a
    /// parent not yet known), its shard references (shard rows are created for ids not yet known)
    /// in order. An existing row is updated in place (never deleted and re-inserted: that would
    /// cascade). Returns the manifest's number.
    @discardableResult
    func recordManifest(project uuid: UUID, _ row: HydrangeaShardMetaManifestRow) throws -> Int64 {
        guard !row.indexed || (row.held && row.stream != nil && row.ownerDeviceID != nil
            && row.ownerGeneration != nil && row.snapshotSeq != nil)
        else { throw HydrangeaShardMetaError.invalid("an indexed manifest row needs its scalars") }
        guard row.held || (row.shards.isEmpty && !row.indexed && row.parentID == nil) else {
            throw HydrangeaShardMetaError.invalid("a placeholder manifest row carries nothing")
        }
        return try write {
            let project = try ensureProject(uuid)
            var parent: HydrangeaSQLiteValue = .null
            if let parentID = row.parentID {
                parent = .integer(try ensurePlaceholder(project: project, id: parentID))
            }
            var manifestParameters: [HydrangeaSQLiteValue] = [
                .integer(project), Codec.id(row.id), .integer(row.held ? 1 : 0),
                .integer(row.indexed ? 1 : 0), parent,
            ]
            manifestParameters.append(Codec.optionalInteger(row.stream.map { Codec.streamCode($0) }))
            manifestParameters.append(Codec.optionalText(row.sessionID))
            manifestParameters.append(Codec.optionalText(row.ownerDeviceID))
            manifestParameters.append(Codec.optionalUnsigned(row.ownerGeneration))
            manifestParameters.append(Codec.optionalUnsigned(row.snapshotSeq))
            manifestParameters.append(Codec.optionalUnsigned(row.keyGeneration))
            manifestParameters.append(Codec.optionalUnsigned(row.byteCount))
            manifestParameters.append(
                row.fileStamp.map { HydrangeaSQLiteValue.blob(Codec.stampBlob($0)) } ?? .null)
            try connection.run(
                """
                INSERT INTO manifests(project, manifest_id, held, indexed, parent, stream, session,
                    owner_device, owner_generation, snapshot_seq, key_generation, byte_count,
                    file_stamp)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(project, manifest_id) DO UPDATE SET
                    held = excluded.held, indexed = excluded.indexed, parent = excluded.parent,
                    stream = excluded.stream, session = excluded.session,
                    owner_device = excluded.owner_device,
                    owner_generation = excluded.owner_generation,
                    snapshot_seq = excluded.snapshot_seq, key_generation = excluded.key_generation,
                    byte_count = excluded.byte_count, file_stamp = excluded.file_stamp
                """,
                manifestParameters)
            guard let number = try manifestNumber(project: project, id: row.id) else {
                throw HydrangeaShardMetaError.invalid("manifest row vanished")
            }
            try connection.run("DELETE FROM manifest_shards WHERE manifest = ?", [.integer(number)])
            for (position, ref) in row.shards.enumerated() {
                let shard = try ensureShard(project: project, id: ref.id)
                try connection.run(
                    "INSERT INTO manifest_shards(manifest, ord, shard, declared_bytes) VALUES(?, ?, ?, ?)",
                    [.integer(number), .integer(Int64(position)), .integer(shard),
                     Codec.unsigned(ref.declaredBytes)])
            }
            return number
        }
    }

    private func manifestNumber(project: Int64, id: String) throws -> Int64? {
        try connection.queryFirst(
            "SELECT id FROM manifests WHERE project = ? AND manifest_id = ?",
            [.integer(project), Codec.id(id)]
        ) { try $0.int64(0) }
    }

    private func ensurePlaceholder(project: Int64, id: String) throws -> Int64 {
        if let number = try manifestNumber(project: project, id: id) { return number }
        try connection.run(
            "INSERT INTO manifests(project, manifest_id, held, indexed) VALUES(?, ?, 0, 0)",
            [.integer(project), Codec.id(id)])
        return connection.lastInsertRowID
    }

    private func ensureShard(project: Int64, id: String) throws -> Int64 {
        if let number = try connection.queryFirst(
            "SELECT id FROM shards WHERE project = ? AND shard_id = ?",
            [.integer(project), Codec.id(id)], { try $0.int64(0) })
        { return number }
        try connection.run(
            "INSERT INTO shards(project, shard_id, byte_count, present) VALUES(?, ?, 0, 0)",
            [.integer(project), Codec.id(id)])
        return connection.lastInsertRowID
    }

    /// Records a shard the store holds (or no longer holds): its file size and presence.
    func recordShard(project uuid: UUID, id: String, byteCount: UInt64, present: Bool) throws {
        try write {
            let project = try ensureProject(uuid)
            try connection.run(
                """
                INSERT INTO shards(project, shard_id, byte_count, present) VALUES(?, ?, ?, ?)
                ON CONFLICT(project, shard_id) DO UPDATE SET
                    byte_count = excluded.byte_count, present = excluded.present
                """,
                [.integer(project), Codec.id(id), Codec.unsigned(byteCount),
                 .integer(present ? 1 : 0)])
        }
    }

    /// Demotes a held manifest to a placeholder (`HydrangeaManifestGraph.forget`): the row stays
    /// (somebody may name it as parent) but carries nothing and references no shard.
    func forgetManifest(project uuid: UUID, id: String) throws {
        try write {
            guard let project = try projectRowID(uuid),
                  let number = try manifestNumber(project: project, id: id)
            else { return }
            try connection.run("DELETE FROM manifest_shards WHERE manifest = ?", [.integer(number)])
            try connection.run(
                """
                UPDATE manifests SET held = 0, indexed = 0, parent = NULL, stream = NULL,
                    session = NULL, owner_device = NULL, owner_generation = NULL,
                    snapshot_seq = NULL, key_generation = NULL, byte_count = NULL, file_stamp = NULL
                WHERE id = ?
                """, [.integer(number)])
        }
    }

    /// Deletes manifest rows (and their shard references). Refused by the database while another
    /// row names one of them as parent, unless that row goes in the same call.
    func removeManifests(project uuid: UUID, ids: [String]) throws {
        try write {
            guard let project = try projectRowID(uuid) else { return }
            for id in ids {
                try connection.run(
                    "DELETE FROM manifests WHERE project = ? AND manifest_id = ?",
                    [.integer(project), Codec.id(id)])
            }
        }
    }

    /// Deletes shard rows; refused while a manifest still references one, unless that manifest goes
    /// in the same transaction.
    func removeShards(project uuid: UUID, ids: [String]) throws {
        try write {
            guard let project = try projectRowID(uuid) else { return }
            for id in ids {
                try connection.run(
                    "DELETE FROM shards WHERE project = ? AND shard_id = ?",
                    [.integer(project), Codec.id(id)])
            }
        }
    }

    func readManifest(project uuid: UUID, id: String) throws -> HydrangeaShardMetaManifestRow? {
        try read {
            guard let project = try projectRowID(uuid) else { return nil }
            return try manifestRows(project: project, onlyID: id).first
        }
    }

    /// Every manifest row of the project (placeholders included), by manifest number.
    func readManifests(project uuid: UUID) throws -> [HydrangeaShardMetaManifestRow] {
        try read {
            guard let project = try projectRowID(uuid) else { return [] }
            return try manifestRows(project: project, onlyID: nil)
        }
    }

    private func manifestRows(project: Int64, onlyID: String?) throws -> [HydrangeaShardMetaManifestRow] {
        var rows: [HydrangeaShardMetaManifestRow] = []
        var numbers: [Int64: Int] = [:]
        let parameters: [HydrangeaSQLiteValue] =
            onlyID.map { [.integer(project), Codec.id($0)] } ?? [.integer(project)]
        let nodes =
            onlyID == nil
            ? """
              SELECT m.id, m.manifest_id, m.held, m.indexed, p.manifest_id, m.stream, m.session,
                     m.owner_device, m.owner_generation, m.snapshot_seq, m.key_generation,
                     m.byte_count, m.file_stamp
              FROM manifests m LEFT JOIN manifests p ON p.id = m.parent
              WHERE m.project = ? ORDER BY m.id
              """
            : """
              SELECT m.id, m.manifest_id, m.held, m.indexed, p.manifest_id, m.stream, m.session,
                     m.owner_device, m.owner_generation, m.snapshot_seq, m.key_generation,
                     m.byte_count, m.file_stamp
              FROM manifests m LEFT JOIN manifests p ON p.id = m.parent
              WHERE m.project = ? AND m.manifest_id = ? ORDER BY m.id
              """
        let references =
            onlyID == nil
            ? """
              SELECT ms.manifest, ms.ord, s.shard_id, ms.declared_bytes
              FROM manifest_shards ms JOIN shards s ON s.id = ms.shard
                JOIN manifests m ON m.id = ms.manifest
              WHERE m.project = ? ORDER BY ms.manifest, ms.ord
              """
            : """
              SELECT ms.manifest, ms.ord, s.shard_id, ms.declared_bytes
              FROM manifest_shards ms JOIN shards s ON s.id = ms.shard
                JOIN manifests m ON m.id = ms.manifest
              WHERE m.project = ? AND m.manifest_id = ? ORDER BY ms.manifest, ms.ord
              """
        try connection.forEachRow(nodes, parameters) { row in
            var entry = HydrangeaShardMetaManifestRow(
                id: try Codec.id(row, 1), held: try Codec.flag(row, 2), indexed: try Codec.flag(row, 3))
            if try !row.isNull(4) { entry.parentID = try Codec.id(row, 4) }
            if let stream = try row.optionalInt64(5) { entry.stream = try Codec.stream(stream) }
            entry.sessionID = try row.optionalText(6)
            entry.ownerDeviceID = try row.optionalText(7)
            entry.ownerGeneration = try row.optionalInt64(8).map { UInt64(bitPattern: $0) }
            entry.snapshotSeq = try row.optionalInt64(9).map { UInt64(bitPattern: $0) }
            entry.keyGeneration = try row.optionalInt64(10).map { UInt64(bitPattern: $0) }
            entry.byteCount = try row.optionalInt64(11).map { UInt64(bitPattern: $0) }
            if let blob = try row.optionalBlob(12) { entry.fileStamp = try Codec.stamp(blob) }
            numbers[try row.int64(0)] = rows.count
            rows.append(entry)
            return true
        }
        try connection.forEachRow(references, parameters) { row in
            guard let index = numbers[try row.int64(0)],
                  try row.int64(1) == Int64(rows[index].shards.count)
            else { throw HydrangeaShardMetaError.invalid("shard references are not contiguous") }
            rows[index].shards.append(
                HydrangeaShardMetaManifestRow.ShardRef(
                    id: try Codec.id(row, 2), declaredBytes: try Codec.unsigned(row, 3)))
            return true
        }
        return rows
    }

    // MARK: - List diffs

    /// Rewrites a positional list: positions below `min(old, new)` that differ, the new tail, and
    /// a truncation when the new list is shorter. One changed element at the end = one statement.
    private func diffList<Element: Equatable>(
        old: [Element], new: [Element], insert: (Int, Element) throws -> Void,
        truncate: (Int) throws -> Void
    ) throws {
        let common = Swift.min(old.count, new.count)
        var position = 0
        while position < common {
            if old[position] != new[position] { try insert(position, new[position]) }
            position += 1
        }
        while position < new.count {
            try insert(position, new[position])
            position += 1
        }
        if old.count > new.count { try truncate(new.count) }
    }

    private func diffRoots(
        old: [HydrangeaRetainedRestoreRoot], new: [HydrangeaRetainedRestoreRoot],
        insert: (Int, HydrangeaRetainedRestoreRoot) throws -> Void, truncate: (Int) throws -> Void
    ) throws {
        try diffList(old: old, new: new, insert: insert, truncate: truncate)
    }

    // MARK: - Lanes (grouping keys while reading)

    /// A head's or a page's key as its three columns.
    private struct Lane: Hashable {
        var stream: Int64
        var session: String
        var writer: String
    }

    // MARK: - Validation (the strict loaders' checks, applied to values and rows alike)

    /// `validateStoredHeadFields` of the store, with the refusals of `decodeHeadsResult`.
    static func validate(_ head: HydrangeaHead) throws {
        guard !head.manifestID.isEmpty, head.ownerGeneration >= 1, head.snapshotSeq >= 1,
              (head.keyGeneration ?? 1) >= 1,
              head.ownerDeviceID.map({ !$0.isEmpty }) ?? true,
              head.key.sessionID.map({ !$0.isEmpty }) ?? true
        else { throw HydrangeaShardMetaError.invalid("invalid head") }
        if let retention = head.retention {
            var roots = Set<String>()
            for root in retention.retainedRestoreRoots {
                guard !root.manifestID.isEmpty, root.ownerGeneration >= 1, root.snapshotSeq >= 1,
                      roots.insert(root.manifestID).inserted
                else { throw HydrangeaShardMetaError.invalid("invalid retained root") }
            }
        }
    }

    static func validate(_ head: HydrangeaHead, key: HydrangeaStoredHeadKey, project: UUID) throws {
        guard head.key.projectUUID == project else {
            throw HydrangeaShardMetaError.invalid("a head of another project")
        }
        guard HydrangeaStoredHeadKey(head: head) == key else {
            throw HydrangeaShardMetaError.invalid("a head filed under another stored key")
        }
        try validate(head)
    }

    /// `loadRetentionLedgerStrict`'s per-page checks, plus the database's own: a page's session is
    /// never the empty string (it would collide with "no session" in a key).
    static func validate(_ page: HydrangeaRetentionStreamLedger, project: UUID) throws {
        guard page.key.projectUUID == project else {
            throw HydrangeaShardMetaError.invalid("a ledger page of another project")
        }
        guard page.writerDeviceID.map({ !$0.isEmpty }) ?? true,
              page.writerDeviceID == nil || HydrangeaStoredHeadKey.isWriterDiscriminated(page.key)
        else { throw HydrangeaShardMetaError.invalid("invalid writer discriminator") }
        guard page.key.sessionID.map({ !$0.isEmpty }) ?? true else {
            throw HydrangeaShardMetaError.invalid("a ledger page with an empty session id")
        }
        var seen = Set<String>()
        for record in page.ledger {
            guard !record.root.manifestID.isEmpty else {
                throw HydrangeaShardMetaError.invalid("an empty root")
            }
            guard seen.insert(record.root.manifestID).inserted else {
                throw HydrangeaShardMetaError.invalid("a duplicate root")
            }
        }
    }

    static func validate(_ record: HydrangeaWriterEpochRecord, project: UUID) throws {
        guard record.projectUUID == project, !record.writerDeviceID.isEmpty,
              record.ownerGeneration >= 1
        else { throw HydrangeaShardMetaError.invalid("invalid writer epoch") }
    }

    /// `loadEvictionHistoryStrict`'s checks.
    static func validate(_ history: HydrangeaEvictionHistory) throws {
        guard history.v == HydrangeaEvictionHistory.version else {
            throw HydrangeaShardMetaError.invalid("eviction history speaks unknown version")
        }
        var recordIDs = Set<UUID>()
        var preparedProjects = Set<UUID>()
        for record in history.records {
            guard recordIDs.insert(record.id).inserted else {
                throw HydrangeaShardMetaError.invalid("a duplicate eviction record")
            }
            guard record.preparedAt.timeIntervalSinceReferenceDate.isFinite,
                  record.completedAt?.timeIntervalSinceReferenceDate.isFinite != false,
                  record.backfilledAt?.timeIntervalSinceReferenceDate.isFinite != false
            else { throw HydrangeaShardMetaError.invalid("an invalid eviction timestamp") }
            switch record.state {
            case .prepared:
                guard record.completedAt == nil, record.bytesFreed == nil, record.backfilledAt == nil,
                      preparedProjects.insert(record.projectUUID).inserted
                else { throw HydrangeaShardMetaError.invalid("an invalid prepared eviction record") }
            case .completed:
                guard record.completedAt != nil, record.bytesFreed != nil else {
                    throw HydrangeaShardMetaError.invalid("an invalid completed eviction record")
                }
            }
        }
    }

    // MARK: - Codec

    enum Codec {
        static func unsigned(_ value: UInt64) -> HydrangeaSQLiteValue {
            .integer(Int64(bitPattern: value))
        }

        static func optionalUnsigned(_ value: UInt64?) -> HydrangeaSQLiteValue {
            value.map { unsigned($0) } ?? .null
        }

        static func optionalInteger(_ value: Int64?) -> HydrangeaSQLiteValue {
            value.map { HydrangeaSQLiteValue.integer($0) } ?? .null
        }

        static func optionalText(_ value: String?) -> HydrangeaSQLiteValue {
            value.map { .text($0) } ?? .null
        }

        static func unsigned(_ row: HydrangeaSQLiteRow, _ index: Int) throws -> UInt64 {
            UInt64(bitPattern: try row.int64(index))
        }

        static func flag(_ row: HydrangeaSQLiteRow, _ index: Int) throws -> Bool {
            switch try row.int64(index) {
            case 0: return false
            case 1: return true
            default: throw HydrangeaShardMetaError.invalid("a flag column holds neither 0 nor 1")
            }
        }

        /// The `writer` column of a stored head key: '' for none.
        static func writerColumn(_ key: HydrangeaStoredHeadKey) -> String { key.writerDeviceID ?? "" }

        static func streamCode(_ kind: HydrangeaStreamKind) -> Int64 {
            switch kind {
            case .worktreeSnapshot: return 0
            case .history: return 1
            case .nativeTranscript: return 2
            case .lock: return 3
            case .trace: return 4
            }
        }

        static func stream(_ code: Int64) throws -> HydrangeaStreamKind {
            switch code {
            case 0: return .worktreeSnapshot
            case 1: return .history
            case 2: return .nativeTranscript
            case 3: return .lock
            case 4: return .trace
            default: throw HydrangeaShardMetaError.invalid("an unknown stream kind")
            }
        }

        static func stateCode(_ state: HydrangeaRetainedRootState) -> Int64 {
            switch state {
            case .active: return 0
            case .retirementEligible: return 1
            case .retired: return 2
            case .legacyPreserved: return 3
            }
        }

        static func rootState(_ code: Int64) throws -> HydrangeaRetainedRootState {
            switch code {
            case 0: return .active
            case 1: return .retirementEligible
            case 2: return .retired
            case 3: return .legacyPreserved
            default: throw HydrangeaShardMetaError.invalid("an unknown retained-root state")
            }
        }

        // Ids -----------------------------------------------------------------------------------

        private static let hexDigits = Array("0123456789abcdef".utf8)

        /// A canonical id (64 lowercase hex) as 32 bytes, nil for any other string.
        static func canonicalBytes(_ id: String) -> Data? {
            var bytes = Data()
            bytes.reserveCapacity(32)
            var high: UInt8?
            var count = 0
            for byte in id.utf8 {
                let nibble: UInt8
                switch byte {
                case UInt8(ascii: "0")...UInt8(ascii: "9"): nibble = byte - UInt8(ascii: "0")
                case UInt8(ascii: "a")...UInt8(ascii: "f"): nibble = byte - UInt8(ascii: "a") + 10
                default: return nil
                }
                count += 1
                if count > 64 { return nil }
                if let first = high {
                    bytes.append(first << 4 | nibble)
                    high = nil
                } else {
                    high = nibble
                }
            }
            return count == 64 ? bytes : nil
        }

        static func id(_ id: String) -> HydrangeaSQLiteValue {
            canonicalBytes(id).map { .blob($0) } ?? .text(id)
        }

        static func hex(_ bytes: Data) -> String {
            var out = [UInt8]()
            out.reserveCapacity(64)
            for byte in bytes {
                out.append(hexDigits[Int(byte >> 4)])
                out.append(hexDigits[Int(byte & 0xF)])
            }
            return String(decoding: out, as: UTF8.self)
        }

        static func id(_ row: HydrangeaSQLiteRow, _ index: Int) throws -> String {
            try idString(from: try row.value(index))
        }

        /// THE ID RULE, both directions. `id(_:)` above is a pure function of the string: exactly 64
        /// characters, each one of `0-9a-f`, becomes a 32-byte BLOB; every other string becomes TEXT,
        /// byte for byte. Every write and every lookup in this file goes through it, so one string has
        /// one stored form. Reading is its exact inverse: a 32-byte BLOB is the 64 lowercase hex
        /// characters of its bytes (the map between 32 bytes and 64 lowercase-hex strings is a
        /// bijection), and a TEXT is itself; a TEXT that IS canonical (the other form of an id the rule
        /// stores as a BLOB) and a BLOB of another length are refused as damage, so a row in the
        /// "wrong" form can never be read as an id, let alone twice.
        static func idString(from value: HydrangeaSQLiteValue) throws -> String {
            switch value {
            case .blob(let bytes):
                guard bytes.count == 32 else {
                    throw HydrangeaShardMetaError.invalid("an id blob of the wrong length")
                }
                return hex(bytes)
            case .text(let text):
                guard canonicalBytes(text) == nil else {
                    throw HydrangeaShardMetaError.invalid("a canonical id stored as text")
                }
                return text
            default:
                throw HydrangeaShardMetaError.invalid("an id column holds another type")
            }
        }

        // File stamps: device, size, mtime ns, ctime ns as 32 little-endian bytes ---------------

        static func stampBlob(_ stamp: HydrangeaManifestFileStamp) -> Data {
            var data = Data()
            data.reserveCapacity(32)
            for word in [stamp.device, stamp.size, UInt64(bitPattern: stamp.modifiedNs),
                         UInt64(bitPattern: stamp.changedNs)] {
                var little = word.littleEndian
                withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
            }
            return data
        }

        static func stamp(_ data: Data) throws -> HydrangeaManifestFileStamp {
            guard data.count == 32 else {
                throw HydrangeaShardMetaError.invalid("a file stamp of the wrong length")
            }
            func word(_ index: Int) -> UInt64 {
                var value: UInt64 = 0
                for offset in 0..<8 {
                    value |= UInt64(data[data.startIndex + index * 8 + offset]) << (8 * UInt64(offset))
                }
                return value
            }
            var stamp = HydrangeaManifestFileStamp.unknown
            stamp.device = word(0)
            stamp.size = word(1)
            stamp.modifiedNs = Int64(bitPattern: word(2))
            stamp.changedNs = Int64(bitPattern: word(3))
            return stamp
        }
    }

    // MARK: - UUID bytes

    static func uuidBytes(_ uuid: UUID) -> Data {
        withUnsafeBytes(of: uuid.uuid) { Data($0) }
    }

    static func uuid(from data: Data) throws -> UUID {
        guard data.count == 16 else {
            throw HydrangeaShardMetaError.invalid("a project uuid of the wrong length")
        }
        let bytes = [UInt8](data)
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

// MARK: - JSON side: canonical bytes and key-by-key comparison

/// The JSON forms of the moved files, and the comparison the migration uses to prove "the JSON
/// re-encoded from the database equals the original file, key by key".
enum HydrangeaShardMetaJSON {
    /// `heads.json`, as the store writes it.
    static func canonicalHeads(_ heads: HydrangeaShardMetaDatabase.Heads) throws -> Data {
        try HydrangeaShardStore.fullyEncodedHeads(heads)
    }

    /// `retention-roots.json`, as the store writes it (`normalized` first).
    static func canonicalLedger(_ ledger: HydrangeaRetentionLedger) throws -> Data {
        try HydrangeaShardStore.fullyEncodedLedger(ledger)
    }

    /// `writer-epochs.json`, as the store writes it.
    static func canonicalWriterEpochs(
        _ records: [String: HydrangeaWriterEpochRecord]
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let sorted = records.values.sorted {
            if $0.projectUUID != $1.projectUUID { return $0.projectUUID.uuidString < $1.projectUUID.uuidString }
            return $0.writerDeviceID < $1.writerDeviceID
        }
        return try encoder.encode(sorted)
    }

    /// `eviction-history.json`, as the store writes it.
    static func canonicalEvictionHistory(_ history: HydrangeaEvictionHistory) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(history)
    }

    /// `usage-account.json`, as the store writes it.
    static func canonicalUsageAccount(_ account: HydrangeaPersistedUsageAccount) throws -> Data {
        try HydrangeaShardMetaDatabase.usageEncoder().encode(account)
    }

    /// The key paths at which two JSON documents differ: a key present on one side only, a value that
    /// differs, an array of another length. Empty = semantically equal (key by key, element by
    /// element; object key ORDER and insignificant whitespace do not matter). `original` is the file
    /// as found, `reencoded` what the database value encodes to: a path listed as "only in the
    /// original" is a key the store's decoder does not know (it would be dropped by the store's next
    /// write too).
    static func differences(original: Data, reencoded: Data) throws -> [String] {
        let left = try JSONSerialization.jsonObject(with: original, options: [.fragmentsAllowed])
        let right = try JSONSerialization.jsonObject(with: reencoded, options: [.fragmentsAllowed])
        var found: [String] = []
        compare(left, right, path: "$", into: &found)
        return found
    }

    private static func compare(_ left: Any, _ right: Any, path: String, into found: inout [String]) {
        if found.count >= 64 { return }
        if let left = left as? [String: Any], let right = right as? [String: Any] {
            for key in Set(left.keys).union(right.keys).sorted() {
                switch (left[key], right[key]) {
                case (let l?, let r?): compare(l, r, path: path + "." + key, into: &found)
                case (_?, nil): found.append(path + "." + key + " (only in the original)")
                case (nil, _?): found.append(path + "." + key + " (only in the re-encoded)")
                case (nil, nil): break
                }
            }
        } else if let left = left as? [Any], let right = right as? [Any] {
            if left.count != right.count {
                found.append(path + " (length \(left.count) vs \(right.count))")
                return
            }
            for index in left.indices {
                compare(left[index], right[index], path: path + "[\(index)]", into: &found)
            }
        } else if let left = left as? NSNumber, let right = right as? NSNumber {
            if !left.isEqual(to: right) { found.append(path + " (number differs)") }
        } else if let left = left as? String, let right = right as? String {
            if left != right { found.append(path + " (string differs)") }
        } else if left is NSNull, right is NSNull {
            return
        } else if "\(type(of: left))" == "\(type(of: right))", "\(left)" == "\(right)" {
            return  // another scalar representation Foundation did not bridge to NSNumber
        } else {
            found.append(path + " (type differs)")
        }
    }
}

#endif
