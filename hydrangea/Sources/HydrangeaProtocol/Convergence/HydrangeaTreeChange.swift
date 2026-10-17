import Foundation

/// One change a file watcher saw under a watched tree (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md
/// §3.1). Pure value: the platform sources in `HydrangeaHostSensing` produce it and the node's
/// capture loop consumes it, so the node never touches the OS.
public struct HydrangeaTreeChange: Sendable, Hashable {
    public enum Kind: String, Sendable, Hashable {
        case created
        case modified
        case removed
        /// A path moved. `path` is the side the watcher reported; a source that sees both sides
        /// reports two changes.
        case renamed
        /// The watcher lost events (a kernel queue overflowed, a watch was dropped): anything
        /// under the root may have changed. `path` is empty.
        case rescan
    }

    /// Relative to the watched root, `/`-separated, with no leading `/`. Empty for `.rescan`.
    public let path: String
    public let kind: Kind

    public init(path: String, kind: Kind) {
        self.path = path
        self.kind = kind
    }

    public static let rescan = HydrangeaTreeChange(path: "", kind: .rescan)

    /// Whether `relativePath` is inside a `.git` directory (or is one), which no source reports:
    /// git's own bookkeeping is not a tree change, and an index write would otherwise wake capture.
    public static func isGitInternal(_ relativePath: String) -> Bool {
        relativePath == ".git" || relativePath.hasPrefix(".git/")
            || relativePath.contains("/.git/") || relativePath.hasSuffix("/.git")
    }

    /// `absolutePath` relative to `root`, or nil when it is not under it.
    public static func relativePath(_ absolutePath: String, under root: String) -> String? {
        let base = root.hasSuffix("/") ? String(root.dropLast()) : root
        if absolutePath == base { return "" }
        guard absolutePath.hasPrefix(base + "/") else { return nil }
        return String(absolutePath.dropFirst(base.count + 1))
    }
}

/// Where a node learns that files changed under a tree it captures. The host builds the source
/// and hands it to the node (B1 §1.3 precedent). A source excludes `.git/` itself and filters
/// nothing else: gitignore rules are the node's to apply, against the repository's own index.
public protocol HydrangeaTreeChangeSource: Sendable {
    /// Batches of changes under `root`, an absolute directory path, until the stream is cancelled.
    /// Each call starts an independent watch; cancelling its stream stops that watch only. A
    /// batch is whatever the platform delivered together, never empty.
    func changes(under root: String) -> AsyncStream<[HydrangeaTreeChange]>
}

/// A source fed through `push(_:under:)`, for tests and for a host that learns of changes some
/// other way.
public final class HydrangeaPushedTreeChangeSource: HydrangeaTreeChangeSource, @unchecked Sendable {
    private let lock = NSLock()
    private var subscribers: [String: [UUID: AsyncStream<[HydrangeaTreeChange]>.Continuation]] = [:]

    public init() {}

    public func changes(under root: String) -> AsyncStream<[HydrangeaTreeChange]> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<[HydrangeaTreeChange]>.makeStream()
        lock.withLock { subscribers[root, default: [:]][id] = continuation }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { _ = self.subscribers[root]?.removeValue(forKey: id) }
        }
        return stream
    }

    /// Delivers `changes` to every watch of `root`, dropping `.git/` paths as a platform source
    /// does. Returns how many watches received it.
    @discardableResult
    public func push(_ changes: [HydrangeaTreeChange], under root: String) -> Int {
        let batch = changes.filter { $0.kind == .rescan || !HydrangeaTreeChange.isGitInternal($0.path) }
        guard !batch.isEmpty else { return 0 }
        let targets = lock.withLock { Array((subscribers[root] ?? [:]).values) }
        for target in targets { target.yield(batch) }
        return targets.count
    }

    /// How many live watches `root` has.
    public func watchCount(under root: String) -> Int {
        lock.withLock { subscribers[root]?.count ?? 0 }
    }
}
