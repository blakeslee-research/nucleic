import Foundation
import GRDB
import HydrangeaProtocol
import Testing

@testable import NucleicCore

// H3 landing 1b, the origin pin (plan section 4): the `project_remote_pin` table (migration v58), the one push-and-fetch pin
// per project, the cascade, and the rule that no password is ever stored. A password in a fixture is the marker below; the
// assertions compare a precomputed Boolean, so a failure prints a Boolean and never the value. Databases live in a fresh
// temporary folder (or in memory); projects of the app-level tests are made by `GitTestRepo(controlled: true)` under the
// redirected control base and removed with their fixture.

#if DEBUG && !os(Windows)

private let storeMarker = "PIN-FIXTURE-NOT-A-SECRET"

private func storeNow() -> Date { Date(timeIntervalSince1970: 1_700_000_000) }

@Suite("Origin pin: the store", .serialized, .hostGitTestTrust)
struct OriginPinStoreTests {
    init() {
        TestProcessGuards.install()
    }

    private func scratchDatabase() throws -> (folder: String, path: String) {
        let folder = NSTemporaryDirectory() + "/nucleic-tests-pin-store-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return (folder, folder + "/nucleic.sqlite")
    }

    private func pin(_ project: Project, name: String = "origin", role: HostGitOriginPin.Role = .pushAndFetch, url: String)
        -> HostGitOriginPin
    {
        HostGitOriginPin(
            projectID: project.id, name: name, role: role, fetchURL: url, pushURL: nil, lfsURL: nil, lfsPushURL: nil,
            source: .confirmed, sourceDeviceID: nil, confirmedAt: Date(timeIntervalSince1970: 1_700_000_000.5),
            confirmedOnDeviceID: "device-a")
    }

    /// The migration adds the table to a database that already holds projects: the database is migrated by the real
    /// migrator, the table and its migration record are removed (the state an older build left), and a second open runs v58
    /// again over the populated database: the table exists, the project is intact. Fails with the `v58-project-remote-pin`
    /// block removed from the migrator (GRDBMetadataStore.swift): the table is missing after the reopen.
    @Test(.timeLimit(.minutes(2))) func theMigrationAddsTheTableToAnExistingDatabase() async throws {
        let (folder, path) = try scratchDatabase()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let project = Project(name: "Migrated", rootPath: folder + "/p", defaultBranch: "main", createdAt: storeNow())
        do {
            let store = try GRDBMetadataStore(path: path)
            try await store.saveProject(project)
            try await store.saveRemotePin(pin(project, url: "https://example.invalid/o/r.git"))
        }
        do {
            let queue = try DatabaseQueue(path: path)
            try await queue.write { db in
                try db.execute(sql: "DROP TABLE project_remote_pin")
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v58-project-remote-pin'")
            }
        }
        let reopened = try GRDBMetadataStore(path: path)
        let tables = try await reopened.writer.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'project_remote_pin'")
        }
        #expect(tables == ["project_remote_pin"])
        #expect(try await reopened.loadProjects().map(\.id) == [project.id], "the project is intact")
        #expect(try await reopened.allRemotePins().isEmpty)
    }

    /// No password is ever stored: the sheet's confirmation refuses an address with one (with M105's text, naming the
    /// address without it), and a clone of such an address stores the password-free form; every column of every row is
    /// checked for the marker. Fails with `problem(with:)` skipped in `confirmOriginPin` (proof row R21: the password
    /// is stored), or with `recordOriginPin` storing its argument as it is.
    @MainActor
    @Test(.timeLimit(.minutes(2))) func aPasswordIsNeverStored() async throws {
        let repo = try await GitTestRepo(controlled: true)
        let (folder, path) = try scratchDatabase()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let database = try GRDBMetadataStore(path: path)
        let store = AppStore(
            database: database, worktrees: GitWorktreeManager(),
            transcriptsDir: URL(fileURLWithPath: folder + "/sessions", isDirectory: true), now: storeNow
        ) { _ in ScriptedBackend { _, _ in } }
        let project = try #require(await store.addProject(name: "Secretive", rootPath: repo.root, defaultBranch: "main"))
        #expect(store.originPinApplies(to: project), "the fixture project must be one the pin governs")

        let withPassword = "https://u:\(storeMarker)@example.invalid/o/r.git"
        let stripped = "https://u@example.invalid/o/r.git"
        let accepted = await store.confirmOriginPin(projectID: project.id, address: withPassword, lfsOffer: nil)
        #expect(!accepted, "an address with a password was confirmed")
        #expect(store.lastError == HostGitNoticeTexts.pinProblem(.carriesPassword, withoutPassword: stripped))
        #expect(try await database.allRemotePins().isEmpty)

        await store.recordPinOfClonedProject(project, address: withPassword, source: .clone, sourceDeviceID: nil)
        let stored = try #require(try await database.remotePins(projectID: project.id).first)
        #expect(stored.fetchURL == stripped)
        #expect(stored.source == .clone)
        let columns = try await database.writer.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM project_remote_pin").flatMap { row in
                row.columnNames.map { (row[$0] as DatabaseValue).description }
            }
        }
        let leaked = columns.contains { $0.contains(storeMarker) }
        #expect(!leaked, "a password reached the database")
        let shown = [store.lastError ?? "", HostGitNoticeTexts.pinProblem(.carriesPassword, withoutPassword: withPassword)]
        let shownLeaked = shown.contains { $0.contains(storeMarker) }
        #expect(!shownLeaked, "a password reached a text")

        // A clean address is confirmed and replaces the clone's pin (source `edited`), the registry follows.
        let ok = await store.confirmOriginPin(projectID: project.id, address: stripped, lfsOffer: nil)
        #expect(ok)
        #expect(try await database.remotePins(projectID: project.id).first?.source == .edited)
        #expect(store.originPin(for: project)?.fetchURL == stripped)
        HostGitOriginPinRegistry.shared.remove(projectID: project.id)
    }
}

#endif
