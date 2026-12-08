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

    // MARK: Resolution

    // MARK: Usability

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

    @Test func overriddenRootPhysicalIdentityRejectsBitIdenticalFilesystemClone() {
        let first = StorageVolumeIdentity(
            deviceNumber: 41, volumeUUID: "volume-a",
            physicalDeviceID: "linux-by-id:wwn-original")
        let replacement = StorageVolumeIdentity(
            deviceNumber: 41, volumeUUID: "volume-a",
            physicalDeviceID: "linux-by-id:wwn-clone")

        #expect(first != replacement)
    }

    @Test func unreadableSettingsBlockLaunch() throws {
        let scratch = try Scratch()
        try Data("{{{".utf8).write(to: scratch.store.fileURL)
        let outcome = StorageLocationPreflight.run(
            store: scratch.store, dataRoot: scratch.dataRoot)
        #expect(outcome.isBlocking)
        #expect(outcome.readError != nil)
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

}
