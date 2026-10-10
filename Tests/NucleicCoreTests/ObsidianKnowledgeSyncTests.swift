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

    @Test func filenameSanitizationAndCollisionsAreDeterministic() {
        let names = ["a/b", "a:b", "  a   b  ", "emoji 🧪", ".."]
        let first = ObsidianKnowledgeMarkdown.filenames(for: names)
        let second = ObsidianKnowledgeMarkdown.filenames(for: names.reversed())
        #expect(first == second)
        #expect(first["a/b"] != first["a:b"])
        #expect(first["a/b"]!.hasPrefix("a-b-"))
        #expect(first["a:b"]!.hasPrefix("a-b-"))
        #expect(first["  a   b  "] == "a b")
        #expect(first[".."] == "Entity")

        let preserved = ObsidianKnowledgeMarkdown.filenames(
            for: ["a/b", "a:b"], preserving: ["a/b": "legacy-name"])
        #expect(preserved["a/b"] == "legacy-name")
        #expect(preserved["a:b"] == "a-b")
    }

    @Test func firstSyncExportsEveryEntityWithStableIDsAndIndex() async throws {
        let fixture = try await makeFixture()
        try await seed(fixture.store)
        let report = await fixture.service.syncNow()

        #expect(report.errors.isEmpty)
        #expect(report.entitiesExported == 2)
        let a = try readNote(fixture.vault.appendingPathComponent("Nucleic/A.md"))
        #expect(a.name == "A")
        #expect(a.observations.count == 2)
        #expect(a.observations.allSatisfy { $0.id != nil })
        #expect(a.relations == [ObsidianKnowledgeRelation(type: "old_edge", targetFile: "B")])
        #expect(FileManager.default.fileExists(
            atPath: fixture.vault.appendingPathComponent("Nucleic/_Index.md").path))
        #expect(try stateFiles(fixture.state).count == 1)
        await fixture.manager.stop()
    }

    @Test func obsidianEditsImportByIDRenameAndReconcileTypedRelationsAndAnchors() async throws {
        let fixture = try await makeFixture()
        try await seed(fixture.store)
        _ = await fixture.service.syncNow()
        let path = fixture.vault.appendingPathComponent("Nucleic/A.md")
        let original = try readNote(path)
        let edited = ObsidianKnowledgeNote(
            uid: original.uid, name: "A Renamed", type: "decision",
            createdAt: original.createdAt, updatedAt: original.updatedAt,
            observations: [
                ObsidianKnowledgeObservation(id: original.observations[0].id, text: "edited one"),
                ObsidianKnowledgeObservation(id: nil, text: "brand new"),
            ],
            relations: [ObsidianKnowledgeRelation(type: "new_edge", targetFile: "B")],
            anchors: [ObsidianKnowledgeAnchor(path: "Sources/New.swift", detail: "new detail")])
        try writeNote(edited, to: path, suffix: "\nProse [[Ghost]] is ignored.\n")
        try setMtime(path, fixture.clock.now().addingTimeInterval(20))

        let report = await fixture.service.syncNow()
        #expect(report.errors.isEmpty)
        #expect(report.entitiesImported == 1)
        #expect(report.observationChanges == 3) // update, delete, add
        let record = try #require(try await fixture.store.entityRecord(name: "A Renamed"))
        #expect(record.type == "decision")
        #expect(Set(record.observations.map(\.text)) == ["edited one", "brand new"])
        #expect(record.relations.contains {
            $0.direction == .outgoing && $0.type == "new_edge" && $0.neighborName == "B"
        })
        #expect(!record.relations.contains { $0.type == "old_edge" })
        #expect(record.anchors.map(\.path) == ["Sources/New.swift"])
        let exported = try readNote(fixture.vault.appendingPathComponent("Nucleic/A Renamed.md"))
        #expect(exported.uid == original.uid)
        #expect(exported.observations.allSatisfy { $0.id != nil })
        await fixture.manager.stop()
    }

    @Test func unresolvedRelationIsRefusedWithoutAutoCreatingAnEntity() async throws {
        let fixture = try await makeFixture()
        try await seed(fixture.store)
        _ = await fixture.service.syncNow()
        let path = fixture.vault.appendingPathComponent("Nucleic/A.md")
        let original = try readNote(path)
        let edited = ObsidianKnowledgeNote(
            uid: original.uid, name: original.name, type: original.type,
            createdAt: original.createdAt, updatedAt: original.updatedAt,
            observations: original.observations,
            relations: [ObsidianKnowledgeRelation(type: "would_create", targetFile: "Missing")],
            anchors: original.anchors)
        try writeNote(edited, to: path)
        try setMtime(path, fixture.clock.now().addingTimeInterval(20))

        let report = await fixture.service.syncNow()
        #expect(report.errors.contains { $0.contains("unresolved") && $0.contains("refused") })
        #expect(try await fixture.store.entityRecord(name: "Missing") == nil)
        await fixture.manager.stop()
    }

    @Test func nucleicRenameKeepsUIDAndMovesToNewSanitizedFilename() async throws {
        let fixture = try await makeFixture()
        try await seed(fixture.store)
        _ = await fixture.service.syncNow()
        let old = try readNote(fixture.vault.appendingPathComponent("Nucleic/A.md"))
        fixture.clock.set(fixture.clock.now().addingTimeInterval(30))
        _ = try await fixture.store.edit(KnowledgeEditRequest(operations: [
            .renameEntity(name: "A", newName: "A/renamed"),
        ]))

        let report = await fixture.service.syncNow()
        #expect(report.errors.isEmpty)
        let newFiles = try FileManager.default.contentsOfDirectory(
            at: fixture.vault.appendingPathComponent("Nucleic"),
            includingPropertiesForKeys: nil)
        let renamedURL = try #require(newFiles.first {
            $0.lastPathComponent.hasPrefix("A-renamed") && $0.pathExtension == "md"
        })
        #expect(try readNote(renamedURL).uid == old.uid)
        #expect(!FileManager.default.fileExists(
            atPath: fixture.vault.appendingPathComponent("Nucleic/A.md").path))
        await fixture.manager.stop()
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

    @Test func lostBaseSnapshotRerunConvergesWithoutDuplicateObservations() async throws {
        let fixture = try await makeFixture()
        try await addEntity(fixture.store, name: "Only", observations: ["one"])
        _ = await fixture.service.syncNow()
        let path = fixture.vault.appendingPathComponent("Nucleic/Only.md")
        let note = try readNote(path)
        let edited = ObsidianKnowledgeNote(
            uid: note.uid, name: note.name, type: note.type, createdAt: note.createdAt,
            updatedAt: note.updatedAt,
            observations: note.observations + [ObsidianKnowledgeObservation(id: nil, text: "two")],
            relations: note.relations, anchors: note.anchors)
        try writeNote(edited, to: path)
        try setMtime(path, fixture.clock.now().addingTimeInterval(20))
        _ = await fixture.service.syncNow()
        for file in try stateFiles(fixture.state) { try FileManager.default.removeItem(at: file) }

        let rerun = await fixture.service.syncNow()
        let record = try #require(try await fixture.store.entityRecord(name: "Only"))
        #expect(rerun.observationChanges == 0)
        #expect(rerun.conflicts.isEmpty)
        #expect(record.observations.map(\.text) == ["one", "two"])
        await fixture.manager.stop()
    }

    @Test func bridgeAndRecentOwnWriteEventsDoNotScheduleEchoSync() async throws {
        let fixture = try await makeFixture()
        try await addEntity(fixture.store, name: "Only", observations: ["fact"])
        await fixture.service.start()
        let count = await fixture.service.syncCountForTesting()
        await fixture.service.processEventForTesting(.event(.init(
            seq: 1, ts: "2026-01-01T00:00:00Z", type: "modify",
            path: "Nucleic/Only.md", origin: .bridge)))
        await fixture.service.processEventForTesting(.event(.init(
            seq: 2, ts: "2026-01-01T00:00:01Z", type: "modify",
            path: "Nucleic/Only.md", origin: .user)))
        try await Task.sleep(for: .seconds(2.2))
        #expect(await fixture.service.syncCountForTesting() == count)
        await fixture.service.stop()
        await fixture.manager.stop()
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

    /// A wikilink Nucleic cannot follow says nothing about whether the edge should exist, but the
    /// unresolved target used to be silently dropped from the desired set — which made the edge the
    /// graph still held look deleted, and deleted it. Intentional removals must still apply.
    @Test func unresolvedRelationTargetKeepsTheEdgeWhileRealRemovalsStillApply() async throws {
        let fixture = try await makeFixture()
        try await seed(fixture.store)
        _ = await fixture.service.syncNow()
        let path = fixture.vault.appendingPathComponent("Nucleic/A.md")

        let note = try readNote(path)
        #expect(note.relations == [
            ObsidianKnowledgeRelation(type: "old_edge", targetFile: "B"),
        ])
        try writeNote(ObsidianKnowledgeNote(
            uid: note.uid, name: note.name, type: note.type, createdAt: note.createdAt,
            updatedAt: note.updatedAt, observations: note.observations,
            relations: [ObsidianKnowledgeRelation(
                type: "old_edge", targetFile: "B-renamed-by-hand")],
            anchors: note.anchors), to: path)

        let broken = await fixture.service.syncNow()
        #expect(broken.errors.contains { $0.contains("unresolved") && $0.contains("refused") })
        #expect(broken.errors.contains { $0.contains("kept its existing relations") })
        let kept = try #require(try await fixture.store.entityRecord(name: "A"))
        #expect(kept.relations.contains {
            $0.direction == .outgoing && $0.type == "old_edge" && $0.neighborName == "B"
        })
        // The re-export repairs the link the user broke instead of ratifying its loss.
        let repaired = try readNote(path)
        #expect(repaired.relations == [
            ObsidianKnowledgeRelation(type: "old_edge", targetFile: "B"),
        ])

        // The same note with the relation genuinely removed — every remaining target resolves —
        // still deletes the edge. Retaining unresolved targets must not become "never delete".
        try writeNote(ObsidianKnowledgeNote(
            uid: repaired.uid, name: repaired.name, type: repaired.type,
            createdAt: repaired.createdAt, updatedAt: repaired.updatedAt,
            observations: repaired.observations, relations: [], anchors: repaired.anchors),
            to: path)
        _ = await fixture.service.syncNow()
        let pruned = try #require(try await fixture.store.entityRecord(name: "A"))
        #expect(!pruned.relations.contains { $0.direction == .outgoing && $0.type == "old_edge" })
        #expect(try await fixture.store.entityRecord(name: "B") != nil)
        await fixture.manager.stop()
    }

    /// Observation text was flattened, but entity names and relation types were not: a raw control
    /// character or a newline in either rendered a heading or a bullet the parser could never match
    /// again, stranding the note Nucleic had just written — and with it, the base snapshot.
    @Test func hostileNamesAndRelationTypesExportAndParseBackWithoutStrandingTheNote() async throws {
        let name = "Hydra\u{1}\nBreaker \"q\" [[b]] -> [[Ghost]]"
        let edge = "breaks\nout -> [[Elsewhere]]"
        let fixture = try await makeFixture()
        _ = try await fixture.store.add(KnowledgeAddRequest(
            entities: [
                KnowledgeEntityUpsert(name: name, type: "component", observations: ["fact"]),
                KnowledgeEntityUpsert(name: "Plain", type: "component", observations: ["fact"]),
            ],
            relations: [KnowledgeRelationUpsert(from: name, to: "Plain", type: edge)]))

        let first = await fixture.service.syncNow()
        #expect(first.errors.isEmpty)
        #expect(first.entitiesExported == 2)

        let folder = fixture.vault.appendingPathComponent("Nucleic", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "md" && $0.lastPathComponent != "_Index.md" }
        let url = try #require(files.first { ((try? readNote($0))?.name) == name })
        let note = try readNote(url)

        // The name rides in JSON-quoted frontmatter, so it comes back byte for byte; the H1 is only
        // ever the flattened display form, and the parser compares against that same flattening.
        #expect(note.name == name)
        // A relation type has no escape of its own, so it is flattened once at render time and
        // parses back to exactly that — never split at the separator it contains, never dropped.
        #expect(note.relations == [ObsidianKnowledgeRelation(
            type: ObsidianKnowledgeMarkdown.relationType(edge), targetFile: "Plain")])
        #expect(!note.relations[0].type.contains("\n"))
        let raw = try String(contentsOf: url, encoding: .utf8)
        #expect(!raw.contains("\u{1}"))
        #expect(raw.contains("# Hydra"))

        // Reading its own note back unchanged is the property that keeps the base snapshot moving.
        let second = await fixture.service.syncNow()
        #expect(second.errors.isEmpty)
        #expect(second.entitiesExported == 0)
        #expect(second.entitiesImported == 0)
        #expect(second.observationChanges == 0)
        #expect(second.conflicts.isEmpty)
        await fixture.manager.stop()
    }

    /// A relation type the note format cannot express is invisible in every note Nucleic is able to
    /// write, and the delete sweep used to read that enforced absence as the user removing the
    /// edge — destroying it with no error and no conflict copy. It is the same failure the
    /// unresolved-target rule prevents, arriving through a different door: the note is not a
    /// complete statement of this entity's edges, so an edge missing from it proves nothing.
    @Test func unrepresentableRelationTypeSurvivesTheSweepWhileRealRemovalsStillApply() async throws {
        let fixture = try await makeFixture()
        try await seed(fixture.store)
        _ = await fixture.service.syncNow()
        let path = fixture.vault.appendingPathComponent("Nucleic/A.md")

        // The graph accepts this edge — `add` trims whitespace and newlines, and a control
        // character is neither — but rendering flattens it away to nothing.
        let unrenderable = "\u{1}"
        #expect(ObsidianKnowledgeMarkdown.relationType(unrenderable).isEmpty)
        _ = try await fixture.store.add(KnowledgeAddRequest(
            relations: [KnowledgeRelationUpsert(from: "A", to: "B", type: unrenderable)]))
        let seeded = try #require(try await fixture.store.entityRecord(name: "A"))
        #expect(seeded.relations.contains { $0.direction == .outgoing && $0.type == unrenderable })

        // Edit the note the way a user would, leaving its one representable relation in place.
        let note = try readNote(path)
        #expect(note.relations == [ObsidianKnowledgeRelation(type: "old_edge", targetFile: "B")])
        let firstObservation = try #require(note.observations.first)
        try writeNote(ObsidianKnowledgeNote(
            uid: note.uid, name: note.name, type: note.type, createdAt: note.createdAt,
            updatedAt: note.updatedAt,
            observations: [ObsidianKnowledgeObservation(
                id: firstObservation.id, text: "edited in obsidian")]
                + note.observations.dropFirst(),
            relations: note.relations, anchors: note.anchors), to: path)

        let report = await fixture.service.syncNow()
        #expect(report.errors.contains { $0.contains("not representable in a note") })
        let kept = try #require(try await fixture.store.entityRecord(name: "A"))
        #expect(kept.relations.contains { $0.direction == .outgoing && $0.type == unrenderable })
        // The edit itself still landed, so this is not "the sync gave up on A".
        #expect(kept.observations.contains { $0.text == "edited in obsidian" })
        #expect(kept.relations.contains {
            $0.direction == .outgoing && $0.type == "old_edge" && $0.neighborName == "B"
        })

        // The other half: an edge the note *can* carry, genuinely removed by the user, is still
        // deleted. Keeping unrepresentable edges must not decay into never deleting anything.
        let current = try readNote(path)
        try writeNote(ObsidianKnowledgeNote(
            uid: current.uid, name: current.name, type: current.type, createdAt: current.createdAt,
            updatedAt: current.updatedAt, observations: current.observations,
            relations: [], anchors: current.anchors), to: path)
        _ = await fixture.service.syncNow()
        let pruned = try #require(try await fixture.store.entityRecord(name: "A"))
        #expect(!pruned.relations.contains { $0.direction == .outgoing && $0.type == "old_edge" })
        #expect(pruned.relations.contains { $0.direction == .outgoing && $0.type == unrenderable })
        await fixture.manager.stop()
    }

    /// `sanitize` never truncated, so a long entity name produced a filename past `NAME_MAX` and
    /// every write of it failed with `ENAMETOOLONG` — permanently, for the whole vault, because
    /// `saveBase` was the last statement in the sync and never ran.
    @Test func overLongEntityNamesProduceWritableFilenamesAndDoNotFreezeTheBase() async throws {
        let fixture = try await makeFixture()
        let long = String(repeating: "L", count: 300)
        // Shares its first 200 bytes with `long`, so the two collide *after* truncation — proving
        // the collision suffix still separates them on top of the cap.
        let twin = String(repeating: "L", count: 260) + " twin"
        try await addEntity(fixture.store, name: "Normal", observations: ["fine"])
        try await addEntity(fixture.store, name: long, observations: ["huge"])
        try await addEntity(fixture.store, name: twin, observations: ["huge twin"])

        let first = await fixture.service.syncNow()
        #expect(first.errors.isEmpty)
        #expect(first.entitiesExported == 3)

        let folder = fixture.vault.appendingPathComponent("Nucleic", isDirectory: true)
        let filenames = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".md") && $0 != "_Index.md" }
        #expect(filenames.count == 3)
        for filename in filenames {
            #expect(filename.utf8.count <= 255)
        }

        // Every entity, long-named included, is in the base carrying the hash of what is on disk.
        let hashes = try baseHashes(fixture.state)
        for name in ["Normal", long, twin] {
            let filename = try #require(filenames.first {
                ((try? readNote(folder.appendingPathComponent($0)))?.name) == name
            })
            let onDisk = try Data(contentsOf: folder.appendingPathComponent(filename))
            #expect(hashes[name] == ObsidianContentHash.etag(onDisk))
        }

        // A second pass with nothing to do is the observable form of "the base advanced".
        let second = await fixture.service.syncNow()
        #expect(second.errors.isEmpty)
        #expect(second.entitiesExported == 0)
        #expect(second.conflicts.isEmpty)
        #expect(try conflictFiles(fixture.vault).isEmpty)
        await fixture.manager.stop()
    }

    /// The cap removes the `ENAMETOOLONG` source, but a write can still fail for reasons Nucleic
    /// does not control — a full disk, a read-only vault. Those must hold back one entity, not
    /// unwind the sync before it can persist the base for everything that did write.
    @Test func anEntityWhoseNoteCannotBeWrittenHoldsBackOnlyItsOwnBaseRow() async throws {
        let fixture = try await makeFixture()
        try await addEntity(fixture.store, name: "Normal", observations: ["fine"])
        try await addEntity(fixture.store, name: "Blocked", observations: ["blocked"])
        // A directory standing exactly where the note has to go: one entity's write fails and only
        // that one, which is the shape of a full disk without needing one.
        try FileManager.default.createDirectory(
            at: fixture.vault.appendingPathComponent("Nucleic/Blocked.md", isDirectory: true),
            withIntermediateDirectories: true)

        let first = await fixture.service.syncNow()
        #expect(first.errors.contains {
            $0.contains("Blocked") && $0.contains("could not be written")
        })
        #expect(first.entitiesExported == 1)

        // `saveBase` still ran, and it advanced for the entity that did write.
        let hashes = try baseHashes(fixture.state)
        let normal = fixture.vault.appendingPathComponent("Nucleic/Normal.md")
        #expect(hashes["Normal"] == ObsidianContentHash.etag(try Data(contentsOf: normal)))
        // Blocked never exported and has no earlier row to carry forward, so it stays out of the
        // base rather than being recorded as a note that exists.
        #expect(hashes["Blocked"] == nil)
        // Held back, not deleted: an entity Nucleic could not write is not a user deletion.
        #expect(try await fixture.store.entityRecord(name: "Blocked") != nil)

        let second = await fixture.service.syncNow()
        #expect(second.entitiesExported == 0)
        #expect(second.errors.contains { $0.contains("Blocked") })
        #expect(try conflictFiles(fixture.vault).isEmpty)
        #expect(try await fixture.store.entityRecord(name: "Blocked") != nil)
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
