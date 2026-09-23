import Foundation

/// The launch-time check that runs before anything opens a store.
///
/// Two jobs, in order. First finish whatever an earlier run started and didn't get to end — an
/// interrupted move is a recorded state, not a mystery, and each of its two states has exactly one
/// safe resolution. Then report any relocated root that isn't reachable right now, because the
/// user put it on a drive that isn't plugged in.
///
/// Everything here is deliberately synchronous and free of app types: it has to run in
/// `NucleicApp.init()`, before the metadata store is opened and before `AppStore` exists, and it
/// has to run identically in the headless host, which has no one to show a dialog to.
public enum StorageLocationPreflight {

    // MARK: - Results

    /// What replaying the journal did, for the log and for the "we tidied up after a crash" note.
    public enum ReplayAction: Sendable, Equatable {
        /// An in-flight copy was abandoned; the partial destination was discarded and the original
        /// is still the location of record.
        case discardedPartialCopy(domain: String, destination: String)
        /// An atomic same-volume rename had in fact completed; the new location was recorded.
        case adoptedCompletedRename(domain: String, destination: String)
        /// A verified, already-recorded move had its original retired.
        case retiredOldLocation(domain: String, source: String)
        /// The journal couldn't be resolved yet — usually because the drive involved is missing.
        /// It's left in place to be replayed once the drive is back.
        case deferred(domain: String, reason: String)
    }

    /// A relocated root that isn't there. The user is asked to reconnect the drive or to point the
    /// domain somewhere else; the app does not launch past this.
    public struct UnavailableRoot: Sendable, Equatable, Identifiable {
        public let domain: StorageDomain
        public let expectedPath: URL
        public var id: StorageDomain { domain }

        /// The likeliest reason, phrased for the dialog rather than for a log.
        public var explanation: String {
            "\(domain.displayName) is stored at “\(expectedPath.path)”, which isn’t available. "
                + "If that’s on an external drive, connect it and try again."
        }
    }

    public struct Outcome: Sendable {
        public let locations: ResolvedStorageLocations
        public let unavailable: [UnavailableRoot]
        public let replayed: [ReplayAction]
        /// Set when `storage-locations.json` exists but can't be read. Every root falls back to
        /// its default, which is emphatically *not* safe to launch on — see ``isBlocking``.
        public let readError: String?

        public var isBlocking: Bool { !unavailable.isEmpty || readError != nil }
    }

    // MARK: - Entry point

    /// Replay, resolve, and check. Never throws: a launch preflight that can throw is a launch
    /// that can crash before it can explain itself. Problems come back in ``Outcome``.
    public static func run(
        store: StorageLocationStore = StorageLocationStore(),
        dataRoot: URL = NucleicPaths.canonicalDataRoot,
        fileManager: FileManager = .default
    ) -> Outcome {
        run(
            store: store, dataRoot: dataRoot, fileManager: fileManager,
            volumeIdentityResolver: StorageVolumeIdentity.resolvingNearestExistingAncestor)
    }

    /// Identity-injection seam for tests. The returned resolution remains transient on the
    /// resolved-locations value; it is never written to `storage-locations.json`.
    static func run(
        store: StorageLocationStore,
        dataRoot: URL,
        fileManager: FileManager = .default,
        volumeIdentityResolver: StorageVolumeIdentity.Resolver
    ) -> Outcome {
        var document: StorageLocationsDocument
        var readError: String?
        do {
            document = try store.load()
        } catch {
            // Resolve to defaults so the caller has something to show a dialog with, and mark it
            // blocking. Launching on the defaults would silently start a second, empty store while
            // the user's real data sits on a drive nothing is looking at.
            document = StorageLocationsDocument()
            readError = error.localizedDescription
        }

        var replayed: [ReplayAction] = []
        if readError == nil, document.pendingMove != nil {
            replayed = replay(&document, store: store, fileManager: fileManager)
        }

        var locations = ResolvedStorageLocations.resolve(
            document: document, dataRoot: dataRoot, fileManager: fileManager)

        var unavailable: [UnavailableRoot] = []
        for domain in StorageDomain.allCases where locations.isOverridden(domain) {
            let root = locations[domain]
            if !isUsable(root, fileManager: fileManager) {
                unavailable.append(UnavailableRoot(domain: domain, expectedPath: root))
            }
        }

        let hydrangeaRoot = locations.hydrangeaStore
        let computedDefault = StorageDomain.hydrangeaStore.defaultRoot(
            dataRoot: dataRoot, fileManager: fileManager)
        let resolvedHydrangeaRoot = StorageVolumeIdentity.resolvingCanonicalDirectoryURL(
            of: hydrangeaRoot, fileManager: fileManager)
        // Trust and canonicalize only the platform-resolved Application Support data root. Every
        // component below that boundary stays lexical. A symlink at `support/parent`, not merely
        // at the final `carbon` component, must therefore compare as an effective override.
        let lexicalComputedDefault = StorageVolumeIdentity.lexicalDefaultRoot(
            dataRoot: dataRoot, computedDefault: computedDefault, fileManager: fileManager)
        let hydrangeaIsEffectivelyOverridden: Bool
        if let resolvedHydrangeaRoot, let lexicalComputedDefault {
            hydrangeaIsEffectivelyOverridden = !StorageVolumeIdentity.canonicalPathsEqual(
                StorageVolumeIdentity.canonicalComparisonPath(for: resolvedHydrangeaRoot),
                StorageVolumeIdentity.lexicalComparisonPath(for: lexicalComputedDefault),
                volumeContaining: resolvedHydrangeaRoot)
        } else {
            hydrangeaIsEffectivelyOverridden = true
        }

        if hydrangeaIsEffectivelyOverridden,
           !unavailable.contains(where: { $0.domain == .hydrangeaStore }),
           !isUsable(hydrangeaRoot, fileManager: fileManager)
        {
            unavailable.append(
                UnavailableRoot(domain: .hydrangeaStore, expectedPath: hydrangeaRoot))
        }

        var hydrangeaIsUsable = readError == nil
            && !unavailable.contains { $0.domain == .hydrangeaStore }
        var hydrangeaStoreAuthorityID: UUID?
        if hydrangeaIsUsable {
            do {
                hydrangeaStoreAuthorityID = try StorageVolumeIdentity
                    .prepareRootAuthorityIdentifier(at: hydrangeaRoot, fileManager: fileManager)
            } catch {
                unavailable.append(
                    UnavailableRoot(domain: .hydrangeaStore, expectedPath: hydrangeaRoot))
                hydrangeaIsUsable = false
            }
        }

        // Any effective relocation needs the complete launch-time media proof. The boot-volume
        // default keeps working on Linux filesystems without `/dev/disk/by-uuid`; both classes are
        // still bound to the inexpensive store-authority UUID above.
        let resolvedVolumeIdentity = hydrangeaIsUsable
            && hydrangeaIsEffectivelyOverridden
            ? volumeIdentityResolver(hydrangeaRoot, fileManager)
            : nil
        // The physical-media component is mandatory only for an effective override. A default
        // root never consults this proof and keeps the verified census/suppression/purge path.
        let hydrangeaVolumeResolution = resolvedVolumeIdentity.flatMap {
            $0.identity.physicalDeviceID.isEmpty ? nil : $0
        }
        if hydrangeaIsUsable, hydrangeaIsEffectivelyOverridden,
           hydrangeaVolumeResolution == nil
        {
            unavailable.append(
                UnavailableRoot(domain: .hydrangeaStore, expectedPath: hydrangeaRoot))
            hydrangeaIsUsable = false
        }
        locations = locations.recordingHydrangeaPreflightProof(
            resolvedRoot: resolvedHydrangeaRoot ?? hydrangeaRoot,
            effectivelyOverridden: hydrangeaIsEffectivelyOverridden,
            volumeResolution: hydrangeaIsUsable ? hydrangeaVolumeResolution : nil,
            canonicalAuthorityRoot: hydrangeaIsUsable
                ? StorageVolumeIdentity.canonicalComparisonPath(
                    for: resolvedHydrangeaRoot ?? hydrangeaRoot)
                : nil,
            storeAuthorityID: hydrangeaIsUsable ? hydrangeaStoreAuthorityID : nil)

        return Outcome(
            locations: locations, unavailable: unavailable, replayed: replayed,
            readError: readError)
    }

    /// Whether a root can be used: it's there, or it isn't there yet but its parent is and we can
    /// create it. The second case is ordinary — a first launch after choosing a location, or a
    /// domain whose engine hasn't written anything yet.
    public static func isUsable(_ root: URL, fileManager: FileManager = .default) -> Bool {
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory) {
            return isDirectory.boolValue && fileManager.isWritableFile(atPath: root.path)
        }
        let parent = root.deletingLastPathComponent()
        guard fileManager.fileExists(atPath: parent.path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else { return false }
        return fileManager.isWritableFile(atPath: parent.path)
    }

    /// Point a domain back at its default location, forgetting the unreachable one. This is the
    /// "use the default location instead" escape from the launch dialog: it only edits the record,
    /// so whatever is on the disconnected drive stays exactly as it is and can be moved back later.
    /// For Hydrangea this does not grant authority to the default root: its preflight observation
    /// is checked against the root-keyed boot-volume mirror, and a retired/unknown default remains
    /// startup-latched until the verified cleanup transaction explicitly reactivates it.
    public static func revertToDefault(
        domain: StorageDomain,
        store: StorageLocationStore = StorageLocationStore()
    ) throws {
        try store.update { document in
            document[domain] = nil
            if document.pendingMove?.domain == domain.rawValue { document.pendingMove = nil }
        }
    }

    // MARK: - Journal replay

    private static func replay(
        _ document: inout StorageLocationsDocument,
        store: StorageLocationStore,
        fileManager: FileManager
    ) -> [ReplayAction] {
        guard let move = document.pendingMove else { return [] }
        let source = URL(fileURLWithPath: move.source, isDirectory: true)
        let destination = URL(fileURLWithPath: move.destination, isDirectory: true)
        let sourceExists = fileManager.fileExists(atPath: source.path)
        let destinationExists = fileManager.fileExists(atPath: destination.path)

        // A domain a newer channel knows about and this build doesn't: leave the journal for the
        // build that wrote it. Acting on a move whose semantics we can't name is worse than waiting.
        guard let domain = StorageDomain(rawValue: move.domain) else {
            return [.deferred(domain: move.domain, reason: "unrecognized storage kind")]
        }

        var actions: [ReplayAction] = []
        var resolved = false

        switch move.phase {
        case .copying:
            switch move.strategy {
            case .copy:
                if sourceExists {
                    // The original was never touched — it's still the whole truth and still the
                    // recorded location. Throw away whatever fraction of the copy landed.
                    if destinationExists { try? fileManager.removeItem(at: destination) }
                    actions.append(
                        .discardedPartialCopy(
                            domain: domain.rawValue, destination: destination.path))
                    resolved = true
                } else {
                    // A copy never deletes its source, so a source that isn't there means the
                    // drive holding it isn't mounted. The recorded location is still that source,
                    // so the availability check below will block on it; leave the journal for a
                    // launch that can see the drive.
                    actions.append(
                        .deferred(
                            domain: domain.rawValue,
                            reason: "the original location isn’t available"))
                }
            case .rename:
                if !sourceExists, destinationExists {
                    // `rename(2)` is atomic and consumes the source: source gone plus destination
                    // present is proof it completed, even though the crash beat the record of it.
                    document[domain] = destination
                    actions.append(
                        .adoptedCompletedRename(
                            domain: domain.rawValue, destination: destination.path))
                    resolved = true
                } else if sourceExists, !destinationExists {
                    actions.append(
                        .discardedPartialCopy(
                            domain: domain.rawValue, destination: destination.path))
                    resolved = true
                } else if sourceExists, destinationExists {
                    // The rename hasn't run, and something else is sitting at the destination.
                    // Keep the source and touch nothing — deleting a path we didn't create is the
                    // one mistake there's no recovering from.
                    actions.append(
                        .deferred(
                            domain: domain.rawValue,
                            reason: "the destination already holds something Nucleic didn’t write"))
                } else {
                    actions.append(
                        .deferred(
                            domain: domain.rawValue,
                            reason: "neither location is available"))
                }
            }

        case .committed:
            // The switch is already durably recorded; only retiring the original was left.
            if move.strategy == .copy, sourceExists, destinationExists {
                try? fileManager.removeItem(at: source)
                actions.append(
                    .retiredOldLocation(domain: domain.rawValue, source: source.path))
                resolved = true
            } else if destinationExists || move.strategy == .rename {
                resolved = true
            } else {
                actions.append(
                    .deferred(
                        domain: domain.rawValue, reason: "the new location isn’t available"))
            }
        }

        if resolved {
            document.pendingMove = nil
            // Persist the resolution now: replaying is idempotent, but a journal that outlives its
            // resolution would re-report itself on every launch.
            try? store.save(document)
        }
        return actions
    }
}
