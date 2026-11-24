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

/// `<tmp>/nucleic-refusal-<uuid>/`, holding an unusable root and, for the "usable again" case, an
/// ordinary `sessions/` root (whose work directory is created beside it, inside `base`).
private struct RefusalFixture {
    let base: URL

    init() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-refusal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    func root(_ name: String) throws -> URL {
        let root = base.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    func cleanup() { Archiver.removeCopy(base) }
}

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

    @Test func anArchiveOnlySessionPreparesWithTheReasonNotAnEmptyHistory() async throws {
        let fixture = try RefusalFixture()
        defer { fixture.cleanup() }
        let root = try fixture.root(unusableRootName())
        let session = try await ArchivedSession.make(in: root)
        let archived = try Data(contentsOf: session.archive)
        let rootBefore = entries(root)
        let baseBefore = entries(fixture.base)

        // Switch off (the staged restore) and on (the transactional unpack): both refuse.
        for (label, defaults) in [("off", offDefaults()), ("on", onDefaults())] {
            let prepared = await prepare(session, defaults: defaults)
            #expect(prepared.storageUnavailableReason == workDirectoryExplanation, "\(label)")
            #expect(prepared.storageUnavailableReason != nil, "\(label)")
            #expect(prepared.events.isEmpty, "\(label)")
            #expect(prepared.storageFault == nil, "\(label)")
            // The install guard: no controller, so no writer that could create `<root>/<id>/`.
            #expect(!AppStore.mayInstallController(for: prepared), "\(label)")
            #expect(try Data(contentsOf: session.archive) == archived, "\(label): the archive changed")
            #expect(!exists(session.dir), "\(label): a session directory was created")
            #expect(entries(root) == rootBefore, "\(label): \(entries(root).sorted())")
            #expect(entries(fixture.base) == baseBefore, "\(label): \(entries(fixture.base).sorted())")
        }

        // The archiver's own answer, and the Boolean entry point built on it.
        let report = Archiver.restoreForHydrationReporting(sessionDir: session.dir, mutationsEnabled: false)
        #expect(report == .failed(reason: workDirectoryExplanation ?? ""))
        #expect(!Archiver.restoreForHydration(sessionDir: session.dir, mutationsEnabled: false))
        #expect(try Data(contentsOf: session.archive) == archived)
    }

    @Test func theSameArchivePreparesNormallyOnceTheRootIsUsable() async throws {
        let fixture = try RefusalFixture()
        defer { fixture.cleanup() }
        let unusable = try fixture.root(unusableRootName())
        let original = try await ArchivedSession.make(in: unusable)
        let archived = try Data(contentsOf: original.archive)
        #expect(await prepare(original, defaults: offDefaults()).storageUnavailableReason != nil)

        // The same archive in a root with a usable sibling (Chat Storage moved into a folder).
        let usable = try fixture.root("sessions")
        let moved = ArchivedSession(id: original.id, root: usable, eventCount: original.eventCount)
        try FileManager.default.copyItem(at: original.archive, to: moved.archive)

        let prepared = await prepare(moved, defaults: offDefaults())
        #expect(prepared.storageUnavailableReason == nil)
        #expect(prepared.storageFault == nil)
        #expect(prepared.events.count == moved.eventCount)
        #expect(AppStore.mayInstallController(for: prepared))
        #expect(exists(moved.transcript))
        // The staged restore (switch off) never touches the archive.
        #expect(try Data(contentsOf: moved.archive) == archived)
        #expect(Archiver.restoreForHydrationReporting(sessionDir: moved.dir, mutationsEnabled: false) == .present)
    }

    @Test func aSessionWithNeitherDirectoryNorArchiveIsAbsentNotFailed() throws {
        let fixture = try RefusalFixture()
        defer { fixture.cleanup() }
        let root = try fixture.root(unusableRootName())
        let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        #expect(Archiver.restoreForHydrationReporting(sessionDir: dir, mutationsEnabled: false) == .absent)
        #expect(Archiver.restoreForHydrationReporting(sessionDir: dir, mutationsEnabled: true) == .absent)
        #expect(entries(root).isEmpty)
    }

    @Test func reconcileOfADirectoryBesideAnArchiveRecordsNothing() async throws {
        let fixture = try RefusalFixture()
        defer { fixture.cleanup() }
        let root = try fixture.root(unusableRootName())
        let session = try await ArchivedSession.make(in: root, keepDirectory: true)
        let archived = try Data(contentsOf: session.archive)
        let membersBefore = try Archiver.archiveMemberList(of: session.dir)
        let rootBefore = entries(root)

        let report = Archiver.$mutationsOverride.withValue(true) {
            Archiver.reconcile(sessionDir: session.dir, scope: .full)
        }
        #expect(report.state == .both)
        #expect(report.applied.isEmpty, "\(report.applied)")
        #expect(report.pending.isEmpty, "\(report.pending)")
        #expect(report.failures.isEmpty, "\(report.failures)")
        #expect(report.quarantined.isEmpty)
        // No quarantine index (so nothing keeps the session out of maintenance later).
        #expect(!SessionStorageQuarantineIndex.contains(sessionID: session.id.rawValue, sessionsRoot: root))
        #expect(!exists(SessionStorageQuarantineIndex.directory(sessionsRoot: root)))
        // A compress of the same session reconciles the same way and stops there (both copies).
        try Archiver.$mutationsOverride.withValue(true) {
            try Archiver.compress(sessionDir: session.dir)
        }
        #expect(!exists(SessionStorageQuarantineIndex.directory(sessionsRoot: root)))
        #expect(entries(root) == rootBefore, "\(entries(root).sorted())")
        #expect(try Data(contentsOf: session.archive) == archived)
        #expect(try Archiver.archiveMemberList(of: session.dir) == membersBefore)
    }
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

    @Test func onePassOverSeveralSessionsOfAnUnusableRootAttemptsAtMostOneAndWritesNothing() async throws {
        let chats = try await makeChats(count: 3)
        defer { chats.repo.cleanup() }
        let store = try await chats.relaunch()
        chats.clock.set(chats.t0.addingTimeInterval(8 * 86_400))
        await store.scanSessionStorageIntegrity()
        let sessions = try await store.database.loadAllSessions()
            .filter { chats.sessionIDs.contains($0.id) }
        #expect(sessions.count == 3)
        // Every one of them is eligible, so a pass without the per-root refusal would start three.
        for session in sessions {
            #expect(store.eligibleSessionStorageDirectory(for: session, transferring: []) != nil,
                    "\(session.id.rawValue) is not eligible")
        }
        let rootBefore = entries(chats.transcriptsDir)
        var transcriptsBefore: [SessionID: Data] = [:]
        for id in chats.sessionIDs {
            transcriptsBefore[id] = try Data(contentsOf: chats.dir(id).appendingPathComponent("transcript.jsonl"))
        }

        let progress = await SessionStorageSettings.withDefaults(onDefaults()) {
            await store.sweepCompressibleSessionStorage(interval: 1)
        }
        #expect(progress.started <= 1, "started \(progress.started)")
        try? await Task.sleep(for: .milliseconds(500))

        // Nothing written: no quarantine index, no archive, no state change per session.
        #expect(!exists(SessionStorageQuarantineIndex.directory(sessionsRoot: chats.transcriptsDir)))
        #expect(entries(chats.transcriptsDir) == rootBefore, "\(entries(chats.transcriptsDir).sorted())")
        for id in chats.sessionIDs {
            #expect(exists(chats.dir(id)))
            #expect(!exists(chats.archive(id)))
            #expect(!store.storageQuarantinedSessions.contains(id))
            #expect(try Data(contentsOf: chats.dir(id).appendingPathComponent("transcript.jsonl"))
                == transcriptsBefore[id])
        }
    }
}
