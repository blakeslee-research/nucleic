import Foundation
@_spi(HostSafety) import HydrangeaHostSafety

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Writes into git directories relative to a descriptor (section 3.12.4). Every function opens every entry with
/// `O_NOFOLLOW`; errors are `SessionFileOpen.Failure`. The descriptor code is POSIX; on Windows the same signatures fall
/// back to Foundation by path (the `Int32` is then an app-side handle naming a path).
enum HostGitDescriptorFiles {
    /// `open(path, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)`; throws when `expected` is given and the identity differs.
    /// Ownership: on success the caller owns the descriptor and closes it with `close`; on a throw nothing is left open
    /// (a descriptor whose identity differed is closed here, `ESTALE`).
    static func openDirectory(_ path: String, expected: SessionFileOpen.Identity?) throws -> Int32 {
        #if os(Windows)
        return try DescriptorHandles.shared.openDirectory(path, expected: expected)
        #else
        let descriptor = try DescriptorCalls.retrying { open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard let expected else { return descriptor }
        guard SessionFileOpen.identity(ofDescriptor: descriptor) == expected else {
            DescriptorCalls.closeQuietly(descriptor)
            throw SessionFileOpen.Failure(code: ESTALE)
        }
        return descriptor
        #endif
    }

    /// `openat(directory, name, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)`; `name` must be one path component.
    /// Ownership: on success the caller owns the new descriptor; on a throw nothing was opened. `directory` stays the
    /// caller's either way.
    static func openDirectory(named name: String, in directory: Int32) throws -> Int32 {
        try DescriptorCalls.checkComponent(name)
        #if os(Windows)
        return try DescriptorHandles.shared.openDirectory(named: name, in: directory)
        #else
        return try DescriptorCalls.retrying {
            openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        #endif
    }

    /// `mkdirat(directory, name, mode)` when `name` is absent, then `openDirectory(named:in:)`; an existing entry that is
    /// not a real directory refuses. For `excludeNucleicDir`'s `info` (part R7).
    /// Ownership: as `openDirectory(named:in:)`; a directory created before a failed open is left in place.
    static func openOrCreateDirectory(named name: String, in directory: Int32, mode: Int) throws -> Int32 {
        try DescriptorCalls.checkComponent(name)
        #if os(Windows)
        return try DescriptorHandles.shared.openOrCreateDirectory(named: name, in: directory)
        #else
        if mkdirat(directory, name, mode_t(truncatingIfNeeded: mode)) != 0 && errno != EEXIST {
            throw SessionFileOpen.Failure(code: errno)
        }
        // An existing link, file or FIFO at `name` fails here (`ELOOP` or `ENOTDIR`); nothing is created through it.
        return try openDirectory(named: name, in: directory)
        #endif
    }

    /// `openat(… O_NOFOLLOW)`, a regular file of at most `limit` bytes, read without blocking on a FIFO.
    /// Ownership: the file's descriptor is closed before it returns or throws; `directory` stays the caller's.
    /// A missing entry throws `ENOENT`, a link `ELOOP`, a directory `EISDIR`, anything else `EINVAL`, more than
    /// `limit` bytes `EFBIG`.
    static func readRegularFile(named name: String, in directory: Int32, limit: Int) throws -> Data {
        try DescriptorCalls.checkComponent(name)
        #if os(Windows)
        return try DescriptorHandles.shared.readRegularFile(named: name, in: directory, limit: limit)
        #else
        let descriptor = try DescriptorCalls.retrying {
            openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_NOCTTY)
        }
        defer { DescriptorCalls.closeQuietly(descriptor) }
        // The decision is made on the descriptor, never on the name (as `SessionFileOpen` does).
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw SessionFileOpen.Failure(code: errno) }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw SessionFileOpen.Failure(code: (info.st_mode & S_IFMT) == S_IFDIR ? EISDIR : EINVAL)
        }
        guard info.st_size >= 0, UInt64(info.st_size) <= UInt64(max(0, limit)) else {
            throw SessionFileOpen.Failure(code: EFBIG)
        }
        let status = fcntl(descriptor, F_GETFL)
        if status >= 0 { _ = fcntl(descriptor, F_SETFL, status & ~O_NONBLOCK) }
        var result = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while result.count <= limit {
            let wanted = min(chunk.count, limit + 1 - result.count)
            let count = chunk.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, wanted) }
            if count < 0 {
                if errno == EINTR { continue }
                throw SessionFileOpen.Failure(code: errno)
            }
            if count == 0 { break }
            result.append(contentsOf: chunk[0..<count])
        }
        guard result.count <= limit else { throw SessionFileOpen.Failure(code: EFBIG) }
        return result
        #endif
    }

    /// Writes `contents` to a new temporary entry in `directory`, `fsync`s it and `renameat`s it onto `name`.
    /// The new entry keeps the permission bits of the regular file it replaces; a new name gets `newFileMode` (0600 unless
    /// the caller writes a file git itself would create, which passes 0666 so that the process umask applies at creation,
    /// as it does for git: integration round 4a, N3), applied by the creating `openat`, never by path.
    /// Ownership: the temporary entry's descriptor is closed before it returns or throws, and on a throw the temporary
    /// entry is removed and `name` is as it was; `directory` stays the caller's.
    static func replaceFile(named name: String, in directory: Int32, contents: Data, newFileMode: UInt32 = 0o600) throws {
        try DescriptorCalls.checkComponent(name)
        #if os(Windows)
        try DescriptorHandles.shared.replaceFile(named: name, in: directory, contents: contents)
        #else
        let temporary = ".\(name).\(UUID().uuidString).tmp"
        let descriptor = try DescriptorCalls.retrying {
            openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(newFileMode & 0o777))
        }
        var installed = false
        defer {
            DescriptorCalls.closeQuietly(descriptor)
            if !installed { _ = unlinkat(directory, temporary, 0) }
        }
        var existing = stat()
        if fstatat(directory, name, &existing, AT_SYMLINK_NOFOLLOW) == 0, (existing.st_mode & S_IFMT) == S_IFREG {
            _ = fchmod(descriptor, existing.st_mode & 0o777)
        }
        try DescriptorCalls.writeAll(descriptor, contents)
        guard fsync(descriptor) == 0 else { throw SessionFileOpen.Failure(code: errno) }
        // `renameat` replaces whatever entry holds `name` (a link included) and never writes through it.
        guard renameat(directory, temporary, directory, name) == 0 else { throw SessionFileOpen.Failure(code: errno) }
        installed = true
        #endif
    }

    /// git's lock protocol: `openat(directory, "<name>.lock", O_CREAT | O_EXCL | O_NOFOLLOW)`, retried every 50 ms for up
    /// to `retryFor` seconds. Returns the lock's descriptor.
    /// Ownership: on success the caller owns the descriptor and `<name>.lock`, and ends them with exactly one of
    /// `commitLock` (success) or `abandonLock`; on a throw (`EEXIST` once the time is up) nothing was created or opened.
    static func lock(named name: String, in directory: Int32, retryFor: TimeInterval) throws -> Int32 {
        try DescriptorCalls.checkComponent(name)
        let lockName = name + ".lock"
        let deadline = Date().addingTimeInterval(max(0, retryFor))
        while true {
            do {
                #if os(Windows)
                return try DescriptorHandles.shared.createLock(named: lockName, in: directory)
                #else
                // 0666 under the umask, as git creates its lock files.
                return try DescriptorCalls.retrying {
                    openat(directory, lockName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o666))
                }
                #endif
            } catch let failure as SessionFileOpen.Failure where failure.code == EEXIST {
                guard Date() < deadline else { throw failure }
                #if os(Windows)
                Thread.sleep(forTimeInterval: 0.05)
                #else
                _ = usleep(50_000)
                #endif
            }
        }
    }

    /// Writes `contents` into the held lock, `fsync`s it and renames `<name>.lock` onto `name`, then closes it.
    /// Ownership (part K0's contract): when it throws it has neither closed the lock's descriptor nor removed
    /// `<name>.lock`; the caller owns both and calls `abandonLock` exactly once. When it returns, the descriptor is
    /// closed and `<name>.lock` is `name`; the caller never touches the descriptor again.
    static func commitLock(named name: String, in directory: Int32, lockDescriptor: Int32, contents: Data) throws {
        try DescriptorCalls.checkComponent(name)
        #if os(Windows)
        try DescriptorHandles.shared.commitLock(
            named: name, in: directory, lockDescriptor: lockDescriptor, contents: contents)
        #else
        // The lock takes the permission bits of the regular file it replaces, set on its descriptor before the rename (as
        // `replaceFile` does), so a written-back index keeps the mode git gave it (`core.sharedRepository`: 0664, not the
        // lock's 0644; integration round 4a, N4). With no file before, the creation mode stays.
        var existing = stat()
        if fstatat(directory, name, &existing, AT_SYMLINK_NOFOLLOW) == 0, (existing.st_mode & S_IFMT) == S_IFREG {
            _ = fchmod(lockDescriptor, existing.st_mode & 0o777)
        }
        try DescriptorCalls.writeAll(lockDescriptor, contents)
        guard fsync(lockDescriptor) == 0 else { throw SessionFileOpen.Failure(code: errno) }
        guard renameat(directory, name + ".lock", directory, name) == 0 else {
            throw SessionFileOpen.Failure(code: errno)
        }
        DescriptorCalls.closeQuietly(lockDescriptor)
        #endif
    }

    /// Removes `<name>.lock` and closes it.
    /// Ownership: it removes `<name>.lock` (one already gone, after a failure past the rename, is no error) and closes
    /// `lockDescriptor`, always; the caller touches neither again.
    static func abandonLock(named name: String, in directory: Int32, lockDescriptor: Int32) {
        guard (try? DescriptorCalls.checkComponent(name)) != nil else {
            close(lockDescriptor)
            return
        }
        #if os(Windows)
        DescriptorHandles.shared.abandonLock(named: name, in: directory, lockDescriptor: lockDescriptor)
        #else
        _ = unlinkat(directory, name + ".lock", 0)
        DescriptorCalls.closeQuietly(lockDescriptor)
        #endif
    }

    /// Removes the entry `name` and, when it is a directory, everything below it, with `unlinkat` relative to descriptors
    /// opened `O_NOFOLLOW`; a link is removed as an entry, never followed.
    /// A missing entry is not an error.
    /// Round 6h (review X, X6g-1; H3-D163): no depth bound, and at most 18 descriptors held whatever the depth (folders
    /// deeper than 16 levels are moved up into the top and removed by a later pass); it goes on past an entry it cannot
    /// remove and throws the FIRST failure once everything was attempted (`EXDEV` when only something on another device
    /// was kept).
    static func removeTree(named name: String, in directory: Int32) throws {
        try DescriptorCalls.checkComponent(name)
        #if os(Windows)
        try DescriptorHandles.shared.removeTree(named: name, in: directory)
        #else
        try DescriptorCalls.removeTree(Array(name.utf8CString), in: directory, depth: 0)
        #endif
    }

    /// Closes `descriptor`.
    static func close(_ descriptor: Int32) {
        #if os(Windows)
        DescriptorHandles.shared.close(descriptor)
        #else
        DescriptorCalls.closeQuietly(descriptor)
        #endif
    }
}

/// Section 3.12.4: the worktree administration the app does itself instead of host git.
enum HostGitWorktreeAdmin {
    /// Removes the admin directory under `<C>/worktrees` whose `gitdir` names `<path>/.git`, only when `path` no longer
    /// exists, and its `S`. True when one was removed (LOG18 `pruned=`).
    static func prune(location: HostGitLocation, path: String, dataRoot: URL) throws -> Bool {
        // git's own condition, as the plan states it: the worktree's folder is gone. An existing entry (even a link or a
        // file) keeps every admin directory.
        guard !AdminPaths.entryExists(path) else { return false }
        if let refusal = HostGitLocationResolver.checkCommonDirectoryChildren(location.commonDirectory) {
            throw refusal
        }
        // Round 6d (item 12): a path that cannot be made lexical by bytes matches no admin directory.
        guard let missing = AdminPaths.canonicalMissing(path) else { return false }
        let common = try HostGitDescriptorFiles.openDirectory(location.commonDirectory, expected: nil)
        defer { HostGitDescriptorFiles.close(common) }
        let worktrees: Int32
        do {
            worktrees = try HostGitDescriptorFiles.openDirectory(named: "worktrees", in: common)
        } catch let failure as SessionFileOpen.Failure where failure.isMissing {
            return false
        }
        defer { HostGitDescriptorFiles.close(worktrees) }
        // git wrote the worktree's real path; the folder is gone, so its deepest existing ancestor is resolved instead
        // (`/var` and `/private/var` on macOS). The result is only compared, never written to.
        let backLink = missing + "/.git"
        var removed = false
        for name in try AdminListing.names(in: worktrees) {
            // Byte for byte (round 6d): `==` would take the other normal form of another folder as the same back-link.
            guard let gitdir = AdminListing.gitdirTarget(ofAdmin: name, in: worktrees),
                  HostPathBytes.same(
                      AdminPaths.resolve(gitdir, against: location.commonDirectory + "/worktrees/" + name), backLink)
            else { continue }
            try HostGitDescriptorFiles.removeTree(named: name, in: worktrees)
            try HostGitProfile.removeProfile(
                commonDirectory: location.commonDirectory, adminDirectoryName: name, dataRoot: dataRoot)
            removed = true
        }
        return removed
    }

    /// Removes `<C>/worktrees/<name>` and its `S`; `name` must be one path component. The entry opened under `name` is
    /// matched by identity in the `<C>/worktrees` listing, and the listed name is what is removed and whose `S` goes, so a
    /// spelling that differs in case removes the right `S`.
    static func removeAdminDirectory(location: HostGitLocation, named name: String, dataRoot: URL) throws {
        try DescriptorCalls.checkComponent(name)
        if let refusal = HostGitLocationResolver.checkCommonDirectoryChildren(location.commonDirectory) {
            throw refusal
        }
        let common = try HostGitDescriptorFiles.openDirectory(location.commonDirectory, expected: nil)
        defer { HostGitDescriptorFiles.close(common) }
        let worktrees: Int32
        do {
            worktrees = try HostGitDescriptorFiles.openDirectory(named: "worktrees", in: common)
        } catch let failure as SessionFileOpen.Failure where failure.isMissing {
            return
        }
        defer { HostGitDescriptorFiles.close(worktrees) }
        // The entry `name` reaches (on a case-insensitive disk, `Foo` reaches `foo`), by `lstat` relative to the
        // descriptor; a missing one has nothing to remove.
        guard let wanted = try AdminListing.identity(of: name, in: worktrees) else { return }
        var listed: String?
        for candidate in try AdminListing.names(in: worktrees)
        where (try? AdminListing.identity(of: candidate, in: worktrees)) == .some(wanted) {
            listed = candidate
            break
        }
        guard let listed else { throw SessionFileOpen.Failure(code: ENOENT) }
        try HostGitDescriptorFiles.removeTree(named: listed, in: worktrees)
        try HostGitProfile.removeProfile(
            commonDirectory: location.commonDirectory, adminDirectoryName: listed, dataRoot: dataRoot)
    }

    /// Safe-move's repair of one recorded worktree: writes `<worktreePath>/.git` and its admin directory's `gitdir`.
    /// The admin directory is the entry of `<C>/worktrees` whose `gitdir` already names `<worktreePath>/.git`, else the
    /// one whose name is the last component of the moved worktree's own pointer (as `git worktree repair` finds it); the
    /// name is only ever looked up in the `<C>/worktrees` listing, never used as a path. Nothing is written anywhere but
    /// `<worktreePath>/.git` and `<C>/worktrees/<name>/gitdir`, both by descriptor.
    ///
    /// Round 6g (review RD, RD6f-2; H3-D137 revised): the worktree's folder is opened and HELD by a walk from `/` that
    /// follows no link at any component (`HostGitHeldDirectory.open(walking:)`), after `linkFreePath` with `trust` (links
    /// above every root replaced by their targets; a link below a root refuses, `pointerMismatch`; the caller's pending
    /// scope makes the moved tree a root). Before, only the last component was opened `O_NOFOLLOW`, so a folder above it
    /// swapped for a link after the walk was followed. `.git` is written by `replaceFile` (a rename onto the name: the last
    /// component is never followed) into that held folder, and `gitdir` inside `<C>/worktrees/<listed name>`. The caller
    /// (`ProjectRelocator.repairGit`) passes only paths a session records, whose folder opened link-free and that git lists
    /// (`ProjectRelocator.recordedAndListed`), rewritten into the moved tree: nothing is written outside the moved tree or
    /// a recorded custom base.
    static func repair(location: HostGitLocation, worktreePath: String, trust: HostGitTrustSnapshot) throws {
        guard let walked = HostGitLocationResolver.linkFreePath(worktreePath, trust: trust) else {
            throw HostGitLocationRefusal.pointerMismatch
        }
        if let refusal = HostGitLocationResolver.checkCommonDirectoryChildren(location.commonDirectory) {
            throw refusal
        }
        #if os(Windows)
        guard let walkedIdentity = HostGitLocationIdentity.workTreeIdentity(walked) else {
            throw SessionFileOpen.Failure(code: ENOENT)
        }
        let tree = try HostGitDescriptorFiles.openDirectory(walked, expected: walkedIdentity)
        defer { HostGitDescriptorFiles.close(tree) }
        #else
        // Held for the whole repair: the object owns the descriptor and closes it when released (after the last write).
        let held = try HostGitHeldDirectory.open(walking: walked)
        defer { withExtendedLifetime(held) {} }
        let tree = held.descriptor
        #endif
        let common = try HostGitDescriptorFiles.openDirectory(location.commonDirectory, expected: nil)
        defer { HostGitDescriptorFiles.close(common) }
        let worktrees = try HostGitDescriptorFiles.openDirectory(named: "worktrees", in: common)
        defer { HostGitDescriptorFiles.close(worktrees) }

        let backLink = walked + "/.git"
        let names = try AdminListing.names(in: worktrees)
        // Byte for byte (round 6d): the back-link compared with `HostPathBytes.same`, never `==`.
        var chosen = names.first { name in
            guard let gitdir = AdminListing.gitdirTarget(ofAdmin: name, in: worktrees) else { return false }
            return HostPathBytes.same(
                AdminPaths.resolve(gitdir, against: location.commonDirectory + "/worktrees/" + name), backLink)
        }
        // Round 6d (item 11, review 10 S2-8): the pointer's last component cut at the byte 0x2F, and the name used is the
        // one AS LISTED in `<C>/worktrees` whose bytes equal it, never the pointer's own spelling (with `==`, a pointer in
        // the other Unicode normal form matched a listed name and was then opened in its own spelling: another entry, or
        // none, on a volume that keeps both forms).
        if chosen == nil,
           let pointer = try? HostGitDescriptorFiles.readRegularFile(
               named: ".git", in: tree, limit: HostGitLocationResolver.pointerReadLimit),
           let target = AdminPaths.pointerTarget(pointer)
        {
            let last = HostPathBytes.lastComponent(target)
            chosen = names.first { HostPathBytes.same($0, last) }
        }
        guard let name = chosen else { throw SessionFileOpen.Failure(code: ENOENT) }
        let admin = try HostGitDescriptorFiles.openDirectory(named: name, in: worktrees)
        defer { HostGitDescriptorFiles.close(admin) }
        try HostGitDescriptorFiles.replaceFile(
            named: ".git", in: tree,
            contents: Data("gitdir: \(location.commonDirectory)/worktrees/\(name)\n".utf8))
        try HostGitDescriptorFiles.replaceFile(named: "gitdir", in: admin, contents: Data("\(backLink)\n".utf8))
    }
}

// MARK: - Private helpers

/// Lexical path arithmetic for the worktree administration, every cut and comparison by bytes (round 6d, item 12:
/// `HostPathBytes`; review 10 S2-2: the old normaliser cut at grapheme clusters and clamped `..` at `/`).
private enum AdminPaths {
    /// `HostPathBytes.lexical` of an absolute path; nil for a relative one, one whose `..` climbs above `/`, or a NUL.
    static func lexical(_ path: String) -> String? {
        guard path.utf8.first == HostPathBytes.slash else { return nil }
        return HostPathBytes.lexical(path)
    }

    /// `path` made absolute against `base` when it is relative (git 2.48's relative `gitdir`), standardised; nil as
    /// `lexical` (it then matches nothing).
    static func resolve(_ path: String, against base: String) -> String? {
        path.utf8.first == HostPathBytes.slash ? lexical(path) : lexical(base + "/" + path)
    }

    /// The path of a `gitdir: <path>` pointer, without its line end (one `\n`, then one `\r`, as bytes), as git reads
    /// it; nil for anything else, for content that is not valid UTF-8, or for a NUL, a newline or nothing after the prefix.
    static func pointerTarget(_ content: Data) -> String? {
        var bytes = [UInt8](content)
        let prefix = Array("gitdir: ".utf8)
        guard bytes.starts(with: prefix) else { return nil }
        if bytes.last == 0x0A { bytes.removeLast() }
        if bytes.last == 0x0D { bytes.removeLast() }
        let target = Array(bytes[prefix.count...])
        guard !target.isEmpty, !target.contains(0x0A), !target.contains(0) else { return nil }
        return HostPathBytes.validUTF8(target)
    }

    /// `path` standardised, with its deepest existing ancestor replaced by that ancestor's `realpath`; nil when `path` is
    /// refused by `lexical`. Components cut at bytes; a `realpath` answer that is not valid UTF-8 counts as not resolved.
    static func canonicalMissing(_ path: String) -> String? {
        guard var components = lexical(path).flatMap(HostPathBytes.lexicalComponents) else { return nil }
        var tail: [String] = []
        while !components.isEmpty {
            let head = "/" + components.joined(separator: "/")
            #if os(Windows)
            let resolved: String? = FileManager.default.fileExists(atPath: head)
                ? URL(fileURLWithPath: head).resolvingSymlinksInPath().path : nil
            #else
            var resolved: String?
            if let pointer = realpath(head, nil) {
                resolved = HostPathBytes.validUTF8(UnsafeBufferPointer(start: pointer, count: strlen(pointer)).map {
                    UInt8(bitPattern: $0)
                })
                free(pointer)
            }
            #endif
            if let resolved {
                return lexical(([resolved] + tail.reversed()).joined(separator: "/"))
            }
            tail.append(components.removeLast())
        }
        return lexical("/" + tail.reversed().joined(separator: "/"))
    }

    /// `lstat`: any entry, a dangling link included.
    static func entryExists(_ path: String) -> Bool {
        #if os(Windows)
        return (try? FileManager.default.attributesOfItem(atPath: path)) != nil
        #else
        var info = stat()
        return lstat(path, &info) == 0
        #endif
    }
}

/// Listings and reads relative to a descriptor of `<C>/worktrees`.
private enum AdminListing {
    static func names(in directory: Int32) throws -> [String] {
        #if os(Windows)
        return try DescriptorHandles.shared.names(in: directory)
        #else
        // A name that is not UTF-8 is left out: no caller can name it, and nothing is removed under a lossy spelling.
        // Round 6h (Z6g-17): skipped, never thrown, and counted in one log line (no name).
        let listed = try DescriptorCalls.entries(of: directory)
        let names = listed.compactMap { name in
            HostPathBytes.validUTF8(name.dropLast().map { UInt8(bitPattern: $0) })
        }
        if names.count < listed.count {
            HostGitNotices.log(
                "hostgit.worktree.admin skipped=\(listed.count - names.count) reason=not-utf8",
                dedupeKey: "worktree-admin-not-utf8")
        }
        return names
        #endif
    }

    /// `lstat` of `name` relative to `directory`; nil when missing.
    static func identity(of name: String, in directory: Int32) throws -> SessionFileOpen.Identity? {
        #if os(Windows)
        return DescriptorHandles.shared.identity(of: name, in: directory)
        #else
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw SessionFileOpen.Failure(code: errno)
        }
        return SessionFileOpen.Identity(info)
        #endif
    }

    /// The content of `<name>/gitdir` (an admin directory opened `O_NOFOLLOW`), without its line end; nil when it is
    /// not a real directory holding a readable regular `gitdir`.
    static func gitdirTarget(ofAdmin name: String, in worktrees: Int32) -> String? {
        guard let admin = try? HostGitDescriptorFiles.openDirectory(named: name, in: worktrees) else { return nil }
        defer { HostGitDescriptorFiles.close(admin) }
        guard let data = try? HostGitDescriptorFiles.readRegularFile(
                  named: "gitdir", in: admin, limit: HostGitLocationResolver.pointerReadLimit)
        else { return nil }
        // By bytes (round 6d): `"\r\n"` is ONE `Character`, so `hasSuffix("\n")` missed a CRLF line end; and content that
        // is not valid UTF-8 is never decoded with a replacement character.
        var bytes = [UInt8](data)
        if bytes.last == 0x0A { bytes.removeLast() }
        if bytes.last == 0x0D { bytes.removeLast() }
        guard !bytes.isEmpty, !bytes.contains(0x0A), !bytes.contains(0) else { return nil }
        return HostPathBytes.validUTF8(bytes)
    }
}

/// The POSIX calls behind `HostGitDescriptorFiles`.
private enum DescriptorCalls {
    /// One path component: not empty, `.` or `..`, and without `/` or NUL, all by bytes (round 6d, item 12; review 10
    /// S2-1: `String.contains("/")` answers false for `l/\u{301}x`, whose slash the kernel sees, so `openat` followed a
    /// link `l`; `HostPathBytes.isComponent` cuts at 0x2F).
    static func checkComponent(_ name: String) throws {
        guard HostPathBytes.isComponent(name) else {
            throw SessionFileOpen.Failure(code: EINVAL)
        }
    }

    #if !os(Windows)
    /// Runs `call` until it does not fail with `EINTR`; a negative result throws its `errno`.
    static func retrying(_ call: () -> Int32) throws -> Int32 {
        var result: Int32
        repeat {
            result = call()
        } while result < 0 && errno == EINTR
        guard result >= 0 else { throw SessionFileOpen.Failure(code: errno) }
        return result
    }

    /// The platform's `close`, called qualified: `HostGitDescriptorFiles.close` would otherwise call itself.
    static func closeQuietly(_ descriptor: Int32) {
        #if canImport(Darwin)
        _ = Darwin.close(descriptor)
        #elseif canImport(Glibc)
        _ = Glibc.close(descriptor)
        #elseif canImport(Musl)
        _ = Musl.close(descriptor)
        #endif
    }

    static func writeAll(_ descriptor: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard var cursor = buffer.baseAddress else { return }
            var remaining = buffer.count
            while remaining > 0 {
                let written = write(descriptor, cursor, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw SessionFileOpen.Failure(code: errno)
                }
                cursor += written
                remaining -= written
            }
        }
    }

    /// The names in the directory open at `descriptor` (`.` and `..` left out), as NUL-terminated bytes. The listing
    /// reads a duplicate of the descriptor, rewound first, so the caller's descriptor stays usable.
    static func entries(of descriptor: Int32) throws -> [[CChar]] {
        let copy = dup(descriptor)
        guard copy >= 0 else { throw SessionFileOpen.Failure(code: errno) }
        guard let stream = fdopendir(copy) else {
            let code = errno
            closeQuietly(copy)
            throw SessionFileOpen.Failure(code: code)
        }
        defer { _ = closedir(stream) }
        rewinddir(stream)
        var names: [[CChar]] = []
        while let entry = readdir(stream) {
            var raw = entry.pointee.d_name
            let name: [CChar] = withUnsafeBytes(of: &raw) { bytes in
                var result: [CChar] = []
                for byte in bytes {
                    if byte == 0 { break }
                    result.append(CChar(bitPattern: byte))
                }
                return result
            }
            if name == [46] || name == [46, 46] { continue }   // "." and ".."
            names.append(name + [0])
            #if DEBUG
            HostGitDescriptorFiles.testEntriesRead?.note(1)   // round 6i (X6h-2): tests count the names read
            #endif
        }
        return names
    }

    /// Round 6h (review X, X6g-1; H3-D163): at most this many folder descriptors BELOW a removal's top are open at once
    /// (one per level being walked). A folder met deeper than that is not opened: it is moved up into the top
    /// (`moveUp`) and walked from there by a later pass of the top (`emptyTop`). With the top's own descriptor and the
    /// listing's short-lived duplicate, a removal holds at most 18 descriptors, whatever the tree's depth. (Round 6g's
    /// `maxDepth = 256` refused deeper trees with `ELOOP` and held one descriptor per level.)
    private static let maxHeld = 16

    /// Round 6h (X6g-1; the package's S8-6): the most listings of the top one removal makes. The top is listed again only
    /// after a pass that moved a folder up (each move-up leaves strictly less depth behind), so an honest tree ends in
    /// about depth / 16 passes; past this bound the walk ends with its first failure, or `EBUSY`. Round 6i (X6h-2): a pass
    /// after the first no longer lists the top: it handles only the folders the pass before moved up.
    private static let maxPasses = 10_000

    /// Round 6h (X6g-1): what one removal shares below its top: the top's descriptor (where folders are moved up to), its
    /// device, and how many folders were moved up so far (the top's pass loop lists again only after a move).
    final class RemovalWalk {
        let top: Int32
        let device: dev_t
        var moves = 0
        /// Round 6i (review X, X6h-2): the names `moveUp` gave the folders it moved into the top since the last pass
        /// began (`.nucleic-rm-<UUID>`, NUL-terminated): the only entries the next pass handles.
        var moved: [[CChar]] = []

        init(top: Int32, device: dev_t) {
            self.top = top
            self.device = device
        }
    }

    /// `name` is NUL-terminated (an entry name as listed, which may not be UTF-8).
    /// Round 6g (review RA, RA6f-2; H3-D147): an entry on another device than the top's (a mount point: another volume
    /// mounted inside the tree) is neither entered nor unlinked: it is kept, the walk goes on with the other entries, and
    /// the answer is true ("something was kept"). Every folder up to the top then stays (not empty); at the top the call
    /// ends with `EXDEV`.
    /// Round 6h (review X, X6g-1; H3-D163): `walk` nil: `name` IS the top (its own `fstatat` gives the device; its content
    /// is emptied by `emptyTop`); given: `name` is an entry `depth` levels below the walk's top. No depth limit: a folder
    /// deeper than `maxHeld` is moved up into the top instead of opened. A failure below goes on with the other entries
    /// and is thrown, the first one, once everything was attempted (`removeContents`, `emptyTop`). A failure of this entry
    /// itself throws.
    /// Returns whether something below was kept for being on another device (always false for the top: it throws).
    @discardableResult
    static func removeTree(_ name: [CChar], in directory: Int32, depth: Int, walk: RemovalWalk? = nil) throws -> Bool {
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return false }
            throw SessionFileOpen.Failure(code: errno)
        }
        if let walk, isOnAnotherDevice(name, info: info, top: walk.device) { return true }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            // A file, a FIFO or a link: the entry itself goes, never what a link names.
            guard unlinkat(directory, name, 0) == 0 || errno == ENOENT else { throw SessionFileOpen.Failure(code: errno) }
            return false
        }
        if let walk, depth > maxHeld {
            // Round 6h (X6g-1): not opened. Moved, by its name in the held parent, into the held top; a later pass of the
            // top walks it like any entry (re-`fstatat`, `O_NOFOLLOW`, identity compared). A link swapped in meanwhile is
            // moved as itself and later unlinked as an entry; nothing on another device is moved (checked above).
            walk.moved.append(try moveUp(name, in: directory, to: walk.top))
            walk.moves += 1
            return false
        }
        // A directory swapped for a link since the `fstatat` fails to open here (`O_NOFOLLOW`) and is not followed.
        // Round 6i (review X, X6h-5): `O_NONBLOCK` too, as every other no-follow open of the walks (a FIFO swapped in
        // fails `ENOTDIR` at once either way: fact F16; consistency).
        let child = try retrying {
            openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        noteHeld(1)
        let kept: Bool
        do {
            guard SessionFileOpen.identity(ofDescriptor: child) == SessionFileOpen.Identity(info) else {
                throw SessionFileOpen.Failure(code: ESTALE)
            }
            if let walk {
                kept = try removeContents(of: child, depth: depth + 1, walk: walk)
            } else {
                kept = try emptyTop(child, device: info.st_dev)
            }
        } catch {
            closeQuietly(child)
            noteHeld(-1)
            throw error
        }
        closeQuietly(child)
        noteHeld(-1)
        guard unlinkat(directory, name, AT_REMOVEDIR) == 0 else {
            let code = errno
            if code == ENOENT { return kept }
            if kept, code == ENOTEMPTY || code == EEXIST {
                if walk == nil { throw SessionFileOpen.Failure(code: EXDEV) }
                return true
            }
            throw SessionFileOpen.Failure(code: code)
        }
        return kept
    }

    /// Round 6g (review RA, RA6f-2; H3-D147): removes every entry of the folder open at `descriptor` (the caller's; it
    /// stays open), by descriptor only: each entry as `removeTree(_:in:depth:walk:)` does below a top (re-`fstatat`,
    /// `O_NOFOLLOW` open, identity compared, a link removed as an entry, never followed, nothing on another device entered
    /// or unlinked). The folder itself stays. Returns whether something was kept for being on another device.
    /// Round 6h (X6g-1): one pass; an entry that cannot be removed does not stop the others: the FIRST failure is thrown
    /// once every entry was attempted (so the folder itself then stays and its parent records the failure).
    static func removeContents(of descriptor: Int32, depth: Int, walk: RemovalWalk) throws -> Bool {
        var kept = false
        var first: Error?
        for entry in try entries(of: descriptor) {
            do {
                if try removeTree(entry, in: descriptor, depth: depth, walk: walk) { kept = true }
            } catch {
                if first == nil { first = error }
            }
        }
        if let first { throw first }
        return kept
    }

    /// Round 6h (review X, X6g-1; H3-D163; the package's S8-6): empties the top folder open at `top` (the caller's; it
    /// stays open) on `device`. Lists it and removes each entry (`removeTree(_:in:depth:walk:)`, depth 1); an entry that
    /// fails, or is kept for being on another device, is not attempted again in this call. The top is listed again only
    /// when the pass moved a folder up into it (names other writers make meanwhile are not chased), at most `maxPasses`
    /// times (then the first failure, or `EBUSY`). Throws the FIRST failure once everything was attempted; otherwise
    /// returns whether something was kept for being on another device (the caller's final `rmdir` then gives `EXDEV`).
    /// A folder moved up that a later failure leaves behind stays in the top as `.nucleic-rm-<UUID>`: every top the app
    /// removes is removed as a whole, so it is part of what that failed removal leaves (reported by the caller as such),
    /// and the next removal of the same top takes it like any other entry.
    ///
    /// Round 6i (review X, X6h-2): the top is LISTED ONCE. The first pass handles every listed entry; each later pass
    /// handles only the folders the previous pass moved up (their fresh names, `RemovalWalk.moved`), never a listing of
    /// the top again. Round 6h re-listed the whole top on every pass and skipped what was settled, so N failed entries
    /// cost N reads per pass. Each name is attempted once (a moved name is new, a listed one is unique). The loop ends
    /// when a pass moved nothing; the bound `maxPasses` (DEBUG: `testMaxPasses`) stays (then the first failure, or
    /// `EBUSY`). A name another writer makes in the top meanwhile is never chased (the caller's final `rmdir` then fails,
    /// as before).
    static func emptyTop(_ top: Int32, device: dev_t) throws -> Bool {
        let walk = RemovalWalk(top: top, device: device)
        var first: Error?
        var kept = false
        var passes = 0
        #if DEBUG
        let bound = HostGitDescriptorFiles.testMaxPasses ?? maxPasses
        #else
        let bound = maxPasses
        #endif
        var pending = try entries(of: top)
        while !pending.isEmpty {
            passes += 1
            guard passes <= bound else { throw first ?? SessionFileOpen.Failure(code: EBUSY) }
            #if DEBUG
            HostGitDescriptorFiles.testPasses?.note(1)
            #endif
            walk.moved = []
            for entry in pending {
                do {
                    if try removeTree(entry, in: top, depth: 1, walk: walk) { kept = true }
                } catch {
                    if first == nil { first = error }
                }
            }
            pending = walk.moved
        }
        if let first { throw first }
        return kept
    }

    /// Round 6h (X6g-1): moves the directory entry `name` (NUL-terminated, as listed) of the folder open at `directory` into
    /// the top folder open at `top` under a fresh name `.nucleic-rm-<UUID>`, never replacing an entry there (`EEXIST`: a
    /// new name, at most three tries). Throws the errno. Round 6i (X6h-2): returns the fresh name (NUL-terminated).
    @discardableResult
    static func moveUp(_ name: [CChar], in directory: Int32, to top: Int32) throws -> [CChar] {
        var code: Int32 = EEXIST
        var fresh: [CChar] = []
        for _ in 0..<3 where code == EEXIST {
            fresh = Array((".nucleic-rm-" + UUID().uuidString).utf8CString)
            code = renameExclusive(name, in: directory, to: fresh, in: top)
        }
        guard code == 0 else { throw SessionFileOpen.Failure(code: code) }
        return fresh
    }

    /// Round 6h (X6g-1): the exclusive rename of `HostGitDescriptorFiles.renameExclusive(named:in:to:in:)` for
    /// NUL-terminated names as a listing gives them (not always UTF-8). 0, or the errno.
    /// - Darwin: `renameatx_np(… RENAME_EXCL)`; where the file system does not implement it (`ENOTSUP`, `EINVAL`: the
    ///   package's S8-4, e.g. SMB, NFS, exFAT, msdos volumes) the portable form below. The move-up's target is a fresh
    ///   random name, so the non-atomic check cannot meet an entry an agent placed there knowingly.
    /// - Elsewhere: `fstatat(… AT_SYMLINK_NOFOLLOW)` must answer `ENOENT`, then `renameat`.
    static func renameExclusive(_ from: [CChar], in fromDirectory: Int32, to name: [CChar], in toDirectory: Int32) -> Int32 {
        #if canImport(Darwin)
        // `RENAME_EXCL` (0x00000004), spelled as its value as in `HostGitDescriptorFiles.renameExclusive`.
        let exclusive: UInt32 = 0x0000_0004
        if renameatx_np(fromDirectory, from, toDirectory, name, exclusive) == 0 { return 0 }
        let refused = errno
        guard refused == ENOTSUP || refused == EINVAL else { return refused }
        #endif
        var info = stat()
        if fstatat(toDirectory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return EEXIST }
        let missing = errno
        guard missing == ENOENT else { return missing }
        return renameat(fromDirectory, from, toDirectory, name) == 0 ? 0 : errno
    }

    /// Round 6h (X6g-1): DEBUG, the held-levels counter of a test (`HostGitDescriptorFiles.testHeldPeak`); nothing in a
    /// release build.
    private static func noteHeld(_ change: Int) {
        #if DEBUG
        HostGitDescriptorFiles.testHeldPeak?.note(change)
        #endif
    }

    /// Round 6g (RA6f-2): whether the entry `name` (NUL-terminated) with `info` lies on another device than the top's.
    /// DEBUG: `HostGitDescriptorFiles.testDeviceOverride` answering true marks it so as well.
    private static func isOnAnotherDevice(_ name: [CChar], info: stat, top: dev_t) -> Bool {
        if info.st_dev != top { return true }
        #if DEBUG
        if let override = HostGitDescriptorFiles.testDeviceOverride {
            let bytes = name.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
            return override(String(decoding: bytes, as: UTF8.self))
        }
        #endif
        return false
    }
    #endif
}

#if os(Windows)
/// Windows (read, not compiled; H3-D115): app-side handles that name paths, and Foundation calls by path. Today's
/// behaviour there, none of the descriptor protection.
private final class DescriptorHandles: @unchecked Sendable {
    static let shared = DescriptorHandles()

    private let lock = NSLock()
    private var paths: [Int32: String] = [:]
    private var next: Int32 = 3

    private func register(_ path: String) -> Int32 {
        lock.withLock {
            let handle = next
            next += 1
            paths[handle] = path
            return handle
        }
    }

    private func path(of handle: Int32) throws -> String {
        guard let path = lock.withLock({ paths[handle] }) else { throw SessionFileOpen.Failure(code: EBADF) }
        return path
    }

    private func join(_ handle: Int32, _ name: String) throws -> String {
        URL(fileURLWithPath: try path(of: handle)).appendingPathComponent(name).path
    }

    private func isDirectory(_ path: String) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        return (attributes?[.type] as? FileAttributeType) == .typeDirectory
    }

    func identity(ofPath path: String) -> SessionFileOpen.Identity? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let device = (attributes[.systemNumber] as? NSNumber)?.uint64Value,
              let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        else { return nil }
        return SessionFileOpen.Identity(device: device, inode: inode)
    }

    func openDirectory(_ path: String, expected: SessionFileOpen.Identity?) throws -> Int32 {
        guard FileManager.default.fileExists(atPath: path) else { throw SessionFileOpen.Failure(code: ENOENT) }
        guard isDirectory(path) else { throw SessionFileOpen.Failure(code: ENOTDIR) }
        if let expected, identity(ofPath: path) != expected { throw SessionFileOpen.Failure(code: ESTALE) }
        return register(path)
    }

    func openDirectory(named name: String, in directory: Int32) throws -> Int32 {
        try openDirectory(try join(directory, name), expected: nil)
    }

    func openOrCreateDirectory(named name: String, in directory: Int32) throws -> Int32 {
        let path = try join(directory, name)
        if !FileManager.default.fileExists(atPath: path) {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
        }
        return try openDirectory(path, expected: nil)
    }

    func readRegularFile(named name: String, in directory: Int32, limit: Int) throws -> Data {
        try SessionFileOpen.readRegularFile(try join(directory, name), limit: limit)
    }

    func replaceFile(named name: String, in directory: Int32, contents: Data) throws {
        try contents.write(to: URL(fileURLWithPath: try join(directory, name)), options: .atomic)
    }

    func createLock(named lockName: String, in directory: Int32) throws -> Int32 {
        let path = try join(directory, lockName)
        guard FileManager.default.createFile(atPath: path, contents: nil),
              !lock.withLock({ paths.values.contains(path) })
        else { throw SessionFileOpen.Failure(code: EEXIST) }
        return register(path)
    }

    func commitLock(named name: String, in directory: Int32, lockDescriptor: Int32, contents: Data) throws {
        let lockPath = try path(of: lockDescriptor)
        try contents.write(to: URL(fileURLWithPath: lockPath))
        try SessionFileOpen.replaceEntry(from: lockPath, to: try join(directory, name))
        close(lockDescriptor)
    }

    func abandonLock(named name: String, in directory: Int32, lockDescriptor: Int32) {
        if let lockPath = try? path(of: lockDescriptor) { try? FileManager.default.removeItem(atPath: lockPath) }
        close(lockDescriptor)
    }

    func removeTree(named name: String, in directory: Int32) throws {
        let path = try join(directory, name)
        guard (try? FileManager.default.attributesOfItem(atPath: path)) != nil else { return }
        try FileManager.default.removeItem(atPath: path)
    }

    func names(in directory: Int32) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: try path(of: directory))
    }

    func identity(of name: String, in directory: Int32) -> SessionFileOpen.Identity? {
        guard let path = try? join(directory, name) else { return nil }
        return identity(ofPath: path)
    }

    func close(_ handle: Int32) {
        lock.withLock { _ = paths.removeValue(forKey: handle) }
    }
}
#endif

// MARK: - Round 6e: helpers for git's working directory by held descriptor

#if !os(Windows)
extension HostGitDescriptorFiles {
    /// Round 6e: opens the folder `path` by a walk from `/`, one component at a time with
    /// `openat(… O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)`, so a link at ANY component fails the walk (`ELOOP` or `ENOTDIR`).
    /// `path` must be absolute and already lexical by bytes (`HostPathBytes.lexical`). It must also be link-free: the
    /// caller passes what `HostGitLocationResolver.linkFreePath` answered, which has replaced the links above an
    /// agent-writable root (the user's own) and refused one below it.
    /// - `creatingMode` nil: a missing component throws `ENOENT`.
    /// - `creatingMode` given: a missing component is made with `mkdirat(<the walk's descriptor>, name, mode)`, never by
    ///   path, and then opened the same way. A link planted at that name meanwhile makes the open fail; nothing is followed.
    /// Returns the descriptor of the last folder and the identity (device, inode) of every folder from `/` down.
    /// Ownership: on success the caller owns the descriptor; on a throw nothing is left open. Folders made before a
    /// failure stay.
    static func openWalking(
        _ path: String, creatingMode: Int?
    ) throws -> (descriptor: Int32, chain: [SessionFileOpen.Identity]) {
        guard path.utf8.first == HostPathBytes.slash, let parts = HostPathBytes.lexicalComponents(path),
              HostPathBytes.same(HostPathBytes.lexical(path), path)
        else { throw SessionFileOpen.Failure(code: EINVAL) }
        var current = try openDirectory("/", expected: nil)
        guard let root = SessionFileOpen.identity(ofDescriptor: current) else {
            DescriptorCalls.closeQuietly(current)
            throw SessionFileOpen.Failure(code: EIO)
        }
        var chain = [root]
        for part in parts {
            let next: Int32
            do {
                try DescriptorCalls.checkComponent(part)
                do {
                    next = try openDirectory(named: part, in: current)
                } catch let failure as SessionFileOpen.Failure where failure.code == ENOENT && creatingMode != nil {
                    let mode = mode_t(truncatingIfNeeded: creatingMode ?? 0o755)
                    if mkdirat(current, part, mode) != 0, errno != EEXIST { throw SessionFileOpen.Failure(code: errno) }
                    next = try openDirectory(named: part, in: current)
                }
            } catch {
                DescriptorCalls.closeQuietly(current)
                throw error
            }
            DescriptorCalls.closeQuietly(current)
            current = next
            guard let identity = SessionFileOpen.identity(ofDescriptor: current) else {
                DescriptorCalls.closeQuietly(current)
                throw SessionFileOpen.Failure(code: EIO)
            }
            chain.append(identity)
        }
        return (current, chain)
    }

    /// Round 6e: makes the NEW folder `name` in `directory` with `mkdirat(directory, name, mode)` and opens it with
    /// `O_NOFOLLOW`. An existing entry of any kind throws `EEXIST`, including a link an agent planted at `name`, so
    /// nothing is created through a link. A clone's destination and a new worktree's folder are made this way, and git is
    /// then given `.` with the working directory at the returned descriptor.
    /// Ownership: on success the caller owns the descriptor. When the open fails after the `mkdirat`, the folder is removed
    /// again (`unlinkat … AT_REMOVEDIR`, an empty folder only) and nothing is left open.
    static func makeDirectory(
        named name: String, in directory: Int32, mode: Int
    ) throws -> (descriptor: Int32, identity: SessionFileOpen.Identity) {
        try DescriptorCalls.checkComponent(name)
        guard mkdirat(directory, name, mode_t(truncatingIfNeeded: mode)) == 0 else {
            throw SessionFileOpen.Failure(code: errno)
        }
        let descriptor: Int32
        do {
            descriptor = try openDirectory(named: name, in: directory)
        } catch {
            _ = unlinkat(directory, name, AT_REMOVEDIR)
            throw error
        }
        guard let identity = SessionFileOpen.identity(ofDescriptor: descriptor) else {
            DescriptorCalls.closeQuietly(descriptor)
            throw SessionFileOpen.Failure(code: EIO)
        }
        return (descriptor, identity)
    }

    /// Round 6e: whether the folder open at `directory` holds no entry (`.` and `..` aside). A listing that fails counts
    /// as not empty.
    static func isEmptyDirectory(_ directory: Int32) -> Bool {
        (try? DescriptorCalls.entries(of: directory).isEmpty) ?? false
    }

    #if DEBUG
    /// Round 6g (review RA, RA6f-2): called with the name, in `removeTree(named:in:expected:)`, right after the opened
    /// top folder passed its identity check and before anything is removed: what a test swaps here is in place when the
    /// removal runs. Release: compiled out.
    @TaskLocal static var testAfterTopCheck: (@Sendable (String) -> Void)? = nil

    /// Round 6g (RA6f-2): while set, answers for each entry below a removal's top, by its name, whether it counts as on
    /// another device (true) besides a real device difference: a test stands in for a mount point. Release: compiled out.
    @TaskLocal static var testDeviceOverride: (@Sendable (String) -> Bool)? = nil

    /// Round 6h (review X, X6g-1): while set, counts the folder descriptors a removal walk holds (its top and every level
    /// it has opened), and keeps their highest number. Release: compiled out.
    @TaskLocal static var testHeldPeak: HostGitHeldPeak? = nil

    /// Round 6i (review X, X6h-2): while set, counts every entry a removal walk reads from a listing (`note(1)` per name;
    /// `peak` is then the total). Release: compiled out.
    @TaskLocal static var testEntriesRead: HostGitHeldPeak? = nil

    /// Round 6i (review X, X-T2): while set, the most passes of a removal's top, in place of `DescriptorCalls.maxPasses`.
    @TaskLocal static var testMaxPasses: Int? = nil

    /// Round 6i (X-T2): while set, counts the passes of a removal's top (`note(1)` per pass; `peak` is the total).
    @TaskLocal static var testPasses: HostGitHeldPeak? = nil
    #endif

    /// Round 6e: removes the entry `name` of `directory` and everything below it, but only when `name` is a real directory
    /// whose identity is `expected`.
    /// Round 6g (review RA, RA6f-2; H3-D147), replacing round 6f's S5-5 note (which assumed the folder at the name was
    /// still the app's own at removal time):
    /// - The top is OPENED (`openat … O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`) and the identity of that descriptor must be
    ///   `expected`: false when `name` is missing; `ENOTDIR` for a link or anything that is not a directory; `ESTALE` for
    ///   another folder. Nothing is removed in any of these cases.
    /// - Then the CONTENT is removed from that descriptor, never by the name again: a folder swapped in at the name after
    ///   the check is not entered. Below the top every folder is re-checked against its own `fstatat` (`ESTALE`), opened
    ///   `O_NOFOLLOW`, and a link is removed as an entry, never followed.
    /// - An entry below the top on another device than the top's (a volume mounted inside the tree) is neither entered nor
    ///   unlinked; the walk goes on, and the call ends with `EXDEV` (the folders above it stay).
    /// - Last, `unlinkat(directory, name, AT_REMOVEDIR)`, which removes only an EMPTY folder: a folder swapped in at the
    ///   name meanwhile keeps its content (the call then throws, `ENOTEMPTY` or `EEXIST`).
    /// - Round 6h (review X, X6g-1; H3-D163): no depth bound, and at most 18 descriptors held whatever the depth: a folder
    ///   deeper than 16 levels below the top is moved up into the top (an exclusive rename in its held parent, to
    ///   `.nucleic-rm-<UUID>`) and removed by a later pass of the top. The walk goes on past an entry it cannot remove and
    ///   throws the FIRST failure once everything was attempted (`EXDEV` only when nothing else failed). Synchronous and
    ///   possibly long for a large tree: callers on the main actor run it in a detached task (W5's X6g-5).
    /// Callers: a staged set-up's call folder and moved clone (GitRunner), a set-up leftover (AppStore), a worktree
    /// folder (WorktreeManager), a moved project's copies (ProjectRelocator).
    static func removeTree(named name: String, in directory: Int32, expected: SessionFileOpen.Identity) throws -> Bool {
        try DescriptorCalls.checkComponent(name)
        let top: Int32
        do {
            // Round 6h (review X, X-N3): `O_NONBLOCK`, so a FIFO planted at the name answers at once (`ENOTDIR`) whatever
            // order the kernel checks the flags in; a directory is not affected by it.
            top = try DescriptorCalls.retrying {
                openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            }
        } catch let failure as SessionFileOpen.Failure {
            switch failure.code {
            case ENOENT: return false
            case ELOOP, ENOTDIR: throw SessionFileOpen.Failure(code: ENOTDIR)
            default: throw failure
            }
        }
        var info = stat()
        guard fstat(top, &info) == 0 else {
            let code = errno
            DescriptorCalls.closeQuietly(top)
            throw SessionFileOpen.Failure(code: code)
        }
        guard SessionFileOpen.Identity(info) == expected else {
            DescriptorCalls.closeQuietly(top)
            throw SessionFileOpen.Failure(code: ESTALE)
        }
        #if DEBUG
        testAfterTopCheck?(name)
        testHeldPeak?.note(1)
        defer { testHeldPeak?.note(-1) }
        #endif
        let kept: Bool
        do {
            // Round 6h (X6g-1): no depth bound, at most 18 descriptors, on past an entry it cannot remove (`emptyTop`).
            kept = try DescriptorCalls.emptyTop(top, device: info.st_dev)
        } catch {
            DescriptorCalls.closeQuietly(top)
            throw error
        }
        DescriptorCalls.closeQuietly(top)
        guard unlinkat(directory, name, AT_REMOVEDIR) == 0 else {
            let code = errno
            if code == ENOENT { return true }
            if kept, code == ENOTEMPTY || code == EEXIST { throw SessionFileOpen.Failure(code: EXDEV) }
            throw SessionFileOpen.Failure(code: code)
        }
        return true
    }

    /// Round 6g (review RA, RA6f-1; H3-D124 revised): moves the entry `from` of the folder open at `fromDirectory` onto
    /// `name` in the folder open at `toDirectory` with one plain `renameat`. For a folder moved onto an existing entry the
    /// kernel replaces only an EMPTY directory (POSIX), atomically; a non-empty folder (`ENOTEMPTY` or `EEXIST`), a file or
    /// a link at `name` (`ENOTDIR`) fails and nothing moves. A missing `name` is simply taken. Neither name is resolved
    /// through a link: both are single components (`EINVAL` otherwise) taken relative to the held descriptors. A move to
    /// another device throws `EXDEV` (the callers check the devices first). Throws `SessionFileOpen.Failure`.
    /// The staged clone's move onto its placeholder; `renameExclusive` stays for a staged `init`'s `.git`.
    static func renameReplacingEmptyDirectory(
        named from: String, in fromDirectory: Int32, to name: String, in toDirectory: Int32
    ) throws {
        try DescriptorCalls.checkComponent(from)
        try DescriptorCalls.checkComponent(name)
        guard renameat(fromDirectory, from, toDirectory, name) == 0 else { throw SessionFileOpen.Failure(code: errno) }
    }

    /// Round 6f (review RA, S1-1; H3-D124): moves the entry `from` of the folder open at `fromDirectory` to the NEW name
    /// `name` of the folder open at `toDirectory`, never replacing an entry already there (a link an agent planted
    /// included): that throws `EEXIST` and moves nothing. Neither name is resolved through a link: both are single
    /// components (`EINVAL` otherwise) taken relative to the held descriptors.
    /// - Darwin: one `renameatx_np(fromDirectory, from, toDirectory, name, RENAME_EXCL)`, atomic.
    /// - glibc: `fstatat(toDirectory, name, …, AT_SYMLINK_NOFOLLOW)` must fail `ENOENT`, then `renameat`. NOT atomic: an
    ///   entry made between the two is replaced. The app ships on macOS; the Linux build only runs the tests.
    /// A move to another device throws `EXDEV` (the callers check the devices first). Throws `SessionFileOpen.Failure`.
    static func renameExclusive(
        named from: String, in fromDirectory: Int32, to name: String, in toDirectory: Int32
    ) throws {
        try DescriptorCalls.checkComponent(from)
        try DescriptorCalls.checkComponent(name)
        #if canImport(Darwin)
        // `RENAME_EXCL` of `<stdio.h>` (0x00000004), spelled as its value so the call does not depend on how the macro
        // is imported.
        let exclusive: UInt32 = 0x0000_0004
        guard renameatx_np(fromDirectory, from, toDirectory, name, exclusive) == 0 else {
            throw SessionFileOpen.Failure(code: errno)
        }
        #else
        var info = stat()
        if fstatat(toDirectory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { throw SessionFileOpen.Failure(code: EEXIST) }
        guard errno == ENOENT else { throw SessionFileOpen.Failure(code: errno) }
        guard renameat(fromDirectory, from, toDirectory, name) == 0 else { throw SessionFileOpen.Failure(code: errno) }
        #endif
    }
}

extension HostGitWorktreeAdmin {
    /// Round 6e: the registration of the worktree whose folder is open at `worktree`. That is the entry of
    /// `<C>/worktrees`, by its name as LISTED, whose `gitdir` back-link names `<folder>/.git` for a `<folder>` that is
    /// this very folder. The match is by device and inode (`stat` of the back-link's folder), never by spelling. It is
    /// also never by the worktree's own `.git` pointer, which an agent can rewrite to name another chat's registration.
    /// `locked` is true when the entry holds `locked` (or a `locked` that is not a readable regular file, as a lock
    /// would keep it).
    /// - Returns nil when no entry matches, or `<C>/worktrees` is missing.
    /// - Throws the common directory's refusal (`checkCommonDirectoryChildren`), or a descriptor failure.
    /// Only reads.
    static func registration(
        location: HostGitLocation, worktree: Int32
    ) throws -> (name: String, locked: Bool)? {
        if let refusal = HostGitLocationResolver.checkCommonDirectoryChildren(location.commonDirectory) {
            throw refusal
        }
        guard let wanted = SessionFileOpen.identity(ofDescriptor: worktree) else {
            throw SessionFileOpen.Failure(code: EIO)
        }
        let common = try HostGitDescriptorFiles.openDirectory(location.commonDirectory, expected: nil)
        defer { HostGitDescriptorFiles.close(common) }
        let worktrees: Int32
        do {
            worktrees = try HostGitDescriptorFiles.openDirectory(named: "worktrees", in: common)
        } catch let failure as SessionFileOpen.Failure where failure.isMissing {
            return nil
        }
        defer { HostGitDescriptorFiles.close(worktrees) }
        for name in try AdminListing.names(in: worktrees) {
            guard let gitdir = AdminListing.gitdirTarget(ofAdmin: name, in: worktrees),
                  let backLink = AdminPaths.resolve(gitdir, against: location.commonDirectory + "/worktrees/" + name),
                  let folder = HostPathBytes.parent(backLink),
                  let kernel = HostPathBytes.kernelPath(folder)
            else { continue }
            var info = stat()
            guard stat(kernel, &info) == 0, SessionFileOpen.Identity(info) == wanted else { continue }
            var locked = false
            do {
                let admin = try HostGitDescriptorFiles.openDirectory(named: name, in: worktrees)
                defer { HostGitDescriptorFiles.close(admin) }
                _ = try HostGitDescriptorFiles.readRegularFile(
                    named: "locked", in: admin, limit: HostGitLocationResolver.pointerReadLimit)
                locked = true
            } catch let failure as SessionFileOpen.Failure where failure.isMissing {
                locked = false
            } catch {
                locked = true
            }
            return (name, locked)
        }
        return nil
    }
}
#endif

#if DEBUG && !os(Windows)
/// Round 6h (review X, X6g-1): a test's counter of the folder descriptors a removal walk holds at once
/// (`HostGitDescriptorFiles.testHeldPeak`). Thread-safe; DEBUG only.
final class HostGitHeldPeak: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0
    private var highest = 0

    init() {}

    /// One more (`change` 1) or one fewer (-1) descriptor held.
    func note(_ change: Int) {
        lock.withLock {
            current += change
            highest = max(highest, current)
        }
    }

    /// The highest number held at once so far.
    var peak: Int { lock.withLock { highest } }

    /// The number held now (0 once every walk has closed what it opened).
    var held: Int { lock.withLock { current } }
}
#endif
