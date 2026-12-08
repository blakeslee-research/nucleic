import Foundation
import Testing

@testable import HydrangeaNode

/// SDK design §7.1: the `carbon/` store directory is never renamed in place. Existing installs
/// keep it; only installs with nothing to lose start at `hydrangea/store/`. These tests pin both
/// halves — the shipped (pre-flip) behavior, which must be indistinguishable from having no
/// resolver at all, and the post-flip behavior, which ships proven rather than proven later.
@Suite("Hydrangea store location")
struct HydrangeaStoreLocationTests {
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
