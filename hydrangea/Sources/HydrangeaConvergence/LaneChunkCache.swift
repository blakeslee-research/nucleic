import Foundation

/// A follower's chunk cache (B5 §3.2): content-addressed files under one directory, least
/// recently used evicted past a byte budget (1 GiB per host by default). A chunk the cache lost
/// is named in the follower's next `laneAck.missingChunks`, and the owner resends it.
///
/// Not thread-safe: one lane follower owns it.
public final class LaneChunkCache: @unchecked Sendable {
    public static let defaultMaxBytes = 1024 * 1024 * 1024

    public let directory: URL
    public let maxBytes: Int
    private var sizes: [String: Int] = [:]
    private var lastUse: [String: UInt64] = [:]
    private var clock: UInt64 = 0
    private var heldBytes = 0

    public init(directory: URL, maxBytes: Int = defaultMaxBytes) {
        self.directory = directory
        self.maxBytes = max(0, maxBytes)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names.sorted() where Self.isChunkName(name) {
            let size = (try? FileManager.default.attributesOfItem(
                atPath: directory.appendingPathComponent(name).path))?[.size] as? NSNumber
            sizes[name] = size?.intValue ?? 0
            heldBytes += size?.intValue ?? 0
            clock += 1
            lastUse[name] = clock
        }
    }

    public var bytes: Int { heldBytes }
    public var count: Int { sizes.count }

    public func contains(_ id: String) -> Bool { sizes[id] != nil }

    public func get(_ id: String) -> Data? {
        guard Self.isChunkName(id), sizes[id] != nil else { return nil }
        guard let data = try? Data(contentsOf: url(id)) else {
            forget(id)
            return nil
        }
        touch(id)
        return data
    }

    public func put(_ id: String, _ data: Data) {
        guard Self.isChunkName(id) else { return }
        if sizes[id] != nil {
            touch(id)
            return
        }
        guard (try? data.write(to: url(id), options: .atomic)) != nil else { return }
        sizes[id] = data.count
        heldBytes += data.count
        touch(id)
        evict(keeping: id)
    }

    /// Drops a chunk that turned out not to assemble, so the follower asks the owner for it again.
    public func remove(_ id: String) {
        guard Self.isChunkName(id), sizes[id] != nil else { return }
        try? FileManager.default.removeItem(at: url(id))
        forget(id)
    }

    /// Keeps `id` (the chunk just used) even when it alone is over the budget.
    private func evict(keeping id: String) {
        guard heldBytes > maxBytes else { return }
        for victim in lastUse.sorted(by: { $0.value < $1.value }).map(\.key) {
            guard heldBytes > maxBytes else { return }
            if victim == id { continue }
            try? FileManager.default.removeItem(at: url(victim))
            forget(victim)
        }
    }

    private func touch(_ id: String) {
        clock += 1
        lastUse[id] = clock
    }

    private func forget(_ id: String) {
        heldBytes -= sizes.removeValue(forKey: id) ?? 0
        lastUse[id] = nil
    }

    private func url(_ id: String) -> URL { directory.appendingPathComponent(id) }

    /// Chunk IDs are lowercase hex; anything else is never a file name here.
    static func isChunkName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 128 && name.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }
}
