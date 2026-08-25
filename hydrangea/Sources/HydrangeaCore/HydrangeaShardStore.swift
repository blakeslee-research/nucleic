import Foundation
import HydrangeaProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// Every member's on-disk holder of Hydrangea shards and manifests (docs/HYDRANGEA_SHARDING.md §7)
/// — a content-addressed sibling of `TranscriptMirrorStore`. Blobs are ciphertext, write-once,
/// verified against their ID **on every write and on every read** (§7.2): a bit-rotted holder
/// must degrade to "doesn't have it," never poison the mesh.
///
/// Layout (spec §7.1):
///
///     <root>/<projectUUID>/
///       objects/<aa>/<shardID>        aa = first two hex chars; write-once ciphertext
///       objects/quarantine/           blobs that failed verify-on-read
///       manifests/<aa>/<manifestID>   ciphertext CBOR; write-once
///       manifests/quarantine/
///       heads.json                    this member's head per stream (IDs/seqs only — no
///                                     content, no secrets, so plaintext JSON is fine)
///
/// Writes are atomic: temp file in the destination directory, `fsync`, then `rename(2)`.
/// A `put` of an existing ID is a no-op success (idempotent). Eviction of a project is a
/// directory drop, mirroring `TranscriptMirrorStore.removeSource`.
public actor HydrangeaShardStore {
    /// Resolves a project's master key (from the credential vault / escrow). Blob storage and
    /// serving never need it; it is required only to *decode* manifests (`manifest(id:)`) and
    /// to mark reachable shards during GC. A missing key makes GC retain everything — safe.
    public typealias KeyProvider = @Sendable (UUID) -> HydrangeaCrypto.ProjectKey?

    private let root: URL
    private let keyProvider: KeyProvider
    /// Read-through convenience cache for ordinary head queries. GC and head mutations bypass it
    /// so a stale or failed read can never become destructive authority.
    private var headsCache: [UUID: [HydrangeaStreamKey: HydrangeaHead]] = [:]
    /// Last computed ``usage(project:now:)`` per project, with when it was walked — see
    /// ``usageCacheTTL``. Purely a rate limiter on the directory walk; never a source of truth.
    private var usageCache: [UUID: (usage: HydrangeaStoreUsage, computedAt: Date)] = [:]
    /// Counted across complete multi-call operations. The increment/check contain no suspension
    /// point, so either an operation has acquired its lease or GC has begun its synchronous pass.
    private var projectActivityCounts: [UUID: Int] = [:]
    private let removeItem: @Sendable (URL) throws -> Void
    private let writeHeads: @Sendable (Data, URL) throws -> Void

    public init(root: URL, keyProvider: @escaping KeyProvider) {
        self.root = root
        self.keyProvider = keyProvider
        self.removeItem = { try FileManager.default.removeItem(at: $0) }
        self.writeHeads = { try Self.atomicWrite($0, to: $1) }
    }

    /// Deterministic deletion seam for collector failure tests. Production uses the public init.
    init(
        root: URL,
        keyProvider: @escaping KeyProvider,
        removeItem: @escaping @Sendable (URL) throws -> Void
    ) {
        self.root = root
        self.keyProvider = keyProvider
        self.removeItem = removeItem
        self.writeHeads = { try Self.atomicWrite($0, to: $1) }
    }

    /// Deterministic heads persistence seam for cache-publication failure tests.
    init(
        root: URL,
        keyProvider: @escaping KeyProvider,
        writeHeads: @escaping @Sendable (Data, URL) throws -> Void
    ) {
        self.root = root
        self.keyProvider = keyProvider
        self.removeItem = { try FileManager.default.removeItem(at: $0) }
        self.writeHeads = writeHeads
    }

    // MARK: - Shards

    /// Store one shard blob. Verifies `SHA256(ciphertext) == expectedID` before anything
    /// touches disk; rejects on mismatch (spec §7.2). Idempotent for an already-held ID.
    public func putShard(ciphertext: Data, expectedID: String, projectUUID: UUID) throws {
        try put(ciphertext, expectedID: expectedID, in: objectsDir(projectUUID))
    }

    /// A verified shard blob, or nil when absent — including when the on-disk copy fails
    /// verification, in which case it is quarantined so this holder honestly stops claiming it.
    public func shard(id: String, projectUUID: UUID) -> Data? {
        verifiedRead(id: id, in: objectsDir(projectUUID))
    }

    /// Whether a verified-on-write shard blob is present (no read/verify — presence only).
    public func hasShard(id: String, projectUUID: UUID) -> Bool {
        FileManager.default.fileExists(atPath: blobURL(id, in: objectsDir(projectUUID)).path)
    }

    // MARK: - Manifests

    public func putManifest(ciphertext: Data, expectedID: String, projectUUID: UUID) throws {
        try put(ciphertext, expectedID: expectedID, in: manifestsDir(projectUUID))
    }

    /// The verified ciphertext of a manifest (what a mirror serves to a peer — no key needed).
    public func manifestBlob(id: String, projectUUID: UUID) -> Data? {
        verifiedRead(id: id, in: manifestsDir(projectUUID))
    }

    /// Decrypt + decode a held manifest. nil when not held (or quarantined on failed verify);
    /// throws `.keyMissing` when the blob is held but this member has no project key.
    public func manifest(id: String, projectUUID: UUID) throws -> HydrangeaManifest? {
        guard let blob = verifiedRead(id: id, in: manifestsDir(projectUUID)) else { return nil }
        guard let key = keyProvider(projectUUID) else {
            throw HydrangeaStoreError.keyMissing(projectUUID)
        }
        return try HydrangeaManifest.open(blob, with: HydrangeaCrypto(projectKey: key))
    }

    /// Shard IDs referenced by `manifest` that this store does not hold — what a mirror
    /// fetches before it may advance its head (the honest-head rule, spec §8.2 step 3).
    public func missingShards(for manifest: HydrangeaManifest) -> [String] {
        let dir = objectsDir(manifest.project.uuid)
        return manifest.shards.map(\.id).filter {
            !FileManager.default.fileExists(atPath: blobURL($0, in: dir).path)
        }
    }

    // MARK: - Heads

    public func heads(projectUUID: UUID) -> [HydrangeaStreamKey: HydrangeaHead] {
        loadHeads(projectUUID)
    }

    /// Advance a stream head, enforcing the §10 fencing rule with no exceptions: a head moves
    /// only to a strictly higher `(ownerGeneration, snapshotSeq)`. A stale-generation manifest
    /// may be *stored* (as a chain ancestor) but can never become a head.
    public func advanceHead(_ head: HydrangeaHead) throws {
        // Mutations always start from the durable map. A convenience-read cache entry must never
        // authorize replacing a heads file that is currently unreadable or malformed.
        var heads = try loadHeadsStrict(head.key.projectUUID)
        if let current = heads[head.key] {
            let advances =
                head.ownerGeneration > current.ownerGeneration
                || (head.ownerGeneration == current.ownerGeneration
                    && head.snapshotSeq > current.snapshotSeq)
            guard advances else {
                throw HydrangeaStoreError.staleHead(current: current, attempted: head)
            }
        }
        heads[head.key] = head
        try persistHeads(heads, projectUUID: head.key.projectUUID)
        // Publish only committed state. A failed atomic write leaves both disk and cache unchanged.
        headsCache[head.key.projectUUID] = heads
    }

    // MARK: - GC (spec §7.3 — mirror-autonomous, pure local rules, no delete verbs anywhere)

    /// Hold a counted activity lease across a complete operation that may make several store calls.
    /// GC observes the count synchronously on this actor and skips rather than racing a partial write.
    public func withProjectActivity<Result: Sendable>(
        project: UUID,
        operation: @escaping @Sendable () async throws -> Result
    ) async rethrows -> Result {
        projectActivityCounts[project, default: 0] += 1
        defer {
            let remaining = projectActivityCounts[project, default: 1] - 1
            projectActivityCounts[project] = remaining == 0 ? nil : remaining
        }
        return try await operation()
    }

    public func collectGarbage(
        project: UUID,
        policy: HydrangeaRetention = HydrangeaRetention(),
        mode: HydrangeaGCMode = .reportOnly,
        now: Date = Date()
    ) -> HydrangeaGCProjectReport {
        var report = HydrangeaGCProjectReport(
            projectUUID: project, mode: mode, outcome: mode == .reportOnly ? .reportOnly : .completed,
            startedAt: now, completedAt: now)

        if projectActivityCounts[project, default: 0] > 0 {
            report.outcome = .skippedBusy
            return report
        }
        if mode == .full {
            report.outcome = .blockedRetentionCapability
            report.blockedReason = .init(code: .retentionCapabilityUnavailable)
            return report
        }
        guard let key = keyProvider(project) else {
            report.outcome = .skippedKeyMissing
            report.blockedReason = .init(code: .keyMissing)
            return report
        }

        let crypto = HydrangeaCrypto(projectKey: key)
        let manifestURLs: [URL]
        let shardURLs: [URL]
        let quarantineURLs: [URL]
        do {
            manifestURLs = try garbageCollectionBlobFiles(in: manifestsDir(project))
                .sorted { $0.path < $1.path }
            shardURLs = try garbageCollectionBlobFiles(in: objectsDir(project))
                .sorted { $0.path < $1.path }
            quarantineURLs = try (
                garbageCollectionQuarantineFiles(in: manifestsDir(project))
                    + garbageCollectionQuarantineFiles(in: objectsDir(project))
            ).sorted { $0.path < $1.path }
        } catch {
            report.outcome = .blockedStoreUnreadable
            report.blockedReason = .init(code: .storeUnreadable)
            return report
        }
        var manifests: [String: (url: URL, manifest: HydrangeaManifest)] = [:]
        for url in manifestURLs {
            let id = url.lastPathComponent
            guard let blob = try? Data(contentsOf: url),
                  HydrangeaCrypto.blobID(blob) == id,
                  let manifest = try? HydrangeaManifest.open(blob, with: crypto),
                  manifest.project.uuid == project
            else {
                report.outcome = .blockedUnreadableManifest
                report.blockedReason = .init(code: .unreadableManifest, manifestID: id)
                return report
            }
            manifests[id] = (url, manifest)
        }

        guard let heads = garbageCollectionHeads(project) else {
            report.outcome = .blockedHeadsUnreadable
            report.blockedReason = .init(code: .headsUnreadable)
            return report
        }

        // Stage 1 has exactly one root set: every current local head. Walk every parentManifest
        // transitively. Session lifecycle never weakens this reachability rule.
        var reachedManifestIDs = Set<String>()
        var reachedShardIDs = Set<String>()
        var pending = heads.values.map(\.manifestID).sorted(by: >)
        while let id = pending.popLast() {
            guard let entry = manifests[id] else {
                report.outcome = .blockedIncompleteHead
                report.blockedReason = .init(code: .incompleteHead, manifestID: id)
                return report
            }
            guard reachedManifestIDs.insert(id).inserted else { continue }
            for shard in entry.manifest.shards {
                let shardURL = blobURL(shard.id, in: objectsDir(project))
                guard let values = try? shardURL.resourceValues(
                          forKeys: [.isRegularFileKey]),
                      values.isRegularFile == true,
                      let blob = try? Data(contentsOf: shardURL),
                      HydrangeaCrypto.blobID(blob) == shard.id
                else {
                    report.outcome = .blockedIncompleteHead
                    report.blockedReason = .init(code: .incompleteHead, manifestID: id)
                    return report
                }
                reachedShardIDs.insert(shard.id)
            }
            if let parent = entry.manifest.parentManifest { pending.append(parent) }
        }

        struct Candidate {
            let url: URL
            let id: String
            let bytes: UInt64
        }
        func agedCandidate(_ url: URL, cutoff: Date) -> Candidate? {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let mtime = attributes[.modificationDate] as? Date,
                  mtime < cutoff
            else { return nil }
            let bytes = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            return Candidate(url: url, id: url.lastPathComponent, bytes: bytes)
        }

        let sweepCutoff = now.addingTimeInterval(-policy.sweepMinAge)
        let manifestCandidates = manifestURLs.compactMap { url -> Candidate? in
            guard !reachedManifestIDs.contains(url.lastPathComponent) else { return nil }
            return agedCandidate(url, cutoff: sweepCutoff)
        }
        let manifestCandidateIDs = Set(manifestCandidates.map(\.id))

        // A manifest that remains after this pass must retain every shard it references. This
        // includes young orphans and, below, any eligible orphan whose deletion fails.
        var protectedShardIDs = reachedShardIDs
        for (id, entry) in manifests where !manifestCandidateIDs.contains(id) {
            for shard in entry.manifest.shards { protectedShardIDs.insert(shard.id) }
        }

        report.manifestFilesEligible = manifestCandidates.count
        report.manifestBytesEligible = manifestCandidates.reduce(0) { $0 + $1.bytes }

        let shardCandidates = shardURLs.compactMap { url -> Candidate? in
            guard !protectedShardIDs.contains(url.lastPathComponent) else { return nil }
            return agedCandidate(url, cutoff: sweepCutoff)
        }
        let quarantineCutoff = now.addingTimeInterval(-policy.quarantineMinAge)
        let quarantineCandidates = quarantineURLs.compactMap {
            agedCandidate($0, cutoff: quarantineCutoff)
        }

        if mode == .reportOnly {
            report.shardFilesEligible = shardCandidates.count
            report.shardBytesEligible = shardCandidates.reduce(0) { $0 + $1.bytes }
            report.quarantineFilesEligible = quarantineCandidates.count
            report.quarantineBytesEligible = quarantineCandidates.reduce(0) { $0 + $1.bytes }
            return report
        }

        var deletedAnything = false
        func recordFailure(_ candidate: Candidate, kind: HydrangeaGCDeletionFailure.Kind, _ error: Error) {
            report.deletionFailures += 1
            guard report.deletionFailureSamples.count < HydrangeaGCProjectReport.maximumFailureSamples
            else { return }
            report.deletionFailureSamples.append(.init(
                kind: kind, fileID: candidate.id, message: String(describing: error)))
        }

        // Manifests first: interruption can leave harmless orphan shards, never a manifest whose
        // payload this pass already removed. A failed manifest delete dynamically protects shards.
        for candidate in manifestCandidates {
            do {
                try removeItem(candidate.url)
                deletedAnything = true
                report.manifestFilesRemoved += 1
                report.manifestBytesRemoved += candidate.bytes
            } catch {
                recordFailure(candidate, kind: .manifest, error)
                if let manifest = manifests[candidate.id]?.manifest {
                    for shard in manifest.shards { protectedShardIDs.insert(shard.id) }
                }
            }
        }

        let actionableShardCandidates = shardCandidates.filter {
            !protectedShardIDs.contains($0.id)
        }
        report.shardFilesEligible = actionableShardCandidates.count
        report.shardBytesEligible = actionableShardCandidates.reduce(0) { $0 + $1.bytes }
        for candidate in actionableShardCandidates {
            do {
                try removeItem(candidate.url)
                deletedAnything = true
                report.shardFilesRemoved += 1
                report.shardBytesRemoved += candidate.bytes
            } catch {
                recordFailure(candidate, kind: .shard, error)
            }
        }

        report.quarantineFilesEligible = quarantineCandidates.count
        report.quarantineBytesEligible = quarantineCandidates.reduce(0) { $0 + $1.bytes }
        for candidate in quarantineCandidates {
            do {
                try removeItem(candidate.url)
                deletedAnything = true
                report.quarantineFilesRemoved += 1
                report.quarantineBytesRemoved += candidate.bytes
            } catch {
                recordFailure(candidate, kind: .quarantine, error)
            }
        }
        if deletedAnything { usageCache[project] = nil }
        return report
    }

    // MARK: - Usage (spec §12 — what the Hydrangea Viewer reports)

    /// How long a computed usage tally is served before the directories are walked again.
    /// The viewer polls faster than this on purpose: heads and peer lag stay live, while the
    /// blob counts — which move slowly and cost a full directory walk on a store holding tens
    /// of thousands of blobs — refresh on their own, slower cadence.
    static let usageCacheTTL: TimeInterval = 10

    /// Blob counts + bytes on disk for one project. A directory walk, never a decrypt: this
    /// needs no project key, so a keyless mirror can still report honestly what it is holding.
    ///
    /// Recomputed from the filesystem at most every ``usageCacheTTL``, so a viewer polling on a
    /// short cadence can't starve the producer of this actor — and because each refresh is a
    /// fresh walk rather than a running total, the figures can never drift from what's on disk.
    public func usage(project: UUID, now: Date = Date()) -> HydrangeaStoreUsage {
        if let cached = usageCache[project],
            now.timeIntervalSince(cached.computedAt) < Self.usageCacheTTL
        {
            return cached.usage
        }
        let objects = tally(objectsDir(project))
        let manifests = tally(manifestsDir(project))
        let usage = HydrangeaStoreUsage(
            shardCount: objects.live,
            manifestCount: manifests.live,
            quarantinedCount: objects.quarantined + manifests.quarantined,
            bytes: objects.bytes + manifests.bytes)
        usageCache[project] = (usage, now)
        return usage
    }

    /// Recursive count/size of a fan-out directory, splitting `quarantine/` out from the live
    /// blobs — quarantined bytes are still on disk, but this holder has stopped claiming them
    /// (§7.2), so they must not inflate the "held" counts.
    private func tally(_ dir: URL) -> (live: Int, quarantined: Int, bytes: UInt64) {
        let keys: [URLResourceKey] = [.fileSizeKey, .isRegularFileKey]
        guard let walker = FileManager.default.enumerator(
            at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        else { return (0, 0, 0) }
        var live = 0
        var quarantined = 0
        var bytes: UInt64 = 0
        for case let url as URL in walker {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                values.isRegularFile == true,
                !url.lastPathComponent.hasPrefix(".tmp-")
            else { continue }
            bytes += UInt64(values.fileSize ?? 0)
            if url.deletingLastPathComponent().lastPathComponent == "quarantine" {
                quarantined += 1
            } else {
                live += 1
            }
        }
        return (live, quarantined, bytes)
    }

    /// Every project this store holds anything for (its top-level directories) — how a
    /// serve-all-heads request enumerates without a separate registry.
    public func knownProjects() -> [UUID] {
        let dirs = (try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return dirs.compactMap { UUID(uuidString: $0.lastPathComponent) }
    }

    /// Drop everything held for a project — a directory drop (spec §7.1).
    public func evict(project: UUID) throws {
        headsCache[project] = nil
        usageCache[project] = nil  // the directory is about to go; never serve its old tally
        let dir = projectDir(project)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    // MARK: - Verified blob IO

    private func put(_ ciphertext: Data, expectedID: String, in dir: URL) throws {
        let actual = HydrangeaCrypto.blobID(ciphertext)
        guard actual == expectedID else {
            throw HydrangeaStoreError.idMismatch(expected: expectedID, actual: actual)
        }
        let dst = blobURL(expectedID, in: dir)
        if FileManager.default.fileExists(atPath: dst.path) { return }  // idempotent
        try Self.atomicWrite(ciphertext, to: dst)
    }

    private func verifiedRead(id: String, in dir: URL) -> Data? {
        let url = blobURL(id, in: dir)
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard HydrangeaCrypto.blobID(data) == id else {
            quarantine(url, in: dir)
            return nil
        }
        return data
    }

    private func quarantine(_ url: URL, in dir: URL) {
        let qDir = dir.appendingPathComponent("quarantine", isDirectory: true)
        try? FileManager.default.createDirectory(at: qDir, withIntermediateDirectories: true)
        let dst = qDir.appendingPathComponent(url.lastPathComponent)
        try? FileManager.default.removeItem(at: dst)
        try? FileManager.default.moveItem(at: url, to: dst)
    }

    /// Temp-in-destination-directory + fsync + `rename(2)`: a crash leaves either the old
    /// state or the new file, never a partial blob under its content address.
    private static func atomicWrite(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".tmp-\(UUID().uuidString)")
        try data.write(to: tmp)
        #if os(Windows)
        // Windows cannot use the POSIX recipe: there is no `fsync` (durability rides
        // `MOVEFILE_WRITE_THROUGH`), and the CRT's `rename` **fails** when the destination exists
        // rather than replacing it — which for a content-addressed store would turn every
        // idempotent re-write of an already-present blob into an error. `MoveFileExW` with
        // REPLACE_EXISTING is the atomic-replace primitive, and `Data.write` has already flushed
        // the file's own contents.
        do {
            try WindowsAtomicMove.replace(from: tmp.path, to: url.path)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw HydrangeaStoreError.io("\(error)")
        }
        #else
        let fd = open(tmp.path, O_RDONLY)
        if fd >= 0 {
            fsync(fd)
            close(fd)
        }
        guard rename(tmp.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: tmp)
            throw HydrangeaStoreError.io(String(cString: strerror(errno)))
        }
        #endif
    }

    // MARK: - Layout

    private func projectDir(_ uuid: UUID) -> URL {
        root.appendingPathComponent(uuid.uuidString, isDirectory: true)
    }

    private func objectsDir(_ uuid: UUID) -> URL {
        projectDir(uuid).appendingPathComponent("objects", isDirectory: true)
    }

    private func manifestsDir(_ uuid: UUID) -> URL {
        projectDir(uuid).appendingPathComponent("manifests", isDirectory: true)
    }

    private func blobURL(_ id: String, in dir: URL) -> URL {
        dir.appendingPathComponent(String(id.prefix(2)), isDirectory: true)
            .appendingPathComponent(id)
    }

    /// Strictly enumerate a live fan-out for GC. A genuinely absent directory is an empty store;
    /// every other root or child enumeration failure aborts the project before planning begins.
    private func garbageCollectionBlobFiles(in dir: URL) throws -> [URL] {
        do {
            let values = try dir.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory == true else {
                throw HydrangeaStoreError.io("GC fan-out root is not a directory: \(dir.path)")
            }
        } catch {
            guard isMissingFileError(error) else { throw error }
            return []
        }
        // After the root has been observed, even ENOENT is an enumeration race and blocks.
        let fanouts = try FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        var files: [URL] = []
        for sub in fanouts where sub.lastPathComponent != "quarantine" {
            let values = try sub.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory == true else {
                throw HydrangeaStoreError.io("GC fan-out is not a directory: \(sub.path)")
            }
            files += try FileManager.default.contentsOfDirectory(
                at: sub, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        }
        return files.filter { !$0.lastPathComponent.hasPrefix(".tmp-") }
    }

    private func garbageCollectionQuarantineFiles(in dir: URL) throws -> [URL] {
        let quarantine = dir.appendingPathComponent("quarantine", isDirectory: true)
        do {
            let values = try quarantine.resourceValues(forKeys: [.isDirectoryKey])
            guard values.isDirectory == true else {
                throw HydrangeaStoreError.io(
                    "GC quarantine root is not a directory: \(quarantine.path)")
            }
        } catch {
            guard isMissingFileError(error) else { throw error }
            return []
        }
        // After the root has been observed, even ENOENT is an enumeration race and blocks.
        return try FileManager.default.contentsOfDirectory(
            at: quarantine, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .filter { !$0.lastPathComponent.hasPrefix(".tmp-") }
    }

    // MARK: - Heads persistence

    private func headsURL(_ uuid: UUID) -> URL {
        projectDir(uuid).appendingPathComponent("heads.json")
    }

    private func loadHeads(_ uuid: UUID) -> [HydrangeaStreamKey: HydrangeaHead] {
        if let cached = headsCache[uuid] { return cached }
        do {
            let map = try loadHeadsStrict(uuid)
            headsCache[uuid] = map
            return map
        } catch {
            // Preserve the convenience API's historic empty result. Strict loading already turns
            // genuine absence into a cacheable empty map; errors reach here and are never cached.
            return [:]
        }
    }

    /// Durable source of truth for GC and every head mutation. An absent file is a valid empty
    /// root set; read, decode, project-validation, and duplicate-key failures all throw.
    private func loadHeadsStrict(
        _ uuid: UUID
    ) throws -> [HydrangeaStreamKey: HydrangeaHead] {
        do {
            let data = try Data(contentsOf: headsURL(uuid))
            let list = try JSONDecoder().decode([HydrangeaHead].self, from: data)
            var map: [HydrangeaStreamKey: HydrangeaHead] = [:]
            for head in list {
                guard head.key.projectUUID == uuid else {
                    throw HydrangeaStoreError.io("heads.json contains another project")
                }
                guard map[head.key] == nil else {
                    throw HydrangeaStoreError.io("heads.json contains a duplicate stream key")
                }
                map[head.key] = head
            }
            return map
        } catch {
            if isMissingFileError(error) { return [:] }
            throw error
        }
    }

    private func garbageCollectionHeads(
        _ uuid: UUID
    ) -> [HydrangeaStreamKey: HydrangeaHead]? {
        try? loadHeadsStrict(uuid)
    }

    private func isMissingFileError(_ error: Error) -> Bool {
        func isMissing(_ error: NSError) -> Bool {
            if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
                return true
            }
            if error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) { return true }
            if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                return isMissing(underlying)
            }
            return false
        }
        return isMissing(error as NSError)
    }

    private func persistHeads(_ heads: [HydrangeaStreamKey: HydrangeaHead], projectUUID: UUID) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let list = heads.values.sorted {
            ($0.key.stream.rawValue, $0.key.sessionID ?? "")
                < ($1.key.stream.rawValue, $1.key.sessionID ?? "")
        }
        try writeHeads(try encoder.encode(list), headsURL(projectUUID))
    }
}

/// Stage-1 age floors plus compatibility inputs retained for existing callers and full-mode tests.
/// The reachability planner intentionally ignores the first three fields; K/lifecycle/replica-set
/// pruning remains capability-gated, and `.full` blocks before planning until that capability ships.
public struct HydrangeaRetention: Sendable {
    /// Deferred full-mode input: K snapshot manifests per chain.
    public var snapshotManifestsPerChain: Int
    /// Deferred full-mode input: sessions whose end-of-life grace expired.
    public var droppedSessionIDs: Set<String>
    /// Deferred full-mode input: this member's replica-set grace expired.
    public var projectUnretained: Bool
    /// Never delete a live blob younger than this (protects shards that landed before
    /// their manifest). Default 48 h.
    public var sweepMinAge: TimeInterval
    /// Quarantine is not reachable content, but its residue is retained for diagnosis for 14 days.
    public var quarantineMinAge: TimeInterval

    public init(
        snapshotManifestsPerChain: Int = 8, droppedSessionIDs: Set<String> = [],
        projectUnretained: Bool = false, sweepMinAge: TimeInterval = 48 * 3600,
        quarantineMinAge: TimeInterval = 14 * 24 * 3600
    ) {
        self.snapshotManifestsPerChain = snapshotManifestsPerChain
        self.droppedSessionIDs = droppedSessionIDs
        self.projectUnretained = projectUnretained
        self.sweepMinAge = sweepMinAge
        self.quarantineMinAge = quarantineMinAge
    }
}

/// What one project occupies in a member's store (spec §12's read-only view). Counts are of
/// *blobs held*, so a quarantined blob is tallied apart from the live ones even though its
/// bytes are still on disk — `bytes` is the honest disk footprint, `shardCount` the honest claim.
public struct HydrangeaStoreUsage: Codable, Sendable, Equatable {
    public var shardCount: Int
    public var manifestCount: Int
    public var quarantinedCount: Int
    /// Total bytes across shards, manifests, and quarantine (excludes `heads.json`, which is
    /// bookkeeping, not held content).
    public var bytes: UInt64

    public init(
        shardCount: Int = 0, manifestCount: Int = 0, quarantinedCount: Int = 0, bytes: UInt64 = 0
    ) {
        self.shardCount = shardCount
        self.manifestCount = manifestCount
        self.quarantinedCount = quarantinedCount
        self.bytes = bytes
    }

    /// Nothing held at all — the viewer's genuine empty state, as opposed to the hardcoded one
    /// it used to show unconditionally.
    public var isEmpty: Bool { shardCount == 0 && manifestCount == 0 && quarantinedCount == 0 }

    private enum CodingKeys: String, CodingKey {
        case shardCount, manifestCount, quarantinedCount, bytes
    }
}

public enum HydrangeaGCMode: String, Codable, Sendable, Equatable {
    case reportOnly
    case orphanOnly
    case full
}

/// Ship-dark activation. A node snapshots this value into its durability lifecycle at launch.
public enum HydrangeaGarbageCollectionActivation {
    public static let shippingMode: HydrangeaGCMode = .reportOnly
}

public enum HydrangeaGCOutcome: String, Codable, Sendable, Equatable {
    case completed
    case reportOnly
    case skippedBusy
    case skippedKeyMissing
    case blockedHeadsUnreadable
    case blockedStoreUnreadable
    case blockedUnreadableManifest
    case blockedIncompleteHead
    case blockedRetentionCapability
}

public struct HydrangeaGCBlockedReason: Codable, Sendable, Equatable {
    public enum Code: String, Codable, Sendable, Equatable {
        case keyMissing
        case headsUnreadable
        case storeUnreadable
        case unreadableManifest
        case incompleteHead
        case retentionCapabilityUnavailable
    }

    public var code: Code
    public var manifestID: String?

    public init(code: Code, manifestID: String? = nil) {
        self.code = code
        self.manifestID = manifestID
    }
}

public struct HydrangeaGCDeletionFailure: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case manifest
        case shard
        case quarantine
    }

    public var kind: Kind
    public var fileID: String
    public var message: String

    public init(kind: Kind, fileID: String, message: String) {
        self.kind = kind
        self.fileID = fileID
        self.message = message
    }
}

public struct HydrangeaGCProjectReport: Codable, Sendable, Equatable {
    public static let maximumFailureSamples = 8

    public var projectUUID: UUID
    public var mode: HydrangeaGCMode
    public var outcome: HydrangeaGCOutcome
    public var startedAt: Date
    public var completedAt: Date
    public var manifestFilesEligible = 0
    public var manifestBytesEligible: UInt64 = 0
    public var manifestFilesRemoved = 0
    public var manifestBytesRemoved: UInt64 = 0
    public var shardFilesEligible = 0
    public var shardBytesEligible: UInt64 = 0
    public var shardFilesRemoved = 0
    public var shardBytesRemoved: UInt64 = 0
    public var quarantineFilesEligible = 0
    public var quarantineBytesEligible: UInt64 = 0
    public var quarantineFilesRemoved = 0
    public var quarantineBytesRemoved: UInt64 = 0
    public var deletionFailures = 0
    public var deletionFailureSamples: [HydrangeaGCDeletionFailure] = []
    public var blockedReason: HydrangeaGCBlockedReason?

    public init(
        projectUUID: UUID,
        mode: HydrangeaGCMode,
        outcome: HydrangeaGCOutcome,
        startedAt: Date,
        completedAt: Date
    ) {
        self.projectUUID = projectUUID
        self.mode = mode
        self.outcome = outcome
        self.startedAt = startedAt
        self.completedAt = completedAt
    }
}

@available(*, deprecated, renamed: "HydrangeaGCProjectReport")
public typealias HydrangeaGCReport = HydrangeaGCProjectReport

public enum HydrangeaStoreError: Error {
    case idMismatch(expected: String, actual: String)
    case keyMissing(UUID)
    case staleHead(current: HydrangeaHead, attempted: HydrangeaHead)
    case io(String)
}
