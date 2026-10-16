#if os(macOS)
import CoreServices
import Foundation
import HydrangeaProtocol

/// The macOS `HydrangeaTreeChangeSource` (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md S1): one
/// FSEvents stream per watch, with per-file events and no coalescing delay beyond `latency`.
/// FSEvents is recursive, so a tree costs one stream however deep it is.
///
/// A dropped-events flag (`MustScanSubDirs`, `UserDropped`, `KernelDropped`) or the root itself
/// changing yields one `.rescan`. `.git/` is filtered here, because FSEvents cannot exclude a
/// subtree. The per-directory `DispatchSource` the live Files view uses does not scale to a tree,
/// which is why this is its own source.
public final class DarwinFSEventsTreeChangeSource: HydrangeaTreeChangeSource, Sendable {
    /// How long FSEvents may hold events to batch them. The node debounces on top (150 ms quiet,
    /// 1 s at most), so this only bounds the kernel-to-node delay.
    public let latency: TimeInterval

    public init(latency: TimeInterval = 0.05) {
        self.latency = latency
    }

    public func changes(under root: String) -> AsyncStream<[HydrangeaTreeChange]> {
        let (stream, continuation) = AsyncStream<[HydrangeaTreeChange]>.makeStream()
        let watch = DarwinFSEventsTreeWatch(
            root: root, latency: latency, continuation: continuation)
        continuation.onTermination = { _ in watch.cancel() }
        watch.start()
        return stream
    }
}

/// One tree's stream. Every FSEvents call runs on `queue`, which the stream also delivers on, so
/// the stream reference needs no lock of its own.
final class DarwinFSEventsTreeWatch: @unchecked Sendable {
    private let roots: [String]
    private let watchedPath: String
    private let latency: TimeInterval
    private let continuation: AsyncStream<[HydrangeaTreeChange]>.Continuation
    private let queue = DispatchQueue(label: "hydrangea.fsevents")
    private var stream: FSEventStreamRef?

    init(
        root: String, latency: TimeInterval,
        continuation: AsyncStream<[HydrangeaTreeChange]>.Continuation
    ) {
        let trimmed = root.count > 1 && root.hasSuffix("/") ? String(root.dropLast()) : root
        // FSEvents reports canonical paths (`/private/var/...` for `/var/...`), so strip against
        // both spellings of the root.
        let canonical = trimmed.withCString { pointer -> String in
            guard let resolved = realpath(pointer, nil) else { return trimmed }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        roots = canonical == trimmed ? [trimmed] : [canonical, trimmed]
        watchedPath = trimmed
        self.latency = latency
        self.continuation = continuation
    }

    func start() {
        queue.async { [self] in
            var context = FSEventStreamContext(
                version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                retain: nil, release: nil, copyDescription: nil)
            let flags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer
                    | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagUseCFTypes)
            guard let created = FSEventStreamCreate(
                kCFAllocatorDefault, Self.callback, &context, [watchedPath] as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags)
            else {
                continuation.yield([.rescan])
                continuation.finish()
                return
            }
            FSEventStreamSetDispatchQueue(created, queue)
            guard FSEventStreamStart(created) else {
                FSEventStreamInvalidate(created)
                FSEventStreamRelease(created)
                continuation.yield([.rescan])
                continuation.finish()
                return
            }
            stream = created
            // The stream holds `self` unretained; this keeps it alive until `cancel` runs.
            _ = Unmanaged.passRetained(self)
        }
    }

    func cancel() {
        queue.async { [self] in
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
        let array = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as NSArray
        var events: [(String, FSEventStreamEventFlags)] = []
        for index in 0..<count {
            guard let path = array[index] as? String else { continue }
            events.append((path, flags[index]))
        }
        watch.deliver(events)
    }

    private func deliver(_ events: [(String, FSEventStreamEventFlags)]) {
        let dropped = FSEventStreamEventFlags(
            kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged)
        var changes: [HydrangeaTreeChange] = []
        var seen = Set<HydrangeaTreeChange>()
        var rescan = false
        for (path, flags) in events {
            if flags & dropped != 0 { rescan = true; continue }
            guard let relative = roots.lazy.compactMap({
                HydrangeaTreeChange.relativePath(path, under: $0)
            }).first, !relative.isEmpty, !HydrangeaTreeChange.isGitInternal(relative)
            else { continue }
            let change = HydrangeaTreeChange(path: relative, kind: Self.kind(flags, path: path))
            if seen.insert(change).inserted { changes.append(change) }
        }
        if rescan { changes.insert(.rescan, at: 0) }
        if !changes.isEmpty { continuation.yield(changes) }
    }

    /// FSEvents ORs every flag an item gathered within the latency window, so the item's state on
    /// disk now decides between the ones that conflict.
    private static func kind(_ flags: FSEventStreamEventFlags, path: String) -> HydrangeaTreeChange.Kind {
        let exists = FileManager.default.fileExists(atPath: path)
        if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed) != 0 {
            return .renamed
        }
        if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved) != 0, !exists {
            return .removed
        }
        if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated) != 0, exists {
            return .created
        }
        return exists ? .modified : .removed
    }
}
#endif
