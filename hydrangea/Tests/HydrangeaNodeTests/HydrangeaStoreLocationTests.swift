import Foundation
import Testing

@testable import HydrangeaNode

/// SDK design §7.1: the `carbon/` store directory is never renamed in place. Existing installs
/// keep it; only installs with nothing to lose start at `hydrangea/store/`. These tests pin both
/// halves — the shipped (pre-flip) behavior, which must be indistinguishable from having no
/// resolver at all, and the post-flip behavior, which ships proven rather than proven later.
@Suite("Hydrangea store location")
struct HydrangeaStoreLocationTests {
    @Test("before the flip, every install resolves to the frozen carbon/ path")
    func inactiveResolutionIsAlwaysLegacy() throws {
        // Shipped default, and the same answer for a fresh install, a legacy install, and an
        // install that somehow already has state at the new path: the flag is the only input.
        #expect(HydrangeaStoreLocation.newInstallPathActivated == false)
        for populate in [[], ["carbon"], ["hydrangea/store"], ["carbon", "hydrangea/store"]] {
            let support = temporaryRoot()
            defer { try? FileManager.default.removeItem(at: support) }
            for relative in populate { try makeStore(at: support, relative: relative) }
            let resolved = HydrangeaStoreLocation.resolve(applicationSupport: support)
            #expect(resolved.isLegacyPath)
            #expect(resolved.root == support.appendingPathComponent("carbon", isDirectory: true))
            #expect(resolved.divergentStoreRoot == nil)
        }
    }

    @Test("an existing carbon/ install keeps its store after the flip")
    func populatedLegacyStoreIsKept() throws {
        let support = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: support) }
        try makeStore(at: support, relative: "carbon")

        let resolved = HydrangeaStoreLocation.resolve(applicationSupport: support, activated: true)
        #expect(resolved.isLegacyPath)
        #expect(resolved.root == HydrangeaStoreLocation.legacyRoot(applicationSupport: support))
        #expect(resolved.divergentStoreRoot == nil)
        // Nothing was created at the new path — this install must remain invisible to the flip.
        #expect(!FileManager.default.fileExists(
            atPath: HydrangeaStoreLocation.currentRoot(applicationSupport: support).path))
    }

    @Test("a fresh install after the flip starts at hydrangea/store/")
    func freshInstallUsesTheNewPath() {
        let support = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: support) }

        let resolved = HydrangeaStoreLocation.resolve(applicationSupport: support, activated: true)
        #expect(!resolved.isLegacyPath)
        #expect(resolved.root == support
            .appendingPathComponent("hydrangea", isDirectory: true)
            .appendingPathComponent("store", isDirectory: true))
        #expect(resolved.divergentStoreRoot == nil)
    }

    @Test("an install already at the new path stays there")
    func populatedNewPathIsKept() throws {
        let support = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: support) }
        try makeStore(at: support, relative: "hydrangea/store")

        let resolved = HydrangeaStoreLocation.resolve(applicationSupport: support, activated: true)
        #expect(!resolved.isLegacyPath)
        #expect(resolved.root == HydrangeaStoreLocation.currentRoot(applicationSupport: support))
        #expect(resolved.divergentStoreRoot == nil)
    }

    /// The rollback-and-forward case: an old build ran against a new-path install and filled a
    /// `carbon/` beside it. The newer build owns the longer history, so the new path wins — and
    /// the abandoned store is reported rather than silently ignored.
    @Test("two populated stores resolve to the new path and surface the other")
    func divergentStoresPreferTheNewPath() throws {
        let support = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: support) }
        try makeStore(at: support, relative: "hydrangea/store")
        try makeStore(at: support, relative: "carbon")

        let resolved = HydrangeaStoreLocation.resolve(applicationSupport: support, activated: true)
        #expect(!resolved.isLegacyPath)
        #expect(resolved.root == HydrangeaStoreLocation.currentRoot(applicationSupport: support))
        #expect(resolved.divergentStoreRoot
            == HydrangeaStoreLocation.legacyRoot(applicationSupport: support))
        // Diagnostic only: neither store is touched.
        #expect(HydrangeaStoreLocation.holdsStore(
            HydrangeaStoreLocation.legacyRoot(applicationSupport: support)))
    }

    /// An empty `carbon/` is what a build creates on first launch before anything is stored. If
    /// mere existence counted, every fresh install would pin itself to the legacy path forever.
    @Test("an empty or junk-only carbon/ is not a legacy install")
    func emptyDirectoriesDoNotCount() throws {
        let support = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: support) }
        let legacy = HydrangeaStoreLocation.legacyRoot(applicationSupport: support)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        #expect(!HydrangeaStoreLocation.holdsStore(legacy))

        // A stray file, and a directory that is not a project UUID, are both still "empty".
        try Data().write(to: legacy.appendingPathComponent(".DS_Store"))
        try FileManager.default.createDirectory(
            at: legacy.appendingPathComponent("scratch", isDirectory: true),
            withIntermediateDirectories: true)
        #expect(!HydrangeaStoreLocation.holdsStore(legacy))
        #expect(!HydrangeaStoreLocation
            .resolve(applicationSupport: support, activated: true).isLegacyPath)

        // A project directory is what makes it real.
        try FileManager.default.createDirectory(
            at: legacy.appendingPathComponent(UUID().uuidString, isDirectory: true),
            withIntermediateDirectories: true)
        #expect(HydrangeaStoreLocation.holdsStore(legacy))
    }

    /// The whole point of keeping the nested `hydrangea/` subtree name: the two roots are
    /// interchangeable, so a store is relocatable by a plain copy and `HydrangeaPersistencePaths`
    /// never learns which root it was handed.
    @Test("document paths below either root are identical relative to it")
    func theRelativeLayoutIsRootAgnostic() {
        let support = URL(fileURLWithPath: "/tmp/Application Support", isDirectory: true)
        let legacy = HydrangeaPersistencePaths(
            durabilityStoreRoot: HydrangeaStoreLocation.legacyRoot(applicationSupport: support))
        let current = HydrangeaPersistencePaths(
            durabilityStoreRoot: HydrangeaStoreLocation.currentRoot(applicationSupport: support))
        let relative: (URL, URL) -> String = { root, path in
            String(path.path.dropFirst(root.path.count))
        }
        let legacyRoot = HydrangeaStoreLocation.legacyRoot(applicationSupport: support)
        let currentRoot = HydrangeaStoreLocation.currentRoot(applicationSupport: support)
        for pair in [
            (legacy.pairedDevices, current.pairedDevices),
            (legacy.credentialTombstones, current.credentialTombstones),
            (legacy.meshDispatchQueue, current.meshDispatchQueue),
            (legacy.sessionAttribution, current.sessionAttribution),
            (legacy.sessionMirrors, current.sessionMirrors),
            (legacy.settings, current.settings),
            (legacy.importMarkers, current.importMarkers),
            (legacy.rollbackJournal, current.rollbackJournal),
        ] {
            #expect(relative(legacyRoot, pair.0) == relative(currentRoot, pair.1))
        }
        #expect(current.pairedDevices.path.hasSuffix(
            "/hydrangea/store/hydrangea/identity/paired-devices.json"))
    }

    /// Creates the shape a populated store has: a project directory under `relative`.
    private func makeStore(at support: URL, relative: String) throws {
        var root = support
        for component in relative.split(separator: "/") {
            root = root.appendingPathComponent(String(component), isDirectory: true)
        }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(UUID().uuidString, isDirectory: true)
                .appendingPathComponent("objects", isDirectory: true),
            withIntermediateDirectories: true)
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-store-location-\(UUID().uuidString)",
                isDirectory: true)
    }
}
