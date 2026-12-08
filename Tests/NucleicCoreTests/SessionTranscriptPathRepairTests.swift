import Foundation
import HydrangeaCore
import Testing

@testable import NucleicCore

/// The launch repair for session rows stranded by a Chat Storage move: what the planner rebases
/// and what it refuses to touch, the store's compare-and-set write, idempotence, the end-to-end
/// "a moved chat loads again", and the integrity scan never re-creating a missing root. No
/// container runtime; every real tree lives under a temporary directory removed afterwards.
@Suite struct SessionTranscriptPathRepairTests {
    private typealias Repair = SessionTranscriptPathRepair

    private static let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    private let oldRoot = "/old/sessions"
    private let newRoot = URL(fileURLWithPath: "/new/Nucleic Chats", isDirectory: true)

    // MARK: Helpers

    /// A planner `exists` probe over a fixed set of paths. The old root's parent (`/old`) is
    /// always there: an ordinary directory whose `sessions` was moved away, not an unmounted
    /// volume (that case has its own tests, with probes that leave it out).
    private func present(_ paths: [String]) -> (String) -> Bool {
        let set = Set(paths + ["/old"])
        return { set.contains($0) }
    }

    private func row(
        _ id: SessionID, transcriptPath: String? = nil, native: String? = nil,
        tombstone: Bool = false
    ) -> Repair.Row {
        Repair.Row(
            id: id, transcriptPath: transcriptPath ?? "\(oldRoot)/\(id.rawValue)/transcript.jsonl",
            nativeTranscriptPath: native, isTombstone: tombstone)
    }

    /// The paths that make "the session is at the new root": the root, its directory, its file.
    private func atNewRoot(_ id: SessionID, file: String = "transcript.jsonl") -> [String] {
        [newRoot.path, "\(newRoot.path)/\(id.rawValue)", "\(newRoot.path)/\(id.rawValue)/\(file)"]
    }

    private func planned(_ decision: Repair.Decision) -> Repair.Rebase? {
        if case .rebase(let rebase) = decision { return rebase }
        return nil
    }

    private static func session(
        _ id: SessionID, transcriptPath: String, native: String? = nil, lastSeq: UInt64 = 0,
        movedTo: String? = nil
    ) -> Session {
        Session(
            id: id, projectID: ProjectID(rawValue: "p"), backend: .claudeCode, title: "chat",
            status: .awaitingInput, lastSeq: lastSeq, transcriptPath: transcriptPath,
            nativeTranscriptPath: native, movedToDeviceID: movedTo, createdAt: t0, updatedAt: t0)
    }

    /// A temporary data root with a real store and the default sessions root under it. Every
    /// property is an immutable `Sendable` value, so the `@MainActor` tests may share it.
    private final class Scratch: Sendable {
        let root: URL
        let dataRoot: URL
        let sessionsRoot: URL
        let database: GRDBMetadataStore
        let store: StorageLocationStore
        let relocator: StorageRelocator

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("transcript-path-repair-\(UUID().uuidString)")
            dataRoot = root.appendingPathComponent("support", isDirectory: true)
            sessionsRoot = dataRoot.appendingPathComponent("sessions", isDirectory: true)
            try FileManager.default.createDirectory(at: sessionsRoot, withIntermediateDirectories: true)
            database = try GRDBMetadataStore(
                path: dataRoot.appendingPathComponent("nucleic.sqlite").path)
            store = StorageLocationStore(
                fileURL: dataRoot.appendingPathComponent(StorageLocationStore.fileName))
            relocator = StorageRelocator(store: store, projectKeyAuthorityStore: database)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

        /// A real transcript of `count` events at `<sessions root>/<id>/transcript.jsonl`.
        func writeTranscript(_ id: SessionID, events count: Int) async throws -> URL {
            let dir = sessionsRoot.appendingPathComponent(id.rawValue, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("transcript.jsonl")
            let writer = try TranscriptWriter.appOwned(
                url: url,
                header: SessionHeader(
                    sessionID: id, backend: .claudeCode, worktree: "/repos/demo",
                    createdAt: SessionTranscriptPathRepairTests.t0))
            for n in 0..<count {
                try await writer.append(AgentEvent(
                    sessionID: id, seq: 0, at: SessionTranscriptPathRepairTests.t0,
                    backend: .claudeCode, nativeType: nil,
                    kind: .assistantText(TextChunk(messageID: "m\(n)", text: "hi \(n)", isPartial: false))))
            }
            try await writer.close()
            return url
        }
    }

    // MARK: The planner: what it rebases

    @Test func rowWhoseFileMovedWithTheRootIsRebased() throws {
        let id = SessionID.generate()
        let decision = Repair.decide(row(id), sessionsRoot: newRoot, exists: present(atNewRoot(id)))
        let rebase = try #require(planned(decision))
        #expect(rebase.transcriptPath == "\(newRoot.path)/\(id.rawValue)/transcript.jsonl")
        #expect(rebase.storedTranscriptPath == "\(oldRoot)/\(id.rawValue)/transcript.jsonl")
        #expect(rebase.nativeTranscriptPath == nil)
        #expect(rebase.storedNativeTranscriptPath == nil)
    }

    // MARK: The planner: what it leaves alone

    // MARK: The store's write

    @Test func compareAndSetLeavesARowChangedSincePlanningAlone() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let moved = SessionID.generate()
        let resaved = SessionID.generate()
        let nativeChanged = SessionID.generate()
        func old(_ id: SessionID) -> String { "\(oldRoot)/\(id.rawValue)/transcript.jsonl" }
        func new(_ id: SessionID) -> String { "\(newRoot.path)/\(id.rawValue)/transcript.jsonl" }
        for id in [moved, resaved, nativeChanged] {
            try await store.saveSession(Self.session(id, transcriptPath: old(id)))
        }
        let rebases = [moved, resaved, nativeChanged].map {
            Repair.Rebase(
                sessionID: $0, storedTranscriptPath: old($0), transcriptPath: new($0),
                storedNativeTranscriptPath: nil, nativeTranscriptPath: nil)
        }
        // Between planning and writing, one row is saved with another path, another gets a
        // native transcript path (as the next `sessionStarted` would write).
        try await store.saveSession(Self.session(resaved, transcriptPath: "/elsewhere/\(resaved.rawValue)/t.jsonl"))
        try await store.saveSession(Self.session(
            nativeChanged, transcriptPath: old(nativeChanged), native: "/n/rollout.jsonl"))

        let changed = try await store.rebaseSessionTranscriptPaths(rebases)

        #expect(changed == 1)
        #expect(try await store.loadSession(id: moved)?.transcriptPath == new(moved))
        #expect(try await store.loadSession(id: resaved)?.transcriptPath
            == "/elsewhere/\(resaved.rawValue)/t.jsonl")
        let untouched = try #require(try await store.loadSession(id: nativeChanged))
        #expect(untouched.transcriptPath == old(nativeChanged))
        #expect(untouched.nativeTranscriptPath == "/n/rollout.jsonl")
        #expect(try await store.rebaseSessionTranscriptPaths([]) == 0)
    }

    @Test func runningTheRepairTwiceChangesNothingTheSecondTime() async throws {
        let scratch = try Scratch()
        let id = SessionID.generate()
        // The chat was created under a root that is gone; its files are at the registered root.
        let staleRoot = scratch.root.appendingPathComponent("gone/sessions", isDirectory: true)
        let stale = staleRoot.appendingPathComponent("\(id.rawValue)/transcript.jsonl").path
        _ = try await scratch.writeTranscript(id, events: 2)
        try await scratch.database.saveSession(Self.session(id, transcriptPath: stale, lastSeq: 2))
        let before = try #require(try await scratch.database.loadSession(id: id))

        let first = await AppStore.repairSessionTranscriptPaths(
            in: scratch.database, sessionsRoot: scratch.sessionsRoot, dataRoot: scratch.dataRoot)
        let afterFirst = try #require(try await scratch.database.loadSession(id: id))
        let second = await AppStore.repairSessionTranscriptPaths(
            in: scratch.database, sessionsRoot: scratch.sessionsRoot, dataRoot: scratch.dataRoot)
        let afterSecond = try #require(try await scratch.database.loadSession(id: id))

        #expect(first.rebased == 1)
        #expect(first.failure == nil)
        #expect(afterFirst.transcriptPath
            == scratch.sessionsRoot.appendingPathComponent(id.rawValue)
                .appendingPathComponent("transcript.jsonl").path)
        // Nothing but the path changed: the chat did not, so neither does its `updated_at`.
        var expected = before
        expected.transcriptPath = afterFirst.transcriptPath
        #expect(afterFirst == expected)
        #expect(second.plan.rebases.isEmpty)
        #expect(second.rebased == 0)
        // The repaired row is under the root, so the store no longer returns it as a candidate.
        #expect(second.candidates == 0)
        #expect(second.plan.leftAlone.isEmpty)
        #expect(!second.examinedAnything)
        #expect(afterSecond == afterFirst)
        // The repair wrote nothing at the stale root.
        #expect(!scratch.exists(staleRoot))
    }

    // MARK: End to end

    // MARK: The integrity scan and a missing root

    // MARK: The planner: a stored root on an absent volume

    /// A probe over exactly these paths (unlike `present`, no `/old`).
    private func exactly(_ paths: [String]) -> (String) -> Bool {
        let set = Set(paths)
        return { set.contains($0) }
    }

    // MARK: The planner: more than one earlier root

    // MARK: The planner: the real probe, case and Unicode

    #if !os(Windows)
    #endif

    // MARK: The store's candidate query

    // MARK: The pass: cost, journal, deadline

    /// A stranded chat: its files are at the registered root, its row names a root that is gone.
    private func strand(_ scratch: Scratch) async throws -> (id: SessionID, stale: String) {
        let id = SessionID.generate()
        let stale = scratch.root
            .appendingPathComponent("gone/sessions/\(id.rawValue)/transcript.jsonl").path
        _ = try await scratch.writeTranscript(id, events: 2)
        try await scratch.database.saveSession(Self.session(id, transcriptPath: stale, lastSeq: 2))
        return (id, stale)
    }

    private func repairedPath(_ scratch: Scratch, _ id: SessionID) -> String {
        scratch.sessionsRoot.appendingPathComponent(id.rawValue)
            .appendingPathComponent("transcript.jsonl").path
    }

    private func journalURL(_ scratch: Scratch) -> URL {
        scratch.dataRoot.appendingPathComponent(AppStore.sessionPathRepairJournalName)
    }

    private static func journalEntries(_ url: URL) throws -> [AppStore.SessionPathRepairJournalEntry] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try String(decoding: Data(contentsOf: url), as: UTF8.self)
            .split(separator: "\n")
            .map { try decoder.decode(AppStore.SessionPathRepairJournalEntry.self, from: Data($0.utf8)) }
    }

    private struct StopAfterJournal: Error {}

    /// The journal line (old and new paths) is on disk, owner-only, while the row still holds the
    /// old path: the hook writes the real line and then stops the pass where the database write
    /// would follow. A second pass with the real journal changes the row and adds a line.
    @Test func theJournalLineIsWrittenBeforeTheRowChanges() async throws {
        let scratch = try Scratch()
        let (id, stale) = try await strand(scratch)
        let stopped = await AppStore.repairSessionTranscriptPaths(
            in: scratch.database, sessionsRoot: scratch.sessionsRoot, dataRoot: scratch.dataRoot,
            journal: { rebases, url in
                try AppStore.appendSessionPathRepairJournal(rebases, to: url, at: Self.t0)
                throw StopAfterJournal()
            })
        #expect(stopped.plan.rebases.count == 1)
        #expect(stopped.rebased == 0)
        #expect(stopped.failure != nil)
        #expect(try await scratch.database.loadSession(id: id)?.transcriptPath == stale)
        #expect(try Self.journalEntries(journalURL(scratch)) == [
            AppStore.SessionPathRepairJournalEntry(
                sessionID: id.rawValue, oldTranscriptPath: stale,
                newTranscriptPath: repairedPath(scratch, id), oldNativeTranscriptPath: nil,
                newNativeTranscriptPath: nil, at: Self.t0),
        ])
        #if !os(Windows)
        let attributes = try FileManager.default.attributesOfItem(atPath: journalURL(scratch).path)
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
        #expect(mode & 0o777 == 0o600)
        #endif

        let done = await AppStore.repairSessionTranscriptPaths(
            in: scratch.database, sessionsRoot: scratch.sessionsRoot, dataRoot: scratch.dataRoot)
        #expect(done.rebased == 1)
        #expect(done.failure == nil)
        #expect(try await scratch.database.loadSession(id: id)?.transcriptPath
            == repairedPath(scratch, id))
        #expect(try Self.journalEntries(journalURL(scratch)).count == 2)
    }

    // MARK: Through AppStore

}
