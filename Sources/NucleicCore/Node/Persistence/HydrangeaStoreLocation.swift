import Foundation

/// Where this device's durability store physically lives (SDK design §7.1).
///
/// The directory is spelled `carbon`, the pre-Hydrangea brand, and it is the one entry in the
/// rename inventory that cannot be migrated the way the others are. An atomic rename removes the
/// path an already-installed build opens, which breaks the rollback requirement outright. A
/// compatibility symlink is not a Windows design. Copy-then-dual-write is defensible for a
/// settings file and indefensible here: this tree holds shard blobs governed by a user-set
/// `diskCapGiB`, so the copy can be tens of gigabytes and the dual-write window doubles a budget
/// the user chose.
///
/// So the store is not migrated at all. **Existing installs keep `carbon/` untouched, forever;
/// only installs with nothing to lose start at the new path.** Nobody's bytes move, which means
/// no window in which a rollback finds half a store.
///
///     <Application Support>/carbon/             # every install that predates the flip
///     <Application Support>/hydrangea/store/    # installs created after it
///
/// The layout *below* the root is deliberately identical in both — including the nested
/// `hydrangea/` document subtree, whose doubled name at the new path is the price of the two
/// roots being freely interchangeable. `HydrangeaPersistencePaths` stays a pure function of the
/// root, and moving a store is a plain directory copy.
///
/// ### The cost, stated plainly
///
/// An old build launched against a *new-path* install finds no store and starts empty. That is
/// the accepted trade (owner decision 2026-08-22): it applies only to installs created after the
/// flip, which by definition have no pre-flip history to lose, whereas the alternative — moving
/// existing stores — puts every long-lived install at risk to spare new ones. The store is
/// replicated, so a device that starts empty re-syncs from the mesh rather than losing state.
///
/// ### Why no recorded decision is needed
///
/// The resolution is a pure function of what is on disk, so it is stable across launches without
/// any sidecar marker to keep in sync: a legacy install always has a populated `carbon/`, and a
/// new-path install never does. The one failure mode — the store being transiently invisible —
/// is not made worse by this type, because a build that cannot see its store today already
/// creates an empty one.
public enum HydrangeaStoreLocation {
    /// Frozen: the physical directory every install to date opens.
    public static let legacyDirectoryName = "carbon"
    /// Path components, below Application Support, of the post-flip root.
    public static let currentPathComponents = ["hydrangea", "store"]

    /// Whether fresh installs get the new path yet.
    ///
    /// `false` until the §7.1 phase-9 flip, which is itself gated on the phase-8 repo/ABI
    /// cutover — the REVIEW this resolves requires a *tested* scheme before activation, not an
    /// activated one. With it down, `resolve` returns the legacy root unconditionally and this
    /// whole type is behavior-neutral, which is what makes it safe to land ahead of the cutover.
    public static let newInstallPathActivated = false

    /// Which root to open, and what else was found beside it.
    public struct Resolution: Sendable, Equatable {
        /// The store root to use. Always an absolute directory URL.
        public let root: URL
        /// True when `root` is the frozen `carbon/` path.
        public let isLegacyPath: Bool
        /// A second populated store found at the root that was *not* chosen, or nil.
        ///
        /// Only reachable by rolling an install back to a build that predates the flip and
        /// forward again: the old build creates and fills `carbon/` beside the new-path store.
        /// Neither store is deleted or merged — this is a diagnostic so the situation can be
        /// reported instead of silently resolving to one of them.
        public let divergentStoreRoot: URL?
    }

    /// Resolve the store root below `applicationSupport`.
    ///
    /// - Parameter activated: overrides `newInstallPathActivated`; tests use it to exercise the
    ///   post-flip behavior that production does not have yet.
    public static func resolve(
        applicationSupport: URL,
        activated: Bool = newInstallPathActivated,
        fileManager: FileManager = .default
    ) -> Resolution {
        let legacy = legacyRoot(applicationSupport: applicationSupport)
        let current = currentRoot(applicationSupport: applicationSupport)
        guard activated else {
            return Resolution(root: legacy, isLegacyPath: true, divergentStoreRoot: nil)
        }
        // The new root wins when both hold state, because "both" can only mean a new-path
        // install that an older build rolled back onto — and the build asking is the newer one.
        // Choosing the legacy root there would strand everything written before the rollback,
        // which is the larger history of the two.
        if holdsStore(current, fileManager: fileManager) {
            return Resolution(
                root: current, isLegacyPath: false,
                divergentStoreRoot: holdsStore(legacy, fileManager: fileManager) ? legacy : nil)
        }
        if holdsStore(legacy, fileManager: fileManager) {
            return Resolution(root: legacy, isLegacyPath: true, divergentStoreRoot: nil)
        }
        return Resolution(root: current, isLegacyPath: false, divergentStoreRoot: nil)
    }

    public static func legacyRoot(applicationSupport: URL) -> URL {
        applicationSupport.appendingPathComponent(legacyDirectoryName, isDirectory: true)
    }

    public static func currentRoot(applicationSupport: URL) -> URL {
        currentPathComponents.reduce(applicationSupport) {
            $0.appendingPathComponent($1, isDirectory: true)
        }
    }

    /// Whether `root` holds actual durability state, rather than merely existing.
    ///
    /// Existence alone is the wrong test: an empty `carbon/` is exactly what a build creates on
    /// first launch before anything is stored, so treating it as "this is a legacy install"
    /// would pin every fresh install to the legacy path forever. The two shapes that mean state
    /// is present are a project directory (`<root>/<projectUUID>/`, `HydrangeaShardStore`'s
    /// layout) and the node-document subtree (`<root>/hydrangea/`, `HydrangeaPersistencePaths`).
    static func holdsStore(_ root: URL, fileManager: FileManager = .default) -> Bool {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles])
        else { return false }
        return entries.contains { entry in
            let name = entry.lastPathComponent
            return name == "hydrangea" || UUID(uuidString: name) != nil
        }
    }
}
