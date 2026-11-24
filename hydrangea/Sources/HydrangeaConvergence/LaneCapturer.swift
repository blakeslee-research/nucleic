import Foundation
import HydrangeaCore
import HydrangeaProtocol

#if canImport(os)
import os
#endif

private let laneListLog = Logger(subsystem: "com.nucleic", category: "lanes")

/// What one capture of a lane produced: the ops for real differences, and the bytes of every
/// chunk those ops name (whether or not a follower already holds them; the publisher decides).
public struct LaneCapture: Sendable, Equatable {
    public var ops: [LaneOp]
    public var chunks: [String: Data]
    /// The chunks no earlier capture of this lane had seen: what the op log keeps for replay.
    public var newChunks: [String: Data]

    public init(ops: [LaneOp] = [], chunks: [String: Data] = [:], newChunks: [String: Data] = [:]) {
        self.ops = ops
        self.chunks = chunks
        self.newChunks = newChunks
    }

    public var isEmpty: Bool { ops.isEmpty }
}

/// The paths a capture may look at, read through git so the scope is the root snapshot's
/// (tracked, staged, unstaged and untracked; never ignored, never `.git/`).
public struct LaneListing: Sendable, Equatable {
    /// How far a listing can be trusted. Only a `.complete` or `.notRepository` listing may seed a
    /// shadow or remove a path from it: a path missing from a `.degraded` one says nothing about
    /// the tree.
    public enum Completeness: Sendable, Equatable {
        /// Git listed the tree, and said nothing on stderr.
        case complete
        /// Not a repository (git said so): the disk walk listed every file.
        case notRepository
        /// Git or the walk failed, timed out or warned; the reason is the first line it gave.
        case degraded(String)
    }

    public var paths: Set<String>
    /// The tree's HEAD, or nil outside a repository or on an unborn branch.
    public var base: String?
    /// The watcher's changed paths this listing was narrowed to; nil for a whole-tree scan.
    public var scope: Set<String>?
    public var completeness: Completeness

    public init(
        paths: Set<String>, base: String?, scope: Set<String>?,
        completeness: Completeness = .complete
    ) {
        self.paths = paths
        self.base = base
        self.scope = scope
        self.completeness = completeness
    }

    /// The reason the listing cannot be trusted, or nil when it can.
    public var degradedReason: String? {
        if case .degraded(let reason) = completeness { return reason }
        return nil
    }
}

/// What a seed did with a listing.
public enum LaneSeedOutcome: Sendable, Equatable {
    /// The shadow is the listed tree. `partial` names the listed paths that could not be read:
    /// each is held as `LaneEntry.unavailable` and is uncertain until a read succeeds.
    case seeded(partial: Set<String>)
    /// The listing was degraded, and the shadow is as it was.
    case refused(String)
}

extension LaneEntry {
    /// The digest of a path the owner lists but cannot read: a digest-only entry (no chunks, size
    /// 0) under this constant says "here, but its bytes cannot be sent", so a follower keeps its
    /// own copy. A convention, not a wire field; the tree ID covers it like any digest.
    public static let unavailableDigest = "lane-unavailable:"

    public static let unavailable = LaneEntry(kind: .file, size: 0, digest: unavailableDigest)

    public var isUnavailable: Bool { digest == Self.unavailableDigest }
}

/// Why one path could not be read: the shadow keeps what it had and the path is uncertain.
public enum LaneReadFailure: Sendable, Equatable, CustomStringConvertible {
    /// Any errno but "gone" (`ENOENT`, `ENOTDIR`): `EACCES`, `EMFILE`, `EIO`...
    case errno(Int32)
    /// Darwin's `SF_DATALESS`: never read, since that would download it.
    case dataless
    /// Fewer bytes than `lstat` reported.
    case shortRead(expected: UInt64, read: UInt64)
    case other(String)

    public var description: String {
        switch self {
        case .errno(let code): return "\(String(cString: strerror(code))) (errno \(code))"
        case .dataless: return "dataless"
        case .shortRead(let expected, let read): return "short read (\(read) of \(expected) bytes)"
        case .other(let text): return text
        }
    }
}

/// The owner side of a lane (B5 §3.2): a **shadow** of the tree (path → size, mtime, digest,
/// chunk IDs) and the diff from it to disk.
///
/// - A watcher batch re-reads only the reported paths, and always hashes them: a same-size edit
///   inside one mtime tick must not be missed.
/// - A whole-tree scan (no watcher) checks size and mtime first, and hashes a file only when
///   either moved.
/// - Files up to 64 KiB are one chunk; larger ones are cut with `HydrangeaChunker`, so an edit to
///   a large file changes only the chunks around it. Files over `maxFileBytes` are described by
///   digest only (`write(..., chunks: nil)`), hashed as a stream and never loaded whole.
/// - A path removed and another added with the same content in one capture is a `rename`.
/// - A change whose content equals what this host last applied to the path is an echo: the
///   shadow takes it, and no op is emitted.
/// - Absence must be proven before it becomes a `delete`: a degraded listing changes nothing,
///   and a path that cannot be read (or is missing from the listing yet still on disk) keeps its
///   shadow entry and is `uncertain` until a read succeeds.
public struct LaneCapturer: Sendable {
    public static let wholeFileBytes = 64 * 1024
    public static let defaultMaxFileBytes: UInt64 = 256 * 1024 * 1024

    /// How close to the moment the shadow looked a file's mtime may be before the size-and-mtime
    /// shortcut stops trusting it ("racily clean", as git treats its index): a same-size rewrite
    /// inside one timestamp tick leaves both unchanged.
    static let racyWindow: TimeInterval = 1

    struct Shadow: Sendable, Equatable {
        var entry: LaneEntry
        var mtime: TimeInterval
        /// Wall-clock time the entry was read, compared only against filesystem timestamps.
        var seenAt: TimeInterval = Date().timeIntervalSince1970
    }

    /// The most one read of a file takes at a time.
    static let readPieceBytes = 1 << 20

    public let root: String
    public let key: HydrangeaLaneKey
    public var maxFileBytes: UInt64
    public let fileSystem: any LaneFileSystem
    private(set) var shadow: [String: Shadow] = [:]
    public private(set) var base: String?
    /// Paths whose state on disk the shadow cannot vouch for: unreadable, or missing from the
    /// listing yet still there. A shadow entry among them is kept as it was; a reset sends it
    /// without chunks, so a follower keeps its bytes.
    public private(set) var uncertain: Set<String> = []
    /// Why the last listing captured or seeded could not be trusted; nil once one could.
    public private(set) var degradedReason: String?
    /// Which path holds each chunk the shadow names, so a chunk a follower lost can be re-read.
    private var chunkHomes: [String: String] = [:]
    private var applied: [String: String] = [:]

    public init(
        root: String, key: HydrangeaLaneKey, maxFileBytes: UInt64 = defaultMaxFileBytes,
        fileSystem: any LaneFileSystem = LiveLaneFileSystem.live
    ) {
        self.root = root
        self.key = key
        self.maxFileBytes = maxFileBytes
        self.fileSystem = fileSystem
    }

    public var entries: [String: LaneEntry] { shadow.mapValues(\.entry) }
    public var treeID: String { LaneEntry.treeID(entries) }

    // MARK: - Listing (git)

    /// Pathspec bytes one `git ls-files` argv carries: well under `ARG_MAX` (1 MiB on macOS, with
    /// the environment counted in it) and `MAX_ARG_STRLEN`, so a watcher burst never fails exec.
    static let pathspecChunkBytes = 64 * 1024
    /// Chunks a scope may take before one unscoped `git ls-files` filtered in memory is cheaper
    /// than that many git processes each matching thousands of pathspecs.
    static let maxPathspecChunks = 8
    /// What one listing may spend in git before it is degraded.
    public static let gitListTimeout: TimeInterval = 120
    /// What `git rev-parse` may spend telling a repository from a plain directory.
    static let gitClassifyTimeout: TimeInterval = 30

    /// Lists the tree, narrowed to `scope` (watcher paths, relative) when given.
    ///
    /// The root is classified first (`git rev-parse --show-toplevel`). Inside a repository only
    /// git lists: a scope goes to git in chunks of `pathspecChunkBytes`, and a scope too large for
    /// `maxPathspecChunks`, or a failed scoped listing, falls back to one unscoped `git ls-files`
    /// filtered in memory. A failure of that too, git writing to stderr, or a timeout is a
    /// `.degraded` listing with no paths: never the disk walk, which would list ignored files.
    /// Only a root git says is not a repository is walked.
    public static func list(
        root: String, scope: Set<String>? = nil, git: GitRunner = GitRunner(),
        timeout: TimeInterval = gitListTimeout
    ) async -> LaneListing {
        // Build and VCS output (`.build`, `node_modules`, ...) is never listed by a scope: a build in
        // a watched worktree reports thousands of paths a minute there, and each used to become a
        // pathspec (a git spawn per 64 KiB chunk, then an unscoped `ls-files` once past the cap),
        // or a stat in the walk. Canary 1036: three captures ran together for minutes.
        let scope = scope.map(withoutExcludedDirectories)
        var narrowed: [String] = []
        if let scope {
            narrowed = scope.filter { !$0.isEmpty }.sorted()
            if narrowed.isEmpty { return LaneListing(paths: [], base: await head(root, git), scope: scope) }
        }
        switch await classify(root, git: git, timeout: min(timeout, gitClassifyTimeout)) {
        case .failure(let reason):
            laneListLog.warning("LANELIST \(HydrangeaPathBytes.printable(root), privacy: .public) degraded: \(HydrangeaPathBytes.printable(reason.text, limit: 240), privacy: .public)")
            return LaneListing(paths: [], base: nil, scope: scope, completeness: .degraded(reason.text))
        case .success(false):
            switch walkListing(root, scope: scope) {
            case .success(let paths):
                return LaneListing(paths: paths, base: nil, scope: scope, completeness: .notRepository)
            case .failure(let reason):
                laneListLog.warning("LANELIST \(HydrangeaPathBytes.printable(root), privacy: .public) degraded: \(HydrangeaPathBytes.printable(reason.text, limit: 240), privacy: .public)")
                return LaneListing(paths: [], base: nil, scope: scope, completeness: .degraded(reason.text))
            }
        case .success(true):
            switch await gitListing(root, scope: scope, narrowed: narrowed, git: git, timeout: timeout) {
            case .success(let paths):
                return LaneListing(paths: paths, base: await head(root, git), scope: scope)
            case .failure(let reason):
                laneListLog.warning("LANELIST \(HydrangeaPathBytes.printable(root), privacy: .public) degraded: \(HydrangeaPathBytes.printable(reason.text, limit: 240), privacy: .public)")
                return LaneListing(paths: [], base: nil, scope: scope, completeness: .degraded(reason.text))
            }
        }
    }

    /// Whether `root` is inside a repository: true or false only when git says so; a timeout,
    /// a spawn failure or any other error is a failure.
    private static func classify(
        _ root: String, git: GitRunner, timeout: TimeInterval
    ) async -> Result<Bool, LaneListFailure> {
        // H3 (h3-sdk-fix-3, the open point of h3-sdk-fix-2): git finds a repository by walking up from `root`, so a lane
        // whose own `.git` is gone, inside another repository, would list that repository's subtree. A repository here
        // is one whose `.git` entry is in `root` itself, a real directory or a regular file by `lstat`; anything else at
        // that name is degraded (no paths), and an absent one with a repository above is degraded too.
        let ownGitEntry = lstatFileType(root + "/.git")
        if let ownGitEntry, ownGitEntry != .typeDirectory, ownGitEntry != .typeRegular {
            return .failure(LaneListFailure(text: "the lane's .git is neither a directory nor a file"))
        }
        do {
            let result = try await git.run(["rev-parse", "--show-toplevel"], in: root, timeout: timeout)
            if result.ok {
                guard ownGitEntry != nil else {
                    return .failure(LaneListFailure(text: "no .git in the lane; a repository above it is not listed"))
                }
                return .success(true)
            }
            if result.status == 128, result.stderr.contains("not a git repository") {
                return .success(false)
            }
            return .failure(LaneListFailure(text: "rev-parse exit \(result.status) \(firstLine(result.stderr))"))
        } catch {
            return .failure(LaneListFailure(text: "rev-parse: \(error)"))
        }
    }

    private static func firstLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    }

    private static let lsFilesArguments = ["ls-files", "-z", "--cached", "--others", "--exclude-standard"]

    /// The listing git gives, or why it gives none.
    private static func gitListing(
        _ root: String, scope: Set<String>?, narrowed: [String], git: GitRunner,
        timeout: TimeInterval
    ) async -> Result<Set<String>, LaneListFailure> {
        guard let scope else {
            return await lsFiles(lsFilesArguments, in: root, git: git, timeout: timeout)
        }
        let chunks = pathspecChunks(narrowed)
        var fallback = ""
        if chunks.count > maxPathspecChunks {
            fallback = "scope of \(narrowed.count) paths needs \(chunks.count) pathspec chunks (cap \(maxPathspecChunks))"
        } else {
            var union = Set<String>()
            let deadline = Date().addingTimeInterval(timeout)
            for chunk in chunks {
                let args = lsFilesArguments + ["--"] + chunk.map { ":(literal)" + $0 }
                switch await lsFiles(
                    args, in: root, git: git, timeout: max(1, deadline.timeIntervalSinceNow))
                {
                case .success(let paths): union.formUnion(paths)
                case .failure(let reason):
                    fallback = "scoped ls-files of \(narrowed.count) paths failed (\(reason.text))"
                }
                if !fallback.isEmpty { break }
            }
            if fallback.isEmpty { return .success(union) }
        }
        switch await lsFiles(lsFilesArguments, in: root, git: git, timeout: timeout) {
        case .success(let all):
            // h3-sdk-fix-5-q1 (review sdk-2, S5): the fallback's reason may carry git's stderr (a path an agent named).
            laneListLog.notice("LANELIST \(HydrangeaPathBytes.printable(fallback, limit: 240), privacy: .public); filtered an unscoped ls-files of \(HydrangeaPathBytes.printable(root), privacy: .public)")
            let matcher = LaneScopeMatcher(scope)
            return .success(all.filter { matcher.contains($0) })
        case .failure(let reason):
            return .failure(LaneListFailure(text: "\(fallback); unscoped ls-files failed too (\(reason.text))"))
        }
    }

    /// `paths` in runs whose pathspecs (`:(literal)` prefix and separator included) stay within
    /// `pathspecChunkBytes`, in order.
    static func pathspecChunks(_ paths: [String]) -> [[String]] {
        var chunks: [[String]] = []
        var current: [String] = []
        var bytes = 0
        for path in paths {
            let cost = path.utf8.count + ":(literal)".utf8.count + 1
            if !current.isEmpty, bytes + cost > pathspecChunkBytes {
                chunks.append(current)
                current = []
                bytes = 0
            }
            current.append(path)
            bytes += cost
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    private static func lsFiles(
        _ args: [String], in root: String, git: GitRunner, timeout: TimeInterval = gitListTimeout
    ) async -> Result<Set<String>, LaneListFailure> {
        do {
            let result = try await git.run(args, in: root, timeout: timeout, outputLimit: 128 << 20)
            guard result.ok else {
                return .failure(LaneListFailure(text: "exit \(result.status) \(firstLine(result.stderr))"))
            }
            // A warning (an unreadable directory, a broken attribute file) means git may have
            // left paths out: strict for now, until a benign warning shows up in the logs.
            let warning = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if !warning.isEmpty {
                return .failure(LaneListFailure(text: "ls-files warned: \(firstLine(warning))"))
            }
            return .success(listedNames(result.stdout, root: root))
        } catch {
            return .failure(LaneListFailure(text: "\(error)"))
        }
    }

    /// h3-sdk-fix-4-p1 (review 10 S2-10; lane review 2 S2-A): `git ls-files -z` output cut at NUL BYTES (a `Character`
    /// split merged a name starting with a combining mark into the NUL before it, and both names left the lane), then:
    /// - a name that is not UTF-8 (possible on Linux) reaches this file already repaired to U+FFFD by `GitRunner`
    ///   (which hands out a `String`): a listed name holding U+FFFD that names nothing on disk is such a name. It is
    ///   REFUSED visibly (counted in one log line): the lane's paths are `String`s on the wire and in every follower's
    ///   state, so it cannot travel faithfully, and its repaired spelling would name another file (or two such names
    ///   one). A file whose name really holds U+FFFD travels as before.
    /// - names that are the same characters in other bytes (`\u{E9}` and `e\u{301}`, two files on ext4) are BOTH left
    ///   out, visibly (`byteDistinct`): a `Set<String>` would keep one of them at random and the follower would
    ///   confuse the two.
    static func listedNames(_ output: String, root: String) -> Set<String> {
        var names: [String] = []
        var undecodable: [String] = []
        for piece in HydrangeaPathBytes.split(output.utf8) {
            let name = String(decoding: piece, as: UTF8.self)
            if isGitInternal(name) { continue }
            if name.unicodeScalars.contains("\u{FFFD}"), lstatFileType(root + "/" + name) == nil {
                undecodable.append(name)
                continue
            }
            names.append(name)
        }
        if let first = undecodable.first {
            let count = undecodable.count
            let shown = HydrangeaPathBytes.printable(first)
            laneListLog.warning("LANELIST \(HydrangeaPathBytes.printable(root), privacy: .public): \(count, privacy: .public) listed names are not UTF-8 and cannot travel in a lane; left out (first, repaired: \(shown, privacy: .public))")
        }
        return byteDistinct(names, root: root)
    }

    /// `names` as a set, leaving out (and saying so once) every name another of them equals as a `String` while
    /// differing in bytes (canonically equivalent spellings): such names are two files on ext4 and in git, one key
    /// for every `String`-keyed table of the lane.
    static func byteDistinct(_ names: [String], root: String) -> Set<String> {
        var byString: [String: String] = [:]
        var collided = Set<HydrangeaPathBytes.PathKey>()
        for name in names {
            if let other = byString[name] {
                if !HydrangeaPathBytes.same(other, name) {
                    collided.insert(HydrangeaPathBytes.PathKey(other))
                    collided.insert(HydrangeaPathBytes.PathKey(name))
                }
            } else {
                byString[name] = name
            }
        }
        guard !collided.isEmpty else { return Set(names) }
        let count = collided.count
        let shown = collided.sorted().prefix(2).map { HydrangeaPathBytes.printable($0.path) }.joined(separator: ", ")
        laneListLog.warning("LANELIST \(HydrangeaPathBytes.printable(root), privacy: .public): \(count, privacy: .public) names are the same characters in other bytes; none of them travels (\(shown, privacy: .public))")
        return Set(names.filter { !collided.contains(HydrangeaPathBytes.PathKey($0)) })
    }

    private static func head(_ root: String, _ git: GitRunner) async -> String? {
        guard let result = try? await git.run(["rev-parse", "--verify", "-q", "HEAD"], in: root, timeout: 30),
            result.ok
        else { return nil }
        let sha = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return sha.isEmpty ? nil : sha
    }

    /// The paths `walkListing` finds, failure or not.
    static func walk(
        _ root: String, scope: Set<String>?,
        fileType: (String) -> FileAttributeType? = LaneCapturer.lstatFileType
    ) -> Set<String> {
        var paths: [String] = []
        _ = enumerate(root, scope: scope, fileType: fileType, into: &paths)
        return byteDistinct(paths, root: root)
    }

    /// The listing outside a repository: every file and symlink, `.git/` excluded.
    ///
    /// With a `scope`, a path is tested against it before it is stat'ed, and a subtree that is
    /// neither inside the scope nor on the way to a scope path is never descended into.
    ///
    /// The enumerator skips a directory it cannot open without a word, so each one the walk
    /// descends into is opened first (`openDirectory`, an errno on failure): a root or a directory
    /// that cannot be opened fails the walk rather than leave its files out.
    static func walkListing(
        _ root: String, scope: Set<String>?,
        fileType: (String) -> FileAttributeType? = LaneCapturer.lstatFileType,
        openDirectory: (String) -> Int32? = LaneCapturer.openDirectory
    ) -> Result<Set<String>, LaneListFailure> {
        var paths: [String] = []
        if let failure = enumerate(
            root, scope: scope, fileType: fileType, openDirectory: openDirectory, into: &paths)
        {
            return .failure(failure)
        }
        // h3-sdk-fix-4-p1 (S2-A): canonically equivalent spellings are two files here; neither travels.
        return .success(byteDistinct(paths, root: root))
    }

    /// The errno opening `path` as a directory gives, or nil when it opens.
    static func openDirectory(_ path: String) -> Int32? {
        guard let directory = opendir(path) else { return errno }
        closedir(directory)
        return nil
    }

    /// The type of the entry at `path` as one `lstat(2)` says it, nil when the call fails. The walk
    /// needs only the type: `FileManager.attributesOfItem` also lists and reads every extended
    /// attribute (`listxattr`, `getxattr`) of the entry, which on a busy machine cost more than the
    /// walk itself. Never follows a symlink. Maps `st_mode` as Foundation does (a FIFO or any other
    /// kind is `.typeUnknown`); an alias file is a regular file here, as it is there.
    static func lstatFileType(_ path: String) -> FileAttributeType? {
        var info = stat()
        guard Foundation.lstat(path, &info) == 0 else { return nil }
        switch UInt32(info.st_mode) & UInt32(S_IFMT) {
        case UInt32(S_IFREG): return .typeRegular
        case UInt32(S_IFDIR): return .typeDirectory
        case UInt32(S_IFLNK): return .typeSymbolicLink
        case UInt32(S_IFCHR): return .typeCharacterSpecial
        case UInt32(S_IFBLK): return .typeBlockSpecial
        case UInt32(S_IFSOCK): return .typeSocket
        default: return .typeUnknown
        }
    }

    private static func enumerate(
        _ root: String, scope: Set<String>?, fileType: (String) -> FileAttributeType?,
        openDirectory: (String) -> Int32? = LaneCapturer.openDirectory,
        into result: inout [String]
    ) -> LaneListFailure? {
        let fm = FileManager.default
        let matcher = scope.map(LaneScopeMatcher.init)
        if let code = openDirectory(root) {
            return LaneListFailure(text: "walk cannot open \(root): \(String(cString: strerror(code)))")
        }
        guard let enumerator = fm.enumerator(atPath: root) else {
            return LaneListFailure(text: "walk cannot enumerate \(root)")
        }
        /// A directory the walk will descend into, opened first. Gone (or not a directory after
        /// all) is no failure: it has nothing to list.
        func check(_ relative: String) -> LaneListFailure? {
            guard let code = openDirectory(root + "/" + relative), code != ENOENT, code != ENOTDIR
            else { return nil }
            return LaneListFailure(text: "walk cannot open \(relative): \(String(cString: strerror(code)))")
        }
        while let entry = enumerator.nextObject() as? String {
            // The enumerator hands back bridged paths; compare and hash native ones.
            var next = entry
            next.makeContiguousUTF8()
            // On Darwin, `skipDescendants()` after a regular file ends the rest of that directory's
            // enumeration, so it is only called for a directory.
            if isGitInternal(next) || isExcludedDirectoryName(lastComponent(of: next)) {
                if lstatFileType(root + "/" + next) == .typeDirectory {
                    enumerator.skipDescendants()
                }
                continue
            }
            if let matcher, !matcher.contains(next) {
                if !matcher.isAncestor(next) {
                    if lstatFileType(root + "/" + next) == .typeDirectory {
                        enumerator.skipDescendants()
                    }
                } else if let failure = check(next) {
                    return failure
                }
                continue
            }
            let type = fileType(root + "/" + next)
            if type == .typeDirectory, let failure = check(next) { return failure }
            guard type == .typeRegular || type == .typeSymbolicLink else { continue }
            result.append(next)
        }
        return nil
    }

    static func isGitInternal(_ path: String) -> Bool {
        // H3 (h3-lane-fix-1, S1-1, S1-2): left out of every listing as not part of the tree, never as a failure: a
        // component a folding disk takes for `.git` (`HydrangeaProtectedNames`, git's own rule; `.GIT`, `.git.`,
        // `.g\u{200C}it`, `git~1`, a nested `sub/.git` too), and a component `.nucleic` in any such spelling (where a
        // device keeps its worktrees, lanes, trunk and attachments; a root lane's follower refuses it).
        // h3-sdk-fix-6-r1 (h3-sdk-linux-1's mismatch): `.nucleic` at ANY depth, compared exactly as the root lane's
        // follower compares it (`LaneTreeGate.validated`: `spellsReserved` per component, so `sub/.Nucleic/x` too). It
        // used to be the first component only, so an honest `sub/.nucleic/…` (a nested project's own lanes and
        // worktrees) was sent and then held on every root-lane follower for good. Silent, as git's own internals are.
        // Review sdk-3 S5-5: and a follower's leftover of a rename cycle (`isSwapLeftover`).
        HydrangeaProtectedNames.hasGitComponent(path)
            || HydrangeaProtectedNames.components(path).contains {
                HydrangeaProtectedNames.spellsReserved($0, HydrangeaProtectedNames.nucleicDirectory)
            }
            || isSwapLeftover(path)
    }

    /// h3-sdk-fix-6-r1 (review sdk-3, S5-5): whether a component of `path` is a rename cycle's temporary name
    /// (`swapPrefix` followed by ASCII digits only, compared as bytes). A follower makes such a name between the two
    /// renames of one batch (`batchOrder`); a batch cut between them leaves it as a real file, and a standby promoted
    /// before its next reset would list it and send it on. No writer makes one, so the capture leaves it out. Any
    /// component, not only the last, so git's listing and the disk walk (which skips below a directory it leaves out)
    /// agree.
    static func isSwapLeftover(_ path: String) -> Bool {
        guard path.utf8.contains(0x2E) else { return false }
        let prefix = Array(swapPrefix.utf8)
        return HydrangeaPathBytes.components(path).contains { component in
            let name = Array(component.utf8)
            return name.count > prefix.count && name.starts(with: prefix)
                && name.dropFirst(prefix.count).allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
        }
    }

    /// Directory names a listing's scope and the disk walk leave out wherever they sit in a path:
    /// build output and package caches no lane carries (`.git`, `.build`, `node_modules`,
    /// `.swiftpm`, `DerivedData`). Git's own unscoped listing stays the authority on what is tracked.
    static func isExcludedDirectoryName(_ name: Substring) -> Bool {
        switch name {
        case ".git", ".build", "node_modules", ".swiftpm", "DerivedData": return true
        default: return false
        }
    }

    /// h3-sdk-fix-4-p1 (review 10 S3-3): the last component cut at 0x2F bytes (a `Character` split missed a slash
    /// after a Prepend-ended folder, so `x\u{600}/node_modules` was not seen as excluded).
    private static func lastComponent(of path: String) -> Substring {
        Substring(HydrangeaPathBytes.nonEmptyComponents(path).last ?? path)
    }

    /// Whether any component of the relative `path` is one of `excludedDirectoryNames` (cut at 0x2F bytes).
    public static func isInExcludedDirectory(_ path: String) -> Bool {
        HydrangeaPathBytes.nonEmptyComponents(path).contains { isExcludedDirectoryName(Substring($0)) }
    }

    /// `scope` without the paths inside an excluded directory.
    static func withoutExcludedDirectories(_ scope: Set<String>) -> Set<String> {
        scope.filter { !isInExcludedDirectory($0) }
    }

    // MARK: - Capture

    /// Sets the shadow to the tree as it stands without emitting ops: the owner's starting point
    /// for a new epoch, which followers receive as a reset.
    ///
    /// A degraded listing is refused and the shadow left as it was: a reset from it would tell
    /// every follower to delete what the listing missed. A listed path that cannot be read is
    /// seeded as `LaneEntry.unavailable` and is uncertain.
    ///
    /// `retaining` names paths whose edit is parked (D14): the checkout holds an edit the lane must
    /// not carry, so the disk is not their version. A value is the lane's entry for the path when
    /// it was parked: the shadow takes that entry, uncertain (a reset sends it digest-only, and the
    /// next read of the path streams the edit once it is authorized). A nil value is a file only
    /// the edit created: left out of the seed, and out of every reset.
    @discardableResult
    public mutating func seed(
        _ listing: LaneListing, retaining: [String: LaneEntry?] = [:]
    ) -> LaneSeedOutcome {
        if let reason = listing.degradedReason {
            degradedReason = reason
            // h3-sdk-fix-5-q1 (review sdk-2, S5): the reason may carry git's stderr; escaped and bounded.
            let logRoot = HydrangeaPathBytes.printable(root)
            let logReason = HydrangeaPathBytes.printable(reason, limit: 240)
            laneListLog.warning("LANESEED \(logRoot, privacy: .public) refused: \(logReason, privacy: .public)")
            return .refused(reason)
        }
        degradedReason = nil
        shadow.removeAll()
        chunkHomes.removeAll()
        uncertain.removeAll()
        base = listing.base
        var unreadable: [(String, LaneReadFailure)] = []
        for path in listing.paths.sorted() where !retaining.keys.contains(path) {
            switch read(path, hashing: true) {
            case .absent:
                continue
            case .unreadable(let failure):
                shadow[path] = Shadow(entry: .unavailable, mtime: 0)
                uncertain.insert(path)
                unreadable.append((path, failure))
            case .present(let entry, let mtime, _), .oversized(let entry, let mtime):
                shadow[path] = Shadow(entry: entry, mtime: mtime)
            }
        }
        for (path, laneEntry) in retaining {
            guard let laneEntry else { continue }
            shadow[path] = Shadow(entry: laneEntry, mtime: 0)
            uncertain.insert(path)
        }
        rebuildChunkHomes()
        logUnreadable(unreadable, during: "LANESEED")
        if !retaining.isEmpty {
            let logRoot = HydrangeaPathBytes.printable(root)
            let parkedEditCount = retaining.count
            laneListLog.notice("LANESEED \(logRoot, privacy: .public): \(parkedEditCount) parked edits kept out of the seed")
        }
        return .seeded(partial: Set(unreadable.map(\.0)))
    }

    private func logUnreadable(_ unreadable: [(String, LaneReadFailure)], during stage: String) {
        guard let (first, failure) = unreadable.first else { return }
        // h3-sdk-fix-5-q1 (review sdk-2, S5): the path is an agent's (a listed name); escaped and bounded, as is the
        // failure's text (a `LaneFileError` names the path too).
        let path = HydrangeaPathBytes.printable(first)
        let reason = HydrangeaPathBytes.printable(failure.description, limit: 240)
        let logRoot = HydrangeaPathBytes.printable(root)
        laneListLog.warning("\(stage, privacy: .public) \(logRoot, privacy: .public): \(unreadable.count) paths unreadable, kept as uncertain (first \(path, privacy: .public): \(reason, privacy: .public))")
    }

    /// Diffs disk against the shadow for `listing`'s scope, updates the shadow, and returns the
    /// ops for every real difference.
    ///
    /// `withholding` names paths whose change must not be streamed yet (B5 phase 4: this device
    /// does not hold their implicit lock). They are left exactly as the shadow has them, so the
    /// difference is still there for the capture that finds them authorized.
    ///
    /// A degraded listing captures nothing and leaves the shadow, the chunk homes and the base as
    /// they were. A path is removed only when it is gone from disk: one that cannot be read, or
    /// that the listing left out but is still there, keeps its entry and is uncertain.
    public mutating func capture(
        _ listing: LaneListing, withholding: Set<String> = []
    ) -> LaneCapture {
        if let reason = listing.degradedReason {
            degradedReason = reason
            return LaneCapture()
        }
        degradedReason = nil
        let scope = listing.scope
        let matcher = scope.map(LaneScopeMatcher.init)
        var candidates = listing.paths
        for path in shadow.keys where matcher?.contains(path) ?? true { candidates.insert(path) }
        var capture = LaneCapture()
        var removed: [String: LaneEntry] = [:]
        var written: [(String, LaneEntry, [String: Data])] = []
        var added = Set<String>()
        var unreadable: [(String, LaneReadFailure)] = []
        var unlisted: [String] = []
        let known = Set(chunkHomes.keys)

        for path in candidates.sorted() {
            if withholding.contains(path) { continue }
            let previous = shadow[path]
            let state: LaneRead
            if listing.paths.contains(path) {
                state = read(path, hashing: scope != nil, previous: previous)
            } else if isAbsent(path) {
                state = .absent
            } else {
                // Left out of the listing yet still on disk (ignored since, or a listing that
                // missed it): not proof of a removal.
                uncertain.insert(path)
                unlisted.append(path)
                continue
            }
            let entry: LaneEntry, mtime: TimeInterval, bytes: [String: Data]
            switch state {
            case .absent:
                uncertain.remove(path)
                guard let previous else { continue }
                shadow[path] = nil
                if applied[path] == Self.appliedRemoval {
                    // This host removed it (an apply): not a change to stream back.
                    applied[path] = nil
                    continue
                }
                removed[path] = previous.entry
                continue
            case .unreadable(let failure):
                uncertain.insert(path)
                unreadable.append((path, failure))
                continue
            case .present(let read, let readMtime, let readBytes):
                (entry, mtime, bytes) = (read, readMtime, readBytes)
            case .oversized(let read, let readMtime):
                (entry, mtime, bytes) = (read, readMtime, [:])
            }
            uncertain.remove(path)
            shadow[path] = Shadow(entry: entry, mtime: mtime)
            if let previous, previous.entry.sameContent(as: entry) { continue }
            if applied[path] == entry.digest {
                // This host wrote it (an apply), so it is not a change to stream back.
                applied[path] = nil
                continue
            }
            if previous == nil { added.insert(path) }
            written.append((path, entry, bytes))
        }

        // A removal and an addition with the same content in one capture travel as a rename.
        var renamedTo = Set<String>()
        var renames: [LaneOp] = []
        for (path, entry, _) in written where added.contains(path) && !removed.isEmpty {
            guard let from = removed.first(where: { $0.value.sameContent(as: entry) })?.key
            else { continue }
            removed[from] = nil
            renamedTo.insert(path)
            renames.append(.rename(from: from, to: path))
        }
        // The order one capture's ops travel in (h3-sdk-fix-4-p1, lane review 2 S2-B, S3-D): by dependency
        // (`batchOrder`): an op that frees a name (a delete, a rename's source) travels before one that takes it or
        // needs it as a directory, names compared as the follower's volume may fold them; otherwise renames first,
        // then deletes, as before; writes and links last. A cycle of renames goes through a temporary name.
        let shadowNow = shadow
        // h3-sdk-fix-5-q1 (review sdk-2, B-5): the cycle's temporary name is chosen against the FOLDED names of the tree
        // (`foldKey`, as a case- or normalisation-insensitive follower compares them), so it never lands on a lane file
        // that differs from it only in case or normal form (a Linux writer's `.HYDRANGEA-SWAP-1`, which an APFS
        // follower's rename would replace). Folded only when a cycle asks (rare): a capture without one pays nothing.
        var foldedTaken: Set<String>?
        capture.ops.append(contentsOf: Self.batchOrder(
            renames: renames.compactMap { op -> (from: String, to: String)? in
                if case .rename(let from, let to) = op { return (from, to) }
                return nil
            },
            deletes: removed.keys.sorted(),
            isTaken: { candidate in
                let keys = foldedTaken ?? Self.foldedNames(shadowNow.keys).union(Self.foldedNames(listing.paths))
                foldedTaken = keys
                return keys.contains(Self.foldKey(candidate))
            }))
        for (path, entry, bytes) in written where !renamedTo.contains(path) {
            capture.ops.append(entry.op(at: path))
            for (id, chunk) in bytes {
                capture.chunks[id] = chunk
                if !known.contains(id) { capture.newChunks[id] = chunk }
            }
        }
        // A new path that could not be read and is gone (or out of the listing) since.
        uncertain = uncertain.filter {
            shadow[$0] != nil || listing.paths.contains($0) || !(matcher?.contains($0) ?? true)
        }
        rebuildChunkHomes()
        logUnreadable(unreadable, during: "LANECAPTURE")
        if let first = unlisted.first {
            // h3-sdk-fix-5-q1 (review sdk-2, S5): an agent's path; escaped and bounded.
            let logRoot = HydrangeaPathBytes.printable(root)
            let unlistedPathCount = unlisted.count
            let firstUnlistedPath = HydrangeaPathBytes.printable(first)
            laneListLog.notice("LANECAPTURE \(logRoot, privacy: .public): \(unlistedPathCount) shadow paths left out of the listing still exist, kept as uncertain (first \(firstUnlistedPath, privacy: .public))")
        }
        if listing.base != base, let next = listing.base {
            base = next
            capture.ops.append(.base(commit: next))
        }
        return capture
    }

    /// Whether `path` is gone as `lstat` tells it: no such path (`ENOENT`, `ENOTDIR`), or no longer
    /// a file or symlink. Any other answer, an error included, is not proof.
    private func isAbsent(_ path: String) -> Bool {
        // Review SF2: a name `read` takes as absent is absent here too.
        guard Self.isSafeListedPath(path), parentsAreRealDirectories(path) else { return true }
        do {
            let status = try fileSystem.lstat(root + "/" + path)
            return status.kind == .directory || status.kind == .other
        } catch let error as LaneFileError {
            return error.code == ENOENT || error.code == ENOTDIR
        } catch {
            return false
        }
    }

    /// The paths `capture(listing)` would emit an op for, without changing the shadow: real
    /// differences only, an apply echo not among them. Phase 4 asks the implicit locks about
    /// exactly these before anything is streamed.
    /// Judged as `capture` judges: a degraded listing, an unreadable path, and a path left out of
    /// the listing but still on disk change nothing.
    public func changedPaths(_ listing: LaneListing) -> Set<String> {
        if listing.degradedReason != nil { return [] }
        let scope = listing.scope
        let matcher = scope.map(LaneScopeMatcher.init)
        var candidates = listing.paths
        for path in shadow.keys where matcher?.contains(path) ?? true { candidates.insert(path) }
        var changed = Set<String>()
        for path in candidates {
            let previous = shadow[path]
            let state: LaneRead
            if listing.paths.contains(path) {
                state = read(path, hashing: scope != nil, previous: previous)
            } else if isAbsent(path) {
                state = .absent
            } else {
                continue
            }
            let entry: LaneEntry
            switch state {
            case .absent:
                if previous != nil, applied[path] != Self.appliedRemoval { changed.insert(path) }
                continue
            case .unreadable:
                continue
            case .present(let read, _, _), .oversized(let read, _):
                entry = read
            }
            if let previous, previous.entry.sameContent(as: entry) { continue }
            if applied[path] == entry.digest { continue }
            changed.insert(path)
        }
        return changed
    }

    /// Records that this host itself wrote `digest` at `path` (a lane apply), so the next capture
    /// that sees it does not stream it back (echo suppression).
    public mutating func noteApplied(path: String, digest: String) {
        applied[path] = digest
    }

    /// Records that this host itself removed `path` (a lane apply).
    public mutating func noteAppliedRemoval(path: String) {
        applied[path] = Self.appliedRemoval
    }

    private static let appliedRemoval = ""

    /// The bytes of a chunk the shadow names, re-read from the file that holds it; nil when no
    /// current file does (the publisher then resets the follower), or the file is now over
    /// `maxFileBytes` (never loaded to look).
    public func chunkBytes(_ id: String) -> Data? {
        guard let path = chunkHomes[id],
            let status = try? fileSystem.lstat(root + "/" + path), status.size <= maxFileBytes,
            case .present(_, _, let bytes) = read(path, hashing: true)
        else { return nil }
        return bytes[id]
    }

    /// Whether the only path that names chunk `id` is uncertain: its bytes may be unreadable for
    /// now, and a follower missing it keeps its own copy rather than being reset.
    public func isUncertain(chunk id: String) -> Bool {
        chunkHomes[id].map(uncertain.contains) ?? false
    }

    /// A chunk named by a readable path and an uncertain one is homed at the readable one.
    private mutating func rebuildChunkHomes() {
        chunkHomes.removeAll(keepingCapacity: true)
        for (path, shadow) in shadow {
            for id in shadow.entry.chunks ?? [] {
                if let home = chunkHomes[id], !uncertain.contains(home) { continue }
                chunkHomes[id] = path
            }
        }
    }

    /// One path as `read` found it.
    private enum LaneRead {
        /// A file or symlink, with the bytes of each of its chunks (none when reused unread).
        case present(LaneEntry, TimeInterval, [String: Data])
        /// No such path (`ENOENT`, `ENOTDIR`), or a directory, FIFO or socket now.
        case absent
        /// There, but not readable now: the shadow keeps what it had.
        case unreadable(LaneReadFailure)
        /// A file over `maxFileBytes`: a digest-only entry, hashed as a stream.
        case oversized(LaneEntry, TimeInterval)
    }

    /// One path as it is on disk, through raw `lstat` (an errno tells gone from unreadable). With
    /// `hashing` false, an unchanged size and mtime reuse the previous entry without a read,
    /// unless the path is uncertain.
    private func read(_ path: String, hashing: Bool, previous: Shadow? = nil) -> LaneRead {
        // H3 (review SF2): the names come from git's listing of the lane's index, which an agent can write. A name with
        // an empty, `.`, `..` or `.git` component, or one below a component that is not a real directory (a link to a
        // folder outside the lane), is absent: nothing outside the lane is ever read into the stream.
        guard Self.isSafeListedPath(path), parentsAreRealDirectories(path) else { return .absent }
        let full = root + "/" + path
        let status: LaneFileStatus
        do {
            status = try fileSystem.lstat(full)
        } catch {
            return Self.failed(error)
        }
        switch status.kind {
        case .symlink:
            let target: String
            do {
                target = try fileSystem.readlink(full)
            } catch {
                return Self.failed(error)
            }
            let entry = LaneEntry(
                kind: .symlink, size: UInt64(target.utf8.count),
                digest: HydrangeaLaneKey.digest(Data(target.utf8)), target: target)
            return .present(entry, status.mtime, [:])
        case .regular:
            if status.dataless { return .unreadable(.dataless) }
            let executable = status.permissions & 0o111 != 0
            if !hashing, let previous, !uncertain.contains(path), !previous.entry.isUnavailable,
                previous.entry.kind == .file, previous.entry.size == status.size,
                previous.mtime == status.mtime, previous.entry.executable == executable,
                previous.mtime < previous.seenAt - Self.racyWindow
            {
                return .present(previous.entry, status.mtime, [:])
            }
            return load(full, status: status, executable: executable, relative: path)
        case .directory, .other:
            return .absent
        }
    }

    /// Review SF2: a relative path whose every component is a name (no empty, `.`, `..` or `.git` component).
    private static func isSafeListedPath(_ path: String) -> Bool {
        // H3 (h3-lane-fix-1, S1-1): `.git` in any spelling a folding disk takes for it (`HydrangeaProtectedNames`, the
        // replica gate's own rule), so the capture never emits a path a follower refuses by name. `.nucleic` is left
        // out of the listing instead (`isGitInternal`), since a name refused here reads as absent.
        // Cut at `/` bytes, as the kernel and the replica's gate cut it. h3-sdk-fix-4-p1 (lane review 2, S3-B): the
        // refusal of a path that `split(separator: "/")` cuts elsewhere is gone: every walk of this file now cuts at
        // bytes too (`parentsAreRealDirectories`, `openListed`), so a name that begins with a combining mark, or one
        // that ends with a Prepend code point, is an ordinary lane path, as the replica already took it.
        guard !path.isEmpty, path.utf8.first != UInt8(ascii: "/"), !path.utf8.contains(0) else { return false }
        return !HydrangeaProtectedNames.components(path).contains {
            $0.isEmpty || $0 == "." || $0 == ".." || HydrangeaProtectedNames.isGitDirectory($0)
        }
    }

    /// Review SF2: every directory component of `path` below the root is a real directory by `lstat` (through the
    /// file-system seam), never a link.
    private func parentsAreRealDirectories(_ path: String) -> Bool {
        var prefix = root
        // h3-sdk-fix-4-p1: cut at 0x2F bytes (`HydrangeaPathBytes`), never by `Character`.
        for component in HydrangeaPathBytes.components(path).dropLast() {
            prefix += "/" + component
            guard let status = try? fileSystem.lstat(prefix), status.kind == .directory else { return false }
        }
        return true
    }

    /// Review SF2, the open itself: on the real file system the file is opened by a descriptor walk from the root, each
    /// directory component `O_DIRECTORY | O_NOFOLLOW` relative to the last and the file `O_NOFOLLOW | O_NONBLOCK`, so a
    /// component swapped for a link after the `lstat`s above fails the open (`ELOOP`/`ENOTDIR`); the descriptor must be
    /// the regular file the `lstat` saw. Any other file system (the tests' fault seam; the node's seed through a lane
    /// folder held open, `LaneHeldTree`, which opens through its own held descriptors) opens through it.
    private func openListed(_ full: String, relative: String) throws -> any LaneFileReader {
        #if os(Windows)
        return try fileSystem.open(full)
        #else
        guard fileSystem is LiveLaneFileSystem else { return try fileSystem.open(full) }
        func failure(_ operation: String) -> LaneFileError { LaneFileError(code: errno, operation: operation, path: full) }
        var directory = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw failure("open") }
        // h3-sdk-fix-4-p1: cut at 0x2F bytes, as the kernel cuts (a `Character` split kept `l/\u{301}x` whole).
        let parts = HydrangeaPathBytes.components(relative)
        guard !parts.isEmpty, parts.allSatisfy({ HydrangeaPathBytes.isComponent($0) }) else {
            _ = close(directory)
            throw LaneFileError(code: ENOENT, operation: "open", path: full)
        }
        for part in parts.dropLast() {
            let next = openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let saved = errno
            _ = close(directory)
            guard next >= 0 else { throw LaneFileError(code: saved == ELOOP ? ENOTDIR : saved, operation: "open", path: full) }
            directory = next
        }
        defer { _ = close(directory) }
        // Review 2 S5-9: `O_NOCTTY` too, as the replica's `openRegular` (a terminal never becomes the controlling one).
        let file = openat(
            directory, parts[parts.count - 1], O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_NOCTTY | O_CLOEXEC)
        guard file >= 0 else { throw failure("open") }
        var info = stat()
        guard fstat(file, &info) == 0, UInt32(info.st_mode) & UInt32(S_IFMT) == UInt32(S_IFREG) else {
            _ = close(file)
            throw LaneFileError(code: ENOENT, operation: "open", path: full)
        }
        return LiveLaneFileReader(fd: file, path: full)
        #endif
    }

    /// A regular file's content, read in pieces of at most `readPieceBytes` and hashed as it
    /// streams. Bytes are kept only while the file stays within `maxFileBytes`: one `lstat` says
    /// is larger is never held, and one that grows past the cap while read is dropped and
    /// described by digest only.
    private func load(_ full: String, status: LaneFileStatus, executable: Bool, relative: String) -> LaneRead {
        let reader: any LaneFileReader
        do {
            reader = try openListed(full, relative: relative)
        } catch {
            return Self.failed(error)
        }
        defer { reader.close() }
        var digest = HydrangeaLaneKey.StreamingDigest()
        var data: Data? = status.size > maxFileBytes ? nil : Data(capacity: Int(status.size))
        var total: UInt64 = 0
        while true {
            let piece: Data
            do {
                piece = try reader.read(upTo: Self.readPieceBytes)
            } catch {
                return Self.failed(error)
            }
            if piece.isEmpty { break }
            total += UInt64(piece.count)
            digest.update(piece)
            if data != nil {
                if total > maxFileBytes { data = nil } else { data?.append(piece) }
            }
        }
        // Truncated since the lstat, or a read that stopped early: not what is there.
        if total < status.size {
            return .unreadable(.shortRead(expected: status.size, read: total))
        }
        guard let data else {
            let entry = LaneEntry(
                kind: .file, executable: executable, size: total, digest: digest.finalize())
            return .oversized(entry, status.mtime)
        }
        let pieces = cut(data)
        let entry = LaneEntry(
            kind: .file, executable: executable, size: total, digest: digest.finalize(),
            chunks: pieces.map(\.0))
        var bytes: [String: Data] = [:]
        for (id, chunk) in pieces { bytes[id] = chunk }
        return .present(entry, status.mtime, bytes)
    }

    private static func failed(_ error: any Error) -> LaneRead {
        guard let error = error as? LaneFileError else { return .unreadable(.other("\(error)")) }
        switch error.code {
        case ENOENT, ENOTDIR: return .absent
        default: return .unreadable(.errno(error.code))
        }
    }

    // MARK: - One batch's order (h3-sdk-fix-4-p1, lane review 2 S2-B, S3-D)

    /// The name a cycle of renames parks a source under, in the source's own folder, with a number no listed or
    /// shadowed path has (`isTaken`). Never the replica's own temporary prefix (`.lane-`).
    static let swapPrefix = ".hydrangea-swap-"

    /// The renames and deletes of one capture in the order a follower can apply them one by one against its tree as it
    /// was before the batch: an op that FREES a name (a delete; a rename's source) travels before an op that TAKES a
    /// name related to it (a rename's destination): the same name, a proper ancestor of it (a file or link there must
    /// go before the name can be a directory: `rm l; mkdir l; mv a l/a`, or `mv l m; mkdir l; mv a l/a`), or a path
    /// below it (a directory must be emptied before the name can be a file: `rm -r d; mv y d`). Names are compared as
    /// the follower's volume may fold them (`foldKey`: a case-only or normal-form difference is the same name, so
    /// `rm l; mkdir L; mv a L/a` orders too). Where nothing requires otherwise the old order holds: renames by
    /// destination, then deletes, sorted (a rename into a directory whose other files the batch deletes lands before
    /// the follower prunes that directory). Writes and links take names and free none, so they always come after
    /// everything returned here. Deletes free names and take none, so they never wait.
    ///
    /// A cycle (two renames each taking a name the other frees, possible only through folding: `mv x Y; mv y X` from a
    /// Linux writer to a case-insensitive follower) is broken through a temporary name in the source's folder:
    /// `rename(s → <folder>/.hydrangea-swap-<n>)` first, `rename(that → t)` later. The wire format (`LaneOp.rename`) allows
    /// any name; the follower holds the temporary entry for the length of the batch only.
    ///
    /// Safety never depends on this order: the replica checks every op on its own against its disk as it is.
    static func batchOrder(
        renames: [(from: String, to: String)], deletes: [String], isTaken: (String) -> Bool
    ) -> [LaneOp] {
        enum Free { case delete(Int), rename(Int) }
        var freedAt: [String: [Free]] = [:]
        var freedBelow: [String: [Free]] = [:]
        func noteFree(_ path: String, _ free: Free) {
            let key = foldKey(path)
            freedAt[key, default: []].append(free)
            for ancestor in HydrangeaPathBytes.ancestors(key) { freedBelow[ancestor, default: []].append(free) }
        }
        for (index, path) in deletes.enumerated() { noteFree(path, .delete(index)) }
        for (index, rename) in renames.enumerated() { noteFree(rename.from, .rename(index)) }
        // h3-sdk-fix-5-q1 (review sdk-2, B-5): every name the batch itself frees or takes, folded: a temporary name equal
        // to one of them once folded would meet it on a folding follower (a delete of `.HYDRANGEA-SWAP-1` there has not
        // run yet when the cycle parks a source).
        var batchKeys = Set(freedAt.keys)
        for rename in renames { batchKeys.insert(foldKey(rename.to)) }

        var ops: [LaneOp] = []
        var deleteDone = [Bool](repeating: false, count: deletes.count)
        enum Visit { case new, onStack, done }
        var visit = [Visit](repeating: .new, count: renames.count)
        /// Where a rename's source stands now (its own path, or the temporary name a cycle parked it under).
        var source = renames.map(\.from)
        var swaps = 0
        func swapName(for path: String) -> String {
            let folder = HydrangeaPathBytes.parent(path).map { $0 + "/" } ?? ""
            while true {
                swaps += 1
                let candidate = folder + swapPrefix + String(swaps)
                if !batchKeys.contains(foldKey(candidate)), !isTaken(candidate) { return candidate }
            }
        }
        func prerequisites(of index: Int) -> [Free] {
            let key = foldKey(renames[index].to)
            var found = freedAt[key] ?? []
            for ancestor in HydrangeaPathBytes.ancestors(key) { found += freedAt[ancestor] ?? [] }
            found += freedBelow[key] ?? []
            return found
        }
        func emitDelete(_ index: Int) {
            guard !deleteDone[index] else { return }
            deleteDone[index] = true
            ops.append(.delete(path: deletes[index]))
        }
        // Depth first; each rename is entered once, so the recursion is at most as deep as the longest chain of renames
        // each waiting on the next (one per folder level or per name in honest batches).
        func emitRename(_ index: Int) {
            guard visit[index] == .new else { return }
            visit[index] = .onStack
            for free in prerequisites(of: index) {
                switch free {
                case .delete(let other):
                    emitDelete(other)
                case .rename(let other) where other != index:
                    switch visit[other] {
                    case .new:
                        emitRename(other)
                    case .onStack:
                        // A cycle: `other` waits for this one. Its source moves out of the way now; `other` later moves
                        // it from there. Only once per rename (its source then no longer holds the name).
                        if HydrangeaPathBytes.same(source[other], renames[other].from) {
                            let parked = swapName(for: renames[other].from)
                            ops.append(.rename(from: renames[other].from, to: parked))
                            source[other] = parked
                        }
                    case .done:
                        break
                    }
                case .rename:
                    break
                }
            }
            ops.append(.rename(from: source[index], to: renames[index].to))
            visit[index] = .done
        }
        let byDestination = renames.indices.sorted {
            renames[$0].to.utf8.lexicographicallyPrecedes(renames[$1].to.utf8)
        }
        for index in byDestination { emitRename(index) }
        for index in deletes.indices { emitDelete(index) }
        return ops
    }

    /// A path as the follower's volume may compare it: ASCII paths lowercased byte by byte (cheap, and what every
    /// folding volume does to them); others folded per component (`HydrangeaPathBytes.fold`: canonical decomposition
    /// and case folding), joined at 0x2F. Over-folding only adds an ordering edge.
    /// h3-sdk-fix-6-r1: the package's one path fold key (`HydrangeaPathBytes.foldKey`, the same body moved there), so the
    /// replica's key guard compares exactly as this order does.
    static func foldKey(_ path: String) -> String {
        HydrangeaPathBytes.foldKey(path)
    }

    /// h3-sdk-fix-5-q1 (review sdk-2, B-5): `names` as a folding follower may compare them (`foldKey`).
    static func foldedNames<S: Sequence>(_ names: S) -> Set<String> where S.Element == String {
        Set(names.map { foldKey($0) })
    }

    /// `data` cut into keyed chunks, in order.
    func cut(_ data: Data) -> [(String, Data)] {
        guard !data.isEmpty else { return [] }
        if data.count <= Self.wholeFileBytes { return [(key.chunkID(data), data)] }
        return HydrangeaChunker.chunks(of: data).map { range in
            let chunk = data.subdata(in: range)
            return (key.chunkID(chunk), chunk)
        }
    }
}

/// Why a `git ls-files` listing did not succeed, for the one line that names the fallback.
struct LaneListFailure: Error {
    let text: String
}

/// Whether a path is inside a watcher scope: the path is a scope entry or lies under one. The
/// entries are a set and a path is tested through its own ancestors, so a test costs the path's
/// depth, not the scope's size.
struct LaneScopeMatcher: Sendable {
    private let entries: Set<String>
    /// Every proper ancestor directory of an entry: where a walk must keep descending.
    private let ancestors: Set<String>

    init(_ scope: Set<String>) {
        entries = scope
        var ancestors = Set<String>()
        for entry in scope {
            Self.forEachPrefix(of: entry) { ancestors.insert($0); return false }
        }
        self.ancestors = ancestors
    }

    /// The same answer as `scope.contains { path == $0 || path.hasPrefix($0 + "/") }`.
    func contains(_ path: String) -> Bool {
        if entries.isEmpty { return false }
        if entries.contains(path) { return true }
        return Self.forEachPrefix(of: path) { entries.contains($0) }
    }

    /// Whether `path` is a proper ancestor directory of some entry.
    func isAncestor(_ path: String) -> Bool { ancestors.contains(path) }

    /// Calls `body` with each prefix of `path` that ends before a `/`, shortest first, stopping at
    /// the first `true`. h3-sdk-fix-4-p1 (review 10 S3-3): cut at 0x2F BYTES, as the kernel and the listing cut; a
    /// `Character` walk missed a slash merged with a mark or a Prepend code point, so a scoped capture left out a path
    /// the full listing shows. The empty prefix before a leading `/` is offered too (h3-sdk-int-2, supervisor's
    /// decision): `HydrangeaPathBytes.ancestors` skips it, and without it an entry `""` stopped covering `/a`.
    @discardableResult
    private static func forEachPrefix(of path: String, _ body: (String) -> Bool) -> Bool {
        if path.utf8.first == HydrangeaPathBytes.slash, body("") { return true }
        for prefix in HydrangeaPathBytes.ancestors(path) where body(prefix) { return true }
        return false
    }
}

/// An async counting semaphore bounding how many lane listings run at once: each is a git
/// process, plus a disk walk when git cannot answer, and one per served lane at the same moment
/// can occupy every core. Waiters are served first come, first served.
public actor LaneCaptureGate {
    /// The gate the node's lane captures share.
    public static let shared = LaneCaptureGate(limit: 3)

    public let limit: Int
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    /// The most captures that ever ran together. Read by tests.
    public private(set) var peak = 0

    public init(limit: Int) { self.limit = max(1, limit) }

    /// Runs `body` once fewer than `limit` others are running.
    public func run<T: Sendable>(_ body: @Sendable () async -> T) async -> T {
        if running >= limit {
            // A finishing run hands its slot straight to the head waiter.
            await withCheckedContinuation { waiting.append($0) }
        } else {
            running += 1
        }
        peak = max(peak, running)
        let result = await body()
        if waiting.isEmpty { running -= 1 } else { waiting.removeFirst().resume() }
        return result
    }
}
