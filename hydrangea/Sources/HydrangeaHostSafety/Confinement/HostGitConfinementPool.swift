import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Synchronization

/// The scratch-area pool (freeze (b.5), the owner's O-2 "4 areas, one-off when busy").
///
/// Layout: `<resolved data root>/host-git/confine/<key>/<launch>-<n>/` holding `tmp/`, with the lock file
/// `<launch>-<n>.lock` beside it, and per lease a fresh `<launch>-f<k>/` holding `tmp/` and `args/` (see
/// `HostGitConfinementArea`); `<key>` is the first 32 hexadecimal digits of SHA-256 of the repository's resolved
/// common directory; `<launch>` is new at every start. Every folder below the data root is made with `mkdirat` and
/// opened with `openat(O_DIRECTORY | O_NOFOLLOW)` under the descriptor of its parent, and must be owned by this user and
/// writable by nobody else.
///
/// - A lease takes the lowest free slot of 0 to 3 (in-process table) and an exclusive `flock` on its lock file (another
///   process sharing the data root cannot take it); the area is emptied before it is handed out. When all four are busy
///   the call NEVER waits: it gets a one-off area `<launch>-x<k>`, removed when it is released, and a log line counts it.
/// - Every lease also gets a FRESH folder `<launch>-f<k>` (made with an exclusive `mkdirat`, a number never used in
///   this launch), removed at release.
/// - Release empties the area by descriptor (no link followed). An area that cannot be emptied is RETIRED: its name is
///   never used again in this launch (the slot's next lease gets `<launch>-<n>r<k>`). The design does not retire an
///   area whose call left a process running (a hostile child leaves any process group with one `setsid`, and it can
///   already write the repository itself): the next lease empties the area before use, and a signing call's scratch
///   is the fresh folder (supervisor's ruling on Q-M1, 2026-12-14).
/// - The launch sweep leaves every entry of a running launch (its liveness lock `<launch>.live` is held), removes of
///   the others every area whose lock is free (a held lock shows a live user) and every folder without a lock file,
///   and then a repository folder left empty. Removal by descriptor. (The freeze's "older than 30 days" rule for a
///   repository folder is not needed: an empty one is removed, and it is made again at no cost.)
/// - No lease when the data root lies inside an agent-writable root (or holds one).
final class HostGitConfinementPool: Sendable {
    static let areasPerRepository = 4
    /// The key folder the self-test's one-off folders use (not a hexadecimal key, so never a repository's).
    static let selfTestKey = "selftest"
    /// How deep `emptyFolder` descends; a deeper tree is not emptied (the area is retired).
    static let maximumDepth = 64

    /// One lease: which slot (nil for a one-off area), the folder name, and the held lock. `removesKeyFolder`: the key
    /// folder serves this lease alone (a stage's key, fix round 1), so `finish` removes it when it is left empty.
    struct Lease: Sendable {
        let key: String
        let slot: Int?
        let name: String
        let freshName: String
        let lockDescriptor: Int32
        var removesKeyFolder = false
    }

    private struct Table {
        var busy: [String: Set<Int>] = [:]
        var generation: [String: [Int: Int]] = [:]
        var nextOneOff = 0
        var nextFresh = 0
        var oneOffs = 0
        var retired = 0
    }

    /// The resolved data root.
    let dataRoot: String
    let hostGitFolder: String
    let confineFolder: String
    let launchID: String
    private let rootSource: @Sendable () -> [String]
    private let table = Mutex(Table())
    /// The launch's liveness lock `confine/<launch>.live`, held (`flock`) from the first lease until this pool ends:
    /// another launch's sweep leaves every entry of a launch whose liveness lock is held.
    private let liveDescriptor = Mutex<Int32?>(nil)

    /// Nil when the data root does not resolve.
    init?(dataRoot: URL, launchID: String, rootSource: @escaping @Sendable () -> [String]) {
        guard let resolved = HostGitConfinementFileFacts.live.realpath(dataRoot.path) else { return nil }
        self.dataRoot = resolved
        self.hostGitFolder = resolved == "/" ? "/host-git" : resolved + "/host-git"
        self.confineFolder = hostGitFolder + "/confine"
        self.launchID = launchID
        self.rootSource = rootSource
    }

    /// Sixteen hexadecimal digits from the system's random source.
    static func newLaunchID() -> String {
        var generator = SystemRandomNumberGenerator()
        let value = generator.next() as UInt64
        let digits = String(value, radix: 16)
        return String(repeating: "0", count: 16 - digits.count) + digits
    }

    /// The folder key of a repository: 32 hexadecimal digits of SHA-256 of its resolved common directory's bytes.
    static func repositoryKey(resolvedCommonDirectory: String) -> String {
        String(HostGitConfinementDigest.hex(HostGitConfinementDigest.sha256(Array(resolvedCommonDirectory.utf8)))
            .prefix(32))
    }

    deinit {
        if let descriptor = liveDescriptor.withLock({ $0 }) { close(descriptor) }
    }

    var counts: (oneOffs: Int, retired: Int) {
        table.withLock { ($0.oneOffs, $0.retired) }
    }

    // MARK: leasing

    /// An area for one call of the repository whose common directory is `commonDirectory`; nil when none can be made.
    ///
    /// Fix round 1 (R1-L1, the supervisor's ruling): `init` and `clone` have no repository yet and lease with their
    /// STAGE (a folder strictly inside `<data>/host-git/staging/`, whose last component may not exist yet). The path is
    /// resolved as `decide` resolves the stage (`resolveLeaf`), so the two compute the same key. A stage's area is a
    /// one-off area in a key folder of its own: both are removed at release (a crash leaves them to the launch sweep), so
    /// per-call key folders never accumulate.
    func lease(repository commonDirectory: String) -> HostGitConfinementArea? {
        guard dataRootIsOutsideRoots() else {
            HostGitConfinementLog.record("hostgit.confine.pool refused=data-root-inside-root")
            return nil
        }
        guard HostGitConfinementPaths.isValidValue(commonDirectory),
              let resolved = HostGitConfinementPaths.resolveLeaf(commonDirectory, facts: .live)
        else { return nil }
        let isStage = HostGitConfinementPaths.isStrictlyInside(resolved, root: hostGitFolder + "/staging")
        return lease(
            key: Self.repositoryKey(resolvedCommonDirectory: resolved), oneOffOnly: isStage, ownKeyFolder: isStage)
    }

    /// A one-off folder for the self-test (removed when released).
    func leaseSelfTestFolder() -> HostGitConfinementArea? {
        guard dataRootIsOutsideRoots() else { return nil }
        return lease(key: Self.selfTestKey, oneOffOnly: true)
    }

    private func dataRootIsOutsideRoots() -> Bool {
        let roots = rootSource().compactMap { root -> String? in
            HostGitConfinementPaths.isValidValue(root) ? HostGitConfinementFileFacts.live.realpath(root) : nil
        }
        return !roots.contains {
            HostGitConfinementPaths.isInside(dataRoot, root: $0)
                || HostGitConfinementPaths.isInside($0, root: hostGitFolder)
        }
    }

    /// Takes the launch's liveness lock once (made with the folders; a lock file a sweeper removed meanwhile is made
    /// again).
    private func ensureLive() -> Bool {
        if liveDescriptor.withLock({ $0 != nil }) { return true }
        guard let confine = openConfineFolder(create: true) else { return false }
        defer { close(confine) }
        let name = launchID + ".live"
        for _ in 0..<3 {
            let descriptor = openat(confine, name, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { return false }
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0,
               HostGitConfinementDescriptors.sameEntry(descriptor, parent: confine, name: name)
            {
                let stored = liveDescriptor.withLock { current -> Bool in
                    guard current == nil else { return false }
                    current = descriptor
                    return true
                }
                if !stored { close(descriptor) }
                return true
            }
            close(descriptor)
        }
        return false
    }

    private func lease(key: String, oneOffOnly: Bool, ownKeyFolder: Bool = false) -> HostGitConfinementArea? {
        guard ensureLive() else { return nil }
        for _ in 0..<3 {
            guard let keyDescriptor = openKeyFolder(key, create: true) else { return nil }
            defer { close(keyDescriptor) }
            let slot: Int? = oneOffOnly ? nil : table.withLock { table in
                let busy = table.busy[key, default: []]
                guard let free = (0..<Self.areasPerRepository).first(where: { !busy.contains($0) }) else { return nil }
                table.busy[key, default: []].insert(free)
                return free
            }
            let name: String
            if let slot {
                let generation = table.withLock { $0.generation[key]?[slot] ?? 0 }
                name = generation == 0 ? "\(launchID)-\(slot)" : "\(launchID)-\(slot)r\(generation)"
            } else {
                let (number, count) = table.withLock { table -> (Int, Int) in
                    table.nextOneOff += 1
                    if !oneOffOnly { table.oneOffs += 1 }
                    return (table.nextOneOff, table.oneOffs)
                }
                name = "\(launchID)-x\(number)"
                if !oneOffOnly { HostGitConfinementLog.record("hostgit.confine.pool oneoff=\(count)") }
            }
            if let lockDescriptor = prepare(keyDescriptor: keyDescriptor, name: name) {
                guard let freshName = makeFresh(keyDescriptor: keyDescriptor) else {
                    close(lockDescriptor)
                    if let slot { table.withLock { _ = $0.busy[key]?.remove(slot) } }
                    return nil
                }
                let lease = Lease(
                    key: key, slot: slot, name: name, freshName: freshName, lockDescriptor: lockDescriptor,
                    removesKeyFolder: ownKeyFolder)
                let folder = confineFolder + "/" + key + "/"
                return HostGitConfinementArea(
                    path: folder + name, freshPath: folder + freshName, hostGitFolder: hostGitFolder,
                    repositoryKey: key == Self.selfTestKey ? nil : key, pool: self, lease: lease)
            }
            if let slot { retire(key: key, slot: slot) }
        }
        return nil
    }

    /// Makes this lease's fresh folder `<launch>-f<k>` (exclusive: an existing name is never reused) with `tmp/` and
    /// `args/`; its name, or nil.
    private func makeFresh(keyDescriptor: Int32) -> String? {
        for _ in 0..<8 {
            let number = table.withLock { table -> Int in
                table.nextFresh += 1
                return table.nextFresh
            }
            let name = "\(launchID)-f\(number)"
            guard mkdirat(keyDescriptor, name, 0o700) == 0 else {
                if errno == EEXIST { continue }
                return nil
            }
            guard let fresh = HostGitConfinementDescriptors.openDirectory(keyDescriptor, name) else {
                _ = HostGitConfinementDescriptors.removeEntry(keyDescriptor, name)
                return nil
            }
            let made = mkdirat(fresh, "tmp", 0o700) == 0 && mkdirat(fresh, "args", 0o700) == 0
            close(fresh)
            guard made else {
                _ = HostGitConfinementDescriptors.removeEntry(keyDescriptor, name)
                return nil
            }
            return name
        }
        return nil
    }

    /// Takes the lock of `name` and makes (or reuses) its folder, emptied, with a fresh `tmp/`. Returns the
    /// held lock's descriptor, or nil (the lock is held elsewhere, or the folder cannot be made or emptied).
    private func prepare(keyDescriptor: Int32, name: String) -> Int32? {
        let lockName = name + ".lock"
        let lock = openat(keyDescriptor, lockName, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { return nil }
        // The lock must be held, and still be the entry of that name (a sweeper may have removed it meanwhile).
        guard flock(lock, LOCK_EX | LOCK_NB) == 0,
              HostGitConfinementDescriptors.sameEntry(lock, parent: keyDescriptor, name: lockName)
        else {
            close(lock)
            return nil
        }
        guard mkdirat(keyDescriptor, name, 0o700) == 0 || errno == EEXIST,
              let area = HostGitConfinementDescriptors.openDirectory(keyDescriptor, name)
        else {
            close(lock)
            return nil
        }
        defer { close(area) }
        guard HostGitConfinementDescriptors.emptyFolder(area, depth: 0), mkdirat(area, "tmp", 0o700) == 0 else {
            close(lock)
            return nil
        }
        return lock
    }

    private func retire(key: String, slot: Int) {
        let count = table.withLock { table -> Int in
            table.busy[key]?.remove(slot)
            table.generation[key, default: [:]][slot, default: 0] += 1
            table.retired += 1
            return table.retired
        }
        HostGitConfinementLog.record("hostgit.confine.pool retired=\(count)")
    }

    // MARK: release

    /// The end of a lease (from `HostGitConfinementArea.release`): the fresh folder is removed; a one-off area is
    /// removed; a pooled one is emptied, or retired when that fails.
    func finish(_ lease: Lease) {
        let keyDescriptor = openKeyFolder(lease.key, create: false)
        defer { if let keyDescriptor { close(keyDescriptor) } }
        if let keyDescriptor {
            _ = HostGitConfinementDescriptors.removeEntry(keyDescriptor, lease.freshName)
        }
        guard let slot = lease.slot else {
            if let keyDescriptor {
                _ = HostGitConfinementDescriptors.removeEntry(keyDescriptor, lease.name)
                unlinkat(keyDescriptor, lease.name + ".lock", 0)
            }
            close(lease.lockDescriptor)
            // A stage's key folder served this lease alone: removed when empty (rmdir fails harmlessly otherwise).
            if lease.removesKeyFolder, let confine = openConfineFolder(create: false) {
                unlinkat(confine, lease.key, AT_REMOVEDIR)
                close(confine)
            }
            return
        }
        var emptied = false
        if let keyDescriptor, let area = HostGitConfinementDescriptors.openDirectory(keyDescriptor, lease.name) {
            emptied = HostGitConfinementDescriptors.emptyFolder(area, depth: 0) && mkdirat(area, "tmp", 0o700) == 0
            close(area)
        }
        close(lease.lockDescriptor)
        if emptied {
            table.withLock { _ = $0.busy[lease.key]?.remove(slot) }
        } else {
            retire(key: lease.key, slot: slot)
        }
    }

    // MARK: the launch sweep

    /// Leaves every entry of a launch whose liveness lock is held (a running process). Of every other launch, removes
    /// each area whose lock is free, each folder that has no lock file (fresh folders, an area whose lock file is
    /// gone), and the launch's liveness file; then every repository folder left empty. Returns how many folders were
    /// removed.
    @discardableResult
    func sweep() -> Int {
        guard let confine = openConfineFolder(create: false) else { return 0 }
        defer { close(confine) }
        var alive: Set<String> = [launchID]
        for entry in HostGitConfinementDescriptors.entries(confine) where entry.text.hasSuffix(".live") {
            let name = entry.text
            let launch = String(name.dropLast(5))
            guard launch != launchID else { continue }
            let descriptor = openat(confine, name, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { continue }
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0,
               HostGitConfinementDescriptors.sameEntry(descriptor, parent: confine, name: name)
            {
                unlinkat(confine, name, 0)
            } else {
                alive.insert(launch)
            }
            close(descriptor)
        }
        func isAlive(_ name: String) -> Bool {
            guard let dash = name.firstIndex(of: "-") else { return false }
            return alive.contains(String(name[..<dash]))
        }
        var removed = 0
        // Folders of ended launches that could not be removed (fix round 1, R1-L3: only what the user's own flags and
        // permissions cannot clear; the next launch's sweep tries again).
        var left = 0
        for key in HostGitConfinementDescriptors.entries(confine) where !key.text.hasSuffix(".live") {
            guard let keyDescriptor = HostGitConfinementDescriptors.openDirectory(confine, key.text) else { continue }
            let names = HostGitConfinementDescriptors.entries(keyDescriptor).map(\.text)
            for lockName in names where lockName.hasSuffix(".lock") {
                let name = String(lockName.dropLast(5))
                guard !isAlive(name) else { continue }
                let lock = openat(keyDescriptor, lockName, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
                guard lock >= 0 else { continue }
                if flock(lock, LOCK_EX | LOCK_NB) == 0,
                   HostGitConfinementDescriptors.sameEntry(lock, parent: keyDescriptor, name: lockName)
                {
                    if HostGitConfinementDescriptors.removeEntry(keyDescriptor, name) {
                        removed += 1
                        unlinkat(keyDescriptor, lockName, 0)
                    } else {
                        // Kept with its lock file, so a later sweep finds it again.
                        left += 1
                    }
                }
                close(lock)
            }
            for name in names where !name.hasSuffix(".lock") && !isAlive(name) && !names.contains(name + ".lock") {
                if HostGitConfinementDescriptors.removeEntry(keyDescriptor, name) { removed += 1 } else { left += 1 }
            }
            close(keyDescriptor)
            unlinkat(confine, key.text, AT_REMOVEDIR)
        }
        HostGitConfinementLog.record("hostgit.confine.sweep removed=\(removed) left=\(left)")
        return removed
    }

    // MARK: folders

    private func openConfineFolder(create: Bool) -> Int32? {
        let root = open(dataRoot, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard root >= 0 else { return nil }
        defer { close(root) }
        guard let hostGit = HostGitConfinementDescriptors.openDirectory(root, "host-git", create: create) else {
            return nil
        }
        defer { close(hostGit) }
        return HostGitConfinementDescriptors.openDirectory(hostGit, "confine", create: create)
    }

    private func openKeyFolder(_ key: String, create: Bool) -> Int32? {
        guard let confine = openConfineFolder(create: create) else { return nil }
        defer { close(confine) }
        return HostGitConfinementDescriptors.openDirectory(confine, key, create: create)
    }
}

/// Descriptor-based folder work: nothing here follows a link.
enum HostGitConfinementDescriptors {
    struct Entry {
        /// The name's bytes with a terminating NUL (used as given: a name that is not UTF-8 is still removable).
        let bytes: [CChar]
        var text: String { String(decoding: bytes.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self) }
    }

    /// `openat(O_DIRECTORY | O_NOFOLLOW)` of `name` under `parent` (made first, 0700, when `create`), accepted only when
    /// owned by this user and writable by nobody else.
    static func openDirectory(_ parent: Int32, _ name: String, create: Bool = false) -> Int32? {
        if create, mkdirat(parent, name, 0o700) != 0, errno != EEXIST { return nil }
        let descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), info.st_mode & (S_IWGRP | S_IWOTH) == 0 else {
            close(descriptor)
            return nil
        }
        return descriptor
    }

    /// True when `descriptor` and the entry `name` of `parent` (not followed) are the same file.
    static func sameEntry(_ descriptor: Int32, parent: Int32, name: String) -> Bool {
        var open = stat()
        var entry = stat()
        guard fstat(descriptor, &open) == 0, fstatat(parent, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 else {
            return false
        }
        return open.st_dev == entry.st_dev && open.st_ino == entry.st_ino
    }

    /// The names in a folder (no `.`/`..`), as read through a duplicate of `descriptor`.
    static func entries(_ descriptor: Int32) -> [Entry] {
        let copy = dup(descriptor)
        guard copy >= 0 else { return [] }
        guard let directory = fdopendir(copy) else {
            close(copy)
            return []
        }
        defer { closedir(directory) }
        rewinddir(directory)
        var result: [Entry] = []
        while let entry = readdir(directory) {
            let bytes: [CChar] = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                let characters = raw.bindMemory(to: CChar.self)
                let length = strnlen(characters.baseAddress!, raw.count)
                return Array(characters.prefix(length)) + [0]
            }
            if bytes == [46, 0] || bytes == [46, 46, 0] { continue }
            result.append(Entry(bytes: bytes))
        }
        return result
    }

    /// Removes everything inside the folder `descriptor` (not the folder itself), depth first, never following a link:
    /// each entry is examined with `fstatat(AT_SYMLINK_NOFOLLOW)`, a folder is entered with `openat(O_NOFOLLOW)`, a link
    /// is removed as a link. A second pass checks that nothing new appeared. False when anything stays.
    static func emptyFolder(_ descriptor: Int32, depth: Int) -> Bool {
        guard depth < HostGitConfinementPool.maximumDepth else { return false }
        // An immutable or append-only folder refuses every removal inside it: cleared first (R1-L3).
        clearUserLockFlags(descriptor)
        for _ in 0..<2 {
            let names = entries(descriptor)
            if names.isEmpty { return true }
            for name in names {
                guard removeEntry(descriptor, bytes: name.bytes, depth: depth) else { return false }
            }
        }
        return entries(descriptor).isEmpty
    }

    /// Removes the entry `name` of `parent` (a folder with everything in it); a missing entry counts as removed.
    @discardableResult
    static func removeEntry(_ parent: Int32, _ name: String) -> Bool {
        removeEntry(parent, bytes: Array(name.utf8CString), depth: 0)
    }

    private static func removeEntry(_ parent: Int32, bytes: [CChar], depth: Int) -> Bool {
        bytes.withUnsafeBufferPointer { buffer -> Bool in
            let name = buffer.baseAddress!
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
            if info.st_mode & S_IFMT == S_IFDIR {
                let child = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { return false }
                let emptied = emptyFolder(child, depth: depth + 1)   // clears the folder's own flags too
                close(child)
                guard emptied else { return false }
                return unlinkat(parent, name, AT_REMOVEDIR) == 0 || errno == ENOENT
            }
            clearUserLockFlags(parent, name, info)
            return unlinkat(parent, name, 0) == 0 || errno == ENOENT
        }
    }

    // MARK: file flags (fix round 1, review R1-L3)

    // A confined call may set `uchg` or `uappnd` on what it writes in its area (`file-write-flags` is part of
    // `file-write*`); either flag makes the entry (or, on a folder, everything in it) impossible to remove, which used to
    // retire the area for good and leave it on disk for ever. The flags a process of this user can set, this user can
    // clear: they are cleared BY DESCRIPTOR (the entry opened without following a link, its identity checked against the
    // `lstat` taken before), never by path. System flags (`schg`, `sappnd`) need root to set and to clear: such an entry
    // stays, the area is retired, and the launch sweep counts it (`left=`). Darwin only (Linux has no such user flags).

    #if canImport(Darwin)
    static let userLockFlags = UInt32(UF_IMMUTABLE | UF_APPEND)

    /// Clears the user lock flags of the open folder (or file) `descriptor`.
    static func clearUserLockFlags(_ descriptor: Int32) {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_flags & userLockFlags != 0 else { return }
        _ = fchflags(descriptor, info.st_flags & ~userLockFlags)
    }

    /// Clears the user lock flags of the entry `name` of `parent` (`info` is its `lstat`): a link through `O_SYMLINK`, a
    /// FIFO without waiting (`O_NONBLOCK`), anything else read-only; only when the opened file is that entry.
    static func clearUserLockFlags(_ parent: Int32, _ name: UnsafePointer<CChar>, _ info: stat) {
        guard info.st_flags & userLockFlags != 0 else { return }
        let isLink = info.st_mode & S_IFMT == S_IFLNK
        let flags = (isLink ? O_SYMLINK : O_NOFOLLOW) | O_RDONLY | O_NONBLOCK | O_CLOEXEC
        let descriptor = openat(parent, name, flags)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else { return }
        _ = fchflags(descriptor, opened.st_flags & ~userLockFlags)
    }
    #else
    static func clearUserLockFlags(_ descriptor: Int32) {}
    static func clearUserLockFlags(_ parent: Int32, _ name: UnsafePointer<CChar>, _ info: stat) {}
    #endif
}

/// SHA-256 (FIPS 180-4), portable: the module depends on no crypto library on any platform. Used only for the pool's
/// folder names.
enum HostGitConfinementDigest {
    private static let constants: [UInt32] = [
        0x428a_2f98, 0x7137_4491, 0xb5c0_fbcf, 0xe9b5_dba5, 0x3956_c25b, 0x59f1_11f1, 0x923f_82a4, 0xab1c_5ed5,
        0xd807_aa98, 0x1283_5b01, 0x2431_85be, 0x550c_7dc3, 0x72be_5d74, 0x80de_b1fe, 0x9bdc_06a7, 0xc19b_f174,
        0xe49b_69c1, 0xefbe_4786, 0x0fc1_9dc6, 0x240c_a1cc, 0x2de9_2c6f, 0x4a74_84aa, 0x5cb0_a9dc, 0x76f9_88da,
        0x983e_5152, 0xa831_c66d, 0xb003_27c8, 0xbf59_7fc7, 0xc6e0_0bf3, 0xd5a7_9147, 0x06ca_6351, 0x1429_2967,
        0x27b7_0a85, 0x2e1b_2138, 0x4d2c_6dfc, 0x5338_0d13, 0x650a_7354, 0x766a_0abb, 0x81c2_c92e, 0x9272_2c85,
        0xa2bf_e8a1, 0xa81a_664b, 0xc24b_8b70, 0xc76c_51a3, 0xd192_e819, 0xd699_0624, 0xf40e_3585, 0x106a_a070,
        0x19a4_c116, 0x1e37_6c08, 0x2748_774c, 0x34b0_bcb5, 0x391c_0cb3, 0x4ed8_aa4a, 0x5b9c_ca4f, 0x682e_6ff3,
        0x748f_82ee, 0x78a5_636f, 0x84c8_7814, 0x8cc7_0208, 0x90be_fffa, 0xa450_6ceb, 0xbef9_a3f7, 0xc671_78f2,
    ]

    static func sha256(_ message: [UInt8]) -> [UInt8] {
        var state: [UInt32] = [
            0x6a09_e667, 0xbb67_ae85, 0x3c6e_f372, 0xa54f_f53a, 0x510e_527f, 0x9b05_688c, 0x1f83_d9ab, 0x5be0_cd19,
        ]
        var padded = message
        padded.append(0x80)
        while padded.count % 64 != 56 { padded.append(0) }
        let bitLength = UInt64(message.count) &* 8
        for shift in stride(from: 56, through: 0, by: -8) { padded.append(UInt8(truncatingIfNeeded: bitLength >> shift)) }
        var words = [UInt32](repeating: 0, count: 64)
        for chunk in stride(from: 0, to: padded.count, by: 64) {
            for index in 0..<16 {
                let base = chunk + index * 4
                words[index] = UInt32(padded[base]) << 24 | UInt32(padded[base + 1]) << 16
                    | UInt32(padded[base + 2]) << 8 | UInt32(padded[base + 3])
            }
            for index in 16..<64 {
                let s0 = rotate(words[index - 15], 7) ^ rotate(words[index - 15], 18) ^ (words[index - 15] >> 3)
                let s1 = rotate(words[index - 2], 17) ^ rotate(words[index - 2], 19) ^ (words[index - 2] >> 10)
                words[index] = words[index - 16] &+ s0 &+ words[index - 7] &+ s1
            }
            var (a, b, c, d, e, f, g, h) = (state[0], state[1], state[2], state[3], state[4], state[5], state[6], state[7])
            for index in 0..<64 {
                let s1 = rotate(e, 6) ^ rotate(e, 11) ^ rotate(e, 25)
                let choice = (e & f) ^ (~e & g)
                let t1 = h &+ s1 &+ choice &+ constants[index] &+ words[index]
                let s0 = rotate(a, 2) ^ rotate(a, 13) ^ rotate(a, 22)
                let majority = (a & b) ^ (a & c) ^ (b & c)
                let t2 = s0 &+ majority
                (h, g, f, e, d, c, b, a) = (g, f, e, d &+ t1, c, b, a, t1 &+ t2)
            }
            state[0] &+= a
            state[1] &+= b
            state[2] &+= c
            state[3] &+= d
            state[4] &+= e
            state[5] &+= f
            state[6] &+= g
            state[7] &+= h
        }
        return state.flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> (24 - 8 * $0)) } }
    }

    static func hex(_ bytes: [UInt8]) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count * 2)
        for byte in bytes {
            result.append(digits[Int(byte >> 4)])
            result.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: result, as: UTF8.self)
    }

    private static func rotate(_ value: UInt32, _ count: UInt32) -> UInt32 {
        (value >> count) | (value << (32 - count))
    }
}
