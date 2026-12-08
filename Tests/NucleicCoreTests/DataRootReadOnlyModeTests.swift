import Foundation
import GRDB
import Testing
import HydrangeaCore
import HydrangeaTestSupport
@testable import NucleicCore

@Suite("Data root read-only mode")
struct DataRootReadOnlyModeTests {
    private func root() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("read-only-root-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test func newerSchemaStillOpensForReadsAndRefusesDatabaseWrites() async throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("nucleic.sqlite").path
        do {
            let database = try GRDBMetadataStore(path: path)
            try await database.writer.write { db in
                try db.execute(sql: "INSERT INTO grdb_migrations(identifier) VALUES ('future-schema')")
            }
        }
        let marker = root.appendingPathComponent(DataRootFormatVersion.markerFileName)
        try DataRootFormatVersion.stamp(.init(version: 999, writtenBy: "future",
            writtenAt: Date()), to: marker)
        let before = try Data(contentsOf: marker)
        let verdict = DataRootFormatVersion.verdict(forDataRoot: root)
        let database = try GRDBMetadataStore(path: path, readOnly: verdict.isReadOnly)
        #expect(try await database.loadAllSessions().isEmpty)
        await #expect(throws: (any Error).self) {
            try await database.writer.write { db in
                try db.execute(sql: "CREATE TABLE forbidden (id INTEGER)")
            }
        }
        #expect(try Data(contentsOf: marker) == before)
    }

    @Test func newerRootNeverRestoresIntoPlaceEvenWithMutationsEnabled() throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("sessions/chat")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let transcript = Data("archived history\n".utf8)
        try transcript.write(to: dir.appendingPathComponent("transcript.jsonl"))
        try SessionStorageArchiver.compress(sessionDir: dir)
        let archive = SessionStorageArchiver.archiveURL(forSessionDir: dir)
        let before = try Data(contentsOf: archive)
        let marker = root.appendingPathComponent(DataRootFormatVersion.markerFileName)
        try DataRootFormatVersion.stamp(.init(version: 999, writtenBy: "future",
            writtenAt: Date()), to: marker)
        #expect(!SessionStorageArchiver.restoreForHydration(
            sessionDir: dir, mutationsEnabled: true, extract: { _, _, _ in
                Issue.record("Read-only restore must not extract into the root")
            }))
        let read = try SessionStorageArchiver.withStagedSession(
            sessionDir: dir, members: ["transcript.jsonl"]
        ) { staged in
            try Data(contentsOf: staged.appendingPathComponent("transcript.jsonl"))
        }
        #expect(read == transcript)
        #expect(try Data(contentsOf: archive) == before)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    @Test @MainActor func appStorePublishesNewerRootNoticeAndListsSessions() async throws {
        TestProcessGuards.install()
        let root = try root()
        defer {
            KnowledgeStoreManager.shared.setDataRootVerdict(.writable)
            try? FileManager.default.removeItem(at: root)
        }
        let path = root.appendingPathComponent("nucleic.sqlite").path
        let project = Project(name: "Read-only fixture", rootPath: root.path, defaultBranch: "main")
        let id = SessionID.generate()
        let transcript = root.appendingPathComponent("sessions/\(id.rawValue)/transcript.jsonl")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        do {
            let database = try GRDBMetadataStore(path: path)
            try await database.saveProject(project)
            try await database.saveSession(Session(id: id, projectID: project.id,
                backend: .claudeCode, title: "Existing chat", status: .awaitingInput,
                transcriptPath: transcript.path, createdAt: date, updatedAt: date))
        }
        let marker = root.appendingPathComponent(DataRootFormatVersion.markerFileName)
        try DataRootFormatVersion.stamp(.init(version: 999, writtenBy: "future",
            writtenAt: date), to: marker)
        let before = try Data(contentsOf: marker)
        let database = try GRDBMetadataStore(path: path, readOnly: true)
        let store = AppStore(database: database, worktrees: GitWorktreeManager(),
            transcriptsDir: root.appendingPathComponent("sessions")) { _ in
            ScriptedBackend { _, _ in }
        }
        #expect(store.dataRootVerdict.isReadOnly)
        #expect(store.dataRootReadOnlyNotice == store.dataRootVerdict.notice)
        await store.loadProjects()
        await store.loadSessions(deferringStartupMaintenance: true)
        #expect(store.summaries.contains { $0.id == id })
        await #expect(throws: DataRootReadOnlyError.self) {
            _ = try await store.createSession(in: project, title: "Refused",
                useWorktree: false, startRun: false)
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("sessions").path))
        #expect(try Data(contentsOf: marker) == before)
    }

    // MARK: - Read-only hydration, refused sends, and direct maintenance sweeps

    /// One persisted chat (three transcript events) in a data root, opened by an `AppStore` over a
    /// read-only database when `readOnly`. `archived` packs the chat's directory away first, the
    /// way a long-idle chat sits on disk; `retentionExpired` additionally archives the row.
    @MainActor private struct Fixture {
        let root: URL
        let store: AppStore
        let database: GRDBMetadataStore
        let id: SessionID
        let sessionDir: URL
        let transcript: URL
        let expectedKinds: [AgentEvent.Kind]
        let marker: URL
        let markerBytes: Data
        var archive: URL { SessionStorageArchiver.archiveURL(forSessionDir: sessionDir) }
        var sessions: URL { root.appendingPathComponent("sessions") }
    }

    @MainActor private func makeFixture(
        archived: Bool, readOnly: Bool = true, retentionExpired: Bool = false
    ) async throws -> Fixture {
        TestProcessGuards.install()
        let root = try root()
        let path = root.appendingPathComponent("nucleic.sqlite").path
        let project = Project(name: "Read-only fixture", rootPath: root.path, defaultBranch: "main")
        let id = SessionID.generate()
        let sessionDir = root.appendingPathComponent("sessions/\(id.rawValue)")
        let transcript = sessionDir.appendingPathComponent("transcript.jsonl")
        let date = Date(timeIntervalSince1970: 1_700_000_000)

        let writer = try TranscriptWriter(
            url: transcript,
            header: SessionHeader(sessionID: id, backend: .claudeCode, worktree: root.path,
                createdAt: date))
        for index in 1...3 {
            try await writer.append(AgentEvent(
                sessionID: id, seq: 0, at: date, backend: .claudeCode, nativeType: nil,
                kind: .assistantText(TextChunk(
                    messageID: "m\(index)", text: "history \(index)", isPartial: false))))
        }
        try await writer.close()
        let expected = try TranscriptReader(url: transcript).read().events
        #expect(expected.count == 3)
        if archived { try SessionStorageArchiver.compress(sessionDir: sessionDir) }

        do {
            let seed = try GRDBMetadataStore(path: path)
            try await seed.saveProject(project)
            try await seed.saveSession(Session(id: id, projectID: project.id,
                backend: .claudeCode, title: "Existing chat", status: .awaitingInput,
                lastSeq: 3, transcriptPath: transcript.path,
                archived: retentionExpired, archivedAt: retentionExpired ? date : nil,
                createdAt: date, updatedAt: date))
        }
        let marker = root.appendingPathComponent(DataRootFormatVersion.markerFileName)
        if readOnly {
            try DataRootFormatVersion.stamp(.init(version: 999, writtenBy: "future",
                writtenAt: date), to: marker)
        }
        let database = try GRDBMetadataStore(path: path, readOnly: readOnly)
        let store = AppStore(database: database, worktrees: GitWorktreeManager(),
            transcriptsDir: root.appendingPathComponent("sessions")) { _ in
            ScriptedBackend { _, _ in }
        }
        #expect(store.dataRootVerdict.isReadOnly == readOnly)
        await store.loadProjects()
        await store.loadSessions(deferringStartupMaintenance: true)
        return Fixture(
            root: root, store: store, database: database, id: id, sessionDir: sessionDir,
            transcript: transcript, expectedKinds: expected.map(\.kind), marker: marker,
            markerBytes: (try? Data(contentsOf: marker)) ?? Data())
    }

    @Test @MainActor func liveChatHydratesReadOnlyWithFullHistoryAndIsNeverWritten() async throws {
        let f = try await makeFixture(archived: false)
        defer { try? FileManager.default.removeItem(at: f.root) }
        let before = try Data(contentsOf: f.transcript)

        let history = await f.store.liveTranscript(f.id)
        #expect(history.map(\.kind) == f.expectedKinds)
        #expect(f.store.hasControllerForTesting(f.id))
        #expect(try Data(contentsOf: f.transcript) == before)
        #expect(try Data(contentsOf: f.marker) == f.markerBytes)
    }

    @Test @MainActor func hydratedReadOnlyChatRefusesEverySendWithTheTypedError() async throws {
        let f = try await makeFixture(archived: false)
        defer { try? FileManager.default.removeItem(at: f.root) }
        _ = await f.store.liveTranscript(f.id)
        let before = try Data(contentsOf: f.transcript)
        let notice = try #require(f.store.dataRootReadOnlyNotice)

        await #expect(throws: DataRootReadOnlyError.self) {
            try await f.store.sendInput(f.id, AgentInput(text: "hello"))
        }
        f.store.lastError = nil
        await f.store.sendToSession(f.id, "hello")
        #expect(f.store.lastError == notice)
        f.store.lastError = nil
        await f.store.sendToOpenSession("hello")
        #expect(f.store.lastError == notice)

        // The refusals left the chat as it was: same record, same bytes.
        #expect(await f.store.liveSnapshot(f.id)?.session.lastSeq == 3)
        #expect(try Data(contentsOf: f.transcript) == before)
        #expect(try Data(contentsOf: f.marker) == f.markerBytes)
    }

}
