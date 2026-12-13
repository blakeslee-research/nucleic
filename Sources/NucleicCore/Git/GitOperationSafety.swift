import Foundation
@_spi(HostSafety) import HydrangeaHostSafety
import HydrangeaCore

/// Fail-closed preconditions for Git operations that mutate a checkout Nucleic does not own
/// outright: autoship's integration into the user's target checkout (D8), promotion (D9), and
/// worktree reclaim (D12). `docs/INCIDENT_2026-10-23_CANARY_JETSAM.md` §3.
///
/// It supplements ``HydrangeaGitWorktreeStateProbe`` (plain file reads, cheap enough for the hot
/// reconcile path) rather than replacing it: the probe answers "is an operation marker present?"
/// and reports *settled* when it cannot read the Git directory at all, which is the right answer
/// for lock release but the wrong one before a destructive step. Here an unreadable state is a
/// blocker, the linked worktree's own Git directory is resolved through `git` itself, and the
/// states the marker files miss — unmerged index entries, a sequencer left by a multi-commit
/// cherry-pick/revert, a staged `merge --squash` (which sets no `MERGE_HEAD`) — are blockers too.
public enum GitOperationSafety {
    /// Where one checkout's Git state lives, as `git` itself resolves it. Paths are canonical
    /// (symlinks resolved, standardized) so two spellings of one checkout compare equal.
    public struct CheckoutIdentity: Codable, Sendable, Equatable, Hashable {
        /// The working tree's top level.
        public var worktreePath: String
        /// This checkout's own Git directory: `.git` for a main checkout, `.git/worktrees/<n>`
        /// for a linked one. In-progress operation state lives here.
        public var gitDir: String
        /// The shared repository directory (objects, refs, config).
        public var commonDir: String

        public init(worktreePath: String, gitDir: String, commonDir: String) {
            self.worktreePath = worktreePath
            self.gitDir = gitDir
            self.commonDir = commonDir
        }
    }

    /// Why a checkout is not safe to mutate.
    public enum Blocker: Codable, Sendable, Equatable, Hashable, CustomStringConvertible {
        /// Git state could not be read (not a repository, an unreadable `.git`, a failing
        /// `git` invocation). Never treated as settled.
        case unreadable(String)
        /// A rebase/merge/cherry-pick/revert/bisect is in flight.
        case operationInProgress(String)
        /// `.git/sequencer` exists: a multi-commit cherry-pick or revert stopped part-way.
        case sequencerInProgress
        /// The index carries unmerged (conflicted) entries.
        case unmergedEntries([String])
        /// A `merge --squash` was staged but not committed (`SQUASH_MSG`, no `MERGE_HEAD`).
        case squashPending
        /// A journaled Nucleic operation on this checkout has not settled.
        case pendingRecovery(operationID: String)

        public var description: String {
            switch self {
            case .unreadable(let why): return "git state unreadable (\(why))"
            case .operationInProgress(let op): return "a \(op) is in progress"
            case .sequencerInProgress: return "a cherry-pick/revert sequence is in progress"
            case .unmergedEntries(let paths):
                return "unmerged entries: \(paths.prefix(5).joined(separator: ", "))"
                    + (paths.count > 5 ? " (+\(paths.count - 5) more)" : "")
            case .squashPending: return "a squash merge is staged but not committed"
            case .pendingRecovery(let op): return "interrupted operation \(op) needs recovery"
            }
        }
    }

    /// One read of a checkout's Git state. `blockers` empty means settled.
    public struct Probe: Sendable, Equatable {
        public var identity: CheckoutIdentity?
        public var blockers: [Blocker]
        /// `HEAD`'s commit, nil when unborn or unreadable.
        public var headOID: String?
        /// The branch `HEAD` names, nil when detached.
        public var headBranch: String?
        /// `git status --porcelain` was empty (tracked and untracked; ignored files excluded).
        public var isClean: Bool
        /// `index.lock` exists: another git is writing, or one died holding it. Reported, not a
        /// blocker by itself — a concurrent read-only `git status` takes it briefly too — but a
        /// caller about to rewrite the index should treat it as one.
        public var indexLocked: Bool
        /// `MERGE_HEAD`'s commit when present.
        public var mergeHead: String?

        public var isSettled: Bool { blockers.isEmpty }
    }

    /// Thrown by ``requireSettled(_:git:)``.
    public struct UnsafeCheckout: Error, Sendable, Equatable, CustomStringConvertible {
        public var path: String
        public var blockers: [Blocker]
        public var description: String {
            "refusing to modify \(path): " + blockers.map(\.description).joined(separator: "; ")
        }
    }

    /// Canonical spelling of a path: symlinks resolved (`/var` vs `/private/var`), standardized.
    public static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Resolve `path`'s checkout identity through `git rev-parse`, or nil when git cannot.
    public static func identity(of path: String, git: GitRunner) async -> CheckoutIdentity? {
        guard let result = try? await git.run(
            ["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-dir",
             "--git-common-dir"], in: path),
            result.ok
        else { return nil }
        let lines = result.stdout.split(separator: "\n").map {
            String($0).trimmingCharacters(in: .whitespaces)
        }
        guard lines.count == 3, lines.allSatisfy({ !$0.isEmpty }) else { return nil }
        return CheckoutIdentity(
            worktreePath: canonicalPath(lines[0]), gitDir: canonicalPath(lines[1]),
            commonDir: canonicalPath(lines[2]))
    }

    /// Read `path`'s Git state. Every read that fails becomes an `.unreadable` blocker.
    public static func probe(_ path: String, git: GitRunner) async -> Probe {
        var probe = Probe(
            identity: nil, blockers: [], headOID: nil, headBranch: nil, isClean: false,
            indexLocked: false, mergeHead: nil)
        guard FileManager.default.fileExists(atPath: path) else {
            probe.blockers = [.unreadable("\(path) does not exist")]
            return probe
        }
        guard let identity = await identity(of: path, git: git) else {
            probe.blockers = [.unreadable("git rev-parse failed in \(path)")]
            return probe
        }
        probe.identity = identity
        let fm = FileManager.default
        // The file probe must agree with git about where this checkout's state lives; a
        // disagreement (a stale `gitdir:` pointer, a moved worktree) is not a state to act on.
        // Read by descriptor (H3, fifth delta review, section 3): a `.git` the agent replaced by a
        // FIFO, a link or a huge file is a blocker, never a hang, a followed link or a whole read.
        switch worktreeGitDirectory(identity.worktreePath) {
        case .found(let fileGitDir):
            if canonicalPath(fileGitDir) != identity.gitDir {
                probe.blockers.append(.unreadable("gitdir pointer disagrees with git"))
            }
        case .unreadable:
            probe.blockers.append(.unreadable("gitdir pointer unreadable"))
        case .absent:
            break
        }
        guard fm.isReadableFile(atPath: (identity.gitDir as NSString).appendingPathComponent("HEAD"))
        else {
            probe.blockers.append(.unreadable("HEAD unreadable"))
            return probe
        }
        if let op = HydrangeaGitWorktreeStateProbe.operationInProgress(atGitDirectory: identity.gitDir) {
            probe.blockers.append(.operationInProgress(op.rawValue))
        }
        func exists(_ name: String) -> Bool {
            fm.fileExists(atPath: (identity.gitDir as NSString).appendingPathComponent(name))
        }
        if exists("sequencer") { probe.blockers.append(.sequencerInProgress) }
        if exists("SQUASH_MSG"), !exists("MERGE_HEAD") {
            // SQUASH_MSG alone can be stale (older builds aborted a conflicted squash with a hard
            // reset that left it behind); a squash is pending only while it has staged changes.
            let staged = try? await git.run(["diff", "--cached", "--quiet"], in: path)
            switch staged?.status {
            case 0?: break
            case 1?: probe.blockers.append(.squashPending)
            default: probe.blockers.append(.unreadable("git diff --cached failed"))
            }
        }
        probe.indexLocked = exists("index.lock")
        // `MERGE_HEAD` by descriptor, at most ``mergeHeadLimit`` bytes, never blocking and never
        // through a link. One that exists but is not a small regular UTF-8 file is a blocker
        // (``mergeHeadUnreadable``) and leaves `mergeHead` nil: never "no merge in progress" for a
        // caller that then resets or commits (`isSettled` is false).
        switch readStateFile("MERGE_HEAD", below: identity.gitDir, limit: mergeHeadLimit) {
        case .absent:
            break
        case .content(let data):
            if let raw = String(data: data, encoding: .utf8) {
                probe.mergeHead = raw.split(separator: "\n").first.map(String.init)
            } else {
                probe.blockers.append(mergeHeadUnreadable)
            }
        case .unreadable:
            probe.blockers.append(mergeHeadUnreadable)
        }

        if let head = try? await git.run(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], in: path),
            head.ok {
            probe.headOID = head.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Round 6j (P-3; H3-D213): the FULL symbolic ref, never `--short`: with a tag named like the branch, `--short`
        // prints `heads/main` for HEAD on `refs/heads/main`, and the promotion's holder check then refused a holder that
        // had not changed. `headBranch` is the part after `refs/heads/` (cut by bytes); a HEAD that names another ref
        // keeps its full name, which no short branch name equals (fails closed).
        if let branch = try? await git.run(["symbolic-ref", "--quiet", "HEAD"], in: path),
            branch.ok {
            probe.headBranch = Self.branchName(fromSymbolicRef: branch.stdout)
        }
        guard let unmerged = try? await git.run(["ls-files", "--unmerged", "-z"], in: path),
            unmerged.ok
        else {
            probe.blockers.append(.unreadable("git ls-files --unmerged failed"))
            return probe
        }
        let paths = Self.parseUnmerged(unmerged.stdout)
        if !paths.isEmpty { probe.blockers.append(.unmergedEntries(paths)) }
        guard let status = try? await git.run(
            ["status", "--porcelain", "--untracked-files=all"], in: path),
            status.ok
        else {
            probe.blockers.append(.unreadable("git status failed"))
            return probe
        }
        probe.isClean = status.stdout.isEmpty
        return probe
    }

    /// Round 6j (P-3; H3-D213): the branch a `symbolic-ref HEAD` answer names: the trimmed text with a leading
    /// `refs/heads/` removed (by bytes), or the whole trimmed text when it names another ref. Internal for the test.
    static func branchName(fromSymbolicRef output: String) -> String {
        let full = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = Array("refs/heads/".utf8)
        let bytes = Array(full.utf8)
        guard bytes.count > prefix.count, bytes.starts(with: prefix) else { return full }
        return String(decoding: bytes[prefix.count...], as: UTF8.self)
    }

    /// Throw ``UnsafeCheckout`` unless `path` is readable and has no operation in flight.
    @discardableResult
    public static func requireSettled(_ path: String, git: GitRunner) async throws -> Probe {
        let probe = await probe(path, git: git)
        guard probe.isSettled else {
            throw UnsafeCheckout(path: path, blockers: probe.blockers)
        }
        return probe
    }

    /// `ls-files --unmerged -z` records are `<mode> <oid> <stage>\t<path>\0`, one per stage.
    static func parseUnmerged(_ text: String) -> [String] {
        // Cut at NUL bytes and at the first tab byte; duplicates removed by bytes (round 6d, review 10 S2-10).
        var seen = Set<HostPathBytes.PathKey>()
        var paths: [String] = []
        for record in HostPathBytes.splitAtNUL(text.utf8) {
            guard let tab = record.firstIndex(of: 0x09) else { continue }
            let path = String(decoding: record[(tab + 1)...], as: UTF8.self)
            if seen.insert(HostPathBytes.PathKey(path)).inserted { paths.append(path) }
        }
        return paths
    }
}

// MARK: - Registered worktrees whose directory is gone (D12)

extension GitOperationSafety {
    /// The administrative directory (`<common dir>/worktrees/<name>`) Git registered for the
    /// linked worktree at `path`, found from the registration's own `gitdir` pointer so it works
    /// when the working directory itself is missing. Nil when none is registered. Throws when the
    /// registry exists but cannot be read — the caller must not conclude "nothing registered".
    ///
    /// Host-git plan 3.12.4 (review 5, note N10): an agent can write every entry below `<common dir>/worktrees`, so
    /// nothing is resolved by path below the common directory. The registry is opened `O_NOFOLLOW`, listed by
    /// descriptor, each admin directory opened `O_NOFOLLOW` relative to it, and each `gitdir` read by
    /// `HostGitDescriptorFiles.readRegularFile` (no link followed, never blocks on a FIFO, at most
    /// `HostGitLocationResolver.pointerReadLimit` bytes).
    ///
    /// An entry without a `gitdir` (or that is not a folder) is no registration and is skipped. An entry that exists but
    /// cannot be read as a small regular file (a link, a FIFO, a device, an over-long or non-UTF-8 file, a folder named
    /// `gitdir`, an unreadable one) may be the very registration asked for, so it is never taken for "not registered":
    /// when a readable entry matches, that entry is returned (a bad sibling does not hold up the reclaim of another
    /// worktree); when none matches and an entry was unreadable, the function throws that entry's failure. The
    /// callers that destroy something (the reclaim, which also deletes a branch, and the promotion clean-up) act on nil
    /// as "no registration to protect", so nil must mean that.
    static func registeredAdminDirectory(forWorktree path: String, commonDir: String) throws -> String? {
        let common: Int32
        do {
            common = try HostGitDescriptorFiles.openDirectory(commonDir, expected: nil)
        } catch let failure as SessionFileOpen.Failure where failure.code == ENOENT {
            return nil
        }
        defer { HostGitDescriptorFiles.close(common) }
        let registryDescriptor: Int32
        do {
            registryDescriptor = try HostGitDescriptorFiles.openDirectory(named: "worktrees", in: common)
        } catch let failure as SessionFileOpen.Failure where failure.code == ENOENT {
            return nil
        }
        defer { HostGitDescriptorFiles.close(registryDescriptor) }
        let registry = (commonDir as NSString).appendingPathComponent("worktrees")
        // Compared by bytes (round 6d, review 10): `String` equality takes the other Unicode normal form of a name for the
        // same name, which on a volume that keeps both is another folder (another registration). Normalised with the
        // byte-wise `lexical` (NSString's cuts at grapheme clusters on Linux).
        var wanted = Set([path, canonicalPath(path)].compactMap { HostPathBytes.lexical($0) }
            .map { HostPathBytes.PathKey($0) })
        wanted.insert(HostPathBytes.PathKey(canonicalPathResolvingExistingPrefix(path)))
        let listing = try registryEntryNames(of: registryDescriptor, path: registry)
        var unreadable: SessionFileOpen.Failure? = listing.undecodable
            ? SessionFileOpen.Failure(code: EILSEQ) : nil
        for name in listing.names.sorted() {
            let raw: Data
            do {
                let admin = try HostGitDescriptorFiles.openDirectory(named: name, in: registryDescriptor)
                defer { HostGitDescriptorFiles.close(admin) }
                raw = try HostGitDescriptorFiles.readRegularFile(
                    named: "gitdir", in: admin, limit: HostGitLocationResolver.pointerReadLimit)
            } catch let failure as SessionFileOpen.Failure {
                // Linux reports a link opened `O_DIRECTORY | O_NOFOLLOW` as `ENOTDIR`, like a plain file: told apart here.
                if !failure.isMissing {
                    unreadable = unreadable ?? failure
                } else if isLink(name, in: registryDescriptor) {
                    unreadable = unreadable ?? SessionFileOpen.Failure(code: ELOOP)
                }
                continue
            }
            guard let text = String(data: raw, encoding: .utf8) else {
                unreadable = unreadable ?? SessionFileOpen.Failure(code: EILSEQ)
                continue
            }
            let dotGit = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let worktree = HostPathBytes.parent(dotGit) else { continue }
            let spellings = [HostPathBytes.lexical(worktree), canonicalPath(worktree),
                             canonicalPathResolvingExistingPrefix(worktree)]
            if spellings.contains(where: { $0.map { wanted.contains(HostPathBytes.PathKey($0)) } ?? false }) {
                return (registry as NSString).appendingPathComponent(name)
            }
        }
        if let unreadable { throw unreadable }
        return nil
    }

    /// The entry names of the registry folder open at `descriptor` (`.` and `..` left out), and whether an entry's name
    /// was not UTF-8 (it cannot be spelled as a path, so it is left out and reported). POSIX: a duplicate of the
    /// descriptor, rewound, so the caller's stays usable. Windows (read, not compiled): by `path`, as the descriptor
    /// operations there are by path too.
    private static func registryEntryNames(of descriptor: Int32, path: String) throws
        -> (names: [String], undecodable: Bool)
    {
        #if os(Windows)
        return (try FileManager.default.contentsOfDirectory(atPath: path), false)
        #else
        let copy = dup(descriptor)
        guard copy >= 0 else { throw SessionFileOpen.Failure(code: errno) }
        guard let stream = fdopendir(copy) else {
            let code = errno
            HostGitDescriptorFiles.close(copy)
            throw SessionFileOpen.Failure(code: code)
        }
        defer { _ = closedir(stream) }
        rewinddir(stream)
        var names: [String] = []
        var undecodable = false
        while let entry = readdir(stream) {
            var raw = entry.pointee.d_name
            let bytes: [UInt8] = withUnsafeBytes(of: &raw) { Array($0.prefix { $0 != 0 }) }
            if bytes == [46] || bytes == [46, 46] { continue }
            if let name = String(bytes: bytes, encoding: .utf8) { names.append(name) } else { undecodable = true }
        }
        return (names, undecodable)
        #endif
    }

    /// True when `name` in the registry folder is a symbolic link (`fstatat` without following it).
    private static func isLink(_ name: String, in registry: Int32) -> Bool {
        #if os(Windows)
        return false
        #else
        var info = stat()
        return fstatat(registry, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
        #endif
    }

    /// `path` with the symlinks of its longest existing prefix resolved by `realpath(3)` and the
    /// missing tail appended unchanged. A removed worktree directory cannot be canonicalised
    /// itself, so `URL.resolvingSymlinksInPath` leaves its parent spelled as given — `/var/...`
    /// where Git records `/private/var/...` on macOS (and, on that platform, strips `/private`
    /// from paths that do exist). Resolving only what exists, with the same call on both the
    /// caller's and Git's spelling, makes the two compare equal in either direction.
    ///
    /// Round 6d (review 10): normalised, cut and joined at the byte `/` (`HostPathBytes`), where `NSString` cut at
    /// grapheme clusters on Linux. A path whose `..` climbs above `/` has no normal form: it is answered as given, which
    /// no real path spells.
    static func canonicalPathResolvingExistingPrefix(_ path: String) -> String {
        let absolute = path.utf8.first == HostPathBytes.slash
            ? path : FileManager.default.currentDirectoryPath + "/" + path
        guard let normal = HostPathBytes.lexical(absolute) else { return absolute }
        var existing = normal
        var tail: [String] = []
        while existing != "/" && !existing.isEmpty {
            if let resolved = realpath(existing, nil) {
                defer { free(resolved) }
                var result = String(cString: resolved)
                for part in tail.reversed() {
                    result = result == "/" ? "/" + part : result + "/" + part
                }
                return result
            }
            tail.append(HostPathBytes.lastComponent(existing))
            guard let parent = HostPathBytes.parent(existing) else { break }
            existing = parent
        }
        return normal
    }

    /// What an in-progress operation leaves in a worktree's administrative directory, readable
    /// without the working directory: the marker-file subset of ``probe(_:git:)``. A registration
    /// that carries any of them is not a disposable stale record — `git worktree prune` would
    /// discard that state along with it.
    static func adminStateBlockers(gitDir: String) -> [Blocker] {
        let fm = FileManager.default
        var blockers: [Blocker] = []
        if !fm.isReadableFile(atPath: (gitDir as NSString).appendingPathComponent("HEAD")) {
            blockers.append(.unreadable("HEAD unreadable in \(gitDir)"))
        }
        if let op = HydrangeaGitWorktreeStateProbe.operationInProgress(atGitDirectory: gitDir) {
            blockers.append(.operationInProgress(op.rawValue))
        }
        if fm.fileExists(atPath: (gitDir as NSString).appendingPathComponent("sequencer")) {
            blockers.append(.sequencerInProgress)
        }
        return blockers
    }
}

// MARK: - Bounded reads of git's state files (H3, fifth delta review, section 3)

/// What one read of a small state file below a git directory or a worktree found.
enum GitStateFileRead: Equatable, Sendable {
    /// No entry by that name, or a folder on the way is missing or is a plain file (not a link).
    case absent
    /// The bytes of a regular file of at most the caller's limit.
    case content(Data)
    /// Present but not readable as a small regular file (the errno): a link at the name or at a folder on the way
    /// (`ELOOP`), a FIFO, socket or device (`EINVAL`), a folder (`EISDIR`), over the limit (`EFBIG`), a name that is not
    /// one path component (`EINVAL`), or another failure.
    case unreadable(Int32)

    /// The content as UTF-8 with surrounding blanks and line ends trimmed; nil for anything but valid UTF-8 content.
    var trimmedText: String? {
        guard case .content(let data) = self, let text = String(data: data, encoding: .utf8) else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Where a worktree's own git directory is, from its `.git` entry.
enum GitWorktreeDirectory: Equatable, Sendable {
    /// No `.git` entry (or no worktree folder).
    case absent
    /// `<W>/.git` itself (a folder), or the path a `gitdir:` pointer file names, made absolute against `<W>`.
    case found(String)
    /// `.git` is a link, a FIFO or another special file, an over-long file, or a file without a `gitdir:` line.
    case unreadable(Int32)
}

extension GitOperationSafety {
    /// The bound for a state file that holds one line: a `gitdir:` or `commondir` pointer, `HEAD`, a loose ref, a
    /// rebase's `head-name` or `orig-head`, `BISECT_START` (an object id is at most 65 bytes, a ref name far less than
    /// this; the resolver reads every pointer with the same bound).
    static let stateLineLimit = HostGitLocationResolver.pointerReadLimit
    /// `MERGE_HEAD`: one object id per merged head (an octopus merge lists several); 1,000 SHA-256 heads fit.
    static let mergeHeadLimit = 64 * 1024
    /// `SQUASH_MSG`: the log of every squashed commit, so it grows with the branch; 4 MiB is thousands of commits.
    static let squashMessageLimit = 4 * 1024 * 1024
    /// The blocker a `probe` reports when `MERGE_HEAD` exists but is not a small regular file: never "no merge".
    static let mergeHeadUnreadable = Blocker.unreadable("MERGE_HEAD unreadable")

    /// The file `relativePath` (components separated by `/`) below the folder `directory`. `directory` is opened
    /// `O_NOFOLLOW` (its last component; the folders above it are the caller's, as git resolved them), every folder
    /// below it `O_NOFOLLOW` relative to the one before, and the file with `HostGitDescriptorFiles.readRegularFile`: no
    /// link is followed below `directory`, a FIFO never blocks, and at most `limit` bytes are read.
    static func readStateFile(_ relativePath: String, below directory: String, limit: Int) -> GitStateFileRead {
        // Cut at the byte `/`, and every piece one plain component (round 6d, review 10 S2-1): a `Character` cut kept
        // `l/\u{301}x` (a ref name read from an agent-written `HEAD`) as one name, which `openat` then walked through a
        // link `l`. An empty, `.` or `..` piece, or a NUL, is not one path component (`EINVAL`), as the descriptor
        // calls answer for such a name.
        let components = HostPathBytes.components(relativePath)
        guard let name = components.last, components.allSatisfy({ HostPathBytes.isComponent($0) }) else {
            return .unreadable(EINVAL)
        }
        var folder: Int32
        do {
            folder = try HostGitDescriptorFiles.openDirectory(directory, expected: nil)
        } catch let failure as SessionFileOpen.Failure {
            return stateFolderFailure(failure, isLink: { isStateLink(directory) })
        } catch {
            return .unreadable(EIO)
        }
        defer { HostGitDescriptorFiles.close(folder) }
        for component in components.dropLast() {
            do {
                let next = try HostGitDescriptorFiles.openDirectory(named: component, in: folder)
                HostGitDescriptorFiles.close(folder)
                folder = next
            } catch let failure as SessionFileOpen.Failure {
                let parent = folder
                return stateFolderFailure(failure, isLink: { isStateLink(component, in: parent) })
            } catch {
                return .unreadable(EIO)
            }
        }
        do {
            return .content(try HostGitDescriptorFiles.readRegularFile(named: name, in: folder, limit: limit))
        } catch let failure as SessionFileOpen.Failure {
            return failure.code == ENOENT ? .absent : .unreadable(failure.code)
        } catch {
            return .unreadable(EIO)
        }
    }

    /// The worktree's own git directory, as `HydrangeaGitWorktreeStateProbe.gitDirectory(ofWorktree:)` finds it (a
    /// `.git` folder, or the first `gitdir:` line of a `.git` file), read by descriptor: `<W>` opened `O_NOFOLLOW`,
    /// `.git` looked at without following it, and a pointer file read with `readStateFile`'s rules at
    /// ``stateLineLimit``. A `.git` link is `unreadable`, never followed.
    static func worktreeGitDirectory(_ worktreePath: String) -> GitWorktreeDirectory {
        let dotGit = (worktreePath as NSString).appendingPathComponent(".git")
        #if os(Windows)
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit, isDirectory: &isFolder) else { return .absent }
        if isFolder.boolValue { return .found(dotGit) }
        #else
        let tree: Int32
        do {
            tree = try HostGitDescriptorFiles.openDirectory(worktreePath, expected: nil)
        } catch let failure as SessionFileOpen.Failure {
            switch stateFolderFailure(failure, isLink: { isStateLink(worktreePath) }) {
            case .unreadable(let code): return .unreadable(code)
            default: return .absent
            }
        } catch {
            return .unreadable(EIO)
        }
        var info = stat()
        let looked = fstatat(tree, ".git", &info, AT_SYMLINK_NOFOLLOW)
        let code = errno
        HostGitDescriptorFiles.close(tree)
        guard looked == 0 else { return code == ENOENT ? .absent : .unreadable(code) }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: return .found(dotGit)
        case S_IFREG: break
        case S_IFLNK: return .unreadable(ELOOP)
        default: return .unreadable(EINVAL)
        }
        #endif
        let read = readStateFile(".git", below: worktreePath, limit: stateLineLimit)
        switch read {
        case .absent: return .absent
        case .unreadable(let code): return .unreadable(code)
        case .content(let data):
            guard let text = String(data: data, encoding: .utf8),
                  let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") })
            else { return .unreadable(EINVAL) }
            let pointer = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pointer.isEmpty, !pointer.contains("\0") else { return .unreadable(EINVAL) }
            // The first byte (round 6d, review 10): `/\u{301}x` is absolute for the kernel, though not as a `Character`.
            return .found(pointer.utf8.first == HostPathBytes.slash
                ? pointer : (worktreePath as NSString).appendingPathComponent(pointer))
        }
    }

    /// A folder that would not open: missing (`ENOENT`; `ENOTDIR` when it is a plain file) is `absent`; a link (macOS
    /// says `ELOOP`, Linux `ENOTDIR`, told apart by `isLink`) and anything else is `unreadable`.
    private static func stateFolderFailure(
        _ failure: SessionFileOpen.Failure, isLink: () -> Bool
    ) -> GitStateFileRead {
        if failure.code == ENOENT { return .absent }
        if failure.code == ENOTDIR { return isLink() ? .unreadable(ELOOP) : .absent }
        return .unreadable(failure.code)
    }

    /// `lstat`: whether the entry at `path` is a symbolic link.
    private static func isStateLink(_ path: String) -> Bool {
        #if os(Windows)
        return false
        #else
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
        #endif
    }

    /// `fstatat(AT_SYMLINK_NOFOLLOW)`: whether `name` in the folder open at `folder` is a symbolic link.
    private static func isStateLink(_ name: String, in folder: Int32) -> Bool {
        #if os(Windows)
        return false
        #else
        var info = stat()
        return fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
        #endif
    }
}
