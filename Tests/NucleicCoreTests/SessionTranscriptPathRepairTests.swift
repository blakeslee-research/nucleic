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

    @Test func anArchiveAtTheCurrentRootCountsAsTheSessionsStorage() throws {
        let id = SessionID.generate()
        let decision = Repair.decide(
            row(id), sessionsRoot: newRoot,
            exists: present([newRoot.path, "\(newRoot.path)/\(id.rawValue).tar.gz"]))
        #expect(try #require(planned(decision)).transcriptPath
            == "\(newRoot.path)/\(id.rawValue)/transcript.jsonl")
    }

    @Test func nativePathIsRebasedByPrefixForAHomeInsideTheSessionDirectory() throws {
        let id = SessionID.generate()
        let tail = "\(id.rawValue)/claude-home/.codex/sessions/2026/11/rollout-1.jsonl"
        let decision = Repair.decide(
            row(id, native: "\(oldRoot)/\(tail)"), sessionsRoot: newRoot,
            exists: present(atNewRoot(id) + ["\(newRoot.path)/\(tail)"]))
        let rebase = try #require(planned(decision))
        #expect(rebase.nativeTranscriptPath == "\(newRoot.path)/\(tail)")
        #expect(rebase.storedNativeTranscriptPath == "\(oldRoot)/\(tail)")
    }

    /// The storage-hardening plan's layout: the agent home at `<root>/.control-homes/<id>/`,
    /// the transcript still at `<root>/<id>/`. Only the root prefix changes.
    @Test func nativePathIsRebasedByPrefixForAHomeUnderControlHomes() throws {
        let id = SessionID.generate()
        let tail = ".control-homes/\(id.rawValue)/.codex/sessions/rollout-1.jsonl"
        let decision = Repair.decide(
            row(id, native: "\(oldRoot)/\(tail)"), sessionsRoot: newRoot,
            exists: present(atNewRoot(id) + ["\(newRoot.path)/\(tail)"]))
        let rebase = try #require(planned(decision))
        #expect(rebase.transcriptPath == "\(newRoot.path)/\(id.rawValue)/transcript.jsonl")
        #expect(rebase.nativeTranscriptPath == "\(newRoot.path)/\(tail)")
    }

    @Test func nativePathWhoseFileIsNotAtTheNewRootIsKeptAsStored() throws {
        let id = SessionID.generate()
        let native = "\(oldRoot)/\(id.rawValue)/claude-home/.codex/sessions/rollout-1.jsonl"
        let elsewhere = "/Users/someone/.codex/sessions/rollout-2.jsonl"
        let first = try #require(planned(Repair.decide(
            row(id, native: native), sessionsRoot: newRoot, exists: present(atNewRoot(id)))))
        #expect(first.nativeTranscriptPath == native)
        let second = try #require(planned(Repair.decide(
            row(id, native: elsewhere), sessionsRoot: newRoot, exists: present(atNewRoot(id)))))
        #expect(second.nativeTranscriptPath == elsewhere)
    }

    // MARK: The planner: what it leaves alone

    @Test func rowWhoseStoredFileStillExistsIsLeftAlone() {
        let id = SessionID.generate()
        let stored = "\(oldRoot)/\(id.rawValue)/transcript.jsonl"
        #expect(Repair.decide(
            row(id), sessionsRoot: newRoot, exists: present(atNewRoot(id) + [stored]))
            == .leave(.storedStorageExists))
        // Its archive alone also counts as storage still at the stored place.
        #expect(Repair.decide(
            row(id), sessionsRoot: newRoot,
            exists: present(atNewRoot(id) + ["\(oldRoot)/\(id.rawValue).tar.gz"]))
            == .leave(.storedStorageExists))
        // A bare `<id>` directory does not (a copy move whose retire failed half-way): rebased.
        #expect(planned(Repair.decide(
            row(id), sessionsRoot: newRoot,
            exists: present(atNewRoot(id) + ["\(oldRoot)", "\(oldRoot)/\(id.rawValue)"])))?
            .transcriptPath == "\(newRoot.path)/\(id.rawValue)/transcript.jsonl")
    }

    @Test func rowWithAnUnrecognisedLayoutIsLeftAlone() {
        let id = SessionID.generate()
        let everything: (String) -> Bool = { _ in true }
        let nothing: (String) -> Bool = { _ in false }
        for path in [
            "/tmp/standby-preparation-\(UUID().uuidString).jsonl",  // directory is not the id
            "/old/sessions/someone-else/transcript.jsonl",
            "sessions/\(id.rawValue)/transcript.jsonl",  // relative
            "/old/sessions/\(id.rawValue)/",  // no file name
            "/old//sessions/\(id.rawValue)/transcript.jsonl",  // empty component
            "/old/sessions/../\(id.rawValue)/transcript.jsonl",  // `..`
            "/\(id.rawValue)/transcript.jsonl",  // the file-system root as the sessions root
        ] {
            #expect(Repair.decide(row(id, transcriptPath: path), sessionsRoot: newRoot, exists: everything)
                == .leave(.unrecognisedLayout))
            #expect(Repair.decide(row(id, transcriptPath: path), sessionsRoot: newRoot, exists: nothing)
                == .leave(.unrecognisedLayout))
        }
    }

    @Test func rowWithNoStorageAnywhereIsLeftAlone() {
        let id = SessionID.generate()
        // The new root exists but holds nothing of this chat; the old place holds nothing either.
        #expect(Repair.decide(row(id), sessionsRoot: newRoot, exists: present([newRoot.path]))
            == .leave(.noStorage))
        // A directory without the transcript is not enough to rebase onto.
        #expect(Repair.decide(
            row(id), sessionsRoot: newRoot,
            exists: present([newRoot.path, "\(newRoot.path)/\(id.rawValue)"]))
            == .leave(.noStorage))
        // An absent registered root (an unmounted drive): nothing is examined row by row.
        let plan = Repair.plan([row(id), row(.generate())], sessionsRoot: newRoot, exists: present([]))
        #expect(plan.rebases.isEmpty)
        #expect(plan.leftAlone[.noStorage] == 2)
        #expect(plan.currentRootMissing)
    }

    @Test func tombstoneAndEmptyPlaceholderAreLeftAlone() {
        let id = SessionID.generate()
        let everything: (String) -> Bool = { _ in true }
        #expect(Repair.decide(row(id, tombstone: true), sessionsRoot: newRoot, exists: present(atNewRoot(id)))
            == .leave(.tombstone))
        #expect(Repair.decide(row(id, transcriptPath: ""), sessionsRoot: newRoot, exists: everything)
            == .leave(.placeholder))
    }

    /// The ordinary launch: every row already under the registered root costs one string compare,
    /// whatever trailing slash or Darwin `/private` alias either side is spelled with.
    @Test func rowsUnderTheCurrentRootCostNoFileSystemAccess() {
        let calls = Counter()
        let probe: (String) -> Bool = { _ in
            calls.increment()
            return true
        }
        let root = URL(fileURLWithPath: "/var/folders/x/Nucleic Chats/", isDirectory: true)
        let a = SessionID.generate()
        let b = SessionID.generate()
        let rows = [
            row(a, transcriptPath: "/var/folders/x/Nucleic Chats/\(a.rawValue)/transcript.jsonl"),
            row(b, transcriptPath: "/private/var/folders/x/Nucleic Chats/\(b.rawValue)/transcript.jsonl"),
        ]
        let plan = Repair.plan(rows, sessionsRoot: root, exists: probe)
        #expect(plan.rebases.isEmpty)
        #expect(plan.leftAlone[.underCurrentRoot] == 2)
        #expect(calls.value == 0)
    }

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

    /// A real chat, a real store, the real relocator (the same-volume rename and the copy path):
    /// before the repair the moved chat's events cannot be read from its row, after it they can,
    /// and the integrity scan neither quarantines it nor re-creates the old root.
    @Test(arguments: [false, true])
    func aChatMovedWithChatStorageLoadsAgainAfterTheRepair(copying: Bool) async throws {
        let scratch = try Scratch()
        let id = SessionID.generate()
        let transcript = try await scratch.writeTranscript(id, events: 3)
        try await scratch.database.saveSession(
            Self.session(id, transcriptPath: transcript.path, lastSeq: 3))
        let parent = scratch.root.appendingPathComponent("external", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let measured = try await scratch.relocator.plan(
            domain: .sessions, currentRoot: scratch.sessionsRoot, pickedParent: parent)
        let plan = copying
            ? StorageRelocationPlan(
                domain: measured.domain, source: measured.source, destination: measured.destination,
                sourceBytes: measured.sourceBytes, sourceFileCount: measured.sourceFileCount,
                availableBytes: measured.availableBytes, isSameVolume: false,
                warnings: measured.warnings)
            : measured
        try await scratch.relocator.perform(plan, quiesce: {})
        let liveRoot = plan.destination
        #expect(!scratch.exists(scratch.sessionsRoot))
        #expect(try scratch.store.load()[.sessions]?.path == liveRoot.path)

        // Before: the row names the old root, and nothing loads from it.
        let stale = try #require(try await scratch.database.loadSession(id: id))
        #expect(stale.transcriptPath == transcript.path)
        let unreadable = AppStore.prepareSession(
            .init(id: id, path: stale.transcriptPath), calendar: .current, repairSidecars: false)
        #expect(unreadable.events.isEmpty)
        let candidates = SessionStorageIntegrityScanner.candidates(
            from: [stale], ephemeralProjectID: ProjectID(rawValue: "nucleic.ephemeral"))
        let staleScan = SessionStorageIntegrityScanner.check(
            candidates: candidates, writable: true, now: Self.t0)
        #expect(staleScan.rootMissing == [id.rawValue])
        #expect(staleScan.quarantined.isEmpty)
        #expect(staleScan.newFindings.isEmpty)
        #expect(!scratch.exists(scratch.sessionsRoot))

        let outcome = await AppStore.repairSessionTranscriptPaths(
            in: scratch.database, sessionsRoot: liveRoot, dataRoot: scratch.dataRoot)
        #expect(outcome.rebased == 1)

        // After: the row names the live root, and the chat's history loads from it.
        let repaired = try #require(try await scratch.database.loadSession(id: id))
        #expect(repaired.transcriptPath
            == liveRoot.appendingPathComponent(id.rawValue)
                .appendingPathComponent("transcript.jsonl").path)
        let readable = AppStore.prepareSession(
            .init(id: id, path: repaired.transcriptPath), calendar: .current, repairSidecars: false)
        #expect(readable.events.count == 3)
        let liveScan = SessionStorageIntegrityScanner.check(
            candidates: SessionStorageIntegrityScanner.candidates(
                from: [repaired], ephemeralProjectID: ProjectID(rawValue: "nucleic.ephemeral")),
            writable: false, now: Self.t0)
        #expect(liveScan.newFindings.isEmpty)
        #expect(liveScan.quarantined.isEmpty)
        #expect(liveScan.rootMissing.isEmpty)
        #expect(!scratch.exists(scratch.sessionsRoot))
    }

    // MARK: The integrity scan and a missing root

    @Test func integrityScanOnARowWhoseRootIsMissingCreatesNoDirectory() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("transcript-path-repair-scan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let missingRoot = base.appendingPathComponent("moved-away/sessions", isDirectory: true)
        let id = SessionID.generate()
        let session = Self.session(
            id, transcriptPath: missingRoot.appendingPathComponent("\(id.rawValue)/transcript.jsonl").path,
            lastSeq: 12)
        let candidates = SessionStorageIntegrityScanner.candidates(
            from: [session], ephemeralProjectID: ProjectID(rawValue: "nucleic.ephemeral"))
        #expect(candidates.map(\.id) == [id.rawValue])

        let result = SessionStorageIntegrityScanner.run(
            roots: [missingRoot], candidates: candidates, knownIDs: [id.rawValue], scopes: [:],
            writable: true, now: Self.t0)

        #expect(result.rootMissing == [id.rawValue])
        #expect(result.quarantined.isEmpty)
        #expect(result.newFindings.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: missingRoot.path))
        #expect(!FileManager.default.fileExists(atPath: missingRoot.deletingLastPathComponent().path))
        // The quarantine index refuses to create a root too.
        #expect(throws: (any Error).self) {
            try SessionStorageQuarantineIndex.add(
                SessionStorageQuarantineRecord(sessionID: id.rawValue, reason: "noStorage", detectedAt: Self.t0),
                sessionsRoot: missingRoot)
        }
        #expect(!FileManager.default.fileExists(atPath: missingRoot.path))
    }

    // MARK: The planner: a stored root on an absent volume

    /// A probe over exactly these paths (unlike `present`, no `/old`).
    private func exactly(_ paths: [String]) -> (String) -> Bool {
        let set = Set(paths)
        return { set.contains($0) }
    }

    /// The nearest existing ancestor of the stored root is a mount collection: the volume is not
    /// mounted, so the row waits for it even though a copy of the chat sits at the registered root.
    @Test func storedRootOnAnAbsentVolumeIsLeftAlone() {
        let id = SessionID.generate()
        let cases: [(String, [String])] = [
            ("/Volumes/E/Nucleic Chats", ["/Volumes"]),
            ("/mnt/e/chats", ["/mnt"]),
            ("/media/alice/E/chats", ["/media", "/media/alice"]),
            ("/run/media/alice/E/chats", ["/run", "/run/media", "/run/media/alice"]),
            ("/E/chats", []),  // nothing above it exists but `/`
        ]
        for (storedRoot, existing) in cases {
            let decision = Repair.decide(
                row(id, transcriptPath: "\(storedRoot)/\(id.rawValue)/transcript.jsonl"),
                sessionsRoot: newRoot, exists: exactly(atNewRoot(id) + existing))
            #expect(decision == .leave(.storedVolumeAbsent), "\(storedRoot)")
        }
        let plan = Repair.plan(
            [row(id, transcriptPath: "/Volumes/E/Nucleic Chats/\(id.rawValue)/transcript.jsonl")],
            sessionsRoot: newRoot, exists: exactly(atNewRoot(id) + ["/Volumes"]))
        #expect(plan.rebases.isEmpty)
        #expect(plan.leftAlone == [.storedVolumeAbsent: 1])
    }

    /// The same rows ARE rebased when the nearest existing ancestor is an ordinary directory: the
    /// volume is mounted and only the root moved away, or the home folder changed name.
    @Test func storedRootUnderAnOrdinaryExistingDirectoryIsRebased() throws {
        let id = SessionID.generate()
        let cases: [(String, [String])] = [
            ("/Volumes/E/Nucleic Chats", ["/Volumes", "/Volumes/E"]),
            ("/media/alice/E/chats", ["/media", "/media/alice", "/media/alice/E"]),
            ("/Users/old/Library/Application Support/Nucleic/sessions", ["/Users"]),
        ]
        for (storedRoot, existing) in cases {
            let rebase = try #require(planned(Repair.decide(
                row(id, transcriptPath: "\(storedRoot)/\(id.rawValue)/transcript.jsonl"),
                sessionsRoot: newRoot, exists: exactly(atNewRoot(id) + existing))))
            #expect(rebase.transcriptPath == "\(newRoot.path)/\(id.rawValue)/transcript.jsonl")
        }
    }

    // MARK: The planner: more than one earlier root

    /// Chat A was created under the default root, chat B after a first move to B. Moved again to
    /// C, both rows are rebased onto C; after a Move Back from B to A instead, A's row is already
    /// under the root and B's is rebased onto A.
    @Test func rowsFromTwoEarlierRootsAreRebasedOntoAThirdAndBackAfterAMoveBack() {
        let a = SessionID.generate()
        let b = SessionID.generate()
        let rootA = "/old/sessions"
        let rootB = "/old/external/Nucleic Chats"
        let rows = [
            row(a, transcriptPath: "\(rootA)/\(a.rawValue)/transcript.jsonl"),
            row(b, transcriptPath: "\(rootB)/\(b.rawValue)/transcript.jsonl"),
        ]
        let toC = Repair.plan(
            rows, sessionsRoot: newRoot,
            exists: present(atNewRoot(a) + atNewRoot(b) + ["/old/external"]))
        #expect(Set(toC.rebases.map(\.transcriptPath)) == [
            "\(newRoot.path)/\(a.rawValue)/transcript.jsonl",
            "\(newRoot.path)/\(b.rawValue)/transcript.jsonl",
        ])
        #expect(toC.leftAlone.isEmpty)

        let back = Repair.plan(
            rows, sessionsRoot: URL(fileURLWithPath: rootA, isDirectory: true),
            exists: present([
                rootA, "\(rootA)/\(a.rawValue)", "\(rootA)/\(a.rawValue)/transcript.jsonl",
                "\(rootA)/\(b.rawValue)", "\(rootA)/\(b.rawValue)/transcript.jsonl", "/old/external",
            ]))
        #expect(back.rebases.map(\.transcriptPath) == ["\(rootA)/\(b.rawValue)/transcript.jsonl"])
        #expect(back.rebases.map(\.storedTranscriptPath) == ["\(rootB)/\(b.rawValue)/transcript.jsonl"])
        #expect(back.leftAlone == [.underCurrentRoot: 1])
    }

    // MARK: The planner: the real probe, case and Unicode

    #if !os(Windows)
    /// `entryExists` does not follow the final link: a dangling link at the stored place is
    /// "something there", and the row is left alone (no injected probe here).
    @Test func theRealProbeCountsADanglingLinkAtTheStoredPlaceAsPresent() async throws {
        let scratch = try Scratch()
        let id = SessionID.generate()
        _ = try await scratch.writeTranscript(id, events: 1)
        let staleDir = scratch.root.appendingPathComponent("gone/sessions/\(id.rawValue)", isDirectory: true)
        try FileManager.default.createDirectory(at: staleDir, withIntermediateDirectories: true)
        let stale = staleDir.appendingPathComponent("transcript.jsonl").path
        try FileManager.default.createSymbolicLink(
            atPath: stale, withDestinationPath: scratch.root.appendingPathComponent("nowhere").path)
        #expect(!FileManager.default.fileExists(atPath: stale))  // a following probe sees nothing
        #expect(Repair.entryExists(atPath: stale))
        #expect(Repair.decide(
            row(id, transcriptPath: stale), sessionsRoot: scratch.sessionsRoot,
            exists: Repair.entryExists(atPath:)) == .leave(.storedStorageExists))

        // Without the link (the bare directory stays), the real probe lets the row be rebased.
        try FileManager.default.removeItem(atPath: stale)
        #expect(planned(Repair.decide(
            row(id, transcriptPath: stale), sessionsRoot: scratch.sessionsRoot,
            exists: Repair.entryExists(atPath:)))?.transcriptPath
            == scratch.sessionsRoot.appendingPathComponent(id.rawValue)
                .appendingPathComponent("transcript.jsonl").path)
    }
    #endif

    /// A stored root that differs from the registered one only in case, or only in Unicode
    /// normalisation, is never rebased, whatever the file system answers.
    @Test func caseAndUnicodeNormalisationVariantsOfTheCurrentRootAreOnlyEverSkipped() {
        let id = SessionID.generate()
        let root = URL(fileURLWithPath: "/x/Caf\u{E9} Chats", isDirectory: true)
        let atRoot = [
            root.path, "\(root.path)/\(id.rawValue)", "\(root.path)/\(id.rawValue)/transcript.jsonl",
        ]
        let probes: [(String) -> Bool] = [{ _ in true }, { _ in false }, exactly(atRoot + ["/x"])]
        let variants: [(String, Repair.Skip)] = [
            ("/x/caf\u{E9} chats", .caseVariantOfCurrentRoot),
            ("/x/CAF\u{C9} CHATS", .caseVariantOfCurrentRoot),
            ("/x/Cafe\u{301} Chats", .underCurrentRoot),  // NFD spelling of the same name
            ("/x/cafe\u{301} CHATS", .caseVariantOfCurrentRoot),
        ]
        for (storedRoot, skip) in variants {
            for probe in probes {
                #expect(Repair.decide(
                    row(id, transcriptPath: "\(storedRoot)/\(id.rawValue)/transcript.jsonl"),
                    sessionsRoot: root, exists: probe) == .leave(skip), "\(storedRoot)")
            }
        }
    }

    // MARK: The store's candidate query

    @Test func theCandidateQueryReturnsExactlyTheRowsOutsideTheRoot() async throws {
        let store = try GRDBMetadataStore(path: nil)
        let root = "/var/folders/x/Nucleic Chats"
        let under = SessionID.generate()
        let privateSpelling = SessionID.generate()
        let empty = SessionID.generate()
        let sharesPrefix = SessionID.generate()
        let caseVariant = SessionID.generate()
        let elsewhere = SessionID.generate()
        let tombstoned = SessionID.generate()
        let paths: [(SessionID, String)] = [
            (under, "\(root)/\(under.rawValue)/transcript.jsonl"),
            (privateSpelling, "/private\(root)/\(privateSpelling.rawValue)/transcript.jsonl"),
            (empty, ""),
            (sharesPrefix, "\(root)-old/\(sharesPrefix.rawValue)/transcript.jsonl"),
            (caseVariant, "/var/folders/x/nucleic chats/\(caseVariant.rawValue)/transcript.jsonl"),
            (elsewhere, "/old/sessions/\(elsewhere.rawValue)/transcript.jsonl"),
            (tombstoned, "/old/sessions/\(tombstoned.rawValue)/transcript.jsonl"),
        ]
        for (id, path) in paths {
            try await store.saveSession(Self.session(
                id, transcriptPath: path, native: id == elsewhere ? "/n/rollout.jsonl" : nil))
        }
        try await store.tombstoneSession(id: tombstoned, movedToDeviceID: "peer", at: Self.t0)
        let expected: Set<SessionID> = [sharesPrefix, caseVariant, elsewhere]

        let candidates = try await store.loadSessionTranscriptPathRepairCandidates(
            outside: URL(fileURLWithPath: root, isDirectory: true))
        #expect(Set(candidates.map(\.id)) == expected)
        #expect(candidates.count == expected.count)
        let found = try #require(candidates.first { $0.id == elsewhere })
        #expect(found.transcriptPath == "/old/sessions/\(elsewhere.rawValue)/transcript.jsonl")
        #expect(found.nativeTranscriptPath == "/n/rollout.jsonl")
        #expect(!found.isTombstone)
        // The same rows whichever spelling the registered root comes in.
        for spelling in ["/private\(root)", "\(root)/"] {
            let again = try await store.loadSessionTranscriptPathRepairCandidates(
                outside: URL(fileURLWithPath: spelling, isDirectory: true))
            #expect(Set(again.map(\.id)) == expected, "\(spelling)")
        }
    }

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

    /// The ordinary launch: every row under the registered root, so the store returns none and the
    /// pass makes no file check and has nothing to log.
    @Test func anOrdinaryLaunchMakesNoFileCheckAndLogsNothing() async throws {
        let scratch = try Scratch()
        let id = SessionID.generate()
        let transcript = try await scratch.writeTranscript(id, events: 1)
        try await scratch.database.saveSession(
            Self.session(id, transcriptPath: transcript.path, lastSeq: 1))
        let calls = Counter()
        let outcome = await AppStore.repairSessionTranscriptPaths(
            in: scratch.database, sessionsRoot: scratch.sessionsRoot, dataRoot: scratch.dataRoot,
            exists: { _ in
                calls.increment()
                return true
            })
        #expect(outcome.candidates == 0)
        #expect(calls.value == 0)
        #expect(!outcome.examinedAnything)
        #expect(!FileManager.default.fileExists(atPath: journalURL(scratch).path))
    }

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

    /// A journal that cannot be written (here a directory sits where the file belongs) means no
    /// rebase in that pass.
    @Test func aJournalThatCannotBeWrittenPreventsTheRebase() async throws {
        let scratch = try Scratch()
        let (id, stale) = try await strand(scratch)
        try FileManager.default.createDirectory(
            at: journalURL(scratch), withIntermediateDirectories: true)
        let outcome = await AppStore.repairSessionTranscriptPaths(
            in: scratch.database, sessionsRoot: scratch.sessionsRoot, dataRoot: scratch.dataRoot)
        #expect(outcome.plan.rebases.count == 1)
        #expect(outcome.rebased == 0)
        #expect(outcome.failure?.contains("journal") == true)
        #expect(outcome.examinedAnything)
        #expect(try await scratch.database.loadSession(id: id)?.transcriptPath == stale)
    }

    /// A file check that never returns (a hung network mount): the pass gives up at the deadline,
    /// writes nothing, and the plan that arrives once the check is released is dropped.
    @Test func aFileCheckThatNeverReturnsIsAbandonedAtTheDeadline() async throws {
        let scratch = try Scratch()
        let (id, stale) = try await strand(scratch)
        let gate = DispatchSemaphore(value: 0)
        let hung: @Sendable (String) -> Bool = { path in
            gate.wait()
            gate.signal()
            return Repair.entryExists(atPath: path)
        }
        // A safety valve, so a regression (awaiting the planner) fails instead of hanging.
        let valve = Task.detached {
            try? await Task.sleep(for: .seconds(5))
            gate.signal()
        }
        let clock = ContinuousClock()
        let start = clock.now
        let outcome = await AppStore.repairSessionTranscriptPaths(
            in: scratch.database, sessionsRoot: scratch.sessionsRoot, dataRoot: scratch.dataRoot,
            exists: hung, deadline: {})
        let elapsed = clock.now - start
        #expect(outcome.timedOut)
        #expect(outcome.candidates == 1)
        #expect(outcome.plan.rebases.isEmpty)
        #expect(outcome.rebased == 0)
        #expect(outcome.examinedAnything)
        #expect(elapsed < .seconds(4))

        // Release the check: the late plan (a rebase, now that the probe answers) is not applied.
        gate.signal()
        valve.cancel()
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await scratch.database.loadSession(id: id)?.transcriptPath == stale)
        #expect(!FileManager.default.fileExists(atPath: journalURL(scratch).path))
    }

    // MARK: Through AppStore

    @MainActor
    private func makeAppStore(_ scratch: Scratch) -> AppStore {
        AppStore(
            database: scratch.database,
            worktrees: GitWorktreeManager(now: { SessionTranscriptPathRepairTests.t0 }),
            transcriptsDir: scratch.sessionsRoot, now: { SessionTranscriptPathRepairTests.t0 }
        ) { _ in
            ScriptedBackend { e, _ in e.emit(.runFinished(RunFinished(outcome: .completed))) }
        }
    }

    /// The wiring: `loadSessions` itself repairs a stranded row (this fails if the call to the
    /// repair in `loadSessions` is removed).
    @MainActor
    @Test(.isolatedContainerSettings)
    func loadSessionsRepairsAStrandedRow() async throws {
        let scratch = try Scratch()
        let (id, stale) = try await strand(scratch)
        let store = makeAppStore(scratch)
        #expect(!store.dataRootVerdict.isReadOnly)
        #expect(try await scratch.database.loadSession(id: id)?.transcriptPath == stale)
        await store.loadSessions()
        #expect(try await scratch.database.loadSession(id: id)?.transcriptPath
            == repairedPath(scratch, id))
        #expect(try Self.journalEntries(journalURL(scratch)).map(\.sessionID) == [id.rawValue])
    }

    /// A data root stamped by a newer build is read-only: the repair writes nothing there.
    @MainActor
    @Test(.isolatedContainerSettings)
    func theRepairIsSkippedInAReadOnlyDataRoot() async throws {
        let scratch = try Scratch()
        let (id, stale) = try await strand(scratch)
        try DataRootFormatVersion.stamp(
            DataRootFormatVersion.Marker(
                version: DataRootFormatVersion.currentVersion + 1, writtenBy: "a newer build",
                writtenAt: Self.t0),
            to: scratch.dataRoot.appendingPathComponent(DataRootFormatVersion.markerFileName))
        let store = makeAppStore(scratch)
        #expect(store.dataRootVerdict.isReadOnly)
        await store.repairRelocatedSessionTranscriptPaths()
        #expect(try await scratch.database.loadSession(id: id)?.transcriptPath == stale)
        #expect(!FileManager.default.fileExists(atPath: journalURL(scratch).path))
    }

    /// Counts probe calls from the planner's synchronous closure.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func increment() {
            lock.lock()
            defer { lock.unlock() }
            count += 1
        }

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }
    }
}
