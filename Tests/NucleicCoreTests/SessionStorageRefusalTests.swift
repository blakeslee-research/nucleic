import Foundation
import HydrangeaCore
import Testing

@testable import NucleicCore

// What happens to archived chats and to storage maintenance when a sessions root has NO usable
// private work directory beside it (`SessionStorageWorkDirectory`): every archive operation is
// refused with `ArchiveError.workDirectoryUnavailable`. A refused restore must not look like an
// empty chat, must install no controller (whose writer would create `<root>/<id>/` and hide the
// archive), and must keep the archive byte-identical; the maintenance pass and reconcile must
// treat the refusal as "this root cannot be archived now" and write nothing.
//
// The unusable root is a directory whose name is 250 characters long: its sibling's name
// (`.` + 250 + `.nucleic-work`) is longer than a file name may be, on any volume.
//
// The archive-mutation switch is pinned through `SessionStorageSettings.withDefaults` or the
// archiver's task-local `mutationsOverride`, never through `UserDefaults.standard`.

private typealias Archiver = SessionStorageArchiver

private func offDefaults() -> UserDefaults { EphemeralDefaults() }

private func onDefaults() -> UserDefaults {
    let defaults = EphemeralDefaults()
    defaults.set(true, forKey: SessionStorageSettings.archiveMutationsKey)
    return defaults
}

private let workDirectoryExplanation =
    SessionStorageArchiver.ArchiveError.workDirectoryUnavailable.errorDescription

private func systemTar(_ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: FileManager.default.isExecutableFile(
        atPath: "/usr/bin/tar") ? "/usr/bin/tar" : "/bin/tar")
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw Archiver.ArchiveError.tarFailed(status: process.terminationStatus, stderr: "")
    }
}

private func entries(_ url: URL) -> Set<String> {
    Set((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [])
}

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

private func unusableRootName() -> String { String(repeating: "s", count: 250) }

/// One session that exists only as `<root>/<id>.tar.gz`, written by the system tar (so no
/// archiver operation has run on the root) from a real transcript of `eventCount` events.
private struct ArchivedSession {
    let id: SessionID
    let root: URL
    let eventCount: Int

    var dir: URL { root.appendingPathComponent(id.rawValue, isDirectory: true) }
    var transcript: URL { dir.appendingPathComponent("transcript.jsonl") }
    var archive: URL { Archiver.archiveURL(forSessionDir: dir) }

    static func make(in root: URL, keepDirectory: Bool = false) async throws -> ArchivedSession {
        let session = ArchivedSession(
            id: SessionID(rawValue: UUID().uuidString), root: root, eventCount: 2)
        let header = SessionHeader(
            sessionID: session.id, backend: .claudeCode, worktree: "/tmp/wt",
            createdAt: Date(timeIntervalSince1970: 1_750_000_000))
        let writer = try TranscriptWriter(url: session.transcript, header: header)
        for seq in 1...UInt64(session.eventCount) {
            _ = try await writer.append(AgentEvent(
                sessionID: session.id, seq: seq, at: Date(timeIntervalSince1970: 1_750_000_000),
                backend: .claudeCode, nativeType: "assistant",
                kind: .assistantText(TextChunk(messageID: "m\(seq)", text: "reply \(seq)", isPartial: false))))
        }
        try await writer.close()
        try Data("{}".utf8).write(to: session.dir.appendingPathComponent("claude-home.json"))
        try systemTar(["-czf", session.archive.path, "-C", root.path, session.id.rawValue])
        if !keepDirectory { try FileManager.default.removeItem(at: session.dir) }
        return session
    }
}

private func prepare(_ session: ArchivedSession, defaults: UserDefaults) async -> AppStore.PreparedSession {
    await SessionStorageSettings.withDefaults(defaults) {
        AppStore.prepareSession(
            AppStore.SessionPreparationPool.Item(id: session.id, path: session.transcript.path),
            calendar: Calendar(identifier: .gregorian))
    }
}

@Suite("Session storage — a root with no usable work directory")
struct SessionStorageRefusalTests {

}

/// The `AppStore` side: the install of a prepared session and the maintenance pass.
@MainActor
@Suite("Session storage — refusal in the AppStore", .serialized, .isolatedContainerSettings)
struct SessionStorageRefusalAppStoreTests {
    private func waitFor(_ condition: @escaping () -> Bool, timeoutMs: Int = 3000) async {
        var elapsed = 0
        while !condition() && elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
    }

    /// Finished chats under `<repo container>/<250 s>/`, idle since `t0`, and what a relaunch needs.
    private struct Chats {
        let repo: GitTestRepo
        let dbPath: String
        let transcriptsDir: URL
        let sessionIDs: [SessionID]
        let clock: LockedBox<Date>
        let t0: Date
        let worktrees: GitWorktreeManager
        let makeBackend: @Sendable (Session) -> any AgentBackend

        func dir(_ id: SessionID) -> URL {
            transcriptsDir.appendingPathComponent(id.rawValue, isDirectory: true)
        }
        func archive(_ id: SessionID) -> URL { URL(fileURLWithPath: dir(id).path + ".tar.gz") }

        @MainActor func relaunch() async throws -> AppStore {
            let store = AppStore(
                database: try GRDBMetadataStore(path: dbPath), worktrees: worktrees,
                transcriptsDir: transcriptsDir, now: { clock.get() }, backendFactory: makeBackend)
            await store.loadProjects()
            await store.loadSessions()
            return store
        }
    }

    private func makeChats(count: Int) async throws -> Chats {
        let repo = try await GitTestRepo()
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent(unusableRootName()), isDirectory: true)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = LockedBox(t0)
        let worktrees = GitWorktreeManager(now: { clock.get() })
        let makeBackend: @Sendable (Session) -> any AgentBackend = { session in
            ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: session.worktreePath ?? "",
                    toolNames: [])))
                e.emit(.assistantText(TextChunk(messageID: "a", text: "Done.", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        let db = try GRDBMetadataStore(path: dbPath)
        var ids: [SessionID] = []
        do {
            let store = AppStore(
                database: db, worktrees: worktrees,
                transcriptsDir: transcriptsDir, now: { clock.get() }, backendFactory: makeBackend)
            let project = try #require(await store.addProject(
                name: "demo", rootPath: repo.root, defaultBranch: "main"))
            for index in 0..<count {
                let id = try await store.createSession(in: project, title: "idle \(index)", prompt: "go")
                await waitFor { store.summaries.first { $0.id == id }?.status == .awaitingInput }
                await waitFor { store.summaries.first { $0.id == id }?.disposition == .completed }
                ids.append(id)
            }
        }
        for id in ids {
            var stored = try #require(await db.loadSession(id: id))
            stored.updatedAt = t0
            try await db.saveSession(stored)
        }
        return Chats(
            repo: repo, dbPath: dbPath, transcriptsDir: transcriptsDir, sessionIDs: ids,
            clock: clock, t0: t0, worktrees: worktrees, makeBackend: makeBackend)
    }

    @Test func anUnrestorableArchiveKeepsItsRowInstallsNoControllerAndSurfacesTheReason() async throws {
        let chats = try await makeChats(count: 1)
        defer { chats.repo.cleanup() }
        let id = try #require(chats.sessionIDs.first)
        // Pack it the way an earlier build (with a usable root) would have left it.
        try systemTar(["-czf", chats.archive(id).path, "-C", chats.transcriptsDir.path, id.rawValue])
        try FileManager.default.removeItem(at: chats.dir(id))
        let archived = try Data(contentsOf: chats.archive(id))

        let store = try await chats.relaunch()
        store.openSessionID = id
        await waitFor { store.lastErrorSessionID == id }
        #expect(store.lastError == workDirectoryExplanation)
        #expect(store.lastErrorSessionID == id)
        #expect(store.summaries.contains { $0.id == id }, "the row was dropped")
        #expect(!store.hasControllerForTesting(id))
        // Nothing created the session directory, and the archive is untouched.
        try? await Task.sleep(for: .milliseconds(200))
        #expect(!exists(chats.dir(id)))
        #expect(try Data(contentsOf: chats.archive(id)) == archived)
        #expect(!exists(SessionStorageQuarantineIndex.directory(sessionsRoot: chats.transcriptsDir)))
    }

}
