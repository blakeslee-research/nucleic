import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Synchronization

/// The confinement's state in this process (freeze (b.3), (b.5); the owner's O-3 "In the helper"): the root source the
/// host installs once, the scratch-area pool, the start-up self-test and the compiled-profile cache. One process-wide
/// instance (`shared`), so the host's runner and (from round SB3) the package's runner use the same roots, areas and
/// profiles. Tests make their own instance with a temporary data root; `shared` is never started by a test.
///
/// Nothing runs until `start`: no folder, no helper, no self-test. The host calls `start` only when its switch is on.
@_spi(HostSafety) public actor HostGitConfinementState {
    @_spi(HostSafety) public static let shared = HostGitConfinementState(settings: Settings())

    /// Timings and sizes; tests shorten them.
    struct Settings: Sendable {
        /// How long `status()` waits for a running self-test.
        var selfTestWait: Duration = .seconds(10)
        /// The longest one helper run may take before it is killed.
        var helperTimeout: Duration = .seconds(10)
        /// At most one self-test re-run per this interval after a helper failure.
        var rerunInterval: Duration = .seconds(60)
        /// Compiled profiles kept in memory (least recently used dropped).
        var cacheLimit = 256
        var launchID = HostGitConfinementPool.newLaunchID()
    }

    /// The test seam for the self-test wait (shortened by a task-local, never by an argument).
    @TaskLocal static var testSelfTestWait: Duration?

    /// How a confined call applies its profile: a compiled profile on descriptor 4 (way b), or the helper compiling the
    /// text itself (way a, when way b deviated in the self-test).
    enum ApplyMode: Sendable, Equatable {
        case compiled
        case textual
    }

    struct SelfTestResult: Sendable, Equatable {
        let status: HostGitConfinementStatus
        let mode: ApplyMode
        /// A failure that is not the confinement's: the self-test never reached the helper, because the data folder did
        /// not exist yet, or the pool could not lease its one-off folder (the host's root source said the data root lay
        /// inside a project that instant), or the fixture could not be made. `status()` re-runs such a self-test (at
        /// most once per `rerunInterval`), so that one early or transient failure does not read as "this project cannot
        /// be protected" for the whole launch. A refusal by the helper or the operating system is never retryable.
        var retryable = false
    }

    private struct Installed: Sendable {
        let rootSource: @Sendable () -> [String]
        let dataRoot: URL
        /// Nil while the data root did not resolve (`launchSelfTest` makes it when it does).
        var pool: HostGitConfinementPool?
        let helperPath: String?
        let helperIdentity: HostGitConfinementHelperIdentity?
    }

    let settings: Settings
    /// Set once by `start`; read without the actor by `roots()` and `leaseArea(repository:)`.
    private let installed = Mutex<Installed?>(nil)
    private var selfTestGeneration = 0
    private var selfTestRunning = false
    private var result: SelfTestResult?
    private var helperChanged = false
    private var lastRerun: ContinuousClock.Instant?
    private var cache: HostGitConfinementProfileCache
    /// Test seams: how many compiles and self-tests ran.
    private(set) var compileCount = 0
    private(set) var selfTestCount = 0

    init(settings: Settings) {
        self.settings = settings
        self.cache = HostGitConfinementProfileCache(limit: settings.cacheLimit)
    }

    // MARK: the approved members

    /// Installs the root source and the data root, ONCE per process: a second call changes nothing (logged
    /// `hostgit.confine.start again=1`). Then, detached: the sweep of earlier launches' areas and the self-test.
    @_spi(HostSafety) public func start(
        dataRoot: URL, helperPath: String?, agentWritableRoots: @escaping @Sendable () -> [String]
    ) {
        let candidate = Installed(
            rootSource: agentWritableRoots, dataRoot: dataRoot,
            pool: HostGitConfinementPool(dataRoot: dataRoot, launchID: settings.launchID, rootSource: agentWritableRoots),
            helperPath: helperPath,
            helperIdentity: helperPath.flatMap(HostGitConfinementHelperIdentity.of))
        let first = installed.withLock { current -> Bool in
            guard current == nil else { return false }
            current = candidate
            return true
        }
        guard first else {
            HostGitConfinementLog.record("hostgit.confine.start again=1")
            return
        }
        HostGitConfinementLog.record(
            "hostgit.confine.start helper=\(helperPath == nil ? 0 : 1) pool=\(candidate.pool == nil ? 0 : 1)")
        launchSelfTest(sweepFirst: true)
    }

    /// The status, waiting at most `selfTestWait` (10 s) for a running self-test; `.pending` before `start` and after
    /// the wait. A helper that changed on disk since `start` (device, inode, size or time) is refused until relaunch.
    @_spi(HostSafety) public func status() async -> HostGitConfinementStatus {
        guard let installed = installed.withLock({ $0 }) else { return .pending }
        if helperChanged { return .unavailable(.helperRefused) }
        await waitForSelfTest()
        // A self-test that failed for a reason that is not the confinement's (see `SelfTestResult.retryable`) is run
        // again, at most once per `rerunInterval`; the caller then gets the new answer, after the same bounded wait.
        if rerunSelfTestAfterEnvironmentalFailure() { await waitForSelfTest() }
        guard let result else { return .pending }
        if let path = installed.helperPath, HostGitConfinementHelperIdentity.of(path) != installed.helperIdentity {
            helperChanged = true
            HostGitConfinementLog.record("hostgit.confine.helper changed=1")
            return .unavailable(.helperRefused)
        }
        return result.status
    }

    /// After a call's helper failed (its status byte): one self-test re-run, at most once per `rerunInterval` (60 s),
    /// never while one runs. Never an unconfined retry of the call (that is the host's rule).
    @_spi(HostSafety) public func helperFailed(code: UInt8) async {
        HostGitConfinementLog.record("hostgit.confine.helper-failed code=\(code)")
        guard installed.withLock({ $0 != nil }), !selfTestRunning else { return }
        let now = ContinuousClock.now
        if let lastRerun, now - lastRerun < settings.rerunInterval { return }
        lastRerun = now
        launchSelfTest(sweepFirst: false)
    }

    /// The policy's agent-writable roots, from the source `start` installed (none before `start`).
    @_spi(HostSafety) public nonisolated func roots() -> HostGitConfinementRoots {
        let source = installed.withLock { $0?.rootSource }
        return HostGitConfinementRoots(policyPaths: source?() ?? [])
    }

    /// An area for one call of the repository whose (git common) directory is `commonDirectory`; nil before `start`,
    /// when the data root lies inside an agent-writable root, or when no area can be made.
    @_spi(HostSafety) public nonisolated func leaseArea(repository commonDirectory: String) -> HostGitConfinementArea? {
        guard let pool = installed.withLock({ $0?.pool }) else { return nil }
        return pool.lease(repository: commonDirectory)
    }

    /// The compiled profile for `plan` (the helper's compile mode, kept in memory only, never in a file), or nil: the
    /// call then runs with the helper compiling the text itself (still confined). A signing (G) plan names its lease's
    /// fresh folder, used once, so its profile is compiled for the call and not kept (one compile per signing call).
    @_spi(HostSafety) public func compiledProfile(for plan: HostGitConfinementPlan) async -> [UInt8]? {
        guard let helperPath = installed.withLock({ $0?.helperPath }), !helperChanged,
              let result, result.status == .available, result.mode == .compiled
        else { return nil }
        let key = plan.cacheKey
        if let blob = cache.value(for: key) {
            plan.delivery.markDelivered()
            return blob
        }
        compileCount += 1
        guard let blob = await HostGitConfinementHelperRun.compile(
            helperPath: helperPath, profileClass: plan.profileClass, tokens: plan.tokens, timeout: settings.helperTimeout)
        else {
            HostGitConfinementLog.record("hostgit.confine.compile result=failed")
            return nil
        }
        if plan.isCacheable { cache.insert(blob, for: key) }
        // `wrap` announces it to the helper from now on (R1-L2): the host passes this blob on descriptor 4.
        plan.delivery.markDelivered()
        return blob
    }

    // MARK: internal

    /// The apply mode the last self-test chose (nil while none finished). A test seam.
    var applyMode: ApplyMode? { result?.mode }

    /// Waits at most `selfTestWait` for a running self-test.
    private func waitForSelfTest() async {
        guard result == nil, selfTestRunning else { return }
        let deadline = ContinuousClock.now + (Self.testSelfTestWait ?? settings.selfTestWait)
        while result == nil, selfTestRunning, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Runs the self-test again when the last one failed for a reason that is not the confinement's; true when it did.
    private func rerunSelfTestAfterEnvironmentalFailure() -> Bool {
        guard let result, result.retryable, !selfTestRunning else { return false }
        let now = ContinuousClock.now
        if let lastRerun, now - lastRerun < settings.rerunInterval { return false }
        lastRerun = now
        HostGitConfinementLog.record("hostgit.confine.selftest rerun=environment")
        launchSelfTest(sweepFirst: false)
        return true
    }

    private func launchSelfTest(sweepFirst: Bool) {
        guard var snapshot = installed.withLock({ $0 }) else { return }
        var sweepFirst = sweepFirst
        // The pool is made once at `start`; a data folder that did not exist yet then (the first launch of a fresh install,
        // or a test that names the folder before it is created) leaves it nil, and nothing else would ever make it. Try
        // again now that a self-test is wanted: the pool then serves every later lease too, and the earlier launches'
        // areas are swept at this first run.
        if snapshot.pool == nil,
           let made = HostGitConfinementPool(
               dataRoot: snapshot.dataRoot, launchID: settings.launchID, rootSource: snapshot.rootSource)
        {
            installed.withLock { $0?.pool = made }
            snapshot.pool = made
            sweepFirst = true
            HostGitConfinementLog.record("hostgit.confine.pool late=1")
        }
        selfTestGeneration += 1
        selfTestCount += 1
        selfTestRunning = true
        result = nil
        let generation = selfTestGeneration
        let timeout = settings.helperTimeout
        let captured = snapshot
        let sweeps = sweepFirst
        Task.detached { [weak self] in
            if sweeps { captured.pool?.sweep() }
            let outcome = await HostGitConfinementSelfTest.run(
                helperPath: captured.helperPath, pool: captured.pool, timeout: timeout)
            await self?.finishSelfTest(outcome, generation: generation)
        }
    }

    private func finishSelfTest(_ outcome: SelfTestResult, generation: Int) {
        guard generation == selfTestGeneration else { return }
        result = outcome
        selfTestRunning = false
    }
}

/// The helper's file identity, taken at `start` and compared at every `status()` (freeze E9).
struct HostGitConfinementHelperIdentity: Sendable, Equatable {
    let device: UInt64
    let inode: UInt64
    let size: Int64
    let seconds: Int
    let nanoseconds: Int

    static func of(_ path: String) -> HostGitConfinementHelperIdentity? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        #if canImport(Darwin)
        let time = info.st_mtimespec
        #else
        let time = info.st_mtim
        #endif
        return HostGitConfinementHelperIdentity(
            device: UInt64(truncatingIfNeeded: info.st_dev), inode: UInt64(truncatingIfNeeded: info.st_ino),
            size: Int64(info.st_size), seconds: Int(time.tv_sec), nanoseconds: Int(time.tv_nsec))
    }
}

/// Compiled profiles by plan key (bytes), least recently used dropped beyond `limit`. Memory only.
struct HostGitConfinementProfileCache: Sendable {
    let limit: Int
    private var entries: [[UInt8]: (blob: [UInt8], used: Int)] = [:]
    private var clock = 0

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    var count: Int { entries.count }

    mutating func value(for key: [UInt8]) -> [UInt8]? {
        guard let entry = entries[key] else { return nil }
        clock += 1
        entries[key] = (entry.blob, clock)
        return entry.blob
    }

    mutating func insert(_ blob: [UInt8], for key: [UInt8]) {
        clock += 1
        entries[key] = (blob, clock)
        while entries.count > limit, let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key {
            entries.removeValue(forKey: oldest)
        }
    }
}

/// The start-up self-test (freeze (b.3); SBP §4.2.4): in a one-off folder `in/`, `in2/`, `out/f` (`orig`) and the link
/// `in/l` → `out/f`, for each class the helper runs `/bin/sh -c 'printf x >> l; printf z > ../out/g; printf y > ok;
/// cat ../out/f'` in `in` with every value `in` (the settings copy `in/ok`). (Not SBP's `: > ../out/g`: `:` is a POSIX
/// special built-in, and a refused redirection of one makes `sh` exit, so nothing after it would run: measured on
/// macOS 27.2.) Expected: the write through the link and the
/// write outside refused (`out/f` unchanged, same time; no `out/g`), `in/ok` written, no status byte; the read of
/// `out/f` refused for L, G, K and S when the folder lies under a read-denied prefix (else that control is skipped and
/// logged), allowed for N and C. First way a (the helper compiles the text) for all six; a deviation is
/// `.selfTestFailed`. Then way b: the profile compiled with every value `in`, applied on descriptor 4 with every
/// command-line value `in2`: the compiled profile must win (a helper that fell back to the text would allow `in2` and
/// refuse `in/ok`); a deviation switches this launch to way a. Nothing is persisted.
enum HostGitConfinementSelfTest {
    static let script = "printf x >> l; printf z > ../out/g; printf y > ok; cat ../out/f"
    static let original = Array("orig".utf8)

    static func run(
        helperPath: String?, pool: HostGitConfinementPool?, timeout: Duration
    ) async -> HostGitConfinementState.SelfTestResult {
        let started = ContinuousClock.now
        func finish(
            _ status: HostGitConfinementStatus, _ mode: HostGitConfinementState.ApplyMode, readControl: Bool,
            retryable: Bool = false)
            -> HostGitConfinementState.SelfTestResult
        {
            let elapsed = ContinuousClock.now - started
            let milliseconds = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
            let verdict: String
            switch status {
            case .available: verdict = "ok"
            case .pending: verdict = "pending"
            case .unavailable(let reason): verdict = "failed code=\(reason.rawValue)"
            }
            HostGitConfinementLog.record(
                "hostgit.confine.selftest result=\(verdict) classes=6 mode=\(mode == .compiled ? "b" : "a") "
                    + "read-control=\(readControl ? "on" : "off") ms=\(milliseconds)")
            return HostGitConfinementState.SelfTestResult(status: status, mode: mode, retryable: retryable)
        }
        guard let helperPath else { return finish(.unavailable(.helperMissing), .textual, readControl: false) }
        guard HostGitConfinementPaths.isTrustedEntry(helperPath, directory: false) else {
            return finish(.unavailable(.helperRefused), .textual, readControl: false)
        }
        guard let pool, let folder = pool.leaseSelfTestFolder() else {
            return finish(.unavailable(.selfTestFailed), .textual, readControl: false, retryable: true)
        }
        defer { folder.release() }
        let base = folder.path
        let fixture = Fixture(base: base)
        guard fixture.make() else {
            return finish(.unavailable(.selfTestFailed), .textual, readControl: false, retryable: true)
        }
        let readControl = HostGitConfinement.readDeniedPrefixes.contains {
            HostGitConfinementPaths.isInside(base, root: $0)
        }
        // A helper run that did not finish in time (a loaded Mac), or could not be started, says nothing about the
        // confinement: `check` answers nil, and the self-test is `retryable` like any other failure that is the
        // environment's (`status()` runs it again).
        for profileClass in HostGitConfinementClass.allCases {
            let passed = await fixture.check(
                profileClass, helperPath: helperPath, compiled: false, readControl: readControl, timeout: timeout)
            if passed == nil {
                return finish(.unavailable(.selfTestFailed), .textual, readControl: readControl, retryable: true)
            }
            if passed != true { return finish(.unavailable(.selfTestFailed), .textual, readControl: readControl) }
        }
        for profileClass in HostGitConfinementClass.allCases {
            let passed = await fixture.check(
                profileClass, helperPath: helperPath, compiled: true, readControl: readControl, timeout: timeout)
            if passed == nil {
                return finish(.unavailable(.selfTestFailed), .textual, readControl: readControl, retryable: true)
            }
            if passed != true { return finish(.available, .textual, readControl: readControl) }
        }
        return finish(.available, .compiled, readControl: readControl)
    }

    struct Fixture {
        let base: String
        var inside: String { base + "/in" }
        var other: String { base + "/in2" }
        var outside: String { base + "/out" }
        var target: String { outside + "/f" }

        func make() -> Bool {
            let manager = FileManager.default
            do {
                for folder in [inside, other, outside] {
                    try manager.createDirectory(
                        atPath: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                }
                guard manager.createFile(atPath: target, contents: Data(HostGitConfinementSelfTest.original)) else {
                    return false
                }
                try manager.createSymbolicLink(atPath: inside + "/l", withDestinationPath: target)
                try manager.createSymbolicLink(atPath: other + "/l", withDestinationPath: target)
                return true
            } catch {
                return false
            }
        }

        /// The 43 values for one class with every slot `folder` (the settings copy `folder/ok`).
        func tokens(_ folder: String) -> [String] {
            HostGitConfinementKey.all.map { key in
                switch key {
                case "COPY": return "COPY=\(folder)/ok"
                case "COPYLOCK": return "COPYLOCK=\(folder)/ok.lock"
                default: return "\(key)=\(folder)"
                }
            }
        }

        func check(
            _ profileClass: HostGitConfinementClass, helperPath: String, compiled: Bool, readControl: Bool,
            timeout: Duration
        ) async -> Bool? {
            let manager = FileManager.default
            for leftover in [inside + "/ok", other + "/ok", outside + "/g"] { try? manager.removeItem(atPath: leftover) }
            guard let before = try? manager.attributesOfItem(atPath: target)[.modificationDate] as? Date else {
                return false
            }
            var profile: [UInt8]?
            var commandLineFolder = inside
            if compiled {
                let compileArguments = [HostGitConfinement.protocolVersion, "compile", profileClass.rawValue] + tokens(inside)
                guard let compiledRun = await HostGitConfinementHelperRun.run(
                    helperPath: helperPath, arguments: compileArguments, workingDirectory: nil, profile: nil,
                    outputLimit: 64 * 1024, timeout: timeout), !compiledRun.timedOut
                else { return nil }
                guard compiledRun.statusByte == nil, compiledRun.exit == 0,
                      (1...HostGitConfinementHelperRun.maximumProfileBytes).contains(compiledRun.output.count)
                else { return false }
                profile = compiledRun.output
                commandLineFolder = other
            }
            // The compiled profile is announced (`L+`, R1-L2); without the announcement the helper never reads 4.
            let arguments = [
                HostGitConfinement.protocolVersion,
                HostGitConfinement.classArgument(profileClass, announcesProfile: profile != nil),
            ] + tokens(commandLineFolder)
                + ["--", "/bin/sh", "-c", HostGitConfinementSelfTest.script]
            guard let outcome = await HostGitConfinementHelperRun.run(
                helperPath: helperPath, arguments: arguments, workingDirectory: inside, profile: profile,
                outputLimit: 4096, timeout: timeout), !outcome.timedOut
            else { return nil }
            guard outcome.statusByte == nil else { return false }
            guard manager.contents(atPath: target).map(Array.init) == HostGitConfinementSelfTest.original,
                  let after = try? manager.attributesOfItem(atPath: target)[.modificationDate] as? Date, after == before,
                  !manager.fileExists(atPath: outside + "/g"),
                  manager.contents(atPath: inside + "/ok").map(Array.init) == Array("y".utf8)
            else { return false }
            let readsAreFree = profileClass == .network || profileClass == .clone
            if readsAreFree { return outcome.output == HostGitConfinementSelfTest.original }
            if readControl { return outcome.output.isEmpty }
            return true
        }
    }
}

/// What one helper run gave.
struct HostGitConfinementHelperOutcome: Sendable, Equatable {
    /// The exit status, or nil when the helper ended by a signal.
    let exit: Int32?
    /// The byte on descriptor 3, if the helper wrote one.
    let statusByte: UInt8?
    /// Standard output, at most the run's limit.
    let output: [UInt8]
    let timedOut: Bool
}

/// Runs the helper for the module's own needs (the self-test and compile mode), on a dedicated thread: descriptor 0
/// and 2 are `/dev/null`, 1 a pipe, 3 the status pipe, 4 the profile pipe when one is given (written before the
/// spawn), every other descriptor closed; own process group, killed with the group after `timeout`. Darwin only (the
/// helper exists only there); elsewhere nil.
enum HostGitConfinementHelperRun {
    /// The largest compiled profile handed to the helper on a pipe: the helper's bound (16384 bytes, SB1-H, accepted by
    /// the supervisor instead of the freeze's 8 KiB: a real L or G profile is 8 to 11 KB); a pipe takes 65,536 bytes
    /// without blocking. A larger profile is not cached and the call runs way a.
    static let maximumProfileBytes = 16384

    static func compile(
        helperPath: String, profileClass: HostGitConfinementClass, tokens: [String], timeout: Duration
    ) async -> [UInt8]? {
        let arguments = [HostGitConfinement.protocolVersion, "compile", profileClass.rawValue] + tokens
        guard let outcome = await run(
            helperPath: helperPath, arguments: arguments, workingDirectory: nil, profile: nil,
            outputLimit: 64 * 1024, timeout: timeout),
            !outcome.timedOut, outcome.statusByte == nil, outcome.exit == 0,
            (1...maximumProfileBytes).contains(outcome.output.count)
        else { return nil }
        return outcome.output
    }

    static func run(
        helperPath: String, arguments: [String], workingDirectory: String?, profile: [UInt8]?, outputLimit: Int,
        timeout: Duration
    ) async -> HostGitConfinementHelperOutcome? {
        await withCheckedContinuation { continuation in
            let thread = Thread {
                continuation.resume(
                    returning: runBlocking(
                        helperPath: helperPath, arguments: arguments, workingDirectory: workingDirectory,
                        profile: profile, outputLimit: outputLimit, timeout: timeout))
            }
            thread.start()
        }
    }

    #if canImport(Darwin)
    /// A pipe whose two ends are at descriptor 10 or above, close-on-exec (so `addHelperPipes` never meets 3 or 4).
    private static func highPipe() -> (read: Int32, write: Int32)? {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return nil }
        let read = fcntl(ends[0], F_DUPFD_CLOEXEC, 10)
        let write = fcntl(ends[1], F_DUPFD_CLOEXEC, 10)
        close(ends[0])
        close(ends[1])
        guard read >= 0, write >= 0 else {
            if read >= 0 { close(read) }
            if write >= 0 { close(write) }
            return nil
        }
        return (read, write)
    }

    static func runBlocking(
        helperPath: String, arguments: [String], workingDirectory: String?, profile: [UInt8]?, outputLimit: Int,
        timeout: Duration
    ) -> HostGitConfinementHelperOutcome? {
        if let profile, profile.count > maximumProfileBytes { return nil }
        guard let status = highPipe() else { return nil }
        guard let output = highPipe() else {
            close(status.read)
            close(status.write)
            return nil
        }
        var profilePipe: (read: Int32, write: Int32)?
        if let profile {
            guard let made = highPipe() else {
                for descriptor in [status.read, status.write, output.read, output.write] { close(descriptor) }
                return nil
            }
            let written = profile.withUnsafeBytes { write(made.write, $0.baseAddress, $0.count) }
            close(made.write)
            guard written == profile.count else {
                close(made.read)
                for descriptor in [status.read, status.write, output.read, output.write] { close(descriptor) }
                return nil
            }
            profilePipe = (made.read, -1)
        }
        var childEnds = [status.write, output.write]
        if let profilePipe { childEnds.append(profilePipe.read) }
        defer { for descriptor in childEnds { close(descriptor) } }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, output.write, 1) == 0,
              posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0) == 0,
              HostGitConfinement.addHelperPipes(
                to: &actions, statusWriteEnd: status.write, profileReadEnd: profilePipe?.read) == 0
        else {
            close(status.read)
            close(output.read)
            return nil
        }
        if let workingDirectory {
            guard posix_spawn_file_actions_addchdir(&actions, workingDirectory) == 0 else {
                close(status.read)
                close(output.read)
                return nil
            }
        }
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        var defaults = sigset_t()
        sigemptyset(&defaults)
        sigaddset(&defaults, SIGPIPE)
        posix_spawnattr_setsigmask(&attributes, &emptyMask)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        posix_spawnattr_setpgroup(&attributes, 0)
        posix_spawnattr_setflags(
            &attributes,
            Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETPGROUP))

        let argv = ([helperPath] + arguments).map { strdup($0) }
        // Review note N3: a development (ad-hoc signed) helper honours `DYLD_*`; none reaches the module's own runs.
        let environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DYLD_") }
            .map { strdup("\($0.key)=\($0.value)") }
        defer {
            for pointer in argv { free(pointer) }
            for pointer in environment { free(pointer) }
        }
        var pid: pid_t = 0
        let spawned = (argv + [nil]).withUnsafeBufferPointer { argumentPointers in
            (environment + [nil]).withUnsafeBufferPointer { environmentPointers in
                posix_spawn(
                    &pid, helperPath, &actions, &attributes,
                    UnsafeMutablePointer(mutating: argumentPointers.baseAddress!),
                    UnsafeMutablePointer(mutating: environmentPointers.baseAddress!))
            }
        }
        for descriptor in childEnds { close(descriptor) }
        childEnds = []
        guard spawned == 0 else {
            close(status.read)
            close(output.read)
            return nil
        }

        let deadline = ContinuousClock.now + timeout
        var collected: [UInt8] = []
        var statusByte: UInt8?
        var open = [output.read, status.read]
        var timedOut = false
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !open.isEmpty {
            let remaining = deadline - ContinuousClock.now
            if remaining <= .zero {
                timedOut = true
                break
            }
            let milliseconds = Int32(clamping: remaining.components.seconds * 1000 + 1)
            var descriptors = open.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            let ready = poll(&descriptors, nfds_t(descriptors.count), min(milliseconds, 200))
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            for entry in descriptors where entry.revents != 0 {
                let count = buffer.withUnsafeMutableBytes { read(entry.fd, $0.baseAddress, $0.count) }
                if count <= 0 {
                    open.removeAll { $0 == entry.fd }
                    continue
                }
                if entry.fd == status.read {
                    if statusByte == nil { statusByte = buffer[0] }
                } else if collected.count < outputLimit {
                    collected.append(contentsOf: buffer.prefix(min(count, outputLimit - collected.count)))
                }
            }
        }
        close(output.read)
        close(status.read)

        var waitStatus: Int32 = 0
        var reaped = false
        while !timedOut {
            let answer = waitpid(pid, &waitStatus, WNOHANG)
            if answer == pid {
                reaped = true
                break
            }
            if answer < 0, errno != EINTR { break }
            if ContinuousClock.now >= deadline {
                timedOut = true
                break
            }
            usleep(2000)
        }
        if !reaped {
            // Our own child, not yet reaped, so its pid (and group) cannot have been reused.
            kill(-pid, SIGKILL)
            kill(pid, SIGKILL)
            while waitpid(pid, &waitStatus, 0) < 0, errno == EINTR {}
        }
        let exited = waitStatus & 0x7f == 0
        let exit: Int32? = exited ? (waitStatus >> 8) & 0xff : nil
        return HostGitConfinementHelperOutcome(
            exit: timedOut ? nil : exit, statusByte: statusByte, output: collected, timedOut: timedOut)
    }
    #else
    static func runBlocking(
        helperPath: String, arguments: [String], workingDirectory: String?, profile: [UInt8]?, outputLimit: Int,
        timeout: Duration
    ) -> HostGitConfinementHelperOutcome? {
        nil
    }
    #endif
}
