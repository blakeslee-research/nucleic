import Foundation
import Testing

@testable import HydrangeaCore

#if os(macOS) || os(Linux)

#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// A python3 whose `sqlite3` module imports, for the second-process test; nil when there is none.
private let hydrangeaSQLiteTestsPython: String? = {
    for candidate in ["/usr/bin/python3", "/usr/local/bin/python3", "/opt/homebrew/bin/python3"]
    where FileManager.default.isExecutableFile(atPath: candidate) {
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: candidate)
        probe.arguments = ["-c", "import sqlite3"]
        probe.standardOutput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        guard (try? probe.run()) != nil else { continue }
        probe.waitUntilExit()
        if probe.terminationStatus == 0 { return candidate }
    }
    return nil
}()

/// OPT-1.2 W1: the internal SQLite wrapper. Every test works in its own folder under the system
/// temporary directory and removes it; nothing touches the real home, data root or control base.
@Suite("HydrangeaSQLite")
struct HydrangeaSQLiteTests {
    typealias Database = HydrangeaSQLiteDatabase

    /// A fresh folder, removed by `cleanup`.
    private final class Folder {
        let url: URL
        var path: String { url.path }

        init() throws {
            url = FileManager.default.temporaryDirectory
                .appendingPathComponent("hydrangea-sqlite-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }

        func file(_ name: String = "meta.sqlite") -> String {
            url.appendingPathComponent(name).path
        }

        func cleanup() { try? FileManager.default.removeItem(at: url) }
    }

    private func withFolder<T>(_ body: (Folder) throws -> T) throws -> T {
        let folder = try Folder()
        defer { folder.cleanup() }
        return try body(folder)
    }

    private func permissions(_ path: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    private func makeTable(_ db: Database) throws {
        try db.executeScript(
            """
            CREATE TABLE items(
              id INTEGER PRIMARY KEY,
              name TEXT NOT NULL UNIQUE,
              payload BLOB,
              size INTEGER NOT NULL CHECK(size >= 0));
            """)
    }

    private func count(_ db: Database) throws -> Int64 {
        guard case .integer(let n) = try db.scalar("SELECT COUNT(*) FROM items") else {
            Issue.record("count is not an integer")
            return -1
        }
        return n
    }

    private func thrown(_ body: () throws -> Void) -> HydrangeaSQLiteError? {
        do { try body() } catch let error as HydrangeaSQLiteError { return error } catch {
            Issue.record("not a HydrangeaSQLiteError: \(error)")
        }
        return nil
    }

    // MARK: Open, schema version, close

    @Test func opensCreatesOwnerOnlyAndRoundTripsAllValueTypes() throws {
        try withFolder { folder in
            let db = try Database.open(path: folder.file())
            defer { db.close() }
            #expect(db.isOpen)
            try makeTable(db)
            let blob = Data([0, 1, 2, 255, 0, 7])
            try db.run(
                "INSERT INTO items(name, payload, size) VALUES (?, ?, ?)", ["a", .blob(blob), 3])
            try db.run("INSERT INTO items(name, payload, size) VALUES (?, ?, ?)", ["", .blob(Data()), 0])
            try db.run("INSERT INTO items(name, payload, size) VALUES (?, ?, ?)", ["b", nil, 1])
            let rows = try db.query("SELECT name, payload, size FROM items ORDER BY id") { row in
                (try row.text(0), try row.optionalBlob(1), try row.int64(2))
            }
            #expect(rows.count == 3)
            #expect(rows[0].0 == "a" && rows[0].1 == blob && rows[0].2 == 3)
            // An empty text and an empty blob stay empty; they never turn into NULL.
            #expect(rows[1].0 == "" && rows[1].1 == Data() && rows[1].2 == 0)
            #expect(rows[2].0 == "b" && rows[2].1 == nil)
            #expect(try permissions(folder.file()) == 0o600)
            // The companions SQLite derived from the main file's mode are owner-only too.
            for suffix in ["-wal", "-shm"] where FileManager.default.fileExists(atPath: folder.file() + suffix) {
                #expect(try permissions(folder.file() + suffix) == 0o600, "\(suffix)")
            }
        }
    }

    @Test func aLooseExistingFileIsTightenedToOwnerOnly() throws {
        try withFolder { folder in
            let path = folder.file()
            #expect(FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o644]))
            let db = try Database.open(path: path)
            db.close()
            #expect(try permissions(path) == 0o600)
        }
    }

    @Test func refusesRelativePathsDirectoriesAndSymbolicLinks() throws {
        try withFolder { folder in
            #expect(thrown { _ = try Database.open(path: "relative.sqlite") }?.kind == .misuse)
            #expect(thrown { _ = try Database.open(path: ":memory:") }?.kind == .misuse)
            #expect(thrown { _ = try Database.open(path: folder.path) }?.kind == .cantOpen)
            let target = folder.file("target.sqlite")
            _ = FileManager.default.createFile(atPath: target, contents: nil)
            let link = folder.file("link.sqlite")
            try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
            #expect(thrown { _ = try Database.open(path: link) } != nil)
            // A missing parent folder is an error, not a created tree.
            #expect(thrown { _ = try Database.open(path: folder.file("no/such/dir.sqlite")) }?.kind == .cantOpen)
            #expect(!FileManager.default.fileExists(atPath: folder.file("no")))
        }
    }

    @Test func schemaVersionPersistsAcrossReopen() throws {
        try withFolder { folder in
            let first = try Database.open(path: folder.file())
            #expect(try first.userVersion() == 0)
            try first.setUserVersion(7)
            #expect(try first.userVersion() == 7)
            first.close()
            let second = try Database.open(path: folder.file())
            defer { second.close() }
            #expect(try second.userVersion() == 7)
        }
    }

    @Test func closeIsIdempotentAndUseAfterCloseIsAnError() throws {
        try withFolder { folder in
            let db = try Database.open(path: folder.file())
            try makeTable(db)
            db.close()
            db.close()
            #expect(!db.isOpen)
            #expect(thrown { try db.run("SELECT 1") }?.kind == .misuse)
            #expect(thrown { _ = try db.transaction { _ in 1 } }?.kind == .misuse)
        }
    }

    @Test func theLinkedLibraryIsRecentEnough() {
        #expect(Database.libraryVersionNumber >= Database.minimumLibraryVersionNumber)
        #expect(Database.libraryVersion.hasPrefix("3."))
        print("SQLITE-VERSION \(Database.libraryVersion)")
    }

    // MARK: Durability settings

    @Test func durabilitySettingsAreInForceAndReadBackPerPlatform() throws {
        try withFolder { folder in
            let db = try Database.open(path: folder.file())
            defer { db.close() }
            let settings = try db.durabilitySettings()
            #expect(settings == HydrangeaSQLiteDurability.required)
            #expect(settings.journalMode == "wal")
            #expect(settings.synchronous == 2, "synchronous=FULL")
            #if canImport(Darwin)
            #expect(settings.fullfsync == 1 && settings.checkpointFullfsync == 1, "F_FULLFSYNC")
            #else
            #expect(settings.fullfsync == 0 && settings.checkpointFullfsync == 0)
            #endif
            #expect(settings.journalSizeLimit == 64 * 1024 * 1024)
            #expect(settings.walAutocheckpoint == 1000)
            #expect(try db.scalar("PRAGMA foreign_keys") == .integer(1))
            #expect(try db.scalar("PRAGMA trusted_schema") == .integer(0))
            #expect(try db.scalar("PRAGMA cell_size_check") == .integer(1))
            #expect(try db.scalar("PRAGMA temp_store") == .integer(1))
            #expect(try db.scalar("PRAGMA cache_size") == .integer(-8192))
            // The mode is a property of the file: a reader finds WAL without setting it.
            let reader = try Database.open(path: folder.file(), options: .init(readOnly: true))
            defer { reader.close() }
            #expect(try reader.durabilitySettings() == HydrangeaSQLiteDurability.required)
        }
    }

    @Test func aMismatchedDurabilitySettingIsAnErrorAndLeavesNoOpenConnection() throws {
        try withFolder { folder in
            // A read-only connection to a file that is not in WAL mode: the mode cannot be verified.
            let path = folder.file()
            let setup = try Database.open(path: path)
            try makeTable(setup)
            // Leave WAL: the only way to a different mode is to ask for it explicitly.
            try setup.run("PRAGMA journal_mode = DELETE")
            setup.close()
            let error = thrown { _ = try Database.open(path: path, options: .init(readOnly: true)) }
            #expect(error?.kind == .settingMismatch)
            #expect(error?.operation == "pragma journal_mode")
            // The writer path puts such a file back into WAL and reads it back.
            let writer = try Database.open(path: path)
            defer { writer.close() }
            #expect(try writer.durabilitySettings().journalMode == "wal")
        }
    }

    // MARK: Transactions

    @Test func aTransactionCommitsOnceAndAThrowRollsBackEverything() throws {
        try withFolder { folder in
            let db = try Database.open(path: folder.file())
            defer { db.close() }
            try makeTable(db)

            let before = db.commitCount
            try db.transaction { tx in
                try tx.run("INSERT INTO items(name, size) VALUES ('one', 1)")
                try tx.run("INSERT INTO items(name, size) VALUES ('two', 2)")
                try tx.run("INSERT INTO items(name, size) VALUES ('three', 3)")
            }
            #expect(db.commitCount == before + 1, "three writes, one commit")
            #expect(try count(db) == 3)

            struct Boom: Error {}
            let rollbacks = db.rollbackCount
            var surfaced: (any Error)?
            do {
                try db.transaction { tx in
                    try tx.run("INSERT INTO items(name, size) VALUES ('four', 4)")
                    try tx.run("DELETE FROM items WHERE name = 'one'")
                    throw Boom()
                }
            } catch { surfaced = error }
            #expect(surfaced is Boom, "the body's own error comes out unchanged")
            #expect(db.rollbackCount == rollbacks + 1)
            #expect(try count(db) == 3, "nothing of the failed transaction survived")
            #expect(try db.scalar("SELECT COUNT(*) FROM items WHERE name = 'one'") == .integer(1))

            // The result of the body is returned.
            let doubled = try db.transaction(.deferred) { tx in
                try tx.query("SELECT size FROM items ORDER BY size") { try $0.int64(0) }.map { $0 * 2 }
            }
            #expect(doubled == [2, 4, 6])
        }
    }

    @Test func aConstraintFailureInsideATransactionRollsTheWholeTransactionBack() throws {
        try withFolder { folder in
            let db = try Database.open(path: folder.file())
            defer { db.close() }
            try makeTable(db)
            try db.run("INSERT INTO items(name, size) VALUES ('dup', 1)")

            let error = thrown {
                try db.transaction { tx in
                    try tx.run("INSERT INTO items(name, size) VALUES ('fresh', 1)")
                    try tx.run("INSERT INTO items(name, size) VALUES ('dup', 2)")
                }
            }
            #expect(error?.kind == .constraint)
            #expect(error?.code == 19)
            #expect(error?.extendedCode == 2067, "SQLITE_CONSTRAINT_UNIQUE")
            #expect(try count(db) == 1, "the first insert was rolled back with the second")
            // The connection is usable afterwards and a new transaction starts clean.
            try db.transaction { try $0.run("INSERT INTO items(name, size) VALUES ('after', 1)") }
            #expect(try count(db) == 2)

            #expect(thrown { try db.run("INSERT INTO items(name) VALUES ('no size')") }?.extendedCode == 1299)
            #expect(thrown { try db.run("INSERT INTO items(name, size) VALUES ('neg', -1)") }?.extendedCode == 275)
        }
    }

    @Test func transactionsDoNotNestAndSqlCannotEndThem() throws {
        try withFolder { folder in
            let db = try Database.open(path: folder.file())
            defer { db.close() }
            try makeTable(db)
            let nested = thrown { _ = try db.transaction { tx in try tx.transaction { _ in 1 } } }
            #expect(nested?.kind == .misuse)
            #expect(try count(db) == 0)
            #expect(thrown { try db.run("COMMIT") }?.kind == .misuse)
            #expect(thrown { try db.run("  begin") }?.kind == .misuse)
            #expect(thrown { try db.run("SAVEPOINT x") }?.kind == .misuse)
            // Nor can a script end a transaction from inside its body: the body fails, all rolls back.
            let inScript = thrown {
                _ = try db.transaction { tx in
                    try tx.run("INSERT INTO items(name, size) VALUES ('x', 1)")
                    try tx.executeScript("COMMIT;")
                }
            }
            #expect(inScript?.kind == .misuse)
            #expect(try count(db) == 0)
        }
    }

    @Test func aFailedCommitRollsBackAndTheNextTransactionWorks() throws {
        try withFolder { folder in
            let db = try Database.open(path: folder.file())
            defer { db.close() }
            try makeTable(db)
            // SQLITE_IOERR_FSYNC (4 | 10<<8 = 1034) at the commit.
            db.failureInjection = { $0 == "commit" ? 1034 : nil }
            let error = thrown {
                _ = try db.transaction { try $0.run("INSERT INTO items(name, size) VALUES ('x', 1)") }
            }
            #expect(error?.kind == .io)
            #expect(error?.extendedCode == 1034)
            #expect(error?.operation == "commit")
            db.failureInjection = nil
            #expect(try count(db) == 0, "the write of the failed commit is gone")
            try db.transaction { try $0.run("INSERT INTO items(name, size) VALUES ('y', 1)") }
            #expect(try count(db) == 1)
            #expect(db.isOpen)
        }
    }

    // MARK: Errors are typed and carry no values

    @Test func resultCodesMapToDistinctKinds() {
        typealias Kind = HydrangeaSQLiteError.Kind
        let table: [(Int32, Kind)] = [
            (5, .busy), (261, .busy), (517, .busy), (6, .locked), (13, .full), (10, .io),
            (778, .io), (1034, .io), (1546, .io), (8, .readOnly), (1032, .readOnly),
            (11, .corrupt), (26, .corrupt), (19, .constraint), (2067, .constraint),
            (14, .cantOpen), (3, .permission), (23, .permission), (9, .interrupted),
            (7, .outOfMemory), (18, .tooBig), (21, .misuse), (1, .other), (100, .other),
        ]
        for (code, kind) in table {
            #expect(HydrangeaSQLiteError.kind(forResultCode: code) == kind, "code \(code)")
        }
        #expect(HydrangeaSQLiteError(kind: .busy, operation: "x").isRetriable)
        #expect(!HydrangeaSQLiteError(kind: .full, operation: "x").isRetriable)
        #expect(!HydrangeaSQLiteError(kind: .io, operation: "x").isRetriable)
    }

    @Test func boundValuesNeverAppearInErrors() throws {
        try withFolder { folder in
            let db = try Database.open(path: folder.file())
            defer { db.close() }
            try makeTable(db)
            let canary = "CANARY-\(UUID().uuidString)"
            try db.run("INSERT INTO items(name, size) VALUES (?, 1)", [.text(canary)])
            let canaryBlob = Data("BLOB-\(canary)".utf8)
            let failures: [HydrangeaSQLiteError?] = [
                thrown { try db.run("INSERT INTO items(name, size) VALUES (?, 2)", [.text(canary)]) },
                thrown { try db.run("INSERT INTO items(name, size) VALUES (?, ?)", [.text(canary + "x"), -5]) },
                thrown { try db.run("INSERT INTO items(name, payload) VALUES (?, ?)", [.text(canary + "y"), .blob(canaryBlob)]) },
                thrown { try db.run("INSERT INTO nowhere(name) VALUES (?)", [.text(canary)]) },
                thrown { try db.run("SELEC * FRM items WHERE name = ?", [.text(canary)]) },
                thrown { _ = try db.query("SELECT name FROM items") { try $0.int64(0) } },
            ]
            for (index, failure) in failures.enumerated() {
                let error = try #require(failure, "failure \(index)")
                let text = "\(error) \(error.detail ?? "") \(error.operation)"
                #expect(!text.contains("CANARY"), "failure \(index): \(text)")
                #expect(!text.contains(canary))
            }
            #expect(failures[0]?.kind == .constraint)
            #expect(failures[5]?.kind == .typeMismatch)
        }
    }

    @Test func misuseIsReportedNotAbsorbed() throws {
        try withFolder { folder in
            let db = try Database.open(path: folder.file())
            defer { db.close() }
            try makeTable(db)
            // Parameter count mismatches would otherwise bind NULL silently.
            #expect(thrown { try db.run("INSERT INTO items(name, size) VALUES (?, ?)", ["only one"]) }?.kind == .misuse)
            #expect(thrown { try db.run("SELECT 1", [1]) }?.kind == .misuse)
            // Two statements in one call: the second would be dropped silently.
            #expect(thrown { try db.run("SELECT 1; SELECT 2") }?.kind == .misuse)
            #expect(thrown { try db.run("   ") }?.kind == .misuse)
            // A column out of range reads NULL in raw SQLite; here it is an error.
            #expect(thrown { _ = try db.query("SELECT 1") { try $0.int64(1) } }?.kind == .misuse)
            // A row used after its closure is an error.
            var leaked: HydrangeaSQLiteRow?
            try db.forEachRow("SELECT 1") { leaked = $0; return true }
            #expect(thrown { _ = try leaked?.int64(0) }?.kind == .misuse)
            // Stored values are not coerced: an integer column read as text is an error.
            try db.run("INSERT INTO items(name, size) VALUES ('s', 4)")
            #expect(thrown { _ = try db.query("SELECT size FROM items") { try $0.text(0) } }?.kind == .typeMismatch)
            // The script runner runs several statements and checks each.
            try db.executeScript("INSERT INTO items(name, size) VALUES ('s1', 1); INSERT INTO items(name, size) VALUES ('s2', 2); -- end\n")
            #expect(try count(db) == 3)
            #expect(thrown { try db.executeScript("INSERT INTO items(name, size) VALUES ('s1', 1);") }?.kind == .constraint)
        }
    }

    @Test func nonUTF8TextIsNeverSilentlyRepaired() throws {
        try withFolder { folder in
            let db = try Database.open(path: folder.file())
            defer { db.close() }
            try makeTable(db)
            try db.run("INSERT INTO items(name, size) VALUES (CAST(x'66ff67' AS TEXT), 1)")
            #expect(thrown { _ = try db.query("SELECT name FROM items") { try $0.text(0) } }?.kind == .typeMismatch)
        }
    }

    // MARK: Busy, full, read-only, injected failures

    @Test func aSecondConnectionHoldingTheWriteLockIsRefusedWithBusy() throws {
        try withFolder { folder in
            let holder = try Database.open(path: folder.file())
            defer { holder.close() }
            try makeTable(holder)
            let other = try Database.open(path: folder.file())
            defer { other.close() }

            var contenderError: HydrangeaSQLiteError?
            try holder.transaction(.immediate) { tx in
                try tx.run("INSERT INTO items(name, size) VALUES ('held', 1)")
                contenderError = thrown {
                    try other.transaction(.immediate) { _ in }
                }
                // A plain write from the other connection is refused the same way.
                #expect(thrown { try other.run("INSERT INTO items(name, size) VALUES ('x', 1)") }?.kind == .busy)
            }
            #expect(contenderError?.kind == .busy)
            #expect(contenderError?.code == 5)
            #expect(contenderError?.isRetriable == true)
            // Released: the same call now succeeds, and the held row is there.
            try other.transaction(.immediate) { try $0.run("INSERT INTO items(name, size) VALUES ('later', 1)") }
            #expect(try count(other) == 2)
            // A wait budget is spent before giving up; the answer is still busy, not "no rows".
            let patient = try Database.open(path: folder.file(), options: .init(busyTimeoutMilliseconds: 40))
            defer { patient.close() }
            try holder.transaction(.immediate) { _ in
                #expect(thrown { try patient.run("INSERT INTO items(name, size) VALUES ('y', 1)") }?.kind == .busy)
            }
        }
    }

    @Test func aFullDatabaseIsFullNotEmpty() throws {
        try withFolder { folder in
            let db = try Database.open(path: folder.file())
            defer { db.close() }
            try makeTable(db)
            try db.run("INSERT INTO items(name, payload, size) VALUES ('keep', zeroblob(100), 1)")
            // Real SQLITE_FULL from the engine: the file may not grow beyond its current pages.
            guard case .integer(let pages) = try db.scalar("PRAGMA page_count") else {
                Issue.record("no page count")
                return
            }
            try db.run("PRAGMA max_page_count = \(pages)")

            let error = thrown {
                try db.transaction { tx in
                    try tx.run("INSERT INTO items(name, size) VALUES ('before', 1)")
                    try tx.run("INSERT INTO items(name, payload, size) VALUES ('big', zeroblob(2000000), 1)")
                }
            }
            #expect(error?.kind == .full)
            #expect(error?.code == 13)
            #expect(error?.isRetriable == false)
            // Nothing was half-written, the older row is still there and the connection works.
            #expect(try count(db) == 1)
            #expect(try db.scalar("SELECT name FROM items") == .text("keep"))
            // A bare write fails the same way (autocommit).
            #expect(thrown { try db.run("INSERT INTO items(name, payload, size) VALUES ('big2', zeroblob(2000000), 1)") }?.kind == .full)
            #expect(try count(db) == 1)
        }
    }

    @Test func aReadOnlyConnectionRefusesWritesAndNeverCreatesTheFile() throws {
        try withFolder { folder in
            let path = folder.file()
            #expect(thrown { _ = try Database.open(path: path, options: .init(readOnly: true)) }?.kind == .cantOpen)
            #expect(!FileManager.default.fileExists(atPath: path))

            let writer = try Database.open(path: path)
            defer { writer.close() }
            try makeTable(writer)
            try writer.run("INSERT INTO items(name, size) VALUES ('a', 1)")
            let reader = try Database.open(path: path, options: .init(readOnly: true))
            defer { reader.close() }
            #expect(try count(reader) == 1)
            let error = thrown { try reader.run("INSERT INTO items(name, size) VALUES ('b', 1)") }
            #expect(error?.kind == .readOnly)
            #expect(error?.code == 8)
        }
    }

    @Test func injectedIOAndFullFailuresSurfaceAsTheirOwnErrors() throws {
        try withFolder { folder in
            let db = try Database.open(path: folder.file())
            defer { db.close() }
            try makeTable(db)
            try db.run("INSERT INTO items(name, size) VALUES ('a', 1)")
            let cases: [(Int32, HydrangeaSQLiteError.Kind)] = [
                (778, .io), (1546, .io), (13, .full), (8, .readOnly), (5, .busy), (11, .corrupt),
            ]
            for (code, kind) in cases {
                db.failureInjection = { $0 == "step" ? code : nil }
                let write = thrown { try db.run("INSERT INTO items(name, size) VALUES ('z', 1)") }
                #expect(write?.kind == kind, "write, code \(code)")
                #expect(write?.extendedCode == code)
                // A read that fails is an error too: never an empty result.
                #expect(thrown { _ = try db.query("SELECT name FROM items") { try $0.text(0) } }?.kind == kind, "read, code \(code)")
            }
            db.failureInjection = nil
            #expect(try count(db) == 1)
        }
    }

    // MARK: Corruption

    @Test func aDamagedPageIsFoundByTheIntegrityCheck() throws {
        try withFolder { folder in
            let path = folder.file()
            let db = try Database.open(path: path)
            try makeTable(db)
            try db.transaction { tx in
                for i in 0..<400 {
                    try tx.run(
                        "INSERT INTO items(name, payload, size) VALUES (?, zeroblob(900), ?)",
                        [.text("item-\(i)"), .integer(Int64(i))])
                }
            }
            let healthy = try db.integrityCheck()
            #expect(healthy.isOK)
            #expect(healthy.problems.isEmpty)
            #expect(try db.integrityCheck(quick: true).isOK)
            try db.checkpoint(.truncate)
            db.close()

            // Damage the middle of page 3 in the main file (the WAL is empty after the checkpoint).
            let handle = try #require(FileHandle(forUpdatingAtPath: path))
            let size = try handle.seekToEnd()
            #expect(size >= 4096 * 6)
            try handle.seek(toOffset: 4096 * 2)
            try handle.write(contentsOf: Data(repeating: 0xA5, count: 4096))
            try handle.close()

            let damaged = try Database.open(path: path)
            defer { damaged.close() }
            let report = try damaged.integrityCheck()
            #expect(!report.isOK)
            #expect(!report.problems.isEmpty)
        }
    }

    @Test func aFileThatIsNotADatabaseIsRefusedAsCorrupt() throws {
        try withFolder { folder in
            let path = folder.file()
            try Data((0..<8192).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: URL(fileURLWithPath: path))
            let error = thrown { _ = try Database.open(path: path) }
            #expect(error?.kind == .corrupt)
            // Open failed: the connection was released and the file is what it was.
            #expect(try Data(contentsOf: URL(fileURLWithPath: path)).count == 8192)
        }
    }

    // MARK: WAL, checkpoints, readers

    @Test func aCheckpointMovesTheWalIntoTheFile() throws {
        try withFolder { folder in
            let db = try Database.open(path: folder.file())
            defer { db.close() }
            try makeTable(db)
            try db.run("INSERT INTO items(name, size) VALUES ('a', 1)")
            let result = try db.checkpoint(.passive)
            #expect(result.checkpointedFrames == result.logFrames)
            let truncated = try db.checkpoint(.truncate)
            #expect(truncated.logFrames == 0)
        }
    }

    @Test func readersSeeTheLastCommittedStateWhileAWriteIsOpen() throws {
        try withFolder { folder in
            let writer = try Database.open(path: folder.file())
            defer { writer.close() }
            try makeTable(writer)
            try writer.run("INSERT INTO items(name, size) VALUES ('base', 1)")
            let reader = try Database.open(path: folder.file(), options: .init(readOnly: true))
            defer { reader.close() }

            try writer.transaction { tx in
                try tx.run("INSERT INTO items(name, size) VALUES ('pending', 1)")
                // WAL: the reader is neither blocked nor shown the uncommitted row.
                #expect(try count(reader) == 1)
            }
            #expect(try count(reader) == 2)

            // A read snapshot stays consistent while the writer commits under it.
            try reader.transaction(.deferred) { snapshot in
                #expect(try count(snapshot) == 2)
                try writer.run("INSERT INTO items(name, size) VALUES ('later', 1)")
                #expect(try count(snapshot) == 2)
            }
            #expect(try count(reader) == 3)
        }
    }

    @Test func manyThreadsReadWhileOneWritesAndEveryCommitIsSeenWholeOrNotAtAll() async throws {
        let folder = try Folder()
        defer { folder.cleanup() }
        let path = folder.file()
        // A reader that finds the WAL index mid-update takes the write lock for an instant (SQLite's
        // own recovery step), so a writer that shares its file with live readers needs a wait budget:
        // with busy_timeout = 0 its BEGIN is refused with .busy at random (see the report).
        let writer = try Database.open(path: path, options: .init(busyTimeoutMilliseconds: 5000))
        defer { writer.close() }
        try makeTable(writer)
        // Each commit adds one row of a pair, so a torn commit would show an odd count.
        try writer.run("INSERT INTO items(name, size) VALUES ('seed-a', 1)")
        try writer.run("INSERT INTO items(name, size) VALUES ('seed-b', 1)")

        final class Tally: @unchecked Sendable {
            private let lock = NSLock()
            private var odd = 0
            private var failures: [String] = []
            private var reads = 0
            func record(count: Int64) {
                lock.lock(); defer { lock.unlock() }
                reads += 1
                if count % 2 != 0 { odd += 1 }
            }
            func fail(_ text: String) { lock.lock(); failures.append(text); lock.unlock() }
            var snapshot: (reads: Int, odd: Int, failures: [String]) {
                lock.lock(); defer { lock.unlock() }
                return (reads, odd, failures)
            }
        }
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
            func set() { lock.lock(); value = true; lock.unlock() }
        }
        let tally = Tally()
        let stop = Flag()
        let readers = 3
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let group = DispatchGroup()
            for _ in 0..<readers {
                group.enter()
                let thread = Thread {
                    defer { group.leave() }
                    do {
                        let reader = try Database.open(path: path, options: .init(readOnly: true, busyTimeoutMilliseconds: 2000))
                        defer { reader.close() }
                        while !stop.isSet {
                            guard case .integer(let n) = try reader.scalar("SELECT COUNT(*) FROM items") else { continue }
                            tally.record(count: n)
                        }
                    } catch { tally.fail("\(error)") }
                }
                thread.start()
            }
            group.enter()
            let writerThread = Thread {
                defer { stop.set(); group.leave() }
                do {
                    for i in 0..<150 {
                        try writer.transaction { tx in
                            try tx.run("INSERT INTO items(name, size) VALUES (?, 1)", [.text("a\(i)")])
                            try tx.run("INSERT INTO items(name, size) VALUES (?, 1)", [.text("b\(i)")])
                        }
                    }
                } catch { tally.fail("writer: \(error)") }
            }
            writerThread.start()
            group.notify(queue: .global()) { done.resume() }
        }
        let result = tally.snapshot
        #expect(result.failures.isEmpty, "\(result.failures)")
        #expect(result.reads > 0)
        #expect(result.odd == 0, "a reader saw half a commit")
        #expect(try count(writer) == 2 + 300)
    }

    @Test func oneConnectionSharedByManyThreadsIsSerialisedNotCorrupted() async throws {
        let folder = try Folder()
        defer { folder.cleanup() }
        let db = try Database.open(path: folder.file())
        defer { db.close() }
        try makeTable(db)
        final class Failures: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var list: [String] = []
            func add(_ text: String) { lock.lock(); list.append(text); lock.unlock() }
        }
        let failures = Failures()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let group = DispatchGroup()
            for t in 0..<4 {
                group.enter()
                let thread = Thread {
                    defer { group.leave() }
                    for i in 0..<50 {
                        do {
                            try db.run("INSERT INTO items(name, size) VALUES (?, 1)", [.text("t\(t)-\(i)")])
                            _ = try db.scalar("SELECT COUNT(*) FROM items")
                        } catch { failures.add("\(error)") }
                    }
                }
                thread.start()
            }
            group.notify(queue: .global()) { done.resume() }
        }
        #expect(failures.list.isEmpty, "\(failures.list)")
        #expect(try count(db) == 200)
    }

    // MARK: A second process

    @Test(.enabled(if: hydrangeaSQLiteTestsPython != nil, "no python3 with sqlite3 on this machine"))
    func aSecondProcessHoldingTheWriteLockIsRefusedAndReadersAreNotBlocked() async throws {
        let folder = try Folder()
        defer { folder.cleanup() }
        let path = folder.file()
        let db = try Database.open(path: path)
        defer { db.close() }
        try makeTable(db)
        try db.run("INSERT INTO items(name, size) VALUES ('base', 1)")

        // The child takes the write lock, writes a row, says "ready", and commits when told.
        let script = """
            import sqlite3, sys
            c = sqlite3.connect(sys.argv[1], timeout=0, isolation_level=None)
            c.execute("BEGIN IMMEDIATE")
            c.execute("INSERT INTO items(name, size) VALUES ('from-child', 1)")
            print("ready", flush=True)
            sys.stdin.readline()
            c.execute("COMMIT")
            c.close()
            """
        let child = Process()
        child.executableURL = URL(fileURLWithPath: try #require(hydrangeaSQLiteTestsPython))
        child.arguments = ["-c", script, path]
        let input = Pipe()
        let output = Pipe()
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        // Ours to end: a watchdog on this Process object only, cancelled below.
        let watchdog = DispatchWorkItem { if child.isRunning { child.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: watchdog)
        defer {
            watchdog.cancel()
            if child.isRunning { child.terminate() }
        }

        let ready: Bool = await withCheckedContinuation { continuation in
            final class Once: @unchecked Sendable {
                private let lock = NSLock()
                private var fired = false
                func take() -> Bool { lock.lock(); defer { lock.unlock() }; let first = !fired; fired = true; return first }
            }
            let once = Once()
            output.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                handle.readabilityHandler = nil
                if once.take() { continuation.resume(returning: String(decoding: data, as: UTF8.self).contains("ready")) }
            }
            do { try child.run() } catch {
                output.fileHandleForReading.readabilityHandler = nil
                if once.take() { continuation.resume(returning: false) }
            }
        }
        try #require(ready, "the child process did not take the lock")

        // Another process holds the write lock: this one is told so, with the typed error.
        #expect(thrown { try db.transaction(.immediate) { _ in } }?.kind == .busy)
        #expect(thrown { try db.run("INSERT INTO items(name, size) VALUES ('mine', 1)") }?.kind == .busy)
        // A reader in this process is not blocked and does not see the child's uncommitted row.
        let reader = try Database.open(path: path, options: .init(readOnly: true))
        defer { reader.close() }
        #expect(try count(reader) == 1)

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            child.terminationHandler = { _ in done.resume() }
            try? input.fileHandleForWriting.write(contentsOf: Data("go\n".utf8))
            try? input.fileHandleForWriting.close()
        }
        #expect(child.terminationStatus == 0)
        // After the child's commit this process sees its row and can write again.
        #expect(try count(db) == 2)
        try db.run("INSERT INTO items(name, size) VALUES ('mine', 1)")
        #expect(try count(db) == 3)
    }
}

#endif
