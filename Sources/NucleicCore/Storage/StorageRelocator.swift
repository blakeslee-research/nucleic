import Foundation

// MARK: - Progress

public struct StorageRelocationProgress: Sendable, Equatable {
    public enum Phase: String, Sendable {
        case preparing
        case quiescing
        case copying
        case verifying
        case committing
        case cleaningUp
        case finished
    }

    public var phase: Phase
    public var copiedBytes: Int64
    public var totalBytes: Int64
    public var copiedFiles: Int
    public var totalFiles: Int
    /// The file being copied, relative to the source root. Shown so a long copy doesn't look hung.
    public var currentItem: String?

    public init(
        phase: Phase,
        copiedBytes: Int64 = 0,
        totalBytes: Int64 = 0,
        copiedFiles: Int = 0,
        totalFiles: Int = 0,
        currentItem: String? = nil
    ) {
        self.phase = phase
        self.copiedBytes = copiedBytes
        self.totalBytes = totalBytes
        self.copiedFiles = copiedFiles
        self.totalFiles = totalFiles
        self.currentItem = currentItem
    }

    public var fractionCompleted: Double {
        guard totalBytes > 0 else { return phase == .finished ? 1 : 0 }
        return min(1, Double(copiedBytes) / Double(totalBytes))
    }
}

// MARK: - Errors

public enum StorageRelocationError: Error, LocalizedError, Equatable {
    case destinationParentMissing(String)
    case destinationParentNotWritable(String)
    case destinationInsideSource
    case destinationSameAsSource
    case destinationOccupied(String)
    case insufficientSpace(needed: Int64, available: Int64)
    case sourceUnreadable(String)
    case copyFailed(String)
    /// The copy finished but the destination doesn't match the source. Nothing is deleted when
    /// this fires — the original is still the location of record.
    case verificationFailed(String)
    case authorityTransitionFailed(String)
    case journalFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .destinationParentMissing(let path):
            "The folder “\(path)” doesn’t exist. Choose a folder on a drive that’s connected."
        case .destinationParentNotWritable(let path):
            "Nucleic can’t write to “\(path)”. Choose a folder you own, or fix its permissions."
        case .destinationInsideSource:
            "That folder is inside the one Nucleic is moving. Choose a location outside it."
        case .destinationSameAsSource:
            "That’s already where this data is stored."
        case .destinationOccupied(let path):
            "“\(path)” already exists and isn’t empty. Move or rename it first — Nucleic won’t "
                + "merge into a folder it didn’t create."
        case .insufficientSpace(let needed, let available):
            "Not enough free space: this needs \(Self.bytes(needed)) and the destination has "
                + "\(Self.bytes(available))."
        case .sourceUnreadable(let detail):
            "Nucleic couldn’t read its current storage folder: \(detail)"
        case .copyFailed(let detail):
            "The copy didn’t finish: \(detail). Nothing was deleted — your data is still in its "
                + "original location."
        case .verificationFailed(let detail):
            "The copy didn’t match the original (\(detail)), so Nucleic stopped and kept your "
                + "data where it was."
        case .authorityTransitionFailed(let detail):
            "Nucleic couldn’t transfer Hydrangea’s root authority (\(detail)), so the new "
                + "location was not activated."
        case .journalFailed(let detail):
            "Nucleic couldn’t record the move before starting it (\(detail)), so it didn’t start. "
                + "An unrecorded move can’t be recovered if the app quits partway."
        case .cancelled:
            "The move was cancelled. Your data is still in its original location."
        }
    }

    private static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}

// MARK: - The plan

/// A validated, not-yet-executed move. Built first so the sheet can show what will happen — how
/// much will be copied, where it lands, and anything the user should know — before anything is
/// touched.
public struct StorageRelocationPlan: Sendable, Equatable {
    public let domain: StorageDomain
    public let source: URL
    /// The directory Nucleic will create and own: `<folder the user picked>/<domain name>`.
    public let destination: URL
    public let sourceBytes: Int64
    public let sourceFileCount: Int
    public let availableBytes: Int64
    /// Whether this can be a same-volume rename rather than a copy — near-instant, and the reason
    /// a reorganization within one disk doesn't cost a full copy of the store.
    public let isSameVolume: Bool
    /// Non-blocking things worth saying out loud on the confirmation sheet.
    public let warnings: [String]

    public var isNoOp: Bool { source.standardizedFileURL == destination.standardizedFileURL }

    public init(
        domain: StorageDomain,
        source: URL,
        destination: URL,
        sourceBytes: Int64,
        sourceFileCount: Int,
        availableBytes: Int64,
        isSameVolume: Bool,
        warnings: [String]
    ) {
        self.domain = domain
        self.source = source
        self.destination = destination
        self.sourceBytes = sourceBytes
        self.sourceFileCount = sourceFileCount
        self.availableBytes = availableBytes
        self.isSameVolume = isSameVolume
        self.warnings = warnings
    }
}

// MARK: - The relocator

/// Moves one storage domain's root to a new location: quiesce, copy, verify, swap, then retire the
/// original.
///
/// The ordering is the whole design. The journal is written *before* the first byte moves and
/// cleared only after the original is gone, so every point a crash can land on is one of two
/// recorded states with one safe resolution each — and the original is never deleted until a
/// verified copy exists and the switch is durably recorded. A failure at any step therefore leaves
/// the user exactly where they started, which is the only acceptable outcome for a tool whose job
/// is to move a hundred gigabytes of the only copy of someone's work.
public actor StorageRelocator {
    private let store: StorageLocationStore
    private let projectKeyAuthorityStore: (any ProjectKeyStoreAuthorityPersistence)?
    private let fileManager: FileManager
    private let now: @Sendable () -> Date
    private let sourceRetirementForTesting: (@Sendable (URL) throws -> Void)?

    public init(
        store: StorageLocationStore = StorageLocationStore(),
        projectKeyAuthorityStore: (any ProjectKeyStoreAuthorityPersistence)? = nil,
        fileManager: FileManager = .default,
        now: @escaping @Sendable () -> Date = Date.init,
        sourceRetirementForTesting: (@Sendable (URL) throws -> Void)? = nil
    ) {
        self.store = store
        // The fallback opens the data root's database itself, so it must honour the same launch
        // verdict as every other opener: a root a newer build advanced opens read-only (no
        // migrations, no writes) instead of being migrated by this older build.
        let dataRoot = store.fileURL.deletingLastPathComponent()
        let readOnly = projectKeyAuthorityStore == nil
            && DataRootFormatVersion.verdict(forDataRoot: dataRoot).isReadOnly
        self.projectKeyAuthorityStore = projectKeyAuthorityStore ?? (try? GRDBMetadataStore(
            path: dataRoot.appendingPathComponent("nucleic.sqlite").path, readOnly: readOnly))
        self.fileManager = fileManager
        self.now = now
        self.sourceRetirementForTesting = sourceRetirementForTesting
    }

    // MARK: Planning

    /// Validate a proposed move and measure it.
    ///
    /// `pickedParent` is the folder the user chose in the open panel. Nucleic appends its own
    /// directory name to it and owns only that child — so the tree this later deletes is always
    /// one Nucleic created, and picking a volume root can't make the volume root deletable.
    public func plan(
        domain: StorageDomain,
        currentRoot: URL,
        pickedParent: URL
    ) throws -> StorageRelocationPlan {
        try plan(
            domain: domain,
            source: currentRoot,
            destination: pickedParent.standardizedFileURL
                .appendingPathComponent(domain.destinationDirectoryName, isDirectory: true))
    }

    /// The move back: same validation and measurement, but the destination is the domain's own
    /// default under the canonical data root rather than a folder the user picked.
    ///
    /// This is deliberately a *move* and not just forgetting the override. Clearing the record
    /// while the data still sits on the other drive would look, from the user's side, exactly like
    /// Nucleic having lost their chats.
    public func planReturnToDefault(
        domain: StorageDomain,
        currentRoot: URL,
        dataRoot: URL
    ) throws -> StorageRelocationPlan {
        try plan(
            domain: domain,
            source: currentRoot,
            destination: domain.defaultRoot(dataRoot: dataRoot, fileManager: fileManager))
    }

    private func plan(
        domain: StorageDomain,
        source currentRoot: URL,
        destination proposed: URL
    ) throws -> StorageRelocationPlan {
        let source = currentRoot.standardizedFileURL
        let destination = proposed.standardizedFileURL
        let parent = destination.deletingLastPathComponent()

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: parent.path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else { throw StorageRelocationError.destinationParentMissing(parent.path) }
        guard fileManager.isWritableFile(atPath: parent.path) else {
            throw StorageRelocationError.destinationParentNotWritable(parent.path)
        }
        guard destination != source else { throw StorageRelocationError.destinationSameAsSource }
        guard !Self.isDescendant(destination, of: source) else {
            throw StorageRelocationError.destinationInsideSource
        }
        // An existing empty directory is fine (the user may have made it in the panel); anything
        // with contents is someone else's and stays untouched.
        if fileManager.fileExists(atPath: destination.path) {
            let existing =
                (try? fileManager.contentsOfDirectory(atPath: destination.path)) ?? ["?"]
            guard existing.isEmpty else {
                throw StorageRelocationError.destinationOccupied(destination.path)
            }
        }

        let manifest = try relocationManifest(source, domain: domain)
        let available = availableCapacity(at: parent)
        let sameVolume = isSameVolume(parent, source)

        var warnings: [String] = []
        if !sameVolume, domain.usesFileCloning, !supportsFileCloning(parent) {
            warnings.append(
                "\(parent.path) doesn’t support file cloning, so each \(domain.displayName.lowercased()) "
                    + "will take its own full copy of the disk image instead of sharing one. "
                    + "Expect it to use noticeably more space and take longer to start.")
        }
        if !sameVolume, isRemovable(parent) {
            warnings.append(
                "This looks like a removable drive. Nucleic won’t finish launching while it’s "
                    + "disconnected — you’ll be asked to reconnect it or move this data back.")
        }
        if !sameVolume, isNetworkVolume(parent) {
            warnings.append(
                "This looks like a network volume. Nucleic’s storage expects local-disk speeds "
                    + "and file locking; a network share can be slow and, on some servers, unsafe.")
        }
        // Only a copy consumes space; a rename doesn't.
        if !sameVolume, available > 0, manifest.totalBytes > available {
            throw StorageRelocationError.insufficientSpace(
                needed: manifest.totalBytes, available: available)
        }

        return StorageRelocationPlan(
            domain: domain,
            source: source,
            destination: destination,
            sourceBytes: manifest.totalBytes,
            sourceFileCount: manifest.files.count,
            availableBytes: available,
            isSameVolume: sameVolume,
            warnings: warnings)
    }

    // MARK: Executing

    /// Run the move. `quiesce` is awaited after the journal is written and before anything is
    /// copied — the caller uses it to stop the engines that hold the source open.
    ///
    /// On success the new location is recorded and the source is gone. On *any* failure the
    /// source is untouched and still the recorded location; a partial destination is cleaned up
    /// here rather than left for the next launch.
    public func perform(
        _ plan: StorageRelocationPlan,
        quiesce: @Sendable () async -> Void,
        progress: @Sendable @escaping (StorageRelocationProgress) -> Void = { _ in }
    ) async throws {
        guard !plan.isNoOp else { return }
        let strategy: PendingStorageMove.Strategy = plan.isSameVolume ? .rename : .copy
        let hydrangeaAuthority = try await prepareHydrangeaAuthorityTransition(for: plan)

        progress(.init(phase: .preparing, totalBytes: plan.sourceBytes))
        // Journal first: a move that isn't recorded before it starts is a move that can't be
        // recovered, so a failure to write here is a refusal to start.
        do {
            try store.update { document in
                document.pendingMove = PendingStorageMove(
                    domain: plan.domain.rawValue,
                    source: plan.source.path,
                    destination: plan.destination.path,
                    phase: .copying,
                    strategy: strategy,
                    startedAt: now())
            }
        } catch {
            throw StorageRelocationError.journalFailed(error.localizedDescription)
        }

        progress(.init(phase: .quiescing, totalBytes: plan.sourceBytes))
        await quiesce()

        do {
            if plan.isSameVolume {
                progress(.init(phase: .copying, totalBytes: plan.sourceBytes))
                try renameInPlace(plan)
            } else {
                try await copyTree(plan, progress: progress)
                progress(
                    .init(
                        phase: .verifying, copiedBytes: plan.sourceBytes,
                        totalBytes: plan.sourceBytes))
                try verify(plan)
            }
        } catch {
            // Nothing has been swapped yet, so backing out is just discarding what we wrote.
            progress(.init(phase: .cleaningUp, totalBytes: plan.sourceBytes))
            try? fileManager.removeItem(at: plan.destination)
            try? store.update { $0.pendingMove = nil }
            throw Self.wrap(error)
        }

        // A Hydrangea destination is not merely a byte-for-byte copy. The source binding is
        // retired and a fresh destination authority is installed before storage-locations.json
        // can make the destination active. The authority file is deliberately excluded from a
        // cross-volume copy; a same-volume rename replaces the moved source file in place.
        var authorityRelocation: ProjectKeyStoreAuthorityRelocation?
        var destinationAuthorityID: UUID?
        if let hydrangeaAuthority {
            let freshIdentifier = UUID()
            destinationAuthorityID = freshIdentifier
            do {
                try StorageVolumeIdentity.replaceRootAuthorityIdentifier(
                    at: plan.destination,
                    expected: strategy == .rename ? hydrangeaAuthority.sourceAuthorityID : nil,
                    with: freshIdentifier, fileManager: fileManager)
                let destinationCanonicalRoot = StorageVolumeIdentity.canonicalComparisonPath(
                    for: plan.destination)
                authorityRelocation = try await hydrangeaAuthority.store
                    .relocateProjectKeyStoreAuthority(
                        sourceCanonicalRoot: hydrangeaAuthority.sourceCanonicalRoot,
                        sourceAuthorityID: hydrangeaAuthority.sourceAuthorityID,
                        destinationCanonicalRoot: destinationCanonicalRoot,
                        destinationAuthorityID: freshIdentifier)
            } catch {
                let rollbackFailure = await restoreSourceAfterFailedHydrangeaActivation(
                    plan: plan, strategy: strategy, authority: hydrangeaAuthority,
                    destinationAuthorityID: destinationAuthorityID,
                    relocation: authorityRelocation)
                try? store.update { $0.pendingMove = nil }
                let detail = String(describing: error)
                    + (rollbackFailure.map { "; rollback also failed: \($0)" } ?? "")
                throw StorageRelocationError.authorityTransitionFailed(detail)
            }
        }

        // Swap. From here the destination is the truth, so the journal moves to `.committed`
        // before the source is touched — a crash in between retires the source on next launch
        // instead of resurrecting a location nobody is writing to.
        progress(
            .init(phase: .committing, copiedBytes: plan.sourceBytes, totalBytes: plan.sourceBytes))
        do {
            try store.update { document in
                document[plan.domain] = plan.destination
                document.pendingMove?.phase = .committed
            }
        } catch {
            // The copy is verified but unrecorded. Restore the authority binding and source tree;
            // if either rollback fails, the mirror/root mismatch keeps startup closed.
            let rollbackFailure: String?
            if let hydrangeaAuthority {
                rollbackFailure = await restoreSourceAfterFailedHydrangeaActivation(
                    plan: plan, strategy: strategy, authority: hydrangeaAuthority,
                    destinationAuthorityID: destinationAuthorityID,
                    relocation: authorityRelocation)
            } else {
                try? fileManager.removeItem(at: plan.destination)
                rollbackFailure = nil
            }
            try? store.update { $0.pendingMove = nil }
            throw StorageRelocationError.journalFailed(
                error.localizedDescription
                    + (rollbackFailure.map { "; authority rollback failed: \($0)" } ?? ""))
        }

        progress(
            .init(phase: .cleaningUp, copiedBytes: plan.sourceBytes, totalBytes: plan.sourceBytes))
        retireSource(plan.source, strategy: strategy)
        try? store.update { $0.pendingMove = nil }
        progress(
            .init(phase: .finished, copiedBytes: plan.sourceBytes, totalBytes: plan.sourceBytes))
    }

    private struct HydrangeaRelocationAuthority: Sendable {
        let store: any ProjectKeyStoreAuthorityPersistence
        let sourceCanonicalRoot: String
        let sourceAuthorityID: UUID
    }

    private func prepareHydrangeaAuthorityTransition(
        for plan: StorageRelocationPlan
    ) async throws -> HydrangeaRelocationAuthority? {
        guard plan.domain == .hydrangeaStore else { return nil }
        guard let projectKeyAuthorityStore else {
            throw StorageRelocationError.authorityTransitionFailed(
                "the boot-volume authority store is unavailable")
        }
        let sourceCanonicalRoot = StorageVolumeIdentity.canonicalComparisonPath(for: plan.source)
        guard let sourceAuthorityID = try StorageVolumeIdentity.readRootAuthorityIdentifier(
            at: plan.source, fileManager: fileManager)
        else {
            throw StorageRelocationError.authorityTransitionFailed(
                "the source has no control/store-authority")
        }
        let bindings = try await projectKeyAuthorityStore.projectKeyStoreAuthorityBindings()
        if bindings.isEmpty {
            _ = try await projectKeyAuthorityStore.initializeProjectKeyStoreAuthority(
                canonicalRoot: sourceCanonicalRoot, authorityID: sourceAuthorityID)
        } else {
            guard bindings.contains(where: {
                StorageVolumeIdentity.canonicalPathsEqual(
                    $0.canonicalRoot, sourceCanonicalRoot, volumeContaining: plan.source)
                    && $0.authorityID == sourceAuthorityID && $0.state == .active
            }) else {
                throw StorageRelocationError.authorityTransitionFailed(
                    "the source root is not the active root-keyed authority")
            }
        }
        return HydrangeaRelocationAuthority(
            store: projectKeyAuthorityStore, sourceCanonicalRoot: sourceCanonicalRoot,
            sourceAuthorityID: sourceAuthorityID)
    }

    private func restoreSourceAfterFailedHydrangeaActivation(
        plan: StorageRelocationPlan,
        strategy: PendingStorageMove.Strategy,
        authority: HydrangeaRelocationAuthority,
        destinationAuthorityID: UUID?,
        relocation: ProjectKeyStoreAuthorityRelocation?
    ) async -> String? {
        var failures: [String] = []
        if let relocation {
            do {
                try await authority.store.rollbackProjectKeyStoreAuthorityRelocation(relocation)
            } catch {
                failures.append("mirror: \(error)")
            }
        }
        if strategy == .copy {
            do {
                if fileManager.fileExists(atPath: plan.destination.path) {
                    try fileManager.removeItem(at: plan.destination)
                }
            } catch {
                failures.append("destination cleanup: \(error)")
            }
        } else if fileManager.fileExists(atPath: plan.destination.path),
                  !fileManager.fileExists(atPath: plan.source.path)
        {
            do {
                if let destinationAuthorityID,
                   try StorageVolumeIdentity.readRootAuthorityIdentifier(
                        at: plan.destination, fileManager: fileManager) == destinationAuthorityID
                {
                    try StorageVolumeIdentity.replaceRootAuthorityIdentifier(
                        at: plan.destination, expected: destinationAuthorityID,
                        with: authority.sourceAuthorityID, fileManager: fileManager)
                }
                try fileManager.moveItem(at: plan.destination, to: plan.source)
            } catch {
                failures.append("source restore: \(error)")
            }
        }
        return failures.isEmpty ? nil : failures.joined(separator: "; ")
    }

    /// Record a new location without moving anything — for reverting to the default after the
    /// user has told us the old data is gone or unwanted.
    public func adopt(domain: StorageDomain, root: URL?) throws {
        do {
            try store.update { $0[domain] = root }
        } catch {
            throw StorageRelocationError.journalFailed(error.localizedDescription)
        }
    }

    /// The total logical size of a root, for the "currently using" line in Settings. Zero for a
    /// root that isn't there or can't be read: this is a label, not a decision.
    public func size(of root: URL) -> Int64 {
        (try? measure(root).totalBytes) ?? 0
    }

    // MARK: Copy

    private func renameInPlace(_ plan: StorageRelocationPlan) throws {
        try fileManager.createDirectory(
            at: plan.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        // `plan` allows a pre-existing *empty* destination; rename onto it would fail, so clear it.
        if fileManager.fileExists(atPath: plan.destination.path) {
            try? fileManager.removeItem(at: plan.destination)
        }
        do {
            try fileManager.moveItem(at: plan.source, to: plan.destination)
        } catch {
            throw StorageRelocationError.copyFailed(error.localizedDescription)
        }
    }

    private func copyTree(
        _ plan: StorageRelocationPlan,
        progress: @Sendable @escaping (StorageRelocationProgress) -> Void
    ) async throws {
        let manifest = try relocationManifest(plan.source, domain: plan.domain)
        try fileManager.createDirectory(at: plan.destination, withIntermediateDirectories: true)

        // Directories first, so a file never lands before its parent exists.
        for relative in manifest.directories.sorted(by: { $0.count < $1.count }) {
            try fileManager.createDirectory(
                at: plan.destination.appendingPathComponent(relative),
                withIntermediateDirectories: true)
        }

        var copiedBytes: Int64 = 0
        var copiedFiles = 0
        var lastReport = Date.distantPast
        for entry in manifest.files {
            try Task.checkCancellation()
            let from = plan.source.appendingPathComponent(entry.relativePath)
            let to = plan.destination.appendingPathComponent(entry.relativePath)
            do {
                // A partial destination from an earlier attempt is discarded, not resumed: a
                // half-written file is indistinguishable from a whole one by size alone.
                if fileManager.fileExists(atPath: to.path) {
                    try fileManager.removeItem(at: to)
                }
                try fileManager.copyItem(at: from, to: to)
            } catch {
                throw StorageRelocationError.copyFailed(
                    "\(entry.relativePath): \(error.localizedDescription)")
            }
            copiedBytes += entry.size
            copiedFiles += 1
            // Throttled: a store with a hundred thousand shards would otherwise spend more time
            // hopping to the main actor to redraw than copying.
            let stamp = Date()
            if stamp.timeIntervalSince(lastReport) > 0.1 || copiedFiles == manifest.files.count {
                lastReport = stamp
                progress(
                    .init(
                        phase: .copying,
                        copiedBytes: copiedBytes,
                        totalBytes: manifest.totalBytes,
                        copiedFiles: copiedFiles,
                        totalFiles: manifest.files.count,
                        currentItem: entry.relativePath))
            }
            await Task.yield()
        }
    }

    // MARK: Verify

    /// Confirm the destination holds what the source does.
    ///
    /// Structural, not cryptographic: every relative path present, every file the same size, and
    /// the same total. Hashing a hundred-gigabyte store would double the wall clock of the move
    /// for a class of corruption (a filesystem that reports a successful write of wrong bytes)
    /// that the copy itself has no way to cause — and the source is still there either way.
    private func verify(_ plan: StorageRelocationPlan) throws {
        let source = try relocationManifest(plan.source, domain: plan.domain)
        let destination = try relocationManifest(plan.destination, domain: plan.domain)

        let sourcePaths = Set(source.files.map(\.relativePath))
        let destinationPaths = Set(destination.files.map(\.relativePath))
        let missing = sourcePaths.subtracting(destinationPaths)
        if let first = missing.sorted().first {
            throw StorageRelocationError.verificationFailed(
                missing.count == 1
                    ? "“\(first)” is missing"
                    : "\(missing.count) files are missing, including “\(first)”")
        }
        let sourceSizes = Dictionary(
            source.files.map { ($0.relativePath, $0.size) }, uniquingKeysWith: { first, _ in first })
        for entry in destination.files where sourcePaths.contains(entry.relativePath) {
            if let expected = sourceSizes[entry.relativePath], expected != entry.size {
                throw StorageRelocationError.verificationFailed(
                    "“\(entry.relativePath)” is \(entry.size) bytes, expected \(expected)")
            }
        }
        let copiedTotal = destination.files
            .filter { sourcePaths.contains($0.relativePath) }
            .reduce(Int64(0)) { $0 + $1.size }
        guard copiedTotal == source.totalBytes else {
            throw StorageRelocationError.verificationFailed(
                "copied \(copiedTotal) bytes, expected \(source.totalBytes)")
        }
    }

    // MARK: Retire

    /// Delete the tree the move left behind.
    ///
    /// Best-effort by design: at this point the new location is durably recorded and in use, so a
    /// delete that fails (a locked file, a permissions oddity) costs the user disk space, not
    /// data. Failing the whole move here would be strictly worse.
    private func retireSource(_ source: URL, strategy: PendingStorageMove.Strategy) {
        // A rename already consumed the source; there is nothing left to remove, and a stray
        // delete of whatever now sits at that path would be a bug with teeth.
        guard strategy == .copy else { return }
        if let sourceRetirementForTesting {
            try? sourceRetirementForTesting(source)
            return
        }
        try? fileManager.removeItem(at: source)
    }

    // MARK: Measurement

    struct Manifest {
        var files: [Entry] = []
        var directories: [String] = []
        var totalBytes: Int64 = 0

        struct Entry {
            var relativePath: String
            var size: Int64
        }
    }

    /// Walk a tree into a manifest of relative paths and logical sizes.
    ///
    /// Uses `subpathsOfDirectory(atPath:)` rather than `FileManager.enumerator(at:)`: the
    /// enumerator is an `NSEnumerator`, which is non-`Sendable`, so iterating one from an actor
    /// or any async context doesn't compile on Darwin under strict concurrency.
    func measure(_ root: URL) throws -> Manifest {
        var manifest = Manifest()
        guard fileManager.fileExists(atPath: root.path) else { return manifest }
        let subpaths: [String]
        do {
            subpaths = try fileManager.subpathsOfDirectory(atPath: root.path)
        } catch {
            throw StorageRelocationError.sourceUnreadable(error.localizedDescription)
        }
        for relative in subpaths {
            let full = root.appendingPathComponent(relative)
            // `attributesOfItem` reports on the link itself, so a symlink is copied as a link
            // rather than followed — which also keeps a link loop from being walked forever.
            guard let attributes = try? fileManager.attributesOfItem(atPath: full.path) else {
                continue
            }
            let type = attributes[.type] as? FileAttributeType
            if type == .typeDirectory {
                manifest.directories.append(relative)
            } else {
                let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
                manifest.files.append(.init(relativePath: relative, size: size))
                manifest.totalBytes += size
            }
        }
        return manifest
    }

    /// A copied Hydrangea root receives a newly generated authority after verification. Excluding
    /// the source authority from both sides keeps structural verification exact without ever
    /// making the copied UUID visible at the destination.
    private func relocationManifest(_ root: URL, domain: StorageDomain) throws -> Manifest {
        var manifest = try measure(root)
        guard domain == .hydrangeaStore else { return manifest }
        let authorityPath = StorageVolumeIdentity.rootAuthorityRelativePath
        manifest.files.removeAll { entry in
            guard entry.relativePath == authorityPath else { return false }
            manifest.totalBytes -= entry.size
            return true
        }
        return manifest
    }

    // MARK: Volume probes

    private func availableCapacity(at url: URL) -> Int64 {
        #if canImport(Darwin)
        if let values = try? url.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey
        ]), let capacity = values.volumeAvailableCapacityForImportantUsage {
            return capacity
        }
        #endif
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
            let capacity = values.volumeAvailableCapacity
        {
            return Int64(capacity)
        }
        // Unknown rather than zero: an unreadable capacity must not be reported to the user as
        // "not enough space" (the caller treats non-positive as "don't check").
        return -1
    }

    private func isSameVolume(_ lhs: URL, _ rhs: URL) -> Bool {
        // The destination parent exists; the source may sit on a volume we can still stat. If
        // either identifier is unavailable, assume different volumes — that only costs a copy
        // where a rename would have done, whereas the reverse would attempt a rename that fails.
        guard
            let left = try? lhs.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier,
            let right = try? rhs.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
        else { return false }
        return left.isEqual(right)
    }

    private func supportsFileCloning(_ url: URL) -> Bool {
        #if canImport(Darwin)
        if let values = try? url.resourceValues(forKeys: [.volumeSupportsFileCloningKey]) {
            return values.volumeSupportsFileCloning ?? false
        }
        #endif
        return false
    }

    private func isRemovable(_ url: URL) -> Bool {
        guard
            let values = try? url.resourceValues(forKeys: [
                .volumeIsRemovableKey, .volumeIsEjectableKey,
            ])
        else { return false }
        return (values.volumeIsRemovable ?? false) || (values.volumeIsEjectable ?? false)
    }

    private func isNetworkVolume(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal).flatMap { $0 }
            .map { !$0 } ?? false
    }

    // MARK: Helpers

    static func isDescendant(_ candidate: URL, of ancestor: URL) -> Bool {
        let ancestorComponents = ancestor.standardizedFileURL.pathComponents
        let candidateComponents = candidate.standardizedFileURL.pathComponents
        guard candidateComponents.count > ancestorComponents.count else { return false }
        return Array(candidateComponents.prefix(ancestorComponents.count)) == ancestorComponents
    }

    private static func wrap(_ error: Error) -> Error {
        if error is StorageRelocationError { return error }
        if error is CancellationError { return StorageRelocationError.cancelled }
        return StorageRelocationError.copyFailed(error.localizedDescription)
    }
}
