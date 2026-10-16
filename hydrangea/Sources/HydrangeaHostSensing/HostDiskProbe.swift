import Foundation

/// Whether the node's data volume is critically low on space (R2 `diskCriticallyLow`): less than
/// `max(2 GiB, 1 %)` free.
public enum HostDiskProbe {
    public static let floorBytes: Int64 = 2 * 1024 * 1024 * 1024

    /// The threshold rule, pure. Unknown capacity or free space is never "critically low": missing
    /// information must not repel work.
    public static func isCriticallyLow(freeBytes: Int64?, totalBytes: Int64?) -> Bool {
        guard let freeBytes else { return false }
        var threshold = floorBytes
        if let totalBytes, totalBytes > 0 { threshold = max(threshold, totalBytes / 100) }
        return freeBytes < threshold
    }

    /// Reads the volume holding `url` (or its nearest existing ancestor, since the data root may
    /// not exist yet on a first launch).
    public static func isCriticallyLow(at url: URL) -> Bool {
        let (free, total) = capacity(at: url)
        return isCriticallyLow(freeBytes: free, totalBytes: total)
    }

    /// `(free, total)` bytes for the volume holding `url`.
    public static func capacity(at url: URL) -> (free: Int64?, total: Int64?) {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe = probe.deletingLastPathComponent()
        }
        #if canImport(Darwin)
        // `volumeAvailableCapacityForImportantUsage` counts space the OS would purge on demand,
        // which is what a node can actually use.
        if let values = try? probe.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey,
        ]) {
            return (
                values.volumeAvailableCapacityForImportantUsage,
                values.volumeTotalCapacity.map(Int64.init))
        }
        return (nil, nil)
        #elseif canImport(Glibc) || canImport(Musl)
        var stats = statvfs()
        guard statvfs(probe.path, &stats) == 0 else { return (nil, nil) }
        let block = Int64(stats.f_frsize)
        return (Int64(stats.f_bavail) * block, Int64(stats.f_blocks) * block)
        #else
        if let attributes = try? FileManager.default.attributesOfFileSystem(forPath: probe.path) {
            return (
                (attributes[.systemFreeSize] as? NSNumber)?.int64Value,
                (attributes[.systemSize] as? NSNumber)?.int64Value)
        }
        return (nil, nil)
        #endif
    }
}
