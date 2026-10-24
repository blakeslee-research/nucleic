import Foundation
import HydrangeaCore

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
    public var paths: Set<String>
    /// The tree's HEAD, or nil outside a repository or on an unborn branch.
    public var base: String?
    /// The watcher's changed paths this listing was narrowed to; nil for a whole-tree scan.
    public var scope: Set<String>?

    public init(paths: Set<String>, base: String?, scope: Set<String>?) {
        self.paths = paths
        self.base = base
        self.scope = scope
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
///   digest only (`write(..., chunks: nil)`).
/// - A path removed and another added with the same content in one capture is a `rename`.
/// - A change whose content equals what this host last applied to the path is an echo: the
///   shadow takes it, and no op is emitted.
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

    public let root: String
    public let key: HydrangeaLaneKey
    public var maxFileBytes: UInt64
    private(set) var shadow: [String: Shadow] = [:]
    public private(set) var base: String?
    /// Which path holds each chunk the shadow names, so a chunk a follower lost can be re-read.
    private var chunkHomes: [String: String] = [:]
    private var applied: [String: String] = [:]

    public init(root: String, key: HydrangeaLaneKey, maxFileBytes: UInt64 = defaultMaxFileBytes) {
        self.root = root
        self.key = key
        self.maxFileBytes = maxFileBytes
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
    /// What one listing may spend in git before it falls back.
    static let gitListTimeout: TimeInterval = 120

    /// Lists the tree, narrowed to `scope` (watcher paths, relative) when given.
    ///
    /// A scope is handed to git in chunks of `pathspecChunkBytes`. A scope too large for
    /// `maxPathspecChunks`, or a git failure, falls back to one unscoped `git ls-files` filtered
    /// in memory; only a failure of that too (not a repository) walks the disk.
    public static func list(
        root: String, scope: Set<String>? = nil, git: GitRunner = GitRunner()
    ) async -> LaneListing {
        var narrowed: [String] = []
        if let scope {
            narrowed = scope.filter { !$0.isEmpty }.sorted()
            if narrowed.isEmpty { return LaneListing(paths: [], base: await head(root, git), scope: scope) }
        }
        let paths: Set<String>
        if let listed = await gitListing(root, scope: scope, narrowed: narrowed, git: git) {
            paths = listed
        } else {
            paths = walk(root, scope: scope)
        }
        return LaneListing(paths: paths, base: await head(root, git), scope: scope)
    }

    private static let lsFilesArguments = ["ls-files", "-z", "--cached", "--others", "--exclude-standard"]

    /// The listing git gives, or nil when it can give none.
    private static func gitListing(
        _ root: String, scope: Set<String>?, narrowed: [String], git: GitRunner
    ) async -> Set<String>? {
        guard let scope else {
            switch await lsFiles(lsFilesArguments, in: root, git: git) {
            case .success(let paths): return paths
            case .failure(let reason):
                laneListLog.warning("LANELIST ls-files failed (\(reason.text, privacy: .public)); walking \(root, privacy: .public)")
                return nil
            }
        }
        let chunks = pathspecChunks(narrowed)
        var fallback = ""
        if chunks.count > maxPathspecChunks {
            fallback = "scope of \(narrowed.count) paths needs \(chunks.count) pathspec chunks (cap \(maxPathspecChunks))"
        } else {
            var union = Set<String>()
            let deadline = Date().addingTimeInterval(gitListTimeout)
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
            if fallback.isEmpty { return union }
        }
        switch await lsFiles(lsFilesArguments, in: root, git: git) {
        case .success(let all):
            laneListLog.notice("LANELIST \(fallback, privacy: .public); filtered an unscoped ls-files of \(root, privacy: .public)")
            let matcher = LaneScopeMatcher(scope)
            return all.filter { matcher.contains($0) }
        case .failure(let reason):
            laneListLog.warning("LANELIST \(fallback, privacy: .public); unscoped ls-files failed too (\(reason.text, privacy: .public)); walking \(root, privacy: .public)")
            return nil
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
            let result = try await git.run(args, in: root, timeout: timeout)
            guard result.ok else {
                let detail = result.stderr.split(separator: "\n").first.map(String.init) ?? ""
                return .failure(LaneListFailure(text: "exit \(result.status) \(detail)"))
            }
            return .success(Set(result.stdout.split(separator: "\0").map(String.init).filter {
                !$0.isEmpty && !isGitInternal($0)
            }))
        } catch {
            return .failure(LaneListFailure(text: "\(error)"))
        }
    }

    private static func head(_ root: String, _ git: GitRunner) async -> String? {
        guard let result = try? await git.run(["rev-parse", "--verify", "-q", "HEAD"], in: root, timeout: 30),
            result.ok
        else { return nil }
        let sha = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return sha.isEmpty ? nil : sha
    }

    /// The listing outside a repository: every file and symlink, `.git/` excluded.
    ///
    /// With a `scope`, a path is tested against it before it is stat'ed, and a subtree that is
    /// neither inside the scope nor on the way to a scope path is never descended into.
    static func walk(
        _ root: String, scope: Set<String>?,
        fileType: (String) -> FileAttributeType? = { path in
            (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
        }
    ) -> Set<String> {
        let fm = FileManager.default
        let matcher = scope.map(LaneScopeMatcher.init)
        var result = Set<String>()
        guard let enumerator = fm.enumerator(atPath: root) else { return result }
        while let entry = enumerator.nextObject() as? String {
            // The enumerator hands back bridged paths; compare and hash native ones.
            var next = entry
            next.makeContiguousUTF8()
            // On Darwin, `skipDescendants()` after a regular file ends the rest of that directory's
            // enumeration, so it is only called for a directory.
            if isGitInternal(next) {
                if enumerator.fileAttributes?[.type] as? FileAttributeType == .typeDirectory {
                    enumerator.skipDescendants()
                }
                continue
            }
            if let matcher, !matcher.contains(next) {
                if !matcher.isAncestor(next),
                    enumerator.fileAttributes?[.type] as? FileAttributeType == .typeDirectory
                {
                    enumerator.skipDescendants()
                }
                continue
            }
            let type = fileType(root + "/" + next)
            guard type == .typeRegular || type == .typeSymbolicLink else { continue }
            result.insert(next)
        }
        return result
    }

    static func isGitInternal(_ path: String) -> Bool {
        path == ".git" || path.hasPrefix(".git/") || path.contains("/.git/")
    }

    // MARK: - Capture

    /// Sets the shadow to the tree as it stands without emitting ops: the owner's starting point
    /// for a new epoch, which followers receive as a reset.
    public mutating func seed(_ listing: LaneListing) {
        shadow.removeAll()
        chunkHomes.removeAll()
        base = listing.base
        for path in listing.paths.sorted() {
            guard let (entry, mtime, _) = read(path, hashing: true) else { continue }
            shadow[path] = Shadow(entry: entry, mtime: mtime)
            for id in entry.chunks ?? [] { chunkHomes[id] = path }
        }
    }

    /// Diffs disk against the shadow for `listing`'s scope, updates the shadow, and returns the
    /// ops for every real difference.
    ///
    /// `withholding` names paths whose change must not be streamed yet (B5 phase 4: this device
    /// does not hold their implicit lock). They are left exactly as the shadow has them, so the
    /// difference is still there for the capture that finds them authorized.
    public mutating func capture(
        _ listing: LaneListing, withholding: Set<String> = []
    ) -> LaneCapture {
        let scope = listing.scope
        let matcher = scope.map(LaneScopeMatcher.init)
        var candidates = listing.paths
        for path in shadow.keys where matcher?.contains(path) ?? true { candidates.insert(path) }
        var capture = LaneCapture()
        var removed: [String: LaneEntry] = [:]
        var written: [(String, LaneEntry, [String: Data])] = []
        var added = Set<String>()
        let known = Set(chunkHomes.keys)

        for path in candidates.sorted() {
            if withholding.contains(path) { continue }
            let previous = shadow[path]
            let listed = listing.paths.contains(path)
            guard listed, let (entry, mtime, bytes) = read(
                path, hashing: scope != nil, previous: previous)
            else {
                if let previous {
                    shadow[path] = nil
                    if applied[path] == Self.appliedRemoval {
                        // This host removed it (an apply): not a change to stream back.
                        applied[path] = nil
                        continue
                    }
                    removed[path] = previous.entry
                }
                continue
            }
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
        for (path, entry, _) in written where added.contains(path) && !removed.isEmpty {
            guard let from = removed.first(where: { $0.value.sameContent(as: entry) })?.key
            else { continue }
            removed[from] = nil
            renamedTo.insert(path)
            capture.ops.append(.rename(from: from, to: path))
        }
        for path in removed.keys.sorted() { capture.ops.append(.delete(path: path)) }
        for (path, entry, bytes) in written where !renamedTo.contains(path) {
            capture.ops.append(entry.op(at: path))
            for (id, chunk) in bytes {
                capture.chunks[id] = chunk
                if !known.contains(id) { capture.newChunks[id] = chunk }
            }
        }
        rebuildChunkHomes()
        if listing.base != base, let next = listing.base {
            base = next
            capture.ops.append(.base(commit: next))
        }
        return capture
    }

    /// The paths `capture(listing)` would emit an op for, without changing the shadow: real
    /// differences only, an apply echo not among them. Phase 4 asks the implicit locks about
    /// exactly these before anything is streamed.
    public func changedPaths(_ listing: LaneListing) -> Set<String> {
        let scope = listing.scope
        let matcher = scope.map(LaneScopeMatcher.init)
        var candidates = listing.paths
        for path in shadow.keys where matcher?.contains(path) ?? true { candidates.insert(path) }
        var changed = Set<String>()
        for path in candidates {
            let previous = shadow[path]
            guard listing.paths.contains(path),
                let (entry, _, _) = read(path, hashing: scope != nil, previous: previous)
            else {
                if previous != nil, applied[path] != Self.appliedRemoval { changed.insert(path) }
                continue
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
    /// current file does (the publisher then resets the follower).
    public func chunkBytes(_ id: String) -> Data? {
        guard let path = chunkHomes[id],
            let data = FileManager.default.contents(atPath: root + "/" + path)
        else { return nil }
        for (chunkID, bytes) in cut(data) where chunkID == id { return bytes }
        return nil
    }

    private mutating func rebuildChunkHomes() {
        chunkHomes.removeAll(keepingCapacity: true)
        for (path, shadow) in shadow {
            for id in shadow.entry.chunks ?? [] where chunkHomes[id] == nil { chunkHomes[id] = path }
        }
    }

    /// One path as it is on disk, or nil when it is gone or is not a file or symlink. With
    /// `hashing` false, an unchanged size and mtime reuse the previous entry without a read.
    private func read(
        _ path: String, hashing: Bool, previous: Shadow? = nil
    ) -> (LaneEntry, TimeInterval, [String: Data])? {
        let full = root + "/" + path
        let fm = FileManager.default
        guard let attributes = try? fm.attributesOfItem(atPath: full),
            let type = attributes[.type] as? FileAttributeType
        else { return nil }
        let mtime = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        switch type {
        case .typeSymbolicLink:
            guard let target = try? fm.destinationOfSymbolicLink(atPath: full) else { return nil }
            let entry = LaneEntry(
                kind: .symlink, size: UInt64(target.utf8.count),
                digest: HydrangeaLaneKey.digest(Data(target.utf8)), target: target)
            return (entry, mtime, [:])
        case .typeRegular:
            let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0o644
            let executable = permissions & 0o111 != 0
            if !hashing, let previous, previous.entry.kind == .file, previous.entry.size == size,
                previous.mtime == mtime, previous.entry.executable == executable,
                previous.mtime < previous.seenAt - Self.racyWindow
            {
                return (previous.entry, mtime, [:])
            }
            guard let data = fm.contents(atPath: full) else { return nil }
            let digest = HydrangeaLaneKey.digest(data)
            if UInt64(data.count) > maxFileBytes {
                let entry = LaneEntry(
                    kind: .file, executable: executable, size: UInt64(data.count), digest: digest)
                return (entry, mtime, [:])
            }
            let pieces = cut(data)
            let entry = LaneEntry(
                kind: .file, executable: executable, size: UInt64(data.count), digest: digest,
                chunks: pieces.map(\.0))
            var bytes: [String: Data] = [:]
            for (id, chunk) in pieces { bytes[id] = chunk }
            return (entry, mtime, bytes)
        default:
            return nil
        }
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
    /// the first `true`. Splits on characters, as `hasPrefix` compares them.
    @discardableResult
    private static func forEachPrefix(of path: String, _ body: (String) -> Bool) -> Bool {
        var index = path.startIndex
        while index < path.endIndex {
            if path[index] == "/" && body(String(path[..<index])) { return true }
            index = path.index(after: index)
        }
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
