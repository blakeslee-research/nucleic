#if os(macOS)
import CoreServices
import Foundation
import HydrangeaProtocol

/// The macOS tree watcher (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md S1 and §12): one
/// FSEvents stream per watch, with per-file events. FSEvents is recursive, so a tree costs one
/// stream however deep it is.
///
/// A host watching several trees puts this under `HydrangeaTreeWatchRegistry` (as the app does),
/// which opens one stream per distinct root, runs every stream on one queue, and coalesces and
/// stats after its window. `changes(under:)` alone is one unshared stream per call, for tests.
///
/// Stream flags:
/// - `FileEvents | WatchRoot`, as before. A dropped-events flag (`MustScanSubDirs`,
///   `UserDropped`, `KernelDropped`) or the root itself changing is one `.rescan`.
/// - No `UseCFTypes`: paths arrive as C strings, matched against the root on their bytes, so an
///   event costs one native String. With CFTypes every path was a bridged CFString, and each
///   prefix and `.git` check went through the bridge (the incident's hottest frames).
/// - No `NoDefer`. It only delivers the first event of a quiet spell at once, one extra wakeup per
///   burst; the registry's window and the node's 150 ms debounce absorb that delay anyway.
/// - `IgnoreSelf` only when asked (`ignoresSelf`). Every watched tree is mostly written by other
///   processes: agents, git and builds are child processes, which IgnoreSelf does not filter. The
///   app's own in-process writes into watched trees (a materialization, a resuscitation restore,
///   a root lane applied to a checkout) are rare and their capture is wanted. The trees that are
///   written mostly in-process, standby lane checkouts, are followed, not watched. So it stays off;
///   since the flag is per stream, turning it on applies to every subscriber of the stream.
/// - `<root>/.git` is excluded in the kernel (`FSEventStreamSetExclusionPaths`), so a checkout,
///   repack or index write in the root's own repository never reaches the callback. A nested
///   `.git` (a worktree's link file, a submodule) is still filtered by path.
public final class DarwinFSEventsTreeChangeSource: HydrangeaTreeChangeSource, HydrangeaTreeWatchBackend, Sendable {
    /// How long FSEvents may hold events to batch them.
    public let latency: TimeInterval
    /// Whether the stream leaves out events this process caused (`IgnoreSelf`). Off: see above.
    public let ignoresSelf: Bool

    public init(latency: TimeInterval = 0.05, ignoresSelf: Bool = false) {
        self.latency = latency
        self.ignoresSelf = ignoresSelf
    }

    public func changes(under root: String) -> AsyncStream<[HydrangeaTreeChange]> {
        unsharedChanges(under: root)
    }

    public func watch(
        root: String, on queue: DispatchQueue,
        deliver: @escaping @Sendable ([HydrangeaTreeWatchEvent]) -> Void
    ) -> any HydrangeaTreeWatchHandle {
        let watch = DarwinFSEventsTreeWatch(
            root: root, latency: latency, ignoresSelf: ignoresSelf, queue: queue, deliver: deliver)
        watch.start()
        return watch
    }
}

/// One tree's stream. Every FSEvents call runs on `queue`, which the stream also delivers on, so
/// the stream reference needs no lock of its own. Under the registry that queue is shared by
/// every stream.
final class DarwinFSEventsTreeWatch: HydrangeaTreeWatchHandle, @unchecked Sendable {
    /// The root in each spelling FSEvents may report, canonical first.
    private let roots: [String]
    /// Each spelling's bytes, and the same followed by `/`.
    private let rootBytes: [[UInt8]]
    private let prefixBytes: [[UInt8]]
    private let watchedPath: String
    private let latency: TimeInterval
    private let flags: FSEventStreamCreateFlags
    private let queue: DispatchQueue
    private let deliver: @Sendable ([HydrangeaTreeWatchEvent]) -> Void
    private var stream: FSEventStreamRef?
    private var cancelled = false

    init(
        root: String, latency: TimeInterval, ignoresSelf: Bool, queue: DispatchQueue,
        deliver: @escaping @Sendable ([HydrangeaTreeWatchEvent]) -> Void
    ) {
        let trimmed = HydrangeaTreeWatchPath.trimmed(root)
        // FSEvents reports canonical paths (`/private/var/...` for `/var/...`), so strip against
        // both spellings of the root.
        let canonical = trimmed.withCString { pointer -> String in
            guard let resolved = realpath(pointer, nil) else { return trimmed }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        roots = canonical == trimmed ? [trimmed] : [canonical, trimmed]
        rootBytes = roots.map { Array($0.utf8) }
        prefixBytes = roots.map { $0 == "/" ? [UInt8(ascii: "/")] : Array(($0 + "/").utf8) }
        watchedPath = trimmed
        self.latency = latency
        var flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot
        if ignoresSelf { flags |= kFSEventStreamCreateFlagIgnoreSelf }
        self.flags = FSEventStreamCreateFlags(flags)
        self.queue = queue
        self.deliver = deliver
    }

    func start() {
        queue.async { [self] in
            guard !cancelled else { return }
            var context = FSEventStreamContext(
                version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                retain: nil, release: nil, copyDescription: nil)
            guard let created = FSEventStreamCreate(
                kCFAllocatorDefault, Self.callback, &context, [watchedPath] as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags)
            else {
                deliver([.rescan])
                return
            }
            // The root repository's own bookkeeping never reaches the callback.
            let excluded = Array(Set(roots.map { ($0 == "/" ? "" : $0) + "/.git" }))
            _ = FSEventStreamSetExclusionPaths(created, excluded as CFArray)
            FSEventStreamSetDispatchQueue(created, queue)
            guard FSEventStreamStart(created) else {
                FSEventStreamInvalidate(created)
                FSEventStreamRelease(created)
                deliver([.rescan])
                return
            }
            stream = created
            // The stream holds `self` unretained; this keeps it alive until `cancel` runs.
            _ = Unmanaged.passRetained(self)
        }
    }

    func cancel() {
        queue.async { [self] in
            cancelled = true
            guard let stream else { return }
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
            Unmanaged.passUnretained(self).release()
        }
    }

    private static let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
        guard let info else { return }
        let watch = Unmanaged<DarwinFSEventsTreeWatch>.fromOpaque(info).takeUnretainedValue()
        // Without `UseCFTypes` the paths are C strings: no CFString bridging per event.
        let cPaths = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
        watch.receive(cPaths, flags: flags, count: count)
    }

    private static let droppedFlags = FSEventStreamEventFlags(
        kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged)

    /// One FSEvents callback as relative events: no stat and no dedupe here, both are the
    /// registry's, after its window.
    private func receive(
        _ paths: UnsafePointer<UnsafePointer<CChar>>, flags: UnsafePointer<FSEventStreamEventFlags>,
        count: Int
    ) {
        guard !cancelled else { return }
        var events: [HydrangeaTreeWatchEvent] = []
        events.reserveCapacity(count)
        var rescan = false
        for index in 0..<count {
            let eventFlags = flags[index]
            if eventFlags & Self.droppedFlags != 0 { rescan = true; continue }
            guard let relative = relative(paths[index]), !relative.isEmpty else { continue }
            events.append(HydrangeaTreeWatchEvent(path: relative, hint: .flags(Self.hint(eventFlags))))
        }
        if rescan { events.insert(.rescan, at: 0) }
        if !events.isEmpty { deliver(events) }
    }

    /// The part of `path` below the root, matched on the C bytes, so the only allocation is
    /// the native String for the result.
    private func relative(_ path: UnsafePointer<CChar>) -> String? {
        let length = strlen(path)
        for (root, prefix) in zip(rootBytes, prefixBytes) {
            if length == root.count, memcmp(path, root, root.count) == 0 { return "" }
            if length > prefix.count, memcmp(path, prefix, prefix.count) == 0 {
                return String(cString: path + prefix.count)
            }
        }
        return nil
    }

    static func hint(_ flags: FSEventStreamEventFlags) -> HydrangeaTreeWatchEvent.Flags {
        var hint: HydrangeaTreeWatchEvent.Flags = []
        if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated) != 0 {
            hint.insert(.created)
        }
        if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved) != 0 {
            hint.insert(.removed)
        }
        if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed) != 0 {
            hint.insert(.renamed)
        }
        if flags & FSEventStreamEventFlags(
            kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemInodeMetaMod
                | kFSEventStreamEventFlagItemChangeOwner | kFSEventStreamEventFlagItemXattrMod) != 0
        {
            hint.insert(.modified)
        }
        return hint
    }
}
#endif
