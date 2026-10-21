import Foundation

/// What a subscriber asks of a `HydrangeaTreeChangeSource` beyond its root
/// (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §12, the shared watcher registry).
public struct HydrangeaTreeWatchOptions: Sendable, Hashable {
    /// Subtrees, relative to the root (`/`-separated, no leading or trailing `/`), whose changes
    /// are never reported. The registry drops them before buffering anything.
    public var excludedPrefixes: [String]
    /// Whether changes inside another watch's root that lies strictly under this one are left
    /// out. Meant for a consumer that reads its tree through git: a nested working tree (a session
    /// worktree under `.nucleic/worktrees`, a lane checkout) is its own repository, and git never
    /// lists its files as this tree's content. A source with no shared view of its watches cannot
    /// apply it and ignores it.
    public var excludesNestedWatches: Bool

    public init(excludedPrefixes: [String] = [], excludesNestedWatches: Bool = false) {
        self.excludedPrefixes = excludedPrefixes
        self.excludesNestedWatches = excludesNestedWatches
    }

    public static let `default` = HydrangeaTreeWatchOptions()

    /// Whether `relativePath` is one of `excludedPrefixes` or inside one.
    public func excludes(_ relativePath: String) -> Bool {
        excludedPrefixes.contains { HydrangeaTreeWatchPath.isWithin(relativePath, $0) }
    }
}

/// Byte-wise path helpers for the watcher hot path. They compare UTF-8 bytes, not Unicode
/// characters, so a check costs one `memcmp` and allocates nothing until a match is cut out.
/// Paths come from the kernel and roots from the host, so the bytes match in practice.
public enum HydrangeaTreeWatchPath {
    private static let slash = UInt8(ascii: "/")

    /// How `path` relates to `prefix` byte-wise: -1 not under it, 0 equal, else the offset of
    /// the first byte below it. One `memcmp` on native strings.
    private static func offset(below prefix: String, in path: String) -> Int {
        let count = prefix.utf8.count
        let total = path.utf8.count
        guard total >= count else { return -1 }
        let matched = count == 0
            || path.utf8.withContiguousStorageIfAvailable { pathBytes in
                prefix.utf8.withContiguousStorageIfAvailable { prefixBytes in
                    memcmp(pathBytes.baseAddress!, prefixBytes.baseAddress!, count) == 0
                }
            }.flatMap { $0 } ?? path.utf8.starts(with: prefix.utf8)
        guard matched else { return -1 }
        if total == count { return 0 }
        let next = path.utf8[path.utf8.index(path.utf8.startIndex, offsetBy: count)]
        return next == slash ? count + 1 : -1
    }

    /// Whether `path` equals `prefix` or lies under it. An empty `prefix` contains every path.
    public static func isWithin(_ path: String, _ prefix: String) -> Bool {
        prefix.isEmpty || offset(below: prefix, in: path) >= 0
    }

    /// `path` below `prefix` (no leading `/`), `""` when they are equal, nil when `path` is not
    /// under it. An empty `prefix` returns `path`.
    public static func strip(_ prefix: String, from path: String) -> String? {
        if prefix.isEmpty { return path }
        let at = offset(below: prefix, in: path)
        if at < 0 { return nil }
        if at == 0 { return "" }
        return String(Substring(path.utf8[path.utf8.index(path.utf8.startIndex, offsetBy: at)...]))
    }

    /// `HydrangeaTreeChange.isGitInternal` in one pass over the bytes: whether some
    /// `/`-separated component is `.git` (the four cases it lists are exactly that).
    public static func isGitInternal(_ path: String) -> Bool {
        path.utf8.withContiguousStorageIfAvailable { hasGitComponent($0) }
            ?? hasGitComponent(Array(path.utf8))
    }

    private static func hasGitComponent<C: RandomAccessCollection>(_ bytes: C) -> Bool
    where C.Element == UInt8, C.Index == Int {
        var start = bytes.startIndex
        let end = bytes.endIndex
        while start <= end {
            var stop = start
            while stop < end, bytes[stop] != slash { stop += 1 }
            if stop - start == 4, bytes[start] == UInt8(ascii: "."), bytes[start + 1] == UInt8(ascii: "g"),
                bytes[start + 2] == UInt8(ascii: "i"), bytes[start + 3] == UInt8(ascii: "t")
            {
                return true
            }
            start = stop + 1
        }
        return false
    }

    /// `path` without a trailing `/` (except `/` itself).
    public static func trimmed(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}

/// What a platform watch saw at one path, before the registry routes and coalesces it.
public struct HydrangeaTreeWatchEvent: Sendable, Hashable {
    /// What FSEvents may OR together for one item within its latency window.
    public struct Flags: OptionSet, Sendable, Hashable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let created = Flags(rawValue: 1 << 0)
        public static let removed = Flags(rawValue: 1 << 1)
        public static let renamed = Flags(rawValue: 1 << 2)
        public static let modified = Flags(rawValue: 1 << 3)

        /// The change these flags describe, given whether the item exists now: the item's state on
        /// disk decides between flags that conflict.
        public func kind(exists: Bool) -> HydrangeaTreeChange.Kind {
            if contains(.renamed) { return .renamed }
            if contains(.removed), !exists { return .removed }
            if contains(.created), exists { return .created }
            return exists ? .modified : .removed
        }
    }

    public enum Hint: Sendable, Hashable {
        /// The platform named the change exactly (inotify).
        case kind(HydrangeaTreeChange.Kind)
        /// The platform gathered flags (FSEvents). The item is looked at once, after the
        /// coalescing window, not once per event.
        case flags(Flags)

        /// Two hints for one path within one window: flags accumulate, otherwise the newer wins.
        public func merged(with newer: Hint) -> Hint {
            if case .flags(let old) = self, case .flags(let new) = newer { return .flags(old.union(new)) }
            return newer
        }
    }

    /// Relative to the watch's root, `/`-separated, no leading `/`. Empty for a rescan.
    public let path: String
    public let hint: Hint

    public init(path: String, hint: Hint) {
        self.path = path
        self.hint = hint
    }

    /// The watch lost events: anything under its root may have changed.
    public static let rescan = HydrangeaTreeWatchEvent(path: "", hint: .kind(.rescan))

    public var isRescan: Bool { hint == .kind(.rescan) }
}

/// One running platform watch.
public protocol HydrangeaTreeWatchHandle: Sendable {
    /// Stops the watch. Idempotent; a `deliver` already queued may still run.
    func cancel()
}

/// A platform's recursive watch of one tree, under the shared registry
/// (`HydrangeaTreeWatchRegistry` in HydrangeaConvergence). The backend only watches: routing to
/// subscribers, coalescing, the stat and the bounded buffer are the registry's, so every platform
/// gets them alike.
public protocol HydrangeaTreeWatchBackend: Sendable {
    /// Starts watching `root` (absolute, no trailing `/`). Every `deliver` call runs on `queue`,
    /// one at a time, never synchronously inside `watch` itself; a watch that cannot start
    /// delivers one `.rescan`. Paths are relative to `root`; `.git/` may already be dropped.
    func watch(
        root: String, on queue: DispatchQueue,
        deliver: @escaping @Sendable ([HydrangeaTreeWatchEvent]) -> Void
    ) -> any HydrangeaTreeWatchHandle

    /// Whether the item at `absolutePath` exists now, asked only for a `.flags` hint, once per
    /// path per coalescing window.
    func itemExists(atPath absolutePath: String) -> Bool
}

extension HydrangeaTreeWatchBackend {
    /// `access(2)`, which follows a symlink as `FileManager.fileExists` does, without bridging
    /// the path through NSString.
    public func itemExists(atPath absolutePath: String) -> Bool {
        #if os(Windows)
        FileManager.default.fileExists(atPath: absolutePath)
        #else
        access(absolutePath, F_OK) == 0
        #endif
    }

    /// One watch of `root` with no registry: its own queue, a batch per platform delivery,
    /// deduped, `.git/` dropped, bounded like the registry's. For tests and single-tree tools. A
    /// host watching several trees uses `HydrangeaTreeWatchRegistry`, which shares one stream per
    /// distinct root among them.
    public func unsharedChanges(
        under root: String, maxBufferedPaths: Int = HydrangeaTreeChangeDelivery.defaultMaxPaths
    ) -> AsyncStream<[HydrangeaTreeChange]> {
        let base = HydrangeaTreeWatchPath.trimmed(root)
        let (stream, continuation) = AsyncStream<[HydrangeaTreeChange]>.makeStream(
            bufferingPolicy: .bufferingNewest(1))
        let queue = DispatchQueue(label: "hydrangea.treewatch.unshared")
        let handle = watch(root: base, on: queue) { [self] events in
            var order: [String] = []
            var hints: [String: HydrangeaTreeWatchEvent.Hint] = [:]
            var rescan = false
            for event in events {
                if event.isRescan { rescan = true; continue }
                guard !event.path.isEmpty, !HydrangeaTreeWatchPath.isGitInternal(event.path) else {
                    continue
                }
                if let existing = hints[event.path] {
                    hints[event.path] = existing.merged(with: event.hint)
                } else {
                    hints[event.path] = event.hint
                    order.append(event.path)
                }
            }
            if rescan || order.count > maxBufferedPaths {
                _ = HydrangeaTreeChangeDelivery.yield([.rescan], to: continuation, maxPaths: maxBufferedPaths)
                return
            }
            guard !order.isEmpty else { return }
            let batch = order.map { path -> HydrangeaTreeChange in
                switch hints[path]! {
                case .kind(let kind): return HydrangeaTreeChange(path: path, kind: kind)
                case .flags(let flags):
                    let exists = itemExists(atPath: base == "/" ? "/" + path : base + "/" + path)
                    return HydrangeaTreeChange(path: path, kind: flags.kind(exists: exists))
                }
            }
            _ = HydrangeaTreeChangeDelivery.yield(batch, to: continuation, maxPaths: maxBufferedPaths)
        }
        continuation.onTermination = { _ in handle.cancel() }
        return stream
    }
}

/// How a watcher hands a batch to a consumer without an unbounded backlog: the stream buffers
/// one batch (`.bufferingNewest(1)`), and a batch that arrives while the consumer still holds the
/// previous one is merged into it (paths deduped, the newer kind kept), or becomes one `.rescan`
/// when the two together pass the bound. A consumer that falls behind therefore sees fewer, larger
/// batches, never a queue of stale ones.
public enum HydrangeaTreeChangeDelivery {
    public static let defaultMaxPaths = 4096

    public enum Outcome: Sendable, Equatable {
        case delivered
        /// The consumer still held a batch; this one was merged into it.
        case coalesced
        /// Merging passed the bound, so the consumer gets one `.rescan`.
        case burst
        case terminated
    }

    /// Yields `batch` into a stream made with `.bufferingNewest(1)`.
    @discardableResult
    public static func yield(
        _ batch: [HydrangeaTreeChange],
        to continuation: AsyncStream<[HydrangeaTreeChange]>.Continuation, maxPaths: Int
    ) -> Outcome {
        switch continuation.yield(batch) {
        case .enqueued: return .delivered
        case .terminated: return .terminated
        case .dropped(let older):
            let merged = merge(older, batch, maxPaths: maxPaths)
            // Replaces `batch` in the buffer. Had the consumer taken `batch` in between, it now
            // sees those paths twice, which costs a duplicate, never a loss.
            _ = continuation.yield(merged)
            return merged == [.rescan] && batch != [.rescan] && older != [.rescan] ? .burst : .coalesced
        @unknown default: return .delivered
        }
    }

    /// `older` then `newer` as one batch: one change per path, the newer kind kept in the older
    /// position; `[.rescan]` when either is a rescan or the paths pass `maxPaths`.
    public static func merge(
        _ older: [HydrangeaTreeChange], _ newer: [HydrangeaTreeChange], maxPaths: Int
    ) -> [HydrangeaTreeChange] {
        if older.contains(where: { $0.kind == .rescan }) || newer.contains(where: { $0.kind == .rescan }) {
            return [.rescan]
        }
        var index: [String: Int] = [:]
        var merged: [HydrangeaTreeChange] = []
        merged.reserveCapacity(older.count + newer.count)
        for change in older + newer {
            if let at = index[change.path] {
                merged[at] = change
            } else {
                index[change.path] = merged.count
                merged.append(change)
                if merged.count > maxPaths { return [.rescan] }
            }
        }
        return merged
    }
}
