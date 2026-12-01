import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The git executable, its version, and PATH (section 3.4).
enum HostGitExecutables {
    /// Absolute entries of `path` outside every agent-writable root, in order, without duplicates (section 3.4).
    static func filteredSearchPath(_ path: String?, trust: HostGitTrustSnapshot) -> [String] {
        guard let path, !path.isEmpty else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        for raw in path.split(separator: HostGitExecutablePaths.searchPathSeparator, omittingEmptySubsequences: true) {
            let entry = String(raw)
            guard HostGitExecutablePaths.isAbsolute(entry) else { continue }
            let lexical = HostGitExecutablePaths.standardized(entry)
            guard !trust.isInsideAgentWritableRoot(lexical) else { continue }
            // A link outside every root may lead into one (a `~/bin` that points into the control base); an entry that does
            // not resolve contributes nothing and is dropped too.
            guard let resolved = HostGitExecutablePaths.realPath(lexical), !trust.isInsideAgentWritableRoot(resolved) else { continue }
            if seen.insert(lexical).inserted { result.append(lexical) }
        }
        return result
    }

    /// First executable regular file named `name`, `realpath`-resolved, outside every agent-writable root.
    static func locate(_ name: String, in searchPath: [String], trust: HostGitTrustSnapshot) -> String? {
        guard !name.isEmpty, !name.contains("/") else { return nil }
        for directory in searchPath where HostGitExecutablePaths.isAbsolute(directory) {
            for candidateName in HostGitExecutablePaths.executableNames(name) {
                let candidate = HostGitExecutablePaths.join(directory, candidateName)
                guard HostGitExecutablePaths.isExecutableRegularFile(candidate),
                      let resolved = HostGitExecutablePaths.realPath(candidate),
                      !trust.isInsideAgentWritableRoot(resolved)
                else { continue }
                return resolved
            }
        }
        return nil
    }

    /// Locates, then probes `version` once per file identity (realpath, device, inode, size, mtime). On macOS a resolved
    /// `/usr/bin/git` is replaced by `xcrun --find git`'s result, keyed by `/var/db/xcode_select_link`'s target and
    /// `DEVELOPER_DIR` (section 3.4).
    static func git(searchPath: [String], trust: HostGitTrustSnapshot) async -> HostGitExecutable? {
        guard let located = locate("git", in: searchPath, trust: trust) else { return nil }
        var path = located
        var throughShim = false
        #if os(macOS)
        let shim = appleShimPaths()
        if located == (HostGitExecutablePaths.realPath(shim.shim) ?? shim.shim) {
            guard let real = await resolveThroughXcrun(shim, searchPath: searchPath, trust: trust) else { return nil }
            path = real
            throughShim = true
        }
        #endif
        guard let identity = HostGitExecutablePaths.identityKey(path) else { return nil }
        if let known = HostGitExecutableCache.shared.version(forIdentity: identity) {
            return HostGitExecutable(path: path, version: known)
        }
        // Round 6h (review Y, Y6g-9; integration 6b item (c)): a `version` probe of this identity timed out less than
        // `versionBackoff` ago: version unknown at once, nothing started. Without it a `git version` that keeps hanging
        // added its whole bound to every call the app makes. After the window the next lookup probes again.
        if HostGitExecutableCache.shared.timedOutRecently(identity: identity, within: HostGitExecutables.versionBackoff) {
            return HostGitExecutable(path: path, version: nil)
        }
        // Round 6f (integration 5a open item c, H3-D138): one probe per identity at a time; callers that arrive while it
        // runs await it (three cold lookups started together ran three probes, each bounded at 10 s on a busy pool).
        let probePath = path
        let shimmed = throughShim
        let probed = await HostGitExecutableInFlight.shared.versionProbe(identity: identity) {
            () async -> HostGitVersion?? in
            guard let cwd = try? HostGitExecutables.emptyWorkingDirectory() else {
                // Without the empty directory the probe would run somewhere a repository could be; not probed, not cached.
                return Optional<HostGitVersion?>.none
            }
            let captured = await HostGitExecutableProcess.capture(
                probePath, ["version"], environment: HostGitExecutables.probeEnvironment(searchPath: searchPath),
                cwd: cwd, timeout: HostGitExecutables.lookupTimeout)
            // Round 6g (review RB, RB6f-2 and RB6f-7): a run that did not complete (timed out, or could not start) is
            // not remembered as a version: the next lookup of this identity probes again (round 6h: after the back-off for
            // a time-out). Only a completed run whose output did not
            // parse is recorded as an unknown version. The time-out line is written here, in the in-flight task, which
            // carries the first caller's task-local values (a test's log capture among them).
            // Round 6h (Y6g-9): a time-out is remembered, apart from the versions, as a short back-off (`timedOutRecently`);
            // a run that could not start is not.
            guard let completed = captured.result else {
                if captured.timedOut {
                    HostGitExecutableCache.shared.recordTimeout(identity: identity)
                    HostGitExecutables.logTimeout(what: "version")
                }
                return Optional<HostGitVersion?>.none
            }
            let version = completed.status == 0 ? HostGitVersion.parse(completed.output) : nil
            let isNew = HostGitExecutableCache.shared.record(version: version, forIdentity: identity)
            if isNew {
                let executable = HostGitExecutable(path: probePath, version: version)
                // LOG1 (section 3.13). An unknown version counts as above the ceiling; nothing is refused by version
                // (H3-D54).
                let ceiling = version == nil || executable.isAboveCeiling ? "above" : "within"
                HostGitNotices.log(
                    "hostgit.executable runner=app kind=\(HostGitExecutables.kind(of: probePath, throughShim: shimmed)) "
                        + "version=\(version?.description ?? "unknown") ceiling=\(ceiling) "
                        + "hooks=\(executable.hookPolicy.rawValue)",
                    dedupeKey: nil)
            }
            return .some(version)
        }
        return HostGitExecutable(path: path, version: probed ?? nil)
    }

    /// The `version` probe's bound (a shim that sleeps would otherwise hang it).
    static let versionProbeTimeout: TimeInterval = 10

    /// Round 6h (review Y, Y6g-9): how long after a timed-out `version` probe the lookups of that file identity answer
    /// "version unknown" without probing again.
    static let versionBackoffInterval: TimeInterval = 60

    /// Round 6h (Y6g-9): `versionBackoffInterval`, or in DEBUG a test's `testVersionBackoff`. Read by the caller of the
    /// lookup (its task-local values), so a test decides the window of each lookup it makes.
    private static var versionBackoff: TimeInterval {
        #if DEBUG
        if let window = testVersionBackoff { return window }
        #endif
        return versionBackoffInterval
    }

    /// Round 6g (review RB, RB6f-2): the bound of the `version` probe and the `xcrun` lookup: `versionProbeTimeout`, or
    /// in DEBUG a test's `testCaptureTimeout`.
    private static var lookupTimeout: TimeInterval {
        #if DEBUG
        if let bound = testCaptureTimeout { return bound }
        #endif
        return versionProbeTimeout
    }

    /// Round 6g (review RB, RB6f-2): the time-out line, written by the task that awaited the lookup (never from a
    /// dispatch block, which has no task-local values), deduplicated per `what` (`version` or `xcrun`).
    private static func logTimeout(what: String) {
        HostGitNotices.log("hostgit.executable.timeout what=\(what)", dedupeKey: "executable.timeout.\(what)")
    }

    /// `<NSTemporaryDirectory()>/nucleic-hostgit-empty`, created mode 0700.
    static func emptyWorkingDirectory() throws -> String {
        var base = NSTemporaryDirectory()
        while base.count > 1 && base.hasSuffix("/") { base.removeLast() }
        let path = HostGitExecutablePaths.join(base, "nucleic-hostgit-empty")
        #if os(Windows)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        guard (try FileManager.default.contentsOfDirectory(atPath: path)).isEmpty else {
            throw HostGitEmptyDirectoryError.notEmpty
        }
        return path
        #else
        if mkdir(path, 0o700) != 0 && errno != EEXIST {
            throw HostGitEmptyDirectoryError.cannotCreate(errno)
        }
        var info = stat()
        guard lstat(path, &info) == 0 else { throw HostGitEmptyDirectoryError.cannotCreate(errno) }
        // A link, a file, another user's folder or one others can write is not the app's empty directory.
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR), info.st_uid == getuid() else {
            throw HostGitEmptyDirectoryError.notOwnDirectory
        }
        if info.st_mode & 0o077 != 0 && chmod(path, 0o700) != 0 {
            throw HostGitEmptyDirectoryError.notOwnDirectory
        }
        // Nothing may be inside: a planted `.git` would make it a repository.
        guard (try FileManager.default.contentsOfDirectory(atPath: path)).isEmpty else {
            throw HostGitEmptyDirectoryError.notEmpty
        }
        return HostGitExecutablePaths.realPath(path) ?? path
        #endif
    }

    // MARK: Private

    /// The locked environment of the version probe and the `xcrun` lookup (section 3.4): no repository, no system or
    /// global config.
    private static func probeEnvironment(searchPath: [String]) -> [String: String] {
        [
            "PATH": searchPath.joined(separator: String(HostGitExecutablePaths.searchPathSeparator)),
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_OPTIONAL_LOCKS": "0",
            "GIT_PAGER": "cat",
            "GIT_EDITOR": "true",
            "GIT_SEQUENCE_EDITOR": "true",
            "GIT_ASKPASS": "",
            "GIT_ALLOW_PROTOCOL": HostGitHardening.networkProtocols,
            "LC_ALL": "C",
        ]
    }

    /// LOG1's `kind=`.
    private static func kind(of path: String, throughShim: Bool) -> String {
        if throughShim || path.hasPrefix("/Library/Developer/") || path.contains("/Contents/Developer/") {
            return "apple"
        }
        let homebrew = ["/opt/homebrew/", "/usr/local/Cellar/", "/usr/local/Homebrew/", "/home/linuxbrew/"]
        if homebrew.contains(where: { path.hasPrefix($0) }) { return "homebrew" }
        return "other"
    }

    #if os(macOS)
    private struct ShimPaths {
        let shim: String
        let xcrun: String
        let selectionLink: String
    }

    private static func appleShimPaths() -> ShimPaths {
        #if DEBUG
        if let test = testAppleShim {
            return ShimPaths(shim: test.shim, xcrun: test.xcrun, selectionLink: test.selectionLink)
        }
        #endif
        return ShimPaths(shim: "/usr/bin/git", xcrun: "/usr/bin/xcrun", selectionLink: "/var/db/xcode_select_link")
    }

    /// `xcrun --find git`, once per selection (the link's target and `DEVELOPER_DIR`). Nil when `xcrun` fails or names a
    /// program that is not an executable regular file outside every agent-writable root: the runner then reports today's
    /// spawn failure.
    private static func resolveThroughXcrun(
        _ paths: ShimPaths, searchPath: [String], trust: HostGitTrustSnapshot
    ) async -> String? {
        let selection = HostGitExecutablePaths.linkTarget(paths.selectionLink) ?? ""
        let developerDirectory = ProcessInfo.processInfo.environment["DEVELOPER_DIR"]
        let key = "\(paths.xcrun)\u{1F}\(selection)\u{1F}\(developerDirectory ?? "")"
        if let known = HostGitExecutableCache.shared.xcrunResult(forKey: key) { return known }
        // Round 6i (review Y §7 X3): an `xcrun --find git` of this selection that failed or timed out less than
        // `versionBackoff` ago (Y6g-9's window) is not run again: nil at once (today's spawn failure). Before, a hanging
        // `xcrun` added its whole bound (10 s) to every call. A success clears it (`record(xcrunResult:forKey:)`).
        if HostGitExecutableCache.shared.xcrunFailedRecently(forKey: key, within: HostGitExecutables.versionBackoff) {
            return nil
        }
        // Round 6f (integration 5a open item c, H3-D138): one `xcrun --find git` per selection at a time; callers that
        // arrive while it runs await it.
        let xcrun = paths.xcrun
        return await HostGitExecutableInFlight.shared.xcrunLookup(key: key) { () async -> String? in
            // Could not even make the empty directory: nothing ran, nothing remembered.
            guard let cwd = try? HostGitExecutables.emptyWorkingDirectory() else { return nil }
            var environment = HostGitExecutables.probeEnvironment(searchPath: searchPath)
            if let developerDirectory { environment["DEVELOPER_DIR"] = developerDirectory }
            let captured = await HostGitExecutableProcess.capture(
                xcrun, ["--find", "git"], environment: environment, cwd: cwd, timeout: HostGitExecutables.lookupTimeout)
            // Round 6g (review RB, RB6f-2): the time-out line from this task (the first caller's task-local values).
            if captured.timedOut { HostGitExecutables.logTimeout(what: "xcrun") }
            guard let output = captured.result, output.status == 0 else {
                // Round 6i (X3): a time-out or a failed run is remembered (a program that could not start is not).
                if captured.timedOut || captured.result != nil {
                    HostGitExecutableCache.shared.recordXcrunFailure(forKey: key)
                }
                return nil
            }
            let line = output.output.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            let candidate = line.trimmingCharacters(in: .whitespaces)
            guard candidate.hasPrefix("/"), HostGitExecutablePaths.isExecutableRegularFile(candidate),
                  let resolved = HostGitExecutablePaths.realPath(candidate), !trust.isInsideAgentWritableRoot(resolved)
            else {
                HostGitExecutableCache.shared.recordXcrunFailure(forKey: key)
                return nil
            }
            HostGitExecutableCache.shared.record(xcrunResult: resolved, forKey: key)
            return resolved
        }
    }
    #endif
}

#if DEBUG
/// Tests only: the Apple shim's three paths, in place of `/usr/bin/git`, `/usr/bin/xcrun` and `/var/db/xcode_select_link`.
struct HostGitAppleShimPaths: Sendable {
    let shim: String
    let xcrun: String
    let selectionLink: String
}

extension HostGitExecutables {
    /// Tests only: task-local Apple-shim paths (macOS; H3-D40).
    @TaskLocal static var testAppleShim: HostGitAppleShimPaths?
    /// Tests only (round 6g, RB6f-2 and RB6f-7): while set, the bound of the `version` probe and the `xcrun` lookup
    /// instead of `versionProbeTimeout` (nil: 10 s). Read in the in-flight task, which inherits the first caller's value.
    @TaskLocal static var testCaptureTimeout: TimeInterval?
    /// Tests only (round 6h, Y6g-9): while set, the back-off after a timed-out `version` probe instead of
    /// `versionBackoffInterval` (nil: 60 s), read by each lookup's caller when it decides whether to probe.
    @TaskLocal static var testVersionBackoff: TimeInterval?
}
#endif

// MARK: - Private helpers

private enum HostGitEmptyDirectoryError: Error {
    case cannotCreate(Int32)
    case notOwnDirectory
    case notEmpty
}

/// The version per file identity and the `xcrun` result per selection, process-wide and lock-protected.
private final class HostGitExecutableCache: @unchecked Sendable {
    static let shared = HostGitExecutableCache()

    private let lock = NSLock()
    private var versions: [String: HostGitVersion?] = [:]
    private var xcrunResults: [String: String] = [:]
    /// Round 6h (Y6g-9): when the last `version` probe of an identity timed out; removed when a probe completes.
    private var timeouts: [String: Date] = [:]

    /// `.some(nil)` is a probed identity whose version did not parse.
    func version(forIdentity identity: String) -> HostGitVersion?? {
        lock.withLock { versions[identity] }
    }

    /// True when the identity was not known yet (so LOG1 is written once per identity).
    func record(version: HostGitVersion?, forIdentity identity: String) -> Bool {
        lock.withLock {
            timeouts[identity] = nil
            guard versions[identity] == nil else { return false }
            versions[identity] = .some(version)
            return true
        }
    }

    /// Round 6h (Y6g-9): a `version` probe of `identity` timed out now.
    func recordTimeout(identity: String) {
        lock.withLock { timeouts[identity] = Date() }
    }

    /// Round 6h (Y6g-9): whether a `version` probe of `identity` timed out less than `window` seconds ago.
    func timedOutRecently(identity: String, within window: TimeInterval) -> Bool {
        lock.withLock {
            guard let at = timeouts[identity] else { return false }
            return Date().timeIntervalSince(at) < window
        }
    }

    func xcrunResult(forKey key: String) -> String? {
        lock.withLock { xcrunResults[key] }
    }

    func record(xcrunResult: String, forKey key: String) {
        lock.withLock {
            xcrunResults[key] = xcrunResult
            xcrunFailures[key] = nil
        }
    }

    /// Round 6i (review Y §7 X3): when the last `xcrun --find git` of a selection key failed or timed out.
    private var xcrunFailures: [String: Date] = [:]

    func recordXcrunFailure(forKey key: String) {
        lock.withLock { xcrunFailures[key] = Date() }
    }

    func xcrunFailedRecently(forKey key: String, within window: TimeInterval) -> Bool {
        lock.withLock {
            guard let at = xcrunFailures[key] else { return false }
            return Date().timeIntervalSince(at) < window
        }
    }
}

/// Runs a program with a bounded wait and returns its exit status and standard output, or that it could not start or
/// did not finish in time.
private enum HostGitExecutableProcess {
    /// Round 6g (review RB, RB6f-2): what `capture` answers. `result` nil: the program could not start (`timedOut`
    /// false) or did not finish within the bound (`timedOut` true).
    fileprivate struct Captured: Sendable {
        let result: (status: Int32, output: String)?
        let timedOut: Bool
    }

    /// Round 6g (review RB, RB6f-7): how long a timed-out child has after SIGTERM before it gets SIGKILL.
    fileprivate static let killGrace: TimeInterval = 1

    fileprivate struct Box: @unchecked Sendable {
        let process: Process
        let pipe: Pipe
    }

    fileprivate final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Captured, Never>?

        init(_ continuation: CheckedContinuation<Captured, Never>) {
            self.continuation = continuation
        }

        /// True when this call resumed the continuation (the first one does).
        @discardableResult
        func resume(_ value: Captured) -> Bool {
            let pending = lock.withLock { () -> CheckedContinuation<Captured, Never>? in
                defer { continuation = nil }
                return continuation
            }
            pending?.resume(returning: value)
            return pending != nil
        }
    }

    /// Round 6g (review RB, RB6f-7): set by the reader thread once `waitUntilExit` returned. Round 6h (review Y, Y6g-12):
    /// that is not where the child is reaped. On Darwin Foundation reaps it in its own termination handler (a dispatch
    /// source) before `waitUntilExit` returns, so this flag is set somewhat after the reap; what keeps the kill after the
    /// grace from signalling a process id given to another process is `Process.isRunning`, which turns false at that reap.
    /// A window remains between the reap and the `isRunning` read, plus the check-then-`kill`: microseconds, and macOS
    /// hands out process ids in sequence, so a reuse inside it is not practical (stated).
    fileprivate final class Reaped: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false

        var value: Bool { lock.withLock { done } }
        func set() { lock.withLock { done = true } }
    }

    /// Round 6f (integration 5a open item c, cause 1; H3-D138): the read to end of file and the wait run on a thread of
    /// their own, not in a `DispatchQueue.global()` block: with the global pool full of blocked reads (another suite's
    /// `Process` pipes), the block could start after the 10 s timer and the probe answered nil (`unreadable-config`
    /// downstream). The timer stays on a queue (it blocks nothing).
    ///
    /// Round 6g (review RB, RB6f-2 and RB6f-7): the answer says whether the timer won (`Captured.timedOut`); the
    /// `hostgit.executable.timeout` line is the caller's, written in the task that awaited it (a dispatch block has no
    /// task-local values, so a test's log capture never saw it). A timed-out child gets SIGTERM, and SIGKILL when it is
    /// still running `killGrace` later (it may ignore SIGTERM: an ignored disposition of this process survives `exec`
    /// through `Process`). Its exit closes the pipe, so the reader thread's read ends, `waitUntilExit` returns (Foundation's
    /// termination handler has reaped it; round 6h, Y6g-12) and the thread ends. Stated limit: a grandchild that keeps the pipe's write end open keeps the reader thread blocked until
    /// it exits (`git version` and `xcrun --find git` start none that outlives them).
    fileprivate static func capture(
        _ executable: String, _ arguments: [String], environment: [String: String], cwd: String,
        timeout: TimeInterval
    ) async -> Captured {
        await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.environment = environment
            process.currentDirectoryURL = URL(fileURLWithPath: cwd)
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                once.resume(Captured(result: nil, timedOut: false))
                return
            }
            let box = Box(process: process, pipe: pipe)
            let reaped = Reaped()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                guard once.resume(Captured(result: nil, timedOut: true)) else { return }
                if !reaped.value, box.process.isRunning { box.process.terminate() }
                DispatchQueue.global().asyncAfter(deadline: .now() + HostGitExecutableProcess.killGrace) {
                    guard !reaped.value, box.process.isRunning else { return }
                    #if os(Windows)
                    box.process.terminate()
                    #else
                    _ = kill(box.process.processIdentifier, SIGKILL)
                    #endif
                }
            }
            let reader = Thread {
                let data = box.pipe.fileHandleForReading.readDataToEndOfFile()
                box.process.waitUntilExit()
                reaped.set()
                once.resume(Captured(
                    result: (status: box.process.terminationStatus, output: String(decoding: data, as: UTF8.self)),
                    timedOut: false))
            }
            reader.name = "nucleic.gitrunner.executable-probe"  // integration 6b: a classified (local) `nucleic.` family
            reader.start()
        }
    }
}

/// Round 6f (integration 5a open item c, H3-D138): the lookups in flight, so that callers arriving together share one
/// process: the `xcrun --find git` per selection key and the `git version` probe per file identity. The first caller
/// starts the work in a task (which inherits its task-local values) and every caller awaits that task; the entry is
/// removed when the work has finished, so nothing here outlives a lookup (the results that are kept are
/// `HostGitExecutableCache`'s, as before).
private final class HostGitExecutableInFlight: @unchecked Sendable {
    static let shared = HostGitExecutableInFlight()

    private let lock = NSLock()
    private var xcrunLookups: [String: Task<String?, Never>] = [:]
    private var versionProbes: [String: Task<HostGitVersion??, Never>] = [:]

    func xcrunLookup(key: String, _ work: @escaping @Sendable () async -> String?) async -> String? {
        let task = lock.withLock { () -> Task<String?, Never> in
            if let running = xcrunLookups[key] { return running }
            let started = Task<String?, Never> { await work() }
            xcrunLookups[key] = started
            return started
        }
        let result = await task.value
        lock.withLock {
            if xcrunLookups[key] == task { xcrunLookups[key] = nil }
        }
        return result
    }

    /// `.none`: not probed, or (round 6g, RB6f-7) the run did not complete: timed out or could not start (nothing
    /// recorded; the next lookup probes again); `.some(version)`: probed, `version` nil when it did not parse.
    func versionProbe(
        identity: String, _ work: @escaping @Sendable () async -> HostGitVersion??
    ) async -> HostGitVersion?? {
        let task = lock.withLock { () -> Task<HostGitVersion??, Never> in
            if let running = versionProbes[identity] { return running }
            let started = Task<HostGitVersion??, Never> { await work() }
            versionProbes[identity] = started
            return started
        }
        let result = await task.value
        lock.withLock {
            if versionProbes[identity] == task { versionProbes[identity] = nil }
        }
        return result
    }
}

/// Path arithmetic and the few `stat` calls of this file.
private enum HostGitExecutablePaths {
    #if os(Windows)
    fileprivate static let searchPathSeparator: Character = ";"
    #else
    fileprivate static let searchPathSeparator: Character = ":"
    #endif

    fileprivate static func isAbsolute(_ path: String) -> Bool {
        #if os(Windows)
        let scalars = Array(path.unicodeScalars)
        if path.hasPrefix("\\\\") || path.hasPrefix("/") { return true }
        return scalars.count >= 3 && scalars[1] == ":" && (scalars[2] == "\\" || scalars[2] == "/")
        #else
        return path.hasPrefix("/")
        #endif
    }

    /// Lexically standardised: no `.`, `..` or empty components (POSIX); unchanged on Windows. Round 6e (review A1 S5, the
    /// w1 and wiring reports' open item): cut at the byte `/` (`HostPathBytes.components`) and compared by bytes, no longer
    /// at grapheme clusters (`/` followed by a combining mark was one cluster, so `/a/\u{301}b/..` kept a piece the kernel
    /// pops). A `..` at `/` stays at `/`, as the kernel resolves `/..` (the PATH entry is still `realpath`-checked after).
    fileprivate static func standardized(_ path: String) -> String {
        #if os(Windows)
        return path
        #else
        var parts: [String] = []
        for part in HostPathBytes.components(path, omittingEmpty: true) {
            if HostPathBytes.same(part, ".") { continue }
            if HostPathBytes.same(part, "..") {
                if !parts.isEmpty { parts.removeLast() }
                continue
            }
            parts.append(part)
        }
        return "/" + parts.joined(separator: "/")
        #endif
    }

    fileprivate static func join(_ directory: String, _ name: String) -> String {
        #if os(Windows)
        return directory.hasSuffix("\\") || directory.hasSuffix("/") ? directory + name : directory + "\\" + name
        #else
        return directory.hasSuffix("/") ? directory + name : directory + "/" + name
        #endif
    }

    fileprivate static func executableNames(_ name: String) -> [String] {
        #if os(Windows)
        return name.lowercased().hasSuffix(".exe") ? [name] : [name + ".exe", name]
        #else
        return [name]
        #endif
    }

    /// `realpath`; nil when the path does not resolve.
    static func realPath(_ path: String) -> String? {
        #if os(Windows)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        #else
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
        #endif
    }

    fileprivate static func isExecutableRegularFile(_ path: String) -> Bool {
        #if os(Windows)
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
        #else
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return false }
        return access(path, X_OK) == 0
        #endif
    }

    /// The target of a link, as written; nil when `path` is not a readable link.
    fileprivate static func linkTarget(_ path: String) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: path)
    }

    /// realpath, device, inode, size and modification time of a resolved file (section 3.4).
    fileprivate static func identityKey(_ path: String) -> String? {
        #if os(Windows)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let device = (attributes[.systemNumber] as? NSNumber)?.uint64Value ?? 0
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return "\(path)|\(device)|\(inode)|\(size)|\(modified)"
        #else
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        #if canImport(Darwin)
        let modified = "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
        #else
        let modified = "\(info.st_mtim.tv_sec).\(info.st_mtim.tv_nsec)"
        #endif
        return "\(path)|\(info.st_dev)|\(info.st_ino)|\(info.st_size)|\(modified)"
        #endif
    }
}
