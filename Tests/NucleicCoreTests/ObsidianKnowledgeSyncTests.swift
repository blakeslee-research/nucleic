import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

@Suite("Obsidian knowledge sync", .serialized)
struct ObsidianKnowledgeSyncTests {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ value: Date) { self.value = value }
        func now() -> Date { lock.withLock { value } }
        func set(_ date: Date) { lock.withLock { value = date } }
    }

    private struct StoreAccess: ObsidianKnowledgeGraphAccess {
        let store: KnowledgeStore
        func graphSnapshot(limit: Int) async throws -> KnowledgeGraphSnapshot {
            try await store.graphSnapshot(limit: limit)
        }
        func entityRecord(name: String) async throws -> KnowledgeEntityRecord? {
            try await store.entityRecord(name: name)
        }
        func add(
            _ request: KnowledgeAddRequest, sessionID: String?
        ) async throws -> KnowledgeAddResult {
            try await store.add(request, sessionID: sessionID)
        }
        func edit(
            _ request: KnowledgeEditRequest, sessionID: String?
        ) async throws -> KnowledgeEditResult {
            try await store.edit(request, sessionID: sessionID)
        }
    }

    private actor MissingCLI: ObsidianCLITransport {
        func run(_ invocation: ObsidianCLIInvocation) async throws -> ObsidianCLIOutput {
            _ = invocation
            throw ObsidianError.binaryMissing("obsidian")
        }
    }

    private final class RejectingConnector: ObsidianEventStreamConnecting, @unchecked Sendable {
        func connect(info: ObsidianEventHubInfo) async throws -> any ObsidianEventConnection {
            _ = info
            throw ObsidianError.transport("events unavailable in file-tier fixture")
        }
    }

    private struct RejectingOpener: ObsidianURIOpening {
        func open(_ url: URL) async -> Bool { _ = url; return false }
    }

    private struct Fixture {
        let root: URL
        let vault: URL
        let state: URL
        let clock: Clock
        let store: KnowledgeStore
        let manager: ObsidianManager
        let service: ObsidianKnowledgeSyncService
    }

    @Test func strictGrammarRoundTripsHostileContentAndIgnoresGeneralWikilinks() throws {
        let stamp = Date(timeIntervalSince1970: 1_800_000_000)
        let uid = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
        let note = ObsidianKnowledgeNote(
            uid: uid, name: #"hydra/\:*?"<>| [🧪]"#, type: "component", createdAt: stamp,
            updatedAt: stamp,
            observations: [
                ObsidianKnowledgeObservation(
                    id: 123, text: "quotes \" and [[not a relation]]\nemoji 🦊 <!--o:fake-->"),
                ObsidianKnowledgeObservation(id: nil, text: "new bullet"),
            ],
            relations: [ObsidianKnowledgeRelation(type: "depends_on", targetFile: "Target-safe")],
            anchors: [ObsidianKnowledgeAnchor(path: "Sources/`odd`.swift", detail: "detail\nline")])
        let rendered = ObsidianKnowledgeMarkdown.render(
            note, incoming: [ObsidianKnowledgeRelation(type: "used_by", targetFile: "Source")])
            + "\nA prose [[Ghost]] link.\n- not_a_relation -> [[Ghost]]\n"
        let parsed = try ObsidianKnowledgeMarkdown.parse(rendered)

        #expect(parsed.uid == uid)
        #expect(parsed.name == note.name)
        #expect(parsed.type == "component")
        #expect(parsed.observations == [
            ObsidianKnowledgeObservation(
                id: 123, text: "quotes \" and [[not a relation]] ⏎ emoji 🦊 <!--o:fake-->"),
            ObsidianKnowledgeObservation(id: nil, text: "new bullet"),
        ])
        #expect(parsed.relations == note.relations)
        #expect(parsed.anchors == [
            ObsidianKnowledgeAnchor(path: "Sources/`odd`.swift", detail: "detail ⏎ line"),
        ])
    }

    @Test func simultaneousChangesUseRealMtimeInBothDirectionsAndArchiveLoser() async throws {
        let fixture = try await makeFixture()
        try await seed(fixture.store)
        _ = await fixture.service.syncNow()
        let path = fixture.vault.appendingPathComponent("Nucleic/A.md")
        var note = try readNote(path)
        let firstID = try #require(note.observations[0].id)

        fixture.clock.set(fixture.clock.now().addingTimeInterval(10))
        _ = try await fixture.store.edit(KnowledgeEditRequest(operations: [
            .updateObservation(id: firstID, text: "graph loser"),
        ]))
        note = ObsidianKnowledgeNote(
            uid: note.uid, name: note.name, type: note.type, createdAt: note.createdAt,
            updatedAt: note.updatedAt,
            observations: [ObsidianKnowledgeObservation(id: firstID, text: "note winner")]
                + Array(note.observations.dropFirst()), relations: note.relations, anchors: note.anchors)
        try writeNote(note, to: path)
        try setMtime(path, fixture.clock.now().addingTimeInterval(10))
        let noteWins = await fixture.service.syncNow()
        #expect(noteWins.conflicts.contains { $0.resolution.contains("Obsidian won") })
        #expect(try await fixture.store.entityRecord(name: "A")?.observations.first?.text == "note winner")

        note = try readNote(path)
        let noteLoser = ObsidianKnowledgeNote(
            uid: note.uid, name: note.name, type: note.type, createdAt: note.createdAt,
            updatedAt: note.updatedAt,
            observations: [ObsidianKnowledgeObservation(id: firstID, text: "note loser")]
                + Array(note.observations.dropFirst()), relations: note.relations, anchors: note.anchors)
        try writeNote(noteLoser, to: path)
        fixture.clock.set(fixture.clock.now().addingTimeInterval(30))
        try setMtime(path, fixture.clock.now().addingTimeInterval(-10))
        _ = try await fixture.store.edit(KnowledgeEditRequest(operations: [
            .updateObservation(id: firstID, text: "graph winner"),
        ]))
        let graphWins = await fixture.service.syncNow()
        #expect(graphWins.conflicts.contains { $0.resolution.contains("Nucleic won") })
        #expect(try readNote(path).observations.first?.text == "graph winner")

        let conflicts = fixture.vault.appendingPathComponent("Nucleic/Conflicts")
        #expect((try FileManager.default.contentsOfDirectory(atPath: conflicts.path)).count >= 2)
        await fixture.manager.stop()
    }

    @Test func deletionRulesArchiveNucleicDeletionDeleteUnchangedGraphAndReexportAmbiguity() async throws {
        do {
            let fixture = try await makeFixture()
            try await addEntity(fixture.store, name: "Only", observations: ["fact"])
            _ = await fixture.service.syncNow()
            _ = try await fixture.store.edit(KnowledgeEditRequest(operations: [.deleteEntity(name: "Only")]))
            let report = await fixture.service.syncNow()
            #expect(report.conflicts.contains { $0.resolution.contains("Conflicts/Deleted") })
            #expect(!FileManager.default.fileExists(
                atPath: fixture.vault.appendingPathComponent("Nucleic/Only.md").path))
            let deleted = fixture.vault.appendingPathComponent("Nucleic/Conflicts/Deleted")
            #expect(!(try FileManager.default.contentsOfDirectory(atPath: deleted.path)).isEmpty)
            await fixture.manager.stop()
        }
        do {
            let fixture = try await makeFixture()
            try await addEntity(fixture.store, name: "Only", observations: ["fact"])
            _ = await fixture.service.syncNow()
            try FileManager.default.removeItem(
                at: fixture.vault.appendingPathComponent("Nucleic/Only.md"))
            let report = await fixture.service.syncNow()
            #expect(report.errors.isEmpty)
            #expect(try await fixture.store.entityRecord(name: "Only") == nil)
            await fixture.manager.stop()
        }
        do {
            let fixture = try await makeFixture()
            try await addEntity(fixture.store, name: "Only", observations: ["fact"])
            _ = await fixture.service.syncNow()
            let record = try #require(try await fixture.store.entityRecord(name: "Only"))
            fixture.clock.set(fixture.clock.now().addingTimeInterval(10))
            _ = try await fixture.store.edit(KnowledgeEditRequest(operations: [
                .updateObservation(id: record.observations[0].id, text: "new graph fact"),
            ]))
            let path = fixture.vault.appendingPathComponent("Nucleic/Only.md")
            try FileManager.default.removeItem(at: path)
            let report = await fixture.service.syncNow()
            #expect(report.errors.contains { $0.contains("ambiguous") })
            #expect(FileManager.default.fileExists(atPath: path.path))
            #expect(try await fixture.store.entityRecord(name: "Only") != nil)
            await fixture.manager.stop()
        }
    }

    /// One note Nucleic cannot read used to freeze the base snapshot for the *whole* vault: the
    /// snapshot was only saved when the run reported no errors at all. Every entity then compared
    /// as changed on both sides on every pass, which archived a fresh conflict copy roughly every
    /// two minutes, forever. Unknown frontmatter made that the normal case rather than the rare
    /// one — Obsidian core, Templater and Linter all add keys of their own.
    @Test func malformedNoteHoldsBackOnlyItsOwnEntityAndStopsRepeatingConflicts() async throws {
        let fixture = try await makeFixture()
        try await seed(fixture.store)
        _ = await fixture.service.syncNow()

        // Keys Nucleic does not own must survive rather than abort the parse.
        let notePath = fixture.vault.appendingPathComponent("Nucleic/A.md")
        let original = try String(contentsOf: notePath, encoding: .utf8)
        let closing = try #require(original.range(of: "\n---\n"))
        try Data(original.replacingCharacters(
            in: closing, with: "\ntags: [x]\naliases:\n  - Ay\n---\n").utf8)
            .write(to: notePath, options: .atomic)

        // A note that genuinely cannot be parsed, on a *different* entity.
        let brokenPath = fixture.vault.appendingPathComponent("Nucleic/B.md")
        let broken = try String(contentsOf: brokenPath, encoding: .utf8)
            .replacingOccurrences(of: "\n# B\n", with: "\n# B (renamed by hand)\n")
        #expect(broken.contains("(renamed by hand)"))
        try Data(broken.utf8).write(to: brokenPath, options: .atomic)

        // Change A on the graph side too, so A is the both-sides-changed case that archives a
        // conflict copy — the copy that used to reappear on every single pass.
        let record = try #require(try await fixture.store.entityRecord(name: "A"))
        fixture.clock.set(fixture.clock.now().addingTimeInterval(60))
        _ = try await fixture.store.edit(KnowledgeEditRequest(operations: [
            .updateObservation(id: record.observations[0].id, text: "graph wins"),
        ]))
        try setMtime(notePath, fixture.clock.now().addingTimeInterval(-30))

        let second = await fixture.service.syncNow()
        let afterSecond = try conflictFiles(fixture.vault)
        let third = await fixture.service.syncNow()
        let afterThird = try conflictFiles(fixture.vault)

        #expect(second.errors.contains { $0.contains("B.md") })
        #expect(afterSecond.count == 1)
        // The base advanced for A despite B's error, so the second pass finds nothing to do.
        #expect(afterThird.count == 1)
        #expect(third.conflicts.isEmpty)
        #expect(third.entitiesExported == 0)
        #expect(third.observationChanges == 0)

        let hashes = try baseHashes(fixture.state)
        let exported = try String(contentsOf: notePath, encoding: .utf8)
        #expect(hashes["A"] == ObsidianContentHash.etag(Data(exported.utf8)))
        // B's row is held back rather than dropped: losing it would make B look brand new.
        #expect(hashes["B"] != nil)
        // An unreadable note carries no intent and must never read as a user deletion.
        #expect(try await fixture.store.entityRecord(name: "B") != nil)
        #expect(exported.contains("tags: [x]"))
        #expect(exported.contains("  - Ay"))
        #expect(exported.contains("graph wins"))
        await fixture.manager.stop()
    }

    private func makeFixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let vault = root.appendingPathComponent("vault", isDirectory: true)
        let state = root.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        let config = root.appendingPathComponent("obsidian.json")
        let data = try JSONSerialization.data(withJSONObject: [
            "vaults": ["vault-id": ["path": vault.path, "open": true]],
        ])
        try data.write(to: config)
        let suite = "ObsidianKnowledgeSyncTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let settings = ObsidianSettings(defaults: defaults)
        settings.enabled = true
        settings.defaultVaultID = "vault-id"
        let manager = ObsidianManager(
            settings: settings, cli: MissingCLI(), configurationURL: config,
            eventConnector: RejectingConnector(), uriOpener: RejectingOpener())
        let clock = Clock(Date().addingTimeInterval(-100))
        let store = try KnowledgeStore.inMemory(now: { clock.now() })
        let service = ObsidianKnowledgeSyncService(
            manager: manager, graph: StoreAccess(store: store), stateDirectory: state,
            vaultID: "vault-id", folder: "Nucleic")
        return Fixture(
            root: root, vault: vault, state: state, clock: clock, store: store,
            manager: manager, service: service)
    }

    private func seed(_ store: KnowledgeStore) async throws {
        _ = try await store.add(KnowledgeAddRequest(
            entities: [
                KnowledgeEntityUpsert(
                    name: "A", type: "component", observations: ["one", "two"],
                    anchors: [KnowledgeAnchorUpsert(path: "Sources/Old.swift", detail: "old")]),
                KnowledgeEntityUpsert(name: "B", type: "component", observations: ["target"]),
            ],
            relations: [KnowledgeRelationUpsert(from: "A", to: "B", type: "old_edge")]))
    }

    private func addEntity(
        _ store: KnowledgeStore, name: String, observations: [String]
    ) async throws {
        _ = try await store.add(KnowledgeAddRequest(entities: [
            KnowledgeEntityUpsert(name: name, type: "component", observations: observations),
        ]))
    }

    private func readNote(_ url: URL) throws -> ObsidianKnowledgeNote {
        try ObsidianKnowledgeMarkdown.parse(String(contentsOf: url, encoding: .utf8))
    }

    private func writeNote(
        _ note: ObsidianKnowledgeNote, to url: URL, suffix: String = ""
    ) throws {
        try Data((ObsidianKnowledgeMarkdown.render(note) + suffix).utf8).write(to: url, options: .atomic)
    }

    private func setMtime(_ url: URL, _ date: Date) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func stateFiles(_ directory: URL) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
    }

    /// Archived losing revisions, which is where a frozen base snapshot shows itself: one file per
    /// entity per pass, accumulating for as long as the comparison stays stuck.
    private func conflictFiles(_ vault: URL) throws -> [URL] {
        let directory = vault.appendingPathComponent("Nucleic/Conflicts", isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "md" }
    }

    /// Entity name → recorded content hash from the persisted base snapshot, read structurally so
    /// a test can tell "the base advanced" from "the base was written at all".
    private func baseHashes(_ state: URL) throws -> [String: String] {
        guard let file = try stateFiles(state).first else { return [:] }
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
        let entities = (object as? [String: Any])?["entities"] as? [[String: Any]] ?? []
        return Dictionary(entities.compactMap { entity -> (String, String)? in
            guard let name = entity["name"] as? String,
                  let hash = entity["contentHash"] as? String
            else { return nil }
            return (name, hash)
        }, uniquingKeysWith: { first, _ in first })
    }
}
