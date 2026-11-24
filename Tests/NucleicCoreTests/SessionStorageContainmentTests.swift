import Foundation
import Testing
import HydrangeaCore
import HydrangeaMesh
import HydrangeaNode
import HydrangeaTransfer
import HydrangeaTestSupport

@testable import NucleicCore

// The containment for docs/INCIDENT_2026-10-23_CANARY_JETSAM.md D1-D3: with
// `nucleic.sessionStorage.archiveMutations` off (the default) nothing rewrites, consumes or
// replaces a session archive, and archived chats stay readable through staged extraction.
//
// Every test pins the switch through `SessionStorageSettings.withDefaults` (task-local) or the
// archiver's explicit `mutationsEnabled:` parameter rather than `UserDefaults.standard`, so a
// concurrently running suite that opts the process-wide setting on (the AppStore mutation tests
// do) can't flip it under these.

private func offDefaults() -> UserDefaults { EphemeralDefaults() }

private func onDefaults() -> UserDefaults {
    let defaults = EphemeralDefaults()
    defaults.set(true, forKey: SessionStorageSettings.archiveMutationsKey)
    return defaults
}

private func runSystemTar(_ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: FileManager.default.isExecutableFile(
        atPath: "/usr/bin/tar") ? "/usr/bin/tar" : "/bin/tar")
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw SessionStorageArchiver.ArchiveError.tarFailed(
            status: process.terminationStatus, stderr: "")
    }
}

/// Removes a scratch `sessions/` root and the private work directory the archiver keeps
/// beside it (the work directory is never removed by the archiver itself).
func removeScratchRoot(_ root: URL) {
    let work = SessionStorageWorkDirectory.url(forSessionsRoot: root)
    try? FileManager.default.removeItem(at: root)
    if let work { try? FileManager.default.removeItem(at: work) }
}

/// The archiver's own read path, with the settings switch out of the picture.
@Suite("Session storage containment — archiver reads")
struct SessionStorageContainmentArchiverTests {
    private struct Boom: Error {}

    /// A scratch `sessions/` root holding one packed session: transcript, a render sidecar and
    /// an agent home with a dotfile.
    private func makePackedSession() throws -> (root: URL, dir: URL, archive: URL, transcript: Data) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-containment-\(UUID().uuidString)", isDirectory: true)
        let dir = root.appendingPathComponent("AAAAAAAA-2222-3333-4444-555555555555", isDirectory: true)
        let home = dir.appendingPathComponent("claude-home/projects/cwd", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let transcript = Data("{\"header\":true}\n{\"seq\":1}\n{\"seq\":2}\n".utf8)
        try transcript.write(to: dir.appendingPathComponent("transcript.jsonl"))
        try Data("render".utf8).write(to: dir.appendingPathComponent("transcript.render"))
        try Data("native".utf8).write(to: home.appendingPathComponent("backend.jsonl"))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("claude-home/.claude.json"))
        // Packed by the unmodified mutation code: only the archive and the read path are under test.
        try SessionStorageArchiver.compress(sessionDir: dir)
        let archive = SessionStorageArchiver.archiveURL(forSessionDir: dir)
        #expect(SessionStorageArchiver.isArchived(sessionDir: dir))
        return (root, dir, archive, transcript)
    }

    private func stagingLeftovers(in root: URL) -> [String] {
        let inRoot = ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0.hasPrefix(".") && ($0.hasSuffix(".read") || $0.hasSuffix(".restore")) }
        // Scratch and staging now live in the private work directory beside the root: whatever it
        // still holds after an operation is a leftover too.
        let inWork = SessionStorageWorkDirectory.url(forSessionsRoot: root).map {
            ((try? FileManager.default.contentsOfDirectory(atPath: $0.path)) ?? [])
                .map { ".work/" + $0 }
        } ?? []
        return inRoot + inWork
    }

    @Test func stagedReadExtractsWholeSessionAndLeavesArchiveByteIdentical() throws {
        let fixture = try makePackedSession()
        defer { removeScratchRoot(fixture.root) }
        let before = try Data(contentsOf: fixture.archive)

        let seen = try SessionStorageArchiver.withStagedSession(sessionDir: fixture.dir) { staged in
            #expect(staged.deletingLastPathComponent().lastPathComponent
                == ".\(fixture.dir.lastPathComponent).read")
            #expect(!FileManager.default.fileExists(atPath: fixture.dir.path))
            return (
                try Data(contentsOf: staged.appendingPathComponent("transcript.jsonl")),
                try Data(contentsOf: staged.appendingPathComponent("claude-home/.claude.json")),
                try Data(contentsOf: staged.appendingPathComponent(
                    "claude-home/projects/cwd/backend.jsonl")))
        }
        #expect(seen.0 == fixture.transcript)
        #expect(seen.1 == Data("{}".utf8))
        #expect(seen.2 == Data("native".utf8))
        // Neither copy was touched: the canonical directory never appeared, the archive is the
        // same bytes, and the staging directory was cleaned up.
        #expect(!FileManager.default.fileExists(atPath: fixture.dir.path))
        #expect(try Data(contentsOf: fixture.archive) == before)
        #expect(stagingLeftovers(in: fixture.root).isEmpty)
    }

    @Test func stagedReadOfOneMemberExtractsOnlyThatMember() throws {
        let fixture = try makePackedSession()
        defer { removeScratchRoot(fixture.root) }
        let before = try Data(contentsOf: fixture.archive)

        let read = try SessionStorageArchiver.withStagedSession(
            sessionDir: fixture.dir, members: ["transcript.jsonl"]
        ) { staged in
            #expect(!FileManager.default.fileExists(
                atPath: staged.appendingPathComponent("claude-home").path))
            return try Data(contentsOf: staged.appendingPathComponent("transcript.jsonl"))
        }
        #expect(read == fixture.transcript)
        #expect(try Data(contentsOf: fixture.archive) == before)
        #expect(!FileManager.default.fileExists(atPath: fixture.dir.path))
    }

    @Test func stagedReadOfAMissingMemberThrowsAndKeepsTheArchive() throws {
        let fixture = try makePackedSession()
        defer { removeScratchRoot(fixture.root) }
        let before = try Data(contentsOf: fixture.archive)

        #expect(throws: (any Error).self) {
            try SessionStorageArchiver.withStagedSession(
                sessionDir: fixture.dir, members: ["no-such-file"]
            ) { _ in () }
        }
        #expect(try Data(contentsOf: fixture.archive) == before)
        #expect(stagingLeftovers(in: fixture.root).isEmpty)
    }

    @Test func crashMidExtractionLeavesTheArchiveIntactAndNoCanonicalDirectory() throws {
        let fixture = try makePackedSession()
        defer { removeScratchRoot(fixture.root) }
        let before = try Data(contentsOf: fixture.archive)

        // Extract for real, then die before anything is validated or handed out — the shape of a
        // kill or ENOSPC between tar and the caller.
        let dying: SessionStorageArchiver.StagingExtractor = { archive, staging, members in
            try runSystemTar(["-xpzf", archive.path, "-C", staging.path] + members)
            throw Boom()
        }
        #expect(throws: Boom.self) {
            try SessionStorageArchiver.withStagedSession(
                sessionDir: fixture.dir, extract: dying
            ) { _ in () }
        }
        #expect(try Data(contentsOf: fixture.archive) == before)
        #expect(!FileManager.default.fileExists(atPath: fixture.dir.path))
        #expect(stagingLeftovers(in: fixture.root).isEmpty)

        // The hydration restore survives the same crash: nothing appears, the archive stays,
        // and a later healthy attempt restores.
        let restored = SessionStorageArchiver.restoreForHydration(
            sessionDir: fixture.dir, mutationsEnabled: false, extract: dying)
        #expect(!restored)
        #expect(!FileManager.default.fileExists(atPath: fixture.dir.path))
        #expect(try Data(contentsOf: fixture.archive) == before)
        #expect(stagingLeftovers(in: fixture.root).isEmpty)

        #expect(SessionStorageArchiver.restoreForHydration(
            sessionDir: fixture.dir, mutationsEnabled: false))
        #expect(try Data(contentsOf: fixture.dir.appendingPathComponent("transcript.jsonl"))
            == fixture.transcript)
    }

    @Test func aTruncatedExtractionFailsValidationAgainstTheListing() throws {
        let fixture = try makePackedSession()
        defer { removeScratchRoot(fixture.root) }
        let before = try Data(contentsOf: fixture.archive)

        // tar "succeeds" but a file is short — what a full disk or a torn write looks like.
        let shortWrite: SessionStorageArchiver.StagingExtractor = { archive, staging, members in
            try runSystemTar(["-xpzf", archive.path, "-C", staging.path] + members)
            let victim = staging.appendingPathComponent(
                fixture.dir.lastPathComponent + "/transcript.jsonl")
            try Data("{\"he".utf8).write(to: victim)
        }
        #expect(throws: SessionStorageArchiver.ArchiveError.self) {
            try SessionStorageArchiver.withStagedSession(
                sessionDir: fixture.dir, extract: shortWrite
            ) { _ in () }
        }
        // …and a missing file, and an extra one.
        let missing: SessionStorageArchiver.StagingExtractor = { archive, staging, members in
            try runSystemTar(["-xpzf", archive.path, "-C", staging.path] + members)
            try FileManager.default.removeItem(at: staging.appendingPathComponent(
                fixture.dir.lastPathComponent + "/transcript.render"))
        }
        #expect(throws: SessionStorageArchiver.ArchiveError.self) {
            try SessionStorageArchiver.withStagedSession(
                sessionDir: fixture.dir, extract: missing
            ) { _ in () }
        }
        let extra: SessionStorageArchiver.StagingExtractor = { archive, staging, members in
            try runSystemTar(["-xpzf", archive.path, "-C", staging.path] + members)
            try Data("x".utf8).write(to: staging.appendingPathComponent(
                fixture.dir.lastPathComponent + "/surplus"))
        }
        #expect(throws: SessionStorageArchiver.ArchiveError.self) {
            try SessionStorageArchiver.withStagedSession(
                sessionDir: fixture.dir, extract: extra
            ) { _ in () }
        }
        #expect(try Data(contentsOf: fixture.archive) == before)
        #expect(!FileManager.default.fileExists(atPath: fixture.dir.path))
        #expect(stagingLeftovers(in: fixture.root).isEmpty)
    }

    @Test func restoreForHydrationKeepsTheArchiveWhenMutationsAreOff() throws {
        let fixture = try makePackedSession()
        defer { removeScratchRoot(fixture.root) }
        let before = try Data(contentsOf: fixture.archive)

        #expect(SessionStorageArchiver.restoreForHydration(
            sessionDir: fixture.dir, mutationsEnabled: false))
        #expect(try Data(contentsOf: fixture.dir.appendingPathComponent("transcript.jsonl"))
            == fixture.transcript)
        #expect(try Data(contentsOf: fixture.archive) == before)
        #expect(stagingLeftovers(in: fixture.root).isEmpty)

        // A second hydration finds the directory and, again, deletes nothing.
        #expect(SessionStorageArchiver.restoreForHydration(
            sessionDir: fixture.dir, mutationsEnabled: false))
        #expect(try Data(contentsOf: fixture.archive) == before)
    }

    @Test func restoreForHydrationPrefersAnExistingDirectoryAndNeverReplacesIt() throws {
        let fixture = try makePackedSession()
        defer { removeScratchRoot(fixture.root) }
        let before = try Data(contentsOf: fixture.archive)

        // A directory that is not what the archive holds (newer writes, or the partial leftovers
        // of an interrupted run): the directory wins and the archive is left beside it.
        try FileManager.default.createDirectory(at: fixture.dir, withIntermediateDirectories: false)
        try Data("newer".utf8).write(to: fixture.dir.appendingPathComponent("transcript.jsonl"))

        #expect(SessionStorageArchiver.restoreForHydration(
            sessionDir: fixture.dir, mutationsEnabled: false))
        #expect(try Data(contentsOf: fixture.dir.appendingPathComponent("transcript.jsonl"))
            == Data("newer".utf8))
        #expect(!FileManager.default.fileExists(
            atPath: fixture.dir.appendingPathComponent("claude-home").path))
        #expect(try Data(contentsOf: fixture.archive) == before)
    }

    @Test func restoreForHydrationWithMutationsOnKeepsTheOldConsumingUnpack() throws {
        let fixture = try makePackedSession()
        defer { removeScratchRoot(fixture.root) }

        #expect(SessionStorageArchiver.restoreForHydration(
            sessionDir: fixture.dir, mutationsEnabled: true))
        #expect(try Data(contentsOf: fixture.dir.appendingPathComponent("transcript.jsonl"))
            == fixture.transcript)
        #expect(!FileManager.default.fileExists(atPath: fixture.archive.path))
    }

    @Test func restoreForHydrationWithNothingToRestoreReportsFalse() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-containment-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { removeScratchRoot(root) }
        let dir = root.appendingPathComponent("BBBBBBBB-2222-3333-4444-555555555555", isDirectory: true)
        #expect(!SessionStorageArchiver.restoreForHydration(
            sessionDir: dir, mutationsEnabled: false))
    }
}

/// The switch itself and its once-an-hour log line.
@Suite("Session storage containment — settings")
struct SessionStorageContainmentSettingsTests {
    @Test func theSwitchIsOffByDefaultAndReadsTheBoundStore() async {
        #expect(SessionStorageSettings.archiveMutationsKey == "nucleic.sessionStorage.archiveMutations")
        #expect(!SessionStorageSettings.archiveMutationsEnabled(in: offDefaults()))
        #expect(SessionStorageSettings.archiveMutationsEnabled(in: onDefaults()))

        await SessionStorageSettings.withDefaults(offDefaults()) {
            #expect(!SessionStorageSettings.archiveMutationsEnabled())
        }
        await SessionStorageSettings.withDefaults(onDefaults()) {
            #expect(SessionStorageSettings.archiveMutationsEnabled())
        }
    }

    @Test func skippedPassIsLoggedAtMostOncePerHourPerPass() async {
        let clock = LockedBox(Date(timeIntervalSince1970: 1_700_000_000))
        let lines = LockedBox<[String]>([])
        let logger = SkippedPassLog(
            interval: 3600, clock: { clock.get() }, sink: { lines.set(lines.get() + [$0]) })

        await SessionStorageSettings.withDefaults(offDefaults()) {
            await SessionStorageSettings.withSkipLog(logger) {
                #expect(!SessionStorageSettings.permitsArchiveMutation(pass: "compression"))
                #expect(!SessionStorageSettings.permitsArchiveMutation(pass: "compression"))
                #expect(lines.get().count == 1)
                #expect(lines.get().first?.contains("compression") == true)

                // A different pass has its own budget; the same pass logs again after the hour.
                #expect(!SessionStorageSettings.permitsArchiveMutation(pass: "archive slim"))
                #expect(lines.get().count == 2)
                clock.set(clock.get().addingTimeInterval(3601))
                #expect(!SessionStorageSettings.permitsArchiveMutation(pass: "compression"))
                #expect(lines.get().count == 3)
            }
        }

        // On: permitted, and silent.
        await SessionStorageSettings.withDefaults(onDefaults()) {
            await SessionStorageSettings.withSkipLog(logger) {
                #expect(SessionStorageSettings.permitsArchiveMutation(pass: "compression"))
            }
        }
        #expect(lines.get().count == 3)
    }
}

/// The two `AppStore` funnels, end to end.
@MainActor
@Suite("Session storage containment — AppStore", .serialized, .isolatedContainerSettings)
struct SessionStorageContainmentAppStoreTests {
    private func waitFor(_ condition: @escaping () -> Bool, timeoutMs: Int = 3000) async {
        var elapsed = 0
        while !condition() && elapsed < timeoutMs {
            try? await Task.sleep(for: .milliseconds(10))
            elapsed += 10
        }
    }

    /// One finished, idle chat on disk plus everything to relaunch a second store onto it.
    private struct IdleChat {
        let repo: GitTestRepo
        let dbPath: String
        let transcriptsDir: URL
        let sessionID: SessionID
        let clock: LockedBox<Date>
        let t0: Date
        let worktrees: GitWorktreeManager
        let makeBackend: @Sendable (Session) -> any AgentBackend

        var dir: URL { transcriptsDir.appendingPathComponent(sessionID.rawValue, isDirectory: true) }
        var archive: URL { URL(fileURLWithPath: dir.path + ".tar.gz") }

        @MainActor func relaunch() async throws -> AppStore {
            let store = AppStore(
                database: try GRDBMetadataStore(path: dbPath), worktrees: worktrees,
                transcriptsDir: transcriptsDir, now: { clock.get() }, backendFactory: makeBackend)
            await store.loadProjects()
            await store.loadSessions()
            return store
        }
    }

    private func makeIdleChat(archived: Bool = false) async throws -> IdleChat {
        let repo = try await GitTestRepo()
        let dbPath = (repo.container as NSString).appendingPathComponent("nucleic.sqlite")
        let transcriptsDir = URL(fileURLWithPath: (repo.container as NSString)
            .appendingPathComponent("transcripts"))
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = LockedBox(t0)
        let worktrees = GitWorktreeManager(now: { clock.get() })
        let makeBackend: @Sendable (Session) -> any AgentBackend = { session in
            ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: session.worktreePath ?? "",
                    toolNames: [])))
                e.emit(.assistantText(TextChunk(
                    messageID: "a", text: "Done.", isPartial: false)))
                e.emit(.turnCompleted(TurnCompleted(stopReason: "end_turn", usage: nil)))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
        let db = try GRDBMetadataStore(path: dbPath)
        let sessionID: SessionID
        do {
            let store = AppStore(
                database: db, worktrees: worktrees,
                transcriptsDir: transcriptsDir, now: { clock.get() }, backendFactory: makeBackend)
            let project = try #require(await store.addProject(
                name: "demo", rootPath: repo.root, defaultBranch: "main"))
            sessionID = try await store.createSession(in: project, title: "idle", prompt: "go")
            await waitFor { store.summaries.first { $0.id == sessionID }?.status == .awaitingInput }
            await waitFor {
                store.summaries.first { $0.id == sessionID }?.disposition == .completed
            }
            if archived { await store.setSessionArchived(sessionID, true) }
        }
        // Pin the idle stamp so the relaunched chat is eligible once the clock jumps.
        var stored = try #require(await db.loadSession(id: sessionID))
        stored.updatedAt = t0
        try await db.saveSession(stored)
        return IdleChat(
            repo: repo, dbPath: dbPath, transcriptsDir: transcriptsDir, sessionID: sessionID,
            clock: clock, t0: t0, worktrees: worktrees, makeBackend: makeBackend)
    }

    @Test func idleSweepWithTheSwitchOffLeavesTheChatUntouchedAndLogsTheSkip() async throws {
        let chat = try await makeIdleChat()
        defer { chat.repo.cleanup() }
        let store = try await chat.relaunch()
        #expect(!store.hasControllerForTesting(chat.sessionID))
        let transcript = try Data(contentsOf: chat.dir.appendingPathComponent("transcript.jsonl"))

        let lines = LockedBox<[String]>([])
        let logger = SkippedPassLog(
            interval: 3600, clock: { chat.clock.get() }, sink: { lines.set(lines.get() + [$0]) })
        await SessionStorageSettings.withDefaults(offDefaults()) {
            await SessionStorageSettings.withSkipLog(logger) {
                store.sessionStorageCompressionInterval = 7 * 86_400
                chat.clock.set(chat.t0.addingTimeInterval(8 * 86_400))
                let first = await store.sweepCompressibleSessionStorage()
                let second = await store.sweepCompressibleSessionStorage()
                #expect(first.started == 0)
                #expect(second.started == 0)
                // The slim pass is skipped whole as well, with its own log line.
                #expect(await store.sweepSlimmableSessionArchives().started == 0)
            }
        }
        try? await Task.sleep(for: .milliseconds(300))

        #expect(FileManager.default.fileExists(atPath: chat.dir.path))
        #expect(!FileManager.default.fileExists(atPath: chat.archive.path))
        #expect(try Data(contentsOf: chat.dir.appendingPathComponent("transcript.jsonl")) == transcript)
        // One line for compression across two sweeps, one for the slim pass.
        #expect(lines.get().filter { $0.contains("session storage compression") }.count == 1)
        #expect(lines.get().contains { $0.contains("archive slim") })
        #expect(store.summaries.contains { $0.id == chat.sessionID })
    }

    @Test func retentionOnFullStorageWithTheSwitchOffNeitherCompressesNorDeletes() async throws {
        let chat = try await makeIdleChat(archived: true)
        defer { chat.repo.cleanup() }
        chat.clock.set(chat.t0.addingTimeInterval(45 * 86_400))
        let store = try await chat.relaunch()

        let lines = LockedBox<[String]>([])
        let logger = SkippedPassLog(
            interval: 3600, clock: { chat.clock.get() }, sink: { lines.set(lines.get() + [$0]) })
        await SessionStorageSettings.withDefaults(offDefaults()) {
            await SessionStorageSettings.withSkipLog(logger) {
                store.sessionDataRetentionInterval = 30 * 86_400
                store.hydrangeaFullStorageEnabled = true
                await store.sweepExpiredSessionData()
            }
        }
        try? await Task.sleep(for: .milliseconds(300))

        #expect(FileManager.default.fileExists(atPath: chat.dir.path))
        #expect(!FileManager.default.fileExists(atPath: chat.archive.path))
        #expect(store.summaries.contains { $0.id == chat.sessionID })
        #expect(lines.get().contains { $0.contains("session storage compression") })
    }

    @Test func meshReadOfAnArchivedChatStagesAndLeavesTheArchiveByteIdentical() async throws {
        let chat = try await makeIdleChat()
        defer { chat.repo.cleanup() }
        // Let the first store's teardown finish writing before the directory is packed away.
        try? await Task.sleep(for: .milliseconds(300))
        let original = try Data(contentsOf: chat.dir.appendingPathComponent("transcript.jsonl"))
        try SessionStorageArchiver.compress(sessionDir: chat.dir)
        let archived = try Data(contentsOf: chat.archive)
        let store = try await chat.relaunch()

        let served = await SessionStorageSettings.withDefaults(offDefaults()) {
            await store.transcriptEvents(chat.sessionID, afterSeq: 0)
        }
        let events = try #require(served?.events)
        #expect(!events.isEmpty)
        #expect(served?.header != nil)
        #expect(!FileManager.default.fileExists(atPath: chat.dir.path))
        #expect(try Data(contentsOf: chat.archive) == archived)

        // Reading again (the mesh does) still deletes nothing, and the answer is the same.
        let again = await SessionStorageSettings.withDefaults(offDefaults()) {
            await store.transcriptEvents(chat.sessionID, afterSeq: 0)
        }
        #expect(again?.events.count == events.count)
        #expect(try Data(contentsOf: chat.archive) == archived)
        #expect(!FileManager.default.fileExists(atPath: chat.dir.path))

        // With the switch on the previous behaviour runs: the unpack consumes the archive.
        let consumed = await SessionStorageSettings.withDefaults(onDefaults()) {
            await store.transcriptEvents(chat.sessionID, afterSeq: 0)
        }
        #expect(consumed?.events.count == events.count)
        #expect(FileManager.default.fileExists(atPath: chat.dir.path))
        #expect(!FileManager.default.fileExists(atPath: chat.archive.path))
        #expect(try Data(contentsOf: chat.dir.appendingPathComponent("transcript.jsonl")) == original)
    }
}
