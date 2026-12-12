import Foundation
@_spi(HostSafety) import HydrangeaHostSafety
#if DEBUG
import Synchronization
#endif

/// The trust snapshot every host-git call reads (section 3.2).
enum HostGitTrust {
    /// `override` when set; else the union of every live owner's snapshot (lock-protected, owners held weakly);
    /// `HostGitTrustSnapshot.initial(...)` until the first publish.
    static var current: HostGitTrustSnapshot {
        if let snapshot = HostGitTrust.override { return snapshot }
        // No live owner: nothing was published yet, or every publisher has been deallocated. Either way the base roots only,
        // so a call inside a project root that is not recorded is refused rather than run unprotected (section 3.2).
        // Integration round 5a (assigned item b): the union is kept until the next landed write or the next drop of a
        // deallocated owner (`liveUnion`); every hardened call reads it, and re-unioning every live owner at each read
        // made a long test process several times slower.
        guard let union = HostGitTrustOwners.shared.liveUnion() else { return HostGitTrustOwners.baseSnapshot() }
        return union
    }

    /// Whether the snapshot `current` would answer right now is a published one, not the empty start-up default
    /// (`HostGitTrustOwners.baseSnapshot()`: the base roots and no recorded project). The app publishes its project list
    /// when `loadProjects()` assigns `projects`; before that, a call inside an agent-writable root is refused as a
    /// changed pointer because its repository is "not recorded" yet, which is an artifact of start-up, not a finding
    /// about the folder. A background job nobody asked for (the artifact sweep) waits for this instead of being refused.
    ///
    /// Release: exactly "an override is set, or some live owner has published" (the two ways `current` is not the
    /// default). DEBUG adds only test clauses: a test binds `testStartUpUnpublished` to see the start-up state whatever
    /// else is true; otherwise a test host process or a scope with test prefixes counts as published, so a test that
    /// never publishes is not held back by the guard.
    static var isPublished: Bool {
        let published = HostGitTrust.override != nil || HostGitTrustOwners.shared.liveUnion() != nil
        #if DEBUG
        if testStartUpUnpublished { return false }
        if published || !testTrustedPrefixes.isEmpty { return true }
        // The test-host check the proxy health log and the Hydrangea node claim use (`swift test` runs under `xctest` or
        // `swiftpm-testing-helper`); the app itself, debug or not, is neither.
        let environment = ProcessInfo.processInfo.environment
        let processName = ProcessInfo.processInfo.processName
        return environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil
            || processName.hasSuffix("xctest") || processName.contains("swiftpm-testing-helper")
        #else
        return published
        #endif
    }

    /// Replaces `owner`'s snapshot (an `AppStore`; section 3.2). An owner that has been deallocated drops out.
    static func publish(_ snapshot: HostGitTrustSnapshot, by owner: any AnyObject & Sendable) {
        HostGitTrustOwners.shared.update(owner) { _ in snapshot }
    }

    /// Unions `projects` into `owner`'s snapshot (launch recovery). Round 6i (H3-D184; SP-R1): the base roots (control
    /// base, sessions root) are re-derived first (`baseRoots`, fully resolved, added when not held by bytes), so a base
    /// made after the first merge is held in its `realpath` spelling too.
    static func merge(projects: [Project], by owner: any AnyObject & Sendable) {
        HostGitTrustOwners.shared.update(owner) { prior in
            if let prior { return prior.addingFixedRoots(currentBaseRoots()).merging(projects: projects) }
            return HostGitTrustSnapshot.make(
                projects: projects,
                controlBase: ProjectCloner.controlBase,
                sessionsRoot: NucleicPaths.storageLocations.sessions.path)
        }
    }

    /// Round 6d (delta review 9 F2, F3; the one addition granted to W5a in this file): `merge(projects:by:)` with
    /// `fixedRoots` held as agent-writable roots for good: the persisted roots of deleted projects and of lane checkouts
    /// (the app store loads them from its data root before its first publish). Before `owner`'s first publish they join
    /// the base roots (`initial(...)`, then `merging`, which equals `make` with these as further fixed roots); later they
    /// join the owner's prior roots, and a merge keeps every root it is given. So a folder in the set is never exempt
    /// again, whatever project is added there, and a project inside it is never exempt either. A root already held (byte
    /// equal) is not added twice.
    /// Round 6i (H3-D184; SP-R1): a prior snapshot first gains the re-derived base roots, as in `merge(projects:by:)`;
    /// (H3-D175) the seeded snapshot keeps the prior host-run hashes (`addingFixedRoots` keeps every set).
    static func merge(projects: [Project], fixedRoots: [String], by owner: any AnyObject & Sendable) {
        HostGitTrustOwners.shared.update(owner) { prior in
            let start = prior?.addingFixedRoots(currentBaseRoots()) ?? HostGitTrustSnapshot.initial(
                controlBase: ProjectCloner.controlBase,
                sessionsRoot: NucleicPaths.storageLocations.sessions.path)
            return start.addingFixedRoots(fixedRoots).merging(projects: projects)
        }
    }

    /// Round 6i (H3-D184): the base roots as they resolve now (`HostGitTrustSnapshot.baseRoots`).
    private static func currentBaseRoots() -> [String] {
        HostGitTrustSnapshot.baseRoots(
            controlBase: ProjectCloner.controlBase, sessionsRoot: NucleicPaths.storageLocations.sessions.path)
    }

    /// Tests: wins over the union while set.
    @TaskLocal static var override: HostGitTrustSnapshot?

    /// Section 3.2: a canonical root whose `<root>/.git` counts as recorded while set.
    @TaskLocal static var pending: String?

    #if DEBUG
    /// Tests only (seam T1, section 5.3): a common directory whose canonical path starts with one of these prefixes counts
    /// as recorded. Set by the `.hostGitTestTrust` trait to `<canonical control base>/nucleic-tests-`.
    @TaskLocal static var testTrustedPrefixes: [String] = []

    /// Tests only: while true, `isPublished` is false whatever is published or set (the start-up state of the app, before
    /// `loadProjects()`), so a test can reach it although other tests of the process hold live owners.
    @TaskLocal static var testStartUpUnpublished = false

    /// Tests only (integration round 5a, assigned item b): how many times this process computed the live owners' union
    /// (a read served from the cache does not count).
    static var testUnionComputations: Int { unionComputations.withLock { $0 } }
    fileprivate static func noteUnionComputed() { unionComputations.withLock { $0 += 1 } }
    private static let unionComputations = Mutex<Int>(0)
    #endif
}

/// Section 3.10: repositories in which a change was detected this run. In memory only.
enum HostGitQuarantine {
    static func add(repositoryHash: String) {
        HostGitQuarantineSet.shared.insert(repositoryHash)
    }

    static func contains(repositoryHash: String) -> Bool {
        HostGitQuarantineSet.shared.contains(repositoryHash)
    }

    /// Also by two spelling-free keys of the common directory (delta review 2, D7). On a volume that ignores letter case
    /// an agent can rename `.git` to `.GIT` (or a project folder to another case). That gives the same repository a new
    /// path, a new repository key, and no quarantine. The two keys:
    /// - the folded path, on every platform: a default APFS volume's fold (round 6d: `HostPathBytes.apfsFoldKey`,
    ///   canonical decomposition and lower case with `ſ` as `s`, which the old `lowercased()` missed), kept as bytes;
    /// - the volume and inode (round 6d, item 7; delta review 7 F5, review 10 S2-7), only on an APFS or HFS volume, as
    ///   `statfs` names it (`f_fstypename`), and keyed by the volume's file-system id (`f_fsid`) with the inode, not by
    ///   `st_dev` alone. On exFAT, FAT, SMB, NFS, a disk image of those, or any other volume, inode numbers are made up
    ///   or reused (exFAT numbers by directory-entry position), and a remounted drive can get another volume's device
    ///   number, so an identity there could quarantine an unrelated repository: none is recorded or matched there (the
    ///   path keys still are). Linux and Windows record none (ext4 reuses a freed number at once). `commonIdentity` is
    ///   the identity of C the caller checked the call against (the baseline); nil records C's identity as `lstat`
    ///   finds it at `commonDirectory` now (a link's own, never its target's). The volume is read where the identity
    ///   lives: the folder above C (or C itself), through one descriptor, `fstat` and `fstatfs` of the same descriptor,
    ///   and only when its device is the identity's (`volumeKey`).
    /// A deleted and re-created repository gets a new inode: the old entry still finds it by its path and folded keys.
    static func add(
        repositoryHash: String, commonDirectory: String?, commonIdentity: SessionFileOpen.Identity? = nil
    ) {
        let recorded = commonIdentity ?? commonDirectory.flatMap { Self.identity(ofCommonDirectory: $0) }
        let volume = recorded.flatMap { identity in commonDirectory.flatMap { volumeKey(identity, at: $0) } }
        HostGitQuarantineSet.shared.insert(
            repositoryHash, folded: commonDirectory.map(HostGitQuarantineSet.folded), identity: volume)
    }

    /// `contains(repositoryHash:)`, or the identity is quarantined (D7): one recorded on an APFS or HFS volume with this
    /// device and inode. No path is given, so the volume cannot be read here; the record's own volume was checked when
    /// it was added (`add`), and on Darwin a volume's `st_dev` is the first word of its `f_fsid` (read in xnu, not
    /// measured). `commonIdentity` nil matches by the key only.
    static func contains(repositoryHash: String, commonIdentity: SessionFileOpen.Identity?) -> Bool {
        HostGitQuarantineSet.shared.contains(repositoryHash, folded: nil, device: commonIdentity, volume: nil)
    }

    /// By the key, by the folded path of `commonDirectory`, or (APFS or HFS only) by C's volume and inode as `lstat` and
    /// `statfs` find them there now.
    static func contains(repositoryHash: String, commonDirectory: String) -> Bool {
        let volume = identity(ofCommonDirectory: commonDirectory).flatMap { volumeKey($0, at: commonDirectory) }
        return HostGitQuarantineSet.shared.contains(
            repositoryHash, folded: HostGitQuarantineSet.folded(commonDirectory), device: nil, volume: volume)
    }

    /// Round 6d (item 7): the key of `identity` (an entry at `commonDirectory`) on its volume: the volume's file-system id
    /// and type, its device and the inode; nil unless the volume is APFS or HFS (`f_fstypename` `apfs` or `hfs`), and
    /// nil on every platform but Darwin. Read through one descriptor of the folder above `commonDirectory`, or of
    /// `commonDirectory` itself, whose `fstat` device equals `identity.device` (so `fstatfs` describes the volume the
    /// identity lives on, not one a link leads to).
    static func volumeKey(_ identity: SessionFileOpen.Identity, at commonDirectory: String) -> HostGitQuarantineVolumeKey? {
        #if canImport(Darwin)
        let candidates = [HostPathBytes.parent(commonDirectory), commonDirectory].compactMap { $0 }
        for candidate in candidates {
            let descriptor = open(candidate, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NONBLOCK)
            guard descriptor >= 0 else { continue }
            defer { _ = close(descriptor) }
            var info = stat()
            var volume = statfs()
            guard fstat(descriptor, &info) == 0, UInt64(truncatingIfNeeded: info.st_dev) == identity.device,
                  fstatfs(descriptor, &volume) == 0
            else { continue }
            let typeName = withUnsafeBytes(of: volume.f_fstypename) { raw -> String in
                let bytes = raw.prefix { $0 != 0 }
                return String(decoding: bytes, as: UTF8.self)
            }
            guard HostGitQuarantineVolumeKey.keepsIdentities(typeName: Self.volumeTypeName(typeName)) else { return nil }
            return HostGitQuarantineVolumeKey(
                fileSystemID: [volume.f_fsid.val.0, volume.f_fsid.val.1], device: identity.device, inode: identity.inode)
        }
        return nil
        #else
        return nil
        #endif
    }

    /// The type name `statfs` gave, or (tests) the one `testVolumeTypeName` stands in for it.
    private static func volumeTypeName(_ name: String) -> String {
        #if DEBUG
        if let override = testVolumeTypeName { return override }
        #endif
        return name
    }

    #if DEBUG
    /// Tests only: the volume type `volumeKey` sees in place of `statfs`'s (`exfat`, `smbfs`, `nfs`, …), so the rule can
    /// be tested on the build machine's APFS volume. Release: compiled out.
    @TaskLocal static var testVolumeTypeName: String?
    #endif

    /// Device and inode of the entry at `commonDirectory` (`lstat`, no link followed); nil when it cannot be read.
    static func identity(ofCommonDirectory commonDirectory: String) -> SessionFileOpen.Identity? {
        #if os(Windows)
        return nil
        #else
        var info = stat()
        guard lstat(commonDirectory, &info) == 0 else { return nil }
        return SessionFileOpen.Identity(info)
        #endif
    }
}

// MARK: - Private storage

/// One snapshot per publisher, keyed by the publisher's object identity and holding it weakly (section 3.2, H3-D40). Every
/// access is under `lock`; a read drops the entries whose owner has been deallocated.
///
/// Round 6h (W7): module-internal (was private) so that a test can make its own table and count its own union computations
/// (`testUnionComputations` of the instance) without another test's owners in it. The product uses `shared` only.
final class HostGitTrustOwners: @unchecked Sendable {
    static let shared = HostGitTrustOwners()

    init() {}

    private struct Entry {
        weak var owner: AnyObject?
        var snapshot: HostGitTrustSnapshot
        /// The order of the owner's first publish, so the union lists roots in a stable order.
        let order: UInt64
        /// Bumped on every write, so an update computed outside the lock can tell that it raced another write.
        var generation: UInt64
    }

    private let lock = NSLock()
    private var entries: [ObjectIdentifier: Entry] = [:]
    private var nextOrder: UInt64 = 0
    /// Integration round 5a (assigned item b): bumped by every landed write and by every read that drops a deallocated
    /// owner, so it changes whenever the live snapshots (or their order) can have changed.
    private var version: UInt64 = 0
    /// The union of the live snapshots as of `version`. `union` is a pure function of the live snapshots in their order (no
    /// file system, no task-local), so while `version` is unchanged the cached answer is the one a fresh union gives.
    private var cachedUnion: (version: UInt64, snapshot: HostGitTrustSnapshot)?
    #if DEBUG
    /// Tests only (round 6h, W7): how many times THIS table computed its union (`HostGitTrust.testUnionComputations` counts
    /// every table in the process). Under `lock`.
    private var unionComputationsHere = 0
    var testUnionComputations: Int {
        lock.lock()
        defer { lock.unlock() }
        return unionComputationsHere
    }
    #endif

    /// The snapshots of the owners still alive, in the order they first published.
    func liveSnapshots() -> [HostGitTrustSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        dropDeallocated()
        return entries.values.sorted { $0.order < $1.order }.map(\.snapshot)
    }

    /// The union of the live owners' snapshots (`union`), nil when none is alive. Computed once per `version`: a read
    /// after a publish, a merge or an owner's deallocation computes it afresh; any other read takes the cached one. The
    /// union itself runs outside the lock (it is pure); its result is kept only if no write landed meanwhile.
    func liveUnion() -> HostGitTrustSnapshot? {
        lock.lock()
        dropDeallocated()
        if let cachedUnion, cachedUnion.version == version {
            lock.unlock()
            return cachedUnion.snapshot
        }
        let live = entries.values.sorted { $0.order < $1.order }.map(\.snapshot)
        let seen = version
        lock.unlock()
        guard !live.isEmpty else { return nil }
        let union = Self.union(live)
        lock.lock()
        if version == seen { cachedUnion = (seen, union) }
        #if DEBUG
        unionComputationsHere += 1
        #endif
        lock.unlock()
        #if DEBUG
        HostGitTrust.noteUnionComputed()
        #endif
        return union
    }

    /// Drops the entries whose owner has been deallocated; a drop changes `version`. Called with `lock` held.
    private func dropDeallocated() {
        // Round 6h (W7): an ordinary read (every owner alive) no longer rebuilds the table; a scan without allocation.
        guard entries.values.contains(where: { $0.owner == nil }) else { return }
        let before = entries.count
        entries = entries.filter { $0.value.owner != nil }
        if entries.count != before { version &+= 1 }
    }

    /// Replaces `owner`'s snapshot with `transform(prior)`, where `prior` is its current snapshot (nil when it has none, or
    /// when the entry under its identity belongs to an owner that has been deallocated). `transform` runs outside the lock
    /// (it walks the file system and may write a log line, and a log line may run a test's code that publishes); when
    /// another write to the same owner lands meanwhile, it runs again on the newer snapshot, as often as that happens. A
    /// result is written only over the snapshot it was computed from, never forced: a `merge` computed from an older
    /// snapshot must not overwrite a newer `publish` and drop its roots (S6 of review 2). Each retry follows a write that
    /// did land, so the loop ends once the other writers stop; both writers run on the main actor today.
    func update(
        _ owner: any AnyObject & Sendable,
        _ transform: (HostGitTrustSnapshot?) -> HostGitTrustSnapshot
    ) {
        let id = ObjectIdentifier(owner)
        while true {
            let (prior, generation) = read(id, owner: owner)
            let next = transform(prior)
            if write(next, id: id, owner: owner, expectedGeneration: generation) { return }
        }
    }

    private func read(_ id: ObjectIdentifier, owner: AnyObject) -> (HostGitTrustSnapshot?, UInt64?) {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[id], entry.owner === owner else { return (nil, nil) }
        return (entry.snapshot, entry.generation)
    }

    /// False (and nothing written) when the entry changed since `expectedGeneration` was read (nil: there was no live entry).
    private func write(
        _ snapshot: HostGitTrustSnapshot, id: ObjectIdentifier, owner: AnyObject, expectedGeneration: UInt64?
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let live = entries[id].flatMap { $0.owner === owner ? $0 : nil }
        if live?.generation != expectedGeneration { return false }
        // Round 6h (W7): a write of the very content the owner holds (byte for byte: `hasSameBytes`, not `==`, which takes
        // two Unicode normal forms as equal) changes nothing any reader can see, so it lands without invalidating the
        // union and without bumping the generation (an update computed from the held snapshot stays valid). Every
        // project-list save republished an unchanged snapshot and threw the cached union away. A write whose content
        // differs in any byte still invalidates at once, below, under this lock.
        if let live, live.snapshot.hasSameBytes(as: snapshot) { return true }
        version &+= 1   // integration round 5a: a landed write invalidates the cached union
        if var entry = live {
            entry.snapshot = snapshot
            entry.generation &+= 1
            entries[id] = entry
        } else {
            // A new owner, or a new object at the address of a deallocated one: a fresh entry.
            nextOrder &+= 1
            entries[id] = Entry(owner: owner, snapshot: snapshot, order: nextOrder, generation: 0)
        }
        return true
    }

    /// The state before the first publish: the control base and the sessions root only.
    static func baseSnapshot() -> HostGitTrustSnapshot {
        HostGitTrustSnapshot.initial(
            controlBase: ProjectCloner.controlBase,
            sessionsRoot: NucleicPaths.storageLocations.sessions.path)
    }

    /// The union of `snapshots` (section 3.2): every recorded common directory and every agent-writable root of any of them.
    /// A common directory stays exempt (section 3.6.6) only when every snapshot that records it also exempts it and its
    /// root lies inside no root of the union, so one owner's projects can never widen the exemption of another's.
    static func union(_ snapshots: [HostGitTrustSnapshot]) -> HostGitTrustSnapshot {
        if snapshots.count == 1 { return snapshots[0] }
        var roots: [String] = []
        // Bytes (round 6d, item 12): a `Set<String>` dropped a root whose name is the other normal form of one seen.
        var seenRoots = Set<HostPathBytes.PathKey>()
        var recorded = Set<String>()
        var exemptCandidates = Set<String>()
        // Round 6i (H3-D175): a repository whose chats run on the Mac for any owner withholds the agent route.
        var hostRun = Set<String>()
        // Round 6j (P3): and who holds each of those hashes (project ids), merged per hash, so that a snapshot taken from the
        // union still lets a hash leave when the project that held it turns its sandbox on.
        var holders: [String: Set<ProjectID>] = [:]
        for snapshot in snapshots {
            for (hash, ids) in snapshot.hostRunHolders { holders[hash, default: []].formUnion(ids) }
            for root in snapshot.agentWritableRoots where seenRoots.insert(HostPathBytes.PathKey(root)).inserted {
                roots.append(root)
            }
            recorded.formUnion(snapshot.recordedCommonDirectories)
            exemptCandidates.formUnion(snapshot.exemptCommonDirectories)
            hostRun.formUnion(snapshot.hostRunRepositoryHashes)
        }
        // Both comparisons fold, as the snapshot's own do (review 2, S2; part B fix round 3, item 3): a directory one
        // snapshot exempts in one spelling is not exempt when another records it, in any spelling that folds alike,
        // without exempting it; and a root that folds alike with one enclosing its folder disqualifies it. Folding can
        // only remove an exemption, never add one.
        let notExemptSomewhere = Set(snapshots.flatMap { snapshot in
            snapshot.recordedCommonDirectories.subtracting(snapshot.exemptCommonDirectories).map(folded)
        })
        // Round 6h (W7): the union's roots are indexed once here (one fold per root); each exempt candidate then costs one
        // fold, and the result reuses the same index (`withCommonDirectories`), so the roots are not folded twice.
        let unionRoots = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: roots, exemptCommonDirectories: [])
        let exempt = exemptCandidates.filter { common in
            guard !notExemptSomewhere.contains(folded(common)) else { return false }
            return !unionRoots.isInsideAgentWritableRoot(rootOf(commonDirectory: common))
        }
        return unionRoots.withCommonDirectories(
            recorded: recorded, exempt: exempt, hostRunRepositoryHashes: hostRun, hostRunHolders: holders)
    }

    /// A default APFS volume's fold as bytes (round 6d: `HostPathBytes.apfsFoldKey`, which also takes `ſ` for `s`; it
    /// can only make more directories count as "not exempt somewhere", which removes exemptions, never adds one).
    /// Round 6i (H3-D177; SP-F1): the containment key, so the `/System/Volumes/Data` name of a folder folds alike too.
    private static func folded(_ path: String) -> HostPathBytes.PathKey {
        HostPathBytes.containmentKey(path)
    }

    /// The folder above a `.git` last component, by bytes (round 6d); `commonDirectory` itself for any other form.
    private static func rootOf(commonDirectory: String) -> String {
        guard HostPathBytes.same(HostPathBytes.lastComponent(commonDirectory), ".git"),
              let root = HostPathBytes.parent(commonDirectory)
        else { return commonDirectory }
        return root
    }
}

/// `HostGitQuarantine`'s set: `HostGitProfile.repositoryKey` values (16 hexadecimal digits, H3-D118), kept exactly as given,
/// so two keys that share their first 8 digits stay apart. Never cleared: the quarantine lasts until the app restarts
/// (section 3.10, owner answer d). Logs nothing; the caller that adds a key logs LOG6.
private final class HostGitQuarantineSet: @unchecked Sendable {
    static let shared = HostGitQuarantineSet()

    private let lock = NSLock()
    private var keys = Set<String>()
    /// Folded paths of quarantined common directories (D7), so another letter case of the same path is still found.
    /// Bytes (round 6d: `PathKey`, never `String`, whose `Set` would merge normal forms again).
    private var foldedPaths = Set<HostPathBytes.PathKey>()
    /// Volume and inode of quarantined common directories (D7; round 6d: APFS and HFS volumes only): a key that
    /// survives any rename.
    private var volumes = Set<HostGitQuarantineVolumeKey>()

    func insert(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        keys.insert(key)
    }

    func contains(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return keys.contains(key)
    }

    func insert(_ key: String, folded: HostPathBytes.PathKey?, identity: HostGitQuarantineVolumeKey?) {
        lock.lock()
        defer { lock.unlock() }
        keys.insert(key)
        if let folded { foldedPaths.insert(folded) }
        if let identity { volumes.insert(identity) }
    }

    /// Found by any of the keys given: the key, the folded path, a volume key (file-system id and inode), or a device and
    /// inode recorded on an APFS or HFS volume (`device`, for a caller that has no path to read the volume from).
    func contains(
        _ key: String, folded: HostPathBytes.PathKey?, device: SessionFileOpen.Identity?,
        volume: HostGitQuarantineVolumeKey?
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if keys.contains(key) { return true }
        if let folded, foldedPaths.contains(folded) { return true }
        if let volume, volumes.contains(where: { $0.sameEntry(as: volume) }) { return true }
        guard let device else { return false }
        return volumes.contains { $0.device == device.device && $0.inode == device.inode }
    }

    /// A default APFS volume's fold, as bytes (round 6d: `HostPathBytes.apfsFoldKey`; the old canonical composition and
    /// `lowercased()` missed `ſ`, which APFS folds to `s`). Round 6i (H3-D177): the containment key, so a repository
    /// quarantined under one firmlink name is found under the other (`/System/Volumes/Data/...`) too.
    static func folded(_ path: String) -> HostPathBytes.PathKey {
        HostPathBytes.containmentKey(path)
    }
}

/// Round 6d (item 7): where a quarantined common directory lives, for a key that survives a rename: the volume's
/// file-system id (`statfs` `f_fsid`), the device it had and the inode. Made only for an APFS or HFS volume
/// (`HostGitQuarantine.volumeKey`), where inode numbers are not reused.
struct HostGitQuarantineVolumeKey: Hashable, Sendable {
    let fileSystemID: [Int32]
    let device: UInt64
    let inode: UInt64

    /// The same entry: the same volume (file-system id) and inode, whatever device number it was mounted under.
    func sameEntry(as other: HostGitQuarantineVolumeKey) -> Bool {
        fileSystemID == other.fileSystemID && inode == other.inode
    }

    /// The volume types whose inode numbers are kept for an entry's life and never reused for another (`statfs`
    /// `f_fstypename`, compared by bytes): APFS and HFS (HFS+). Everything else (`msdos`, `exfat`, `smbfs`, `nfs`,
    /// `afpfs`, `webdav`, …) gives none.
    static func keepsIdentities(typeName: String) -> Bool {
        HostPathBytes.same(typeName, "apfs") || HostPathBytes.same(typeName, "hfs")
    }
}
