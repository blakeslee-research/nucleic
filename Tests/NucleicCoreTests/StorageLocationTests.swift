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

    @Test func hydrangeaVolumeProofIsTransientAndOwnedByResolvedLocations() throws {
        let scratch = try Scratch()
        let configured = try scratch.makeDirectory("hydrangea-volume")
        try scratch.store.update { $0[.hydrangeaStore] = configured }
        let identity = StorageVolumeIdentity(
            deviceNumber: 41, volumeUUID: "volume-a",
            physicalDeviceID: "test-device-a")
        let resolution = StorageVolumeIdentity.Resolution(
            resolvedURL: configured.resolvingSymlinksInPath().standardizedFileURL,
            identity: identity)

        let outcome = StorageLocationPreflight.run(
            store: scratch.store, dataRoot: scratch.dataRoot,
            volumeIdentityResolver: { _, _ in resolution })

        #expect(outcome.locations.hydrangeaStoreIsEffectivelyOverridden)
        #expect(outcome.locations.hydrangeaVolumeResolution == resolution)
        #expect(outcome.locations.hydrangeaStoreAuthorityID != nil)
        #expect(
            outcome.locations.hydrangeaStoreAuthorityCanonicalRoot
                == StorageVolumeIdentity.canonicalComparisonPath(for: configured))
        let separatelyResolved = ResolvedStorageLocations.resolve(
            document: try scratch.store.load(), dataRoot: scratch.dataRoot)
        #expect(separatelyResolved.hydrangeaVolumeResolution == nil)
        #expect(separatelyResolved.hydrangeaStoreAuthorityID == nil)
    }

    @Test func defaultPathSymlinkIsAnEffectiveOverrideWithAFullProof() throws {
        let scratch = try Scratch()
        let external = try scratch.makeDirectory("external-hydrangea")
        let nominalDefault = StorageDomain.hydrangeaStore.defaultRoot(
            dataRoot: scratch.dataRoot)
        try FileManager.default.createSymbolicLink(
            at: nominalDefault, withDestinationURL: external)
        let identity = StorageVolumeIdentity(
            deviceNumber: 42, volumeUUID: "external-volume",
            physicalDeviceID: "test-external-device")
        let resolution = StorageVolumeIdentity.Resolution(
            resolvedURL: external.resolvingSymlinksInPath().standardizedFileURL,
            identity: identity)

        let outcome = StorageLocationPreflight.run(
            store: scratch.store, dataRoot: scratch.dataRoot,
            volumeIdentityResolver: { _, _ in resolution })

        #expect(!outcome.isBlocking)
        #expect(!outcome.locations.isOverridden(.hydrangeaStore))
        #expect(outcome.locations.hydrangeaStoreIsEffectivelyOverridden)
        #expect(
            outcome.locations.hydrangeaStore.path
                == external.resolvingSymlinksInPath().standardizedFileURL.path)
        #expect(outcome.locations.hydrangeaVolumeResolution == resolution)
        let identifier = try #require(outcome.locations.hydrangeaStoreAuthorityID)
        #expect(
            try StorageVolumeIdentity.readRootAuthorityIdentifier(at: external) == identifier)
    }

    @Test func symlinkedDefaultParentStaysLexicalAndClassifiesAsAnOverride() throws {
        let scratch = try Scratch()
        let external = try scratch.makeDirectory("external-parent")
        let linkedParent = scratch.dataRoot.appendingPathComponent(
            "hydrangea", isDirectory: true)
        try FileManager.default.createSymbolicLink(
            at: linkedParent, withDestinationURL: external)
        let computedDefault = linkedParent.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(
            at: external.appendingPathComponent("store", isDirectory: true),
            withIntermediateDirectories: true)

        let lexicalDefault = try #require(StorageVolumeIdentity.lexicalDefaultRoot(
            dataRoot: scratch.dataRoot, computedDefault: computedDefault))
        let actual = try #require(StorageVolumeIdentity.resolvingCanonicalDirectoryURL(
            of: computedDefault))

        #expect(
            StorageVolumeIdentity.lexicalComparisonPath(for: lexicalDefault)
                == scratch.dataRoot.appendingPathComponent("hydrangea/store").path)
        #expect(
            !StorageVolumeIdentity.canonicalPathsEqual(
                StorageVolumeIdentity.canonicalComparisonPath(for: actual),
                StorageVolumeIdentity.lexicalComparisonPath(for: lexicalDefault),
                volumeContaining: scratch.dataRoot))
    }

    @Test func canonicalRootComparisonUsesDarwinVolumeCaseSemantics() throws {
        #if canImport(Darwin)
        let scratch = try Scratch()
        let values = try scratch.root.resourceValues(
            forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        guard values.volumeSupportsCaseSensitiveNames == false else { return }
        let canonical = StorageVolumeIdentity.canonicalComparisonPath(for: scratch.root)
        #expect(StorageVolumeIdentity.canonicalPathsEqual(
            canonical, canonical.uppercased(), volumeContaining: scratch.root))
        #endif
    }

    @Test func rootAuthorityIdentifierBindsOneDirectoryIncarnation() throws {
        let scratch = try Scratch()
        let root = try scratch.makeDirectory("authority-root")
        let original = try StorageVolumeIdentity.prepareRootAuthorityIdentifier(at: root)
        #expect(try StorageVolumeIdentity.prepareRootAuthorityIdentifier(at: root) == original)

        let aside = scratch.root.appendingPathComponent("authority-root-aside", isDirectory: true)
        try FileManager.default.moveItem(at: root, to: aside)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let replacement = try StorageVolumeIdentity.prepareRootAuthorityIdentifier(at: root)

        #expect(replacement != original)
        #expect(try StorageVolumeIdentity.readRootAuthorityIdentifier(at: aside) == original)
        #expect(try StorageVolumeIdentity.readRootAuthorityIdentifier(at: root) == replacement)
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

    @Test func volumeIdentityRequiresDeviceNumberAndStableUUID() {
        let first = StorageVolumeIdentity(
            deviceNumber: 41, volumeUUID: "volume-a",
            physicalDeviceID: "linux-by-id:wwn-a")
        let replacement = StorageVolumeIdentity(
            deviceNumber: 41, volumeUUID: "volume-b",
            physicalDeviceID: "linux-by-id:wwn-a")

        #expect(first != replacement)
    }

    @Test func linuxByIDSelectionPrefersStableAliasesDeterministically() {
        let source = "/dev/nvme0n1p2"
        let aliases = [
            StorageVolumeIdentity.LinuxByIDAlias(
                basename: "usb-z", resolvedTarget: source),
            StorageVolumeIdentity.LinuxByIDAlias(
                basename: "scsi-b", resolvedTarget: source),
            StorageVolumeIdentity.LinuxByIDAlias(
                basename: "ata-c", resolvedTarget: source),
            StorageVolumeIdentity.LinuxByIDAlias(
                basename: "nvme-eui.d", resolvedTarget: source),
            StorageVolumeIdentity.LinuxByIDAlias(
                basename: "wwn-z", resolvedTarget: source),
            StorageVolumeIdentity.LinuxByIDAlias(
                basename: "wwn-a", resolvedTarget: source),
        ]

        #expect(StorageVolumeIdentity.preferredLinuxByIDAlias(
            mountedSource: source, aliases: aliases) == "wwn-a")
        #expect(StorageVolumeIdentity.preferredLinuxByIDAlias(
            mountedSource: source, aliases: Array(aliases.reversed())) == "wwn-a")
    }

    @Test func linuxByIDSelectionMatchesTheMountedPartition() {
        let source = "/dev/sda1"
        let aliases = [
            StorageVolumeIdentity.LinuxByIDAlias(
                basename: "wwn-whole-disk", resolvedTarget: "/dev/sda"),
            StorageVolumeIdentity.LinuxByIDAlias(
                basename: "ata-disk-part1", resolvedTarget: source),
        ]

        #expect(StorageVolumeIdentity.preferredLinuxByIDAlias(
            mountedSource: source, aliases: aliases) == "ata-disk-part1")
        #expect(StorageVolumeIdentity.preferredLinuxByIDAlias(
            mountedSource: "/dev/sda2", aliases: aliases) == nil)
    }

    @Test func darwinMediaUUIDParticipatesInVolumeIdentity() {
        let first = StorageVolumeIdentity(
            deviceNumber: 41, volumeUUID: "volume-a",
            physicalDeviceID: "darwin-iomedia:aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")
        let replacement = StorageVolumeIdentity(
            deviceNumber: 41, volumeUUID: "volume-a",
            physicalDeviceID: "darwin-iomedia:bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb")

        #expect(first != replacement)
    }

    @Test func missingPhysicalIdentityMakesOnlyAnOverrideUnprobeable() throws {
        let scratch = try Scratch()
        let configured = try scratch.makeDirectory("missing-physical-identity")
        try scratch.store.update { $0[.hydrangeaStore] = configured }
        let missingPhysical = StorageVolumeIdentity.Resolution(
            resolvedURL: configured,
            identity: StorageVolumeIdentity(
                deviceNumber: 41, volumeUUID: "volume-a", physicalDeviceID: ""))

        let overridden = StorageLocationPreflight.run(
            store: scratch.store, dataRoot: scratch.dataRoot,
            volumeIdentityResolver: { _, _ in missingPhysical })
        #expect(overridden.isBlocking)
        #expect(overridden.locations.hydrangeaVolumeResolution == nil)

        try scratch.store.update { $0[.hydrangeaStore] = nil }
        let defaultRoot = StorageLocationPreflight.run(
            store: scratch.store, dataRoot: scratch.dataRoot,
            volumeIdentityResolver: { _, _ in nil })
        #expect(!defaultRoot.isBlocking)
        #expect(!defaultRoot.locations.hydrangeaStoreIsEffectivelyOverridden)
    }

    @Test func volumeIdentityRequiresLinuxMountProvenanceWhenRecorded() {
        let first = StorageVolumeIdentity(
            deviceNumber: 41, volumeUUID: "volume-a", physicalDeviceID: "linux-by-id:wwn-a",
            linuxMountProvenance: .init(root: "/source", mountPoint: "/mnt/copies"))
        let exposedUnderlyingMount = StorageVolumeIdentity(
            deviceNumber: 41, volumeUUID: "volume-a", physicalDeviceID: "linux-by-id:wwn-a",
            linuxMountProvenance: .init(root: "/", mountPoint: "/"))

        #expect(first != exposedUnderlyingMount)
    }

    @Test func resolvedVolumeURLIsStableWhenMissingLeafIsCreated() throws {
        #if canImport(Darwin)
        let scratch = try Scratch()
        let parent = try scratch.makeDirectory("volume-parent")
        let root = parent.appendingPathComponent("Nucleic Copies", isDirectory: true)
        let before = try #require(
            StorageVolumeIdentity.resolvingNearestExistingAncestor(of: root))

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let after = try #require(
            StorageVolumeIdentity.resolvingNearestExistingAncestor(of: root))

        #expect(before.resolvedURL == after.resolvedURL)
        #expect(before.resolvesSameRoot(as: after))
        #expect(before.identity == after.identity)
        #endif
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
