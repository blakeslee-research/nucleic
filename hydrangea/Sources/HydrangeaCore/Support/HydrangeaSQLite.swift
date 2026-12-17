import Foundation

#if canImport(SQLite3) || canImport(CHydrangeaSQLite)

#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

// Darwin: the SDK's own SQLite (the module GRDB uses in the embedding app). Linux, glibc and the
// static musl build: the operating system's libsqlite3 through the `CHydrangeaSQLite` system
// library. Neither import is visible outside this module. Windows (not built today) has neither
// module, so this whole file is compiled out there; when it ships, `winsqlite3` is linked the same
// way and `F_FULLFSYNC` maps to `FlushFileBuffers`.
#if canImport(SQLite3)
internal import SQLite3
#else
internal import CHydrangeaSQLite
#endif

// A small wrapper around SQLite for the durability store's bookkeeping (OPT-1.2).
//
// Rules this file holds, because later steps stand on it:
//
// - EVERY SQLite return code is checked and becomes a typed `HydrangeaSQLiteError` that carries the
//   code and the operation. A step that does not return DONE or ROW is an error, never "no rows":
//   a full disk, a busy file and an I/O error are three different errors a caller can act on.
// - An error NEVER carries bound values or row contents. Its text is the operation's name, the
//   result code, SQLite's own message (which names tables, columns and constraints, never values)
//   and, for a failed setting, the setting's name and its two values. SQL text must be constants.
// - Statements are finalised and the connection is closed on every path (`close()`, `deinit`).
// - The durability settings (WAL, `synchronous=FULL`, `F_FULLFSYNC` on Darwin) are applied at open
//   AND READ BACK; a database that answers differently is refused (`.settingMismatch`).
// - The file is created owner-only (0600), before SQLite sees it, so the `-wal` and `-shm`
//   companions SQLite derives from its mode are owner-only too.
// - No secret ever goes into a database: callers must not store key material, tokens or seeds here.
//   This file never logs.
//
// Concurrency: one connection is used by one owner at a time. The class serialises its callers with
// a recursive lock (SQLite is opened NOMUTEX), so a stray second thread waits instead of corrupting
// memory; the intended owner is a single actor. Re-entrant calls from inside `transaction`,
// `forEachRow` and `query` closures on the same thread are allowed.
//
// Access: everything is `package`, not `public`: the node's settings database (`HydrangeaNode`,
// a later step) opens its own connection through the same wrapper. Nothing of SQLite is public and
// no signature mentions a C type.

/// A value bound to a parameter or read from a column.
package enum HydrangeaSQLiteValue: Equatable, Sendable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)
}

extension HydrangeaSQLiteValue: ExpressibleByNilLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByStringLiteral
{
    package init(nilLiteral: ()) { self = .null }
    package init(integerLiteral value: Int64) { self = .integer(value) }
    package init(stringLiteral value: String) { self = .text(value) }
}

/// What went wrong, in the terms a caller acts on.
package struct HydrangeaSQLiteError: Error, Equatable, Sendable, CustomStringConvertible {
    package enum Kind: Equatable, Sendable {
        /// `SQLITE_BUSY`: another connection (or process) holds the lock. Retriable; never silent.
        case busy
        /// `SQLITE_LOCKED`: a conflict inside one connection's schema or shared cache.
        case locked
        /// `SQLITE_FULL` (or `ENOSPC` while creating the file): no room. Nothing was written.
        case full
        /// `SQLITE_IOERR` and its extended codes: the file system failed a read, write, sync or lock.
        case io
        /// `SQLITE_READONLY`: the connection or the file refuses writes.
        case readOnly
        /// `SQLITE_CORRUPT` or `SQLITE_NOTADB`: the file is damaged or is not a database.
        case corrupt
        /// A constraint failed (`extendedCode` says which: unique, primary key, not null, check ...).
        case constraint
        /// The file could not be opened or created.
        case cantOpen
        /// `SQLITE_PERM` or `SQLITE_AUTH`, or `EACCES` / `EPERM` while creating the file.
        case permission
        /// `SQLITE_INTERRUPT`.
        case interrupted
        /// `SQLITE_NOMEM`.
        case outOfMemory
        /// `SQLITE_TOOBIG`: a value or statement is over SQLite's limit.
        case tooBig
        /// The API was used wrongly (a count mismatch of parameters, a nested transaction, a closed
        /// connection, a statement that ends a transaction on its own, a column out of range).
        case misuse
        /// A column held another type than the reader asked for.
        case typeMismatch
        /// A durability or safety setting did not read back as required, or the library is too old.
        case settingMismatch
        /// Any other result code.
        case other
    }

    package var kind: Kind
    /// The primary SQLite result code, or 0 when the failure did not come from SQLite.
    package var code: Int32
    /// The extended result code when SQLite gave one, else `code`.
    package var extendedCode: Int32
    /// A fixed name of the step that failed: "open", "prepare", "bind", "step", "commit", ...
    package var operation: String
    /// SQLite's message, or a fixed explanation; never a bound value or a row's content.
    package var detail: String?

    package init(
        kind: Kind, code: Int32 = 0, extendedCode: Int32? = nil, operation: String,
        detail: String? = nil
    ) {
        self.kind = kind
        self.code = code
        self.extendedCode = extendedCode ?? code
        self.operation = operation
        self.detail = detail
    }

    package var description: String {
        var text = "SQLite \(operation) failed (\(kind), code \(code)"
        if extendedCode != code { text += ", extended \(extendedCode)" }
        text += ")"
        if let detail, !detail.isEmpty { text += ": \(detail)" }
        return text
    }

    /// Whether another attempt may succeed without changing anything.
    package var isRetriable: Bool { kind == .busy || kind == .locked || kind == .interrupted }

    /// The kind for a primary result code (the low byte of an extended code).
    package static func kind(forResultCode code: Int32) -> Kind {
        switch code & 0xFF {
        case 5: return .busy  // SQLITE_BUSY (and _RECOVERY, _SNAPSHOT, _TIMEOUT)
        case 6: return .locked  // SQLITE_LOCKED
        case 13: return .full  // SQLITE_FULL
        case 10: return .io  // SQLITE_IOERR
        case 8: return .readOnly  // SQLITE_READONLY
        case 11, 26: return .corrupt  // SQLITE_CORRUPT, SQLITE_NOTADB
        case 19: return .constraint  // SQLITE_CONSTRAINT
        case 14: return .cantOpen  // SQLITE_CANTOPEN
        case 3, 23: return .permission  // SQLITE_PERM, SQLITE_AUTH
        case 9: return .interrupted  // SQLITE_INTERRUPT
        case 7: return .outOfMemory  // SQLITE_NOMEM
        case 18: return .tooBig  // SQLITE_TOOBIG
        case 21: return .misuse  // SQLITE_MISUSE
        default: return .other
        }
    }
}

/// The durability settings a connection runs with, as the database itself reports them.
package struct HydrangeaSQLiteDurability: Equatable, Sendable {
    /// `PRAGMA journal_mode`, lower-cased: "wal".
    package var journalMode: String
    /// `PRAGMA synchronous`: 2 is FULL (each COMMIT syncs the WAL).
    package var synchronous: Int64
    /// `PRAGMA fullfsync`: 1 on Darwin (`F_FULLFSYNC` for the WAL sync); 0 elsewhere.
    package var fullfsync: Int64
    /// `PRAGMA checkpoint_fullfsync`: 1 on Darwin; 0 elsewhere.
    package var checkpointFullfsync: Int64
    /// `PRAGMA journal_size_limit`, bytes.
    package var journalSizeLimit: Int64
    /// `PRAGMA wal_autocheckpoint`, pages.
    package var walAutocheckpoint: Int64

    /// What every connection must read back, per platform.
    package static var required: HydrangeaSQLiteDurability {
        #if canImport(Darwin)
        let fullsync: Int64 = 1
        #else
        let fullsync: Int64 = 0
        #endif
        return HydrangeaSQLiteDurability(
            journalMode: "wal", synchronous: 2, fullfsync: fullsync,
            checkpointFullfsync: fullsync, journalSizeLimit: HydrangeaSQLiteDatabase.journalSizeLimitBytes,
            walAutocheckpoint: 1000)
    }
}

/// A transaction's locking behaviour (`BEGIN <mode>`).
package enum HydrangeaSQLiteTransactionMode: Sendable {
    /// Takes no lock until the first statement. Use for a consistent read snapshot.
    case deferred
    /// Takes the write lock now: nobody else can write between this connection's reads and writes.
    case immediate
    case exclusive

    fileprivate var beginSQL: String {
        switch self {
        case .deferred: return "BEGIN DEFERRED"
        case .immediate: return "BEGIN IMMEDIATE"
        case .exclusive: return "BEGIN EXCLUSIVE"
        }
    }
}

package enum HydrangeaSQLiteCheckpointMode: Sendable {
    case passive, full, restart, truncate
}

package struct HydrangeaSQLiteCheckpointResult: Equatable, Sendable {
    /// Frames in the WAL after the call.
    package var logFrames: Int
    /// Frames moved into the database file.
    package var checkpointedFrames: Int
}

/// The answer of an integrity or quick check. `isOK` false means the file must not be trusted.
package struct HydrangeaSQLiteIntegrityReport: Equatable, Sendable {
    package var isOK: Bool
    /// The first problems SQLite listed (structure only: page numbers, trees, index names).
    package var problems: [String]
}

/// One result row, valid only inside the closure that receives it.
package final class HydrangeaSQLiteRow {
    fileprivate var statement: OpaquePointer?
    fileprivate let columns: Int32

    fileprivate init(statement: OpaquePointer, columns: Int32) {
        self.statement = statement
        self.columns = columns
    }

    package var columnCount: Int { Int(columns) }

    private func live(_ index: Int, _ operation: String = "column") throws -> OpaquePointer {
        guard let statement else {
            throw HydrangeaSQLiteError(
                kind: .misuse, operation: operation,
                detail: "a row was used after its closure returned")
        }
        guard index >= 0, index < Int(columns) else {
            throw HydrangeaSQLiteError(
                kind: .misuse, operation: operation,
                detail: "column \(index) is out of range (\(columns) columns)")
        }
        return statement
    }

    private static func typeName(_ type: Int32) -> String {
        switch type {
        case SQLITE_INTEGER: return "integer"
        case SQLITE_FLOAT: return "real"
        case SQLITE_TEXT: return "text"
        case SQLITE_BLOB: return "blob"
        case SQLITE_NULL: return "null"
        default: return "type \(type)"
        }
    }

    private func mismatch(_ index: Int, expected: String, found: Int32) -> HydrangeaSQLiteError {
        HydrangeaSQLiteError(
            kind: .typeMismatch, operation: "column",
            detail: "column \(index) expected \(expected), found \(Self.typeName(found))")
    }

    package func isNull(_ index: Int) throws -> Bool {
        sqlite3_column_type(try live(index), Int32(index)) == SQLITE_NULL
    }

    package func int64(_ index: Int) throws -> Int64 {
        let stmt = try live(index)
        let type = sqlite3_column_type(stmt, Int32(index))
        guard type == SQLITE_INTEGER else {
            throw mismatch(index, expected: "integer", found: type)
        }
        return sqlite3_column_int64(stmt, Int32(index))
    }

    package func double(_ index: Int) throws -> Double {
        let stmt = try live(index)
        let type = sqlite3_column_type(stmt, Int32(index))
        guard type == SQLITE_FLOAT else { throw mismatch(index, expected: "real", found: type) }
        return sqlite3_column_double(stmt, Int32(index))
    }

    /// Text that is not valid UTF-8 is an error, never silently repaired: a repaired key would alias
    /// another key.
    package func text(_ index: Int) throws -> String {
        let stmt = try live(index)
        let type = sqlite3_column_type(stmt, Int32(index))
        guard type == SQLITE_TEXT else { throw mismatch(index, expected: "text", found: type) }
        let count = Int(sqlite3_column_bytes(stmt, Int32(index)))
        guard count > 0 else { return "" }
        guard let pointer = sqlite3_column_text(stmt, Int32(index)) else {
            throw HydrangeaSQLiteError(
                kind: .outOfMemory, code: SQLITE_NOMEM, operation: "column")
        }
        let bytes = UnsafeBufferPointer(start: pointer, count: count)
        guard let string = String(validating: bytes, as: UTF8.self) else {
            throw HydrangeaSQLiteError(
                kind: .typeMismatch, operation: "column",
                detail: "column \(index) holds text that is not valid UTF-8")
        }
        return string
    }

    package func blob(_ index: Int) throws -> Data {
        let stmt = try live(index)
        let type = sqlite3_column_type(stmt, Int32(index))
        guard type == SQLITE_BLOB else { throw mismatch(index, expected: "blob", found: type) }
        let count = Int(sqlite3_column_bytes(stmt, Int32(index)))
        guard count > 0 else { return Data() }
        guard let pointer = sqlite3_column_blob(stmt, Int32(index)) else {
            throw HydrangeaSQLiteError(
                kind: .outOfMemory, code: SQLITE_NOMEM, operation: "column")
        }
        return Data(bytes: pointer, count: count)
    }

    package func optionalInt64(_ index: Int) throws -> Int64? {
        try isNull(index) ? nil : int64(index)
    }

    package func optionalText(_ index: Int) throws -> String? {
        try isNull(index) ? nil : text(index)
    }

    package func optionalBlob(_ index: Int) throws -> Data? {
        try isNull(index) ? nil : blob(index)
    }

    package func value(_ index: Int) throws -> HydrangeaSQLiteValue {
        let stmt = try live(index)
        switch sqlite3_column_type(stmt, Int32(index)) {
        case SQLITE_INTEGER: return .integer(sqlite3_column_int64(stmt, Int32(index)))
        case SQLITE_FLOAT: return .real(sqlite3_column_double(stmt, Int32(index)))
        case SQLITE_TEXT: return .text(try text(index))
        case SQLITE_BLOB: return .blob(try blob(index))
        default: return .null
        }
    }
}

/// One SQLite connection to one database file, opened in WAL mode with the durability settings
/// verified. See the header comment of this file for the rules it holds.
package final class HydrangeaSQLiteDatabase: @unchecked Sendable {
    package struct Options: Sendable {
        /// Open an existing database without write access (a reader). The file is never created and
        /// the journal mode is verified, not changed.
        package var readOnly: Bool
        /// How long a statement waits for a lock before failing with `.busy`. 0: fail at once. The
        /// store's owner is the only writer and the store-root lock refuses a second process, so a
        /// busy file is a bug or a second process: it surfaces as an error, it is not waited out.
        package var busyTimeoutMilliseconds: Int32
        /// `PRAGMA foreign_keys`.
        package var foreignKeys: Bool
        /// How many prepared statements stay cached.
        package var statementCacheLimit: Int

        package init(
            readOnly: Bool = false, busyTimeoutMilliseconds: Int32 = 0, foreignKeys: Bool = true,
            statementCacheLimit: Int = 64
        ) {
            self.readOnly = readOnly
            self.busyTimeoutMilliseconds = busyTimeoutMilliseconds
            self.foreignKeys = foreignKeys
            self.statementCacheLimit = statementCacheLimit
        }
    }

    /// The oldest SQLite this wrapper runs on: WAL, `WITHOUT ROWID`, partial indexes, UPSERT,
    /// and `trusted_schema` (Ubuntu 20.04 ships 3.31).
    package static let minimumLibraryVersionNumber: Int32 = 3_031_000
    /// Cap on a WAL left behind by a large transaction: 64 MiB.
    package static let journalSizeLimitBytes: Int64 = 64 * 1024 * 1024

    /// The linked SQLite's version string ("3.46.1").
    package static var libraryVersion: String { String(cString: sqlite3_libversion()) }
    package static var libraryVersionNumber: Int32 { sqlite3_libversion_number() }

    package let path: String
    package let options: Options

    private let lock = NSRecursiveLock()
    private var handle: OpaquePointer?
    private var cache: [String: OpaquePointer] = [:]
    private let hooks = HookCounters()
    private var broken = false
    private var transactionDepth = 0

    private final class HookCounters {
        var commits = 0
        var rollbacks = 0
    }

    /// A test seam: asked before each `step`, `begin`, `commit`, `checkpoint`, it may answer a
    /// SQLite result code, which then fails that operation exactly as SQLite would have (nothing is
    /// executed). Used to simulate I/O errors, a full or read-only file system.
    var failureInjection: (@Sendable (String) -> Int32?)? {
        get { lock.lock(); defer { lock.unlock() }; return injection }
        set { lock.lock(); defer { lock.unlock() }; injection = newValue }
    }
    private var injection: (@Sendable (String) -> Int32?)?

    // MARK: Open and close

    private init(path: String, options: Options, handle: OpaquePointer) {
        self.path = path
        self.options = options
        self.handle = handle
    }

    /// Opens (and for a writer, creates owner-only) the database at an absolute `path`, applies the
    /// durability settings and reads them back. The parent directory must exist.
    package static func open(path: String, options: Options = Options()) throws
        -> HydrangeaSQLiteDatabase
    {
        guard sqlite3_libversion_number() >= minimumLibraryVersionNumber else {
            throw HydrangeaSQLiteError(
                kind: .settingMismatch, operation: "open",
                detail: "SQLite \(libraryVersion) is older than 3.31")
        }
        guard sqlite3_threadsafe() != 0 else {
            throw HydrangeaSQLiteError(
                kind: .settingMismatch, operation: "open",
                detail: "the linked SQLite was built without thread safety")
        }
        guard path.hasPrefix("/"), !path.contains("\0") else {
            throw HydrangeaSQLiteError(
                kind: .misuse, operation: "open", detail: "the database path must be absolute")
        }
        try prepareFile(path: path, create: !options.readOnly)

        // No SQLITE_OPEN_NOFOLLOW: SQLite then refuses a symbolic link in ANY component of the path
        // (macOS: /var, /tmp; a home on another volume), which is not what is wanted. The final
        // component is checked by prepareFile (O_NOFOLLOW) instead.
        var flags = SQLITE_OPEN_NOMUTEX | SQLITE_OPEN_PRIVATECACHE
        flags |= options.readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        var raw: OpaquePointer?
        let rc = sqlite3_open_v2(path, &raw, flags, nil)
        guard rc == SQLITE_OK, let raw else {
            let error = HydrangeaSQLiteDatabase.error(handle: raw, result: rc, operation: "open")
            if let raw { _ = sqlite3_close_v2(raw) }
            throw error
        }
        let database = HydrangeaSQLiteDatabase(path: path, options: options, handle: raw)
        do {
            try database.configure()
        } catch {
            database.closeQuietly()
            throw error
        }
        return database
    }

    /// Creates the file owner-only before SQLite does (SQLite gives `-wal` and `-shm` the mode of the
    /// main file), tightens an existing file that is group- or world-accessible, and refuses
    /// anything that is not a regular file. A reader only checks.
    private static func prepareFile(path: String, create: Bool) throws {
        var flags = O_RDWR | O_NOFOLLOW | O_CLOEXEC
        if create { flags |= O_CREAT } else { flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC }
        var descriptor: Int32
        repeat { descriptor = posixOpen(path, flags, 0o600) } while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else { throw fileError(errno, operation: "open", step: "opening the file") }
        defer { posixClose(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            throw fileError(errno, operation: "open", step: "reading the file's mode")
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw HydrangeaSQLiteError(
                kind: .cantOpen, code: SQLITE_CANTOPEN, operation: "open",
                detail: "the path is not a regular file")
        }
        if create, (info.st_mode & 0o077) != 0 {
            guard fchmod(descriptor, 0o600) == 0 else {
                throw fileError(errno, operation: "open", step: "restricting the file to its owner")
            }
        }
    }

    private static func fileError(_ number: Int32, operation: String, step: String)
        -> HydrangeaSQLiteError
    {
        let kind: HydrangeaSQLiteError.Kind
        let code: Int32
        switch number {
        case ENOSPC, EDQUOT: (kind, code) = (.full, SQLITE_FULL)
        case EACCES, EPERM: (kind, code) = (.permission, SQLITE_PERM)
        case EROFS: (kind, code) = (.readOnly, SQLITE_READONLY)
        default: (kind, code) = (.cantOpen, SQLITE_CANTOPEN)
        }
        return HydrangeaSQLiteError(
            kind: kind, code: code, operation: operation, detail: "\(step) failed (errno \(number))")
    }

    private func configure() throws {
        guard let handle else { throw Self.closedError("open") }
        // Extended codes on every result, so a caller can tell IOERR_WRITE from IOERR_FSYNC and a
        // unique from a not-null failure.
        let extended = sqlite3_extended_result_codes(handle, 1)
        guard extended == SQLITE_OK else { throw error(extended, "configure") }
        let busy = sqlite3_busy_timeout(handle, max(0, options.busyTimeoutMilliseconds))
        guard busy == SQLITE_OK else { throw error(busy, "configure") }
        let context = Unmanaged.passUnretained(hooks).toOpaque()
        _ = sqlite3_commit_hook(handle, { context in
            Unmanaged<HookCounters>.fromOpaque(context!).takeUnretainedValue().commits += 1
            return 0
        }, context)
        sqlite3_rollback_hook(handle, { context in
            Unmanaged<HookCounters>.fromOpaque(context!).takeUnretainedValue().rollbacks += 1
        }, context)

        // The journal mode first: the answer is the mode actually in force, which is not "wal" on a
        // file system that cannot do shared memory, or when another connection pins the mode.
        if options.readOnly {
            try verifyJournalMode()
        } else {
            try runPragma("journal_mode = WAL")
            try verifyJournalMode()
        }
        try setAndVerify("synchronous", "FULL", expecting: 2)
        #if canImport(Darwin)
        // SQLite then syncs with F_FULLFSYNC (the drive cache), which is what the store's own
        // durable writer does; a plain fsync on Darwin does not flush the drive.
        try setAndVerify("fullfsync", "ON", expecting: 1)
        try setAndVerify("checkpoint_fullfsync", "ON", expecting: 1)
        #else
        try verify("fullfsync", expecting: 0)
        try verify("checkpoint_fullfsync", expecting: 0)
        #endif
        try setAndVerify("journal_size_limit", "\(Self.journalSizeLimitBytes)", expecting: Self.journalSizeLimitBytes)
        try setAndVerify("wal_autocheckpoint", "1000", expecting: 1000)
        try setAndVerify("foreign_keys", options.foreignKeys ? "ON" : "OFF", expecting: options.foreignKeys ? 1 : 0)
        try setAndVerify("trusted_schema", "OFF", expecting: 0)
        try setAndVerify("cell_size_check", "ON", expecting: 1)
        try setAndVerify("temp_store", "FILE", expecting: 1)  // 1 = FILE: temporary tables never grow memory
        try setAndVerify("cache_size", "-8192", expecting: -8192)  // 8 MiB of page cache
        // Touch the database: a first read opens the WAL and its shared-memory file (creating them for
        // a writer), so a fresh database is readable by a read-only connection at once, and a file
        // that is damaged or not a database fails here, at open, rather than at the first statement.
        _ = try scalar("SELECT COUNT(*) FROM sqlite_master")
    }

    private func verifyJournalMode() throws {
        let mode = try scalar("PRAGMA journal_mode")
        guard case .text(let text) = mode, text.lowercased() == "wal" else {
            throw HydrangeaSQLiteError(
                kind: .settingMismatch, operation: "pragma journal_mode",
                detail: "expected wal, the database answers \(Self.describe(mode))")
        }
    }

    private func runPragma(_ assignment: String) throws {
        _ = try run("PRAGMA \(assignment)")
    }

    private func setAndVerify(_ name: String, _ value: String, expecting expected: Int64) throws {
        try runPragma("\(name) = \(value)")
        try verify(name, expecting: expected)
    }

    private func verify(_ name: String, expecting expected: Int64) throws {
        let actual = try scalar("PRAGMA \(name)")
        guard case .integer(let number) = actual, number == expected else {
            throw HydrangeaSQLiteError(
                kind: .settingMismatch, operation: "pragma \(name)",
                detail: "expected \(expected), the database answers \(Self.describe(actual))")
        }
    }

    private static func describe(_ value: HydrangeaSQLiteValue) -> String {
        switch value {
        case .null: return "nothing"
        case .integer(let number): return "\(number)"
        case .real(let number): return "\(number)"
        case .text(let text): return text.count <= 32 ? text : "\(text.prefix(32))..."
        case .blob: return "a blob"
        }
    }

    /// Finalises every statement and closes the connection. Safe to call twice. Pending writes are
    /// already durable (each COMMIT synced); the last connection to close also checkpoints the WAL.
    package func close() {
        lock.lock()
        defer { lock.unlock() }
        closeQuietly()
    }

    private func closeQuietly() {
        for (_, statement) in cache { sqlite3_finalize(statement) }
        cache.removeAll()
        if let handle {
            // _v2: a statement somebody still holds (none, by construction) can never make the
            // close fail and leak the connection.
            _ = sqlite3_close_v2(handle)
            self.handle = nil
        }
    }

    deinit { closeQuietly() }

    package var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return handle != nil && !broken
    }

    // MARK: Errors

    private static func closedError(_ operation: String) -> HydrangeaSQLiteError {
        HydrangeaSQLiteError(
            kind: .misuse, operation: operation, detail: "the connection is closed")
    }

    private static func error(handle: OpaquePointer?, result: Int32, operation: String)
        -> HydrangeaSQLiteError
    {
        let primary = result & 0xFF
        var extended = result
        var message: String
        if let handle {
            let fromHandle = sqlite3_extended_errcode(handle)
            if fromHandle & 0xFF == primary { extended = fromHandle }
            message = String(cString: sqlite3_errmsg(handle))
        } else {
            message = String(cString: sqlite3_errstr(result))
        }
        // A handle that has no error of its own reports "not an error": use the code's description.
        if message == "not an error" { message = String(cString: sqlite3_errstr(result)) }
        return HydrangeaSQLiteError(
            kind: HydrangeaSQLiteError.kind(forResultCode: primary), code: primary,
            extendedCode: extended, operation: operation, detail: message)
    }

    private func error(_ result: Int32, _ operation: String) -> HydrangeaSQLiteError {
        Self.error(handle: handle, result: result, operation: operation)
    }

    private func injected(_ operation: String) -> HydrangeaSQLiteError? {
        guard let code = injection?(operation) else { return nil }
        return HydrangeaSQLiteError(
            kind: HydrangeaSQLiteError.kind(forResultCode: code), code: code & 0xFF,
            extendedCode: code, operation: operation,
            detail: String(cString: sqlite3_errstr(code)))
    }

    private func live(_ operation: String) throws -> OpaquePointer {
        guard let handle else { throw Self.closedError(operation) }
        guard !broken else {
            throw HydrangeaSQLiteError(
                kind: .misuse, operation: operation,
                detail: "the connection is unusable after a failed rollback; reopen the database")
        }
        return handle
    }

    // MARK: Statements

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func endsTransaction(_ sql: String) -> Bool {
        let word = sql.drop(while: { $0.isWhitespace })
            .prefix(while: { $0.isLetter }).uppercased()
        return ["BEGIN", "COMMIT", "END", "ROLLBACK", "SAVEPOINT", "RELEASE"].contains(word)
    }

    /// Takes the cached statement for `sql` (or prepares one), binds, runs `body`, and puts the
    /// statement back reset (or finalises it when the cache is full or the call failed to bind).
    private func withStatement<T>(
        _ sql: String, _ parameters: [HydrangeaSQLiteValue], operation: String,
        _ body: (OpaquePointer) throws -> T
    ) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        let db = try live(operation)
        if Self.endsTransaction(sql) {
            throw HydrangeaSQLiteError(
                kind: .misuse, operation: operation,
                detail: "transactions are managed by transaction(_:_:), not by SQL")
        }
        let statement: OpaquePointer
        if let cached = cache.removeValue(forKey: sql) {
            statement = cached
        } else {
            statement = try prepare(sql, db: db)
        }
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            if cache.count < options.statementCacheLimit, cache[sql] == nil, handle != nil {
                cache[sql] = statement
            } else {
                sqlite3_finalize(statement)
            }
        }
        try bind(parameters, to: statement, db: db)
        return try body(statement)
    }

    private func prepare(_ sql: String, db: OpaquePointer) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let bytes = Array(sql.utf8CString)  // NUL-terminated
        let (rc, consumed): (Int32, Int) = bytes.withUnsafeBufferPointer { buffer in
            var tail: UnsafePointer<CChar>?
            let rc = sqlite3_prepare_v3(
                db, buffer.baseAddress, Int32(buffer.count), UInt32(SQLITE_PREPARE_PERSISTENT),
                &statement, &tail)
            return (rc, tail.map { buffer.baseAddress!.distance(to: $0) } ?? buffer.count)
        }
        guard rc == SQLITE_OK else {
            if let statement { sqlite3_finalize(statement) }
            throw error(rc, "prepare")
        }
        guard let statement else {
            throw HydrangeaSQLiteError(
                kind: .misuse, operation: "prepare", detail: "the SQL holds no statement")
        }
        // Exactly one statement per call: a trailing statement would be silently dropped.
        let rest = bytes[min(consumed, bytes.count)...].prefix(while: { $0 != 0 })
        if rest.contains(where: { !isSpaceOrSemicolon($0) }) {
            sqlite3_finalize(statement)
            throw HydrangeaSQLiteError(
                kind: .misuse, operation: "prepare",
                detail: "one statement per call; use executeScript for several")
        }
        return statement
    }

    private func isSpaceOrSemicolon(_ byte: CChar) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x3B
    }

    private func bind(
        _ parameters: [HydrangeaSQLiteValue], to statement: OpaquePointer, db: OpaquePointer
    ) throws {
        let expected = Int(sqlite3_bind_parameter_count(statement))
        guard expected == parameters.count else {
            throw HydrangeaSQLiteError(
                kind: .misuse, operation: "bind",
                detail: "the statement has \(expected) parameters, \(parameters.count) were given")
        }
        for (offset, value) in parameters.enumerated() {
            let index = Int32(offset + 1)
            let rc: Int32
            switch value {
            case .null:
                rc = sqlite3_bind_null(statement, index)
            case .integer(let number):
                rc = sqlite3_bind_int64(statement, index, number)
            case .real(let number):
                rc = sqlite3_bind_double(statement, index, number)
            case .text(let text):
                var copy = text
                rc = copy.withUTF8 { buffer in
                    // An empty buffer has a nil base address, which would bind NULL, not "".
                    guard let base = buffer.baseAddress else {
                        return sqlite3_bind_text64(
                            statement, index, "", 0, Self.transient, UInt8(SQLITE_UTF8))
                    }
                    return base.withMemoryRebound(to: CChar.self, capacity: buffer.count) {
                        sqlite3_bind_text64(
                            statement, index, $0, UInt64(buffer.count), Self.transient,
                            UInt8(SQLITE_UTF8))
                    }
                }
            case .blob(let data):
                rc = data.withUnsafeBytes { buffer in
                    guard let base = buffer.baseAddress else {
                        return sqlite3_bind_zeroblob(statement, index, 0)  // empty, not NULL
                    }
                    return sqlite3_bind_blob64(
                        statement, index, base, UInt64(buffer.count), Self.transient)
                }
            }
            guard rc == SQLITE_OK else { throw error(rc, "bind") }
        }
    }

    /// One `sqlite3_step`, with every outcome other than ROW and DONE thrown. SQLITE_ROW is returned
    /// as `true`, DONE as `false`.
    private func step(_ statement: OpaquePointer, operation: String = "step") throws -> Bool {
        if let failure = injected(operation) { throw failure }
        let rc = sqlite3_step(statement)
        switch rc {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw error(rc, operation)
        }
    }

    /// Runs one statement that returns no rows of interest and returns how many rows it changed
    /// (inserts, updates and deletes, including those made by triggers).
    @discardableResult
    package func run(_ sql: String, _ parameters: [HydrangeaSQLiteValue] = []) throws -> Int {
        try withStatement(sql, parameters, operation: "run") { statement in
            let db = try live("run")
            let before = sqlite3_total_changes64(db)
            while try step(statement) {}
            return Int(sqlite3_total_changes64(db) - before)
        }
    }

    /// Runs several statements separated by `;` (schema creation). No parameters; not cached.
    package func executeScript(_ sql: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let db = try live("script")
        let bytes = Array(sql.utf8CString)
        var offset = 0
        while true {
            let (statement, next): (OpaquePointer?, Int) = try bytes.withUnsafeBufferPointer { buffer in
                var statement: OpaquePointer?
                var tail: UnsafePointer<CChar>?
                let rc = sqlite3_prepare_v2(
                    db, buffer.baseAddress! + offset, Int32(buffer.count - offset), &statement,
                    &tail)
                guard rc == SQLITE_OK else {
                    if let statement { sqlite3_finalize(statement) }
                    throw error(rc, "prepare")
                }
                return (statement, tail.map { buffer.baseAddress!.distance(to: $0) } ?? buffer.count)
            }
            guard let statement else {
                // Only whitespace and comments remain.
                if next >= bytes.count - 1 { return }
                guard next > offset else {
                    throw HydrangeaSQLiteError(
                        kind: .misuse, operation: "script", detail: "the script made no progress")
                }
                offset = next
                continue
            }
            defer { sqlite3_finalize(statement) }
            if let text = sqlite3_sql(statement), Self.endsTransaction(String(cString: text)) {
                throw HydrangeaSQLiteError(
                    kind: .misuse, operation: "script",
                    detail: "transactions are managed by transaction(_:_:), not by SQL")
            }
            while try step(statement, operation: "script") {}
            guard next > offset else {
                throw HydrangeaSQLiteError(
                    kind: .misuse, operation: "script", detail: "the script made no progress")
            }
            offset = next
            if offset >= bytes.count - 1 { return }
        }
    }

    /// Calls `body` for each row until it returns `false` or the rows end. The row is valid only
    /// inside the call.
    package func forEachRow(
        _ sql: String, _ parameters: [HydrangeaSQLiteValue] = [],
        _ body: (HydrangeaSQLiteRow) throws -> Bool
    ) throws {
        try withStatement(sql, parameters, operation: "query") { statement in
            let row = HydrangeaSQLiteRow(
                statement: statement, columns: sqlite3_column_count(statement))
            defer { row.statement = nil }
            while try step(statement) {
                if try !body(row) { break }
            }
        }
    }

    /// All rows, each mapped by `row`.
    package func query<T>(
        _ sql: String, _ parameters: [HydrangeaSQLiteValue] = [],
        _ row: (HydrangeaSQLiteRow) throws -> T
    ) throws -> [T] {
        var results: [T] = []
        try forEachRow(sql, parameters) { results.append(try row($0)); return true }
        return results
    }

    /// The first row mapped by `row`, or nil when there is none.
    package func queryFirst<T>(
        _ sql: String, _ parameters: [HydrangeaSQLiteValue] = [],
        _ row: (HydrangeaSQLiteRow) throws -> T
    ) throws -> T? {
        var result: T?
        try forEachRow(sql, parameters) { result = try row($0); return false }
        return result
    }

    /// The first column of the first row, or `.null` when there is no row.
    package func scalar(_ sql: String, _ parameters: [HydrangeaSQLiteValue] = [])
        throws -> HydrangeaSQLiteValue
    {
        try queryFirst(sql, parameters) { try $0.value(0) } ?? .null
    }

    // MARK: Transactions

    /// Runs `body` inside one transaction: `BEGIN`, `body`, `COMMIT`. If `body` throws, or the
    /// commit fails (full disk, I/O error, busy), the transaction is rolled back and the error is
    /// thrown; nothing the body wrote survives. A failed rollback makes the connection unusable
    /// (every later call throws) so that nothing runs on a state nobody can vouch for.
    /// Transactions do not nest.
    @discardableResult
    package func transaction<T>(
        _ mode: HydrangeaSQLiteTransactionMode = .immediate,
        _ body: (HydrangeaSQLiteDatabase) throws -> T
    ) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        let db = try live("begin")
        guard sqlite3_get_autocommit(db) != 0, transactionDepth == 0 else {
            throw HydrangeaSQLiteError(
                kind: .misuse, operation: "begin", detail: "transactions do not nest")
        }
        if let failure = injected("begin") { throw failure }
        let begin = sqlite3_exec(db, mode.beginSQL, nil, nil, nil)
        guard begin == SQLITE_OK else { throw error(begin, "begin") }
        transactionDepth = 1
        defer { transactionDepth = 0 }

        let result: T
        do {
            result = try body(self)
        } catch {
            rollbackAfterFailure(db)
            throw error
        }
        guard sqlite3_get_autocommit(db) == 0 else {
            throw HydrangeaSQLiteError(
                kind: .misuse, operation: "commit",
                detail: "the transaction ended inside its body")
        }
        do {
            if let failure = injected("commit") { throw failure }
            let rc = sqlite3_exec(db, "COMMIT", nil, nil, nil)
            guard rc == SQLITE_OK else { throw error(rc, "commit") }
        } catch {
            rollbackAfterFailure(db)
            throw error
        }
        return result
    }

    private func rollbackAfterFailure(_ db: OpaquePointer) {
        // SQLite may already have rolled back (a full disk or an I/O error can do that on its own).
        guard sqlite3_get_autocommit(db) == 0 else { return }
        if sqlite3_exec(db, "ROLLBACK", nil, nil, nil) != SQLITE_OK { broken = true }
    }

    // MARK: Checkpoint, versions, checks

    /// `PRAGMA wal_checkpoint` of the given mode. `.busy` means readers or a writer kept it from
    /// finishing; the WAL is still intact and the call may be repeated.
    @discardableResult
    package func checkpoint(_ mode: HydrangeaSQLiteCheckpointMode = .passive) throws
        -> HydrangeaSQLiteCheckpointResult
    {
        lock.lock()
        defer { lock.unlock() }
        let db = try live("checkpoint")
        if let failure = injected("checkpoint") { throw failure }
        let flag: Int32
        switch mode {
        case .passive: flag = SQLITE_CHECKPOINT_PASSIVE
        case .full: flag = SQLITE_CHECKPOINT_FULL
        case .restart: flag = SQLITE_CHECKPOINT_RESTART
        case .truncate: flag = SQLITE_CHECKPOINT_TRUNCATE
        }
        var log: Int32 = 0
        var done: Int32 = 0
        let rc = sqlite3_wal_checkpoint_v2(db, nil, flag, &log, &done)
        guard rc == SQLITE_OK else { throw error(rc, "checkpoint") }
        return HydrangeaSQLiteCheckpointResult(logFrames: Int(log), checkpointedFrames: Int(done))
    }

    /// `PRAGMA user_version`: the schema version the owning code stamps.
    package func userVersion() throws -> Int32 {
        guard case .integer(let value) = try scalar("PRAGMA user_version"),
            let version = Int32(exactly: value)
        else {
            throw HydrangeaSQLiteError(
                kind: .typeMismatch, operation: "pragma user_version",
                detail: "the database answers no 32-bit integer")
        }
        return version
    }

    package func setUserVersion(_ version: Int32) throws {
        try run("PRAGMA user_version = \(version)")
    }

    /// The durability settings as the database reports them NOW (not the ones asked for at open).
    package func durabilitySettings() throws -> HydrangeaSQLiteDurability {
        func integer(_ name: String) throws -> Int64 {
            guard case .integer(let value) = try scalar("PRAGMA \(name)") else {
                throw HydrangeaSQLiteError(
                    kind: .settingMismatch, operation: "pragma \(name)",
                    detail: "the database answers no integer")
            }
            return value
        }
        guard case .text(let mode) = try scalar("PRAGMA journal_mode") else {
            throw HydrangeaSQLiteError(
                kind: .settingMismatch, operation: "pragma journal_mode",
                detail: "the database answers no text")
        }
        return HydrangeaSQLiteDurability(
            journalMode: mode.lowercased(), synchronous: try integer("synchronous"),
            fullfsync: try integer("fullfsync"),
            checkpointFullfsync: try integer("checkpoint_fullfsync"),
            journalSizeLimit: try integer("journal_size_limit"),
            walAutocheckpoint: try integer("wal_autocheckpoint"))
    }

    /// `PRAGMA integrity_check` (or the faster `quick_check`). A file SQLite cannot even read is a
    /// report with `isOK == false`, not a thrown error; every other failure (busy, I/O) is thrown.
    package func integrityCheck(quick: Bool = false, maxProblems: Int = 20) throws
        -> HydrangeaSQLiteIntegrityReport
    {
        let pragma = quick ? "quick_check" : "integrity_check"
        do {
            var lines: [String] = []
            try forEachRow("PRAGMA \(pragma)(\(max(1, maxProblems)))") { row in
                lines.append(try row.text(0))
                return true
            }
            if lines == ["ok"] { return HydrangeaSQLiteIntegrityReport(isOK: true, problems: []) }
            return HydrangeaSQLiteIntegrityReport(isOK: false, problems: lines)
        } catch let error as HydrangeaSQLiteError where error.kind == .corrupt {
            return HydrangeaSQLiteIntegrityReport(
                isOK: false, problems: [error.detail ?? "the file is corrupt"])
        }
    }

    /// Rows inserted, updated or deleted over the connection's life (a test's counter).
    package var totalChanges: Int {
        lock.lock()
        defer { lock.unlock() }
        guard let handle else { return 0 }
        return Int(sqlite3_total_changes64(handle))
    }

    /// Commits SQLite has begun on this connection (the commit hook's count): one per transaction
    /// that wrote, one per autocommitted write. A test's way to prove "one commit per write".
    package var commitCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return hooks.commits
    }

    package var rollbackCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return hooks.rollbacks
    }

    package var lastInsertRowID: Int64 {
        lock.lock()
        defer { lock.unlock() }
        guard let handle else { return 0 }
        return sqlite3_last_insert_rowid(handle)
    }
}

// File-scope shims: inside the class, `open` and `close` name its own members.
private func posixOpen(_ path: String, _ flags: Int32, _ mode: mode_t) -> Int32 {
    open(path, flags, mode)
}

private func posixClose(_ descriptor: Int32) {
    _ = close(descriptor)
}

#endif
