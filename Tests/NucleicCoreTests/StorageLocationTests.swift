import Foundation
import Testing

@testable import NucleicCore

/// The settings file, resolution, and — the part that actually protects data — replaying a move
/// that a crash interrupted.
@Suite struct StorageLocationTests {

    // MARK: Scratch

    private final class Scratch {
        let root: URL
        let dataRoot: URL
        let store: StorageLocationStore

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("storage-locations-tests-\(UUID().uuidString)")
            dataRoot = root.appendingPathComponent("support", isDirectory: true)
            try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
            store = StorageLocationStore(
                fileURL: dataRoot.appendingPathComponent(StorageLocationStore.fileName))
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        @discardableResult
        func makeDirectory(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    }

    // MARK: Document

    @Test func absentFileLoadsAsEmptyDocument() throws {
        let scratch = try Scratch()
        let document = try scratch.store.load()
        #expect(document.locations.isEmpty)
        #expect(document.pendingMove == nil)
    }

    @Test func emptyFileLoadsAsEmptyDocumentRatherThanCorruption() throws {
        let scratch = try Scratch()
        try Data().write(to: scratch.store.fileURL)
        #expect(try scratch.store.load().locations.isEmpty)
    }

    /// A corrupt file must never resolve to the defaults: that would open a fresh empty store at
    /// the canonical root and strand whatever the user had moved to another drive.
    @Test func corruptFileThrows() throws {
        let scratch = try Scratch()
        try Data("{ not json".utf8).write(to: scratch.store.fileURL)
        #expect(throws: (any Error).self) { try scratch.store.load() }
    }

    @Test func roundTripPreservesUnknownDomainKeys() throws {
        let scratch = try Scratch()
        var document = StorageLocationsDocument()
        document[.hydrangeaStore] = URL(fileURLWithPath: "/Volumes/Big/Nucleic Copies")
        // A domain a newer channel knows about and this build doesn't.
        document.locations["quantumFoam"] = "/Volumes/Big/Nucleic Foam"
        try scratch.store.save(document)

        var reloaded = try scratch.store.load()
        #expect(reloaded[.hydrangeaStore]?.path == "/Volumes/Big/Nucleic Copies")
        #expect(reloaded.locations["quantumFoam"] == "/Volumes/Big/Nucleic Foam")

        // Writing through this build must not drop the key it can't name.
        reloaded[.sessions] = URL(fileURLWithPath: "/Volumes/Big/Nucleic Chats")
        try scratch.store.save(reloaded)
        #expect(try scratch.store.load().locations["quantumFoam"] == "/Volumes/Big/Nucleic Foam")
    }

    @Test func clearingADomainRemovesItsKey() throws {
        let scratch = try Scratch()
        try scratch.store.update { $0[.projects] = URL(fileURLWithPath: "/Volumes/Big/Data") }
        try scratch.store.update { $0[.projects] = nil }
        #expect(try scratch.store.load()[.projects] == nil)
    }

    /// A journal written before `strategy` existed must decode as `.copy` — the reading that never
    /// concludes a move finished on the strength of a source that merely isn't mounted.
    @Test func journalWithoutStrategyDecodesAsCopy() throws {
        let json = """
            {
              "version": 1,
              "locations": {},
              "pendingMove": {
                "domain": "sessions",
                "source": "/a",
                "destination": "/b",
                "phase": "copying",
                "startedAt": "2026-01-01T00:00:00Z"
              }
            }
            """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let document = try decoder.decode(
            StorageLocationsDocument.self, from: Data(json.utf8))
        #expect(document.pendingMove?.strategy == .copy)
    }

    // MARK: Resolution

    @Test func unsetDomainsResolveToDefaultsUnderTheDataRoot() throws {
        let scratch = try Scratch()
        let locations = ResolvedStorageLocations.defaults(dataRoot: scratch.dataRoot)
        // Compared by path: the defaults are built with `isDirectory: true`, so a `URL ==` here
        // would be testing the trailing slash rather than the location.
        #expect(locations.sessions.path == scratch.dataRoot.appendingPathComponent("sessions").path)
        #expect(
            locations.containers.path == scratch.dataRoot.appendingPathComponent("containers").path)
        #expect(
            locations.virtualMachines.path
                == scratch.dataRoot.appendingPathComponent("macvms").path)
        #expect(locations.projects.path == scratch.dataRoot.appendingPathComponent("projects").path)
        #expect(locations.overriddenDomains.isEmpty)
    }

    @Test func recordedOverrideWinsAndIsReportedAsOverridden() throws {
        let scratch = try Scratch()
        let elsewhere = try scratch.makeDirectory("elsewhere")
        var document = StorageLocationsDocument()
        document[.hydrangeaStore] = elsewhere
        let locations = ResolvedStorageLocations.resolve(
            document: document, dataRoot: scratch.dataRoot)

        #expect(locations.hydrangeaStore == elsewhere.standardizedFileURL)
        #expect(locations.isOverridden(.hydrangeaStore))
        #expect(!locations.isOverridden(.sessions))
        // Non-relocatable state still hangs off the canonical root.
        #expect(locations.dataRoot == scratch.dataRoot)
    }

    // MARK: Usability

    @Test func usableRootsAreExistingWritableDirectoriesOrCreatableOnes() throws {
        let scratch = try Scratch()
        let existing = try scratch.makeDirectory("existing")
        #expect(StorageLocationPreflight.isUsable(existing))
        // Not there yet, but its parent is: the ordinary first launch after choosing a location.
        #expect(StorageLocationPreflight.isUsable(existing.appendingPathComponent("child")))
        // The drive isn't mounted: neither the root nor its parent exists.
        #expect(!StorageLocationPreflight.isUsable(
            URL(fileURLWithPath: "/Volumes/NotMounted-\(UUID().uuidString)/Nucleic Copies")))
    }

    // MARK: Preflight

    @Test func missingOverriddenRootBlocksLaunch() throws {
        let scratch = try Scratch()
        let missing = URL(
            fileURLWithPath: "/Volumes/Gone-\(UUID().uuidString)/Nucleic Copies")
        try scratch.store.update { $0[.hydrangeaStore] = missing }

        let outcome = StorageLocationPreflight.run(
            store: scratch.store, dataRoot: scratch.dataRoot)
        #expect(outcome.isBlocking)
        #expect(outcome.unavailable.map(\.domain) == [.hydrangeaStore])
    }

    @Test func missingDefaultRootDoesNotBlockLaunch() throws {
        let scratch = try Scratch()
        // Nothing has been created under the data root yet — a first launch, not a problem.
        let outcome = StorageLocationPreflight.run(
            store: scratch.store, dataRoot: scratch.dataRoot)
        #expect(!outcome.isBlocking)
    }

    @Test func unreadableSettingsBlockLaunch() throws {
        let scratch = try Scratch()
        try Data("{{{".utf8).write(to: scratch.store.fileURL)
        let outcome = StorageLocationPreflight.run(
            store: scratch.store, dataRoot: scratch.dataRoot)
        #expect(outcome.isBlocking)
        #expect(outcome.readError != nil)
    }

    @Test func revertToDefaultClearsTheOverrideWithoutTouchingFiles() throws {
        let scratch = try Scratch()
        let elsewhere = try scratch.makeDirectory("elsewhere")
        try Data("shard".utf8).write(to: elsewhere.appendingPathComponent("a"))
        try scratch.store.update { $0[.sessions] = elsewhere }

        try StorageLocationPreflight.revertToDefault(domain: .sessions, store: scratch.store)

        #expect(try scratch.store.load()[.sessions] == nil)
        #expect(scratch.exists(elsewhere.appendingPathComponent("a")))
    }

    // MARK: Journal replay

    private func journal(
        _ scratch: Scratch,
        domain: StorageDomain = .sessions,
        source: URL,
        destination: URL,
        phase: PendingStorageMove.Phase,
        strategy: PendingStorageMove.Strategy
    ) throws {
        try scratch.store.update { document in
            document.pendingMove = PendingStorageMove(
                domain: domain.rawValue, source: source.path, destination: destination.path,
                phase: phase, strategy: strategy, startedAt: Date())
        }
    }

    @Test func interruptedCopyDiscardsThePartialDestination() throws {
        let scratch = try Scratch()
        let source = try scratch.makeDirectory("source")
        let destination = try scratch.makeDirectory("destination")
        try Data("whole".utf8).write(to: source.appendingPathComponent("a"))
        try Data("part".utf8).write(to: destination.appendingPathComponent("a"))
        try journal(scratch, source: source, destination: destination,
                    phase: .copying, strategy: .copy)

        let outcome = StorageLocationPreflight.run(
            store: scratch.store, dataRoot: scratch.dataRoot)

        #expect(!scratch.exists(destination))
        #expect(scratch.exists(source.appendingPathComponent("a")))
        #expect(try scratch.store.load().pendingMove == nil)
        #expect(!outcome.isBlocking)
    }

    /// Under `.copy` a missing source means the drive is unmounted, not that the move finished —
    /// so the journal stays for a launch that can see it.
    @Test func interruptedCopyWithMissingSourceDefers() throws {
        let scratch = try Scratch()
        let source = URL(fileURLWithPath: "/Volumes/Gone-\(UUID().uuidString)/Nucleic Chats")
        let destination = try scratch.makeDirectory("destination")
        try scratch.store.update {
            $0[.sessions] = source
            $0.pendingMove = PendingStorageMove(
                domain: StorageDomain.sessions.rawValue, source: source.path,
                destination: destination.path, phase: .copying, strategy: .copy,
                startedAt: Date())
        }

        let outcome = StorageLocationPreflight.run(
            store: scratch.store, dataRoot: scratch.dataRoot)

        #expect(try scratch.store.load().pendingMove != nil)
        #expect(scratch.exists(destination))
        #expect(outcome.isBlocking)  // the recorded location is the unreachable source
    }

    /// `rename(2)` is atomic and consumes its source, so source-gone plus destination-present is
    /// proof the move completed even though the crash beat the record of it.
    @Test func interruptedRenameWithMissingSourceAdoptsTheDestination() throws {
        let scratch = try Scratch()
        let source = scratch.root.appendingPathComponent("source", isDirectory: true)
        let destination = try scratch.makeDirectory("destination")
        try Data("moved".utf8).write(to: destination.appendingPathComponent("a"))
        try journal(scratch, source: source, destination: destination,
                    phase: .copying, strategy: .rename)

        let outcome = StorageLocationPreflight.run(
            store: scratch.store, dataRoot: scratch.dataRoot)

        #expect(outcome.locations.sessions == destination.standardizedFileURL)
        #expect(try scratch.store.load()[.sessions] == destination.standardizedFileURL)
        #expect(try scratch.store.load().pendingMove == nil)
        #expect(!outcome.isBlocking)
    }

    @Test func interruptedRenameThatNeverRanKeepsTheSource() throws {
        let scratch = try Scratch()
        let source = try scratch.makeDirectory("source")
        let destination = scratch.root.appendingPathComponent("destination", isDirectory: true)
        try Data("whole".utf8).write(to: source.appendingPathComponent("a"))
        try journal(scratch, source: source, destination: destination,
                    phase: .copying, strategy: .rename)

        _ = StorageLocationPreflight.run(store: scratch.store, dataRoot: scratch.dataRoot)

        #expect(scratch.exists(source.appendingPathComponent("a")))
        #expect(try scratch.store.load()[.sessions] == nil)
        #expect(try scratch.store.load().pendingMove == nil)
    }

    /// Both present under `.rename` means the rename hasn't run and something else owns the
    /// destination. Deleting a path Nucleic didn't create is the one unrecoverable mistake.
    @Test func interruptedRenameWithBothPresentTouchesNothing() throws {
        let scratch = try Scratch()
        let source = try scratch.makeDirectory("source")
        let destination = try scratch.makeDirectory("destination")
        try Data("ours".utf8).write(to: source.appendingPathComponent("a"))
        try Data("someone else's".utf8).write(to: destination.appendingPathComponent("b"))
        try journal(scratch, source: source, destination: destination,
                    phase: .copying, strategy: .rename)

        _ = StorageLocationPreflight.run(store: scratch.store, dataRoot: scratch.dataRoot)

        #expect(scratch.exists(source.appendingPathComponent("a")))
        #expect(scratch.exists(destination.appendingPathComponent("b")))
        #expect(try scratch.store.load().pendingMove != nil)
    }

    @Test func committedCopyRetiresTheSource() throws {
        let scratch = try Scratch()
        let source = try scratch.makeDirectory("source")
        let destination = try scratch.makeDirectory("destination")
        try Data("old".utf8).write(to: source.appendingPathComponent("a"))
        try Data("new".utf8).write(to: destination.appendingPathComponent("a"))
        try scratch.store.update {
            $0[.sessions] = destination
            $0.pendingMove = PendingStorageMove(
                domain: StorageDomain.sessions.rawValue, source: source.path,
                destination: destination.path, phase: .committed, strategy: .copy,
                startedAt: Date())
        }

        let outcome = StorageLocationPreflight.run(
            store: scratch.store, dataRoot: scratch.dataRoot)

        #expect(!scratch.exists(source))
        #expect(scratch.exists(destination.appendingPathComponent("a")))
        #expect(try scratch.store.load().pendingMove == nil)
        #expect(!outcome.isBlocking)
    }

    @Test func committedMoveWithUnreachableDestinationDefers() throws {
        let scratch = try Scratch()
        let source = try scratch.makeDirectory("source")
        let destination = URL(fileURLWithPath: "/Volumes/Gone-\(UUID().uuidString)/Nucleic Chats")
        try scratch.store.update {
            $0[.sessions] = destination
            $0.pendingMove = PendingStorageMove(
                domain: StorageDomain.sessions.rawValue, source: source.path,
                destination: destination.path, phase: .committed, strategy: .copy,
                startedAt: Date())
        }

        let outcome = StorageLocationPreflight.run(
            store: scratch.store, dataRoot: scratch.dataRoot)

        #expect(scratch.exists(source))  // never deleted while the new location is unreachable
        #expect(try scratch.store.load().pendingMove != nil)
        #expect(outcome.isBlocking)
    }

    /// A journal naming a domain only a newer channel knows: leave it for the build that wrote it.
    @Test func journalForUnknownDomainIsDeferred() throws {
        let scratch = try Scratch()
        let source = try scratch.makeDirectory("source")
        try scratch.store.update {
            $0.pendingMove = PendingStorageMove(
                domain: "quantumFoam", source: source.path,
                destination: scratch.root.appendingPathComponent("d").path,
                phase: .copying, strategy: .copy, startedAt: Date())
        }

        _ = StorageLocationPreflight.run(store: scratch.store, dataRoot: scratch.dataRoot)

        #expect(try scratch.store.load().pendingMove != nil)
        #expect(scratch.exists(source))
    }
}
