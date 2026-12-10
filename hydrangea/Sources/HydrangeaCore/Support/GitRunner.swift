// Extraction shim: replaces Sources/NucleicCore/Git/GitRunner.swift for the standalone package.
import Foundation
import HydrangeaProtocol
#if os(Linux)
@_spi(HostSafety) import HydrangeaHostSafety
#endif

/// Result of one `git` invocation.
public struct GitCommandResult: Sendable {
    public let status: Int32
    public let stdout: String
    public let stderr: String
    public var ok: Bool { status == 0 }
}

/// The write end of a running command's stdin, handed to ``GitRunner/runStreamingInput(_:in:env:timeout:produce:)``'s
/// producer. Capacity one: `write` returns only once that chunk has been handed to the child in
/// full, so the producer is paced by the child's own consumption and never buffers the stream.
public struct GitStreamingInputSink: Sendable {
    private let writeImpl: @Sendable (Data) async throws -> Void

    fileprivate init(writeImpl: @escaping @Sendable (Data) async throws -> Void) {
        self.writeImpl = writeImpl
    }

    public func write(_ bytes: Data) async throws {
        try await writeImpl(bytes)
    }
}

public enum GitError: Error, Sendable, Equatable {
    case spawnFailed(String)
    /// A `git` command exited non-zero. `command` is redaction-safe (argv only, no env/content).
    case commandFailed(command: String, status: Int32, stderr: String)
    case timedOut(command: String, seconds: Double)
    case notAGitRepo(String)
    case baseResolutionFailed(ref: String, stderr: String)
    case dirtyTree(path: String)
    case worktreeExists(path: String)
}

/// Runs the git plumbing Hydrangea needs without Nucleic's host credential/process machinery.
public struct GitRunner: Sendable {
    public var executable: String

    /// The serial queue every pipe-create → fork/exec window runs on. Public so an embedding app's
    /// own git runner can spawn on this same queue: the serialization only closes the
    /// fd-inheritance race if it is process-wide.
    public static let spawnQueue = DispatchQueue(
        label: "hydrangea.gitrunner.spawn", qos: .utility)

    /// How a bare `git` is looked up: the embedder's chance to widen the search environment (the
    /// process environment overlaid with the call's own), e.g. with a GUI app's login-shell PATH,
    /// so SDK git runs the same binary as the app's. Nil — the default — searches it as given. Only
    /// the search is affected; the child's environment is left exactly as the caller composed it.
    public static var searchEnvironmentAugmenter:
        (@Sendable ([String: String]) -> [String: String])?
    {
        get { searchEnvironmentLock.withLock { installedSearchEnvironmentAugmenter } }
        set { searchEnvironmentLock.withLock { installedSearchEnvironmentAugmenter = newValue } }
    }
    private static let searchEnvironmentLock = NSLock()
    nonisolated(unsafe) private static var installedSearchEnvironmentAugmenter:
        (@Sendable ([String: String]) -> [String: String])?

    #if DEBUG
    /// h3-sdk-fix-7: tests only; called with the `init` target's resolved path after the last check, before the spawn.
    /// Task-local, never process-wide.
    @TaskLocal static var testAfterInitCheck: (@Sendable (String) -> Void)? = nil
    #endif

    public init(executable: String = "git") {
        self.executable = executable
    }

    /// Point `process` at an executable and give it its arguments and environment
    /// (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.1, 3.4 and 3.12.7). Foundation `Process` requires a
    /// concrete URL, so a bare name is resolved from the search environment's PATH, keeping only absolute entries outside
    /// the work tree that contains `cwd`: no entry is resolved against `cwd`. A resolved `git` is started by the SDK's rule
    /// (`HostGitHardening`); for a profiled call this returns the after-steps to run once the child has exited 0. Any other
    /// program is passed through with today's environment (3.1 step 2). Runs before the spawn slot is taken: the profile
    /// builder and the listings may run git through this runner themselves.
    private func pointAtExecutable(
        _ process: Process, args: [String], cwd: String, env: [String: String]
    ) async throws -> HostGitCallState? {
        var searchEnvironment = ProcessInfo.processInfo.environment
        for (key, value) in env { searchEnvironment[key] = value }
        var augmentedEnvironment: [String: String]?
        if let augment = Self.searchEnvironmentAugmenter {
            searchEnvironment = Self.augmentedSearchEnvironment(searchEnvironment, augment)
            augmentedEnvironment = searchEnvironment
        }

        let manager = FileManager.default
        let requested = executable as NSString
        var candidates: [URL] = []
        if requested.isAbsolutePath {
            candidates.append(URL(fileURLWithPath: executable))
        } else if executable.contains("/") || executable.contains("\\") {
            candidates.append(
                URL(fileURLWithPath: executable, relativeTo: URL(fileURLWithPath: cwd))
                    .standardizedFileURL)
        } else {
            #if os(Windows)
            let extensions = (searchEnvironment["PATHEXT"] ?? ".COM;.EXE;.BAT;.CMD")
                .split(separator: ";", omittingEmptySubsequences: true)
                .map(String.init)
            let names = requested.pathExtension.isEmpty
                ? [executable] + extensions.map { executable + $0.lowercased() }
                    + extensions.map { executable + $0.uppercased() }
                : [executable]
            #else
            let names = [executable]
            #endif
            for entry in HostGitHardening.filteredSearchPath(searchEnvironment["PATH"], cwd: cwd) {
                let directory = URL(fileURLWithPath: entry, isDirectory: true)
                for name in names {
                    candidates.append(directory.appendingPathComponent(name).standardizedFileURL)
                }
            }
        }

        let target = candidates.first { candidate in
            #if os(Windows)
            return manager.fileExists(atPath: candidate.path)
            #else
            return manager.isExecutableFile(atPath: candidate.path)
            #endif
        }
        guard let target else {
            throw GitError.spawnFailed("\(executable): not found on PATH")
        }

        guard HostGitHardening.isGit(resolvedPath: target.path) else {
            // Pass-through (3.1 step 2, H3-D58): today's prelude, unchanged.
            process.executableURL = target
            process.arguments = args
            var environment = ProcessInfo.processInfo.environment
            environment["GIT_TERMINAL_PROMPT"] = "0"
            environment["GIT_OPTIONAL_LOCKS"] = "0"
            for (key, value) in env { environment[key] = value }
            process.environment = environment
            return nil
        }

        // The program and its version (3.4): Apple's shim resolved, probed once per file identity, never refused.
        guard
            let resolved = await HostGitSDKVersionCache.shared.resolve(
                target.path, inheritedEnvironment: searchEnvironment)
        else {
            throw GitError.spawnFailed("\(executable): not found on PATH")
        }

        // The location (3.5.3 with step 5a).
        let found: (workTree: String?, gitDirectory: String, commonDirectory: String)?
        switch HostGitHardening.location(cwd: cwd, args: args) {
        case .failure(let refusal): throw refusal
        case .success(let location): found = location
        }
        let verbAt = HostGitHardening.verbIndex(of: args)
        let verb = verbAt.map { args[$0] } ?? ""
        let verbArguments = verbAt.map { Array(args[($0 + 1)...]) } ?? []

        // h3-sdk-fix-4-p2 (review 7 F2): an `init` keeps the identity of every folder on its target's resolved path,
        // compared again immediately before the spawn and after the call (`checkInitTargetBeforeSpawn`,
        // `checkInitTarget`). The package has no quarantine (4.3), so F4 has no counterpart here.
        var initTarget: HostGitSDKInitTarget?
        if found == nil, verb == "init" {
            switch HostGitHardening.initTarget(args: args, cwd: cwd) {
            case .failure(let refusal): throw refusal
            case .success(let target): initTarget = target
            }
        }

        // Step 5b and the alternates rule (reviews MF3, MF4) for every located call, before anything else runs; the
        // record is compared again once the child has exited (`checkWrittenNames`). Told this very call (h3-sdk-fix-3,
        // the app's round 5b): a verb that updates other refs walks every ref and reflog, now and after the call.
        var writtenNames: HostGitSDKWrittenNames?
        if let found {
            let packageRoot = HostGitSDKProfile.root(augmentedSearchEnvironment: augmentedEnvironment)
            switch HostGitHardening.writtenNames(
                gitDirectory: found.gitDirectory, commonDirectory: found.commonDirectory,
                packageRoot: packageRoot, forCall: args)
            {
            case .failure(let refusal): throw refusal
            case .success(let record): writtenNames = record
            }
        }

        // The profile (3.12.7) for every located call that is not an inert query.
        var profileDirectory: String?
        var requiredFilters: [String] = []
        var afterSteps: HostGitAfterSteps?
        var repositoryHold: HostGitSDKRepositoryHold?
        if let found, !Self.isInertQuery(verb: verb, arguments: verbArguments) {
            guard let root = HostGitSDKProfile.root(augmentedSearchEnvironment: augmentedEnvironment) else {
                throw HostGitSDKRefusal.profileUnavailable
            }
            if HostGitSDKProfile.refusedArgument(in: args) != nil {
                throw HostGitSDKRefusal.verbRefusedInProfile
            }
            switch await HostGitSDKProfile.builtProfile(
                commonDirectory: found.commonDirectory, gitDirectory: found.gitDirectory,
                isBare: found.workTree == nil, root: root, gitExecutable: resolved.path, workTree: found.workTree)
            {
            case .failure(let refusal): throw refusal
            case .success(let built):
                // A repository excludes or attributes file that could not be copied: staging verbs unavailable,
                // reads keep running (3.12.2, review S1).
                if built.stagingUnavailable, HostGitHardening.stagesOrChecksOut(args) {
                    throw HostGitSDKRefusal.profileUnavailable
                }
                profileDirectory = built.directory
                requiredFilters = built.requiredFilters
            }
            guard let directory = profileDirectory else { throw HostGitSDKRefusal.profileUnavailable }
            // `commonIdentity`: the `lstat` of `C` before the spawn, which the replay compares (3.12.7, H3-D83).
            guard let identity = Self.directoryIdentity(found.commonDirectory) else {
                throw HostGitSDKRefusal.profileUnavailable
            }
            // A config-writing call holds the builder's gate of `C` from its before-listing to its installed replay
            // (review S9), taken now that the profile is built and before any spawn slot; released by the run's
            // `defer`, or below when the prelude throws.
            repositoryHold = HostGitHardening.isConfigWriting(args)
                ? await HostGitSDKProfile.holdRepository(commonDirectory: found.commonDirectory) : nil
            afterSteps = HostGitAfterSteps(
                repositoryHold: repositoryHold,
                gitExecutable: resolved.path, verb: verb, verbArguments: verbArguments,
                commonDirectory: found.commonDirectory, commonDevice: identity.device,
                commonInode: identity.inode, profileDirectory: directory, profileRoot: root,
                configBefore: FileManager.default.contents(atPath: directory + "/config"),
                fixUpPath: Self.worktreePathToFix(verb: verb, arguments: verbArguments, cwd: cwd),
                removedAdminDirectoryName: Self.adminDirectoryNameBeforeRemoval(
                    verb: verb, arguments: verbArguments, cwd: cwd, commonDirectory: found.commonDirectory))
        }

        // The command (3.1 steps 6 and 7). The search path is the child's PATH, filtered by `prepare`.
        var callerEnvironment = env
        if let searchPath = searchEnvironment["PATH"] { callerEnvironment["PATH"] = searchPath }
        switch HostGitHardening.prepare(
            args: args, callerEnvironment: callerEnvironment,
            inheritedEnvironment: ProcessInfo.processInfo.environment, cwd: cwd,
            gitVersion: resolved.version, profileCommonDirectory: profileDirectory,
            requiredFilters: requiredFilters, commonDirectory: found?.commonDirectory)
        {
        case .failure(let refusal):
            repositoryHold?.release()
            throw refusal
        case .success(let prepared):
            process.executableURL = URL(fileURLWithPath: resolved.path)
            process.arguments = prepared.arguments
            process.environment = prepared.environment
        }
        // h3-sdk-fix-5-q2 (the app's `hostgit.autostash.raced`): a gated call's location, looked at again after the call.
        var autostashLook: HostGitAutostashLook?
        if let found, HostGitHardening.appliesAutostash(verb: verb, rest: verbArguments) {
            autostashLook = HostGitAutostashLook(
                gitDirectory: found.gitDirectory, commonDirectory: found.commonDirectory, verb: verb)
        }
        // h3-sdk-int-4 (assigned correction two): a located call without the profile, so that a timeout is its refusal.
        var unprofiledRead: HostGitUnprofiledRead?
        if let found, !verb.isEmpty, Self.isInertQuery(verb: verb, arguments: verbArguments) {
            unprofiledRead = HostGitUnprofiledRead(verb: verb, commonDirectory: found.commonDirectory)
        }
        return HostGitCallState(
            afterSteps: afterSteps, writtenNames: writtenNames, initTarget: initTarget, autostashLook: autostashLook,
            unprofiledRead: unprofiledRead, verb: verb, commonDirectory: found?.commonDirectory,
            drains: HostGitHardening.verbClass(of: args) != .read && (found != nil || initTarget != nil))
    }

    /// What a hardened git call checks once its child has exited: the after-steps of a profiled call, and the record of
    /// step 5b and the alternates rule for every located call (reviews MF3, MF4); for an `init`, its target's record;
    /// for a call the autostash gate let through, its location (h3-sdk-fix-5-q2).
    private struct HostGitCallState: Sendable {
        let afterSteps: HostGitAfterSteps?
        let writtenNames: HostGitSDKWrittenNames?
        var initTarget: HostGitSDKInitTarget? = nil
        var autostashLook: HostGitAutostashLook? = nil
        var unprofiledRead: HostGitUnprofiledRead? = nil
        /// h3-sdk-fix-9 (S8-1): the call's verb and common directory, for the log line of a refusal at the output limit.
        var verb: String = ""
        var commonDirectory: String? = nil
        /// h3-sdk-fix-10 (P10-5, H3-D228): set at construction (`pointAtExecutable`): the call is not a read
        /// (`HostGitHardening.verbClass(of:) != .read`) and has a location or an `init` target. Read only through
        /// `drainsPastLimit`. A `clone` and a `config --file` write have neither (`HostGitHardening.location` is nil for
        /// them and only `init` sets a target), so `drains` stays false for them: they are still ended at their limit
        /// (a stated limit of round 10; the app drains `clone`).
        var drains: Bool = false
    }

    /// h3-sdk-fix-10 (P10-5, R9-4, H3-D228; twin of the app's H3-D178): whether a call whose captured stream (or output
    /// file) passes its limit is let run to its end instead of killed. True for a call that is not a read (a write, a
    /// hook-firing or a network call) with a location or an `init` target: its readers stop keeping bytes and read on to
    /// EOF (its time limit still kills it), its after-call checks and the profile's after-steps run on git's real exit
    /// status, and only then it throws `.readOutputTooLarge`. False for a read, a call with neither a location nor an
    /// `init` target (programs that are not git, the probes, `ls-remote <url>`: no state), which are killed as in round
    /// 9. So are a `clone` and a `config --file` write: they have neither a location nor an `init` target, so they are
    /// still ended at their limit (a stated limit of round 10). The ONE switch of the drain: `runCapturing`,
    /// `runRedirectedCapturing` and `runStreamingInput` ask it.
    private static func drainsPastLimit(_ call: HostGitCallState?) -> Bool {
        call?.drains ?? false
    }

    /// h3-sdk-int-4 (assigned correction two): a located call that ran WITHOUT the profile (an inert query). A read
    /// without the profile is bounded by the runner's cap for such reads (`effectiveTimeout`); killed at the cap it throws
    /// `HostGitSDKRefusal.readTimedOut` (`HostGitHardening.unprofiledReadTimedOut`). h3-sdk-fix-8 (S7-2): each stream it
    /// prints is kept up to `capturedOutputLimit` bytes; past that its group is killed and it throws
    /// `HostGitSDKRefusal.readOutputTooLarge`. It is never streamed (`runStreamingInput` refuses it).
    private struct HostGitUnprofiledRead: Sendable {
        let verb: String
        let commonDirectory: String
    }

    /// h3-sdk-fix-8 (S7-2; the app's Y6g-3 (b), 8 MiB): the byte limit of each captured stream of `call`.
    /// h3-sdk-fix-9 (S8-1): EVERY call has one now (`HostGitHardening.capturedStreamLimit`): the caller's `explicit` one
    /// or `defaultCapturedOutputLimit` (64 MiB) for profiled calls, calls with no location, programs that are not git
    /// and streamed calls; for a read without the profile at most `capturedOutputLimit` (8 MiB) whatever the caller
    /// passed. Read once per call, in the caller's task (the DEBUG overrides are task-local). Nil only where a DEBUG
    /// override is not positive.
    private static func capturedOutputLimit(_ call: HostGitCallState?, explicit: Int?) -> Int? {
        HostGitHardening.capturedStreamLimit(unprofiledRead: call?.unprofiledRead != nil, explicit: explicit)
    }

    /// h3-sdk-fix-8 (S7-2), h3-sdk-fix-9 (S8-1, S8-9): the refusal of a call whose captured stream or output file passed
    /// its limit (one log line): a read without the profile as round 8 logged it, every other call
    /// `HostGitHardening.capturedOutputTooLarge` (`repo=-`/`verb=-` for a call with no location or a program that is
    /// not git, whose state is nil). Never a cut result.
    private static func outputTooLargeError(_ call: HostGitCallState?) -> any Error {
        if let read = call?.unprofiledRead {
            return HostGitHardening.unprofiledReadOutputTooLarge(verb: read.verb, commonDirectory: read.commonDirectory)
        }
        return HostGitHardening.capturedOutputTooLarge(verb: call?.verb, commonDirectory: call?.commonDirectory)
    }

    /// h3-sdk-fix-7 (item 2; the app's RA6f-5): a read without the profile runs at most the cap
    /// (`HostGitHardening.effectiveUnprofiledReadTimeout`, read once per call by the caller and passed as `cap`); every
    /// other call keeps `timeout`. A cap that is not positive (only a DEBUG override can make it so) bounds nothing.
    private static func effectiveTimeout(
        _ call: HostGitCallState?, _ timeout: TimeInterval, cap: TimeInterval
    ) -> TimeInterval {
        guard call?.unprofiledRead != nil, cap > 0 else { return timeout }
        return timeout <= 0 || timeout > cap ? cap : timeout
    }

    /// The error a call killed at its deadline throws. A read without the profile is bounded by the runner's cap for such
    /// reads; killed at the cap it throws `HostGitSDKRefusal.readTimedOut` (`HostGitHardening.unprofiledReadTimedOut`):
    /// when the caller gave no bound (`timeout <= 0`) or one at least the cap (h3-sdk-fix-7: a tie counts as the cap,
    /// because the package's own call sites pass exactly `unprofiledReadTimeout`). A caller's shorter bound, and every
    /// other call, gives `GitError.timedOut` with the bound actually applied (`bound`).
    private static func timeoutError(
        _ call: HostGitCallState?, command: String, timeout: TimeInterval, bound: TimeInterval, cap: TimeInterval
    ) -> any Error {
        if let read = call?.unprofiledRead, timeout <= 0 || timeout >= cap {
            return HostGitHardening.unprofiledReadTimedOut(verb: read.verb, commonDirectory: read.commonDirectory)
        }
        return GitError.timedOut(command: command, seconds: bound)
    }

    /// The location of a call the autostash gate let through (`HostGitHardening.appliesAutostash`), its REAL git and
    /// common directories, for the look after the call.
    private struct HostGitAutostashLook: Sendable {
        let gitDirectory: String
        let commonDirectory: String
        let verb: String
    }

    /// After a call the autostash gate let through (h3-sdk-fix-5-q2, the app's `finishAfterCall`): an autostash that
    /// appeared during the call (planted while git ran, or one git itself stored) is LOGGED, one line, no path
    /// (`hostgit.autostash.raced`, the app's line with `runner=sdk`). This is the known race the gate cannot close: git
    /// may already have applied it; the next gated call is refused. Nothing is changed and the result is kept.
    private static func noteAutostashRaced(_ call: HostGitCallState?) {
        guard let look = call?.autostashLook,
            let found = HostGitHardening.autostashFinding(
                gitDirectory: look.gitDirectory, commonDirectory: look.commonDirectory)
        else { return }
        HostGitHardening.log(
            "hostgit.autostash.raced runner=sdk repo=\(HostGitHardening.repositoryHash(look.commonDirectory)) "
                + "verb=\(look.verb) what=\(found.code)", notice: true)
    }

    /// The directory the child starts in: the caller's `cwd`, except for an `init` with no operand and no `-C`, which
    /// starts in its target's resolved path (h3-sdk-fix-4-p2, review 7 F2: the spawn's own change of directory then
    /// follows no link swapped into the named path after the check). h3-sdk-fix-7 (item 5): on POSIX such an `init` starts
    /// in the descriptor `checkInitTargetBeforeSpawn` holds, and this path is used only on Windows.
    private static func spawnDirectory(_ call: HostGitCallState?, cwd: String) -> URL {
        guard let target = call?.initTarget, target.runsInTarget else { return URL(fileURLWithPath: cwd) }
        return URL(fileURLWithPath: target.resolved)
    }

    /// Immediately before the spawn (h3-sdk-fix-4-p2, review 7 F2): an `init` target that no longer resolves as
    /// recorded, whose folders changed identity, or that now holds a repository refuses the call (nothing spawned).
    /// h3-sdk-fix-7 (item 5, H3-D154): for an `init` that runs in its target (`runsInTarget`), the checked folder opened
    /// `O_DIRECTORY | O_NOFOLLOW` and kept only when its identity is the checked chain's last
    /// (`HostGitHardening.openedInitTarget`): the child's working directory, set from this descriptor by the spawn, never
    /// from the path again. A folder that cannot be opened so refuses as a replaced one. Nil for every other call (and on
    /// Windows, which keeps the path).
    private static func checkInitTargetBeforeSpawn(_ call: HostGitCallState?) throws -> HostGitSDKHeldDirectory? {
        guard let target = call?.initTarget else { return nil }
        guard HostGitHardening.initTargetUnchanged(target, beforeSpawn: true) else {
            HostGitHardening.log("hostgit.refused runner=sdk repo=- verb=init code=init-target-replaced", notice: true)
            throw HostGitSDKRefusal.initTargetReplaced
        }
        #if os(Windows)
        return nil
        #else
        guard target.runsInTarget else { return nil }
        guard let descriptor = HostGitHardening.openedInitTarget(target) else {
            HostGitHardening.log("hostgit.refused runner=sdk repo=- verb=init code=init-target-replaced", notice: true)
            throw HostGitSDKRefusal.initTargetReplaced
        }
        return HostGitSDKHeldDirectory(descriptor)
        #endif
    }

    /// h3-sdk-fix-7: the DEBUG seam `testAfterInitCheck`, called with an `init` target's resolved path after the last
    /// check (and the held descriptor's opening), before the spawn. Nothing in a release build.
    private static func noteInitChecked(_ call: HostGitCallState?) {
        #if DEBUG
        if let target = call?.initTarget, let hook = testAfterInitCheck { hook(target.resolved) }
        #endif
    }

    /// After an `init` that exited 0 (h3-sdk-fix-4-p2, review 7 F2): a target that changed, or a result that holds a
    /// link (inspected through a descriptor), fails the call with status 128 and one line, as step 5b's after-call
    /// comparison does (the package has no quarantine).
    private static func checkInitTarget(_ call: HostGitCallState?, _ result: GitCommandResult) -> GitCommandResult {
        guard let target = call?.initTarget, result.ok, !HostGitHardening.initResultIsClean(target) else { return result }
        HostGitHardening.log("hostgit.refused runner=sdk repo=- verb=init code=init-target-replaced", notice: true)
        return GitCommandResult(
            status: 128, stdout: result.stdout,
            stderr: result.stderr + "hydrangea: the folder git init wrote into was replaced during the call\n")
    }

    /// The after-call comparison of step 5b (the app's `ResolverNames.changed`, section 3.5.4): a link, FIFO or wrong
    /// kind at a written name, a fixed directory gone, or the alternates file changed during the call fails it with
    /// status 128 and one line (LOG2's code; no path), whatever git's own status was.
    private static func checkWrittenNames(
        _ record: HostGitSDKWrittenNames?, _ result: GitCommandResult
    ) -> GitCommandResult {
        guard let record, HostGitHardening.writtenNamesChanged(record) else { return result }
        HostGitHardening.log(
            "hostgit.refused runner=sdk repo=\(HostGitHardening.repositoryHash(record.commonDirectory)) "
                + "code=common-child-identity", notice: true)
        return GitCommandResult(
            status: 128, stdout: result.stdout,
            stderr: result.stderr + "hydrangea: the repository's administrative files changed during the call\n")
    }

    /// The augmenter's output for `environment`, with the profile root's key removed from its input first: only a value
    /// the augmenter itself adds can name the root, never the call's or the process's environment (3.12.7, review M2).
    static func augmentedSearchEnvironment(
        _ environment: [String: String], _ augment: ([String: String]) -> [String: String]
    ) -> [String: String] {
        var input = environment
        input[HostGitSDKProfile.rootEnvironmentKey] = nil
        return augment(input)
    }

    /// What a profiled call does after its child exited 0 (3.12.7), gathered before the spawn.
    private struct HostGitAfterSteps: Sendable {
        /// A config-writing call's hold of the builder's gate of `C` (review S9); released when the call ends.
        let repositoryHold: HostGitSDKRepositoryHold?
        let gitExecutable: String
        let verb: String
        let verbArguments: [String]
        let commonDirectory: String
        let commonDevice: UInt64
        let commonInode: UInt64
        let profileDirectory: String
        let profileRoot: String
        /// `S/config`'s bytes before the spawn; the listings run only when they changed.
        let configBefore: Data?
        /// The one path `worktree add|move` was given, for the pointer fix-up.
        let fixUpPath: String?
        /// The listed admin directory name, taken before `worktree remove --force` (H3-D104).
        let removedAdminDirectoryName: String?
    }

    /// A spawn slot released at most once: before the after-steps, or by the call's `defer`.
    private final class HostGitSpawnSlot: @unchecked Sendable {
        private let lock = NSLock()
        private var gate: GitSpawnGate?

        init(_ gate: GitSpawnGate?) { self.gate = gate }

        func release() {
            let held = lock.withLock { () -> GitSpawnGate? in
                defer { gate = nil }
                return gate
            }
            held?.release()
        }
    }

    /// Section 3.3: `rev-parse` in its path and flag forms, `config` read forms, `worktree list`, `remote` read forms;
    /// a call with no verb (`--version`) runs nothing either. The app's rule, ported in `HostGitHardening` (review S5).
    private static func isInertQuery(verb: String, arguments: [String]) -> Bool {
        HostGitHardening.isInertQuery(verb: verb, arguments: arguments)
    }

    /// The `(device, inode)` of `path` by `lstat`, never following a link.
    private static func directoryIdentity(_ path: String) -> (device: UInt64, inode: UInt64)? {
        #if os(Windows)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
            attributes[.type] as? FileAttributeType == .typeDirectory
        else { return nil }
        return (0, (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0)
        #else
        var info = stat()
        guard Foundation.lstat(path, &info) == 0,
            UInt32(info.st_mode) & UInt32(S_IFMT) == UInt32(S_IFDIR)
        else { return nil }
        return (UInt64(truncatingIfNeeded: info.st_dev), UInt64(info.st_ino))
        #endif
    }

    /// `<path>` of `worktree add [options] <path> [<commit-ish>]`, or `<new>` of `worktree move <old> <new>`, absolute.
    private static func worktreePathToFix(verb: String, arguments: [String], cwd: String) -> String? {
        guard verb == "worktree", let subcommand = arguments.first, subcommand == "add" || subcommand == "move"
        else { return nil }
        let positional = worktreePositional(Array(arguments.dropFirst()))
        let path = subcommand == "add" ? positional.first : (positional.count >= 2 ? positional[1] : nil)
        return path.map { absolutePath($0, cwd: cwd) }
    }

    /// Before `worktree remove --force <path>`, the listed name of `<path>`'s admin directory (H3-D104); nil when the
    /// call is not that form or the name cannot be listed (nothing is removed after; the SDK's next sweep does it).
    private static func adminDirectoryNameBeforeRemoval(
        verb: String, arguments: [String], cwd: String, commonDirectory: String
    ) -> String? {
        guard verb == "worktree", arguments.first == "remove",
            arguments.contains(where: { $0 == "--force" || $0 == "-f" || $0 == "-ff" })
        else { return nil }
        guard let path = worktreePositional(Array(arguments.dropFirst())).first.map({ absolutePath($0, cwd: cwd) }),
            case .success(let target?) = HostGitHardening.location(cwd: path, args: ["status"]),
            target.commonDirectory == commonDirectory,
            case .success(let name?) = HostGitSDKProfile.listedAdminDirectoryName(
                commonDirectory: commonDirectory, gitDirectory: target.gitDirectory)
        else { return nil }
        return name
    }

    /// The non-option arguments of a `worktree` subcommand. h3-sdk-fix-8 (S7-5): `--reason` also as git abbreviates it
    /// (`HostGitHardening.spellsLongOption`), as the refusal of a derived branch name reads it, so its value is never
    /// taken for the path the pointer fix-up repairs.
    private static func worktreePositional(_ arguments: [String]) -> [String] {
        let valued: Set<String> = ["-b", "-B", "--orphan", "--reason"]
        var result: [String] = []
        var index = 0
        var optionsEnded = false
        while index < arguments.count {
            let argument = arguments[index]
            if !optionsEnded, argument == "--" {
                optionsEnded = true
            } else if !optionsEnded,
                valued.contains(argument) || HostGitHardening.spellsLongOption(argument, "--reason")
            {
                index += 1
            } else if optionsEnded || !argument.hasPrefix("-") {
                result.append(argument)
            }
            index += 1
        }
        return result
    }

    private static func absolutePath(_ path: String, cwd: String) -> String {
        // A leading `/` BYTE (review 10: `"/\u{301}x".hasPrefix("/")` is false for Swift).
        HostGitHardening.standardized(path.utf8.first == UInt8(ascii: "/") ? path : cwd + "/" + path)
    }

    /// The after-steps of 3.12.7 for a profiled call whose child exited 0: the config replay (only when `S/config`
    /// changed), the pointer fix-up, the removal of a removed worktree's `S`, and the link check. A replay that gave up
    /// fails the call (the SDK has no journal: its operation fails through its own error path and retries).
    private static func finishProfiledCall(
        _ result: GitCommandResult, _ steps: HostGitAfterSteps
    ) async -> GitCommandResult {
        #if DEBUG
        if let hook = HostGitHardening.testBeforeReplay { await hook() }   // review SF6's seam
        #endif
        var replay = "none"
        var replayed = 0
        let configPath = steps.profileDirectory + "/config"
        let before = steps.configBefore ?? Data()
        let after = FileManager.default.contents(atPath: configPath) ?? Data()
        if after != before {
            if let beforeEntries = await listedConfig(bytes: before, steps: steps),
                let afterEntries = await listedConfig(bytes: after, steps: steps)
            {
                let arguments = HostGitSDKProfile.replayArguments(
                    before: beforeEntries, after: afterEntries, verb: steps.verb,
                    arguments: steps.verbArguments, configFile: configPath)
                if !arguments.isEmpty {
                    let installed = await HostGitSDKProfile.applyReplay(
                        arguments: arguments, commonDirectory: steps.commonDirectory,
                        commonIdentity: (device: steps.commonDevice, inode: steps.commonInode),
                        gitExecutable: steps.gitExecutable, scratchRoot: steps.profileRoot)
                    replay = installed ? "ok" : "lost"
                    replayed = installed ? arguments.count : 0
                }
            } else {
                replay = "lost"
            }
        }
        var fixedPointers = 0
        if let path = steps.fixUpPath,
            HostGitSDKProfile.fixUpWorktree(
                commonDirectory: steps.commonDirectory, profileDirectory: steps.profileDirectory, path: path)
        {
            fixedPointers = 1
        }
        if let name = steps.removedAdminDirectoryName {
            HostGitSDKProfile.removeProfile(
                commonDirectory: steps.commonDirectory, adminDirectoryName: name, root: steps.profileRoot)
        }
        let links = checkProfileLinks(steps)
        if replay != "none" || fixedPointers > 0 || links.rebuilt {
            HostGitHardening.log(
                "hostgit.profile.after repo=\(HostGitHardening.repositoryHash(steps.commonDirectory)) "
                    + "verb=\(steps.verb) replayed=\(replayed) replay=\(replay) fixedPointers=\(fixedPointers) "
                    + "links=\(links.rebuilt ? "rebuilt" : "ok") head=\(links.headReplaced ? "replaced" : "ok") "
                    + "pruned=0",
                notice: replay == "lost" || links.headReplaced)
        }
        guard replay != "lost" else {
            return GitCommandResult(
                status: 128, stdout: result.stdout,
                stderr: result.stderr
                    + "hydrangea: the configuration change could not be copied into the repository\n")
        }
        return result
    }

    /// `git config --file <f> --null --list` of `bytes`, from a copy in a 0700 folder under the profile root that is
    /// removed on every path. `key\nvalue` is (key, value); a key alone is (key, nil). Nil when the listing failed.
    private static func listedConfig(bytes: Data, steps: HostGitAfterSteps) async -> [(key: String, value: String?)]? {
        guard !bytes.isEmpty else { return [] }
        let manager = FileManager.default
        let folder = (steps.profileRoot as NSString).appendingPathComponent("listing-\(UUID().uuidString)")
        defer { try? manager.removeItem(atPath: folder) }
        do {
            try manager.createDirectory(
                atPath: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            return nil
        }
        let copy = (folder as NSString).appendingPathComponent("config")
        guard manager.createFile(atPath: copy, contents: bytes, attributes: [.posixPermissions: 0o600]),
            let listing = try? await GitRunner(executable: steps.gitExecutable).run(
                ["config", "--file", copy, "--null", "--list"], in: HostGitSDKVersionCache.emptyDirectory()),
            listing.ok
        else { return nil }
        return listing.stdout.split(separator: "\0", omittingEmptySubsequences: true).map {
            entry -> (key: String, value: String?) in
            guard let newline = entry.firstIndex(of: "\n") else { return (String(entry), nil) }
            return (String(entry[..<newline]), String(entry[entry.index(after: newline)...]))
        }
    }

    /// The after-call link check (3.12.4): an entry of `S` that git replaced by a file or an empty directory is put back
    /// as the link to the same name in `C`.
    private static func checkProfileLinks(_ steps: HostGitAfterSteps) -> (rebuilt: Bool, headReplaced: Bool) {
        let manager = FileManager.default
        var rebuilt = false
        var headReplaced = false
        for name in ["HEAD", "objects", "refs", "packed-refs", "reftable", "worktrees", "rr-cache", "lfs", "shallow"] {
            let entry = (steps.profileDirectory as NSString).appendingPathComponent(name)
            guard let attributes = try? manager.attributesOfItem(atPath: entry),
                let type = attributes[.type] as? FileAttributeType, type != .typeSymbolicLink
            else { continue }
            if type == .typeDirectory {
                guard (try? manager.contentsOfDirectory(atPath: entry))?.isEmpty == true else { continue }
            } else if type != .typeRegular {
                continue
            }
            guard (try? manager.removeItem(atPath: entry)) != nil,
                (try? manager.createSymbolicLink(
                    atPath: entry,
                    withDestinationPath: (steps.commonDirectory as NSString).appendingPathComponent(name))) != nil
            else { continue }
            rebuilt = true
            if name == "HEAD" { headReplaced = true }
        }
        return (rebuilt, headReplaced)
    }

    public static let defaultTimeout: TimeInterval = 600

    /// How many `run` / `runRedirected` children this process keeps alive at once. Each live child
    /// holds ~3 descriptors (two pipes' parent ends plus the waiter's), so an unbounded fan-out —
    /// the lanes' serve tick, project-content capture and the snapshotter's root observation all
    /// start at launch — opened ~1,000 descriptors in the first producer pass. Callers beyond the
    /// limit wait in arrival order; the wait is not part of their `timeout`.
    ///
    /// A call takes a slot only if it is short: an explicit `timeout` above
    /// ``spawnSlotTimeoutCeiling`` (fetch/gc/pack-class work) or no deadline at all takes none, so
    /// a long operation can never pin the gate against the quick probes. ``defaultTimeout`` is
    /// the *unspecified* timeout, not a declaration of long work, so a call that left it alone is
    /// still bounded. `runStreamingInput` (a pack stream paced by its producer) never takes one.
    public static let maxConcurrentSpawns = 6

    /// Explicit timeouts above this (other than ``defaultTimeout``) declare long work and bypass
    /// the spawn gate.
    public static let spawnSlotTimeoutCeiling: TimeInterval = 120

    static let spawnGate = GitSpawnGate(
        limit: maxConcurrentSpawns, hostCap: { HydrangeaHostGitCap.shared })

    /// Whether a call with this `timeout` is bounded by ``spawnGate``.
    static func takesSpawnSlot(timeout: TimeInterval) -> Bool {
        guard timeout > 0 else { return false }
        return timeout <= spawnSlotTimeoutCeiling || timeout == defaultTimeout
    }

    /// Waits for a slot when `timeout` calls for one; the returned gate is the one to `release()`
    /// when the child has been reaped and its pipes drained, nil when no slot was taken.
    private static func acquireSpawnSlot(timeout: TimeInterval) async throws -> GitSpawnGate? {
        guard takesSpawnSlot(timeout: timeout) else { return nil }
        try await spawnGate.acquire()
        return spawnGate
    }

    /// h3-sdk-fix-9 (S8-1): every stream this captures is limited, counted as the bytes arrive; past the limit the
    /// child's process group is killed and the call throws `HostGitSDKRefusal.readOutputTooLarge` (never a cut result).
    /// The limit is `HostGitHardening.defaultCapturedOutputLimit` (64 MiB per stream), or 8 MiB for a read without the
    /// profile; a package caller passes its own with `run(_:in:env:timeout:outputLimit:)`.
    /// h3-sdk-fix-10 (H3-D228): a call that is not a read, with a location or an init target, is not stopped at the
    /// limit: it runs to its end (or its time limit), its after-call steps run, then it throws `readOutputTooLarge`.
    @discardableResult
    public func run(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        timeout: TimeInterval = GitRunner.defaultTimeout
    ) async throws -> GitCommandResult {
        try await runCapturing(args, in: cwd, env: env, timeout: timeout, outputLimit: nil)
    }

    /// h3-sdk-fix-9 (S8-1): `run` with the caller's own byte limit for each captured stream (standard output and
    /// standard error each): a caller that reads one short answer passes a small one (the follower's marker message), a
    /// caller whose honest output is larger than the default passes a larger one. A read without the profile is held to
    /// 8 MiB whatever is passed. A negative limit is 0 (any byte refuses). `package`: the public `run` keeps its shape.
    @discardableResult
    package func run(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        timeout: TimeInterval = GitRunner.defaultTimeout, outputLimit: Int
    ) async throws -> GitCommandResult {
        try await runCapturing(args, in: cwd, env: env, timeout: timeout, outputLimit: outputLimit)
    }

    private func runCapturing(
        _ args: [String], in cwd: String, env: [String: String], timeout: TimeInterval, outputLimit explicitLimit: Int?
    ) async throws -> GitCommandResult {
        // H3 (3.1, 3.12.7): the hardened prelude runs before the slot is taken, and the slot is given back before the
        // after-steps, because both may run git through this runner themselves.
        let process = Process()
        let call = try await pointAtExecutable(process, args: args, cwd: cwd, env: env)
        // h3-sdk-fix-7 (item 2): the bound actually applied (a read without the profile runs at most the cap).
        let cap = HostGitHardening.effectiveUnprofiledReadTimeout
        let bound = Self.effectiveTimeout(call, timeout, cap: cap)
        // h3-sdk-fix-8 (S7-2), h3-sdk-fix-9 (S8-1): each captured stream of every call is limited.
        let outputLimit = Self.capturedOutputLimit(call, explicit: explicitLimit)
        let afterSteps = call?.afterSteps
        defer { afterSteps?.repositoryHold?.release() }   // review S9: after the replay, on every path
        process.currentDirectoryURL = Self.spawnDirectory(call, cwd: cwd)
        let slot = HostGitSpawnSlot(try await Self.acquireSpawnSlot(timeout: bound))
        defer { slot.release() }
        let heldDirectory = try Self.checkInitTargetBeforeSpawn(call)
        Self.noteInitChecked(call)

        let outPipe: Pipe
        let errPipe: Pipe
        let child: GitSpawnedProcess
        do {
            (outPipe, errPipe, child) = try await Self.spawn(process, workingDirectory: heldDirectory)
        } catch {
            throw GitError.spawnFailed(
                "\(process.executableURL?.path ?? executable) (cwd \(cwd)): "
                    + error.localizedDescription)
        }

        // h3-sdk-fix-8 (S7-2): a stream past the limit kills the child's group at once (the reader stops reading and
        // closes its end, so a child still writing gets SIGPIPE as well).
        // h3-sdk-fix-10 (P10-5, H3-D228): unless the call `drains` (`drainsPastLimit`): then nothing is killed; the
        // readers drop every byte past the limit and read on to EOF, so git runs to its end (or its time limit).
        let drains = Self.drainsPastLimit(call)
        let overflowed = KilledFlag()
        let onOverflow: @Sendable () -> Void = {
            overflowed.set()
            if !drains { child.terminateGroup(afterGrace: Self.killGraceNanos) }
        }
        let outTask = Task {
            await Self.readToEnd(
                outPipe.fileHandleForReading, limit: outputLimit, discardPastLimit: drains, onOverflow: onOverflow)
        }
        let errTask = Task {
            await Self.readToEnd(
                errPipe.fileHandleForReading, limit: outputLimit, discardPastLimit: drains, onOverflow: onOverflow)
        }

        let command = "\(executable) \(args.joined(separator: " "))"
        let killed = KilledFlag()
        let deadline: Task<Void, Never>? = bound > 0
            ? Task {
                try? await Task.sleep(nanoseconds: UInt64(bound * 1_000_000_000))
                guard !Task.isCancelled else { return }
                killed.set()
                child.terminateGroup(afterGrace: Self.killGraceNanos)
            }
            : nil
        var out = Data()
        var err = Data()
        await withTaskCancellationHandler {
            await child.termination.wait()
            out = await outTask.value
            err = await errTask.value
        } onCancel: {
            killed.set()
            child.terminateGroup(afterGrace: Self.cancellationKillGraceNanos)
        }
        deadline?.cancel()

        // h3-sdk-fix-10 (H3-D228): a call that drained ran to its end, so it does not stop here, unless it was killed
        // anyway (its time limit, a cancel): then, as round 9, the refusal at the limit comes first and no step runs.
        if overflowed.isSet && (!drains || killed.isSet) {
            // As at a time-out: the leader has exited and stays a zombie until the group's SIGKILL sweep (3 s after
            // the SIGTERM) has run, so the sweep still reaches a straggler of the group; the last reference collects it.
            if Task.isCancelled { throw CancellationError() }
            throw Self.outputTooLargeError(call)
        }
        if killed.isSet {
            _ = await Self.awaitData(outTask, forAtMost: 2)
            _ = await Self.awaitData(errTask, forAtMost: 2)
            if Task.isCancelled { throw CancellationError() }
            throw Self.timeoutError(call, command: command, timeout: timeout, bound: bound, cap: cap)
        }

        // A drained call's readers returned nothing (`readToEnd`), so no byte past the limit reaches these steps.
        Self.noteAutostashRaced(call)
        let result = Self.checkInitTarget(call, Self.checkWrittenNames(call?.writtenNames, GitCommandResult(
            status: child.terminationStatus,
            stdout: String(decoding: out, as: UTF8.self),
            stderr: String(decoding: err, as: UTF8.self))))
        var finished = result
        if let afterSteps, result.ok {
            slot.release()
            finished = await Self.finishProfiledCall(result, afterSteps)
        }
        // h3-sdk-fix-10 (H3-D228): the after-call steps ran on git's real status, once; the output is still no answer
        // (what the steps returned is dropped: the call throws, carrying none of the discarded bytes).
        if overflowed.isSet {
            if Task.isCancelled { throw CancellationError() }
            throw Self.outputTooLargeError(call)
        }
        return finished
    }

    private static let killGraceNanos: UInt64 = 3_000_000_000

    /// The same grace, but for a *cancelled* call — the streaming path takes it too. A timeout's
    /// three seconds are spent on a call that is already over its budget and whose caller is
    /// waiting on nothing in particular; a cancel is the opposite — the caller is parked on this
    /// unwind and measures it. A child that ignores SIGTERM must therefore not hold the return for
    /// seconds: this is long enough for a well-behaved child to run its handler and exit, short
    /// enough that the unwind stays prompt.
    private static let cancellationKillGraceNanos: UInt64 = 250_000_000

    /// A killed tree normally closes every output pipe. Bound the exceptional survivor case too:
    /// timeout/cancellation must never exchange one wedged process for a wedged drain task.
    private static func awaitData(
        _ task: Task<Data, Never>, forAtMost seconds: TimeInterval
    ) async -> Data? {
        let gate = GitTimeoutResumeGate()
        return await withCheckedContinuation { continuation in
            let sleeper = Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if gate.claim() { continuation.resume(returning: nil) }
            }
            Task {
                let data = await task.value
                if gate.claim() {
                    sleeper.cancel()
                    continuation.resume(returning: data)
                }
            }
        }
    }

    /// Runs a command with stdin and/or stdout redirected to files for git's binary plumbing.
    ///
    /// h3-sdk-fix-9 (S8-9): the output file is limited too. git writes to a pipe and the runner copies it into
    /// `stdoutFile`, counting as the bytes arrive; past the limit (`HostGitHardening.redirectedOutputLimit`, 16 GiB, or
    /// 8 MiB for a read without the profile; a package caller passes its own with
    /// `runRedirected(_:in:env:stdinFile:stdoutFile:timeout:outputLimit:)`) the child's group is killed, the file is
    /// emptied and the call throws `HostGitSDKRefusal.readOutputTooLarge`. A file the runner cannot write (a full disk)
    /// kills the group too and gives status 128. Standard error is captured with `run`'s default limit. Without
    /// `stdoutFile` the output goes to `/dev/null`, as before.
    /// h3-sdk-fix-10 (H3-D228): a call that is not a read, with a location or an init target, is not stopped at the
    /// limit: it runs to its end (or its time limit), its after-call steps run, then it throws `readOutputTooLarge`.
    @discardableResult
    public func runRedirected(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        stdinFile: URL? = nil, stdoutFile: URL? = nil,
        timeout: TimeInterval = GitRunner.defaultTimeout
    ) async throws -> GitCommandResult {
        try await runRedirectedCapturing(
            args, in: cwd, env: env, stdinFile: stdinFile, stdoutFile: stdoutFile, timeout: timeout, outputLimit: nil)
    }

    /// h3-sdk-fix-9 (S8-9): `runRedirected` with the caller's own byte limit for the output file (`stdoutFile`); a read
    /// without the profile is held to 8 MiB whatever is passed; a negative limit is 0. Standard error keeps `run`'s
    /// default limit. `package`: the public `runRedirected` keeps its shape.
    @discardableResult
    package func runRedirected(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        stdinFile: URL? = nil, stdoutFile: URL? = nil,
        timeout: TimeInterval = GitRunner.defaultTimeout, outputLimit: Int
    ) async throws -> GitCommandResult {
        try await runRedirectedCapturing(
            args, in: cwd, env: env, stdinFile: stdinFile, stdoutFile: stdoutFile, timeout: timeout,
            outputLimit: outputLimit)
    }

    private func runRedirectedCapturing(
        _ args: [String], in cwd: String, env: [String: String], stdinFile: URL?, stdoutFile: URL?,
        timeout: TimeInterval, outputLimit explicitFileLimit: Int?
    ) async throws -> GitCommandResult {
        // H3 (3.1, 3.12.7): the hardened prelude runs before the slot is taken, and the slot is given back before the
        // after-steps, because both may run git through this runner themselves.
        let process = Process()
        let call = try await pointAtExecutable(process, args: args, cwd: cwd, env: env)
        // h3-sdk-fix-7 (item 2): the bound actually applied (a read without the profile runs at most the cap).
        let cap = HostGitHardening.effectiveUnprofiledReadTimeout
        let bound = Self.effectiveTimeout(call, timeout, cap: cap)
        // h3-sdk-fix-8 (S7-2), h3-sdk-fix-9 (S8-1): standard error is limited as `run`'s streams are.
        let outputLimit = Self.capturedOutputLimit(call, explicit: nil)
        // h3-sdk-fix-9 (S8-9): the output file is limited as well (copied from a pipe, counted).
        let fileLimit = HostGitHardening.redirectedFileLimit(
            unprofiledRead: call?.unprofiledRead != nil, explicit: explicitFileLimit)
        let afterSteps = call?.afterSteps
        defer { afterSteps?.repositoryHold?.release() }   // review S9: after the replay, on every path
        process.currentDirectoryURL = Self.spawnDirectory(call, cwd: cwd)
        let slot = HostGitSpawnSlot(try await Self.acquireSpawnSlot(timeout: bound))
        defer { slot.release() }
        let heldDirectory = try Self.checkInitTargetBeforeSpawn(call)
        Self.noteInitChecked(call)

        var inHandle: FileHandle?
        var outHandle: FileHandle?
        let outPipe: Pipe?
        let errPipe: Pipe
        let child: GitSpawnedProcess
        do {
            if let stdinFile {
                let handle = try FileHandle(forReadingFrom: stdinFile)
                inHandle = handle
                process.standardInput = handle
            } else {
                process.standardInput = FileHandle.nullDevice
            }
            if let stdoutFile {
                FileManager.default.createFile(atPath: stdoutFile.path, contents: nil)
                outHandle = try FileHandle(forWritingTo: stdoutFile)
                // h3-sdk-fix-9 (S8-9): the child's standard output is a pipe (`spawnRedirected`), copied below.
            } else {
                process.standardOutput = FileHandle.nullDevice
            }
            (outPipe, errPipe, child) = try await Self.spawnRedirected(
                process, workingDirectory: heldDirectory, capturingOutput: stdoutFile != nil)
        } catch {
            try? inHandle?.close()
            try? outHandle?.close()
            throw GitError.spawnFailed(
                "\(process.executableURL?.path ?? executable) (cwd \(cwd)): "
                    + error.localizedDescription)
        }
        defer {
            try? inHandle?.close()
            try? outHandle?.close()
        }

        // h3-sdk-fix-10 (P10-5, H3-D228): a call that `drains` is not killed at either limit (standard error's or the
        // file's): standard error's reader drops what passes its limit and reads on; the copy stops writing the file and
        // reads on (`copyToEnd`'s `discardPastLimit`); git runs to its end (or its time limit).
        let drains = Self.drainsPastLimit(call)
        let overflowed = KilledFlag()
        let onOverflow: @Sendable () -> Void = {
            overflowed.set()
            if !drains { child.terminateGroup(afterGrace: Self.killGraceNanos) }
        }
        // h3-sdk-fix-9 (S8-9): the copy owns the output file's handle from here on (it closes it when it ends, so a copy
        // a straggler keeps alive past a refusal never writes through a descriptor number reused meanwhile).
        let copyTask: Task<RedirectedCopyOutcome, Never>?
        if let outPipe, let destination = outHandle {
            outHandle = nil
            let source = HandleBox(outPipe.fileHandleForReading)
            let target = HandleBox(destination)
            copyTask = Task {
                await Self.copyToEnd(source, into: target, limit: fileLimit, discardPastLimit: drains) {
                    child.terminateGroup(afterGrace: Self.killGraceNanos)
                }
            }
        } else {
            copyTask = nil
        }
        let errTask = Task {
            await Self.readToEnd(
                errPipe.fileHandleForReading, limit: outputLimit, discardPastLimit: drains, onOverflow: onOverflow)
        }
        let command = "\(executable) \(args.joined(separator: " "))"
        let killed = KilledFlag()
        let deadline: Task<Void, Never>? = bound > 0
            ? Task {
                try? await Task.sleep(nanoseconds: UInt64(bound * 1_000_000_000))
                guard !Task.isCancelled else { return }
                killed.set()
                child.terminateGroup(afterGrace: Self.killGraceNanos)
            }
            : nil
        var err = Data()
        var copied: RedirectedCopyOutcome = .complete
        await withTaskCancellationHandler {
            await child.termination.wait()
            err = await errTask.value
            if let copyTask { copied = await copyTask.value }
        } onCancel: {
            killed.set()
            child.terminateGroup(afterGrace: Self.cancellationKillGraceNanos)
        }
        deadline?.cancel()

        // h3-sdk-fix-10 (H3-D228): a call that drained ran to its end (the copy emptied the file if it passed its
        // limit), so it does not stop here, unless it was killed anyway (its time limit, a cancel): then, as round 9.
        let overLimit = overflowed.isSet || copied == .overflowed
        if overLimit && (!drains || killed.isSet) {
            // As in `run`: the group's SIGKILL sweep still runs; the last reference collects the child.
            if Task.isCancelled { throw CancellationError() }
            throw Self.outputTooLargeError(call)
        }
        if killed.isSet {
            _ = await Self.awaitData(errTask, forAtMost: 2)
            if let copyTask { _ = await Self.awaitCopy(copyTask, forAtMost: 2) }
            if Task.isCancelled { throw CancellationError() }
            throw Self.timeoutError(call, command: command, timeout: timeout, bound: bound, cap: cap)
        }
        if copied == .writeFailed && !drains {
            // h3-sdk-fix-9 (S8-9): git would have failed its own write; the copy failed it instead (group killed).
            return GitCommandResult(
                status: 128, stdout: "",
                stderr: String(decoding: err, as: UTF8.self)
                    + "hydrangea: git's output could not be written to its file\n")
        }
        Self.noteAutostashRaced(call)
        let result = Self.checkInitTarget(call, Self.checkWrittenNames(call?.writtenNames, GitCommandResult(
            status: child.terminationStatus,
            stdout: "",
            stderr: String(decoding: err, as: UTF8.self))))
        var finished = result
        if let afterSteps, result.ok {
            slot.release()
            finished = await Self.finishProfiledCall(result, afterSteps)
        }
        // h3-sdk-fix-10 (H3-D228): the after-call steps ran on git's real status, once; then the drained call fails:
        // past a limit it throws (the file is empty), and a file that could not be written gives status 128 (the
        // file is empty too: `copyToEnd`).
        if overLimit {
            if Task.isCancelled { throw CancellationError() }
            throw Self.outputTooLargeError(call)
        }
        if copied == .writeFailed {
            return GitCommandResult(
                status: 128, stdout: "",
                stderr: String(decoding: err, as: UTF8.self)
                    + "hydrangea: git's output could not be written to its file\n")
        }
        return finished
    }

    /// h3-sdk-fix-7 (item 5): `workingDirectory`, when held, is the child's working directory by descriptor
    /// (`GitSpawnedProcess.launch`); it crosses the spawn queue as is (`Sendable`). h3-sdk-fix-9 (S8-9): with
    /// `capturingOutput` the child's standard output is a pipe too, created on the spawn queue like the others.
    private static func spawnRedirected(
        _ process: Process, workingDirectory: HostGitSDKHeldDirectory? = nil, capturingOutput: Bool = false
    ) async throws -> (out: Pipe?, err: Pipe, child: GitSpawnedProcess) {
        let box = ProcessBox(process)
        return try await withCheckedThrowingContinuation { continuation in
            spawnQueue.async {
                let outPipe: Pipe? = capturingOutput ? Pipe() : nil
                if let outPipe { box.process.standardOutput = outPipe }
                let errPipe = Pipe()
                box.process.standardError = errPipe
                do {
                    let child = try GitSpawnedProcess.launch(box.process, workingDirectory: workingDirectory)
                    GitSpawnedProcess.closeParentPipeEndsAfterSpawn(
                        stdin: nil, stdout: outPipe, stderr: errPipe)
                    continuation.resume(returning: (outPipe, errPipe, child))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// h3-sdk-fix-9 (S8-9): how the copy of a redirected call's output into its file ended.
    private enum RedirectedCopyOutcome: Sendable, Equatable { case complete, overflowed, writeFailed }

    /// h3-sdk-fix-9 (S8-9): `awaitData` for the output file's copy.
    private static func awaitCopy(
        _ task: Task<RedirectedCopyOutcome, Never>, forAtMost seconds: TimeInterval
    ) async -> RedirectedCopyOutcome? {
        let gate = GitTimeoutResumeGate()
        return await withCheckedContinuation { continuation in
            let sleeper = Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if gate.claim() { continuation.resume(returning: nil) }
            }
            Task {
                let outcome = await task.value
                if gate.claim() {
                    sleeper.cancel()
                    continuation.resume(returning: outcome)
                }
            }
        }
    }

    /// h3-sdk-fix-9 (S8-9): copy `source` (the read end of the child's standard output) into `destination` (the caller's
    /// file) on a dedicated thread, chunk by chunk (`limitedReadChunk`), counting as the bytes arrive. When a chunk would
    /// take the total past `limit`, nothing of it is written: `onStop` runs once (the caller kills the child's group),
    /// the file is emptied (`truncate(atOffset: 0)`, so a refused flood does not keep the disk) and the copy ends
    /// `.overflowed`. A write that fails (a full disk) ends it the same way with `.writeFailed`. Both handles are closed
    /// by the copy when it ends (the read end first, so a child still writing gets SIGPIPE). A nil `limit` (only a DEBUG
    /// override that is not positive) copies everything.
    ///
    /// h3-sdk-fix-10 (P10-5, H3-D228): with `discardPastLimit` (a call that drains), neither end stops the child: past
    /// the limit, or after a failed write, nothing more is written, the chunks are read into the same buffer and
    /// dropped up to EOF (the child is never blocked on a full pipe nor sent SIGPIPE), `onStop` is NOT run, the file is
    /// emptied at the end and the copy ends `.overflowed` or `.writeFailed` as above. At most one chunk is ever held.
    private static func copyToEnd(
        _ source: HandleBox, into destination: HandleBox, limit: Int?, discardPastLimit: Bool = false,
        onStop: @escaping @Sendable () -> Void
    ) async -> RedirectedCopyOutcome {
        await withCheckedContinuation { (continuation: CheckedContinuation<RedirectedCopyOutcome, Never>) in
            let thread = Thread {
                var outcome = RedirectedCopyOutcome.complete
                var total = 0
                #if os(Windows)
                while true {
                    guard let chunk = try? source.handle.read(upToCount: Self.limitedReadChunk), !chunk.isEmpty
                    else { break }
                    // h3-sdk-fix-10: a draining copy that has stopped writing drops the chunk and reads on.
                    if outcome != .complete { continue }
                    if let limit, total + chunk.count > limit {
                        outcome = .overflowed
                        if discardPastLimit { continue }
                        break
                    }
                    guard (try? destination.handle.write(contentsOf: chunk)) != nil else {
                        outcome = .writeFailed
                        if discardPastLimit { continue }
                        break
                    }
                    total += chunk.count
                }
                #else
                let input = source.handle.fileDescriptor
                let output = destination.handle.fileDescriptor
                var buffer = [UInt8](repeating: 0, count: Self.limitedReadChunk)
                copying: while input >= 0 {
                    let count = buffer.withUnsafeMutableBytes { raw -> Int in
                        Foundation.read(input, raw.baseAddress, raw.count)
                    }
                    if count < 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    if count == 0 { break }   // end of file: every write end is closed
                    // h3-sdk-fix-10: a draining copy that has stopped writing drops the chunk and reads on.
                    if outcome != .complete { continue }
                    if let limit, total + count > limit {
                        outcome = .overflowed
                        if discardPastLimit { continue }
                        break
                    }
                    var written = 0
                    while written < count {
                        let step = buffer.withUnsafeBytes { raw -> Int in
                            guard let base = raw.baseAddress else { return -1 }
                            return Foundation.write(output, base + written, count - written)
                        }
                        if step > 0 {
                            written += step
                            continue
                        }
                        if step < 0, errno == EINTR { continue }
                        outcome = .writeFailed
                        if discardPastLimit { continue copying }
                        break copying
                    }
                    total += count
                }
                #endif
                try? source.handle.close()
                if outcome != .complete {
                    if !discardPastLimit { onStop() }
                    try? destination.handle.truncate(atOffset: 0)
                }
                try? destination.handle.close()
                continuation.resume(returning: outcome)
            }
            thread.name = "hydrangea.gitrunner.redirect"
            thread.start()
        }
    }

    /// Runs a command whose stdin is **produced incrementally**, paced by the child's own
    /// consumption — for `index-pack --fix-thin --stdin` fed straight from a restore's decrypted
    /// shard stream (Hydrangea §9.1), where the pack is far larger than the memory the restore may
    /// hold and staging it to a temp file first would cost a second full copy on disk.
    ///
    /// `produce` is handed a capacity-one ``GitStreamingInputSink``: each `write` returns only once
    /// that chunk has been written in full, so the producer can never run ahead of the pipe and the
    /// peak residency is one chunk regardless of stream size.
    ///
    /// Stdin ends exactly two ways. On **success** `produce` returns, EOF is sent once, and the
    /// child reads a complete stream. On **abort** — a producer error, cancellation, the deadline,
    /// an early child exit — the writer closes the descriptor as it unwinds *and* the child is
    /// terminated with the same SIGTERM → grace → SIGKILL discipline `run` uses, so a truncated
    /// stream is never presented to the child as a whole one.
    ///
    /// `timeout` is an **idle** bound, not a total one: every chunk the child actually takes resets
    /// it, so it means "no progress for this long". A multi-gigabyte pack arriving steadily over a
    /// slow mesh is progress, not a hang, and bounding the whole invocation instead turned a slow
    /// fetch into a spurious ``GitError/timedOut(command:seconds:)``. There is deliberately no
    /// absolute upper bound — a caller that wants one composes it from task cancellation, which
    /// this honours. After EOF the same window bounds the child's own exit, and it stops applying
    /// only once the writer is done *and* the child has exited, so a deadline expiring at the last
    /// instant can never relabel a completed run as timed out.
    ///
    /// Liveness does **not** rest on that kill, though. Every blocking descriptor here — stdin's
    /// write end and both output read ends — is non-blocking and parked in `poll(2)` on itself
    /// *plus* a per-call abort self-pipe (``StreamingAbortSignal``), so one teardown wakes the
    /// writer and both drains promptly no matter who still holds the other end. Killing the child
    /// alone is not enough: a grandchild that inherited stdin keeps its read end open and reparents
    /// to init, and the writer would park in `write(2)` forever. Closing the descriptor out from
    /// under an in-flight `write(2)` is not an alternative — the pump owns its end of life.
    ///
    /// stdout and stderr are drained concurrently on dedicated threads (never `DispatchIO` — see
    /// ``drainStreamingOutput(_:abort:)``); the writer and both drains are awaited before this
    /// returns, which is what makes "it returned" mean "no thread of ours is left parked".
    ///
    /// h3-sdk-fix-10 (H3-D228): a call that is not a read, with a location or an init target, is not stopped at the
    /// limit: it runs to its end (or its time limit), its after-call steps run, then it throws `readOutputTooLarge`.
    @discardableResult
    public func runStreamingInput(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        timeout: TimeInterval = GitRunner.defaultTimeout,
        produce: @escaping @Sendable (GitStreamingInputSink) async throws -> Void
    ) async throws -> GitCommandResult {
        let process = Process()
        let call = try await pointAtExecutable(process, args: args, cwd: cwd, env: env)
        // h3-sdk-fix-8 (S7-7): a read without the profile (an inert query) is never streamed: this path has neither the
        // runner's time cap for such reads (its bound is an idle one) nor the limit on their output. Refused before
        // anything is spawned (one log line, `code=read-streamed`). The package streams profiled calls only
        // (`check-ignore`, `index-pack`, `update-ref`); an SDK consumer that streams such a read uses `run` instead.
        if let read = call?.unprofiledRead {
            HostGitHardening.log(
                "hostgit.refused runner=sdk repo=\(HostGitHardening.repositoryHash(read.commonDirectory)) "
                    + "verb=\(read.verb) code=read-streamed", notice: true)
            throw HostGitSDKRefusal.verbRefusedInProfile
        }
        let afterSteps = call?.afterSteps
        defer { afterSteps?.repositoryHold?.release() }   // review S9: after the replay, on every path
        process.currentDirectoryURL = Self.spawnDirectory(call, cwd: cwd)
        // This path takes no spawn slot: the `init` target is compared again here, just before the pipes and the spawn.
        let heldDirectory = try Self.checkInitTargetBeforeSpawn(call)
        Self.noteInitChecked(call)

        // One wake-up shared by the writer and both drains: whatever tears the stream down fires
        // it once, and all three threads leave `poll(2)` without waiting on the other end of a
        // pipe that a survivor may still hold open. Created *before* the spawn so a kernel that
        // cannot give us the self-pipe costs nothing but this call — without it the writer and
        // drains would fall back to parking on their own descriptors alone, which is precisely
        // the unbounded wait this whole path exists to rule out.
        let streamAbort = StreamingAbortSignal()
        if let reason = streamAbort.creationFailure {
            throw GitError.spawnFailed("git streaming abort pipe unavailable: \(reason)")
        }

        // The idle deadline: armed here so the termination handler below can retire it the moment
        // the child exits. See `runStreamingInput`'s doc for why the bound is idle, not total.
        let idle = StreamingIdleDeadline(window: timeout)

        // Three pipes, created and inherited on the serial spawn queue. `spawn(_:)` itself can't
        // be reused: it nails stdin to /dev/null, which is precisely the descriptor this keeps.
        let inPipe: Pipe
        let outPipe: Pipe
        let errPipe: Pipe
        let child: GitSpawnedProcess
        do {
            let processBox = ProcessBox(process)
            (inPipe, outPipe, errPipe, child) = try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<
                    (Pipe, Pipe, Pipe, GitSpawnedProcess), Error
                >) in
                Self.spawnQueue.async {
                    let stdinPipe = Pipe()
                    let stdoutPipe = Pipe()
                    let stderrPipe = Pipe()
                    processBox.process.standardInput = stdinPipe
                    processBox.process.standardOutput = stdoutPipe
                    processBox.process.standardError = stderrPipe
                    do {
                        let child = try GitSpawnedProcess.launch(
                            processBox.process, workingDirectory: heldDirectory
                        ) {
                            idle.noteChildExited()
                        }
                        GitSpawnedProcess.closeParentPipeEndsAfterSpawn(
                            stdin: stdinPipe, stdout: stdoutPipe, stderr: stderrPipe)
                        continuation.resume(
                            returning: (stdinPipe, stdoutPipe, stderrPipe, child))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } catch {
            throw GitError.spawnFailed(
                "\(process.executableURL?.path ?? executable) (cwd \(cwd)): "
                    + error.localizedDescription)
        }

        let command = "\(executable) \(args.joined(separator: " "))"
        let killed = KilledFlag()

        // h3-sdk-fix-9 (S8-1): both drains are limited as `run`'s streams are (`defaultCapturedOutputLimit`; a read
        // without the profile never gets here). Past the limit the drain fires the abort (the writer and the other
        // drain let go) and the child's group is killed; the call then throws `.readOutputTooLarge`.
        let outputLimit = Self.capturedOutputLimit(call, explicit: nil)
        // h3-sdk-fix-10 (P10-5, H3-D228): a call that `drains` is not torn down at its limit: no abort, no kill; the
        // drains drop what passes it and read on (`discardPastLimit`), the pump keeps feeding, and the call is refused
        // once git has run to its end (or its idle time limit) and its after-call steps ran.
        let drains = Self.drainsPastLimit(call)
        let overflowed = KilledFlag()
        let onOverflow: @Sendable () -> Void = {
            overflowed.set()
            guard !drains else { return }
            streamAbort.fire()
            child.terminateGroup(afterGrace: Self.streamingKillGraceNanos)
        }

        // Drain both pipes from the first byte: `index-pack` reports progress on stderr for the
        // whole life of the transfer, and a full stderr buffer would stop it reading stdin — the
        // producer would then park forever on a chunk the child can never take.
        let outTask = Task {
            await Self.drainStreamingOutput(
                outPipe.fileHandleForReading, abort: streamAbort, limit: outputLimit, discardPastLimit: drains,
                onOverflow: onOverflow)
        }
        let errTask = Task {
            await Self.drainStreamingOutput(
                errPipe.fileHandleForReading, abort: streamAbort, limit: outputLimit, discardPastLimit: drains,
                onOverflow: onOverflow)
        }

        // The pump owns stdin's write end from here on — the only thing that writes it and the
        // only thing that closes it, so no teardown can pull the fd out from under a `write(2)`
        // still in flight (and hand that number to an unrelated open).
        let pump = Self.pumpStreamingInput(inPipe.fileHandleForWriting, abort: streamAbort) {
            reason in
            // The teardown is the same either way; only the patience differs. A cancelled call is
            // one the caller is waiting on, so its grace is the short one.
            child.terminateGroup(
                afterGrace: reason is CancellationError
                    ? Self.cancellationKillGraceNanos : Self.streamingKillGraceNanos)
        }

        // The bound covers production as well as the child: a producer parked on a child that
        // stopped reading is exactly the hang this exists to catch. It is a *stall* detector,
        // though — `idle` is re-armed by every chunk the child swallows — so a long, healthy
        // transfer is never mistaken for one. Aborting the pump terminates the child, which is
        // what makes a blocked write return.
        let deadline: Task<Void, Never>? = timeout > 0
            ? Task {
                while let remaining = idle.remaining() {
                    if remaining <= 0, idle.claimExpiry() {
                        killed.set()
                        pump.abort(GitError.timedOut(command: command, seconds: timeout))
                        return
                    }
                    // The floor keeps a window that has just been re-armed (or a rounding-thin
                    // `remaining`) from spinning this task against the lock.
                    try? await Task.sleep(
                        nanoseconds: max(UInt64(remaining * 1_000_000_000), 1_000_000))
                    if Task.isCancelled { return }
                }
            }
            : nil

        var producerError: Error?
        do {
            try await withTaskCancellationHandler {
                try await produce(idle.pacing(pump.sink))
                // EOF, exactly once and only on the success path: a truncated stream must never
                // look to `index-pack` like a complete one. It is progress too — the window that
                // now bounds the child's exit starts here, not at the last chunk.
                await pump.finish()
                idle.noteProgress()
            } onCancel: {
                killed.set()
                pump.abort(CancellationError())
            }
        } catch {
            producerError = error
            pump.abort(error)
        }
        // The writer thread closes stdin as it unwinds; nothing here returns while it is alive.
        await pump.wait()
        // Half of the disarm: with the writer gone the only thing left to interrupt is the child,
        // and `noteChildExited` in the termination handler supplies the other half. Whichever
        // lands second retires the deadline under the same lock `claimExpiry` takes, so the
        // timeout cannot be claimed against a call that has already finished.
        idle.noteWriterFinished()

        await Self.finishStreamingProcess(
            child.termination, killed: killed, pump: pump)
        deadline?.cancel()

        // Both drains are bounded, on every path. The child has exited by now, so whatever the
        // pipes still hold is one buffer away; only a straggler holding a write end open can
        // delay EOF, and firing the abort is what lets the drain thread hand back what it has.
        let drainTimedOut = KilledFlag()
        let out = await Self.collectStreamingOutput(
            outTask, abort: streamAbort, timedOut: drainTimedOut)
        let err = await Self.collectStreamingOutput(
            errTask, abort: streamAbort, timedOut: drainTimedOut)
        if drainTimedOut.isSet {
            killed.set()
            child.terminateGroup(afterGrace: Self.streamingKillGraceNanos)
        }

        // h3-sdk-fix-10 (H3-D228): a call that drained and ran to its end does not stop here; one that did not complete
        // anyway (its idle time limit, a cancel, a drain written off after the child's exit, a producer's error) is
        // refused here as in round 9, with no step run.
        if overflowed.isSet && (!drains || killed.isSet || producerError != nil) {
            // h3-sdk-fix-9 (S8-1): before the time-out and the producer's error, which the overflow's abort caused.
            if Task.isCancelled { throw CancellationError() }
            throw Self.outputTooLargeError(call)
        }
        if killed.isSet {
            if Task.isCancelled { throw CancellationError() }
            throw GitError.timedOut(command: command, seconds: timeout)
        }
        // A producer failure is the more specific diagnosis than the non-zero exit it caused.
        if let producerError { throw producerError }

        // A drained call's drains returned nothing (`readToEndOrAbort`), so no byte past the limit reaches these steps.
        Self.noteAutostashRaced(call)
        let result = Self.checkInitTarget(call, Self.checkWrittenNames(call?.writtenNames, GitCommandResult(
            status: child.terminationStatus,
            stdout: String(decoding: out, as: UTF8.self),
            stderr: String(decoding: err, as: UTF8.self))))
        var finished = result
        if let afterSteps, result.ok {
            finished = await Self.finishProfiledCall(result, afterSteps)
        }
        // h3-sdk-fix-10 (H3-D228): the after-call steps ran on git's real status, once; the output is still no answer.
        if overflowed.isSet {
            if Task.isCancelled { throw CancellationError() }
            throw Self.outputTooLargeError(call)
        }
        return finished
    }

    /// Start the dedicated blocking stdin writer for one streaming invocation and return the
    /// capacity-one pump feeding it. `onAbort` fires once, off the pump's lock, the first time the
    /// stream is torn down early, and is handed the reason that tore it down — a teardown for a
    /// cancelled call has a caller waiting on it and cannot afford a timeout's patience.
    private static func pumpStreamingInput(
        _ handle: FileHandle, abort: StreamingAbortSignal,
        onAbort: @escaping @Sendable (any Error) -> Void
    ) -> StreamingInputPump {
        let pump = StreamingInputPump(handle, abortSignal: abort, onAbort: onAbort)
        pump.start()
        return pump
    }

    /// How long a terminated streaming child gets to exit cleanly before the SIGKILL follow-up.
    private static let streamingKillGraceNanos: UInt64 = 3_000_000_000

    /// How long a drain gets after the child has exited before the abort signal is fired at it.
    /// Everything still in a pipe whose writers are gone is one read away, so this is not a
    /// transfer budget — it is the grace a straggler holding a write end open is allowed before
    /// its output is written off.
    private static let streamingDrainGraceSeconds: Double = 2.0

    /// Collect one drain's output under a bound, on the success path as well as the killed one.
    /// Waiting on `task` alone is unbounded: EOF needs *every* write end closed, and an orphaned
    /// grandchild that inherited one never closes it. Firing the abort unparks the drain thread's
    /// `poll(2)`, it takes whatever the pipe already holds and returns — so this bounds the wait
    /// without abandoning a thread mid-read or losing the bytes that did arrive.
    private static func collectStreamingOutput(
        _ task: Task<Data, Never>, abort: StreamingAbortSignal, timedOut: KilledFlag
    ) async -> Data {
        let watchdog = Task {
            try? await Task.sleep(
                nanoseconds: UInt64(streamingDrainGraceSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            timedOut.set()
            abort.fire()
        }
        defer { watchdog.cancel() }
        return await task.value
    }

    /// Drain `handle` to EOF on a **dedicated thread**, or until `abort` fires. Never
    /// `DispatchIO`: a channel whose descriptor is torn down while a read is in flight has crashed
    /// the process on Linux (SIGSEGV inside libdispatch's IO machinery), and that teardown is the
    /// ordinary path here — a cancelled or timed-out stream always kills the child out from under
    /// these reads.
    ///
    /// This shim's ``readToEnd(_:)`` is already thread-based but would outlive the child: an
    /// orphaned grandchild holding the pipe's write end keeps it from ever reaching EOF. Polling
    /// the abort signal alongside the descriptor is what bounds that.
    /// h3-sdk-fix-9 (S8-1): with `limit`, counted as `readToEnd(_:limit:onOverflow:)` counts: past it `onOverflow` runs
    /// once on the drain's thread and the drain returns nothing.
    /// h3-sdk-fix-10 (P10-5, H3-D228): with `discardPastLimit` (a call that drains) the drain does not let go at the
    /// limit: it drops what passes it and reads on to EOF (or the abort), so the child is never blocked on a full pipe.
    private static func drainStreamingOutput(
        _ handle: FileHandle, abort: StreamingAbortSignal, limit: Int?, discardPastLimit: Bool = false,
        onOverflow: @escaping @Sendable () -> Void
    ) async -> Data {
        #if os(Windows)
        return await readToEnd(handle, limit: limit, discardPastLimit: discardPastLimit, onOverflow: onOverflow)
        #else
        return await withCheckedContinuation { (continuation: CheckedContinuation<Data, Never>) in
            let box = HandleBox(handle)
            let thread = Thread {
                // Partial data on early exit is the honest answer, matching `readToEnd`.
                let data = Self.readToEndOrAbort(
                    box.handle.fileDescriptor, abort: abort, limit: limit, discardPastLimit: discardPastLimit,
                    onOverflow: onOverflow)
                try? box.handle.close()
                continuation.resume(returning: data)
            }
            thread.name = "nucleic.gitrunner.stream-drain"
            thread.start()
        }
        #endif
    }

    #if !os(Windows)
    /// Read `fd` to EOF, parking in `poll(2)` on the descriptor *and* the abort signal. On abort
    /// the bytes already buffered in the pipe are taken and the thread lets go — a survivor may
    /// hold the write end open forever, and partial output on a torn-down stream is the honest
    /// answer, matching `readToEnd`.
    /// h3-sdk-fix-9 (S8-1): with `limit`, a read that would take the total past it calls `onOverflow` once and returns
    /// nothing (never a cut stream); at most `limit` bytes are held.
    /// h3-sdk-fix-10 (P10-5, H3-D228): with `discardPastLimit`, `onOverflow` runs once, what was kept is dropped and
    /// the loop reads on into the same reused buffer, appending nothing, until EOF or the abort; it returns nothing.
    /// TW-X6i-2 (the app's H3-D210): while discarding it looks at the abort after every read (`hasFired`), not only
    /// on `EAGAIN`, so a writer that outlives git and keeps the pipe full cannot keep the drain going.
    private static func readToEndOrAbort(
        _ fd: Int32, abort: StreamingAbortSignal, limit: Int? = nil, discardPastLimit: Bool = false,
        onOverflow: (@Sendable () -> Void)? = nil
    ) -> Data {
        guard fd >= 0 else { return Data() }
        setStreamingNonBlocking(fd)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        var aborted = false
        var discarding = false
        while true {
            let read = buffer.withUnsafeMutableBytes { raw -> Int in
                Foundation.read(fd, raw.baseAddress, raw.count)
            }
            if read > 0 {
                if discarding {
                    if abort.hasFired { break }
                    continue
                }
                if let limit, data.count + read > limit {
                    onOverflow?()
                    guard discardPastLimit else { return Data() }
                    discarding = true
                    data = Data()
                    continue
                }
                data.append(contentsOf: buffer[0..<read])
                continue
            }
            if read == 0 { break }  // EOF: every write end is closed.
            let code = errno
            if code == EINTR { continue }
            guard code == EAGAIN || code == EWOULDBLOCK else { break }
            // The teardown pass above already drained what the pipe held; nothing more is coming
            // that we are willing to wait for.
            if aborted { break }
            switch pollStreaming(fd, events: Int16(POLLIN), abort: abort) {
            case .ready: continue
            case .aborted: aborted = true  // one more read takes whatever is already buffered
            case .failed: return data
            }
        }
        return data
    }

    #if DEBUG
    /// h3-sdk-fix-10 (TW-X6i-2; the app's `discardingDrain`): tests only. The streaming drain's loop in discard mode over
    /// `fd` (a regular file or a pipe the test holds), with a fresh abort signal already fired (`abortFired`) or not.
    /// Returns the bytes the loop kept. The test reads the descriptor's offset afterwards: a loop that looks at the abort
    /// stops a chunk past the limit; one that does not reads a regular file to its end.
    static func testDiscardingDrain(_ fd: Int32, limit: Int, abortFired: Bool) -> Int {
        let abort = StreamingAbortSignal()
        if abortFired { abort.fire() }
        return readToEndOrAbort(fd, abort: abort, limit: limit, discardPastLimit: true, onOverflow: nil).count
    }
    #endif

    /// Write `chunk` in full to `fd`, parking in `poll(2)` on the descriptor *and* the abort
    /// signal. This is the only way to free a writer blocked on a full pipe whose read end an
    /// orphaned descendant still holds: killing the child does not close it, and yanking the
    /// descriptor out from under an in-flight `write(2)` is not an option.
    private static func writeAllStreaming(
        _ fd: Int32, _ chunk: Data, abort: StreamingAbortSignal
    ) throws {
        guard fd >= 0 else { throw GitError.spawnFailed("git stdin is not open") }
        let total = chunk.count
        var offset = 0
        while offset < total {
            let written = chunk.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Foundation.write(fd, base + offset, total - offset)
            }
            if written > 0 {
                offset += written
                continue
            }
            let code = written == 0 ? EIO : errno
            if code == EINTR { continue }
            guard code == EAGAIN || code == EWOULDBLOCK else {
                throw GitError.spawnFailed(
                    "git stdin write failed: \(String(cString: strerror(code)))")
            }
            switch pollStreaming(fd, events: Int16(POLLOUT), abort: abort) {
            case .ready: continue
            case .aborted: throw CancellationError()
            case .failed: throw GitError.spawnFailed("git stdin poll failed")
            }
        }
    }

    private enum StreamingPollOutcome { case ready, aborted, failed }

    /// Park until `fd` is ready for `events`, the abort signal fires, or polling fails. The abort
    /// signal is level-triggered and never consumed, so every waiter sees a single `fire()`.
    private static func pollStreaming(
        _ fd: Int32, events: Int16, abort: StreamingAbortSignal
    ) -> StreamingPollOutcome {
        var entries = [pollfd(fd: fd, events: events, revents: 0)]
        let abortFD = abort.waitDescriptor
        if abortFD >= 0 {
            entries.append(pollfd(fd: abortFD, events: Int16(POLLIN), revents: 0))
        }
        while true {
            let ready = entries.withUnsafeMutableBufferPointer { buffer in
                poll(buffer.baseAddress, nfds_t(buffer.count), -1)
            }
            if ready < 0 {
                if errno == EINTR { continue }
                return .failed
            }
            // Abort first: a descriptor that is *also* ready still belongs to a stream we are
            // giving up on, and the caller's error is the more specific diagnosis.
            if entries.count > 1, entries[1].revents != 0 { return .aborted }
            if entries[0].revents != 0 { return .ready }
        }
    }

    private static func setStreamingNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
    }
    #endif

    /// One level-triggered wake-up shared by a streaming call's writer and both drains. A
    /// self-pipe rather than a flag because the threads park in `poll(2)`, and only a readable
    /// descriptor wakes that — a flag would need a spin. Fired at most once and never consumed,
    /// so it stays readable and every waiter sees it. The descriptors close when the last thread
    /// releases its reference.
    fileprivate final class StreamingAbortSignal: @unchecked Sendable {
        private let lock = NSLock()
        private var readEnd: Int32 = -1
        private var writeEnd: Int32 = -1
        private var fired = false

        /// Why the self-pipe could not be created, or nil when it exists. A streaming call whose
        /// threads cannot be woken is not a degraded call, it is an unbounded one — the writer and
        /// both drains would park on descriptors a survivor may hold open forever — so
        /// ``GitRunner/runStreamingInput(_:in:env:timeout:produce:)`` fails on this rather than
        /// starting a command it could not reliably tear down.
        private(set) var creationFailure: String?

        init() {
            #if !os(Windows)
            var pair: [Int32] = [-1, -1]
            guard pipe(&pair) == 0 else {
                creationFailure = String(cString: strerror(errno))
                return
            }
            for fd in pair { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
            // Non-blocking on the write end so `fire()` can never park, even in the impossible
            // case of a full one-byte pipe.
            let flags = fcntl(pair[1], F_GETFL)
            if flags >= 0 { _ = fcntl(pair[1], F_SETFL, flags | O_NONBLOCK) }
            readEnd = pair[0]
            writeEnd = pair[1]
            #endif
        }

        /// The descriptor to poll alongside the pipe being written or read, or -1 when the pipe
        /// could not be created (the threads then fall back to waiting on their own descriptor,
        /// which is the pre-poll behaviour).
        var waitDescriptor: Int32 {
            lock.lock()
            defer { lock.unlock() }
            return readEnd
        }

        /// h3-sdk-fix-10 (TW-X6i-2; the app's H3-D210): whether `fire()` has run. A draining reader looks at it after
        /// every read, so a writer that outlives git cannot keep a discarding drain going: the reader's loop reaches
        /// `poll(2)` only on `EAGAIN`.
        var hasFired: Bool {
            lock.lock()
            defer { lock.unlock() }
            return fired
        }

        /// Safe from a cancellation handler and from any thread; repeated calls are no-ops.
        func fire() {
            lock.lock()
            let already = fired
            fired = true
            let fd = writeEnd
            lock.unlock()
            guard !already, fd >= 0 else { return }
            var byte: UInt8 = 1
            #if !os(Windows)
            _ = withUnsafeBytes(of: &byte) { Foundation.write(fd, $0.baseAddress, 1) }
            #endif
        }

        deinit {
            #if !os(Windows)
            if readEnd >= 0 { close(readEnd) }
            if writeEnd >= 0 { close(writeEnd) }
            #endif
        }
    }

    /// The idle bound for one streaming invocation. `window` is the longest the call may go
    /// *without progress*; it is not a bound on the call. A restore feeding a 10 GiB pack across a
    /// slow mesh made steady progress for far longer than any wall-clock budget worth setting, and
    /// a total bound turned that healthy transfer into `timedOut` — while a producer genuinely
    /// wedged on a child that stopped reading was caught by the same number in seconds.
    ///
    /// The disarm is two-sided on purpose. Retiring it when the child exits would leave a writer
    /// parked on stdin a grandchild still holds unbounded; retiring it when the writer finishes
    /// would leave a wedged child after EOF unbounded. Only once *both* have happened is there
    /// nothing left to interrupt, and that transition happens under the same lock `claimExpiry`
    /// takes — which is what makes it impossible for a deadline expiring at the last instant to
    /// relabel a finished, successful call as timed out.
    fileprivate final class StreamingIdleDeadline: @unchecked Sendable {
        private let lock = NSLock()
        private let window: TimeInterval
        private var lastProgress = DispatchTime.now()
        private var writerFinished = false
        private var childExited = false
        private var retired = false

        init(window: TimeInterval) { self.window = window }

        /// Re-arm: the child took a chunk (or the stream was closed at EOF), so the call is alive.
        func noteProgress() {
            lock.lock()
            lastProgress = DispatchTime.now()
            lock.unlock()
        }

        func noteWriterFinished() {
            lock.lock()
            writerFinished = true
            if childExited { retired = true }
            lock.unlock()
        }

        func noteChildExited() {
            lock.lock()
            childExited = true
            if writerFinished { retired = true }
            lock.unlock()
        }

        /// Seconds left in the current window, or nil once the deadline is retired for good.
        func remaining() -> TimeInterval? {
            lock.lock()
            defer { lock.unlock() }
            guard !retired else { return nil }
            return max(0, window - elapsedSinceProgressLocked())
        }

        /// Take the expiry, exactly once. False when progress landed first or the call has already
        /// finished — the caller must not kill anything on a false.
        func claimExpiry() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !retired, elapsedSinceProgressLocked() >= window else { return false }
            retired = true
            return true
        }

        /// The producer's sink, wrapped so that a chunk the child actually took re-arms the
        /// window. Deliberately the *completion* of a write rather than its submission: a write
        /// parked on a full pipe is the stall being measured, not progress against it.
        func pacing(_ sink: GitStreamingInputSink) -> GitStreamingInputSink {
            GitStreamingInputSink { [self] bytes in
                try await sink.write(bytes)
                noteProgress()
            }
        }

        private func elapsedSinceProgressLocked() -> TimeInterval {
            Double(DispatchTime.now().uptimeNanoseconds - lastProgress.uptimeNanoseconds) / 1e9
        }
    }

    /// Await the child's exit under the same bounded, cancellation-aware discipline `run` uses.
    /// Cancellation here aborts the pump rather than terminating inline: the pump's teardown *is*
    /// the child termination, and routing through it also unwinds a writer parked in `write(2)`.
    private static func finishStreamingProcess(
        _ termination: TerminationSignal, killed: KilledFlag, pump: StreamingInputPump
    ) async {
        await withTaskCancellationHandler {
            await termination.wait()
        } onCancel: {
            killed.set()
            pump.abort(CancellationError())
        }
    }

    /// The capacity-one hand-off between the async producer and the dedicated thread writing the
    /// child's stdin. `write` returns only once its chunk has been written in full (or the write
    /// failed) — that *is* the backpressure.
    ///
    /// A thread rather than `DispatchIO` for the reason ``drainStreamingOutput(_:)`` gives, and
    /// because the write side needs a blocking `write(2)`: the kernel's pipe buffer is the flow
    /// control, and a callback-driven writer would have to re-implement it in userspace.
    fileprivate final class StreamingInputPump: @unchecked Sendable {
        private let condition = NSCondition()
        private let handle: FileHandle
        private let abortSignal: StreamingAbortSignal
        private let onAbort: @Sendable (any Error) -> Void

        /// The single chunk in flight and the producer parked until it lands. Guarded by
        /// `condition`; the writer thread is the only consumer.
        private var pending: Data?
        private var waiter: CheckedContinuation<Void, Error>?
        private var eofRequested = false
        private var failure: Error?
        private var closed = false
        private var closeWaiters: [CheckedContinuation<Void, Never>] = []

        init(
            _ handle: FileHandle, abortSignal: StreamingAbortSignal,
            onAbort: @escaping @Sendable (any Error) -> Void
        ) {
            self.handle = handle
            self.abortSignal = abortSignal
            self.onAbort = onAbort
        }

        func start() {
            let thread = Thread { [self] in pumpLoop() }
            thread.name = "hydrangea.gitrunner.stream-stdin"
            thread.start()
        }

        var sink: GitStreamingInputSink {
            GitStreamingInputSink { [self] bytes in try await write(bytes) }
        }

        /// Hand one chunk to the writer and suspend until it has been written or has failed.
        func write(_ bytes: Data) async throws {
            guard !bytes.isEmpty else { return }
            // The pump's whole contribution to peak memory: capacity one, so the largest chunk a
            // producer hands it *is* its high-water mark. Recorded here rather than inferred by
            // the caller so a test can prove the bound end to end.
            HydrangeaStreamingInstrumentation.notePumpBuffered(bytes.count)
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<Void, Error>) in
                    condition.lock()
                    if let failure {
                        condition.unlock()
                        continuation.resume(throwing: failure)
                        return
                    }
                    if closed {
                        condition.unlock()
                        continuation.resume(
                            throwing: GitError.spawnFailed("git stdin is already closed"))
                        return
                    }
                    guard pending == nil, waiter == nil else {
                        condition.unlock()
                        continuation.resume(
                            throwing: GitError.spawnFailed(
                                "concurrent writes to a git streaming stdin sink"))
                        return
                    }
                    pending = bytes
                    waiter = continuation
                    condition.signal()
                    condition.unlock()
                }
            } onCancel: {
                abort(CancellationError())
            }
        }

        /// Producer finished cleanly: ask for EOF and wait for the writer to close stdin.
        func finish() async {
            requestEOF()
            await wait()
        }

        /// Split out of `finish()` because `NSCondition`'s lock is unavailable from an async
        /// body — the waiting itself is the continuation below, not this hand-off.
        private func requestEOF() {
            condition.lock()
            eofRequested = true
            condition.signal()
            condition.unlock()
        }

        /// Wait for the writer thread to exit (stdin closed either way).
        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                condition.lock()
                if closed {
                    condition.unlock()
                    continuation.resume()
                    return
                }
                closeWaiters.append(continuation)
                condition.unlock()
            }
        }

        /// Tear the stream down early. Safe to call repeatedly and from a cancellation handler —
        /// it only touches lock state, then wakes the polling threads and fires `onAbort` (once)
        /// outside the lock. The self-pipe comes first: it is what unparks a writer already
        /// inside `write(2)`, and it does not depend on the child, or anything the child forked,
        /// actually dying.
        func abort(_ error: Error) {
            condition.lock()
            let first = failure == nil
            if first { failure = error }
            let parked = waiter
            waiter = nil
            pending = nil
            condition.signal()
            condition.unlock()
            abortSignal.fire()
            parked?.resume(throwing: error)
            if first { onAbort(error) }
        }

        private func pumpLoop() {
            #if !os(Windows)
            // A write racing the child's death must fail with EPIPE, not raise SIGPIPE and take
            // the whole process down with it. Blocking the signal on *this* thread leaves the
            // process-wide disposition untouched, and a thread-directed SIGPIPE left pending is
            // discarded when the thread exits below.
            var blocked = sigset_t()
            sigemptyset(&blocked)
            sigaddset(&blocked, SIGPIPE)
            pthread_sigmask(SIG_BLOCK, &blocked, nil)

            // Non-blocking + `poll(2)` below: a blocking `write(2)` on a full pipe can only be
            // woken by the reader, and the reader may be an orphan we cannot reach.
            GitRunner.setStreamingNonBlocking(handle.fileDescriptor)
            #endif

            condition.lock()
            while true {
                while pending == nil, !eofRequested, failure == nil { condition.wait() }
                if failure != nil { break }
                guard let chunk = pending else { break }  // EOF requested with nothing in flight
                pending = nil
                condition.unlock()

                var thrown: Error?
                do {
                    #if os(Windows)
                    try handle.write(contentsOf: chunk)
                    #else
                    try GitRunner.writeAllStreaming(
                        handle.fileDescriptor, chunk, abort: abortSignal)
                    #endif
                } catch { thrown = error }

                condition.lock()
                let parked = waiter
                waiter = nil
                if let thrown, failure == nil { failure = thrown }
                condition.unlock()
                if let thrown { parked?.resume(throwing: thrown) } else { parked?.resume() }
                condition.lock()
                if failure != nil { break }
            }
            condition.unlock()

            // The writer owns the descriptor's end of life, so this is the one and only close.
            try? handle.close()

            condition.lock()
            closed = true
            let stragglers = closeWaiters
            closeWaiters = []
            let parked = waiter
            waiter = nil
            let reason = failure
            condition.unlock()
            parked?.resume(throwing: reason ?? GitError.spawnFailed("git stdin closed"))
            for straggler in stragglers { straggler.resume() }
        }
    }

    /// Runs a command and returns trimmed stdout, throwing `GitError.commandFailed`
    /// on a non-zero exit. `acceptStatuses` lets callers treat expected non-zero exits
    /// (e.g. `git diff --no-index` returning 1 for "files differ") as success.
    @discardableResult
    public func checked(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        acceptStatuses: Set<Int32> = [0], timeout: TimeInterval = GitRunner.defaultTimeout
    ) async throws -> String {
        let result = try await run(args, in: cwd, env: env, timeout: timeout)
        guard acceptStatuses.contains(result.status) else {
            throw GitError.commandFailed(
                command: "git " + args.joined(separator: " "),
                status: result.status,
                stderr: result.stderr)
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// h3-sdk-fix-9 (S8-1): `checked` with the caller's own byte limit for each captured stream
    /// (`run(_:in:env:timeout:outputLimit:)`). `package`: the public `checked` keeps its shape.
    @discardableResult
    package func checked(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        acceptStatuses: Set<Int32> = [0], timeout: TimeInterval = GitRunner.defaultTimeout, outputLimit: Int
    ) async throws -> String {
        let result = try await run(args, in: cwd, env: env, timeout: timeout, outputLimit: outputLimit)
        guard acceptStatuses.contains(result.status) else {
            throw GitError.commandFailed(
                command: "git " + args.joined(separator: " "),
                status: result.status,
                stderr: result.stderr)
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// h3-sdk-fix-7 (item 5): `workingDirectory`, when held, is the child's working directory by descriptor
    /// (`GitSpawnedProcess.launch`); it crosses the spawn queue as is (`Sendable`).
    private static func spawn(
        _ process: Process, workingDirectory: HostGitSDKHeldDirectory? = nil
    ) async throws -> (out: Pipe, err: Pipe, child: GitSpawnedProcess) {
        let box = ProcessBox(process)
        return try await withCheckedThrowingContinuation { continuation in
            spawnQueue.async {
                let outPipe = Pipe()
                let errPipe = Pipe()
                box.process.standardOutput = outPipe
                box.process.standardError = errPipe
                box.process.standardInput = FileHandle.nullDevice
                do {
                    let child = try GitSpawnedProcess.launch(box.process, workingDirectory: workingDirectory)
                    GitSpawnedProcess.closeParentPipeEndsAfterSpawn(
                        stdin: nil, stdout: outPipe, stderr: errPipe)
                    continuation.resume(returning: (outPipe, errPipe, child))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func readToEnd(_ handle: FileHandle) async -> Data {
        return await withCheckedContinuation { continuation in
            let box = HandleBox(handle)
            let thread = Thread {
                let data = (try? box.handle.readToEnd()) ?? nil
                try? box.handle.close()
                continuation.resume(returning: data ?? Data())
            }
            thread.name = "hydrangea.gitrunner.drain"
            thread.start()
        }
    }

    /// The bytes read from a limited stream at a time.
    private static let limitedReadChunk = 64 << 10

    /// h3-sdk-fix-8 (S7-2): `readToEnd` with a byte limit, counted as the bytes arrive (never the whole stream read first
    /// and measured after): read in chunks of `limitedReadChunk`; when a chunk would take the total past `limit`,
    /// `onOverflow` runs once on the reader's thread (the caller kills the child's group there), the read end is closed
    /// and nothing read is returned (an empty `Data`: the caller fails the call, so no cut output is handed on). At most
    /// `limit` bytes are ever held. A nil `limit` is `readToEnd` as it was.
    ///
    /// h3-sdk-fix-10 (P10-5, H3-D228; the app's `discardPastLimit`): with `discardPastLimit` (a call that drains),
    /// passing the limit runs `onOverflow` once at once (the caller only marks the call), drops what was kept, and the
    /// read goes ON to EOF into the same reused buffer, appending nothing, so the writer is never blocked or sent
    /// SIGPIPE and runs to its end; nothing is returned (an empty `Data`). At most `limit` bytes plus one chunk are ever
    /// held, and none after the limit.
    private static func readToEnd(
        _ handle: FileHandle, limit: Int?, discardPastLimit: Bool = false,
        onOverflow: @escaping @Sendable () -> Void
    ) async -> Data {
        guard let limit else { return await readToEnd(handle) }
        return await withCheckedContinuation { continuation in
            let box = HandleBox(handle)
            let thread = Thread {
                var data = Data()
                var overflowed = false
                #if os(Windows)
                while true {
                    guard let chunk = try? box.handle.read(upToCount: Self.limitedReadChunk), !chunk.isEmpty else { break }
                    // h3-sdk-fix-10: draining past the limit: the chunk is dropped, the read goes on to EOF.
                    if overflowed { continue }
                    guard data.count + chunk.count <= limit else {
                        overflowed = true
                        if discardPastLimit {
                            onOverflow()
                            data = Data()
                            continue
                        }
                        break
                    }
                    data.append(chunk)
                }
                #else
                let descriptor = box.handle.fileDescriptor
                var buffer = [UInt8](repeating: 0, count: Self.limitedReadChunk)
                while descriptor >= 0 {
                    let count = buffer.withUnsafeMutableBytes { raw -> Int in
                        Foundation.read(descriptor, raw.baseAddress, raw.count)
                    }
                    if count < 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    if count == 0 { break }   // end of file: every write end is closed
                    // h3-sdk-fix-10: draining past the limit: the chunk is dropped, the read goes on to EOF.
                    if overflowed { continue }
                    guard data.count + count <= limit else {
                        overflowed = true
                        if discardPastLimit {
                            onOverflow()
                            data = Data()
                            continue
                        }
                        break
                    }
                    data.append(contentsOf: buffer[0..<count])
                }
                #endif
                if overflowed && !discardPastLimit {
                    onOverflow()
                    data = Data()
                }
                try? box.handle.close()
                continuation.resume(returning: data)
            }
            thread.name = "hydrangea.gitrunner.drain"
            thread.start()
        }
    }
}

extension GitRunner {
    /// h3-sdk-fix-7 (item 4): one probe child on the runner's own spawn path (`GitSpawnedProcess.launch` →
    /// `launchPOSIX`: its own process group, the default action for SIGTERM/SIGINT/SIGHUP/SIGQUIT/SIGPIPE, an empty
    /// signal mask, and on Darwin `POSIX_SPAWN_CLOEXEC_DEFAULT`): `executable` with `arguments` and exactly `environment`,
    /// in `cwd`, stdin and stderr `/dev/null`, stdout read to its end. Its standard output when it exited 0 within
    /// `timeout`; nil otherwise (at `timeout`: SIGTERM to its group, SIGKILL after the grace). Never through
    /// `pointAtExecutable`/`prepare`: the caller composed the whole command (`HostGitSDKVersionCache`'s probes). Takes no
    /// spawn slot, as the probes never did.
    ///
    /// h3-sdk-fix-8 (S7-2; the app's Y6g-3 (b): the probe's output capped at 8 MiB): standard output is kept up to
    /// `HostGitHardening.capturedOutputLimit` bytes (counted as it arrives); past that the child's group is killed (SIGTERM,
    /// SIGKILL after the grace) and the probe gives nil, with one log line (`code=probe-output-too-large`), never a cut
    /// output. Standard error is `/dev/null`, so nothing else is captured. The limit is read in the caller's task.
    static func runProbeChild(
        executable: String, arguments: [String], environment: [String: String], cwd: String, timeout: TimeInterval
    ) async -> String? {
        let configuredLimit = HostGitHardening.effectiveCapturedOutputLimit
        let outputLimit: Int? = configuredLimit > 0 ? configuredLimit : nil
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        let box = ProcessBox(process)
        // The pipe is created and the child started on the spawn queue (the fd-inheritance window is process-wide); a
        // launch that fails is nil, as the old spawner's `Process.run` failure was.
        let launched: (out: Pipe, child: GitSpawnedProcess)? = await withCheckedContinuation { continuation in
            spawnQueue.async {
                let outPipe = Pipe()
                box.process.standardOutput = outPipe
                box.process.standardError = FileHandle.nullDevice
                box.process.standardInput = FileHandle.nullDevice
                do {
                    let child = try GitSpawnedProcess.launch(box.process)
                    GitSpawnedProcess.closeParentPipeEndsAfterSpawn(stdin: nil, stdout: outPipe, stderr: nil)
                    continuation.resume(returning: (out: outPipe, child: child))
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
        guard let launched else { return nil }
        let child = launched.child
        let outPipe = launched.out
        // The exit is noticed by the runner's waiter thread (int-4's F6 latency fix, kept by construction).
        let overflowed = KilledFlag()
        let outTask = Task {
            await Self.readToEnd(outPipe.fileHandleForReading, limit: outputLimit) {
                overflowed.set()
                child.terminateGroup(afterGrace: Self.killGraceNanos)
            }
        }
        let killed = KilledFlag()
        let deadline: Task<Void, Never>? = timeout > 0
            ? Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                killed.set()
                child.terminateGroup(afterGrace: Self.killGraceNanos)
            }
            : nil
        var out = Data()
        await withTaskCancellationHandler {
            await child.termination.wait()
            out = await outTask.value
        } onCancel: {
            killed.set()
            child.terminateGroup(afterGrace: Self.cancellationKillGraceNanos)
        }
        deadline?.cancel()
        if overflowed.isSet {
            HostGitHardening.log(
                "hostgit.refused runner=sdk repo=- verb=probe code=probe-output-too-large", notice: true)
            return nil
        }
        if killed.isSet {
            _ = await Self.awaitData(outTask, forAtMost: 2)
            return nil
        }
        // `terminationStatus` is the exit code, or the signal's number for a child a signal ended: 0 only for exit 0.
        return child.terminationStatus == 0 ? String(decoding: out, as: UTF8.self) : nil
    }
}

#if os(Linux)
extension GitRunner {
    /// h3-sdk-fix-9 (S8-5): the most descriptor numbers closed one by one when `/proc` is not mounted.
    static let descriptorSweepCeiling = 65_536

    /// h3-sdk-fix-9 (S8-5): the descriptors from 3 up that `launchPOSIX` closes in a child on musl (no close-from
    /// action there), in ascending order. Called on the spawn queue right before the spawn: this process's open
    /// descriptors as `/proc/self/fd` lists them (the listing's own descriptor is among them; closing a number that is
    /// no longer open is a no-op in the child). When `/proc/self/fd` cannot be read (`/proc` not mounted), every number
    /// from 3 to the soft descriptor limit (`sysconf(_SC_OPEN_MAX)`), at most `descriptorSweepCeiling`. Compiled on
    /// every Linux so a glibc build tests it too; only a musl build spawns with it.
    static func descriptorsToCloseInChild() -> [Int32] {
        if let names = try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd") {
            return names.compactMap { Int32($0) }.filter { $0 >= 3 }.sorted()
        }
        let reported = sysconf(Int32(_SC_OPEN_MAX))
        let top = reported > 3 ? min(reported, descriptorSweepCeiling) : descriptorSweepCeiling
        return (3..<top).map { Int32($0) }
    }
}
#endif

/// h3-sdk-fix-7 (item 5, H3-D154): a descriptor the runner holds as a child's working directory (an `init` target
/// opened by `HostGitHardening.openedInitTarget`), closed when its last owner lets go, which is after `posix_spawn` has
/// run the child's file actions (`launchPOSIX` keeps it alive across the call). Declared on every platform so the
/// spawn helpers keep one signature; only POSIX ever makes one (Windows keeps the path).
private final class HostGitSDKHeldDirectory: Sendable {
    let descriptor: Int32
    init(_ descriptor: Int32) { self.descriptor = descriptor }
    deinit {
        #if !os(Windows)
        _ = close(descriptor)
        #endif
    }
}

private final class GitSpawnedProcess: @unchecked Sendable {
    let termination: TerminationSignal
    private let onExit: @Sendable () -> Void

    #if os(Windows)
    private let process: Process
    var pid: pid_t { process.processIdentifier }
    var terminationStatus: Int32 { process.terminationStatus }

    private init(
        process: Process, termination: TerminationSignal,
        onExit: @escaping @Sendable () -> Void
    ) {
        self.process = process
        self.termination = termination
        self.onExit = onExit
    }
    #else
    let pid: pid_t
    private let statusLock = NSLock()
    private var status: Int32 = 0
    /// Exit is *detected* and *collected* separately — `waitid(WNOWAIT)` then `waitpid` — and the
    /// gap between them is the whole point. A zombie still owns its pid, so leaving the child
    /// uncollected keeps the kernel from reissuing the number its process group is named after,
    /// which is what makes a post-grace `kill(-pid, SIGKILL)` provably ours to send. The zombie is
    /// released when this run collects the status, and at the latest when the last reference goes
    /// — and a sweep still in flight holds one.
    private var exited = false
    private var reaped = false
    /// Collecting the child *is* what reading the status does: the caller asks once, when it is
    /// finished with the process, and that is the first moment the pid is safe to give back.
    var terminationStatus: Int32 {
        statusLock.lock()
        defer { statusLock.unlock() }
        reapLocked()
        return status
    }

    /// Collect the zombie. Returns immediately: the child has already been seen to exit, so there
    /// is nothing left to wait for.
    private func reapLocked() {
        guard exited, !reaped else { return }
        var rawStatus: Int32 = 0
        var result: pid_t
        repeat { result = waitpid(pid, &rawStatus, 0) } while result < 0 && errno == EINTR
        if result == pid {
            let signal = rawStatus & 0x7f
            status = signal == 0 ? (rawStatus >> 8) & 0xff : signal
        } else {
            status = -1
        }
        reaped = true
    }

    /// The backstop for a run that threw instead of asking for a status. The waiter thread and any
    /// in-flight sweep both hold this object, so by the time it runs the group is finished with.
    deinit {
        statusLock.lock()
        reapLocked()
        statusLock.unlock()
    }

    private init(
        pid: pid_t, termination: TerminationSignal,
        onExit: @escaping @Sendable () -> Void
    ) {
        self.pid = pid
        self.termination = termination
        self.onExit = onExit
    }
    #endif

    /// h3-sdk-fix-7 (item 5): `workingDirectory` (POSIX only; Windows never holds one and ignores it) is the child's
    /// working directory by descriptor, in place of `process.currentDirectoryURL` (`launchPOSIX`).
    static func launch(
        _ process: Process, workingDirectory: HostGitSDKHeldDirectory? = nil,
        onExit: @escaping @Sendable () -> Void = {}
    ) throws -> GitSpawnedProcess {
        let termination = TerminationSignal()
        #if os(Windows)
        _ = workingDirectory
        process.terminationHandler = { _ in
            onExit()
            termination.fire()
        }
        try process.run()
        return GitSpawnedProcess(process: process, termination: termination, onExit: onExit)
        #else
        let pid = try launchPOSIX(process, workingDirectory: workingDirectory)
        let child = GitSpawnedProcess(pid: pid, termination: termination, onExit: onExit)
        child.startWaiter()
        return child
        #endif
    }

    func signalGroup(_ signal: Int32) {
        #if os(Windows)
        if process.isRunning { process.terminate() }
        #else
        guard pid > 0 else { return }
        while kill(-pid, signal) != 0 {
            if errno == EINTR { continue }
            return
        }
        #endif
    }

    /// SIGTERM the group now, then SIGKILL whatever is still standing once `graceNanos` has passed.
    ///
    /// The second signal is the delicate one: it goes out seconds after the first, and by then the
    /// leader has usually exited — a shell that backgrounds a straggler and returns is the common
    /// case, not the exotic one. A pid whose process has been *reaped* is the kernel's to reissue,
    /// and with it the group id named after it, so a post-grace `kill(-pid, SIGKILL)` aimed at a
    /// remembered number can land on a stranger. The fix is to keep the number: the child is left
    /// a zombie until this run is finished with it, the kernel will not hand a zombie's pid out,
    /// and the group being swept is therefore still provably ours.
    func terminateGroup(afterGrace graceNanos: UInt64) {
        signalGroup(SIGTERM)
        Task.detached { [self] in
            try? await Task.sleep(nanoseconds: graceNanos)
            signalGroupIfUnreaped(SIGKILL)
        }
    }

    /// `signalGroup`, but only while the reap is still pending. The lock spans the signal rather
    /// than just the check, so nothing can collect the leader — and nothing can recycle its id —
    /// between the two.
    private func signalGroupIfUnreaped(_ signal: Int32) {
        #if os(Windows)
        if process.isRunning { process.terminate() }
        #else
        statusLock.lock()
        defer { statusLock.unlock() }
        guard !reaped else { return }
        signalGroup(signal)
        #endif
    }

    static func closeParentPipeEndsAfterSpawn(
        stdin: Pipe?, stdout: Pipe?, stderr: Pipe?
    ) {
        #if !os(Windows)
        try? stdin?.fileHandleForReading.close()
        try? stdout?.fileHandleForWriting.close()
        try? stderr?.fileHandleForWriting.close()
        #endif
    }

    #if !os(Windows)
    /// How long the waiter keeps re-noticing a child that `waitid` will not report on while
    /// `waitpid` says it is still running. It outlasts the longest teardown grace deliberately: a
    /// timed-out run's SIGKILL lands well inside this window, so the loop ends by collecting the
    /// child rather than by giving up on it.
    private static let noticeRetryLimit = 200
    private static let noticeRetryInterval = 0.025

    private func startWaiter() {
        let thread = Thread { [self] in
            // Notice the exit without collecting it. `WNOWAIT` leaves the child a zombie, and a
            // zombie's pid is one the kernel will not hand out — which is what lets a teardown
            // still SIGKILL this process group a full grace after its leader is gone.
            var info = siginfo_t()
            // Set only on the paths that learn something: a status worth publishing, and whether
            // the pid has been handed back. A plain `waitid` success leaves both alone — the child
            // is a pinned zombie, and collecting it is the status read's job.
            var collectedStatus: Int32?
            var pidReleased = false
            for attempt in 0...Self.noticeRetryLimit {
                var noticed: Int32
                repeat {
                    noticed = waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT)
                } while noticed < 0 && errno == EINTR
                if noticed == 0 { break }

                // `waitid` failed without proving that the child was collected. Give `waitpid`
                // one non-blocking chance: a collection or ECHILD makes the pid safe to release.
                // A plain zero is the answer that must not be read as an exit — the child is
                // simply still running, and announcing a termination that has not happened would
                // hand the caller a status for a live process and park the next status read in a
                // blocking `waitpid`. Keep noticing instead.
                var rawStatus: Int32 = 0
                var collected: pid_t
                repeat {
                    collected = waitpid(pid, &rawStatus, WNOHANG)
                } while collected < 0 && errno == EINTR
                let waitErrno = collected < 0 ? errno : 0
                if collected == pid {
                    let signal = rawStatus & 0x7f
                    collectedStatus = signal == 0 ? (rawStatus >> 8) & 0xff : signal
                    pidReleased = true
                    break
                }
                if collected < 0 && waitErrno == ECHILD {
                    collectedStatus = -1
                    pidReleased = true
                    break
                }
                guard attempt < Self.noticeRetryLimit else {
                    // `waitid` is broken *and* the child has outlived every grace a caller is
                    // willing to wait out. Unwind rather than watch forever: `reaped` stays false,
                    // so a sweep still in flight SIGKILLs the group with its id still pinned.
                    collectedStatus = -1
                    break
                }
                Thread.sleep(forTimeInterval: Self.noticeRetryInterval)
            }
            statusLock.lock()
            exited = true
            if let collectedStatus {
                status = collectedStatus
                reaped = pidReleased
            }
            statusLock.unlock()
            onExit()
            termination.fire()
        }
        thread.name = "hydrangea.gitrunner.waitpid"
        thread.start()
    }

    /// h3-sdk-fix-7 (item 5; the app's round 6e): with `workingDirectory`, the child's working directory is that held
    /// folder, set by `posix_spawn_file_actions_addfchdir` on Darwin (`…_np` on glibc 2.29 and later); no path-based
    /// working directory is set then (`process.currentDirectoryURL` is ignored). The action runs in the child before exec,
    /// so the descriptor's `O_CLOEXEC` does not stop it and the child does not inherit it. The caller keeps ownership: the
    /// reference is held across `posix_spawn` (`withExtendedLifetime`).
    private static func launchPOSIX(
        _ process: Process, workingDirectory: HostGitSDKHeldDirectory? = nil
    ) throws -> pid_t {
        guard let executable = process.executableURL?.path else {
            throw POSIXSpawnFailure("missing executable")
        }
        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        #else
        var actions = posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
        #endif
        var code = posix_spawn_file_actions_init(&actions)
        guard code == 0 else { throw POSIXSpawnFailure(code) }
        defer { posix_spawn_file_actions_destroy(&actions) }
        code = posix_spawnattr_init(&attributes)
        guard code == 0 else { throw POSIXSpawnFailure(code) }
        defer { posix_spawnattr_destroy(&attributes) }

        code = posix_spawnattr_setpgroup(&attributes, 0)
        guard code == 0 else { throw POSIXSpawnFailure(code) }
        // h3-sdk-fix-7 (item 4, H3-D153; the app's integration 6a finding S-T): an ignored disposition and a blocked mask
        // survive exec; hydrangead ignores SIGTERM and SIGINT on purpose (hydrangead/main.swift:286-287, for its dispatch
        // signal sources), so its git children ignored the runner's SIGTERM and git's own clean-up of their children (a
        // dead `fetch` waited on its `upload-pack` until the runner's time-out). Every child starts with the default
        // action for these and an empty mask.
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal in [SIGTERM, SIGINT, SIGHUP, SIGQUIT, SIGPIPE] { sigaddset(&defaults, signal) }
        code = posix_spawnattr_setsigdefault(&attributes, &defaults)
        guard code == 0 else { throw POSIXSpawnFailure(code) }
        var unblocked = sigset_t()
        sigemptyset(&unblocked)
        code = posix_spawnattr_setsigmask(&attributes, &unblocked)
        guard code == 0 else { throw POSIXSpawnFailure(code) }
        let signalFlags = POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        #if canImport(Darwin)
        // Darwin (H3-D153; the app's H3-D138): the child starts with every descriptor closed except those the file
        // actions below name (the three stdio targets, by `dup2`, `open` or `addinherit_np`); a held working directory is
        // used by `addfchdir` before exec. No child of this runner is meant to inherit anything else.
        code = posix_spawnattr_setflags(
            &attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | signalFlags))
        #else
        code = posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | signalFlags))
        #endif
        guard code == 0 else { throw POSIXSpawnFailure(code) }
        #if os(Linux)
        // The child would inherit this spawn queue thread's mask, with SIGTERM blocked: a timeout
        // would then wait out its whole grace and SIGKILL, never terminating the child cleanly.
        code = SpawnSignalMask.applyEmptyMask(to: &attributes)
        guard code == 0 else { throw POSIXSpawnFailure(code) }
        #endif
        if let workingDirectory {
            // Darwin: the POSIX.1-2024 name (the SDK deprecates the `_np` twin since macOS 26; the package's deployment
            // target is above it). glibc: the `_np` name.
            #if canImport(Darwin)
            code = posix_spawn_file_actions_addfchdir(&actions, workingDirectory.descriptor)
            #else
            code = posix_spawn_file_actions_addfchdir_np(&actions, workingDirectory.descriptor)
            #endif
            guard code == 0 else { throw POSIXSpawnFailure(code) }
        } else if let cwd = process.currentDirectoryURL?.path {
            code = cwd.withCString { posix_spawn_file_actions_addchdir_np(&actions, $0) }
            guard code == 0 else { throw POSIXSpawnFailure(code) }
        }

        func addStdio(_ stream: Any?, target: Int32, input: Bool) throws {
            // h3-sdk-fix-7 (as the app's): every launch wires all three streams explicitly (a pipe, an open file, or
            // `FileHandle.nullDevice`), so a missing one is a requested redirect without its stream; the child would
            // inherit this process's descriptor (and on Darwin start without one). Fail the launch instead.
            guard let stream else {
                throw POSIXSpawnFailure("stdio for fd \(target) was requested but has no stream")
            }
            let descriptor: Int32
            if let pipe = stream as? Pipe {
                for fd in [pipe.fileHandleForReading.fileDescriptor,
                           pipe.fileHandleForWriting.fileDescriptor] {
                    let flags = fcntl(fd, F_GETFD)
                    if flags >= 0 { _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC) }
                }
                descriptor = input
                    ? pipe.fileHandleForReading.fileDescriptor
                    : pipe.fileHandleForWriting.fileDescriptor
            } else if let handle = stream as? FileHandle {
                descriptor = handle.fileDescriptor
            } else {
                throw POSIXSpawnFailure("unsupported stdio object")
            }
            // Foundation's POSIX `FileHandle.nullDevice` is a sentinel with fd -1; `Process`
            // recognizes it, but our direct spawn has to materialize the `/dev/null` action.
            if descriptor < 0, stream is FileHandle {
                let flags = input ? O_RDONLY : O_WRONLY
                let result = "/dev/null".withCString {
                    posix_spawn_file_actions_addopen(&actions, target, $0, flags, 0)
                }
                guard result == 0 else { throw POSIXSpawnFailure(result) }
                return
            }
            guard descriptor >= 0 else { throw POSIXSpawnFailure("closed stdio descriptor") }
            if descriptor != target {
                let result = posix_spawn_file_actions_adddup2(&actions, descriptor, target)
                guard result == 0 else { throw POSIXSpawnFailure(result) }
            } else {
                // h3-sdk-fix-7: a stream that already sits at its target number gets no `dup2`; with
                // `POSIX_SPAWN_CLOEXEC_DEFAULT` it must be named, or the child would start without it.
                #if canImport(Darwin)
                let result = posix_spawn_file_actions_addinherit_np(&actions, target)
                guard result == 0 else { throw POSIXSpawnFailure(result) }
                #endif
            }
        }
        try addStdio(process.standardInput, target: STDIN_FILENO, input: true)
        try addStdio(process.standardOutput, target: STDOUT_FILENO, input: false)
        try addStdio(process.standardError, target: STDERR_FILENO, input: false)
        // Descriptors from 3 up, closed in the child after every other file action (h3-sdk-fix-8 S7-3; h3-sdk-fix-9 S8-5,
        // S8-11). What each platform needs:
        // - Darwin: nothing here; `POSIX_SPAWN_CLOEXEC_DEFAULT` (above) already starts the child with only the named
        //   descriptors.
        // - glibc: `posix_spawn_file_actions_addclosefrom_np`, which glibc declares from 2.34 on: HydrangeaCore now needs
        //   glibc 2.34 or later to COMPILE on Linux (before round 8, 2.29 for `addfchdir_np`); on an older glibc the build
        //   fails at this line, never at run time. glibc runs the action with `close_range` (Linux 5.9 and later) and
        //   falls back to listing `/proc/self/fd`; on a kernel older than 5.9 without `/proc` mounted the action, so the
        //   spawn, fails, and every call of this runner fails with it (to confirm in glibc's `spawni`).
        // - musl (the shipped static Linux build, `x86_64-swift-linux-musl`): musl has no close-from action (and a static
        //   binary has no loader to look one up), so the runner lists this process's open descriptors from
        //   `/proc/self/fd` right before the spawn, on the spawn queue, and adds one close action for each from 3 up
        //   (`descriptorsToCloseInChild`). musl runs the actions in order, ignores a close of a descriptor that is not
        //   open, and moves its own error pipe out of the way of any action that names it. Residual: a descriptor
        //   another thread opens WITHOUT `O_CLOEXEC` between the listing and the spawn is inherited (a window of
        //   microseconds; the runner's own pipes are made on this queue and marked close-on-exec). Without `/proc`
        //   mounted, every number from 3 to the soft descriptor limit (at most `descriptorSweepCeiling`) is closed
        //   instead; a descriptor numbered above that ceiling would then be inherited.
        // In every case the action comes after the working directory was set from the held descriptor (above), so that
        // descriptor is used before it is closed, and after the three stdio targets were put in place; no child of this
        // runner is meant to inherit anything else (the list in the Darwin comment above).
        #if canImport(Glibc)
        // As the package's other glibc launchers (`HydrangeadHostLauncher.spawn`, `HostKernelSpawn.spawn`), which need
        // glibc 2.34 as well.
        code = posix_spawn_file_actions_addclosefrom_np(&actions, 3)
        guard code == 0 else { throw POSIXSpawnFailure(code) }
        #elseif canImport(Musl)
        for descriptor in GitRunner.descriptorsToCloseInChild() {
            code = posix_spawn_file_actions_addclose(&actions, descriptor)
            guard code == 0 else { throw POSIXSpawnFailure(code) }
        }
        #endif

        let argv = try CStringVector([executable] + (process.arguments ?? []))
        let environment = process.environment ?? ProcessInfo.processInfo.environment
        let envp = try CStringVector(environment.sorted(by: { $0.key < $1.key }).map {
            "\($0.key)=\($0.value)"
        })
        var argvValues = argv.values
        var environmentValues = envp.values
        var pid: pid_t = 0
        // h3-sdk-fix-7 (item 5): the held folder's descriptor stays open until `posix_spawn` has run the file actions.
        code = withExtendedLifetime(workingDirectory) {
            posix_spawn(&pid, executable, &actions, &attributes, &argvValues, &environmentValues)
        }
        guard code == 0, pid > 0 else { throw POSIXSpawnFailure(code == 0 ? EINVAL : code) }
        return pid
    }

    #endif
}

#if !os(Windows)
private final class CStringVector {
    let values: [UnsafeMutablePointer<CChar>?]

    init(_ strings: [String]) throws {
        var allocated: [UnsafeMutablePointer<CChar>?] = []
        allocated.reserveCapacity(strings.count + 1)
        for string in strings {
            guard let pointer = strdup(string) else {
                for case let pointer? in allocated { free(pointer) }
                throw POSIXSpawnFailure(ENOMEM)
            }
            allocated.append(pointer)
        }
        allocated.append(nil)
        values = allocated
    }

    deinit { for case let pointer? in values { free(pointer) } }
}

private struct POSIXSpawnFailure: LocalizedError {
    let errorDescription: String?
    init(_ code: Int32) { errorDescription = String(cString: strerror(code)) }
    init(_ message: String) { errorDescription = message }
}
#endif

private struct HandleBox: @unchecked Sendable {
    let handle: FileHandle
    init(_ handle: FileHandle) { self.handle = handle }
}

private struct ProcessBox: @unchecked Sendable {
    let process: Process
    init(_ process: Process) { self.process = process }
}

/// Claims exactly one continuation resume when a killed process's pipe drain races its fallback
/// bound. The losing task is harmlessly left to finish after its inherited descriptor closes.
private final class GitTimeoutResumeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }
}

private final class KilledFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class TerminationSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var continuation: CheckedContinuation<Void, Never>?

    func fire() {
        _ = fireIfNeeded()
    }

    @discardableResult
    func fireIfNeeded() -> Bool {
        lock.lock()
        guard !fired else {
            lock.unlock()
            return false
        }
        fired = true
        let saved = continuation
        continuation = nil
        lock.unlock()
        saved?.resume()
        return true
    }

    var hasFired: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fired
    }

    func wait() async {
        await withCheckedContinuation { (newContinuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if fired {
                lock.unlock()
                newContinuation.resume()
            } else {
                continuation = newContinuation
                lock.unlock()
            }
        }
    }
}

/// A FIFO, cancellation-aware counting semaphore: at most `limit` holders at once, waiters served
/// in arrival order. A freed slot is handed straight to the head waiter rather than returned to
/// the pool, so a newcomer can never overtake a queued caller. A cancelled waiter leaves the
/// queue and throws `CancellationError` without ever holding a slot.
final class GitSpawnGate: @unchecked Sendable {
    private struct Waiter {
        let id: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private let limit: Int
    private var available: Int
    private var waiters: [Waiter] = []
    private var nextID: UInt64 = 0

    /// The host-wide cap consulted after the in-process slot is taken (node tenancy T0); nil
    /// keeps the in-process gate alone. Read per acquisition, so a host can install it late.
    private let hostCap: @Sendable () -> HydrangeaHostGitCap?
    /// Host slots taken by current holders, with the cap each came from. Any holder's release
    /// gives one back: host slots are interchangeable, and a holder that fell back to the
    /// in-process gate holds none, so the count can only run short of the holders, never over.
    private var hostSlots: [(cap: HydrangeaHostGitCap, slot: HydrangeaHostGitCap.Slot)] = []
    /// Where a slow or fallen-back host-cap wait is reported (at most one line per 10 s).
    private let hostCapNotices: GitHostCapWaitNotices

    init(
        limit: Int, hostCap: @escaping @Sendable () -> HydrangeaHostGitCap? = { nil },
        hostCapNotices: GitHostCapWaitNotices = .shared
    ) {
        precondition(limit > 0, "a spawn gate needs at least one slot")
        self.limit = limit
        self.available = limit
        self.hostCap = hostCap
        self.hostCapNotices = hostCapNotices
    }

    /// Host slots held through this gate right now (for tests and diagnostics).
    var hostSlotsHeld: Int {
        lock.lock()
        defer { lock.unlock() }
        return hostSlots.count
    }

    /// The in-process slot first (FIFO), then a host slot when a cap is installed. A host wait
    /// that is cancelled gives the in-process slot back; one that times out or finds the cap
    /// unusable proceeds on the in-process slot alone.
    func acquire() async throws {
        try await acquireLocal()
        guard let cap = hostCap() else { return }
        let started = DispatchTime.now().uptimeNanoseconds
        let slot: HydrangeaHostGitCap.Slot?
        do {
            slot = try await cap.acquire()
        } catch {
            releaseLocal()
            throw error
        }
        if let slot { recordHostSlot(cap, slot) }
        let waited = Int((DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000)
        hostCapNotices.note(
            waitedMilliseconds: waited, held: cap.heldCount, limit: cap.limit,
            fellBack: slot == nil)
    }

    func release() {
        if let held = takeHostSlot() { held.cap.release(held.slot) }
        releaseLocal()
    }

    private func recordHostSlot(_ cap: HydrangeaHostGitCap, _ slot: HydrangeaHostGitCap.Slot) {
        lock.lock()
        hostSlots.append((cap, slot))
        lock.unlock()
    }

    private func takeHostSlot() -> (cap: HydrangeaHostGitCap, slot: HydrangeaHostGitCap.Slot)? {
        lock.lock()
        defer { lock.unlock() }
        return hostSlots.popLast()
    }

    /// Holders right now (for tests and diagnostics).
    var inUse: Int {
        lock.lock()
        defer { lock.unlock() }
        return limit - available
    }

    var waiting: Int {
        lock.lock()
        defer { lock.unlock() }
        return waiters.count
    }

    /// Split out of `acquire()` because `NSLock` is unavailable from an async body.
    private func takeFastPath() -> (took: Bool, id: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        nextID += 1
        guard available > 0, waiters.isEmpty else { return (false, nextID) }
        available -= 1
        return (true, nextID)
    }

    private func acquireLocal() async throws {
        let (took, id) = takeFastPath()
        if took { return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                // Cancellation is flagged before its handler runs, and the handler takes this lock:
                // either we see the flag here, or the handler sees the waiter we append below.
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if available > 0, waiters.isEmpty {  // a release landed while we were suspending
                    available -= 1
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiters.append(Waiter(id: id, continuation: continuation))
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            let index = waiters.firstIndex { $0.id == id }
            let waiter = index.map { waiters.remove(at: $0) }
            lock.unlock()
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    private func releaseLocal() {
        lock.lock()
        if waiters.isEmpty {
            available = min(available + 1, limit)
            lock.unlock()
            return
        }
        let next = waiters.removeFirst()
        lock.unlock()
        next.continuation.resume()
    }

    /// Runs `body` holding a slot, releasing it however `body` leaves.
    func withSlot<T>(_ body: () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await body()
    }
}

/// The host git cap made observable: a wait of ``thresholdMilliseconds`` or more for a host slot,
/// or a fallback to the in-process gate (cap full past its bound, or unusable), is reported as
/// `git host cap: waited <n> ms (slots <held>/<limit>)` — with ` fallback=in-process` when no host
/// slot was taken — at most once per ``interval``; the waits in between are counted into the next
/// line as ` (+<k> more since the last line, max <m> ms)`. `held` is this process's host slots
/// after the wait. Silent until a sink is installed (`GitRunner.setHostCapNoticeSink`).
final class GitHostCapWaitNotices: @unchecked Sendable {
    typealias Sink = @Sendable (String) -> Void

    static let shared = GitHostCapWaitNotices()
    static let thresholdMilliseconds = 100
    static let interval: TimeInterval = 10

    private let lock = NSLock()
    private var sink: Sink?
    private var lastLineAt: Date?
    private var suppressed = 0
    private var suppressedMax = 0

    init(sink: Sink? = nil) {
        self.sink = sink
    }

    func setSink(_ sink: Sink?) {
        lock.lock()
        self.sink = sink
        lock.unlock()
    }

    /// The line to emit for one wait, or nil (fast, or inside the interval: then counted).
    func record(
        waitedMilliseconds: Int, held: Int, limit: Int, fellBack: Bool, now: Date = Date()
    ) -> String? {
        guard waitedMilliseconds >= Self.thresholdMilliseconds || fellBack else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if let lastLineAt, now.timeIntervalSince(lastLineAt) < Self.interval {
            suppressed += 1
            suppressedMax = max(suppressedMax, waitedMilliseconds)
            return nil
        }
        var line = "git host cap: waited \(waitedMilliseconds) ms (slots \(held)/\(limit))"
        if fellBack { line += " fallback=in-process" }
        if suppressed > 0 {
            line += " (+\(suppressed) more since the last line, max \(suppressedMax) ms)"
        }
        lastLineAt = now
        suppressed = 0
        suppressedMax = 0
        return line
    }

    /// Records one wait and hands its line, if any, to the sink.
    func note(waitedMilliseconds: Int, held: Int, limit: Int, fellBack: Bool) {
        guard let line = record(
            waitedMilliseconds: waitedMilliseconds, held: held, limit: limit, fellBack: fellBack)
        else { return }
        lock.lock()
        let sink = self.sink
        lock.unlock()
        sink?(line)
    }
}

extension GitRunner {
    /// Where `git host cap: waited …` lines go (``GitHostCapWaitNotices``); nil silences them. The
    /// app installs its `Logger` beside the cap opt-in.
    public static func setHostCapNoticeSink(_ sink: (@Sendable (String) -> Void)?) {
        GitHostCapWaitNotices.shared.setSink(sink)
    }
}
