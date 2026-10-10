import Foundation
import NucleicLiveViews
import HydrangeaProtocol
import HydrangeaTransfer
import HydrangeaNode

// The host side of `com.nucleic.view.files` (docs/REMOTE_LIVE_VIEWS.md §8): a worktree listing,
// one file's content — live when asked, resent only when the file actually changed — and the
// save a control-scope viewer sends, written only when the file is still the version the edit
// started from.

/// Keeps a viewer's worktree-relative paths inside the session's worktree.
enum WorktreeConfinement {
    /// The absolute path `relative` names inside `root`, or nil when it escapes the worktree —
    /// through `..`, an absolute path, or a symlink leading out — or reaches into `.git`. The leaf
    /// may not exist yet (a live view waiting for a file, or a save creating one), but its parent
    /// must, inside the worktree.
    static func resolve(_ relative: String, in root: String) -> String? {
        guard !relative.hasPrefix("/"), let rootReal = realPath(root) else { return nil }
        let components = relative.split(separator: "/").map(String.init).filter { $0 != "." }
        guard !components.contains(where: { $0 == ".." || $0 == ".git" }) else { return nil }
        guard let leaf = components.last else { return rootReal }
        let candidate = ([rootReal] + components).joined(separator: "/")
        if let real = realPath(candidate) {
            return isInside(real, rootReal) ? real : nil
        }
        let parent = ([rootReal] + components.dropLast()).joined(separator: "/")
        guard let parentReal = realPath(parent), isInside(parentReal, rootReal) || parentReal == rootReal
        else { return nil }
        return parentReal + "/" + leaf
    }

    /// Whether `path` is `root` or below it, and not inside its `.git`.
    private static func isInside(_ path: String, _ root: String) -> Bool {
        guard path == root || path.hasPrefix(root + "/") else { return false }
        let below = path.dropFirst(root.count).split(separator: "/")
        return !below.contains(".git")
    }

    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

/// The disk half, off the main actor.
enum FilesDisk {
    /// What identifies one version of a file cheaply: a changed stamp is a new version.
    struct Stamp: Equatable, Sendable {
        var exists: Bool
        var size: Int64
        var mtimeMs: Int64?
        var inode: UInt64?

        static let missing = Stamp(exists: false, size: 0)
    }

    struct Content: Sendable {
        var stamp: Stamp
        var header: FileContentHeader
        var bytes: Data
    }

    enum Failure: Error { case notAFile }

    static func stamp(of path: String) -> Stamp {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
            return .missing
        }
        return Stamp(
            exists: true,
            size: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
            mtimeMs: (attributes[.modificationDate] as? Date).map(milliseconds),
            inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value)
    }

    static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    /// The directory's children in panel order, `.git` left out as the Mac's Files panel does.
    static func list(_ path: String) throws -> FilesListing {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        let contents = try FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: keys, options: [.skipsPackageDescendants])
        let entries = contents
            .filter { $0.lastPathComponent != ".git" }
            .map { child -> FilesListingEntry in
                let values = try? child.resourceValues(forKeys: Set(keys))
                let isDir = values?.isDirectory ?? false
                return FilesListingEntry(
                    name: child.lastPathComponent, isDir: isDir,
                    size: isDir ? nil : values?.fileSize.map(Int64.init),
                    mtimeMs: values?.contentModificationDate.map(milliseconds))
            }
        return FilesListing.sorted(entries)
    }

    /// Up to `maxBytes` of the file, and what the viewer needs to know about it. A whole text
    /// file carries its hash, the base a save names; a truncated or binary one is read-only.
    static func read(_ path: String, maxBytes: Int, canWrite: Bool) throws -> Content {
        let stamp = stamp(of: path)
        guard stamp.exists else {
            return Content(
                stamp: stamp,
                header: FileContentHeader(
                    size: 0, truncated: false, isBinary: false, writable: canWrite,
                    missing: true),
                bytes: Data())
        }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
            isDirectory.boolValue
        {
            throw Failure.notAFile
        }
        let truncated = stamp.size > Int64(maxBytes)
        let bytes: Data
        if truncated {
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? handle.close() }
            bytes = try handle.read(upToCount: maxBytes) ?? Data()
        } else {
            bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        }
        let isBinary = bytes.prefix(8192).contains(0)
            || (!truncated && String(data: bytes, encoding: .utf8) == nil)
        return Content(
            stamp: stamp,
            header: FileContentHeader(
                size: stamp.size, truncated: truncated, isBinary: isBinary,
                mtimeMs: stamp.mtimeMs,
                sha256: truncated ? nil : TransferHash.sha256Hex(bytes),
                writable: canWrite && !truncated && !isBinary),
            bytes: bytes)
    }

    /// Write `request` unless the file moved on from its base. Answers with the stamp now on
    /// disk, so the live view can recognise the watcher's echo of this very write.
    static func save(
        _ request: FileSaveRequest, relative: String, root: String, inputSeq: UInt64
    ) -> (result: FileSaveResult, stamp: Stamp?) {
        // Resolve again: the path may have become a symlink out since the view opened.
        guard let path = WorktreeConfinement.resolve(relative, in: root) else {
            return (
                FileSaveResult(
                    inputSeq: inputSeq, result: .failed, message: "Path is outside the worktree."),
                nil)
        }
        let current = stamp(of: path)
        if !request.force {
            let currentSHA = current.exists
                ? (try? Data(contentsOf: URL(fileURLWithPath: path))).map(TransferHash.sha256Hex)
                : nil
            if currentSHA != request.baseSHA256 {
                return (
                    FileSaveResult(
                        inputSeq: inputSeq, result: .conflict, sha256: currentSHA,
                        mtimeMs: current.mtimeMs),
                    nil)
            }
        }
        do {
            try request.content.write(to: URL(fileURLWithPath: path), options: .atomic)
        } catch {
            return (
                FileSaveResult(
                    inputSeq: inputSeq, result: .failed, message: error.localizedDescription),
                nil)
        }
        let written = stamp(of: path)
        return (
            FileSaveResult(
                inputSeq: inputSeq, result: .ok, sha256: TransferHash.sha256Hex(request.content),
                mtimeMs: written.mtimeMs),
            written)
    }
}

/// A one-shot listing: emitted during the open, then the view completes.
final class FilesListingProducer: HydrangeaLiveViewProducer {
    func resync() async {}
    func cancel() async {}

    static func open(
        root: String, params: FilesViewParams, sink: HydrangeaLiveViewSink
    ) async throws -> FilesListingProducer {
        guard let path = WorktreeConfinement.resolve(params.path, in: root) else {
            throw LiveViewTerminated(reason: .forbidden)
        }
        let deflate = params.deflate
        let packed = try await Task.detached(priority: .userInitiated) {
            () throws -> (body: JSONValue, blob: Data) in
            let listing: FilesListing
            do { listing = try FilesDisk.list(path) } catch {
                throw LiveViewTerminated(reason: .notFound)
            }
            return try LiveViewBlobCodec.pack(
                listing, kind: FilesViewParams.listingKind, deflate: deflate)
        }.value
        sink.emit(epoch: "listing", mode: .replace, body: packed.body, blob: packed.blob)
        sink.finish(.complete)
        return FilesListingProducer()
    }
}

/// One file's content. A live view watches the file (or, while it doesn't exist, its directory)
/// and resends it — debounced, and only when its stamp changed and the view has credit — so an
/// agent rewriting a file in a loop costs the viewer its latest version only.
@MainActor
final class FilesContentProducer: HydrangeaLiveViewProducer {
    static let debounce = Duration.milliseconds(500)

    private let root: String
    private let relative: String
    private let path: String
    private let params: FilesViewParams
    private let canWrite: Bool
    private let sink: HydrangeaLiveViewSink
    private let epoch = String(UUID().uuidString.prefix(8)).lowercased()

    private var paused: Bool
    private var lastStamp: FilesDisk.Stamp?
    private var needsRefresh = false
    private var forceNext = false
    private var refreshTask: Task<Void, Never>?
    private var cancelled = false
    #if canImport(Darwin)
    private var watcher: DispatchSourceFileSystemObject?
    #else
    private var pollTask: Task<Void, Never>?
    #endif

    init(
        root: String, params: FilesViewParams, canWrite: Bool, sink: HydrangeaLiveViewSink,
        paused: Bool
    ) throws {
        guard let path = WorktreeConfinement.resolve(params.path, in: root) else {
            throw LiveViewTerminated(reason: .forbidden)
        }
        self.root = root
        self.relative = params.path
        self.path = path
        self.params = params
        self.canWrite = canWrite
        self.sink = sink
        self.paused = paused
    }

    private var isLive: Bool { params.live == true }

    func start() { scheduleRefresh(force: true) }

    func setPaused(_ paused: Bool) async {
        self.paused = paused
        if !paused { scheduleRefresh() }
    }

    func resync() async { scheduleRefresh(force: true) }

    func cancel() async {
        cancelled = true
        refreshTask?.cancel()
        refreshTask = nil
        disarm()
    }

    func handleInput(_ input: LiveViewInput) async throws {
        guard canWrite else { throw LiveViewTerminated(reason: .forbidden) }
        guard let request = FileSaveRequest(body: input.body, blob: input.blob) else {
            throw LiveViewPayloadError.malformed("not a save")
        }
        let (relative, root, seq) = (self.relative, self.root, input.inputSeq)
        let outcome = await Task.detached(priority: .userInitiated) {
            FilesDisk.save(request, relative: relative, root: root, inputSeq: seq)
        }.value
        // The watcher will see this write; the matching stamp is what keeps it from echoing the
        // viewer's own save back to it.
        if let stamp = outcome.stamp { lastStamp = stamp }
        sink.emit(epoch: epoch, mode: .event, body: outcome.result.json)
        if isLive { armWatcher() }
    }

    // MARK: - Refresh

    private func scheduleRefresh(after delay: Duration = .zero, force: Bool = false) {
        guard !cancelled else { return }
        if force { forceNext = true }
        needsRefresh = true
        guard refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            await self?.drain()
        }
    }

    private func drain() async {
        defer { refreshTask = nil }
        while needsRefresh, !Task.isCancelled, sink.isOpen, !paused {
            if sink.isCongested {
                await sink.waitForCredit()
                continue
            }
            needsRefresh = false
            let force = forceNext
            forceNext = false
            let (path, maxBytes, canWrite) = (self.path, params.effectiveMaxBytes, self.canWrite)
            let content: FilesDisk.Content
            do {
                content = try await Task.detached(priority: .utility) {
                    try FilesDisk.read(path, maxBytes: maxBytes, canWrite: canWrite)
                }.value
            } catch {
                sink.finish(.notFound)
                return
            }
            guard !Task.isCancelled, !cancelled else { return }
            if force || content.stamp != lastStamp {
                lastStamp = content.stamp
                let packed = LiveViewBlobCodec.pack(
                    bytes: content.bytes, kind: FilesViewParams.contentKind,
                    deflate: params.deflate)
                sink.emit(
                    epoch: epoch, mode: .replace,
                    body: FilesViewFrame.contentBody(packed: packed.body, header: content.header),
                    blob: packed.blob)
            }
            if !isLive {
                sink.finish(.complete)
                return
            }
            armWatcher()
        }
    }

    // MARK: - Watching

    #if canImport(Darwin)
    /// Watch the file, or its directory while it doesn't exist. An atomic save replaces the
    /// file's inode, so a delete or rename drops the watch and the next refresh re-arms it on
    /// whatever is there now.
    private func armWatcher() {
        guard watcher == nil, !cancelled else { return }
        let exists = FileManager.default.fileExists(atPath: path)
        let target = exists ? path : (path as NSString).deletingLastPathComponent
        let fd = open(target, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: exists ? [.write, .extend, .delete, .rename, .attrib, .revoke] : [.write],
            queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            MainActor.assumeIsolated {
                let dropped = source.data.contains(.delete) || source.data.contains(.rename)
                    || source.data.contains(.revoke) || !exists
                if dropped { self.disarm() }
                self.scheduleRefresh(after: Self.debounce)
            }
        }
        source.setCancelHandler { close(fd) }
        watcher = source
        source.resume()
    }

    private func disarm() {
        watcher?.cancel()
        watcher = nil
    }
    #else
    /// No vnode events here: poll the stamp.
    private func armWatcher() {
        guard pollTask == nil, !cancelled else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                self?.scheduleRefresh()
            }
        }
    }

    private func disarm() {
        pollTask?.cancel()
        pollTask = nil
    }
    #endif
}
