import Foundation

/// Watcher paths waiting for `git check-ignore`, per watched root
/// (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §12). At most one check runs per root: paths
/// that arrive while it runs join the next one, so a storm costs one `git check-ignore --stdin`
/// per window per root, never one per watcher batch.
///
/// The caller that `begin` hands a batch to runs it and asks `next` until it gets nil; every other
/// caller's paths are folded into that loop and it returns at once.
public struct HydrangeaCheckIgnoreBatches: Sendable {
    private var pending: [String: [String]] = [:]
    private var pendingSet: [String: Set<String>] = [:]
    private var running: Set<String> = []
    /// Batches handed out so far (one `git check-ignore` each). Read by tests.
    public private(set) var checks = 0

    public init() {}

    /// The arguments of one check; the paths go to stdin NUL-separated (`stdin(for:)`).
    public static let arguments = ["check-ignore", "--stdin", "-z"]

    /// Adds `paths` for `root`. Returns the batch to check when no check runs for `root` yet (the
    /// caller then owns the loop), or nil when they joined the one running.
    public mutating func begin(_ paths: [String], in root: String) -> [String]? {
        for path in paths where pendingSet[root, default: []].insert(path).inserted {
            pending[root, default: []].append(path)
        }
        guard running.insert(root).inserted else { return nil }
        return next(in: root)
    }

    /// The paths that arrived for `root` during the last check, or nil (and the loop ends) when
    /// none did.
    public mutating func next(in root: String) -> [String]? {
        if let batch = take(root) { return batch }
        running.remove(root)
        return nil
    }

    /// Whether a check for `root` is running.
    public func isRunning(_ root: String) -> Bool { running.contains(root) }

    private mutating func take(_ root: String) -> [String]? {
        pendingSet[root] = nil
        guard let batch = pending.removeValue(forKey: root), !batch.isEmpty else { return nil }
        checks += 1
        return batch
    }

    /// `paths` as `git check-ignore --stdin -z` reads them.
    public static func stdin(for paths: [String]) -> Data {
        var data = Data()
        for path in paths {
            data.append(contentsOf: path.utf8)
            data.append(0)
        }
        return data
    }

    /// The ignored paths in `git check-ignore -z`'s output.
    public static func ignored(fromOutput output: String) -> Set<String> {
        Set(output.split(separator: "\0", omittingEmptySubsequences: true).map(String.init))
    }
}
