import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The session archiver's scratch space: `<parent>/.<root name>.nucleic-work/`, a SIBLING of the
/// sessions root, where `<parent>/<root name>` is the root's RESOLVED real path (`realpath`, so a
/// root reached through a link at its own name gets its sibling on the volume the link points
/// to).
///
/// Why a sibling: a shared "control" container mounts the whole sessions root read-write, so
/// anything the archiver names inside the root (a staging directory, the tar member list, the
/// partial archive) can be swapped for a link, a FIFO or a directory between two of its system
/// calls. In the default layout no container the app starts mounts the root's parent, so only
/// this user's own processes reach the sibling. That is a property of the default placement and
/// is NOT enforced: chat storage the user relocates into a tree that is mounted (the control base,
/// a project root or a worktree base), or a project whose root contains the data root, exposes
/// the parent too, and nothing refuses that until the mount guard of the next slice (H2).
///
/// Placement (``placement(resolvedRoot:rootDevice:siblingDevice:)``, a pure function): the
/// sibling, when it is (or can be created as) a private directory of this user ON THE ROOT'S
/// DEVICE, because publication is a `rename` from here into the root and a rename cannot cross
/// volumes; otherwise there is NO work directory. There is no fallback inside the root: the
/// shared container can list and write everything inside the root, and the archiver's steps
/// inside an operation directory go by path (tar's `-f`, `-T` and `-C`, the member list, the
/// staging and the publication rename), so a work directory there would let it plant a link that
/// makes tar write a partial archive, or extract a judged tree, wherever the link points. So
/// when the root is at the top of a volume (a mount point: the sibling would be on another
/// device), when the folder that holds it cannot be written, or when a link, a file or another
/// owner's entry occupies the sibling's name, every archive operation (compress, slim, restore,
/// staged read, verification) is REFUSED with
/// ``SessionStorageArchiver/ArchiveError/workDirectoryUnavailable``, one line is logged per
/// reason per process, and no scratch is created, used or removed inside the root (the archiver
/// still keeps its own names there: the archives, `.<id>.retired`/`.deleting`, the slim staging,
/// quarantine directories, the quarantine index `.quarantine/` and the integrity-scan cache; see
/// the list at the end of this comment). Moving Chat
/// Storage into a folder on that volume lifts the refusal. Whether it is lifted otherwise once
/// the shared container no longer mounts the root (H2) is a later decision.
///
/// Rules:
/// - the work directory is created with `mkdir` mode 0700 when absent, then verified (by `lstat`,
///   and by `fstat` of a no-follow descriptor) to be a real directory owned by the current user;
///   its permissions are reset to 0700. A link, a file or another owner at the name REFUSES the
///   operation that needed it (``SessionStorageArchiver/ArchiveError/workDirectoryUnavailable``,
///   one log line per reason per process);
/// - the work directory itself is never removed: a second app process (two release channels
///   share one sessions root on a Mac) may be between two of its own steps there. A work
///   directory that vanished anyway is re-created, a bounded number of times per operation;
/// - every operation (one compress, restore, staged read, verification) works in a fresh
///   sub-directory named by 128 random bits, mode 0700, and holds an exclusive `flock` on a
///   descriptor of that directory (opened `O_DIRECTORY | O_NOFOLLOW`) for its whole life. The
///   callers pair ``beginOperation(sessionsRoot:)`` with a `defer`'d ``endOperation(_:)``, which
///   removes the operation's tree through that descriptor (`openat`/`unlinkat`, never following a
///   link; deeper than ``descriptorDepthLimit`` levels by path, see
///   ``removeContents(ofDirectory:atPath:)``) and only then releases the lock. An operation
///   directory that cannot be created and locked refuses with
///   ``SessionStorageArchiver/ArchiveError/missingDirectory(_:)``;
/// - the first operation of each instance (``shared`` in the app: once per process) sweeps the
///   work directory (``sweep(sessionsRoot:)``): an entry that is not a directory is unlinked
///   (never opened, so a FIFO cannot block it); a directory is removed only when the sweep can
///   take its lock without waiting AND the name still refers to the directory it locked. A
///   directory another operation holds, in this process or another, is skipped without error.
///   One case is kept rather than deleted even when unlocked: a populated staged unpack
///   (`<op>/unpack/<id>/`) whose archive `<root>/<id>.tar.gz` is gone may be the only copy.
///
/// The creation race. Between an operation's `mkdir` and its `flock`, a sweeper in another
/// process may lock and remove the new directory; and a sweeper that took a lock must not remove
/// a directory that is no longer the one at that name. Both sides therefore compare the device
/// and inode of their locked descriptor with `lstat` of the name AFTER taking the lock: the
/// creator retries with a new name when its lock is busy, its open fails, or the identities
/// differ, so it never works in a directory it does not hold; the sweeper skips on a busy lock
/// or a mismatch and checks again just before its `rmdir`, so it never removes one it does not
/// hold. A `flock` belongs to the open file description, so a second open in the same process
/// conflicts too (a sweep never removes an operation of its own process). A filesystem that
/// does not support `flock` (some network volumes) runs operations without the lock (logged
/// once) and its sweep removes nothing.
///
/// Windows: the path-based behaviour, and NO lock is taken there; a second process's sweep can
/// remove a live operation's copies on Windows.
///
/// WHAT THIS LANDING LEAVES OPEN INSIDE THE ROOT (recorded for H2, not fixed here):
/// - the legacy transient names (`.<id>.tar.gz.partial`, `.verify`, `.unpack`, `.members`,
///   `.read`, `.restore`): this build never writes them, but with archive mutations on, reconcile
///   still deletes them (path-based `deleteTree`) or quarantines them when it finds one, so a
///   planted entry there is acted on;
/// - `.<id>.slim/`: the slim rewrite still stages there; a link swapped in for the new directory
///   during the two listings makes tar write the judged tree wherever it points, and the
///   `setAttributes(0o700)` on it follows the link too;
/// - `.<id>.retired`, `.<id>.deleting`, the quarantine directories and their index, and the
///   integrity-scan cache;
/// - the directory-walk race when an archive is CREATED: the member walk and tar read the session
///   by path, so a directory swapped for a link between two steps gets a file of the user read
///   into the archive (reachable by the control agent at once, and by a per-session agent through
///   its own `claude-home` after the next restore); a FIFO or a link to a device swapped in
///   before the hash blocks that thread while it holds the session's lock;
/// - `deleteEntry` follows a directory swapped for a link while it recurses, and its permission
///   repair (`chmod` by path) follows a link at the final component;
/// - the quarantine move renames into a predictable `.<id>.quarantine-<UTC>` name that can be
///   swapped for a link, moving the item anywhere on the volume;
/// - consuming the archive after an unpack is `FileManager.removeItem`, recursive and path-based
///   when the archive's name holds a directory;
/// - the Codex runtime prune (`FileManager.removeItem` on agent-writable `claude-home/.codex/*`)
///   runs even with archive mutations OFF, for unpacked chats.
/// Nothing caps an extraction's total size, member count or run time either.
final class SessionStorageWorkDirectory: @unchecked Sendable {
    /// The suffix of the sibling work directory's name (`.<root name>` + this).
    static let nameSuffix = ".nucleic-work"

    /// Inside an operation directory, the staged extraction of a transactional unpack: the one
    /// entry the sweep inspects before deleting (see the type comment).
    static let unpackName = "unpack"

    /// How many times one ``begin(sessionsRoot:)`` re-creates a vanished work directory or a
    /// lost operation directory before it refuses.
    static let creationAttempts = 8

    /// How many directory levels below the directory it is given
    /// ``removeContents(ofDirectory:atPath:)`` walks through descriptors, one held per level; a
    /// deeper sub-tree is removed by path (see there). Bounds the descriptors one removal holds
    /// at once (an archive can nest hundreds of directories, and a GUI process's soft limit is
    /// 256). Kept small because several operations can be removing trees at the same time
    /// (compressions of the maintenance pass, a restore, a sweep) and the removal by path below
    /// the bound is safe in the only placement there is.
    static let descriptorDepthLimit = 16

    /// The process's instance: every archiver call goes through it.
    static let shared = SessionStorageWorkDirectory()

    /// Where the work directory of a resolved sessions root goes, if anywhere.
    enum Placement: Equatable, Sendable {
        /// `<parent>/.<root name>.nucleic-work`, on the root's device.
        case sibling(URL)
        /// No work directory: archive operations are refused (see the type comment).
        case unavailable(Unavailability)
    }

    /// Why ``placement(resolvedRoot:rootDevice:siblingDevice:)`` found no work directory.
    enum Unavailability: Equatable, Sendable {
        /// The root has no usable last component (`/`, say).
        case noUsableName
        /// The sibling cannot be created (the folder that holds the root cannot be written).
        case cannotCreate
        /// The sibling is on another device: the root is a mount point (the top of a volume).
        case otherVolume
    }

    // MARK: - Names and placement

    /// The sessions root's real path (`realpath`), or its standardized path when that fails
    /// (a missing root: the operation that needs it fails on its own).
    static func resolvedRoot(_ root: URL) -> URL {
        #if os(Windows)
        return root.standardizedFileURL
        #else
        guard let resolved = realpath(root.path, nil) else { return root.standardizedFileURL }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        #endif
    }

    /// `<parent>/.<root name>.nucleic-work` of an already resolved root, or nil when the root
    /// has no usable last component.
    static func siblingURL(ofResolvedRoot root: URL) -> URL? {
        let name = root.lastPathComponent
        guard !name.isEmpty, name != "/", name != ".", name != ".." else { return nil }
        return root.deletingLastPathComponent()
            .appendingPathComponent("." + name + nameSuffix, isDirectory: true)
    }

    /// The work directory of `root`, derived from its resolved path (nil for a root without a
    /// usable name). It is used only when it is on the root's device (see
    /// ``placement(resolvedRoot:rootDevice:siblingDevice:)``); there is no other placement.
    static func url(forSessionsRoot root: URL) -> URL? {
        siblingURL(ofResolvedRoot: resolvedRoot(root))
    }

    /// The placement decision, pure: the sibling when it exists on the root's device; otherwise
    /// no work directory, with the reason (`siblingDevice` nil: the sibling cannot be created; a
    /// different device: the root is a mount point; or no usable sibling name).
    static func placement(resolvedRoot root: URL, rootDevice: UInt64, siblingDevice: UInt64?) -> Placement {
        guard let sibling = siblingURL(ofResolvedRoot: root) else { return .unavailable(.noUsableName) }
        guard let siblingDevice else { return .unavailable(.cannotCreate) }
        guard siblingDevice == rootDevice else { return .unavailable(.otherVolume) }
        return .sibling(sibling)
    }

    // MARK: - Operations (the archiver's entry points)

    /// ``begin(sessionsRoot:)`` on ``shared``.
    static func beginOperation(sessionsRoot root: URL) throws -> URL {
        try shared.begin(sessionsRoot: root)
    }

    /// ``end(_:)`` on ``shared``.
    static func endOperation(_ operation: URL) {
        shared.end(operation)
    }

    /// A point in this instance's protocol where a test can act (``setTestHook(_:)``).
    enum TestPoint: Sendable {
        /// In an operation's creation, after the `mkdir` and the no-follow `open` of this new
        /// operation directory and before its `flock`.
        case beforeOperationLock(URL)
        /// In the sweep of this entry, after its lock was taken and its contents removed, and
        /// before the final identity check that guards its `rmdir`.
        case beforeSweepRemoval(URL)
    }

    /// Called at each ``TestPoint`` with this instance's lock held (so it must not call back
    /// into this instance; a second instance is fine).
    typealias TestHook = @Sendable (TestPoint) -> Void

    private let lock = NSLock()
    /// Work directories this instance has swept (by path).
    private var swept: Set<String> = []
    #if !os(Windows)
    /// The descriptor (holding the operation's `flock`) of each live operation, by path.
    private var held: [String: Int32] = [:]
    #endif
    /// Tests only (``setTestHook(_:)``); nil in the app.
    private var testHook: TestHook?

    init() {}

    /// Install (or, with nil, remove) the hook this instance calls at each ``TestPoint``. Per
    /// instance, so suites running in parallel do not see each other's hooks.
    func setTestHook(_ hook: TestHook?) {
        lock.lock()
        testHook = hook
        lock.unlock()
    }

    /// Place (create if needed, verify) the work directory of `root`, sweep it if this is the
    /// instance's first use of it, and return a fresh, empty, owner-only operation directory
    /// inside it whose lock this instance holds until ``end(_:)``. Throws
    /// ``SessionStorageArchiver/ArchiveError/workDirectoryUnavailable`` (and logs once) when there
    /// is no usable work directory beside the root (see the type comment), and
    /// ``SessionStorageArchiver/ArchiveError/missingDirectory(_:)`` when the root cannot be
    /// inspected or no operation directory could be created and locked within
    /// ``creationAttempts``.
    func begin(sessionsRoot root: URL) throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        let resolved = Self.resolvedRoot(root)
        #if os(Windows)
        let work = try placeLocked(resolved)
        if swept.insert(work.path).inserted { sweepLocked(work, sessionsRoot: resolved) }
        let operation = work.appendingPathComponent(Self.randomName(), isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: operation, withIntermediateDirectories: false)
        } catch {
            throw Self.refuse(work.path, "an operation directory cannot be created")
        }
        return operation
        #else
        var lastFailure = "no operation directory could be created and locked"
        for _ in 0..<Self.creationAttempts {
            // Re-placed on every attempt: a work directory that vanished is re-created here.
            let work = try placeLocked(resolved)
            if swept.insert(work.path).inserted { sweepLocked(work, sessionsRoot: resolved) }
            switch Self.makeLockedOperation(in: work, hook: testHook) {
            case .made(let operation, let descriptor):
                held[operation.path] = descriptor
                return operation
            case .retry:
                continue
            case .failed(let code):
                lastFailure = "an operation directory cannot be created (errno \(code))"
                throw Self.refuse(work.path, lastFailure)
            }
        }
        throw Self.refuse(resolved.path, lastFailure)
        #endif
    }

    /// Remove `operation` and everything in it (through its locked descriptor, never following
    /// a link), then release its lock. The work directory itself stays.
    func end(_ operation: URL) {
        #if os(Windows)
        SessionStorageArchiver.removeCopy(operation)
        #else
        lock.lock()
        let descriptor = held.removeValue(forKey: operation.path)
        lock.unlock()
        // Not an operation of this instance: nothing of it is removed by name.
        guard let descriptor else { return }
        // Closing releases the lock, so only after the name is gone.
        defer { _ = close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return }
        Self.removeContents(ofDirectory: descriptor, atPath: operation.path)
        if Self.isSameDirectory(atPath: operation.path, as: info) { _ = rmdir(operation.path) }
        #endif
    }

    /// Sweep the work directory of `root` now (the first ``begin(sessionsRoot:)`` of an instance
    /// does this by itself). Throws like ``begin(sessionsRoot:)`` when there is no usable work
    /// directory, and then sweeps nothing.
    func sweep(sessionsRoot root: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        let resolved = Self.resolvedRoot(root)
        let work = try placeLocked(resolved)
        swept.insert(work.path)
        sweepLocked(work, sessionsRoot: resolved)
    }

    // MARK: - Creation and verification

    /// The work directory of the resolved `root`, created and verified: the sibling on the root's
    /// device, or a refusal (see the type comment). Nothing is created inside the root.
    private func placeLocked(_ root: URL) throws -> URL {
        #if os(Windows)
        guard let work = Self.siblingURL(ofResolvedRoot: root) else {
            throw Self.refuse(root.path, "the sessions root has no usable name")
        }
        let fm = FileManager.default
        if !fm.fileExists(atPath: work.path) {
            do {
                try fm.createDirectory(at: work, withIntermediateDirectories: false)
            } catch {
                if !fm.fileExists(atPath: work.path) {
                    throw Self.refuse(work.path, "it cannot be created")
                }
            }
        }
        guard SessionStorageArchiver.memberKind(atPath: work.path) == .directory else {
            throw Self.refuse(work.path, "it is not a directory")
        }
        return work
        #else
        var rootInfo = stat()
        guard stat(root.path, &rootInfo) == 0 else {
            throw Self.refuse(root.path, "the sessions root cannot be inspected (errno \(errno))")
        }
        let rootDevice = UInt64(truncatingIfNeeded: rootInfo.st_dev)
        let sibling = Self.siblingURL(ofResolvedRoot: root)
        var siblingDevice: UInt64?
        var createdSibling = false
        var createFailure: Int32 = 0
        if let sibling {
            // A link, a file or another owner at the sibling's name throws a refusal here.
            switch try Self.prepare(sibling) {
            case .ready(let device, let created):
                siblingDevice = device
                createdSibling = created
            case .cannotCreate(let code):
                createFailure = code
            }
        }
        switch Self.placement(resolvedRoot: root, rootDevice: rootDevice, siblingDevice: siblingDevice) {
        case .sibling(let work):
            return work
        case .unavailable(let reason):
            // A sibling this call just created on another volume is empty and never used.
            if createdSibling, let sibling { _ = rmdir(sibling.path) }
            let detail: String
            switch reason {
            case .noUsableName: detail = "the sessions root has no usable name"
            case .cannotCreate: detail = "a folder cannot be created beside it (errno \(createFailure))"
            case .otherVolume: detail = "it is at the top of a volume"
            }
            throw Self.unavailable(root.path, detail)
        }
        #endif
    }

    #if !os(Windows)
    private enum Prepared {
        case ready(device: UInt64, created: Bool)
        /// `mkdir` failed with this errno (other than `EEXIST`).
        case cannotCreate(Int32)
    }

    /// Create `work` (0700) when absent and verify it is a real directory of this user, reset to
    /// 0700. Throws ``SessionStorageArchiver/ArchiveError/workDirectoryUnavailable`` for a link,
    /// a non-directory or another owner.
    private static func prepare(_ work: URL) throws -> Prepared {
        var created = false
        if mkdir(work.path, 0o700) == 0 {
            created = true
        } else {
            let code = errno
            guard code == EEXIST else { return .cannotCreate(code) }
        }
        var named = stat()
        guard lstat(work.path, &named) == 0 else {
            throw unavailable(work.path, "its work directory cannot be inspected (errno \(errno))")
        }
        switch named.st_mode & S_IFMT {
        case S_IFDIR: break
        case S_IFLNK: throw unavailable(work.path, "a link is at its work directory's name")
        default: throw unavailable(work.path, "something other than a directory is at its work directory's name")
        }
        // The same entry through a descriptor that cannot follow a link swapped in since lstat.
        let descriptor = openDirectoryNoFollow(work.path)
        guard descriptor >= 0 else {
            throw unavailable(work.path, errno == ELOOP
                ? "a link is at its work directory's name"
                : "its work directory cannot be opened (errno \(errno))")
        }
        defer { _ = close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw unavailable(work.path, "something other than a directory is at its work directory's name")
        }
        guard info.st_uid == geteuid() else {
            throw unavailable(work.path, "its work directory is not owned by this user")
        }
        if (info.st_mode & 0o7777) != 0o700, fchmod(descriptor, 0o700) != 0 {
            throw unavailable(work.path, "its work directory's permissions cannot be restricted (errno \(errno))")
        }
        return .ready(device: UInt64(truncatingIfNeeded: info.st_dev), created: created)
    }

    private enum MadeOperation {
        case made(URL, Int32)
        /// Lost to a sweeper, a vanished work directory or a collision: try a new name.
        case retry
        case failed(Int32)
    }

    /// One attempt: `mkdir` a random name, open it as a directory without following a link,
    /// take its lock without waiting, and check that the name still refers to the locked
    /// directory (see the creation race in the type comment). `hook` is the instance's test hook.
    private static func makeLockedOperation(in work: URL, hook: TestHook?) -> MadeOperation {
        let operation = work.appendingPathComponent(randomName(), isDirectory: true)
        guard mkdir(operation.path, 0o700) == 0 else {
            let code = errno
            // ENOENT: the work directory vanished (the next attempt re-creates it); EEXIST: a
            // 128-bit collision or someone guessing the name.
            return code == ENOENT || code == EEXIST ? .retry : .failed(code)
        }
        let descriptor = openDirectoryNoFollow(operation.path)
        // Already swept away (ENOENT) or replaced (ELOOP, ENOTDIR): not ours any more.
        guard descriptor >= 0 else { return .retry }
        hook?(.beforeOperationLock(operation))
        switch lockExclusively(descriptor) {
        case .locked:
            break
        case .busy:
            // A sweeper holds it and will remove it.
            _ = close(descriptor)
            return .retry
        case .unsupported:
            logOnce(
                key: "flock|" + work.path,
                "Session storage: the archiver's work directory is on a volume without file "
                    + "locks; operations run unlocked there and its start-up sweep removes nothing")
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(),
              isSameDirectory(atPath: operation.path, as: info)
        else {
            _ = close(descriptor)
            return .retry
        }
        // The umask can only remove bits; put the owner's back if it removed those.
        if (info.st_mode & 0o7777) != 0o700 { _ = fchmod(descriptor, 0o700) }
        return .made(operation, descriptor)
    }

    private enum LockResult { case locked, busy, unsupported }

    /// `flock(LOCK_EX | LOCK_NB)`: never waits.
    private static func lockExclusively(_ descriptor: Int32) -> LockResult {
        while true {
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return .locked }
            let code = errno
            if code == EINTR { continue }
            // EWOULDBLOCK is EAGAIN on Darwin and Linux.
            return code == EAGAIN ? .busy : .unsupported
        }
    }

    /// `open(O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)`; -1 with `errno`.
    private static func openDirectoryNoFollow(_ path: String) -> Int32 {
        var descriptor: Int32
        repeat {
            descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        } while descriptor < 0 && errno == EINTR
        return descriptor
    }

    /// Whether the entry at `path` (by `lstat`, not followed) is a directory with the device
    /// and inode of `info`.
    private static func isSameDirectory(atPath path: String, as info: stat) -> Bool {
        var named = stat()
        guard lstat(path, &named) == 0 else { return false }
        return (named.st_mode & S_IFMT) == S_IFDIR
            && named.st_dev == info.st_dev && named.st_ino == info.st_ino
    }

    /// Remove everything inside the directory open at `descriptor` (whose path is `path`),
    /// children first, relative to descriptors: `fstatat(AT_SYMLINK_NOFOLLOW)` decides, a
    /// sub-directory is opened with `O_DIRECTORY | O_NOFOLLOW` and must have the identity
    /// `fstatat` saw, everything else is `unlinkat`'d as an entry (a link is removed, never
    /// followed; a FIFO is never opened). A directory without owner write/search permission is
    /// opened up through its descriptor (or, before it is opened, `fchmodat(AT_SYMLINK_NOFOLLOW)`,
    /// which never follows; where that is unsupported the entry is left). Best effort: returns
    /// whether everything went.
    ///
    /// The walk holds one descriptor per level, so it stops at ``descriptorDepthLimit`` levels
    /// below `descriptor`: at most that many descriptors (plus the caller's and one transient
    /// listing) are open at once. A sub-directory deeper than that, if its path still names the
    /// directory `fstatat` saw, is removed BY PATH with the archiver's `deleteTree`, which does
    /// not follow links in a tree that does not change while it runs. That holds here: the only
    /// placement is the sibling work directory, which in the default layout no container can
    /// write (see the type comment), and the tree is at rest (its operation's lock is held, by
    /// ``end(_:)`` or by the sweep). Honest trees of any depth are therefore removed completely.
    @discardableResult
    static func removeContents(ofDirectory descriptor: Int32, atPath path: String) -> Bool {
        removeContentsReporting(ofDirectory: descriptor, atPath: path).complete
    }

    /// What one ``removeContents(ofDirectory:atPath:)`` did.
    struct Removal: Sendable, Equatable {
        /// Whether everything went.
        var complete: Bool
        /// The greatest number of directory descriptors the walk itself held open at once (one
        /// per level below the directory it was given; the caller's descriptor and the transient
        /// listing duplicate are not counted). Never more than ``descriptorDepthLimit``.
        var maxDescriptorsHeld: Int
    }

    /// ``removeContents(ofDirectory:atPath:)``, also reporting the most descriptors it held.
    static func removeContentsReporting(ofDirectory descriptor: Int32, atPath path: String) -> Removal {
        var maxHeld = 0
        let complete = removeContents(ofDirectory: descriptor, atPath: path, depth: 0, maxHeld: &maxHeld)
        return Removal(complete: complete, maxDescriptorsHeld: maxHeld)
    }

    /// ``removeContents(ofDirectory:atPath:)`` for a directory `depth` levels below the first
    /// (so the walk holds `depth` descriptors of its own while in here); `maxHeld` is raised to
    /// the most it held.
    private static func removeContents(
        ofDirectory descriptor: Int32, atPath path: String, depth: Int, maxHeld: inout Int
    ) -> Bool {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return false }
        if (info.st_mode & 0o700) != 0o700 { _ = fchmod(descriptor, (info.st_mode & 0o7777) | 0o700) }
        guard let names = entryNames(ofDirectory: descriptor) else { return false }
        var complete = true
        for bytes in names {
            let name = bytes + [0]
            var child = stat()
            guard fstatat(descriptor, name, &child, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno != ENOENT { complete = false }
                continue
            }
            guard (child.st_mode & S_IFMT) == S_IFDIR else {
                if unlinkat(descriptor, name, 0) != 0, errno != ENOENT { complete = false }
                continue
            }
            let childPath = path + "/" + String(decoding: bytes.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard depth < descriptorDepthLimit else {
                if !removeDeepSubtree(atPath: childPath, as: child) { complete = false }
                continue
            }
            if (child.st_mode & 0o700) != 0o700 {
                _ = fchmodat(descriptor, name, (child.st_mode & 0o7777) | 0o700, AT_SYMLINK_NOFOLLOW)
            }
            var opened: Int32
            repeat {
                opened = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            } while opened < 0 && errno == EINTR
            guard opened >= 0 else {
                complete = false
                continue
            }
            maxHeld = max(maxHeld, depth + 1)
            var sub = stat()
            let same = fstat(opened, &sub) == 0 && sub.st_dev == child.st_dev && sub.st_ino == child.st_ino
            if same, !removeContents(ofDirectory: opened, atPath: childPath, depth: depth + 1, maxHeld: &maxHeld) {
                complete = false
            }
            _ = close(opened)
            guard same else {
                complete = false
                continue
            }
            if unlinkat(descriptor, name, AT_REMOVEDIR) != 0, errno != ENOENT { complete = false }
        }
        return complete
    }

    /// A sub-tree below ``descriptorDepthLimit``: removed by path (see
    /// ``removeContents(ofDirectory:atPath:)`` for why that is safe here), only while `path`
    /// still names the directory `expected` describes (a name that does not decode as UTF-8, or
    /// that changed, is left and reported).
    private static func removeDeepSubtree(atPath path: String, as expected: stat) -> Bool {
        guard isSameDirectory(atPath: path, as: expected) else { return false }
        do {
            try SessionStorageArchiver.deleteTree(URL(fileURLWithPath: path, isDirectory: true), faults: false)
            return true
        } catch {
            return false
        }
    }

    /// The raw names (no NUL, `.` and `..` skipped) in the directory open at `descriptor`, read
    /// through a duplicate so the caller's descriptor stays open.
    private static func entryNames(ofDirectory descriptor: Int32) -> [[CChar]]? {
        let copy = dup(descriptor)
        guard copy >= 0 else { return nil }
        guard let stream = fdopendir(copy) else {
            _ = close(copy)
            return nil
        }
        // closedir closes `copy`.
        defer { _ = closedir(stream) }
        rewinddir(stream)
        var names: [[CChar]] = []
        while let entry = readdir(stream) {
            let name: [CChar] = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                raw.prefix(while: { $0 != 0 }).map { CChar(bitPattern: $0) }
            }
            let dot = CChar(bitPattern: UInt8(ascii: "."))
            if name == [dot] || name == [dot, dot] || name.isEmpty { continue }
            names.append(name)
        }
        return names
    }
    #endif

    /// 128 random bits as 32 lowercase hex digits.
    static func randomName() -> String {
        var generator = SystemRandomNumberGenerator()
        func hex(_ value: UInt64) -> String {
            let digits = String(value, radix: 16)
            return String(repeating: "0", count: 16 - digits.count) + digits
        }
        return hex(generator.next()) + hex(generator.next())
    }

    // MARK: - Logging

    private static func refuse(_ path: String, _ reason: String) -> Error {
        logOnce(
            key: path + "|" + reason,
            "Session storage: the archiver's private work directory is unusable (\(reason)); "
                + "archive operations that need it are refused")
        return SessionStorageArchiver.ArchiveError.missingDirectory(path)
    }

    /// The refusal when there is no usable work directory beside the sessions root.
    private static func unavailable(_ path: String, _ reason: String) -> Error {
        logOnce(
            key: "unavailable|" + path + "|" + reason,
            "Session storage: there is no usable private work directory beside Chat Storage "
                + "(\(reason)), so archived chats cannot be opened or archived there; moving Chat "
                + "Storage into a folder on that volume fixes it")
        return SessionStorageArchiver.ArchiveError.workDirectoryUnavailable
    }

    private static let logLock = NSLock()
    nonisolated(unsafe) private static var loggedKeys: Set<String> = []

    /// One line per key per process. Never a path or file contents in the line itself.
    private static func logOnce(key: String, _ line: String) {
        logLock.lock()
        let fresh = loggedKeys.insert(key).inserted
        logLock.unlock()
        guard fresh else { return }
        NSLog("%@", line)
    }

    // MARK: - Start-up sweep

    /// Delete every leftover a crashed (or finished) process left in `work` that nobody holds,
    /// except one whose staged unpack may be the only copy of a session (kept, one log line).
    /// Called with `lock` held, only with a work directory ``placeLocked(_:)`` returned (the
    /// sibling: there is no other placement).
    private func sweepLocked(_ work: URL, sessionsRoot root: URL) {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: work.path)) ?? []
        for entry in entries.sorted() {
            let item = work.appendingPathComponent(entry)
            #if os(Windows)
            if let id = Self.orphanedUnpack(in: item, sessionsRoot: root) {
                Self.logKept(id)
                continue
            }
            SessionStorageArchiver.removeCopy(item)
            #else
            Self.sweepEntry(item, sessionsRoot: root, hook: testHook)
            #endif
        }
    }

    #if !os(Windows)
    private static func sweepEntry(_ item: URL, sessionsRoot root: URL, hook: TestHook?) {
        var named = stat()
        guard lstat(item.path, &named) == 0 else { return }
        guard (named.st_mode & S_IFMT) == S_IFDIR else {
            // A link, a file, a FIFO or a socket: no operation is ever anything but a directory.
            // `unlink` removes the entry; it neither follows nor opens it.
            _ = unlink(item.path)
            return
        }
        let descriptor = openDirectoryNoFollow(item.path)
        guard descriptor >= 0 else { return }
        // Closing releases the lock, so only after the removal below.
        defer { _ = close(descriptor) }
        // Busy: a live operation (of any process, this one included). Unsupported: nothing to
        // prove it is not one. Either way it is skipped.
        guard lockExclusively(descriptor) == .locked else { return }
        var info = stat()
        guard fstat(descriptor, &info) == 0, isSameDirectory(atPath: item.path, as: info) else { return }
        if let id = orphanedUnpack(in: item, sessionsRoot: root) {
            logKept(id)
            return
        }
        removeContents(ofDirectory: descriptor, atPath: item.path)
        hook?(.beforeSweepRemoval(item))
        // Still the directory this sweep locked: remove its (now empty) name.
        if isSameDirectory(atPath: item.path, as: info) { _ = rmdir(item.path) }
    }
    #endif

    private static func logKept(_ id: String) {
        NSLog("%@", "Session storage: kept a staged extraction of \(id.prefix(8)) in the "
            + "private work directory: its archive is gone, so it may be the only copy")
    }

    /// The session id of a populated `<item>/unpack/<id>/` whose `<root>/<id>.tar.gz` is absent.
    private static func orphanedUnpack(in item: URL, sessionsRoot root: URL) -> String? {
        let unpack = item.appendingPathComponent(unpackName, isDirectory: true)
        guard SessionStorageArchiver.memberKind(atPath: item.path) == .directory,
              SessionStorageArchiver.memberKind(atPath: unpack.path) == .directory
        else { return nil }
        let staged = (try? FileManager.default.contentsOfDirectory(atPath: unpack.path)) ?? []
        for id in staged.sorted()
        where SessionStorageArchiver.memberKind(atPath: unpack.appendingPathComponent(id).path) == .directory {
            let archive = root.appendingPathComponent(id + ".tar.gz", isDirectory: false)
            if SessionStorageArchiver.memberKind(atPath: archive.path) == nil { return id }
        }
        return nil
    }
}
