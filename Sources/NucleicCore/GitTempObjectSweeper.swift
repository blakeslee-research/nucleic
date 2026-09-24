import Foundation

/// Deletes the temporary object files an interrupted `git gc`/`repack`/`fetch`/`index-pack`
/// leaves behind in a repository's object store: `objects/pack/tmp_pack_*`,
/// `objects/pack/tmp_idx_*`, and loose `objects/tmp_obj_*`. A killed repack of a large repo
/// abandons a pack-sized `tmp_pack_*` each time (three ~4 GB files on one Mac), and git itself
/// only removes them in `git prune` after `gc.pruneExpire` — two weeks, and only when a full gc
/// actually completes, which is exactly what keeps failing.
///
/// A live writer appends to its temp file continuously, so its mtime stays fresh; anything
/// untouched for `minimumAge` has no writer left. Symlinks are never followed or removed.
public enum GitTempObjectSweeper {
    public static let minimumAge: TimeInterval = 24 * 60 * 60

    /// Sweeps `gitDir` (a repository's `.git` directory, or a bare repo) and returns the bytes
    /// freed. A `.git` *file* (a linked worktree) is not an object store and is skipped — its
    /// objects live in the common dir, which the caller sweeps via the main checkout.
    @discardableResult
    public static func sweep(gitDir: URL, now: Date = Date(), minimumAge: TimeInterval = minimumAge)
        -> Int64
    {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: gitDir.path, isDirectory: &isDir), isDir.boolValue else {
            return 0
        }
        let objects = gitDir.appendingPathComponent("objects", isDirectory: true)
        let candidates: [(dir: URL, prefixes: [String])] = [
            (objects.appendingPathComponent("pack", isDirectory: true), ["tmp_pack_", "tmp_idx_"]),
            (objects, ["tmp_obj_"]),
        ]
        let cutoff = now.addingTimeInterval(-minimumAge)
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey,
        ]
        var freed: Int64 = 0
        for (dir, prefixes) in candidates {
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            for name in names where prefixes.contains(where: { name.hasPrefix($0) }) {
                let url = dir.appendingPathComponent(name)
                guard let values = try? url.resourceValues(forKeys: Set(keys)),
                    values.isSymbolicLink != true, values.isRegularFile == true,
                    let modified = values.contentModificationDate, modified < cutoff
                else { continue }
                let size = Int64(values.fileSize ?? 0)
                if (try? fm.removeItem(at: url)) != nil { freed += size }
            }
        }
        return freed
    }
}
