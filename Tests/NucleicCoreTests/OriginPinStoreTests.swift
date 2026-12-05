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

    /// A pin round-trips through the store with every field; a second `push-and-fetch` pin of the project (another name)
    /// replaces the first, while `fetch-only` pins are allowed beside it; the partial unique index refuses a raw second
    /// push-and-fetch row. Fails with the delete-first step removed from `saveRemotePin` (the save throws on the unique
    /// index) or with the unique index removed from the migration (the raw insert succeeds).
    @Test(.timeLimit(.minutes(2))) func aPinRoundTripsAndAProjectHasOnePushPin() async throws {
        let (folder, path) = try scratchDatabase()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let store = try GRDBMetadataStore(path: path)
        let project = Project(name: "Pinned", rootPath: folder + "/p", defaultBranch: "main", createdAt: storeNow())
        try await store.saveProject(project)
        var first = pin(project, url: "https://example.invalid/o/r.git")
        first.pushURL = "ssh://git@example.invalid/o/r.git"
        first.lfsURL = "https://lfs.example.invalid/o/r"
        first.lfsPushURL = "https://lfs.example.invalid/o/r-push"
        first.source = .peer
        first.sourceDeviceID = "device-b"
        try await store.saveRemotePin(first)
        #expect(try await store.remotePins(projectID: project.id) == [first])

        let second = pin(project, name: "upstream", url: "https://other.example.invalid/o/r.git")
        try await store.saveRemotePin(second)
        #expect(try await store.remotePins(projectID: project.id) == [second], "a second push-and-fetch pin replaces the first")

        let forkA = pin(project, name: "fork-a", role: .fetchOnly, url: "https://fork-a.example.invalid/o/r.git")
        let forkB = pin(project, name: "fork-b", role: .fetchOnly, url: "https://fork-b.example.invalid/o/r.git")
        try await store.saveRemotePin(forkA)
        try await store.saveRemotePin(forkB)
        #expect(try await store.remotePins(projectID: project.id).map(\.name) == ["fork-a", "fork-b", "upstream"])

        // An upsert by (project, name) changes the row in place.
        var edited = second
        edited.fetchURL = "https://edited.example.invalid/o/r.git"
        edited.source = .edited
        try await store.saveRemotePin(edited)
        #expect(try await store.allRemotePins().filter { $0.name == "upstream" } == [edited])

        // The unique index itself: a raw second push-and-fetch row is refused.
        var refused = false
        do {
            try await store.writer.write { db in
                try db.execute(
                    sql: """
                        INSERT INTO project_remote_pin (project_id, name, role, fetch_url, source, confirmed_at, confirmed_on_device_id)
                        VALUES (?, 'raw', 'push-and-fetch', 'https://raw.example.invalid/x', 'confirmed', 0, 'd')
                        """,
                    arguments: [project.id.rawValue])
            }
        } catch {
            refused = true
        }
        #expect(refused, "the unique index let a second push-and-fetch row in")
    }

    /// Deleting the project deletes its pins (`ON DELETE CASCADE`, with foreign keys on), and only its own. Fails with
    /// `ON DELETE CASCADE` removed from the migration (proof row R22).
    @Test(.timeLimit(.minutes(2))) func deletingTheProjectDeletesItsPins() async throws {
        let (folder, path) = try scratchDatabase()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let store = try GRDBMetadataStore(path: path)
        let doomed = Project(name: "Doomed", rootPath: folder + "/a", defaultBranch: "main", createdAt: storeNow())
        let kept = Project(name: "Kept", rootPath: folder + "/b", defaultBranch: "main", createdAt: storeNow())
        try await store.saveProject(doomed)
        try await store.saveProject(kept)
        try await store.saveRemotePin(pin(doomed, url: "https://example.invalid/a.git"))
        try await store.saveRemotePin(pin(kept, url: "https://example.invalid/b.git"))
        try await store.deleteProject(id: doomed.id)
        #expect(try await store.remotePins(projectID: doomed.id).isEmpty)
        #expect(try await store.allRemotePins().map(\.projectID) == [kept.id])
        try await store.deleteRemotePins(projectID: kept.id)
        #expect(try await store.allRemotePins().isEmpty)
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
