import Foundation
import HydrangeaCore
@_spi(HostSafety) import HydrangeaHostSafety
#if DEBUG
import Synchronization
#endif

/// Result of one `git` invocation.
public struct GitCommandResult: Sendable {
    public let status: Int32
    public let stdout: String
    public let stderr: String
    public var ok: Bool { status == 0 }
}

/// Round 6i (X-(f), H3-D176): the result of ``GitRunner/runBytes(_:in:env:timeout:outputLimit:)``: standard output as the
/// bytes the program printed, never decoded; standard error decoded as in `GitCommandResult`.
public struct GitBytesResult: Sendable {
    public let status: Int32
    public let stdout: Data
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
    /// The command outlived its wall-clock bound (or its awaiting task was cancelled) and was
    /// killed — SIGTERM then SIGKILL across its whole process group. Without this bound a
    /// git that hangs (a blocking hook, a wedged credential helper, a stuck filter/fsmonitor
    /// process) parked its caller forever and the child survived until app quit.
    case timedOut(command: String, seconds: Double)
    case notAGitRepo(String)
    case baseResolutionFailed(ref: String, stderr: String)
    case dirtyTree(path: String)
    case worktreeExists(path: String)
}

/// Runs short-lived `git` (and `gh`) commands and collects their full output.
///
/// Git invocations here are quick and bounded, so — unlike `ProcessHost`, which
/// line-streams a long-lived agent — this collects stdout/stderr to EOF and returns
/// once. stdout and stderr are drained concurrently so a command that fills both
/// pipe buffers can't deadlock.
public struct GitRunner: Sendable {
    /// Whether this runner splices Nucleic's Managed Git credentials into the commands it runs.
    public enum CredentialPolicy: Sendable, Equatable {
        /// Every commit/signature/remote operation uses the Managed Git key — or, when the managed
        /// key is configured but unavailable, no key at all. Never the host's ambient signing key.
        /// The default, because every `GitRunner` invocation *is* a Nucleic-originated operation.
        case managed
        /// Run with whatever the user's environment and gitconfig provide. Only for a command that
        /// is genuinely acting on the user's behalf rather than Nucleic's.
        case inherit
    }

    public var executable: String
    /// See ``CredentialPolicy``. Defaults to `.managed` so a new call site is correct by default.
    public var credentialPolicy: CredentialPolicy = .managed
    /// How every stdio pipe this runner hands a child is created. Always ``PipeFactory/system``
    /// outside tests; the seam exists so a test can prove that a failed `pipe(2)` fails the call
    /// before anything is launched, which the real descriptor-exhaustion path can't do safely.
    var pipeFactory: PipeFactory = .system

    /// The dedicated serial queue every fork/exec runs on. Two jobs in one:
    /// (1) `process.run()` blocks in `posix_spawn` for real milliseconds. Executed inline it ran on
    ///     the *calling* Swift cooperative-pool thread, and a reconcile/diff storm of concurrent git
    ///     invocations parked enough of the fixed-width pool to stall every async subsystem in the
    ///     app (the 2026-07-28 hang reports). Callers now suspend on a continuation while the queue
    ///     does the blocking work; no cooperative thread ever waits on a spawn.
    /// (2) Being serial, it *is* the process-wide serialization of the pipe-create → fork/exec
    ///     window — the fd-inheritance race documented at `run(_:in:env:)` — which an `NSLock`
    ///     previously provided (by blocking whoever contended on it). It is the Hydrangea SDK's queue,
    ///     shared rather than duplicated: the SDK runs its own git runner in this process, and two
    ///     queues would serialize each runner only against itself.
    static let spawnQueue = HydrangeaCore.GitRunner.spawnQueue

    public init(executable: String = "git", credentialPolicy: CredentialPolicy = .managed) {
        self.executable = executable
        self.credentialPolicy = credentialPolicy
    }

    /// Resolve the Managed Git credentials this invocation needs, returning the argv/env to actually
    /// run with and the cleanup that shreds the temp key. A no-op under `.inherit`, for read-only
    /// git, and when the call site already provisioned explicitly — see ``GitCredentialPolicy``.
    ///
    /// Also a no-op when `executable` isn't git. This runner drives `gh` too (`openPullRequest`),
    /// and the splice emits *git* global options: no `gh` subcommand shares a name with a classified
    /// git verb today, but `gh -c gpg.format=ssh …` would be a hard failure if one ever did. `gh`'s
    /// own credential needs are handled explicitly at that call site.
    /// `resolve` is injectable so a test can tell "the gate refused" from "the resolver had nothing
    /// to add" — with no Managed Git key configured the real resolver returns its input either way,
    /// which would make a gate test pass vacuously.
    func withCredentials(
        _ args: [String], _ env: [String: String],
        resolve: (([String], [String: String]) -> (
            args: [String], env: [String: String], cleanup: @Sendable () -> Void
        )) = GitCredentialPolicy.resolve
    ) -> (args: [String], env: [String: String], cleanup: @Sendable () -> Void) {
        guard credentialPolicy == .managed,
              (executable as NSString).lastPathComponent == "git"
        else { return (args, env, {}) }
        return resolve(args, env)
    }

    /// Prepares one spawn under the host-git rule (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, section 3.1), in
    /// place of `run`'s, `runRedirected`'s and `runStreamingInput`'s environment preludes: the command to spawn, what the
    /// runner checks after the process exits (section 3.5.4), and the credential cleanup. Throws (a `HostGitRefusal` when
    /// the rule refuses) before anything is spawned.
    private func prepareSpawn(_ args: [String], _ env: [String: String], cwd: String) async throws
        -> (
            command: HostGitPreparedCommand, after: HostGitAfterCall, cleanup: @Sendable () -> Void,
            target: HostGitNoLocationTarget, unprofiledRead: HostGitUnprofiledRead?,
            confinement: HostGitConfinementSpawnInfo?
        )
    {
        // Step 1: the Managed Git splice decides from the caller's own, unhardened argv and environment (H3-D2).
        let (spliced, callerEnvironment, credentialCleanup) = withCredentials(args, env)
        let inherited = ProcessInfo.processInfo.environment

        // Step 2: anything that is not git or gh is passed through exactly as before H3 (H3-D58).
        let kind = HostGitExecutableKind.of(resolvedPath: executable)
        guard kind != .passThrough else {
            do {
                let command = try passThroughCommand(spliced, callerEnvironment, inherited: inherited)
                return (command, .nothing, credentialCleanup, .none, nil, nil)
            } catch {
                credentialCleanup()
                throw error
            }
        }

        // Steps 2 to 7 for git and gh. Every refusal throws before anything is spawned; a held repository lock is released
        // by `prepareHardened` itself on any throw after it was taken.
        let hardened: HostGitHardenedSpawn
        do {
            hardened = try await prepareHardened(
                spliced, callerEnvironment, cwd: cwd, kind: kind, inherited: inherited)
        } catch {
            credentialCleanup()
            throw error
        }
        // One cleanup for every exit: the credential shred, the journal entry of a config-writing call (already cleared by
        // the after-steps when they ran), and the repository lock that call holds. It runs at most once.
        let held = hardened.held
        let journal: (commonDirectory: String, dataRoot: URL)? = hardened.after.journaled
            ? hardened.after.location.map { (commonDirectory: $0.commonDirectory, dataRoot: hardened.dataRoot) } : nil
        // Round SB1: the scratch area a confined call leased goes back with the rest of the call's cleanup, on every path
        // (the after-steps, the spawn path's `defer`: success, throw, time-out, cancellation). nil with the switch off.
        let confinedArea = hardened.confinement?.area
        let once = HostGitOnce {
            credentialCleanup()
            if let journal {
                HostGitReplayJournal.clear(commonDirectory: journal.commonDirectory, dataRoot: journal.dataRoot)
            }
            held?.release()
            confinedArea?.release()
        }
        return (
            hardened.command, hardened.after, { once.run() }, hardened.target, hardened.unprofiledRead,
            hardened.confinement)
    }

    // MARK: - Host git rule: private helpers of `prepareSpawn` and the after-call check (parts D and R2)

    /// Today's prelude for a pass-through executable (3.1 step 2): the program resolved as today, today's environment.
    private func passThroughCommand(
        _ args: [String], _ callerEnvironment: [String: String], inherited: [String: String]
    ) throws -> HostGitPreparedCommand {
        let searchPath = LoginShellPATH.augment(inherited.merging(callerEnvironment) { _, new in new })["PATH"]
        guard let target = resolvedSpawnTarget(executable: executable, args: args, path: searchPath) else {
            throw GitError.spawnFailed("\(executable): not found on PATH")
        }
        var environment = inherited
        // Non-interactive, deterministic: never block on a credential/auth prompt, never contend on the index lock.
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        for (key, value) in callerEnvironment { environment[key] = value }
        return HostGitPreparedCommand(
            executablePath: target.executableURL.path, arguments: target.arguments, environment: environment)
    }

    /// Steps 2 to 7 of section 3.1 for git and gh.
    private func prepareHardened(
        _ args: [String], _ callerEnvironment: [String: String], cwd: String, kind: HostGitExecutableKind,
        inherited: [String: String]
    ) async throws -> HostGitHardenedSpawn {
        let trust = HostGitTrust.current
        let isGit = kind == .git
        let dataRoot = NucleicPaths.dataRoot

        // Step 2: the absolute executable and its version (3.4).
        let resolved = try await resolveHostExecutable(
            kind: kind, callerEnvironment: callerEnvironment, inherited: inherited, trust: trust)
        let probeGit: HostGitExecutable?
        if isGit {
            probeGit = resolved
        } else {
            probeGit = await probeExecutable(callerEnvironment: callerEnvironment, inherited: inherited, trust: trust)
        }
        let probe = Self.makeProbe(git: probeGit, trust: trust)
        // Round 6d (review 10): the verb as the rule reads it (a leading `-` by bytes), so the gates and `prepare` agree.
        let verb = HostGitArgs.verbIndex(args).map { args[$0] } ?? ""
        let logVerb = HostGitArgs.logVerb(verb)
        let verbClass = HostGitHardening.verbClass(of: args)

        // Step 3: the location (3.5). A read-class call with no repository inside an agent-writable root gets git's own
        // answer without a spawn (3.5.1 step 7, H3-D37); every other refusal throws.
        func refuse(_ refusal: HostGitLocationRefusal) throws -> Never {
            HostGitRunnerLog.refused(hash: "-", verb: logVerb, code: HostGitRunnerLog.code(refusal))
            if refusal == .noRepository && isGit && verbClass == .read {
                throw HostGitImmediateResult(result: GitCommandResult(
                    status: 128, stdout: "",
                    stderr: "fatal: not a git repository (or any of the parent directories): .git\n"))
            }
            HostGitRunnerLog.postLocationNotice(refusal, commonDirectory: nil, workTree: cwd, verb: logVerb)
            // H3-D188: no repository is known here, so the route key of the work tree stands in the hash slot.
            throw HostGitRefusal.location(refusal, repositoryHash: HostGitRefusal.routeKey(forWorkTree: cwd))
        }
        let location: HostGitLocation?
        switch HostGitLocationResolver.resolve(cwd: cwd, args: args, callerEnvironment: callerEnvironment, trust: trust) {
        case .success(let found):
            location = found
        case .failure(let refusal):
            try refuse(refusal)
        }
        // The identity baseline of 3.5.4 (review 2, M1), taken right after `resolve`, with no suspension point between the
        // two: what the after-call check (and the check just before the spawn) compares with is the state `resolve`
        // accepted, never a state reached during the awaits below. Inert queries take none (3.3): they run nothing config
        // alone can name, and have no after-call check.
        let profileKind = HostGitHardening.profileKind(of: args, hasLocation: location != nil)
        let earlyIdentity: HostGitLocationIdentity? = profileKind == .appOwned
            ? location.flatMap { HostGitLocationResolver.identity(of: $0, forCall: args) } : nil

        // A call with no location whose working directory, or the directory it creates, lies inside an agent-writable root
        // (review 2, M3; delta review 5, MF1 and N6): only `clone` and `init` are spawned there, `init` only in the app's
        // own form, only where `<cwd>/.git` does not exist, and with an explicit `GIT_DIR`; `clone` only into a destination
        // that does not exist below a real parent directory. Any other verb gets the answer for "no repository".
        var initGitDirectory: String?
        var noLocationTarget: HostGitNoLocationTarget = .none
        if location == nil {
            switch HostGitNoLocationRule.check(args, cwd: cwd, callerEnvironment: callerEnvironment, trust: trust) {
            case .outsideRoots:
                break
            case .clone(let parent, let name):
                // Round 6d (delta review 7, F2): the identity of every folder from `/` to the parent, walked by
                // descriptor without following a link, compared again right before the spawn and after the call.
                // Round 6e: the walk that checks is the walk that opens. Its last descriptor, the parent's, is held; the
                // destination is made inside it once the call has passed every gate (below), and git clones into
                // that folder as `.` with its working directory at the descriptor.
                guard let walked = HostGitFolderWalk.held(parent) else { try refuse(.pointerMismatch) }
                noLocationTarget = .clone(
                    parent: parent, name: name, chain: walked.chain, held: walked.directory, destination: nil, stage: nil)
            case .initialise(let folder):
                // Round 6e: the folder is held from this walk on; git starts in it by descriptor, with the relative
                // `GIT_DIR=.git` (on Windows, which holds nothing, the absolute one as before).
                guard let walked = HostGitFolderWalk.held(folder) else { try refuse(.pointerMismatch) }
                initGitDirectory = walked.directory == nil ? HostGitArgs.join(folder, ".git") : ".git"
                noLocationTarget = .initialise(folder: folder, chain: walked.chain, held: walked.directory, stage: nil)
            case .refused(let refusal):
                try refuse(refusal)
            case .unsupportedInit:
                HostGitRunnerLog.refused(hash: "-", verb: logVerb, code: "profile-verb")
                throw HostGitRefusal.verbRefusedInProfile(argument: "init")
            case .unsupportedClone:
                HostGitRunnerLog.refused(hash: "-", verb: logVerb, code: "profile-verb")
                throw HostGitRefusal.verbRefusedInProfile(argument: "clone")
            }
            // Round 6d (delta review 7, F4): the quarantine is consulted for the would-be repository before git runs (an
            // `init` or `clone` reported earlier in this run quarantined `<folder>/.git` or `<destination>/.git`).
            if let gitDirectory = noLocationTarget.gitDirectory {
                let wouldBeHash = HostGitNotices.repositoryHash(commonDirectory: gitDirectory)
                if HostGitQuarantine.contains(
                    repositoryHash: HostGitProfile.repositoryKey(commonDirectory: gitDirectory), commonDirectory: gitDirectory)
                {
                    HostGitRunnerLog.refused(hash: wouldBeHash, verb: logVerb, code: "quarantined")
                    throw HostGitRefusal.quarantined(repositoryHash: wouldBeHash)
                }
            }
        }

        // Quarantine (3.10, H3-D118): keyed by the 16-digit key, refused and logged with the 8-digit hash.
        var hash = "-"
        var key = ""
        if let location {
            hash = HostGitNotices.repositoryHash(commonDirectory: location.commonDirectory)
            key = HostGitProfile.repositoryKey(commonDirectory: location.commonDirectory)
            // Also by C's device and inode (delta review 2, D7): the baseline when one was taken, and C as it is now, so a
            // new spelling of a quarantined repository (`.GIT` on a volume that ignores case) is still refused.
            if HostGitQuarantine.contains(repositoryHash: key, commonIdentity: earlyIdentity?.common)
                || HostGitQuarantine.contains(repositoryHash: key, commonDirectory: location.commonDirectory)
            {
                HostGitRunnerLog.refused(hash: hash, verb: logVerb, code: "quarantined")
                throw HostGitRefusal.quarantined(repositoryHash: hash)
            }
            if profileKind == .appOwned, earlyIdentity == nil {
                HostGitRunnerLog.refused(hash: hash, verb: logVerb, code: HostGitRunnerLog.code(.pointerMismatch))
                HostGitRunnerLog.postLocationNotice(
                    .pointerMismatch, commonDirectory: location.commonDirectory, workTree: location.workTree, verb: logVerb)
                throw HostGitRefusal.location(.pointerMismatch, repositoryHash: hash)
            }
        }
        // Round 6f (RB-11), round 6g (H3-D133 revised: no include look): a read without the profile inside a root (an
        // inert located call) runs with `unprofiledReadTimeout`; a kill at that bound, when it was the binding bound, is
        // `readTimedOut` (M38).
        var unprofiledRead: HostGitUnprofiledRead?
        if profileKind == .inertQuery, let location,
           HostGitLocationResolver.appliesInsideRootChecks(to: location, trust: trust)
        {
            unprofiledRead = HostGitUnprofiledRead(location: location, repositoryHash: hash, verb: logVerb)
        }

        // Step 4: where the call runs (3.3), and the user programs of 3.6.5 (e7: the exemption from the snapshot).
        // Round 6d (item 6d): the two inputs of the pins and of the signing answer, computed by one function that
        // `signingDecision(commitArguments:in:env:)` runs as well.
        let (userPrograms, keepsRepositoryPrograms) = await Self.userProgramsAndExemption(
            location: location, trust: trust, probe: probe)
        // Row d3 needs git-lfs only when the user or the repository defines the LFS filter; searched in this task, so a
        // test's task-local search path reaches it.
        let gitLFSPath = userPrograms.lfsFilter.isEmpty && !userPrograms.repositoryDefinesLFS
            ? nil : HostGitLFS.executable(trust: trust)

        var arguments = args
        var globalPath = HostGitArgs.join(HostGitArgs.join(dataRoot.path, "host-git"), "global")
        var identity: HostGitLocationIdentity?
        var readLocation: HostGitReadLocation?
        var before: [HostGitKeyValue] = []
        var beforeBytes: Data?
        var fixUpPath: String?
        var removedName: String?
        var held: HostGitHeldRepositoryLock?
        var journaled = false

        switch profileKind {
        case .inertQuery:
            break
        case .noLocation:
            do {
                globalPath = try await HostGitReadRepository.noLocationGlobal(
                    userPrograms: userPrograms, trust: trust, dataRoot: dataRoot, probe: probe)
            } catch {
                // No fallback to the user's own files (H3-D56); R1 has written LOG13.
                let failure = (error as? HostGitProfileFailure) ?? .buildFailed
                HostGitRunnerLog.post(
                    .profileUnavailable, location: nil, workTree: nil, verb: logVerb, detail: failure.detailCode)
                throw HostGitRefusal.profileUnavailable(failure, repositoryHash: "-")
            }
        case .appOwned:
            guard let location else { throw HostGitRefusal.profileUnavailable(.buildFailed, repositoryHash: hash) }
            // Taken right after `resolve` (above); nil was refused there.
            guard let taken = earlyIdentity else {
                throw HostGitRefusal.location(.pointerMismatch, repositoryHash: hash)
            }
            identity = taken

            // The verbs and flags the profile cannot run faithfully (3.12.4); the matched entry, never a caller's byte.
            if isGit, let refused = HostGitProfile.refusedArgument(in: args) {
                HostGitRunnerLog.refused(hash: hash, verb: logVerb, code: "profile-verb")
                if HostGitProfile.shallowWritingFlags.contains(refused) {
                    throw HostGitRefusal.shallowWriteInProfile(flag: refused)
                }
                throw HostGitRefusal.verbRefusedInProfile(argument: refused)
            }

            // A pending replay is completed under the repository's lock before the profile is refreshed (3.12.4, H3-D105).
            // Both halves of the lock (round 4a): the in-process lock, then `P/.lock`, so a call of another app process
            // still in flight (its journal entry is in the same folder) is waited for, not replayed under it.
            if HostGitReplayJournal.pending(commonDirectory: location.commonDirectory, dataRoot: dataRoot) != nil {
                let replay: String?
                do {
                    replay = try await HostGitRepositoryLock.completePendingReplay(
                        location: location, identity: taken, dataRoot: dataRoot, probe: probe)
                } catch {
                    // Round 6e (review A1, S3-6): the lock's own failure, as it is: `repositoryBusy` (M26) when `P/.lock`
                    // was not taken by its deadline (the lock wrote `hostgit.profile.busy`), `buildFailed` when it cannot
                    // be used (a link, not a regular file). Round 6d reported every failure as M26.
                    let failure = Self.lockFailure(error)
                    HostGitRunnerLog.post(
                        .profileUnavailable, location: location, workTree: nil, verb: logVerb, detail: failure.detailCode)
                    throw HostGitRefusal.profileUnavailable(failure, repositoryHash: hash)
                }
                if let replay {
                    HostGitRunnerLog.after(
                        hash: hash, verb: logVerb, replayed: 0, replay: replay, fixed: 0, links: "ok", head: "ok")
                }
            }

            // `S` (3.12.2); never the plain location when it cannot be built (H3-D56). R1 logs LOG13 itself.
            switch await HostGitReadRepository.readLocation(
                for: location, userPrograms: userPrograms, trust: trust,
                keepsRepositoryPrograms: keepsRepositoryPrograms, dataRoot: dataRoot, probe: probe)
            {
            case .failure(let failure):
                // Round 6d (T6): an unknown extension is told by name (`profileFailureRefusal`).
                throw await Self.profileFailureRefusal(failure, location: location, logVerb: logVerb, hash: hash)
            case .success(let built):
                readLocation = built
            }
            guard let profile = readLocation else { throw HostGitRefusal.profileUnavailable(.buildFailed, repositoryHash: hash) }
            // Copies an older build (or a crash) left in `S` (delta review 5, N14); nothing of this build makes them.
            Self.removeStaleReplayCopies(profile)

            if isGit {
                // M11b, or M27: a staging verb when the repository's own excludes or attributes file lies in another root,
                // or the user's own one (or git's default file) inside one. Round 6d (T4): the profile's own cause is
                // thrown and posted (`excludes-outside` or `users-excludes-inside`), no longer always the first.
                if let failure = profile.stagingUnavailable, HostGitHardening.isStagingCall(args) {
                    HostGitRunnerLog.refused(hash: hash, verb: logVerb, code: failure.detailCode)
                    HostGitRunnerLog.post(
                        .excludesOutside, location: location, workTree: nil, verb: logVerb, detail: failure.detailCode)
                    throw HostGitRefusal.profileUnavailable(failure, repositoryHash: hash)
                }
                // M16 (round 6d, delta review 8 F1): an autostash git would apply by itself. `MERGE_AUTOSTASH` (a loose
                // file in the call's git directory or an entry of `packed-refs`, both read as a ref), `rebase-merge/autostash`
                // or `rebase-apply/autostash` is applied by `merge`, `pull`, every porcelain `commit` and, through a child
                // `git commit` or the end of a rebase, by `cherry-pick`, `revert`, `rebase` and `am` (`isAutostashGated`).
                // Read by descriptor of the git directory (opened with the baseline's identity, no link followed). Round 6e
                // (review A1, S3-2): what the look could not read is refused with the location refusal that describes it,
                // not with M16; M16 names the folder of the worktree to act in (review B, B5).
                if HostGitArgs.isAutostashGated(args), let found = HostGitAutostash.find(location: location, identity: taken) {
                    HostGitRunnerLog.refused(hash: hash, verb: logVerb, code: "autostash-" + found.code)
                    switch found {
                    case .autostash:
                        // The folder the texts name (bounded and escaped there): the work tree where `git merge --quit`
                        // must run, the git directory for a repository without one.
                        let folder = location.workTree ?? location.gitDirectory
                        HostGitRunnerLog.post(
                            .autostashPresent, location: location, workTree: folder, verb: logVerb, detail: nil)
                        throw HostGitRefusal.autostashPresent(verb: verb, repositoryHash: hash, folder: folder)
                    case .location(let found, _):
                        // Round 6f (review RA, S3-2): outside every root a link or a kind there is the user's, not an
                        // agent's plant; the look could not read the state it needs: `unreadableState` (M37).
                        let refusal = HostGitLocationResolver.appliesInsideRootChecks(to: location, trust: trust)
                            ? found : .unreadableState
                        HostGitRunnerLog.postLocationNotice(
                            refusal, commonDirectory: location.commonDirectory, workTree: location.workTree, verb: logVerb)
                        throw HostGitRefusal.location(refusal, repositoryHash: hash)
                    }
                }
                // M13: a work-tree write in a partial clone whose fetch could not match plain git's.
                if profile.isPartialClone, !profile.partialCloneFetchMatchesPlainGit,
                   HostGitArgs.writesWorkTreeFromObjects(args)
                {
                    HostGitRunnerLog.refused(hash: hash, verb: logVerb, code: "partial-clone")
                    HostGitRunnerLog.post(.partialClone, location: location, workTree: nil, verb: logVerb, detail: nil)
                    throw HostGitRefusal.partialCloneWrite(repositoryHash: hash)
                }
                // M14: `stash push` with a gitlink in the index (owner question i, answered a). It runs only on the app's
                // checked copy of the index (review 5, M2): the gate reads the file git reads, which only the app writes
                // (delta review 8 F11: a `stash apply` git starts by itself, the autostash, writes past this read; the
                // autostash gate above refuses those calls).
                if HostGitArgs.isStashPush(args) {
                    switch Self.stashIndexGate(
                        callerEnvironment: callerEnvironment, trust: trust, dataRoot: dataRoot, profile: profile)
                    {
                    case .allowed:
                        break
                    case .notTheCheckedCopy:
                        HostGitRunnerLog.refused(hash: hash, verb: logVerb, code: "stash-index")
                        throw HostGitRefusal.verbRefusedInProfile(argument: "stash push")
                    case .mayHoldGitlink:
                        HostGitRunnerLog.refused(hash: hash, verb: logVerb, code: "stash-gitlink")
                        HostGitRunnerLog.post(.stashGitlink, location: location, workTree: nil, verb: logVerb, detail: nil)
                        throw HostGitRefusal.stashWithGitlink(repositoryHash: hash)
                    }
                }
                // The merge gate: every `merge` or `pull` that is not `--ff-only` makes git run `stash create` first, which
                // starts `git status` inside every populated submodule the index has an entry for, under that submodule's
                // own config. No flag or pin stops it, so the call runs only on the app's checked copy of the index, as a
                // `stash push` does (review 1, MF6), and is refused when that copy holds a gitlink. (Delta review 8 F11:
                // the gate reads the copy git reads at its start; an autostash git applies itself writes after it, which
                // is why the autostash gate above runs first.)
                if HostGitArgs.startsStatusInSubmodules(args) {
                    let code: String
                    switch Self.submoduleIndexGate(
                        callerEnvironment: callerEnvironment, trust: trust, dataRoot: dataRoot, profile: profile)
                    {
                    case .allowed: code = ""
                    case .notTheCheckedCopy:
                        HostGitRunnerLog.refused(hash: hash, verb: logVerb, code: "merge-index")
                        throw HostGitRefusal.verbRefusedInProfile(argument: verb)
                    case .unreadable: code = "merge-index"
                    case .holdsGitlink: code = "merge-gitlink"
                    }
                    if !code.isEmpty {
                        // M14b (round 5a; R6-5: its text also covers a copy that could not be read, detail `merge-index`).
                        HostGitRunnerLog.refused(hash: hash, verb: logVerb, code: code)
                        HostGitRunnerLog.post(
                            .mergeGitlink, location: location, workTree: nil, verb: logVerb,
                            detail: code == "merge-index" ? code : nil)
                        throw HostGitRefusal.mergeWithGitlink(repositoryHash: hash)
                    }
                }
                // Chain 23: the pre-check decides, then `--allow-empty` after the verb (3.12.4, H3-D89).
                if verb == "commit" {
                    arguments = try await commitAfterPrecheck(
                        args, cwd: cwd, callerEnvironment: callerEnvironment, hash: hash, logVerb: logVerb)
                }
                // `worktree remove --force <path>`: the listed admin directory name, taken while it exists (H3-D104).
                if let path = HostGitArgs.worktreeRemovePath(args, cwd: cwd),
                   case .success(let removed) = HostGitLocationResolver.checkWorkTree(path, trust: trust),
                   removed.commonDirectory == location.commonDirectory,
                   let removedIdentity = HostGitLocationResolver.identity(of: removed)
                {
                    removedName = try? HostGitProfile.listedAdminDirectoryName(
                        location: removed, identity: removedIdentity)
                }
                fixUpPath = HostGitArgs.worktreeFixUpPath(args, cwd: cwd)
            }

            // Round 6e (review A2, A2-4): the one walk of `<C>/lfs` for this call, only inside a root, only when an LFS filter
            // reaches git and the verb can start one.
            if isGit, let refusal = HostGitLocationResolver.lfsStorageRefusal(
                for: location, arguments: args,
                filterReachesGit: HostGitLFS.filterReachesGit(userPrograms: userPrograms, gitLFSPath: gitLFSPath), trust: trust)
            {
                HostGitRunnerLog.refused(hash: hash, verb: logVerb, code: HostGitRunnerLog.code(refusal))
                HostGitRunnerLog.postLocationNotice(
                    refusal, commonDirectory: location.commonDirectory, workTree: location.workTree, verb: logVerb)
                throw HostGitRefusal.location(refusal, repositoryHash: hash)
            }

            // Config-writing calls hold the repository's lock from the before-listing to the installed replay, taken only
            // now that `readLocation` has returned (3.12.2, H3-D105); every other profiled call takes no lock.
            let configWriting = isGit && HostGitArgs.isConfigWriting(args)
            if configWriting {
                // The in-process lock, then `P/.lock` (round 4a): another app process cannot render `S/config` again
                // between the before-listing and the replay. Not taken within the bound: M11, nothing spawned.
                // Round 6d (T5): that is another Nucleic process working in the repository, M26 (`repositoryBusy`).
                // Round 6e (review A1, S3-6): a `P/.lock` that cannot be used (a link, not a regular file) is
                // `buildFailed`, not M26.
                // Round 6f: the in-process wait is bounded by the same one deadline (`HostGitHeldRepositoryLock.acquire`).
                #if DEBUG
                await HostGitTestHooks.beforeRepositoryLock?(key)
                #endif
                switch await HostGitHeldRepositoryLock.acquire(key: key, dataRoot: dataRoot) {
                case .success(let heldLock):
                    held = heldLock
                case .failure(let failure):
                    HostGitRunnerLog.post(
                        .profileUnavailable, location: location, workTree: nil, verb: logVerb, detail: failure.detailCode)
                    throw HostGitRefusal.profileUnavailable(failure, repositoryHash: hash)
                }
            }
            // `S/config`'s bytes, kept for the after-step: it lists only when they changed (no git process here).
            beforeBytes = Self.readProfileConfigBytes(profile)
            do {
                // A config-writing call's journal needs the parsed listing before the spawn (H3-D105). Any other call is
                // never replayed (review 5, S3), so it needs no listing.
                if configWriting {
                    before = try await Self.listProfileConfig(profile, probe: probe)
                }
                if configWriting {
                    try HostGitReplayJournal.record(
                        before, verb: verb, arguments: HostGitArgs.afterVerb(args),
                        commonDirectory: location.commonDirectory, profileDirectory: profile.commonDirectory,
                        dataRoot: dataRoot)
                    journaled = true
                }
            } catch {
                held?.release()
                HostGitRunnerLog.post(
                    .profileUnavailable, location: location, workTree: nil, verb: logVerb,
                    detail: HostGitProfileFailure.buildFailed.detailCode)
                throw HostGitRefusal.profileUnavailable(.buildFailed, repositoryHash: hash)
            }
        }

        // Round 6e (review A2, A2-6): an `init` or `clone` the no-location rule governs (its repository lies inside an
        // agent-writable root) makes a repository in the files format whatever the user's `init.defaultRefFormat` says
        // (`GIT_DEFAULT_REF_FORMAT` is never in the built environment): a reftable one would be refused right after (M15),
        // the app's own managed clones included. Inserted right after the verb, before `prepare` adds its verb flags, and
        // only where the host git knows the option (2.44 and later; a version that could not be read gets none: an older
        // git would refuse the option, and before 2.45 git cannot make a reftable repository at all). A caller's own
        // `--ref-format` other than `files`, and `--no-ref-format`, are refused by `prepare` (the undoing options).
        let setsUpInsideRoot: Bool
        if case .none = noLocationTarget { setsUpInsideRoot = false } else { setsUpInsideRoot = true }
        if isGit, setsUpInsideRoot, let version = resolved.version,
           version >= HostGitHardening.refFormatOptionIntroduced, let verbAt = HostGitArgs.verbIndex(arguments)
        {
            arguments.insert(HostGitHardening.filesRefFormatFlag, at: verbAt + 1)
        }

        // Steps 6 and 7: the argv and the environment (part C's rule).
        let request = HostGitSpawnRequest(
            executable: resolved, isGit: isGit, arguments: arguments, callerEnvironment: callerEnvironment,
            inheritedEnvironment: inherited, cwd: cwd, location: location, profileKind: profileKind,
            readLocation: readLocation, noLocationGlobalConfigPath: globalPath, userPrograms: userPrograms,
            gitLFSPath: gitLFSPath, policy: HostGitSpawnPolicy.effective, trust: trust, extraPins: [],
            keepsRepositoryPrograms: keepsRepositoryPrograms,
            originLFSEndpoints: isGit && profileKind == .appOwned
                ? Self.originLFSEndpoints(
                    location: location, args: args, keepsRepositoryPrograms: keepsRepositoryPrograms, trust: trust)
                : nil,
            originPromisor: isGit && profileKind == .appOwned
                ? Self.originPromisor(
                    location: location, readLocation: readLocation, keepsRepositoryPrograms: keepsRepositoryPrograms,
                    trust: trust)
                : nil,
            originLazyFetchOff: isGit && profileKind == .appOwned
                && Self.originLazyFetchOff(
                    location: location, keepsRepositoryPrograms: keepsRepositoryPrograms, trust: trust))
        let command: HostGitPreparedCommand
        switch HostGitHardening.prepare(request) {
        case .failure(let refusal):
            if journaled, let location {
                HostGitReplayJournal.clear(commonDirectory: location.commonDirectory, dataRoot: dataRoot)
            }
            held?.release()
            if case .profileUnavailable(let failure, _) = refusal {
                HostGitRunnerLog.post(
                    .profileUnavailable, location: location, workTree: nil, verb: logVerb, detail: failure.detailCode)
            }
            throw refusal
        case .success(let prepared):
            // Round 6d (H1-2, T9): the commit is made unsigned (it would fail otherwise: round 6e, S1-1), or signed with
            // the user's own key where the repository names another: told once per repository and detail
            // (`signingSkipped`). Only for the verbs that make a commit; the decision is `prepare`'s own
            // (`HostGitHardening.signingPlan`, with git's default programs looked up on the same filtered PATH), so it is
            // what git does.
            if isGit, let location, profileKind == .appOwned, HostGitArgs.makesCommits(args),
               let detail = HostGitHardening.signingPlan(
                   arguments: arguments, callerEnvironment: callerEnvironment, userPrograms: userPrograms,
                   keepsRepositoryPrograms: keepsRepositoryPrograms,
                   defaultPrograms: keepsRepositoryPrograms
                       ? .notLookedUp : .located(inheritedEnvironment: inherited, trust: trust)).noticeDetail
            {
                HostGitRunnerLog.post(.signingSkipped, location: location, workTree: nil, verb: logVerb, detail: detail)
            }
            // Round 6f (review RA, S2-4; H3-D128, M36): the user's own global config includes a file only for some
            // repositories by the repository's state (`includeIf "hasconfig:…"` or `"onbranch:…"`), which agents decide
            // in a repository inside a root. Told once per repository (the notice's own de-duplication).
            if isGit, let location, profileKind == .appOwned, HostGitArgs.makesCommits(args), !keepsRepositoryPrograms,
               userPrograms.repositoryStateIncludes
            {
                HostGitRunnerLog.post(
                    .signingSkipped, location: location, workTree: nil, verb: logVerb,
                    detail: Self.conditionalIncludeDetail)
            }
            #if !os(Windows)
            // Round 6f (review RA, S1-1 and S2-1; H3-D124): the staging folder of a set-up inside a root. Its refusals:
            // inside an agent-writable root, `.dataRootExposed` (LOG2 `code=data-root`); not usable, `.buildFailed`
            // (LOG2 `code=staging`). Both before git runs.
            func stagingRoot() throws -> HostGitHeldDirectory {
                let failure: HostGitProfileFailure
                do {
                    return try HostGitSetupStaging.root(trust: trust)
                } catch HostGitSetupStaging.Failure.insideRoot {
                    failure = .dataRootExposed
                } catch {
                    failure = .buildFailed
                }
                HostGitRunnerLog.refused(
                    hash: "-", verb: logVerb, code: failure == .dataRootExposed ? failure.detailCode : "staging")
                HostGitRunnerLog.post(
                    .profileUnavailable, location: nil, workTree: nil, verb: logVerb, detail: failure.detailCode)
                throw HostGitRefusal.profileUnavailable(failure, repositoryHash: "-")
            }
            func makeCall(in root: HostGitHeldDirectory) throws -> HostGitStage {
                let callName = HostGitSetupStaging.callName()
                do {
                    let call = try root.makeChild(named: callName, mode: 0o777)
                    return HostGitStage(root: root, call: call, name: callName)
                } catch {
                    HostGitRunnerLog.refused(hash: "-", verb: logVerb, code: "staging")
                    HostGitRunnerLog.post(
                        .profileUnavailable, location: nil, workTree: nil, verb: logVerb,
                        detail: HostGitProfileFailure.buildFailed.detailCode)
                    throw HostGitRefusal.profileUnavailable(.buildFailed, repositoryHash: "-")
                }
            }
            if case .clone(let parent, let name, let chain, let parentHeld?, nil, nil) = noLocationTarget {
                // Round 6e: a `clone` inside an agent-writable root. Every gate has now seen the caller's absolute
                // destination. git is told `.` with its working directory at a held descriptor (measured: git clones
                // into an existing EMPTY folder given as `.`, and refuses a non-empty one). The bare-name form was not
                // taken, because git follows a link planted at the name. The operand is found by the same parse the rule
                // used, in the prepared argument list (pins, `--end-of-options` and inserted options included), and must
                // be byte-equal to the caller's.
                // Round 6f (review RA, S1-1; H3-D124): that folder is the app's own call folder in the staging folder,
                // outside every root, so nothing git writes during the call lies where an agent can reach it; the
                // finished clone is moved to `<parent>/<name>` afterwards (`finishNoLocationAfterCall`). Refused before git
                // runs: a staging folder on another device than the held parent (no rename across devices: M39, LOG2
                // `code=across-volumes`), and a local source given relatively (git would read it against the staging
                // folder; the app's callers pass a URL or an absolute path).
                let parsed = CloneArguments(HostGitArgs.afterVerb(args))
                guard let operand = parsed.destination,
                      let rewritten = CloneArguments.replacingDestination(
                          in: prepared.arguments, expected: operand, with: ".")
                else { try refuse(.pointerMismatch) }
                guard let source = parsed.source, !CloneArguments.isRelativeLocalPath(source) else {
                    try refuse(.pointerMismatch)
                }
                let root = try stagingRoot()
                guard HostGitSetupStaging.sameDevice(root, parentHeld) else {
                    HostGitRunnerLog.refused(hash: "-", verb: logVerb, code: "across-volumes")
                    throw HostGitRefusal.cloneAcrossVolumes
                }
                // Round 6g (review RA, RA6f-1; H3-D124 revised): the destination's name is RESERVED before git runs: an
                // empty folder made exclusively (`mkdirat`) in the held parent, so a second set-up that picks the same
                // name sees it taken (its rule's `lstat`, or this `EEXIST`) and is refused before its git runs, with no
                // record and no quarantine, as `checkBeforeSpawn`'s `entryAppeared`. The finished clone replaces the
                // placeholder by one plain rename (`finishStagedClone`), which the kernel allows only onto an EMPTY folder.
                // The placeholder is held (`destination`); released while still the same, empty folder, it is removed
                // by `HostGitHeldDirectory`'s `deinit` (by identity, never by name alone): on every refusal, failure or
                // kill below. Any other errno of the reservation is a plain failure (nothing was made).
                // Round 6h (review X, X6g-6): the call folder is made FIRST, so the placeholder's record can sit beside it
                // (`<call>.placeholder`) from the moment the placeholder exists; a failed reservation removes it again.
                var stage = try makeCall(in: root)
                #if DEBUG
                HostGitTestHooks.beforeReservation?(parent, name)
                #endif
                let placeholder: HostGitHeldDirectory
                do {
                    placeholder = try parentHeld.makeChild(named: name, mode: 0o777)
                } catch let failure as SessionFileOpen.Failure where failure.code == EEXIST {
                    stage.removeCall(verb: HostGitSetupVerb.clone.rawValue)
                    HostGitRunnerLog.refused(hash: "-", verb: logVerb, code: HostGitRunnerLog.code(.pointerMismatch))
                    HostGitRunnerLog.postLocationNotice(
                        .pointerMismatch, commonDirectory: nil, workTree: HostGitArgs.join(parent, name), verb: logVerb)
                    throw HostGitRefusal.location(.pointerMismatch, repositoryHash: HostGitRefusal.routeKey(forWorkTree: HostGitArgs.join(parent, name)))
                } catch {
                    stage.removeCall(verb: HostGitSetupVerb.clone.rawValue)
                    let code = (error as? SessionFileOpen.Failure)?.code ?? EIO
                    HostGitRunnerLog.refused(hash: "-", verb: logVerb, code: "staging")
                    // Round 6h (X6g-6 (a), H3-D164): M54, nothing was downloaded yet (W0's text).
                    throw GitError.commandFailed(
                        command: "git clone", status: 128,
                        stderr: HostGitRefusal.setupReserveFailedStderr(verb: .clone, code: code))
                }
                // Round 6h (review X, X6g-4; H3-D164): mode 0500 through the held descriptor, so nothing honest writes into
                // the placeholder during a long download (Finder's `.DS_Store` included: `EACCES`). An agent that changes
                // the mode back changes nothing: the move still replaces only an EMPTY folder. `finishStagedClone` retries
                // the move once at 0700 if the kernel refuses to replace a 0500 folder (Mac fact MF-5). A failure here is
                // logged and ignored (the move's rule does not depend on it).
                if fchmod(placeholder.descriptor, 0o500) != 0 {
                    HostGitNotices.log(
                        "hostgit.setup.placeholder verb=clone mode=failed", dedupeKey: "setup.placeholder.mode")
                }
                #if DEBUG
                HostGitTestHooks.afterReservation?(placeholder.path)
                #endif
                // Round 6h (review X, X6g-6 (b); H3-D164): the placeholder's identity recorded beside the call folder, so
                // the launch sweep of a crashed process can remove it (only while it is that folder and empty).
                stage.record = HostGitPlaceholderRecord.write(
                    stage: stage, parent: parent, name: name, held: parentHeld, placeholder: placeholder)
                noLocationTarget = .clone(
                    parent: parent, name: name, chain: chain, held: parentHeld, destination: placeholder, stage: stage)
                command = HostGitPreparedCommand(
                    executablePath: prepared.executablePath, arguments: rewritten, environment: prepared.environment)
            } else if let initGitDirectory {
                // `init` inside an agent-writable root: the repository is named explicitly, so git never discovers one
                // above. (git still follows a `.git` FILE, and a `commondir` or a link inside a `.git` directory: the rule
                // accepts only a `<cwd>/.git` that does not exist, checks it again right before the spawn, and checks what
                // git made after the call.) Round 6e: the relative `.git`, resolved by git from the held folder it starts
                // in; every gate saw the folder's absolute path.
                // Round 6f (review RA, S2-1; H3-D124): git starts in a staging call folder instead, with the same relative
                // `GIT_DIR=.git`; the `.git` it made is moved into the held folder afterwards. A held folder on another
                // device than the staging folder keeps the form above, with one log line (the start-up window, a stated
                // limit: the agent cannot start an app `init`).
                if case .initialise(let folder, let chain, let folderHeld?, nil) = noLocationTarget {
                    let root = try stagingRoot()
                    if HostGitSetupStaging.sameDevice(root, folderHeld) {
                        let stage = try makeCall(in: root)
                        noLocationTarget = .initialise(folder: folder, chain: chain, held: folderHeld, stage: stage)
                    } else {
                        HostGitNotices.log("hostgit.setup.inplace verb=init reason=other-volume", dedupeKey: nil)
                    }
                }
                var environment = prepared.environment
                environment["GIT_DIR"] = initGitDirectory
                command = HostGitPreparedCommand(
                    executablePath: prepared.executablePath, arguments: prepared.arguments, environment: environment)
            } else {
                command = prepared
            }
            #else
            if let initGitDirectory {
                var environment = prepared.environment
                environment["GIT_DIR"] = initGitDirectory
                command = HostGitPreparedCommand(
                    executablePath: prepared.executablePath, arguments: prepared.arguments, environment: environment)
            } else {
                command = prepared
            }
            #endif
        }

        // Round SB1 (host-git confinement; freeze (b.8) region 1). With the switch off (the default in round SB1) nothing
        // below runs: no area is leased, no helper is looked for, no self-test is waited for, and the command, the
        // environment and the files are exactly what the code above made. With it on, a call the adapter governs is
        // confined or refused: a write that cannot be confined is refused with M117 (never run unprotected, never retried
        // without the protection); a read that cannot be confined runs as it does with the switch off.
        var confinement: HostGitConfinementSpawnInfo?
        var confinedCommand: HostGitPreparedCommand?
        if HostGitConfinementSwitch.isOn {
            let signs = Self.confinedCallSigns(
                args: args, arguments: arguments, callerEnvironment: callerEnvironment, userPrograms: userPrograms,
                keepsRepositoryPrograms: keepsRepositoryPrograms, trust: trust, inherited: inherited, isGit: isGit)
            let confinementHash = location != nil
                ? hash : noLocationTarget.gitDirectory.map { HostGitNotices.repositoryHash(commonDirectory: $0) } ?? "-"
            switch await confineCall(
                isGit: isGit, location: location, readLocation: readLocation, target: noLocationTarget,
                verbClass: verbClass, logVerb: logVerb, command: command, signs: signs, userPrograms: userPrograms,
                gitLFSPath: gitLFSPath, keepsRepositoryPrograms: keepsRepositoryPrograms, trust: trust, cwd: cwd,
                globalConfigFile: readLocation?.globalConfigPath ?? (profileKind == .noLocation ? globalPath : nil),
                dataRoot: dataRoot, hash: confinementHash)
            {
            case .unconfined:
                break
            case .confined(let info, let confinedArguments):
                confinement = info
                confinedCommand = confinedArguments
            case .refused(let refusal):
                // As the `.failure` branch of `prepare` above: the journal entry and the repository lock go, then the throw
                // (the staging folder of a set-up, made above, is removed with its call folder).
                if journaled, let location {
                    HostGitReplayJournal.clear(commonDirectory: location.commonDirectory, dataRoot: dataRoot)
                }
                held?.release()
                Self.discardSetupStage(noLocationTarget)
                throw refusal
            }
        }

        let after = HostGitAfterCall(
            location: location, identity: identity, verbClass: verbClass, verb: verb, profile: readLocation,
            profileConfigBefore: before, fixUpPath: fixUpPath, journaled: journaled,
            arguments: HostGitArgs.afterVerb(args), removedAdminDirectoryName: removedName,
            profileConfigBytesBefore: beforeBytes,
            // Round 6h (H3-D167; Y6g-1 (2)): the builder's own condition for the first-URL rule (W3's
            // `if !keepsRepositoryPrograms`), read by the replay (`replayProfileConfig`).
            firstURLOnly: !keepsRepositoryPrograms)
        return HostGitHardenedSpawn(
            command: confinedCommand ?? command, after: after, held: held, dataRoot: dataRoot, target: noLocationTarget,
            unprofiledRead: unprofiledRead, confinement: confinement)
    }

    /// Round 6f (S2-4, M36): the `signingSkipped` detail of the user's own repository-state conditional include.
    private static let conditionalIncludeDetail = "conditional-include"

    /// Round 6d (T6): the refusal, and the notice and log line, for a profile that cannot be had (`readLocation` failed).
    /// For an unknown extension whose name the resolver's builder recorded (`HostGitReadRepository.unknownExtensionKey`)
    /// it posts the notice with `redactedKeys: ["extensions.<name>"]` and answers the named refusal
    /// `HostGitRefusal.unknownExtension(name:repositoryHash:)`; with no name recorded, or for any other failure, it
    /// posts and answers what the runner did before (`profileUnavailable`). The name is agent-written text from a config
    /// file: it is passed on only when it is 1 to 40 ASCII letters, digits and `-` (`HostGitNoticeTexts.extensionName`,
    /// so it neither reaches the notice's de-duplication key nor the text unbounded); otherwise the notice carries no key
    /// and the refusal an empty name, whose text says "a git extension".
    private static func profileFailureRefusal(
        _ failure: HostGitProfileFailure, location: HostGitLocation, logVerb: String, hash: String
    ) async -> HostGitRefusal {
        if failure == .unknownExtension,
           let key = await HostGitReadRepository.unknownExtensionKey(commonDirectory: location.commonDirectory)
        {
            let name = HostGitNoticeTexts.extensionName(in: [key])
            HostGitNotices.post(HostGitNotice(
                kind: .profileUnavailable, commonDirectory: location.commonDirectory, workTree: location.workTree,
                redactedKeys: name.map { ["extensions." + $0] } ?? [], verb: logVerb, detail: failure.detailCode))
            return HostGitRefusal.unknownExtension(name: name ?? "", repositoryHash: hash)
        }
        HostGitRunnerLog.post(
            .profileUnavailable, location: location, workTree: nil, verb: logVerb, detail: failure.detailCode)
        return HostGitRefusal.profileUnavailable(failure, repositoryHash: hash)
    }

    /// Round 6e (review A1, S3-6): the profile failure a pending replay's lock threw (`HostGitRepositoryLock.withLock`:
    /// `repositoryBusy` when `P/.lock` was not taken by its deadline, `buildFailed` when it cannot be used), as it is; any
    /// other error is `buildFailed`.
    private static func lockFailure(_ error: Error) -> HostGitProfileFailure {
        (error as? HostGitProfileFailure) ?? .buildFailed
    }

    /// Round 6d (honest-use review H1-4, item 6d): whether a commit made by a call with `commitArguments` (a git argv:
    /// the caller's leading `-c` flags and the verb, `commit-tree` for the plumbing commit) at the checkout `cwd`, with
    /// `env` as its environment, would be signed, and with which key, as the pins this runner gives that call make
    /// git behave. `commit-tree` ignores `commit.gpgSign`, so `HostGitPlumbingCommit` asks here and passes `-S` or
    /// `-S<key>` for a signed answer, nothing for `.unsigned`; the answer is `HostGitHardening.signingDecision`, computed
    /// from what `prepareHardened` computes for the same call, so a plumbing commit signs exactly as a porcelain `commit`
    /// under the same profile would.
    ///
    /// - It shares, with `prepareHardened`, the Managed Git splice (`withCredentials`, shredded again before returning),
    ///   the location rule, the quarantine and identity checks, the pending replay and the profile build, and
    ///   `userProgramsAndExemption` (the user programs of 3.6.5 and the exemption of 3.6.6).
    /// - Processes: the probe's git calls, as for any located call: `git version` for the host git (once per
    ///   file identity, cached) and the one `git config --get-regexp` listing of `HostGitUserProgramCache` (cached per git directory
    ///   for five minutes, until a watched file changes), and the profile's builds when `S` is out of date. It starts no
    ///   signing program and no other git.
    /// - Throws what `prepareHardened` throws for such a call before it builds the pins: `GitError.spawnFailed` (no host
    ///   git, or a runner that is not git), `HostGitRefusal.location` (the location rule's refusals, `.noRepository`
    ///   included: a commit needs one), `.quarantined`, `.profileUnavailable` (a profile that cannot be built, a replay
    ///   whose lock is not taken: `.repositoryBusy`, or cannot be used: `.buildFailed`; round 6f: a user-programs probe
    ///   that failed, `.unreadableConfig`, S2-3). It does not apply the verb gates
    ///   of a porcelain `commit` (the staging, autostash and pre-check gates): none of them concerns a plumbing commit,
    ///   which the runner never gates for them either.
    /// - Posts `signingSkipped` (once per repository and detail, the dedupe of the notice itself) with the plan's detail,
    ///   exactly as a porcelain commit does, so the plumbing commit reaches the notice whether or not the following
    ///   `commit-tree` call posts it again.
    func signingDecision(
        commitArguments: [String], in cwd: String, env: [String: String]
    ) async throws -> HostGitHardening.SigningDecision {
        guard HostGitExecutableKind.of(resolvedPath: executable) == .git else {
            throw GitError.spawnFailed("\(executable): the signing answer is the hardened git's")
        }
        // Step 1, as `prepareSpawn` takes it: the splice decides from the caller's own argv and environment.
        let (spliced, callerEnvironment, credentialCleanup) = withCredentials(commitArguments, env)
        defer { credentialCleanup() }
        let inherited = ProcessInfo.processInfo.environment
        let trust = HostGitTrust.current
        let dataRoot = NucleicPaths.dataRoot
        let resolved = try await resolveHostExecutable(
            kind: .git, callerEnvironment: callerEnvironment, inherited: inherited, trust: trust)
        let probe = Self.makeProbe(git: resolved, trust: trust)
        let verb = HostGitArgs.verbIndex(spliced).map { spliced[$0] } ?? ""
        let logVerb = HostGitArgs.logVerb(verb)

        // Step 3: the location, as `prepareHardened` refuses it.
        let location: HostGitLocation
        switch HostGitLocationResolver.resolve(
            cwd: cwd, args: spliced, callerEnvironment: callerEnvironment, trust: trust)
        {
        case .success(.some(let found)):
            location = found
        case .success(.none):
            HostGitRunnerLog.refused(hash: "-", verb: logVerb, code: HostGitRunnerLog.code(.noRepository))
            throw HostGitRefusal.location(.noRepository, repositoryHash: HostGitRefusal.routeKey(forWorkTree: cwd))
        case .failure(let refusal):
            HostGitRunnerLog.refused(hash: "-", verb: logVerb, code: HostGitRunnerLog.code(refusal))
            HostGitRunnerLog.postLocationNotice(refusal, commonDirectory: nil, workTree: cwd, verb: logVerb)
            throw HostGitRefusal.location(refusal, repositoryHash: HostGitRefusal.routeKey(forWorkTree: cwd))
        }
        let earlyIdentity = HostGitLocationResolver.identity(of: location, forCall: spliced)
        let hash = HostGitNotices.repositoryHash(commonDirectory: location.commonDirectory)
        let key = HostGitProfile.repositoryKey(commonDirectory: location.commonDirectory)
        if HostGitQuarantine.contains(repositoryHash: key, commonIdentity: earlyIdentity?.common)
            || HostGitQuarantine.contains(repositoryHash: key, commonDirectory: location.commonDirectory)
        {
            HostGitRunnerLog.refused(hash: hash, verb: logVerb, code: "quarantined")
            throw HostGitRefusal.quarantined(repositoryHash: hash)
        }
        guard let taken = earlyIdentity else {
            HostGitRunnerLog.refused(hash: hash, verb: logVerb, code: HostGitRunnerLog.code(.pointerMismatch))
            HostGitRunnerLog.postLocationNotice(
                .pointerMismatch, commonDirectory: location.commonDirectory, workTree: location.workTree, verb: logVerb)
            throw HostGitRefusal.location(.pointerMismatch, repositoryHash: hash)
        }

        // Step 4: the user programs and the exemption: the one function the pins' own computation runs.
        let (userPrograms, keepsRepositoryPrograms) = await Self.userProgramsAndExemption(
            location: location, trust: trust, probe: probe)
        // Round 6f (review RA, S2-3; H3-D126): a failed probe means nothing is known of the user's signing programs, so
        // the signing answer cannot be given: refused as `prepare` refuses the commit-making call that would follow (M11,
        // `unreadable-config`), never answered `unsigned`.
        if userPrograms.probeFailed {
            HostGitRunnerLog.post(
                .profileUnavailable, location: location, workTree: nil, verb: logVerb,
                detail: HostGitProfileFailure.unreadableConfig.detailCode)
            throw HostGitRefusal.profileUnavailable(.unreadableConfig, repositoryHash: hash)
        }

        // The profile, as every located call needs it: a pending replay completed first, then `S` built or refreshed. A
        // location whose profile cannot be had is refused here and not answered `unsigned`.
        if HostGitReplayJournal.pending(commonDirectory: location.commonDirectory, dataRoot: dataRoot) != nil {
            let replay: String?
            do {
                replay = try await HostGitRepositoryLock.completePendingReplay(
                    location: location, identity: taken, dataRoot: dataRoot, probe: probe)
            } catch {
                // Round 6e (S3-6): the lock's own failure, as `prepareHardened` reports it.
                let failure = Self.lockFailure(error)
                HostGitRunnerLog.post(
                    .profileUnavailable, location: location, workTree: nil, verb: logVerb, detail: failure.detailCode)
                throw HostGitRefusal.profileUnavailable(failure, repositoryHash: hash)
            }
            if let replay {
                HostGitRunnerLog.after(
                    hash: hash, verb: logVerb, replayed: 0, replay: replay, fixed: 0, links: "ok", head: "ok")
            }
        }
        if case .failure(let failure) = await HostGitReadRepository.readLocation(
            for: location, userPrograms: userPrograms, trust: trust,
            keepsRepositoryPrograms: keepsRepositoryPrograms, dataRoot: dataRoot, probe: probe)
        {
            throw await Self.profileFailureRefusal(failure, location: location, logVerb: logVerb, hash: hash)
        }

        // Round 6e (S1-1): git's default signing programs on the same filtered PATH `prepare` reads for the call that
        // follows (`inherited`, this process's environment, as `prepareSpawn` takes it).
        let plan = HostGitHardening.signingPlan(
            arguments: spliced, callerEnvironment: callerEnvironment, userPrograms: userPrograms,
            keepsRepositoryPrograms: keepsRepositoryPrograms,
            defaultPrograms: keepsRepositoryPrograms ? .notLookedUp : .located(inheritedEnvironment: inherited, trust: trust))
        if HostGitArgs.makesCommits(spliced), let detail = plan.noticeDetail {
            HostGitRunnerLog.post(.signingSkipped, location: location, workTree: nil, verb: logVerb, detail: detail)
        }
        // Round 6f (review RA, S2-4; M36): as `prepareHardened` tells it for a porcelain commit.
        if HostGitArgs.makesCommits(spliced), !keepsRepositoryPrograms, userPrograms.repositoryStateIncludes {
            HostGitRunnerLog.post(
                .signingSkipped, location: location, workTree: nil, verb: logVerb, detail: Self.conditionalIncludeDetail)
        }
        // A splice that added the managed key (the caller passed no `commit.gpgsign` or `user.signingkey` of its own)
        // named a temporary key file the cleanup above shreds; the call that follows splices a fresh one. `-S` with no
        // key follows that call's own `user.signingkey`, so the key is left out of the answer. (Every app caller provides
        // its flags, and then nothing is spliced.)
        if case .signed = plan.decision, spliced != commitArguments { return .signedWithDefaultKey }
        return plan.decision
    }

    /// Step 2: the absolute program. A bare `git` or `gh` is searched on today's source (the inherited `PATH`, or the
    /// augmented one on Windows), filtered (3.4); an absolute path is searched in its own folder, so a program named `git`
    /// that a caller names by path runs, if its folder is outside every agent-writable root. Not found: today's text.
    private func resolveHostExecutable(
        kind: HostGitExecutableKind, callerEnvironment: [String: String], inherited: [String: String],
        trust: HostGitTrustSnapshot
    ) async throws -> HostGitExecutable {
        let source: String?
        if executable.contains("/") || executable.contains("\\") {
            source = (executable as NSString).deletingLastPathComponent
        } else {
            source = Self.searchPathSource(callerEnvironment: callerEnvironment, inherited: inherited)
        }
        let searchPath = HostGitExecutables.filteredSearchPath(source, trust: trust)
        let found: HostGitExecutable?
        switch kind {
        case .git:
            found = await HostGitExecutables.git(searchPath: searchPath, trust: trust)
        case .gh:
            found = HostGitExecutables.locate("gh", in: searchPath, trust: trust).map {
                HostGitExecutable(path: $0, version: nil)
            }
        case .passThrough:
            found = nil
        }
        guard let found else { throw GitError.spawnFailed("\(executable): not found on PATH") }
        return found
    }

    /// Integration round 5a (S-B; supervisor batch 4): the runner's own probe (`makeProbe`: git as an inert query with the
    /// fixed pins only, never profiled, so it never takes a repository's lock) for code that builds or refreshes a profile
    /// outside the runner: every production caller of `HostGitStaging.withCheckedIndex` and launch recovery
    /// (`HostGitLaunchRecovery.run`) pass it as their `probe` (supervisor batch 6). The profile builder runs its git reads under the
    /// repository's in-process lock, which is not re-entrant: a probe that starts a PROFILED call of the same repository
    /// (a full runner: since round 6e a `config` read with a location is profiled) waited for that lock for ever. It also
    /// reads the user's own files, as the runner's probe does (a profiled call would read the app's rendered global).
    func inertProbe(trust: HostGitTrustSnapshot) async -> @Sendable ([String], String) async throws -> String {
        let git = await probeExecutable(
            callerEnvironment: [:], inherited: ProcessInfo.processInfo.environment, trust: trust)
        return Self.makeProbe(git: git, trust: trust)
    }

    /// Round 6g (review RA, RA6f-4; H3-D124 revised): the staging sweep at launch, called once from
    /// `AppStore.recoverInterruptedGitOperations` off the main actor. It opens the staging folder as a staged set-up
    /// would (`HostGitSetupStaging.root(trust:)`: refused inside an agent-writable root, made 0700 where missing, this
    /// user's own) and removes the call folders `<pid>-…` of processes that no longer run (`kill(pid, 0)` answers
    /// `ESRCH`), once per process and staging folder path (a later set-up does not sweep again). The folders of a process
    /// still running stay, another copy of the app (release, canary, development build) sharing the data root included;
    /// so does the folder of a dead process whose pid was reused by a live one (a leak, never a deletion; stated). Every
    /// error is swallowed: a set-up that needs the staging folder refuses for itself. Windows: nothing (no staging).
    /// Integration 6b: `dataRoot` is resolved by the CALLER (launch recovery captures it before it detaches this call, so a
    /// detached task never reads its own); the sweep never creates the staging folder (absent: nothing to sweep).
    static func sweepStagingAtLaunch(trust: HostGitTrustSnapshot, dataRoot: URL = NucleicPaths.dataRoot) {
        #if !os(Windows)
        _ = try? HostGitSetupStaging.root(trust: trust, dataRoot: dataRoot, creating: false)
        #endif
    }

    /// The git the probe runs (contract with R1 and C): this runner's own git, or for a `gh` runner the git on its path.
    private func probeExecutable(
        callerEnvironment: [String: String], inherited: [String: String], trust: HostGitTrustSnapshot
    ) async -> HostGitExecutable? {
        if HostGitExecutableKind.of(resolvedPath: executable) == .git {
            return try? await resolveHostExecutable(
                kind: .git, callerEnvironment: callerEnvironment, inherited: inherited, trust: trust)
        }
        let source = Self.searchPathSource(callerEnvironment: callerEnvironment, inherited: inherited)
        return await HostGitExecutables.git(
            searchPath: HostGitExecutables.filteredSearchPath(source, trust: trust), trust: trust)
    }

    /// Today's search source for a bare name: the child's `PATH` as today (the inherited one with the caller's), or on
    /// Windows the augmented path `windowsResolveExecutable` searched (3.4).
    private static func searchPathSource(
        callerEnvironment: [String: String], inherited: [String: String]
    ) -> String? {
        let merged = inherited.merging(callerEnvironment) { _, new in new }
        #if os(Windows)
        return LoginShellPATH.augment(merged)["PATH"]
        #else
        return merged["PATH"]
        #endif
    }

    /// The probe of the contract with R1 and C: git as an inert query with the fixed pins only, in the plain location the
    /// resolver gives for `cwd` (or none), with the user's own system and global files (no `GIT_CONFIG_NOSYSTEM`, no
    /// `GIT_CONFIG_GLOBAL`). Never profiled, so it never calls `readLocation`, and it takes no lock. Status 1 of a `config`
    /// get form is git's "not found" and gives empty output; any other failure throws.
    private static func makeProbe(
        git: HostGitExecutable?, trust: HostGitTrustSnapshot
    ) -> @Sendable ([String], String) async throws -> String {
        { arguments, cwd in
            guard let git else { throw GitError.spawnFailed("git: not found on PATH") }
            // The probe runs any argv as an inert query, so its argv set is closed (review 5, N12).
            guard HostGitArgs.isProbeForm(arguments) else {
                throw GitError.spawnFailed("git probe: an argument form outside the probe's contract")
            }
            let location: HostGitLocation?
            switch HostGitLocationResolver.resolve(cwd: cwd, args: arguments, callerEnvironment: [:], trust: trust) {
            case .success(let found): location = found
            case .failure(let refusal):
                throw HostGitRefusal.location(refusal, repositoryHash: HostGitRefusal.routeKey(forWorkTree: cwd))
            }
            if let location,
               HostGitQuarantine.contains(
                   repositoryHash: HostGitProfile.repositoryKey(commonDirectory: location.commonDirectory),
                   commonDirectory: location.commonDirectory)
            {
                throw HostGitRefusal.quarantined(
                    repositoryHash: HostGitNotices.repositoryHash(commonDirectory: location.commonDirectory))
            }
            var inherited = ProcessInfo.processInfo.environment
            #if DEBUG
            if let userGlobal = HostGitTestHooks.userGlobalConfig ?? HostGitTestHooks.userGlobalConfigProcessDefault {
                inherited["GIT_CONFIG_GLOBAL"] = userGlobal
            }
            #endif
            let request = HostGitSpawnRequest(
                executable: git, isGit: true, arguments: arguments, callerEnvironment: [:],
                inheritedEnvironment: inherited, cwd: cwd, location: location,
                profileKind: .inertQuery, readLocation: nil, noLocationGlobalConfigPath: "", userPrograms: .none,
                gitLFSPath: nil, policy: .standard, trust: trust, extraPins: [], keepsRepositoryPrograms: false,
                originLFSEndpoints: nil)   // the inert probe: a query that never serves a push or a staging call
            let environment: [String: String]
            switch HostGitHardening.prepare(request) {
            case .failure(let refusal): throw refusal
            case .success(let prepared): environment = prepared.environment
            }
            // Round 6g (decision a1, H3-D133 revised; review RC): `--no-pager` on every probe. Without it, `config --list`
            // and `--get-regexp` ask for the pager setting (`setup_auto_pager`), which reads the repository's config WITH
            // its includes (`read_early_config`), whatever `--no-includes` or `--global` says. The request's `arguments`
            // stay without it, so `prepare` sees the verb first as before.
            let command = HostGitPreparedCommand(
                executablePath: git.path, arguments: HostGitHardening.fixedPins() + ["--no-pager"] + arguments,
                environment: environment)
            let label = "git " + arguments.joined(separator: " ")
            #if DEBUG
            let bound = HostGitTestHooks.probeTimeout ?? GitRunner.probeTimeout
            #else
            let bound = GitRunner.probeTimeout
            #endif
            let result = try await GitRunner(executable: git.path, credentialPolicy: .inherit)
                .collect(
                    command, cwd: cwd, timeout: bound, label: label,
                    limit: GitRunner.effectiveOutputLimit(caller: nil, readWithoutProfile: true, isProbe: true), logVerb: "probe")
            if result.ok { return result.stdout }
            if result.status == 1, HostGitArgs.isConfigGetForm(arguments) { return "" }
            throw GitError.commandFailed(command: label, status: result.status, stderr: result.stderr)
        }
    }

    /// The probe's bound: a few `git config` reads, never a network call.
    private static let probeTimeout: TimeInterval = 60

    /// Step 4 of `prepareHardened` and the first half of `signingDecision(commitArguments:in:env:)`: the exemption of 3.6.6
    /// (e7: the location lies outside every agent-writable root, so git reads the repository's own programs) and the user
    /// programs of 3.6.5. Both come from the call's location and the trust snapshot, so the pins and the signing answer
    /// are computed from the same two values. The only process it can start is the probe's `git config --list` reads, which
    /// `HostGitUserProgramCache` caches per location and stamp; the exemption starts none.
    private static func userProgramsAndExemption(
        location: HostGitLocation?, trust: HostGitTrustSnapshot,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async -> (userPrograms: HostGitUserPrograms, keepsRepositoryPrograms: Bool) {
        let keepsRepositoryPrograms = location.map {
            trust.keepsRepositoryPrograms(commonDirectory: $0.commonDirectory)
        } ?? false
        let programs = await Self.userPrograms(location: location, trust: trust, probe: probe)
        return (programs, keepsRepositoryPrograms)
    }

    /// Section 3.6.5's snapshot. A call with no location still needs the user's own helpers (a clone over https); it gets
    /// the snapshot of the app's empty working directory, which holds no repository, so only system and global files count.
    private static func userPrograms(
        location: HostGitLocation?, trust: HostGitTrustSnapshot,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async -> HostGitUserPrograms {
        if let location {
            return await HostGitUserProgramCache.shared.programs(location: location, trust: trust, probe: probe)
        }
        guard let empty = try? HostGitExecutables.emptyWorkingDirectory() else { return .none }
        let nowhere = HostGitLocation(workTree: nil, gitDirectory: empty, commonDirectory: empty, isLinkedWorktree: false)
        return await HostGitUserProgramCache.shared.programs(location: nowhere, trust: trust, probe: probe)
    }

    /// `S/config`'s entries, as the replay compares them (3.12.4): `git config --file <S>/config --null --list`, no location.
    private static func listProfileConfig(
        _ profile: HostGitReadLocation, probe: @escaping @Sendable ([String], String) async throws -> String
    ) async throws -> [HostGitKeyValue] {
        let cwd = try HostGitExecutables.emptyWorkingDirectory()
        let output = try await probe(
            ["config", "--file", HostGitArgs.join(profile.commonDirectory, "config"), "--null", "--list"], cwd)
        return HostGitReadRepository.parseListing(Array(output.utf8))
    }

    /// `S/config`'s bytes by descriptor of `S` (`O_NOFOLLOW`, bounded); nil when they cannot be read, which the after-step
    /// treats as changed.
    private static func readProfileConfigBytes(_ profile: HostGitReadLocation) -> Data? {
        guard let folder = try? HostGitDescriptorFiles.openDirectory(profile.commonDirectory, expected: nil) else {
            return nil
        }
        defer { HostGitDescriptorFiles.close(folder) }
        return try? HostGitDescriptorFiles.readRegularFile(named: "config", in: folder, limit: profileConfigReadLimit)
    }

    /// The bound of `readProfileConfigBytes`: `S/config` holds the carried keys of one repository config (1 MiB) and a few
    /// of the app's own.
    private static let profileConfigReadLimit = 4 << 20

    /// Removes the `.replay-before-*` copies left in `S` (delta review 5, N14). Earlier builds of this branch wrote
    /// `S/config`'s saved bytes, and later `<C>/config`'s bytes, into such a copy to list them, and removed it by `defer`,
    /// so only a crash (or a kill) left one. This build makes none: the three-way rule now reads `<C>/config` under its
    /// lock, in `HostGitProfile.applyReplay(_:before:…)`. Called by every profiled call right after `readLocation`, by
    /// descriptor of `S`; a link is removed as an entry, never followed. Best effort.
    private static func removeStaleReplayCopies(_ profile: HostGitReadLocation) {
        guard let folder = try? HostGitDescriptorFiles.openDirectory(profile.commonDirectory, expected: nil) else { return }
        defer { HostGitDescriptorFiles.close(folder) }
        for name in HostGitDirectoryScan.names(in: folder, path: profile.commonDirectory)
        where HostGitPaths.hasPrefix(name, ".replay-before-") {
            try? HostGitDescriptorFiles.removeTree(named: name, in: folder)
        }
    }

    /// The config replay of 3.12.4 for a successful journaled call whose `S/config` changed or could not be compared: the
    /// before-listing the journal recorded before the spawn, the after-listing, the plan, and its installation by
    /// `HostGitProfile.applyReplay(_:before:…)`. That step applies, under `<C>/config`'s lock, only the changes of keys
    /// carried from a repository (review 5, N7) for which `<C>/config` still holds the values from before the call (review 5,
    /// S3(c); delta review 5, N2: the comparison is made on what the lock protects). Returns LOG18's `replay=` and
    /// `replayed=`. What the runner cannot attribute to the call is logged (delta review 5, N4): `S/config` changed with no
    /// carried change in it, a change `<C>/config` already held, a change `<C>/config` contradicts.
    private static func replayProfileConfig(
        _ after: HostGitAfterCall, profile: HostGitReadLocation, location: HostGitLocation,
        identity: HostGitLocationIdentity, dataRoot: URL,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async -> (replay: String, replayed: Int) {
        let hash = HostGitNotices.repositoryHash(commonDirectory: location.commonDirectory)
        let logVerb = HostGitArgs.logVerb(after.verb)
        do {
            let before = after.profileConfigBefore
            let now = try await listProfileConfig(profile, probe: probe)
            let plan = HostGitProfile.replayPlan(
                before: before, after: now, verb: after.verb, arguments: after.arguments)
            if plan.isEmpty {
                logUnattributed(hash: hash, verb: logVerb, unattributed: 1, contradicted: 0)
                return ("none", 0)
            }
            // Round 6h (H3-D167; Y6g-1 (2)): the builder's first-URL rule for this call's profile, carried from
            // `prepareHardened` (`!keepsRepositoryPrograms`), so the replay compares with `<C>/config` reduced by it.
            let outcome = try await HostGitProfile.applyReplay(
                plan, before: before, location: location, identity: identity, dataRoot: dataRoot,
                firstURLOnly: after.firstURLOnly, probe: probe)
            logUnattributed(
                hash: hash, verb: logVerb, unattributed: outcome.alreadyPresent, contradicted: outcome.contradicted)
            return replayAnswer(
                installed: outcome.installed, applied: outcome.applied, contradicted: outcome.contradicted,
                renamesOrRemovals: !plan.renames.isEmpty || !plan.removals.isEmpty)
        } catch {
            return ("lost", 0)
        }
    }

    /// LOG18's `replay=` and `replayed=` for an installed (or not) replay. Round 6i (review Y §7 X1): a change the replay
    /// could not keep (`contradicted > 0`) makes the call's answer `lost` even when another change of the same call was
    /// applied (then M51 for `remote`/`config`); round 6h answered `ok` there. Internal for tests; pure.
    static func replayAnswer(
        installed: Bool, applied: Int, contradicted: Int, renamesOrRemovals: Bool
    ) -> (replay: String, replayed: Int) {
        guard installed else { return ("lost", 0) }
        if contradicted > 0 { return ("lost", applied) }
        if applied > 0 || renamesOrRemovals { return ("ok", applied) }
        return ("none", 0)
    }

    /// The line for what a journaled call's `S/config` shows that the call did not do (delta review 5, N4 and section 5):
    /// `unattributed` counts a changed `S/config` with no carried change in it (another process re-rendered it during the
    /// call, wiping what git wrote, or git wrote only keys that are not carried), and changes `<C>/config` already held;
    /// `contradicted` counts changes `<C>/config` contradicts (someone changed the key there after the before-listing).
    private static func logUnattributed(hash: String, verb: String, unattributed: Int, contradicted: Int) {
        guard unattributed + contradicted > 0 else { return }
        HostGitNotices.log(
            "hostgit.profile.replay repo=\(hash) verb=\(verb) unattributed=\(unattributed) contradicted=\(contradicted)",
            dedupeKey: nil)
    }

    /// Section 3.12.4, chain 23: the pre-check, then the argv with `--allow-empty` after the verb. Nothing to commit returns
    /// git's own answer without spawning `commit`; a pre-check that fails returns its failure.
    private func commitAfterPrecheck(
        _ args: [String], cwd: String, callerEnvironment: [String: String], hash: String, logVerb: String
    ) async throws -> [String] {
        let pathspecFile: [String]?
        do {
            pathspecFile = try HostGitArgs.pathspecFilePaths(args, cwd: cwd)
        } catch {
            HostGitRunnerLog.refused(hash: hash, verb: logVerb, code: "profile-verb")
            throw HostGitRefusal.verbRefusedInProfile(argument: "commit")
        }
        guard let verbIndex = HostGitArgs.verbIndex(args) else { return args }
        let leading = Array(args[..<verbIndex])
        // The pre-check runs with the call's own working directory, location and environment (`GIT_INDEX_FILE` too).
        var checker = self
        checker.credentialPolicy = .inherit
        let precheck: GitCommandResult
        switch HostGitProfile.commitPrecheck(args, pathspecFilePaths: pathspecFile) {
        case .none:
            return args
        case .index:
            precheck = try await checker.run(leading + ["diff", "--cached", "--quiet"], in: cwd, env: callerEnvironment)
        case .paths(let paths):
            precheck = try await checker.runSpliced(
                leading + ["diff", "--quiet", "HEAD", "--"], paths, in: cwd, env: callerEnvironment)
        }
        switch precheck.status {
        case 0:
            throw HostGitImmediateResult(result: GitCommandResult(
                status: 1, stdout: "nothing to commit, working tree clean\n", stderr: ""))
        case 1:
            var withFlag = args
            withFlag.insert("--allow-empty", at: verbIndex + 1)
            return withFlag
        default:
            throw HostGitImmediateResult(result: precheck)
        }
    }

    /// Whether the index file at `path` may hold a gitlink (`160000`), parsed with `format`, the object format of the
    /// call's own `S/config` (`HostGitReadRepository.objectFormat(profile:)`), which is what git reads (delta review 4,
    /// SC). A missing file holds none. A file that cannot be read (a link, a FIFO, too long) or checked, or a nil format,
    /// counts as holding one: the call is refused rather than run unchecked.
    private static func indexMayHoldGitlink(atPath path: String, format: HostGitObjectFormat?) -> Bool {
        let bytes: Data
        do {
            bytes = try SessionFileOpen.readRegularFile(path, limit: GitIndexFile.readLimit)
        } catch let failure as SessionFileOpen.Failure where failure.isMissing {
            return false
        } catch {
            return true
        }
        guard let format else { return true }
        switch GitIndexFile.checked([UInt8](bytes), format: format) {
        case .failure:
            return true
        case .success(let index):
            // A gitlink with `skip-worktree` is never compared with the work tree; the caller's shield
            // (`withGitlinksShielded`) marks every gitlink of the copy for the stash.
            return HostGitIndexModes.containsGitlink(index.checkedBytes, idLength: format.idLength, skipWorktreeCovers: true)
        }
    }

    /// What M14's gate decided for a `stash push`.
    private enum HostGitStashGateResult {
        case allowed
        /// No `GIT_INDEX_FILE`, or one outside the app's own index folder.
        case notTheCheckedCopy
        case mayHoldGitlink
    }

    /// M14's gate without the race of review 5's M2. A `stash push` runs only against the app's checked copy of the index
    /// (`HostGitStaging.withCheckedIndex`), named by `GIT_INDEX_FILE`: a file directly in `<dataRoot>/host-git/index`,
    /// which only the app writes and which lies outside every agent-writable root. The gate then reads the entries from
    /// that file, the index git starts from (only the app writes it; round 6e, review A1 S5: not "the very bytes git
    /// reads", since a `stash apply` git may start by itself writes past this read, which the autostash gate refuses),
    /// with the object format of `profile` (git's own), never a probe of the repository's config. With `GIT_INDEX_FILE`
    /// set git also keeps its temporary index
    /// (`<copy>.stash.<pid>`) beside the copy, not in the agent-writable `<GIT_DIR>`.
    private static func stashIndexGate(
        callerEnvironment: [String: String], trust: HostGitTrustSnapshot, dataRoot: URL, profile: HostGitReadLocation
    ) -> HostGitStashGateResult {
        guard let copy = checkedIndexCopy(callerEnvironment: callerEnvironment, trust: trust, dataRoot: dataRoot)
        else { return .notTheCheckedCopy }
        let format = HostGitReadRepository.objectFormat(profile: profile)
        return indexMayHoldGitlink(atPath: copy, format: format) ? .mayHoldGitlink : .allowed
    }

    /// The stash gate's and the merge gate's one requirement: `GIT_INDEX_FILE` is present, absolute, and names a direct
    /// child (one plain name) of `realpath(<dataRoot>/host-git/index)`, the folder of `HostGitStaging.withCheckedIndex`'s
    /// copies, which only the app writes and which lies outside every agent-writable root. The path, or nil.
    /// Round 6i (SP-S16, H3-D187): "outside every root" is asked with EVERY spelling of the folder
    /// (`AgentWritableFolders.contains`: lexical, link-free walk, Foundation's, `realpath`'s and the `/private` twins),
    /// not with `realpath`'s alone; a spelling it cannot make counts as inside (no checked copy: the gate refuses).
    private static func checkedIndexCopy(
        callerEnvironment: [String: String], trust: HostGitTrustSnapshot, dataRoot: URL
    ) -> String? {
        let lexical = HostGitArgs.join(HostGitArgs.join(dataRoot.path, "host-git"), "index")
        guard let copy = callerEnvironment["GIT_INDEX_FILE"], copy.utf8.first == HostPathBytes.slash,
              let folder = HostGitPaths.realPath(lexical),
              !AgentWritableFolders.contains(lexical, trust: trust),
              !AgentWritableFolders.contains(folder, trust: trust),
              HostGitPaths.isDirectChild(copy, of: folder)
        else { return nil }
        return copy
    }

    /// What the merge gate decided.
    private enum HostGitSubmoduleGateResult {
        case allowed
        /// No `GIT_INDEX_FILE`, or one outside the app's own index folder: a merge on the repository's own index.
        case notTheCheckedCopy
        /// The copy is missing, or could not be read or checked (or the format is unknown).
        case unreadable
        case holdsGitlink
    }

    /// The merge gate (a second git inside a submodule, `h3-c-fix-2.md` F1; review 1, MF6, the race closed): the call
    /// runs only on the app's checked copy of the index, named by `GIT_INDEX_FILE` exactly as the stash gate requires
    /// (`checkedIndexCopy`), and the entries are read from that file, read bounded and without following a link, and
    /// checked with the format of the call's `S/config`: the index git starts from, which only the app writes (round 6e:
    /// not "the very bytes git reads after the spawn"; git's own writes during the call, an autostash's `stash apply`
    /// among them, come after this read). A merge on the repository's own index (no such variable, or one naming any other file) is refused, so a
    /// rewrite of `<G>/index` between a read and git's own can no longer decide it. Any entry of mode `160000` refuses;
    /// so does a copy that is missing (the wrapper writes none for a repository without an index: nothing is merged
    /// there), unreadable or unparsable.
    private static func submoduleIndexGate(
        callerEnvironment: [String: String], trust: HostGitTrustSnapshot, dataRoot: URL, profile: HostGitReadLocation
    ) -> HostGitSubmoduleGateResult {
        guard let path = checkedIndexCopy(callerEnvironment: callerEnvironment, trust: trust, dataRoot: dataRoot)
        else { return .notTheCheckedCopy }
        let bytes: Data
        do {
            bytes = try SessionFileOpen.readRegularFile(path, limit: GitIndexFile.readLimit)
        } catch {
            return .unreadable
        }
        guard let format = HostGitReadRepository.objectFormat(profile: profile) else { return .unreadable }
        switch GitIndexFile.checked([UInt8](bytes), format: format) {
        case .failure:
            return .unreadable
        case .success(let index):
            // A gitlink with `skip-worktree` is never compared with the work tree, so the `stash create` the merge starts
            // cannot enter its submodule; the merge's shield (`withGitlinksShielded`) marks every gitlink of the copy.
            return HostGitIndexModes.containsGitlink(index.checkedBytes, idLength: format.idLength, skipWorktreeCovers: true)
                ? .holdsGitlink : .allowed
        }
    }

    #if DEBUG
    /// Test seams of the host-git rule's runner (DEBUG only): `beforeSpawnCheck` runs, with the call's verb, at the start of
    /// `checkBeforeSpawn`, the comparison that precedes every spawn (git's, and git-lfs's inside the LFS step) after the
    /// last await, for a located call and for an `init` or `clone` the no-location rule governs alike;
    /// `probeAccepts` is the probe's closed argv rule (`HostGitArgs.isProbeForm`).
    enum HostGitTestHooks {
        @TaskLocal static var beforeSpawnCheck: (@Sendable (_ verb: String) -> Void)? = nil

        /// The user's global git config file the probe lists (its `GIT_CONFIG_GLOBAL`) while set; nil (the default):
        /// the developer's own, as in the app. Lets a test whose plain twin runs with `/dev/null` read the same user
        /// configuration through the app (integration round 4a, E21). When no task binds it, the process default below.
        @TaskLocal static var userGlobalConfig: String? = nil

        /// Integration round 5a (assigned item a): the process default of `userGlobalConfig`, read when no task binds the
        /// task-local. nil (the initial state): the developer's own, as in the app. The test bundle's process guards set
        /// it once, to an empty global file with a fixed test identity, so that no suite reads the developer's global git
        /// settings unless it binds the seam itself.
        static var userGlobalConfigProcessDefault: String? {
            get { userGlobalConfigDefault.withLock { $0 } }
            set { userGlobalConfigDefault.withLock { $0 = newValue } }
        }
        private static let userGlobalConfigDefault = Mutex<String?>(nil)

        /// Round 6d: runs, with the call's verb, at the end of `checkBeforeSpawn` for an `init` or `clone` the
        /// no-location rule governs, once the comparison passed: what a test swaps here is in place when git runs (the
        /// known race the after-call walk reports). Release: compiled out.
        @TaskLocal static var afterSetupCheck: (@Sendable (_ verb: String) -> Void)? = nil

        /// Round 6f (review RA, S1-1): runs, with the FINAL path (`<parent>/<name>` of a clone, `<folder>/.git` of an
        /// `init`), right before a staged set-up is moved into place, after git has exited 0 and its result was checked
        /// in the staging folder: what a test plants or swaps here is in place when the rename runs.
        @TaskLocal static var beforeSetupMove: (@Sendable (_ finalPath: String) -> Void)? = nil

        /// Round 6f (H3-D124): while set, `HostGitSetupStaging.sameDevice` answers this instead of comparing devices.
        @TaskLocal static var sameDeviceOverride: Bool? = nil

        /// Round 6f (RB-11, H3-D133): while set, the bound of an inert located call inside a root, in place of
        /// `GitRunner.unprofiledReadTimeout` (30 s).
        @TaskLocal static var unprofiledReadTimeout: TimeInterval? = nil

        /// Round 6g: while set, the bound of the runner's probe (`makeProbe`) instead of 60 s.
        @TaskLocal static var probeTimeout: TimeInterval? = nil

        /// Round 6h (supervisor's item to W1): while set, the limit of EVERY captured stream (bytes), in place of
        /// `GitRunner.readOutputLimit` and `GitRunner.defaultOutputLimit` and a caller's own `outputLimit`, so a test's
        /// flood stays small.
        @TaskLocal static var capturedOutputLimit: Int? = nil

        /// Round 6j (supervisor's addendum P6): while true, the forced `capturedOutputLimit` is not applied to the runner's
        /// own probes (`makeProbe`), so a test can flood the CALL without flooding the config-listing probes. Default false:
        /// the probes are bounded by the forced limit too (the one test that floods a probe on purpose relies on it).
        @TaskLocal static var capturedOutputLimitSparesProbes: Bool = false

        /// Round 6j (supervisor's addendum P5): called once for every git process the runner spawns (at the single
        /// choke point that hands the argument list to the process, `pointAtExecutable`), with the arguments exactly as
        /// they are handed to git (everything after the executable). No behaviour change.
        @TaskLocal static var spawnedArguments: (@Sendable (_ arguments: [String]) -> Void)? = nil

        /// Round SB1 (region 5): runs, with the call's verb, right after the LAST `checkBeforeSpawn` of a spawn path (git's,
        /// and git-lfs's inside the LFS step) and before the spawn, with no await between: the exact window of the race
        /// the confinement closes. What a test plants here (a link in the git directory, in the work tree) is in place when
        /// git runs. Release: compiled out.
        @TaskLocal static var afterLastCheck: (@Sendable (_ verb: String) -> Void)? = nil

        /// Round SB1 (region 5): called once for every git (and git-lfs) process of a governed spawn path, with the
        /// executable, the arguments and the environment exactly as they are handed to the child (the helper's command
        /// line and `TMPDIR` for a confined call; `prepared.command` itself otherwise). The runner's own probes (`collect`) are
        /// reported too.
        @TaskLocal static var spawnedCommand: (@Sendable (_ command: HostGitPreparedCommand) -> Void)? = nil

        /// Round SB1 (region 5): while set, the confinement's status as the runner sees it, in place of the state's answer
        /// (`HostGitConfinementState.status()`): a test forces `.unavailable(…)` or `.pending` without a helper.
        @TaskLocal static var confinementStatus: HostGitConfinementStatus? = nil

        /// Round 6h (review X, X6g-6 and X-T4): runs right before a staged clone reserves its destination's name
        /// (`makeChild` in the held parent), with the parent's path and the name: what a test plants there, or how it
        /// locks the parent, is in place when the reservation runs.
        @TaskLocal static var beforeReservation: (@Sendable (_ parent: String, _ name: String) -> Void)? = nil

        /// Round 6h (review X, X6g-4): runs right after the reservation was made and set to mode 0500, with the
        /// placeholder's path: a test tries an honest write into it there.
        @TaskLocal static var afterReservation: (@Sendable (_ path: String) -> Void)? = nil

        /// Round 6f (W3's finding): awaited, with the repository's key, right before a config-writing call takes the
        /// repository's lock for its spawn (`HostGitHeldRepositoryLock.acquire`), after `readLocation` released it: a test
        /// makes another holder of the in-process lock appear exactly there.
        @TaskLocal static var beforeRepositoryLock: (@Sendable (_ key: String) async -> Void)? = nil

        static func probeAccepts(_ args: [String]) -> Bool {
            HostGitArgs.isProbeForm(args)
        }

        #if !os(Windows)
        /// Round 6i (SP-S16, H3-D187): whether the staging folder's own check (`HostGitSetupStaging.root`) refuses the
        /// data root `dataRoot` as inside an agent-writable root of `trust` (true), before it opens or makes anything.
        static func stagingRootIsRefusedInside(trust: HostGitTrustSnapshot, dataRoot: URL) -> Bool {
            HostGitSetupStaging.isInsideRoot(trust: trust, dataRoot: dataRoot)
        }

        /// Round 6i (SP-S16): the stash and merge gates' requirement on `GIT_INDEX_FILE` (`checkedIndexCopy`).
        static func checkedIndexCopy(indexFile: String, trust: HostGitTrustSnapshot, dataRoot: URL) -> String? {
            GitRunner.checkedIndexCopy(callerEnvironment: ["GIT_INDEX_FILE": indexFile], trust: trust, dataRoot: dataRoot)
        }

        /// Round 6j (X6i-2, H3-D210): the streaming drain's loop in discard mode over `fd` (a regular file or a pipe the
        /// test holds), with the abort signal already fired (`abortFired`) or not. Returns what the loop kept. The test
        /// reads the file's offset afterwards: a loop that observes the abort stops within a chunk or two of the limit; one
        /// that does not reads to the end.
        static func discardingDrain(_ fd: Int32, limit: Int, abortFired: Bool) -> Data {
            let abort = GitRunner.StreamingAbortSignal()
            if abortFired { abort.fire() }
            return GitRunner.readToEndOrAbort(fd, abort: abort, limit: limit, discardPastLimit: true, onOverflow: nil)
        }
        #endif

        /// The autostash gate's verb rule (`HostGitArgs.isAutostashGated`).
        static func autostashGated(_ args: [String]) -> Bool {
            HostGitArgs.isAutostashGated(args)
        }

        #if !os(Windows)
        /// Round 6e: the `packed-refs` search (`HostGitAutostash.PackedRefsScan`) fed `chunks` one after the other, then
        /// the end of the file: whether a line names `MERGE_AUTOSTASH`.
        static func packedRefsNameTheAutostash(_ chunks: [[UInt8]]) -> Bool {
            var scan = HostGitAutostash.PackedRefsScan()
            for chunk in chunks {
                chunk.withUnsafeBytes { scan.feed($0) }
            }
            return scan.found || scan.finish()
        }

        /// Round 6e: the bytes `packed-refs` is read in.
        static var packedRefsChunkSize: Int { HostGitAutostash.chunkSize }
        #endif

        /// Round 6e: what the autostash gate's look (`HostGitAutostash.find`) finds at `location`, with the identity the
        /// resolver gives it now: nil, or the code it logs (`merge`, …, `unreadable-<what>`) and, for what it could not
        /// read, the location refusal the call is refused with. Calls the look itself; changes nothing. `taken`: an
        /// identity the resolver gave earlier (a change made between the resolution and the look, which the resolver's
        /// own checks would now refuse first); nil takes it now.
        static func autostashLook(_ location: HostGitLocation, taken: HostGitLocationIdentity? = nil)
            -> (code: String, refusal: HostGitLocationRefusal?)? {
            guard let identity = taken ?? HostGitLocationResolver.identity(of: location) else { return ("no-identity", nil) }
            switch HostGitAutostash.find(location: location, identity: identity) {
            case nil:
                return nil
            case .autostash(let what)?:
                return (what, nil)
            case .location(let refusal, let what)?:
                return ("unreadable-" + what, refusal)
            }
        }
    }
    #endif

    /// Section 3.5.4 before the spawn (review 2, M1): after the last await, the location is compared with the baseline
    /// taken right after `resolve`. A change, or an identity that can no longer be taken, means no spawn; it is handled as
    /// a change after the call is (LOG3, quarantine, LOG6, M5, LOG18 `replay=lost`), and the call throws the quarantine's
    /// refusal. For an `init` or a `clone` the no-location rule governs (`target`), the entry it accepted is checked again:
    /// `<cwd>/.git` still absent, the clone's destination still absent below a real directory. Called by the three spawn
    /// paths right before they spawn, and by the LFS step right before git-lfs.
    private func checkBeforeSpawn(
        after: HostGitAfterCall, cwd: String, cleanup: @Sendable () -> Void, target: HostGitNoLocationTarget = .none
    ) throws {
        #if DEBUG
        HostGitTestHooks.beforeSpawnCheck?(after.verb)
        #endif
        var heldCallChecked = false
        #if !os(Windows)
        // Round 6e: a call of `run(_:inHeld:…)`: its path still names the held folder, and its work-tree rule holds.
        if let call = HostGitHeldCall.current, HostPathBytes.same(call.directory.path, cwd),
           HostGitArgs.afterVerb(call.arguments) == after.arguments,
           HostGitArgs.verbIndex(call.arguments).map({ call.arguments[$0] }) == after.verb
        {
            try Self.checkHeldCall(call, after: after, cwd: cwd)
            heldCallChecked = true
        }
        #endif
        _ = heldCallChecked
        switch HostGitNoLocationRule.changedBeforeSpawn(target) {
        case .unchanged:
            break
        case .entryAppeared:
            let logVerb = HostGitArgs.logVerb(after.verb)
            HostGitRunnerLog.refused(hash: "-", verb: logVerb, code: HostGitRunnerLog.code(.pointerMismatch))
            HostGitRunnerLog.postLocationNotice(.pointerMismatch, commonDirectory: nil, workTree: cwd, verb: logVerb)
            throw HostGitRefusal.location(.pointerMismatch, repositoryHash: HostGitRefusal.routeKey(forWorkTree: cwd))
        case .replaced:
            // Round 6d (delta review 7, F2): a folder the walk passed is no longer the same folder (swapped for a link,
            // or renamed and replaced): the would-be repository is quarantined and nothing is spawned.
            throw Self.recordSetupReplaced(target)
        }
        #if DEBUG
        // Round 6e: also after a passing held-call check (`run(_:inHeld:…)`), so a test can swap a folder at the moment
        // git is about to start by descriptor.
        if target != .none || heldCallChecked { HostGitTestHooks.afterSetupCheck?(after.verb) }
        #endif
        guard let location = after.location, let identity = after.identity else { return }
        let change = HostGitLocationResolver.change(after: location, since: identity)
            ?? (HostGitLocationResolver.identity(of: location) == nil ? .commonIdentity : nil)
        guard let change else { return }
        Self.recordLocationChange(
            change, location: location, commonIdentity: identity.common, verb: after.verb, cleanup: cleanup)
        throw HostGitRefusal.quarantined(
            repositoryHash: HostGitNotices.repositoryHash(commonDirectory: location.commonDirectory))
    }

    /// A changed location (3.5.4), before or after the spawn: LOG3, quarantine and LOG6, M5, the cleanup (the journal entry
    /// cleared, the lock released), then LOG18 with the replay lost.
    private static func recordLocationChange(
        _ change: HostGitLocationChange, location: HostGitLocation, commonIdentity: SessionFileOpen.Identity,
        verb: String, cleanup: @Sendable () -> Void
    ) {
        let hash = HostGitNotices.repositoryHash(commonDirectory: location.commonDirectory)
        let key = HostGitProfile.repositoryKey(commonDirectory: location.commonDirectory)
        let logVerb = HostGitArgs.logVerb(verb)
        HostGitNotices.log(
            "hostgit.location.changed repo=\(hash) verb=\(logVerb) what=\(change.rawValue)", dedupeKey: nil)
        // By the path key and by the baseline identity of C (D7): the repository the call was checked against, never the
        // folder now at the path (which may be the agent's).
        HostGitQuarantine.add(
            repositoryHash: key, commonDirectory: location.commonDirectory, commonIdentity: commonIdentity)
        HostGitNotices.log("hostgit.quarantine repo=\(hash) cause=location", dedupeKey: nil)
        HostGitRunnerLog.post(
            .identityChanged, location: location, workTree: location.workTree, verb: logVerb, detail: change.rawValue)
        cleanup()   // clears the journal entry and releases the lock
        HostGitRunnerLog.after(
            hash: hash, verb: logVerb, replayed: 0, replay: "lost", fixed: 0, links: "ok", head: "ok")
    }

    /// After an `init` or a `clone` the no-location rule governed (`status` nil when the child was killed): what git made
    /// must be what an honest call makes.
    /// - First (round 6d, delta review 7 F2): the folder git wrote into is walked again from `/` by descriptor, without
    ///   following a link, and every folder's identity compared with the walk before the spawn. A difference means git may
    ///   have written somewhere else: the would-be repository is quarantined, M31 is posted, and the call throws
    ///   `setupDestinationReplaced`, so its result is never used. (The write itself during the call is the known race;
    ///   this makes sure it is reported.)
    /// - `init`: `<folder>/.git` a real directory, without a `commondir` file, without a link among its children or their
    ///   children (`HostGitDirectoryScan.planted`, by descriptor of the folder the walk opened, never following a link). A
    ///   `.git` missing after an `init` that exited 0 is a change too (delta review 5, SF1).
    /// - `clone`: the destination a real directory (or missing after a failed clone, which git removes), and its `.git`
    ///   checked as `init`'s, each through descriptors from the walk.
    /// A change below the folder is handled as a planted entry found after a call: LOG3 (`what=commondir` for a `.git` that
    /// is not a directory or holds `commondir`, `common-identity` for one missing or no longer openable, `child-identity`
    /// for a link inside it, `worktree-identity` for a clone destination that is not a directory), the would-be repository
    /// quarantined (keyed by the path its common directory has: `<folder>/.git`, `<destination>/.git`, the key the
    /// resolver will give it), LOG6 and M5. Nothing for any other call.
    private func finishNoLocationAfterCall(
        _ target: HostGitNoLocationTarget, cwd: String, status: Int32?
    ) throws {
        let succeeded = status == 0
        switch target {
        case .none:
            return
        case .initialise(let folder, let chain, let held, let stage):
            let gitDirectory = HostGitArgs.join(folder, ".git")
            #if os(Windows)
            _ = chain
            _ = held
            _ = stage
            guard let change = HostGitNoLocationRule.plantedAfterCall(gitDirectory: gitDirectory, succeeded: succeeded)
            else { return }
            #else
            if let stage, let held {
                try Self.finishStagedInit(
                    target, folder: folder, chain: chain, held: held, stage: stage, cwd: cwd, succeeded: succeeded)
                return
            }
            // Round 6e: git ran in the held folder. The walk from `/` is a second line: it tells whether the PATH the
            // caller will use still leads to that folder (a swap since the open did not move git's writes, but the
            // result at the path would not be what git made). `.git` is then inspected through the HELD descriptor.
            guard let opened = HostGitFolderWalk.open(folder) else { throw Self.recordSetupReplaced(target, afterCall: true) }
            defer { HostGitDescriptorFiles.close(opened.descriptor) }
            guard opened.chain == chain else { throw Self.recordSetupReplaced(target, afterCall: true) }
            guard let change = HostGitNoLocationRule.plantedAfterCall(
                      named: ".git", in: held?.descriptor ?? opened.descriptor, succeeded: succeeded)
            else { return }
            #endif
            Self.recordNoLocationChange(change, repositoryDirectory: gitDirectory, verb: "init", workTree: cwd)
            // Round 6g (review RA, RA6f-7 d; H3-D124 revised): the in-place init (another volume than the staging
            // folder, or Windows) never hands back a result with a change either: M31 after the call, as the staged init.
            throw Self.recordSetupReplaced(target, afterCall: true)
        case .clone(let parent, let name, let chain, let held, let made, let stage):
            let destination = HostGitArgs.join(parent, name)
            let gitDirectory = HostGitArgs.join(destination, ".git")
            let change: HostGitLocationChange?
            #if os(Windows)
            _ = chain
            _ = held
            _ = made
            _ = stage
            switch HostGitNoLocationRule.entry(destination) {
            case .missing: change = succeeded ? .workTreeIdentity : nil
            case .other: change = .workTreeIdentity
            case .directory: change = HostGitNoLocationRule.plantedAfterCall(gitDirectory: gitDirectory, succeeded: succeeded)
            }
            #else
            if let stage, let held {
                try Self.finishStagedClone(
                    target, parent: parent, name: name, chain: chain, held: held, stage: stage, placeholder: made,
                    succeeded: succeeded)
                return
            }
            guard let opened = HostGitFolderWalk.open(parent) else { throw Self.recordSetupReplaced(target, afterCall: true) }
            defer { HostGitDescriptorFiles.close(opened.descriptor) }
            guard opened.chain == chain else { throw Self.recordSetupReplaced(target, afterCall: true) }
            if let made {
                // Round 6e: git cloned into the app's own folder `made`, by descriptor. `<name>` must still be that
                // folder (device and inode), or the path leads elsewhere (`worktree-identity`). Its `.git` is inspected
                // through `made`'s descriptor. A failed clone leaves `made` empty, and releasing the target removes it,
                // as git removed a destination it made itself.
                let parentDescriptor = held?.descriptor ?? opened.descriptor
                if HostGitFolderWalk.kind(name, in: parentDescriptor) == .directory,
                   let current = try? HostGitDescriptorFiles.openDirectory(named: name, in: parentDescriptor)
                {
                    let same = SessionFileOpen.identity(ofDescriptor: current) == made.identity
                    HostGitDescriptorFiles.close(current)
                    change = same
                        ? HostGitNoLocationRule.plantedAfterCall(named: ".git", in: made.descriptor, succeeded: succeeded)
                        : .workTreeIdentity
                } else {
                    change = .workTreeIdentity
                }
            } else {
                switch HostGitFolderWalk.kind(name, in: opened.descriptor) {
                case .missing:
                    change = succeeded ? .workTreeIdentity : nil
                case .other:
                    change = .workTreeIdentity
                case .directory:
                    if let cloned = try? HostGitDescriptorFiles.openDirectory(named: name, in: opened.descriptor) {
                        defer { HostGitDescriptorFiles.close(cloned) }
                        change = HostGitNoLocationRule.plantedAfterCall(named: ".git", in: cloned, succeeded: succeeded)
                    } else {
                        change = .workTreeIdentity
                    }
                }
            }
            #endif
            guard let change else { return }
            Self.recordNoLocationChange(change, repositoryDirectory: gitDirectory, verb: "clone", workTree: destination)
            // Round 6f (review RA, S3-1): the result of a clone with a change is never handed back: recorded above, then
            // M31 (`setupDestinationReplaced(.clone, …)`, after the call) is thrown. (Round 6e recorded a
            // `worktree-identity` change and returned git's result.)
            throw Self.recordSetupReplaced(target, afterCall: true)
        }
    }

    #if !os(Windows)
    /// Round 6f (review RA, S2-1; H3-D124): the after-call of an `init` git ran in the staging call folder.
    /// - Failed or killed: the call folder is removed; nothing reached `folder`, nothing is recorded.
    /// - Exit 0: the staged `.git` is checked (`plantedAfterCall`, through the call folder's descriptor); a change is
    ///   recorded (LOG3, quarantine, M5), the call folder removed, and M31 thrown. Then the hook, then ONE no-replace
    ///   rename of `.git` into the held folder: an entry already there (`EEXIST`) removes the call folder and throws M31;
    ///   the entry there stays as it is. Round 6g (RA6f-3): any errno that does not say "something is at the name"
    ///   removes the call folder and is a plain failure (`GitError.commandFailed`, no record, no quarantine, LOG2
    ///   `code=staging`). Then the walk of `folder` (today's: a path that no longer
    ///   leads to the held folder throws M31; the `.git` stays in the held folder, which is the user's), and `<folder>/.git`
    ///   must be the moved folder (device and inode), else it is removed through the held descriptor (only while it is
    ///   that folder) and M31 thrown.
    /// The call folder, empty after the move, goes when the target is released (`HostGitHeldDirectory`'s `deinit`).
    private static func finishStagedInit(
        _ target: HostGitNoLocationTarget, folder: String, chain: [SessionFileOpen.Identity], held: HostGitHeldDirectory,
        stage: HostGitStage, cwd: String, succeeded: Bool
    ) throws {
        let verb = HostGitSetupVerb.initialise.rawValue
        guard succeeded else {
            stage.removeCall(verb: verb)
            return
        }
        let gitDirectory = HostGitArgs.join(folder, ".git")
        if let change = HostGitNoLocationRule.plantedAfterCall(named: ".git", in: stage.call.descriptor, succeeded: true) {
            recordNoLocationChange(change, repositoryDirectory: gitDirectory, verb: verb, workTree: cwd)
            stage.removeCall(verb: verb)
            throw recordSetupReplaced(target, afterCall: true)
        }
        guard let made = stage.call.childFolderIdentity(".git") else {
            stage.removeCall(verb: verb)
            throw recordSetupReplaced(target, afterCall: true)
        }
        #if DEBUG
        HostGitTestHooks.beforeSetupMove?(gitDirectory)
        #endif
        do {
            try HostGitDescriptorFiles.renameExclusive(
                named: ".git", in: stage.call.descriptor, to: ".git", in: held.descriptor)
        } catch {
            stage.removeCall(verb: verb)
            // Round 6g (review RA, RA6f-3): only "something is at the name" is M31; any other errno a plain failure.
            if let plain = movePlainFailure(error, verb: .initialise) { throw plain }
            throw recordSetupReplaced(target, afterCall: true)
        }
        guard let opened = HostGitFolderWalk.open(folder) else { throw recordSetupReplaced(target, afterCall: true) }
        defer { HostGitDescriptorFiles.close(opened.descriptor) }
        guard opened.chain == chain else { throw recordSetupReplaced(target, afterCall: true) }
        guard held.childFolderIdentity(".git") == made else {
            _ = try? HostGitDescriptorFiles.removeTree(named: ".git", in: held.descriptor, expected: made)
            throw recordSetupReplaced(target, afterCall: true)
        }
    }

    /// Round 6f (review RA, S1-1 and S3-1; H3-D124): the after-call of a clone git ran in the staging call folder.
    /// - Failed or killed: the call folder (whatever git left in it) is removed; nothing reached the parent, nothing is
    ///   recorded (git removes a destination it made itself, so the caller sees what plain git leaves).
    /// - Exit 0: the clone's `.git` is checked in the call folder (`plantedAfterCall`); a change is recorded (LOG3,
    ///   quarantine, M5), the call folder removed, and M31 thrown. Then the hook, then ONE rename of the call folder onto
    ///   `<name>` in the held parent. Round 6g (review RA, RA6f-1; H3-D124 revised): `<name>` holds the placeholder the
    ///   app reserved before git ran, and the rename is a plain one (`renameReplacingEmptyDirectory`), which the kernel
    ///   allows only onto an EMPTY folder: the placeholder, or an empty folder an agent swapped in for it (nothing of
    ///   anyone's is lost). A filled folder, a file or a link at the name fails the rename and nothing moves: "something
    ///   is at the name" (`EEXIST`, `ENOTEMPTY`, `ENOTDIR`, `EISDIR`, `ELOOP`, `ESTALE`) removes the call folder and throws
    ///   M31 (recorded, quarantined), the entry there left as it is; any other errno (RA6f-3) removes the call folder and
    ///   is a plain failure (`GitError.commandFailed`, `setupMoveFailedStderr`, no record, no quarantine, LOG2
    ///   `code=staging`). Then the walk of `parent`: its chain must be the recorded one and `<name>` in the held parent
    ///   the moved folder (device and inode); otherwise the moved clone is removed through the held parent (only while
    ///   `<name>` is that folder, `removeTree(named:in:expected:)`) and M31 thrown, so the caller's path never leads to a
    ///   result that is not the clone, and nothing of the clone is left behind.
    /// The placeholder, when the clone did not replace it, is removed when the target is released, only while it is
    /// still that folder and empty (`HostGitHeldDirectory`'s `deinit`).
    /// Round 6h (review X, X6g-4; H3-D164): the placeholder is mode 0500 (`prepareHardened`). Should the kernel refuse to
    /// replace such a folder (`EACCES` or `EPERM`; Mac fact MF-5), `placeholder` (held) is set to 0700 through its
    /// descriptor and the move tried ONCE more; a second failure goes through the errno classes below as any. An agent
    /// that swapped in its own folder meanwhile gets nothing from this: only the app's own held folder changes mode.
    private static func finishStagedClone(
        _ target: HostGitNoLocationTarget, parent: String, name: String, chain: [SessionFileOpen.Identity],
        held: HostGitHeldDirectory, stage: HostGitStage, placeholder: HostGitHeldDirectory?, succeeded: Bool
    ) throws {
        let verb = HostGitSetupVerb.clone.rawValue
        guard succeeded else {
            stage.removeCall(verb: verb)
            return
        }
        let destination = HostGitArgs.join(parent, name)
        if let change = HostGitNoLocationRule.plantedAfterCall(named: ".git", in: stage.call.descriptor, succeeded: true) {
            recordNoLocationChange(
                change, repositoryDirectory: HostGitArgs.join(destination, ".git"), verb: verb, workTree: destination)
            stage.removeCall(verb: verb)
            throw recordSetupReplaced(target, afterCall: true)
        }
        #if DEBUG
        HostGitTestHooks.beforeSetupMove?(destination)
        #endif
        do {
            do {
                try HostGitDescriptorFiles.renameReplacingEmptyDirectory(
                    named: stage.name, in: stage.root.descriptor, to: name, in: held.descriptor)
            } catch let failure as SessionFileOpen.Failure
                where (failure.code == EACCES || failure.code == EPERM) && placeholder != nil
            {
                // Round 6h (X6g-4): the 0500 placeholder refused; once more at 0700.
                if let placeholder { _ = fchmod(placeholder.descriptor, 0o700) }
                HostGitNotices.log("hostgit.setup.placeholder verb=clone retry=1", dedupeKey: nil)
                try HostGitDescriptorFiles.renameReplacingEmptyDirectory(
                    named: stage.name, in: stage.root.descriptor, to: name, in: held.descriptor)
            }
        } catch {
            stage.removeCall(verb: verb)
            if let plain = movePlainFailure(error, verb: .clone) { throw plain }
            throw recordSetupReplaced(target, afterCall: true)
        }
        var intact = false
        if let opened = HostGitFolderWalk.open(parent) {
            intact = opened.chain == chain && held.childFolderIdentity(name) == stage.call.identity
            HostGitDescriptorFiles.close(opened.descriptor)
        }
        guard intact else {
            let removed = try? HostGitDescriptorFiles.removeTree(
                named: name, in: held.descriptor, expected: stage.call.identity)
            if removed == nil {
                HostGitNotices.log("hostgit.setup.staging verb=\(verb) leftover=1", dedupeKey: nil)
            }
            throw recordSetupReplaced(target, afterCall: true)
        }
    }

    /// Round 6g (review RA, RA6f-3; H3-D124 revised): the errnos of a staged set-up's move that say "something is at the
    /// name" (a filled folder, a file, a link, a folder swapped meanwhile): M31.
    private static let moveNameTakenCodes: Set<Int32> = [EEXIST, ENOTEMPTY, ENOTDIR, EISDIR, ELOOP, ESTALE]

    /// Round 6g (RA6f-3): nil when the move's `error` says the name is taken (the caller throws M31); otherwise LOG2
    /// `code=staging` and the plain failure to throw (no record, no quarantine), with `setupMoveFailedStderr`.
    private static func movePlainFailure(_ error: Error, verb: HostGitSetupVerb) -> GitError? {
        let code = (error as? SessionFileOpen.Failure)?.code ?? EIO
        if moveNameTakenCodes.contains(code) { return nil }
        HostGitRunnerLog.refused(hash: "-", verb: verb.rawValue, code: "staging")
        return GitError.commandFailed(
            command: "git \(verb.rawValue)", status: 128,
            stderr: HostGitRefusal.setupMoveFailedStderr(verb: verb, code: code))
    }
    #endif

    /// LOG3, the quarantine of the would-be repository and LOG6, M5: a planted entry found after a call with no location.
    private static func recordNoLocationChange(
        _ change: HostGitLocationChange, repositoryDirectory: String, verb: String, workTree: String
    ) {
        let hash = HostGitNotices.repositoryHash(commonDirectory: repositoryDirectory)
        HostGitNotices.log(
            "hostgit.location.changed repo=\(hash) verb=\(verb) what=\(change.rawValue)", dedupeKey: nil)
        // No baseline exists for a would-be repository: C's identity as found now (D7).
        HostGitQuarantine.add(
            repositoryHash: HostGitProfile.repositoryKey(commonDirectory: repositoryDirectory),
            commonDirectory: repositoryDirectory)
        HostGitNotices.log("hostgit.quarantine repo=\(hash) cause=location", dedupeKey: nil)
        // Round 6d (delta review 9): the change's code and the real verb (`init` or `clone`).
        HostGitRunnerLog.post(.identityChanged, location: nil, workTree: workTree, verb: verb, detail: change.rawValue)
    }

    /// Round 6d (delta review 7, F2): a folder the `init` or `clone` walk passed was replaced, before the spawn or during
    /// the call. LOG3 (`what=worktree-identity`), the would-be repository quarantined by its path key (so a later `init` or
    /// `clone` there is refused before git runs: F4), LOG6, M31 (`setupReplaced`, verb `init` or `clone`). Returns the
    /// refusal to throw: nothing is spawned, or the result of the call is not used. Round 6e (review A1, S3-3): `afterCall`
    /// false (the default: the check right before the spawn) gives M31's before-spawn wording (git never ran; notice
    /// detail `before-spawn`, refusal `beforeSpawn: true`); the after-call walk passes true ("replaced while git ran").
    private static func recordSetupReplaced(_ target: HostGitNoLocationTarget, afterCall: Bool = false) -> HostGitRefusal {
        let verb: HostGitSetupVerb
        let workTree: String
        switch target {
        case .none:
            verb = .initialise
            workTree = "-"
        case .initialise(let folder, _, _, _):
            verb = .initialise
            workTree = folder
        case .clone(let parent, let name, _, _, _, _):
            verb = .clone
            workTree = HostGitArgs.join(parent, name)
        }
        let gitDirectory = target.gitDirectory ?? HostGitArgs.join(workTree, ".git")
        let hash = HostGitNotices.repositoryHash(commonDirectory: gitDirectory)
        HostGitNotices.log(
            "hostgit.location.changed repo=\(hash) verb=\(verb.rawValue) "
                + "what=\(HostGitLocationChange.workTreeIdentity.rawValue)",
            dedupeKey: nil)
        HostGitQuarantine.add(
            repositoryHash: HostGitProfile.repositoryKey(commonDirectory: gitDirectory), commonDirectory: gitDirectory)
        HostGitNotices.log("hostgit.quarantine repo=\(hash) cause=location", dedupeKey: nil)
        HostGitRunnerLog.post(
            .setupReplaced, location: nil, workTree: workTree, verb: verb.rawValue,
            detail: afterCall ? nil : HostGitRefusal.setupBeforeSpawnDetail)
        return HostGitRefusal.setupDestinationReplaced(verb, repositoryHash: hash, beforeSpawn: !afterCall)
    }

    /// What `prepareHardened` accepted for a call with no location inside an agent-writable root, for the checks right
    /// before the spawn and after the call. Round 6d (delta review 7, F2): the folder git writes into (the walked working
    /// directory of an `init`, the walked parent of a clone's destination) with the identity (device, inode) of every
    /// folder from `/` to it, as `HostGitFolderWalk` found them right after the rule accepted the call.
    ///
    /// Round 6e: the walk's last descriptor is kept (`held`): the folder an `init` runs in, the parent of a clone's
    /// destination. For a clone, `destination` is the folder the app made inside that parent with `mkdirat` once the call
    /// passed every gate (`prepareHardened`), nil before. git starts in `held` (init) or `destination` (clone) by
    /// descriptor (`spawnDirectory`). The target owns these references; the descriptors are closed when the last copy of
    /// the target is gone. That is when the spawn path that holds `prepared` returns or throws, after the child has
    /// exited and after `finishNoLocationAfterCall`, or at once when `prepareHardened` throws. On Windows nothing is held
    /// (nil): the checks by path stand.
    ///
    /// Round 6f (review RA, S1-1 and S2-1; H3-D124): `stage`, when set, is the app's own call folder in
    /// `<realpath(data root)>/host-git/staging` (`HostGitSetupStaging`), outside every agent-writable root. git starts
    /// there instead (`spawnDirectory`), and `finishNoLocationAfterCall` moves what it made into the held folder by one
    /// rename that never replaces an entry. `gitDirectory` stays the FINAL `<folder>/.git` or `<parent>/<name>/.git` (the
    /// quarantine's key).
    ///
    /// Round 6g (review RA, RA6f-1; H3-D124 revised): a staged clone's `destination` is the placeholder, an empty folder
    /// made exclusively at `<name>` in the held parent before git runs (the name is reserved); git still starts in the
    /// staging call folder (`spawnDirectory` prefers `stage`), and the finished clone replaces the placeholder by one
    /// plain rename that succeeds only onto an EMPTY folder.
    private enum HostGitNoLocationTarget: Sendable, Equatable {
        case none
        /// `init`: `<folder>/.git`, absent when accepted.
        case initialise(
            folder: String, chain: [SessionFileOpen.Identity], held: HostGitHeldDirectory?, stage: HostGitStage?)
        /// `clone`: `<parent>/<name>`, absent when accepted; then the app's own empty folder (`destination`), or (round
        /// 6f) the staged call folder (`stage`); round 6g: a staged clone has both (`destination` is the placeholder).
        case clone(
            parent: String, name: String, chain: [SessionFileOpen.Identity], held: HostGitHeldDirectory?,
            destination: HostGitHeldDirectory?, stage: HostGitStage?)

        /// The would-be repository's common directory (`<folder>/.git`, `<parent>/<name>/.git`); nil for `.none`.
        var gitDirectory: String? {
            switch self {
            case .none: return nil
            case .initialise(let folder, _, _, _): return HostGitArgs.join(folder, ".git")
            case .clone(let parent, let name, _, _, _, _): return HostGitArgs.join(HostGitArgs.join(parent, name), ".git")
            }
        }

        /// Round 6e: the folder git is started in, by descriptor: the `init`'s folder, the clone's destination. Round 6f:
        /// the staged call folder when there is one.
        var spawnDirectory: HostGitHeldDirectory? {
            switch self {
            case .none: return nil
            case .initialise(_, _, let held, let stage): return stage?.call ?? held
            case .clone(_, _, _, _, let destination, let stage): return stage?.call ?? destination
            }
        }
    }

    /// Round 6f (review RA, S1-1; H3-D124): the staging of one `init` or `clone`: the held staging root and the call
    /// folder the app made in it (`<pid>-<uuid>`), held. Equal by the identity of the held objects.
    private struct HostGitStage: Sendable, Equatable {
        let root: HostGitHeldDirectory
        let call: HostGitHeldDirectory
        /// The call folder's name in `root`.
        let name: String
        #if !os(Windows)
        /// Round 6h (review X, X6g-6 (b)): a staged clone's placeholder record (`<name>.placeholder` in `root`); nil for
        /// an `init`, and when the record could not be written (logged; the clone goes on).
        var record: HostGitPlaceholderRecord? = nil
        #endif

        #if !os(Windows)
        /// Removes the call folder and everything in it, through the root's descriptor and only while `name` is still
        /// that folder. One log line when it cannot (the next launch's sweep takes it).
        func removeCall(verb: String) {
            do {
                _ = try HostGitDescriptorFiles.removeTree(named: name, in: root.descriptor, expected: call.identity)
            } catch {
                HostGitNotices.log("hostgit.setup.staging verb=\(verb) leftover=1", dedupeKey: nil)
            }
        }
        #endif
    }

    #if !os(Windows)
    /// Round 6h (review X, X6g-6 (b); H3-D164): the record of a staged clone's placeholder, a file `<call>.placeholder`
    /// in the staging folder BESIDE the call folder (not inside it: git clones into the call folder as `.`, which must be
    /// empty, and the call folder itself becomes the clone). It holds the placeholder's parent path, its name and its
    /// identity (`Contents`, JSON, at most `limit` bytes, mode 0600, written by descriptor). The object owns the record:
    /// when the staged call is over (the last reference to its target goes), it removes the placeholder, only while it is
    /// still that folder and EMPTY (`HostGitSetupStaging.reclaimPlaceholder`), and THEN the record; a crash in between
    /// leaves a record whose placeholder is gone, never a placeholder without its record. A process that dies before that
    /// leaves both, and the launch sweep reclaims the placeholder from the record (`HostGitSetupStaging.sweepOnce`), never
    /// by its name or by its being empty alone. A finished clone renamed onto the name carries the call folder's identity,
    /// not the placeholder's, so it is never taken.
    private final class HostGitPlaceholderRecord: Sendable, Equatable {
        /// The record's name in the staging folder: `<call folder's name>` + this.
        static let suffix = ".placeholder"
        /// The most the sweep reads of a record.
        static let limit = 4096

        /// What a record holds.
        struct Contents: Codable, Equatable {
            /// The held parent's absolute, link-free path (the no-location rule's walked path).
            let parent: String
            /// The placeholder's name in it (one component).
            let name: String
            let device: UInt64
            let inode: UInt64
        }

        private let root: HostGitHeldDirectory
        private let fileName: String
        private let parent: HostGitHeldDirectory
        private let name: String
        private let identity: SessionFileOpen.Identity

        private init(
            root: HostGitHeldDirectory, fileName: String, parent: HostGitHeldDirectory, name: String,
            identity: SessionFileOpen.Identity
        ) {
            self.root = root
            self.fileName = fileName
            self.parent = parent
            self.name = name
            self.identity = identity
        }

        static func == (left: HostGitPlaceholderRecord, right: HostGitPlaceholderRecord) -> Bool {
            left === right
        }

        /// Writes the record of `placeholder` (the folder `name` made in `held`, whose path is `parent`) beside `stage`'s
        /// call folder. nil, with LOG `hostgit.staging.record failed=1`, when it cannot be written: the clone goes on (the
        /// placeholder is then removed at the end of the call as before, but not after a crash).
        static func write(
            stage: HostGitStage, parent: String, name: String, held: HostGitHeldDirectory,
            placeholder: HostGitHeldDirectory
        ) -> HostGitPlaceholderRecord? {
            let fileName = stage.name + suffix
            let contents = Contents(
                parent: parent, name: name, device: placeholder.identity.device, inode: placeholder.identity.inode)
            do {
                let data = try JSONEncoder().encode(contents)
                guard data.count <= limit else { throw SessionFileOpen.Failure(code: EFBIG) }
                try HostGitDescriptorFiles.replaceFile(
                    named: fileName, in: stage.root.descriptor, contents: data, newFileMode: 0o600)
            } catch {
                HostGitNotices.log("hostgit.staging.record failed=1", dedupeKey: nil)
                return nil
            }
            return HostGitPlaceholderRecord(
                root: stage.root, fileName: fileName, parent: held, name: name, identity: placeholder.identity)
        }

        deinit {
            _ = HostGitSetupStaging.reclaimPlaceholder(named: name, in: parent.descriptor, expected: identity)
            if let kernel = HostPathBytes.kernelPath(fileName) { _ = unlinkat(root.descriptor, kernel, 0) }
        }
    }
    #endif

    /// Round 6f (review RA, S1-1 and S2-1; H3-D124): the app's staging folder for the `init` and `clone` calls the
    /// no-location rule governs: `<realpath(data root)>/host-git/staging`. Only the data root itself is resolved (links
    /// above it are the user's); the rest is opened by a walk that follows no link, made 0700 where missing. The convert
    /// heartbeat (AppStore) watches this same path: keep the rule exactly so.
    enum HostGitSetupStaging {
        /// Why `root(trust:)` refused.
        enum Failure: Error, Equatable {
            /// The staging folder lies inside an agent-writable root (refused as `.dataRootExposed`).
            case insideRoot
            /// It could not be made, opened, or is not this user's (refused as `.buildFailed`).
            case unavailable
        }

        #if !os(Windows)
        /// The staging folder's path; nil when the data root does not resolve.
        static func path(dataRoot: URL = NucleicPaths.dataRoot) -> String? {
            guard let data = HostGitPaths.realPath(dataRoot.path) else { return nil }
            return HostGitArgs.join(HostGitArgs.join(data, "host-git"), "staging")
        }

        /// The staging folder, held: refused inside an agent-writable root; made (0700) when missing; this user's own,
        /// with no access for group or others (set to 0700 when it had any). Once per process and staging folder, the
        /// call folders of processes that no longer run are removed (`sweepOnce`). `creating: false` (the launch sweep):
        /// a missing staging folder is not made (`unavailable`).
        static func root(
            trust: HostGitTrustSnapshot, dataRoot: URL = NucleicPaths.dataRoot, creating: Bool = true
        ) throws -> HostGitHeldDirectory {
            guard let path = path(dataRoot: dataRoot) else { throw Failure.unavailable }
            if isInsideRoot(trust: trust, dataRoot: dataRoot) { throw Failure.insideRoot }
            let root: HostGitHeldDirectory
            do {
                root = try HostGitHeldDirectory.open(walking: path, creatingMode: creating ? 0o700 : nil)
            } catch {
                throw Failure.unavailable
            }
            var info = stat()
            guard fstat(root.descriptor, &info) == 0, info.st_uid == getuid() else { throw Failure.unavailable }
            if (info.st_mode & 0o077) != 0, fchmod(root.descriptor, 0o700) != 0 { throw Failure.unavailable }
            sweepOnce(root)
            return root
        }

        /// Round 6i (SP-S16, H3-D187): whether the staging folder lies inside an agent-writable root, asked with the
        /// data root's LEXICAL spelling and with its `realpath` spelling (`path(dataRoot:)`), each through
        /// `AgentWritableFolders.contains` (every spelling of each, the `/private` twins included; a spelling it cannot
        /// make counts as inside). Round 6h asked the `realpath` spelling alone: a root given as `/var/…` (or as a link)
        /// held a data root whose `realpath` is `/private/var/…` (or the link's target) without the check seeing it.
        static func isInsideRoot(trust: HostGitTrustSnapshot, dataRoot: URL) -> Bool {
            let lexical = HostGitArgs.join(HostGitArgs.join(dataRoot.path, "host-git"), "staging")
            if AgentWritableFolders.contains(lexical, trust: trust) { return true }
            guard let resolved = path(dataRoot: dataRoot) else { return true }
            return AgentWritableFolders.contains(resolved, trust: trust)
        }

        /// Whether the two held folders lie on one device (a rename between them can succeed). DEBUG: the task-local
        /// `HostGitTestHooks.sameDeviceOverride` answers instead when set.
        static func sameDevice(_ first: HostGitHeldDirectory, _ second: HostGitHeldDirectory) -> Bool {
            #if DEBUG
            if let forced = HostGitTestHooks.sameDeviceOverride { return forced }
            #endif
            return first.identity.device == second.identity.device
        }

        /// A call folder's name: `<pid>-<uuid>`.
        static func callName() -> String {
            "\(getpid())-\(UUID().uuidString)"
        }

        private static let swept = HostGitSweptStagingRoots()

        /// Removes, through the root's descriptor, the entries `<pid>-…` whose process is gone (`kill(pid, 0)` answers
        /// `ESRCH`): what a crash or a kill of an earlier app process left. This process's own folders, and those of a
        /// process still running, stay. Once per process and staging folder path.
        /// Round 6h (review X, X6g-6 (b); H3-D164): such an entry that is a placeholder record (`<call>.placeholder`,
        /// `HostGitPlaceholderRecord`) is read first (a regular file of at most 4 KiB, by descriptor), its parent opened
        /// by a walk from `/` that follows no link, and the recorded name removed there only while it is a directory with
        /// the recorded identity and EMPTY (`reclaimPlaceholder`); then the record goes. A record whose parent cannot be
        /// opened is kept with everything (a later launch tries again). One log line per record:
        /// `hostgit.staging.placeholder removed=1`, or `kept=1 reason=<missing|other|not-empty|parent|record>`.
        private static func sweepOnce(_ root: HostGitHeldDirectory) {
            guard swept.claim(root.path) else { return }
            let own = getpid()
            for name in HostGitDirectoryScan.names(in: root.descriptor, path: root.path) {
                guard let dash = name.firstIndex(of: "-"), let pid = Int32(name[..<dash]), pid > 0, pid != own
                else { continue }
                guard kill(pid, 0) == -1, errno == ESRCH else { continue }
                if isPlaceholderRecord(name) {
                    let kept = placeholderFromRecord(named: name, in: root)
                    HostGitNotices.log(
                        kept.map { "hostgit.staging.placeholder kept=1 reason=\($0)" }
                            ?? "hostgit.staging.placeholder removed=1",
                        dedupeKey: nil)
                    if kept == "parent" { continue }
                }
                try? HostGitDescriptorFiles.removeTree(named: name, in: root.descriptor)
            }
        }

        /// Round 6h: whether the staging entry `name` is a placeholder record (its last bytes are the suffix).
        private static func isPlaceholderRecord(_ name: String) -> Bool {
            let suffix = Array(HostGitPlaceholderRecord.suffix.utf8)
            let bytes = Array(name.utf8)
            return bytes.count > suffix.count && Array(bytes.suffix(suffix.count)) == suffix
        }

        /// Round 6h (X6g-6 (b)): the sweep's reclaim of one dead process's placeholder from its record `name` in `root`.
        /// nil when the placeholder was removed; otherwise why it was kept (`record`: the record is not a readable
        /// regular file of the expected form; `parent`: its parent cannot be opened link-free; or
        /// `reclaimPlaceholder`'s reason).
        private static func placeholderFromRecord(named name: String, in root: HostGitHeldDirectory) -> String? {
            guard let data = try? HostGitDescriptorFiles.readRegularFile(
                      named: name, in: root.descriptor, limit: HostGitPlaceholderRecord.limit),
                  let contents = try? JSONDecoder().decode(HostGitPlaceholderRecord.Contents.self, from: data),
                  HostPathBytes.isComponent(contents.name)
            else { return "record" }
            guard let parent = try? HostGitHeldDirectory.open(walking: contents.parent) else { return "parent" }
            return reclaimPlaceholder(
                named: contents.name, in: parent.descriptor,
                expected: SessionFileOpen.Identity(device: contents.device, inode: contents.inode))
        }

        /// Round 6h (review X, X6g-6 (b); H3-D164): removes the entry `name` of the folder open at `parent` only while it
        /// is a real directory (`fstatat … AT_SYMLINK_NOFOLLOW`) whose identity is `expected`, its opened descriptor
        /// (`O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK`) has that identity too, and it holds no entry; then
        /// `unlinkat(parent, name, AT_REMOVEDIR)`, which removes only an empty folder whatever happens meanwhile. Never by
        /// the name or by emptiness alone. nil when removed; otherwise `missing`, `other` (not a directory, or another
        /// one) or `not-empty`. Needs only the parent's write permission (a placeholder of mode 0500 included).
        static func reclaimPlaceholder(
            named name: String, in parent: Int32, expected: SessionFileOpen.Identity
        ) -> String? {
            guard HostPathBytes.isComponent(name), let kernel = HostPathBytes.kernelPath(name) else { return "other" }
            var info = stat()
            guard fstatat(parent, kernel, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                return errno == ENOENT ? "missing" : "other"
            }
            guard (info.st_mode & S_IFMT) == S_IFDIR, SessionFileOpen.Identity(info) == expected else { return "other" }
            let opened = openat(parent, kernel, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard opened >= 0 else { return "other" }
            let same = SessionFileOpen.identity(ofDescriptor: opened) == expected
            let empty = same && HostGitDescriptorFiles.isEmptyDirectory(opened)
            HostGitDescriptorFiles.close(opened)
            guard same else { return "other" }
            guard empty else { return "not-empty" }
            guard unlinkat(parent, kernel, AT_REMOVEDIR) == 0 else {
                switch errno {
                case ENOENT: return "missing"
                case ENOTEMPTY, EEXIST: return "not-empty"
                default: return "other"
                }
            }
            return nil
        }
        #endif
    }

    /// The staging folders swept in this process (`HostGitSetupStaging.sweepOnce`), by path.
    private final class HostGitSweptStagingRoots: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: Set<String> = []

        /// True the first time `path` is claimed.
        func claim(_ path: String) -> Bool {
            lock.withLock { paths.insert(path).inserted }
        }
    }

    /// Round 6d (delta review 7, F2): the identity of every folder on the way to `folder`. Opens `/`, then each component
    /// of `folder` (cut at the byte `/`) with `openat(… O_DIRECTORY | O_NOFOLLOW)`, so a link anywhere on the way fails the
    /// walk (the rule's paths are already link-free: links above a root are resolved by the resolver's walk), and records
    /// `fstat`'s device and inode of each descriptor. Comparing two walks finds a folder renamed away and replaced (by a
    /// link or by another folder) anywhere above the would-be `.git`, which a check by path follows without noticing.
    private enum HostGitFolderWalk {
        enum Kind: Equatable { case missing, directory, other }

        /// The descriptor of `folder` (the caller closes it) and the chain (`/` first); nil when `folder` is not an
        /// absolute, already normalised path or a component is not a real directory now.
        static func open(_ folder: String) -> (descriptor: Int32, chain: [SessionFileOpen.Identity])? {
            #if os(Windows)
            return nil
            #else
            // Already normalised (the rule's walked paths are): no `.`, `..` or empty component the kernel would read
            // otherwise than this cut.
            guard folder.utf8.first == HostPathBytes.slash, let parts = HostPathBytes.lexicalComponents(folder),
                  HostPathBytes.same(HostPathBytes.lexical(folder), folder)
            else { return nil }
            var current: Int32
            do {
                current = try HostGitDescriptorFiles.openDirectory("/", expected: nil)
            } catch {
                return nil
            }
            guard let root = SessionFileOpen.identity(ofDescriptor: current) else {
                HostGitDescriptorFiles.close(current)
                return nil
            }
            var chain = [root]
            for part in parts {
                guard HostPathBytes.isComponent(part),
                      let next = try? HostGitDescriptorFiles.openDirectory(named: part, in: current)
                else {
                    HostGitDescriptorFiles.close(current)
                    return nil
                }
                HostGitDescriptorFiles.close(current)
                current = next
                guard let identity = SessionFileOpen.identity(ofDescriptor: current) else {
                    HostGitDescriptorFiles.close(current)
                    return nil
                }
                chain.append(identity)
            }
            return (current, chain)
            #endif
        }

        /// The chain of `folder`, its descriptor closed; nil as `open`. On Windows the empty chain (no descriptor walk
        /// there; the checks by path stand).
        static func chain(_ folder: String) -> [SessionFileOpen.Identity]? {
            #if os(Windows)
            return []
            #else
            guard let opened = open(folder) else { return nil }
            HostGitDescriptorFiles.close(opened.descriptor)
            return opened.chain
            #endif
        }

        /// Round 6e: the walk of `open`, with its last descriptor KEPT, owned from here on by the returned
        /// `HostGitHeldDirectory` (closed when that is released). The chain is as `chain` gives it. nil as `open`. On
        /// Windows: no directory, the empty chain.
        static func held(_ folder: String) -> (directory: HostGitHeldDirectory?, chain: [SessionFileOpen.Identity])? {
            #if os(Windows)
            return (nil, [])
            #else
            guard let opened = open(folder) else { return nil }
            guard let last = opened.chain.last else {
                HostGitDescriptorFiles.close(opened.descriptor)
                return nil
            }
            return (HostGitHeldDirectory(adopting: opened.descriptor, path: folder, identity: last), opened.chain)
            #endif
        }

        #if !os(Windows)
        /// `fstatat(… AT_SYMLINK_NOFOLLOW)` of `name` in the directory open at `folder`: a link is `other`.
        static func kind(_ name: String, in folder: Int32) -> Kind {
            guard let kernel = HostPathBytes.kernelPath(name), HostPathBytes.isComponent(name) else { return .other }
            var info = stat()
            guard fstatat(folder, kernel, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                return errno == ENOENT ? .missing : .other
            }
            return (info.st_mode & S_IFMT) == S_IFDIR ? .directory : .other
        }
        #endif
    }

    /// Review 2's M3 and delta review 5's MF1, SF1 and N6 on the runner's side: what a call the resolver gives no location
    /// may do. The rule looks at the working directory AND at every directory the call names (an `init` or `clone`
    /// operand, `-C`, `--git-dir`, `--work-tree`, `--separate-git-dir`, `--template`, a caller's `GIT_DIR`,
    /// `GIT_WORK_TREE` or `GIT_COMMON_DIR`), each resolved against the working directory.
    /// - When none of them lies inside an agent-writable root, nothing changes.
    /// - `init` with the working directory inside a root: only the app's form (`-q`, `--quiet`, `-b <name>`,
    ///   `--initial-branch[=]<name>`, `--object-format[=]<f>`, `--ref-format[=]<f>`; no directory operand, no `--bare`, no
    ///   global option that moves the location, no `GIT_DIR`/`GIT_WORK_TREE`/`GIT_COMMON_DIR` of the caller's), and only
    ///   when `lstat` finds that `<cwd>/.git` does not exist: an existing `.git` of any kind is the agent's (git follows a
    ///   pointer file, a `commondir` file and links inside a `.git` directory). `GIT_DIR` is then set to `<cwd>/.git`.
    /// - `init` with the working directory outside every root that names a directory inside one: refused. The app's
    ///   `init` names its directory only by working directory.
    /// - `clone` whose working directory or destination lies inside a root: an explicit destination is required, resolved
    ///   against the working directory; its parent must be a real directory by the resolver's link-free walk and the
    ///   destination must not exist (`lstat`). No `--bare`, `--mirror`, `--separate-git-dir`, `--template`, global option
    ///   that moves the location, or caller location variable. git sets up no repository for `clone` and reads no `.git`
    ///   in its working directory.
    /// - Any other verb with the working directory inside a root gets the answer for "no repository".
    private enum HostGitNoLocationRule {
        enum Decision: Equatable {
            case outsideRoots
            /// `clone` into `<parent>/<name>`: `parent` walked link-free, `name` one component.
            case clone(parent: String, name: String)
            /// `init` in `folder` (the walked working directory), with `GIT_DIR=<folder>/.git`.
            case initialise(folder: String)
            case unsupportedInit
            case unsupportedClone
            case refused(HostGitLocationRefusal)
        }

        enum Entry: Equatable { case missing, directory, other }

        /// What `changedBeforeSpawn` found.
        enum BeforeSpawn: Equatable {
            case unchanged
            /// `<folder>/.git` or the clone's destination exists now (the check before round 6d).
            case entryAppeared
            /// A folder the walk passed is not the same folder any more (round 6d, delta review 7 F2).
            case replaced
        }

        /// Round 6d (review 10): paths are normalised by bytes (`HostPathBytes.lexical`, nil where the old normaliser
        /// clamped a `..` above `/`, which is refused), cut at the byte `/`, and compared by bytes.
        static func check(
            _ args: [String], cwd: String, callerEnvironment: [String: String], trust: HostGitTrustSnapshot
        ) -> Decision {
            guard let walked = HostGitLocationResolver.linkFreePath(cwd, trust: trust) else {
                return .refused(.pointerMismatch)
            }
            let cwdInside = trust.isInsideAgentWritableRoot(walked)
            guard let index = HostGitArgs.verbIndex(args) else {
                return cwdInside ? .refused(.noRepository) : .outsideRoots
            }
            let global = Array(args[..<index])
            let rest = Array(args[(index + 1)...])
            let movesLocation = global.contains {
                ["-C", "--git-dir", "--work-tree"].contains($0) || HostGitPaths.hasPrefix($0, "--git-dir=")
                    || HostGitPaths.hasPrefix($0, "--work-tree=")
            }
            let locationVariables = ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR"]
            let callerLocation = locationVariables.contains { !(callerEnvironment[$0] ?? "").isEmpty }
            // The directory git starts in after `-C`, and every other directory the call names, made absolute.
            guard let base = movedBase(global, cwd: walked) else { return .refused(.pointerMismatch) }
            var named = global.isEmpty ? [] : namedByGlobalOptions(global, base: base)
            if !HostPathBytes.same(base, walked) { named.append(base) }
            named += locationVariables.compactMap { callerEnvironment[$0] }.filter { !$0.isEmpty }
                .map { HostGitArgs.absolute($0, cwd: base) }

            switch args[index] {
            case "init":
                let parsed = InitArguments(rest)
                if !cwdInside {
                    let paths = named + parsed.paths.map { HostGitArgs.absolute($0, cwd: base) }
                    return paths.contains { isInside($0, trust: trust) } ? .unsupportedInit : .outsideRoots
                }
                guard !movesLocation, !callerLocation, parsed.isAppForm else { return .unsupportedInit }
                let gitDirectory = HostGitArgs.join(walked, ".git")
                guard entry(gitDirectory) == .missing else { return .refused(.pointerMismatch) }
                return .initialise(folder: walked)
            case "clone":
                let parsed = CloneArguments(rest)
                let paths = named + parsed.paths.map { HostGitArgs.absolute($0, cwd: base) }
                let destinationInside = parsed.possibleDestinations.contains {
                    // A destination the byte normaliser cannot read counts as inside (refused below).
                    guard let absolute = HostGitPaths.lexical(HostGitArgs.absolute($0, cwd: base)) else { return true }
                    return isInside(HostPathBytes.parent(absolute) ?? "/", trust: trust) || isInside(absolute, trust: trust)
                }
                guard cwdInside || destinationInside || paths.contains(where: { isInside($0, trust: trust) }) else {
                    return .outsideRoots
                }
                guard !movesLocation, !callerLocation, !parsed.movesRepository, let operand = parsed.destination else {
                    return .unsupportedClone
                }
                guard let destination = HostGitPaths.lexical(HostGitArgs.absolute(operand, cwd: base)),
                      let above = HostPathBytes.parent(destination)
                else { return .refused(.pointerMismatch) }
                let name = HostPathBytes.lastComponent(destination)
                guard HostPathBytes.isComponent(name) else { return .unsupportedClone }
                guard let parent = HostGitLocationResolver.linkFreePath(above, trust: trust),
                      entry(parent) == .directory
                else { return .refused(.pointerMismatch) }
                let target = HostGitArgs.join(parent, name)
                guard entry(target) == .missing else { return .refused(.pointerMismatch) }
                return .clone(parent: parent, name: name)
            default:
                return cwdInside ? .refused(.noRepository) : .outsideRoots
            }
        }

        /// Whether what the rule accepted changed by the time the spawn is due (`checkBeforeSpawn`): the folder walked
        /// again by descriptor and compared folder by folder (round 6d, F2), then the entry looked up in it.
        ///
        /// Round 6e: git no longer goes by these paths (it starts in the held folder by descriptor), so a swap found here
        /// would not move git's writes. The comparison stays as a second line, because the CALLER uses the path
        /// afterwards: a path that no longer leads to the held folder is refused before git runs, reported and
        /// quarantined (M31), as before. The entries are looked up through the HELD descriptors, which are what git
        /// will use:
        /// - `init`: `.git` absent in the held folder;
        /// - `clone`: `<name>` in the held parent is still the app's own destination (else `.replaced`), and that folder
        ///   is still empty (else `.entryAppeared`; git would refuse a non-empty `.` itself).
        ///
        /// Round 6f: for a staged call (`stage`), the same checks of the held folder or parent (its chain, `.git` or
        /// `<name>` still absent): git writes into the staging folder, but the result is moved here afterwards.
        /// Round 6g (RA6f-1): a staged clone has its placeholder as `made`, so it takes the `made` branch: `<name>` must
        /// still be the placeholder (else `.replaced`, M31) and empty (else `.entryAppeared`).
        static func changedBeforeSpawn(_ target: HostGitNoLocationTarget) -> BeforeSpawn {
            switch target {
            case .none:
                return .unchanged
            case .initialise(let folder, let chain, let held, _):
                #if os(Windows)
                _ = chain
                _ = held
                return entry(HostGitArgs.join(folder, ".git")) == .missing ? .unchanged : .entryAppeared
                #else
                guard let opened = HostGitFolderWalk.open(folder) else { return .replaced }
                defer { HostGitDescriptorFiles.close(opened.descriptor) }
                guard opened.chain == chain else { return .replaced }
                let inside = held?.descriptor ?? opened.descriptor
                return HostGitFolderWalk.kind(".git", in: inside) == .missing ? .unchanged : .entryAppeared
                #endif
            case .clone(let parent, let name, let chain, let held, let made, _):
                #if os(Windows)
                _ = chain
                _ = held
                _ = made
                guard entry(parent) == .directory else { return .replaced }
                return entry(HostGitArgs.join(parent, name)) == .missing ? .unchanged : .entryAppeared
                #else
                guard let opened = HostGitFolderWalk.open(parent) else { return .replaced }
                defer { HostGitDescriptorFiles.close(opened.descriptor) }
                guard opened.chain == chain else { return .replaced }
                guard let made else {
                    // Before round 6e (and the staged clone of round 6f, which round 6g gives a placeholder): `<name>`
                    // still absent in the parent.
                    return HostGitFolderWalk.kind(name, in: held?.descriptor ?? opened.descriptor) == .missing
                        ? .unchanged : .entryAppeared
                }
                let parentDescriptor = held?.descriptor ?? opened.descriptor
                guard HostGitFolderWalk.kind(name, in: parentDescriptor) == .directory,
                      let current = try? HostGitDescriptorFiles.openDirectory(named: name, in: parentDescriptor)
                else { return .replaced }
                let same = SessionFileOpen.identity(ofDescriptor: current) == made.identity
                HostGitDescriptorFiles.close(current)
                guard same else { return .replaced }
                return HostGitDescriptorFiles.isEmptyDirectory(made.descriptor) ? .unchanged : .entryAppeared
                #endif
            }
        }

        /// What git left at a `GIT_DIR` an `init` (or a clone) filled; nil when it is what an honest call leaves. By path
        /// (Windows only; elsewhere `plantedAfterCall(named:in:succeeded:)`).
        static func plantedAfterCall(gitDirectory: String, succeeded: Bool) -> HostGitLocationChange? {
            switch entry(gitDirectory) {
            case .missing: return succeeded ? .commonIdentity : nil
            case .other: return .commondir
            case .directory: return HostGitDirectoryScan.planted(gitDirectory)
            }
        }

        #if !os(Windows)
        /// The same for the entry `name` of the directory open at `folder` (round 6d, F2: through the descriptor the
        /// after-call walk opened, never by path).
        static func plantedAfterCall(named name: String, in folder: Int32, succeeded: Bool) -> HostGitLocationChange? {
            switch HostGitFolderWalk.kind(name, in: folder) {
            case .missing: return succeeded ? .commonIdentity : nil
            case .other: return .commondir
            case .directory:
                guard let gitDirectory = try? HostGitDescriptorFiles.openDirectory(named: name, in: folder) else {
                    return .commonIdentity
                }
                defer { HostGitDescriptorFiles.close(gitDirectory) }
                return HostGitDirectoryScan.planted(descriptor: gitDirectory)
            }
        }
        #endif

        /// A path inside an agent-writable root, by the resolver's walk (a link below a root, or a missing component
        /// there, makes the walk fail, which counts as inside) or lexically (by bytes; a path the normaliser cannot read
        /// counts as inside).
        private static func isInside(_ path: String, trust: HostGitTrustSnapshot) -> Bool {
            guard let lexical = HostGitPaths.lexical(path) else { return true }
            if trust.isInsideAgentWritableRoot(lexical) { return true }
            guard let walked = HostGitLocationResolver.linkFreePath(path, trust: trust) else { return true }
            return trust.isInsideAgentWritableRoot(walked)
        }

        /// The working directory after the global `-C` options (each relative to the one before, as git applies them);
        /// nil when one climbs above `/` (round 6d: refused, where the old normaliser clamped).
        private static func movedBase(_ global: [String], cwd: String) -> String? {
            var base = cwd
            var cursor = 0
            while cursor < global.count {
                if global[cursor] == "-C", cursor + 1 < global.count {
                    let value = global[cursor + 1]
                    if !value.isEmpty {
                        guard let moved = HostGitPaths.lexical(HostGitArgs.absolute(value, cwd: base)) else { return nil }
                        base = moved
                    }
                    cursor += 2
                    continue
                }
                cursor += 1
            }
            return base
        }

        /// The values of the global `--git-dir` and `--work-tree`, made absolute against `base` (cut by bytes).
        private static func namedByGlobalOptions(_ global: [String], base: String) -> [String] {
            var result: [String] = []
            var cursor = 0
            while cursor < global.count {
                let argument = global[cursor]
                if argument == "--git-dir" || argument == "--work-tree", cursor + 1 < global.count {
                    result.append(HostGitArgs.absolute(global[cursor + 1], cwd: base))
                    cursor += 2
                    continue
                }
                for prefix in ["--git-dir=", "--work-tree="] {
                    if let value = HostGitPaths.dropping(prefix, from: argument) {
                        result.append(HostGitArgs.absolute(value, cwd: base))
                    }
                }
                cursor += 1
            }
            return result
        }

        /// The entry at `path` by `lstat`: a link is `other`, never what it names. Round 6d (review 10): `lstat` on the
        /// string's own bytes (Foundation's path API decomposes on Darwin); a path holding a NUL is `other`.
        static func entry(_ path: String) -> Entry {
            #if os(Windows)
            do {
                let attributes = try FileManager.default.attributesOfItem(atPath: path)
                return (attributes[.type] as? FileAttributeType) == .typeDirectory ? .directory : .other
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                return .missing
            } catch {
                return .other
            }
            #else
            guard let kernel = HostPathBytes.kernelPath(path) else { return .other }
            var info = stat()
            guard lstat(kernel, &info) == 0 else { return errno == ENOENT ? .missing : .other }
            return (info.st_mode & S_IFMT) == S_IFDIR ? .directory : .other
            #endif
        }
    }

    /// `init`'s arguments after the verb: whether they are the app's form, and the directories they name.
    private struct InitArguments {
        private(set) var isAppForm = true
        /// The directory operand and the values of `--template` and `--separate-git-dir`.
        private(set) var paths: [String] = []

        init(_ rest: [String]) {
            let appValued: Set<String> = ["-b", "--initial-branch", "--object-format", "--ref-format"]
            let pathValued: Set<String> = ["--template", "--separate-git-dir"]
            let appFlags: Set<String> = ["-q", "--quiet"]
            var cursor = 0
            var afterDoubleDash = false
            while cursor < rest.count {
                let argument = rest[cursor]
                cursor += 1
                // By bytes (round 6d, review 10): a leading `-`, and the `=` of `--<name>=<value>`.
                if afterDoubleDash || !HostPathBytes.startsWithDash(argument) || argument == "-" {
                    paths.append(argument)
                    isAppForm = false
                    continue
                }
                if argument == "--" {
                    afterDoubleDash = true
                    isAppForm = false
                    continue
                }
                if appValued.contains(argument) || pathValued.contains(argument) {
                    guard cursor < rest.count else {
                        isAppForm = false
                        continue
                    }
                    if pathValued.contains(argument) {
                        paths.append(rest[cursor])
                        isAppForm = false
                    }
                    cursor += 1
                    continue
                }
                if HostGitPaths.hasPrefix(argument, "--"), let split = HostGitPaths.splitAtEquals(argument) {
                    if pathValued.contains(where: { HostPathBytes.same($0, split.name) }) {
                        paths.append(split.value)
                        isAppForm = false
                    } else if !appValued.contains(where: { HostPathBytes.same($0, split.name) }) {
                        isAppForm = false
                    }
                    continue
                }
                if !appFlags.contains(argument) { isAppForm = false }   // `--bare`, `--shared`, any other option
            }
        }
    }

    /// `clone`'s arguments after the verb: the destination operand, and what else names a directory.
    private struct CloneArguments {
        /// The second operand; nil when absent, or when there are more than two (git refuses those).
        private(set) var destination: String?
        /// Every operand after the first: what git may take as the destination when this parse and git's disagree (an
        /// abbreviated option that takes a value), each checked against the roots.
        private(set) var possibleDestinations: [String] = []
        /// `--bare`, `--mirror`, `--separate-git-dir` or `--template` (any spelling git accepts).
        private(set) var movesRepository = false
        /// The values of `--separate-git-dir` and `--template`.
        private(set) var paths: [String] = []
        /// Round 6e: the index in the parsed list of `destination` (nil when `destination` is).
        private(set) var destinationIndex: Int?
        /// Round 6f (review RA, S1-1): the first operand (the repository cloned from) when there are exactly two.
        private(set) var source: String?

        init(_ rest: [String]) {
            let valued: Set<String> = [
                "--origin", "--branch", "--upload-pack", "--template", "--config", "--depth", "--shallow-since",
                "--shallow-exclude", "--reference", "--reference-if-able", "--separate-git-dir", "--jobs", "--filter",
                "--server-option", "--bundle-uri", "--ref-format", "--revision",
            ]
            let pathValued: Set<String> = ["--template", "--separate-git-dir"]
            // The bytes of `o`, `b`, `u`, `c`, `j`.
            let shortValued: Set<UInt8> = [0x6F, 0x62, 0x75, 0x63, 0x6A]
            var operands: [String] = []
            var operandIndices: [Int] = []
            var cursor = 0
            var afterDoubleDash = false
            while cursor < rest.count {
                let argument = rest[cursor]
                cursor += 1
                // By bytes (round 6d, review 10): a leading `-`, the `=` of `--<name>=<value>` (the old `!` after
                // `firstIndex(of: "=")` trapped where `contains("=")` and `firstIndex(of:)` disagreed on an `=` followed
                // by a combining mark), and the letters of a short cluster.
                if afterDoubleDash || !HostPathBytes.startsWithDash(argument) || argument == "-" {
                    operands.append(argument)
                    operandIndices.append(cursor - 1)
                    continue
                }
                if argument == "--" {
                    afterDoubleDash = true
                    continue
                }
                if HostGitPaths.hasPrefix(argument, "--") {
                    let split = HostGitPaths.splitAtEquals(argument)
                    let name = split?.name ?? argument
                    // git accepts an unambiguous prefix of a long option: any of these four a prefix could name counts.
                    let movers = ["--bare", "--mirror", "--separate-git-dir", "--template"]
                    if movers.contains(where: {
                        HostPathBytes.same($0, name) || (name.utf8.count >= 4 && HostGitPaths.hasPrefix($0, name))
                    }) {
                        movesRepository = true
                    }
                    if let split {
                        if pathValued.contains(where: { HostPathBytes.same($0, split.name) }) { paths.append(split.value) }
                    } else if valued.contains(where: { HostPathBytes.same($0, name) }), cursor < rest.count {
                        if pathValued.contains(where: { HostPathBytes.same($0, name) }) { paths.append(rest[cursor]) }
                        cursor += 1
                    }
                    continue
                }
                // A short cluster: a value-taking letter takes the rest of the cluster, or the next argument.
                let letters = Array(argument.utf8.dropFirst())
                for (offset, letter) in letters.enumerated() where shortValued.contains(letter) {
                    if offset == letters.count - 1 { cursor += 1 }
                    break
                }
            }
            destination = operands.count == 2 ? operands[1] : nil
            destinationIndex = operands.count == 2 ? operandIndices[1] : nil
            source = operands.count == 2 ? operands[0] : nil
            possibleDestinations = Array(operands.dropFirst())
        }

        /// Round 6f (review RA, S1-1): whether git reads `source` as a local path relative to its working directory: not
        /// absolute (first byte `/`), and no `:` before the first `/` (git's `host:path` and `scheme://` forms, which
        /// are not local). A staged clone refuses such a source: git would read it against the staging folder.
        static func isRelativeLocalPath(_ source: String) -> Bool {
            let bytes = Array(source.utf8)
            if bytes.first == HostPathBytes.slash { return false }
            guard let colon = bytes.firstIndex(of: 0x3A) else { return true }
            guard let slash = bytes.firstIndex(of: 0x2F) else { return false }
            return slash < colon
        }

        /// Round 6e: `arguments` (a whole prepared git argv: global options, pins, the verb `clone`, its options) with the
        /// destination operand replaced by `replacement`. The operand is found by this same parse of what follows the
        /// verb, so every option the hardening inserted keeps its place. nil, which refuses, when the argv has no `clone`
        /// verb, no single destination, or a destination whose bytes are not `expected`'s (the operand the rule checked).
        static func replacingDestination(
            in arguments: [String], expected: String, with replacement: String
        ) -> [String]? {
            guard let verb = HostGitArgs.verbIndex(arguments), arguments[verb] == "clone" else { return nil }
            let parsed = CloneArguments(Array(arguments[(verb + 1)...]))
            guard let destination = parsed.destination, let index = parsed.destinationIndex,
                  HostPathBytes.same(destination, expected)
            else { return nil }
            var result = arguments
            result[verb + 1 + index] = replacement
            return result
        }
    }

    /// Directory reads by descriptor, never following a link, for the after-call check of `init` and `clone` and the
    /// removal of stale replay copies.
    private enum HostGitDirectoryScan {
        private enum Kind { case missing, link, directory, other }

        /// A link or a `commondir` in the real directory `path` (a `.git` git just filled), or a link among the children
        /// of its child directories: the change it is, or nil. A directory that can no longer be opened without following
        /// a link counts as `commonIdentity`.
        static func planted(_ path: String) -> HostGitLocationChange? {
            #if os(Windows)
            let manager = FileManager.default
            guard let names = try? manager.contentsOfDirectory(atPath: path) else { return .commonIdentity }
            if names.contains("commondir") { return .commondir }
            for name in names {
                let child = path + "/" + name
                let type = (try? manager.attributesOfItem(atPath: child))?[.type] as? FileAttributeType
                if type == .typeSymbolicLink { return .commonChildIdentity }
                guard type == .typeDirectory else { continue }
                for inner in (try? manager.contentsOfDirectory(atPath: child)) ?? []
                where ((try? manager.attributesOfItem(atPath: child + "/" + inner))?[.type] as? FileAttributeType)
                    == .typeSymbolicLink
                {
                    return .commonChildIdentity
                }
            }
            return nil
            #else
            guard let folder = try? HostGitDescriptorFiles.openDirectory(path, expected: nil) else { return .commonIdentity }
            defer { HostGitDescriptorFiles.close(folder) }
            return planted(descriptor: folder)
            #endif
        }

        #if !os(Windows)
        /// `planted` for the directory open at `folder` (round 6d, delta review 7 F2: the after-call check of `init` and
        /// `clone` scans the `.git` it reached through the walk's descriptors, never by path).
        static func planted(descriptor folder: Int32) -> HostGitLocationChange? {
            if kind(Array("commondir".utf8CString), in: folder) != .missing { return .commondir }
            guard let names = try? entries(of: folder) else { return .commonIdentity }
            for name in names {
                switch kind(name, in: folder) {
                case .link:
                    return .commonChildIdentity
                case .directory:
                    let child = openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard child >= 0 else { return .commonChildIdentity }
                    defer { HostGitDescriptorFiles.close(child) }
                    guard let inner = try? entries(of: child) else { return .commonChildIdentity }
                    if inner.contains(where: { kind($0, in: child) == .link }) { return .commonChildIdentity }
                case .missing, .other:
                    continue
                }
            }
            return nil
        }
        #endif

        /// The UTF-8 names in the directory open at `folder` (`path` is its path, used on Windows only).
        static func names(in folder: Int32, path: String) -> [String] {
            #if os(Windows)
            return (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
            #else
            return ((try? entries(of: folder)) ?? []).compactMap { name in
                String(bytes: name.dropLast().map { UInt8(bitPattern: $0) }, encoding: .utf8)
            }
            #endif
        }

        #if !os(Windows)
        /// `fstatat(… AT_SYMLINK_NOFOLLOW)` of a NUL-terminated name.
        private static func kind(_ name: [CChar], in folder: Int32) -> Kind {
            var info = stat()
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                return errno == ENOENT ? .missing : .other
            }
            switch info.st_mode & S_IFMT {
            case S_IFLNK: return .link
            case S_IFDIR: return .directory
            default: return .other
            }
        }

        /// The names in the directory open at `descriptor` (`.` and `..` left out), NUL-terminated, read from a duplicate
        /// rewound first, so the caller's descriptor stays usable.
        private static func entries(of descriptor: Int32) throws -> [[CChar]] {
            let copy = dup(descriptor)
            guard copy >= 0 else { throw SessionFileOpen.Failure(code: errno) }
            guard let stream = fdopendir(copy) else {
                let code = errno
                HostGitDescriptorFiles.close(copy)
                throw SessionFileOpen.Failure(code: code)
            }
            defer { _ = closedir(stream) }
            rewinddir(stream)
            var names: [[CChar]] = []
            while let entry = readdir(stream) {
                var raw = entry.pointee.d_name
                let name: [CChar] = withUnsafeBytes(of: &raw) { bytes in
                    var result: [CChar] = []
                    for byte in bytes {
                        if byte == 0 { break }
                        result.append(CChar(bitPattern: byte))
                    }
                    return result
                }
                if name == [46] || name == [46, 46] { continue }   // "." and ".."
                names.append(name + [0])
            }
            return names
        }
        #endif
    }

    /// Round 6d (delta review 8, F1): an autostash git would apply by itself, looked up without following a link.
    /// - `MERGE_AUTOSTASH` in the call's git directory (any kind of entry: a file, a link, a folder), opened by descriptor
    ///   with the identity the call was checked against (`HostGitLocationIdentity.admin` for a linked worktree, `.common`
    ///   otherwise), as `NvrsionTrunk.operationRefusal` opens it.
    /// - `rebase-merge/autostash` and `rebase-apply/autostash` below it; a `rebase-merge` or `rebase-apply` that is not a
    ///   real directory (a link git would follow) counts as holding one.
    /// - An entry named exactly `MERGE_AUTOSTASH` in the common directory's `packed-refs`: git reads the name as a ref, and
    ///   the files backend falls back to `packed-refs` when the loose file is missing (V on 2.47.3: a `packed-refs` line
    ///   `<oid> MERGE_AUTOSTASH`, no loose file, was applied by `merge`). Searched in chunks of `chunkSize`, bounded by
    ///   `packedRefsLimit`, by descriptor (`O_NOFOLLOW`, regular file only), without loading the file (round 6e).
    /// What the look cannot read is refused (the call is refused rather than run unchecked), but round 6e (review A1,
    /// S3-2) no longer calls it an autostash (M16's "a merge or rebase ... is still in progress" was untrue there): a git
    /// or common directory that no longer opens with its identity is `pointerMismatch` (as a missing identity is in
    /// `prepareHardened`); a `rebase-merge` or `rebase-apply` that is not a real directory, a `packed-refs` that is a link,
    /// not a regular file or larger than the bound, and an entry `fstatat` or `read` cannot examine are `linkBelowRoot`
    /// ("a link, or a file of a kind or name git doesn't write there"; the closest existing text: no case says "too large"
    /// or "unreadable", and a new one would break other workers' exhaustive switches this round). A repository in the
    /// reftable format keeps the ref in its tables; the resolver refuses reftable inside an agent-writable root (round 6d,
    /// W2), and outside every root nothing is an agent's to plant.
    /// Round 6f (review RA, S3-2): what could not be READ is now `unreadableState` (M37: "couldn't read a file in the
    /// repository's git folder"): an entry `fstatat` cannot examine, a real `rebase-merge`/`rebase-apply` folder that
    /// does not open for a reason other than a link or a file swapped in (`ELOOP`, `ENOTDIR`), a `packed-refs` that does
    /// not open for a reason other than a link (`ELOOP`), that `fstat` or `read` fails on, or that is over the bound. A
    /// link or an entry of the wrong kind stays `linkBelowRoot`. The gate in `prepareHardened` turns every location finding
    /// outside every root into `unreadableState` (nothing there is an agent's link).
    private enum HostGitAutostash {
        static let packedRefsLimit = 1 << 30
        /// The bytes read at a time from `packed-refs`.
        static let chunkSize = 64 * 1024

        /// What the look found.
        enum Finding: Equatable {
            /// An autostash git would apply: `merge` (the loose `MERGE_AUTOSTASH`), `rebase-merge`, `rebase-apply`,
            /// `packed-refs`.
            case autostash(String)
            /// Something the look could not read, refused with the location refusal that describes it; the code says what
            /// (`git-directory`, `common-directory`, `merge-entry`, `rebase-merge`, `rebase-apply`, `packed-refs`).
            case location(HostGitLocationRefusal, String)

            /// LOG2's `reason=autostash-<code>` and the after-call `raced` line's `what=`.
            var code: String {
                switch self {
                case .autostash(let what): return what
                case .location(_, let what): return "unreadable-" + what
                }
            }
        }

        /// What was found, or nil when nothing is there.
        static func find(location: HostGitLocation, identity: HostGitLocationIdentity) -> Finding? {
            #if os(Windows)
            let manager = FileManager.default
            for (name, code) in [("MERGE_AUTOSTASH", "merge"), ("rebase-merge/autostash", "rebase-merge"),
                                 ("rebase-apply/autostash", "rebase-apply")]
            where manager.fileExists(atPath: HostGitArgs.join(location.gitDirectory, name)) {
                return .autostash(code)
            }
            return nil
            #else
            let expected = location.isLinkedWorktree ? identity.admin : identity.common
            guard let gitDirectory = try? HostGitDescriptorFiles.openDirectory(location.gitDirectory, expected: expected)
            else { return .location(.pointerMismatch, "git-directory") }
            defer { HostGitDescriptorFiles.close(gitDirectory) }
            switch presence("MERGE_AUTOSTASH", in: gitDirectory) {
            case .present: return .autostash("merge")
            case .unknown: return .location(.linkBelowRoot, "merge-entry")
            case .unreadable: return .location(.unreadableState, "merge-entry")
            case .absent: break
            }
            for state in ["rebase-merge", "rebase-apply"] {
                switch HostGitFolderWalk.kind(state, in: gitDirectory) {
                case .missing:
                    continue
                case .other:
                    // A link (git would follow it) or not a directory.
                    return .location(.linkBelowRoot, state)
                case .directory:
                    let folder: Int32
                    do {
                        folder = try HostGitDescriptorFiles.openDirectory(named: state, in: gitDirectory)
                    } catch let failure as SessionFileOpen.Failure
                        where failure.code == ELOOP || failure.code == ENOTDIR
                    {
                        // Swapped for a link or a file since the look above.
                        return .location(.linkBelowRoot, state)
                    } catch {
                        // Round 6f (review RA, S3-2): a real folder that could not be opened (permissions, I/O).
                        return .location(.unreadableState, state)
                    }
                    defer { HostGitDescriptorFiles.close(folder) }
                    switch presence("autostash", in: folder) {
                    case .present: return .autostash(state)
                    case .unknown: return .location(.linkBelowRoot, state)
                    case .unreadable: return .location(.unreadableState, state)
                    case .absent: break
                    }
                }
            }
            let common: Int32
            if location.isLinkedWorktree {
                guard let opened = try? HostGitDescriptorFiles.openDirectory(
                          location.commonDirectory, expected: identity.common)
                else { return .location(.pointerMismatch, "common-directory") }
                common = opened
            } else {
                common = gitDirectory
            }
            defer { if common != gitDirectory { HostGitDescriptorFiles.close(common) } }
            switch packedRefsHoldAutostash(in: common) {
            case .absent: return nil
            case .present: return .autostash("packed-refs")
            case .unknown: return .location(.linkBelowRoot, "packed-refs")
            case .unreadable: return .location(.unreadableState, "packed-refs")
            }
            #endif
        }

        #if !os(Windows)
        /// Round 6f (review RA, S3-2): `unknown` is a link or an entry of a kind git doesn't write there
        /// (`linkBelowRoot`); `unreadable` is an entry that could not be examined or read (permissions, I/O, over the
        /// bound: `unreadableState`, M37).
        enum Presence: Equatable { case absent, present, unknown, unreadable }

        /// `fstatat(… AT_SYMLINK_NOFOLLOW)`: any entry is present; only `ENOENT` is absent; any other failure is
        /// `unreadable` (round 6e called it `unknown`).
        private static func presence(_ name: String, in folder: Int32) -> Presence {
            guard let kernel = HostPathBytes.kernelPath(name) else { return .unreadable }
            var info = stat()
            if fstatat(folder, kernel, &info, AT_SYMLINK_NOFOLLOW) == 0 { return .present }
            return errno == ENOENT ? .absent : .unreadable
        }

        /// A line `<oid> MERGE_AUTOSTASH` in `packed-refs` (the refname compared byte for byte). Round 6e (review A1,
        /// S3-8): searched chunk by chunk through `PackedRefsScan`, which keeps only the state of the line a chunk ends in,
        /// so the file is never loaded and no array is grown or shifted (round 6d appended every chunk to a buffer). The
        /// answer is unchanged: present exactly when some line, the last one without a newline included, holds after its
        /// first space exactly the bytes `MERGE_AUTOSTASH`.
        /// Round 6f (review RA, S3-2): a link (`ELOOP`) or a `packed-refs` that is not a regular file is `unknown`; any
        /// other failure to open, examine or read it, or one over the bound, is `unreadable`.
        private static func packedRefsHoldAutostash(in common: Int32) -> Presence {
            let descriptor = openat(common, "packed-refs", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_NOCTTY)
            guard descriptor >= 0 else {
                switch errno {
                case ENOENT: return .absent
                case ELOOP: return .unknown
                default: return .unreadable
                }
            }
            defer { HostGitDescriptorFiles.close(descriptor) }
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { return .unreadable }
            guard (info.st_mode & S_IFMT) == S_IFREG else { return .unknown }
            guard info.st_size >= 0, UInt64(info.st_size) <= UInt64(packedRefsLimit) else { return .unreadable }
            let flags = fcntl(descriptor, F_GETFL)
            if flags >= 0 { _ = fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK) }
            var scan = PackedRefsScan()
            var total = 0
            var chunk = [UInt8](repeating: 0, count: chunkSize)
            while true {
                let count = chunk.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
                if count < 0 {
                    if errno == EINTR { continue }
                    return .unreadable
                }
                if count == 0 { break }
                total += count
                guard total <= packedRefsLimit else { return .unreadable }
                chunk.withUnsafeBytes { scan.feed(UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
                if scan.found { return .present }
            }
            return scan.finish() ? .present : .absent
        }

        /// Round 6e (review A1, S3-8): the search for a line `<anything without a space> MERGE_AUTOSTASH` across chunks.
        /// Each chunk is cut into line pieces at the byte `\n` (`memchr`); within a line, the first space is found with
        /// `memchr`, and the bytes after it are compared with the name piece by piece (`memcmp`). Only the state of the
        /// open line is carried to the next chunk (before its first space; how many bytes of the name matched after it;
        /// or no longer a match), so a name, a space or a newline split by a chunk boundary is read as one line.
        struct PackedRefsScan {
            private static let wanted = Array("MERGE_AUTOSTASH".utf8)
            private enum State: Equatable {
                case beforeSpace
                case matched(Int)
                case mismatch
            }
            private var state = State.beforeSpace
            /// A line ending in this file (a newline seen) held the name.
            private(set) var found = false

            mutating func feed(_ chunk: UnsafeRawBufferPointer) {
                guard let base = chunk.baseAddress, !found else { return }
                let count = chunk.count
                var offset = 0
                while offset < count && !found {
                    let newline = memchr(base + offset, 0x0A, count - offset)
                    let lineEnd = newline.map { base.distance(to: UnsafeRawPointer($0)) } ?? count
                    consume(base, from: offset, to: lineEnd)
                    if lineEnd < count {
                        endLine()
                        offset = lineEnd + 1
                    } else {
                        offset = count
                    }
                }
            }

            /// The end of the file: the last line, when it has no newline, ends here.
            mutating func finish() -> Bool {
                endLine()
                return found
            }

            /// The bytes `start..<end` of one line (no newline among them).
            private mutating func consume(_ base: UnsafeRawPointer, from start: Int, to end: Int) {
                var position = start
                while position < end {
                    switch state {
                    case .mismatch:
                        return
                    case .beforeSpace:
                        guard let space = memchr(base + position, 0x20, end - position) else { return }
                        position = base.distance(to: UnsafeRawPointer(space)) + 1
                        state = .matched(0)
                    case .matched(let matched):
                        let length = end - position
                        guard matched + length <= Self.wanted.count else {
                            state = .mismatch
                            return
                        }
                        let equal = Self.wanted.withUnsafeBytes { name -> Bool in
                            guard let name = name.baseAddress else { return false }
                            return memcmp(name + matched, base + position, length) == 0
                        }
                        state = equal ? .matched(matched + length) : .mismatch
                        return
                    }
                }
            }

            private mutating func endLine() {
                if state == .matched(Self.wanted.count) { found = true }
                state = .beforeSpace
            }
        }
        #endif
    }

    /// Path helpers of the stash gate.
    private enum HostGitPaths {
        /// `realpath`, nil when the path does not resolve.
        static func realPath(_ path: String) -> String? {
            #if os(Windows)
            let url = URL(fileURLWithPath: path)
            return FileManager.default.fileExists(atPath: path) ? url.resolvingSymlinksInPath().path : nil
            #else
            // The kernel's bytes (round 6d, review 10): a result that is not UTF-8 is no answer (a repaired string would
            // name another folder).
            guard !HostPathBytes.containsNUL(path), let resolved = realpath(path, nil) else { return nil }
            defer { free(resolved) }
            return HostPathBytes.validUTF8(
                UnsafeBufferPointer(start: resolved, count: strlen(resolved)).map { UInt8(bitPattern: $0) })
            #endif
        }

        /// `path` (absolute) with `.`, `..` and empty components resolved lexically, never through the file system. Round
        /// 6d (review 10, S2-2): `HostPathBytes.lexical`, cut at the byte `/` (a `/` followed by a combining mark, or after
        /// a prepended code point, was one cluster to the old `split`); nil, where the old one clamped, for a `..` above
        /// `/`, a NUL, or a path that is not absolute. Every caller refuses on nil.
        static func lexical(_ path: String) -> String? {
            guard path.utf8.first == HostPathBytes.slash else { return nil }
            return HostPathBytes.lexical(path)
        }

        /// `path` is `<folder>/<one plain name>` (no `.`, `..`, empty component, `/` or NUL), by bytes (round 6d).
        static func isDirectChild(_ path: String, of folder: String) -> Bool {
            guard let parent = HostPathBytes.parent(path), HostPathBytes.same(parent, HostPathBytes.lexical(folder) ?? folder),
                  !hasSuffix(path, "/")
            else { return false }
            return HostPathBytes.isComponent(HostPathBytes.lastComponent(path))
        }

        static func hasPrefix(_ text: String, _ prefix: String) -> Bool {
            text.utf8.starts(with: prefix.utf8)
        }

        static func hasSuffix(_ text: String, _ suffix: String) -> Bool {
            let bytes = Array(text.utf8)
            let tail = Array(suffix.utf8)
            return bytes.count >= tail.count && Array(bytes.suffix(tail.count)) == tail
        }

        /// The bytes after `prefix` (ASCII), when `text` starts with it.
        static func dropping(_ prefix: String, from text: String) -> String? {
            guard hasPrefix(text, prefix) else { return nil }
            return String(decoding: Array(text.utf8.dropFirst(prefix.utf8.count)), as: UTF8.self)
        }

        /// `--<name>=<value>` cut at its first `=` BYTE (an ASCII byte: both pieces stay valid UTF-8); nil without one.
        static func splitAtEquals(_ text: String) -> (name: String, value: String)? {
            let bytes = Array(text.utf8)
            guard let equals = bytes.firstIndex(of: 0x3D) else { return nil }
            return (String(decoding: bytes[..<equals], as: UTF8.self), String(decoding: bytes[(equals + 1)...], as: UTF8.self))
        }
    }

    /// Runs one prepared command (the probe, the LFS step) with `run`'s spawn, drain and bound, and collects its output.
    /// Round 6h (Y6g-3 (b), H3-D169; the supervisor's item to W1): each captured stream keeps at most `limit` bytes
    /// (the probe: `readOutputLimit`, 8 MiB; the LFS step: `defaultOutputLimit`); past it the process group is killed and
    /// reaped as at the bound, and the call throws `HostGitRefusal.outputTooLarge` (LOG2 `code=output-too-large`).
    private func collect(
        _ command: HostGitPreparedCommand, cwd: String, timeout: TimeInterval, label: String, limit: Int,
        logVerb: String, confinement: HostGitConfinementSpawnInfo? = nil, after: HostGitAfterCall? = nil,
        target: HostGitNoLocationTarget = .none, confinementCleanup: @Sendable () -> Void = {}
    ) async throws -> GitCommandResult {
        let process = Process()
        // Round SB1 (R-1): the LFS push step of a confined call runs confined too (same plan, same area, its own pipes).
        let spawnCommand = Self.spawnCommand(command, confinement: confinement)
        try pointAtExecutable(process, prepared: spawnCommand)
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = spawnCommand.environment
        let outPipe: Pipe
        let errPipe: Pipe
        let child: GitSpawnedProcess
        do {
            (outPipe, errPipe, child) = try await Self.spawn(process, pipes: pipeFactory, confinement: confinement)
        } catch {
            throw GitError.spawnFailed("\(command.executablePath) (cwd \(cwd)): " + error.localizedDescription)
        }
        let overflowed = OverflowFlag()
        let onOverflow: @Sendable () -> Void = {
            if overflowed.claim() { Self.terminateProcessGroup(child, afterGrace: Self.killGraceNanos) }
        }
        let outTask = Task { await Self.readToEnd(outPipe.fileHandleForReading, limit: limit, onOverflow: onOverflow) }
        let errTask = Task { await Self.readToEnd(errPipe.fileHandleForReading, limit: limit, onOverflow: onOverflow) }
        let killed = KilledFlag()
        let deadline: Task<Void, Never>? = timeout > 0
            ? Task {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                killed.set()
                Self.terminateProcessGroup(child, afterGrace: Self.killGraceNanos)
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
            Self.terminateProcessGroup(child, afterGrace: Self.cancellationKillGraceNanos)
        }
        deadline?.cancel()
        if let after, confinement != nil {
            let cut = killed.isSet || overflowed.isSet
            try await finishConfinement(
                confinement, child: child, status: cut ? nil : child.terminationStatus,
                stderr: Self.confinedStderr(
                    String(decoding: err, as: UTF8.self), overflowed: overflowed.isSet, keptBytes: err.count,
                    limit: limit),
                after: after, target: target, cleanup: confinementCleanup)
        }
        if killed.isSet || overflowed.isSet {
            _ = await withTimeout(2.0) { await outTask.value as Data? }
            _ = await withTimeout(2.0) { await errTask.value as Data? }
            if Task.isCancelled { throw CancellationError() }
            if overflowed.isSet {
                HostGitRunnerLog.refused(hash: "-", verb: logVerb, code: "output-too-large")
                throw HostGitRefusal.outputTooLarge
            }
            throw GitError.timedOut(command: label, seconds: timeout)
        }
        return GitCommandResult(
            status: child.terminationStatus,
            stdout: String(decoding: out, as: UTF8.self),
            stderr: String(decoding: err, as: UTF8.self))
    }

    /// H3 landing 1b (the origin pin, C4, D-6, D-7): the Git LFS endpoints a call of a location that is not exempt
    /// pins as fixed `-c` entries, so neither `.lfsconfig` nor the repository chooses the LFS server; nil for an exempt
    /// location, a call with no location, and a call that is neither a `push` nor a staging or checkout call.
    /// - A `push`: the endpoints of the project's registered pin when the push names that pin's address; otherwise
    ///   (no pin registered, or another address) both derive from the address the push names, so a push never lets
    ///   `.lfsconfig` decide. `url` is `pin.lfsURL` or git-lfs's derivation of `pin.fetchURL`; `pushURL` is
    ///   `pin.lfsPushURL`, else `pin.lfsURL`, else the derivation of the pin's push address.
    /// - A staging or checkout call: the registered pin's endpoints (smudge downloads, D-7); with no pin registered,
    ///   nil: today's behaviour, stated in the plan (1.4).
    static func originLFSEndpoints(
        location: HostGitLocation?, args: [String], keepsRepositoryPrograms: Bool, trust: HostGitTrustSnapshot
    ) -> HostGitLFSEndpointPin? {
        guard let location,
              HostGitOriginPinRules.governs(location: location, keepsRepositoryPrograms: keepsRepositoryPrograms, trust: trust),
              let verbAt = HostGitArgs.verbIndex(args)
        else { return nil }
        let verb = args[verbAt]
        let registered = HostGitOriginPinRegistry.shared.pushPin(forCommonDirectory: location.commonDirectory)
        func derived(_ url: String) -> String { HostGitOriginPinRules.derivedLFSEndpoint(for: url) ?? url }
        func endpoints(of pin: HostGitOriginPin) -> HostGitLFSEndpointPin {
            HostGitLFSEndpointPin(
                url: pin.lfsURL ?? derived(pin.fetchURL),
                pushURL: pin.lfsPushURL ?? pin.lfsURL ?? derived(pin.effectivePushURL))
        }
        if HostPathBytes.same(verb, "push") {
            let rest = HostGitArgs.afterVerb(args)
            guard let marker = rest.firstIndex(of: "--end-of-options"), marker + 1 < rest.count,
                  HostGitOriginPinRules.isURLShaped(rest[marker + 1])
            else { return nil }
            let operand = rest[marker + 1]
            if let registered, registered.effectivePushURL == operand { return endpoints(of: registered) }
            return HostGitLFSEndpointPin(url: derived(operand), pushURL: derived(operand))
        }
        if HostGitHardening.isStagingCall(args), let registered { return endpoints(of: registered) }
        return nil
    }

    /// H3 landing 1b (S3): the promisor remote the app supplies for a location the pin governs that has a registered pin
    /// and whose repository marks itself a partial clone: a fixed name, the pin's fetch address, the repository's filter
    /// only when it is a valid filter spec. nil otherwise (no pin, not a partial clone, not governed).
    static func originPromisor(
        location: HostGitLocation?, readLocation: HostGitReadLocation?, keepsRepositoryPrograms: Bool,
        trust: HostGitTrustSnapshot
    ) -> HostGitPromisorPin? {
        guard let location, let readLocation, readLocation.repositoryMarksPartialClone,
              HostGitOriginPinRules.governs(location: location, keepsRepositoryPrograms: keepsRepositoryPrograms, trust: trust),
              let pin = HostGitOriginPinRegistry.shared.pushPin(forCommonDirectory: location.commonDirectory)
        else { return nil }
        return HostGitPromisorPin(url: pin.fetchURL, filter: readLocation.partialCloneFilterSpec)
    }

    /// H3 landing 1b (S3): whether lazy fetching is switched off for this call: the pin governs the location and none is
    /// registered for it, so no address the repository wrote can be contacted for a missing object.
    static func originLazyFetchOff(
        location: HostGitLocation?, keepsRepositoryPrograms: Bool, trust: HostGitTrustSnapshot
    ) -> Bool {
        guard let location,
              HostGitOriginPinRules.governs(location: location, keepsRepositoryPrograms: keepsRepositoryPrograms, trust: trust)
        else { return false }
        return HostGitOriginPinRegistry.shared.pushPin(forCommonDirectory: location.commonDirectory) == nil
    }

    /// Section 3.11, in `run` before git's own `push` (part I's order): nothing unless the location uses LFS; then git-lfs
    /// must be found, the push forms parsed and the endpoints allowed, and `<abs git-lfs> push` runs against `S`. A failed
    /// step is the call's result; git's push then does not run. The location is compared with its baseline right before
    /// git-lfs is spawned, after the step's last await (delta review 5, SF2), with the same handling as before git's spawn.
    private func lfsPushStep(
        _ args: [String], after: HostGitAfterCall, command: HostGitPreparedCommand, cwd: String, timeout: TimeInterval,
        cleanup: @Sendable () -> Void, confinement: HostGitConfinementSpawnInfo? = nil,
        target: HostGitNoLocationTarget = .none
    ) async throws {
        guard after.verb == "push", let location = after.location,
              HostGitExecutableKind.of(resolvedPath: executable) == .git
        else { return }
        let trust = HostGitTrust.current
        let inherited = ProcessInfo.processInfo.environment
        let probeGit = await probeExecutable(callerEnvironment: [:], inherited: inherited, trust: trust)
        let probe = Self.makeProbe(git: probeGit, trust: trust)
        let programs = await HostGitUserProgramCache.shared.programs(location: location, trust: trust, probe: probe)
        guard HostGitLFS.usesLFS(location, userPrograms: programs) else { return }
        let hash = HostGitNotices.repositoryHash(commonDirectory: location.commonDirectory)
        // H3 landing 1b (the origin pin): a location that is not exempt names an address, not a remote, and pins both LFS
        // endpoints (the same pair `prepare` put among the leading `-c` entries, which git-lfs receives).
        let keepsRepositoryPrograms = trust.keepsRepositoryPrograms(commonDirectory: location.commonDirectory)
        let pinnedEndpoints = Self.originLFSEndpoints(
            location: location, args: args, keepsRepositoryPrograms: keepsRepositoryPrograms, trust: trust)
        guard let lfs = HostGitLFS.executable(trust: trust),
              let push = HostGitLFS.pushSources(
                  fromPushArgs: args,
                  allowingAddress: HostGitOriginPinRules.governs(
                      location: location, keepsRepositoryPrograms: keepsRepositoryPrograms, trust: trust))
        else {
            HostGitNotices.log("hostgit.lfs.missing repo=\(hash) reason=missing", dedupeKey: nil)
            HostGitRunnerLog.post(.lfsMissing, location: location, workTree: nil, verb: "push", detail: nil)
            throw HostGitRefusal.gitLFSMissing
        }
        // A push with a location is always profiled, so it has its `S` (R5's form).
        guard let profile = after.profile else { throw HostGitRefusal.profileUnavailable(.buildFailed, repositoryHash: hash) }
        try HostGitLFS.checkEndpoints(
            location: location, readLocation: profile, remote: push.remote, trust: trust, pinned: pinnedEndpoints)
        let lfsCommand = HostGitLFS.pushCommand(
            gitLFSPath: lfs, remote: push.remote, sources: push.sources, prepared: command, readLocation: profile)
        // Round 6e (review A1 S3-1, review A2 A2-5): the walk below applies only where the location checks of step 5b
        // apply (inside an agent-writable root, or found inside one earlier in this run). Outside every root nothing below
        // `lfs/` is an agent's, and the walk refused honest set-ups (a user's own LFS store linked to another disk, a
        // store over the walk's bound) with a text about agents. Decided before the last check, with no await after it.
        let walksLFSFolder = HostGitLocationResolver.appliesInsideRootChecks(to: location, trust: trust)
        try checkBeforeSpawn(after: after, cwd: cwd, cleanup: cleanup)
        #if DEBUG
        HostGitTestHooks.afterLastCheck?(after.verb)
        #endif
        // Round 6d (item 8b, the `lfs/` folder): git-lfs writes below `<C>/lfs` at several depths, so the walk of the
        // whole folder by descriptor (no link at any depth, `HostGitLFS.storageHoldsNoLink`) runs immediately before
        // git-lfs starts (no await between it and the spawn) and again when it has returned. A link found before
        // refuses the step with the location refusal `linkBelowRoot` (nothing is spawned). Round 6e (review A2, A2-4c;
        // applied by the wiring step): the walk tells its bound apart (`lfsStoreTooLarge`, M34) from a link.
        if walksLFSFolder, let refusal = HostGitLFS.storageRefusal(commonDirectory: location.commonDirectory) {
            let logVerb = HostGitArgs.logVerb(after.verb)
            HostGitRunnerLog.refused(hash: hash, verb: logVerb, code: HostGitRunnerLog.code(refusal))
            HostGitRunnerLog.postLocationNotice(
                refusal, commonDirectory: location.commonDirectory, workTree: location.workTree, verb: logVerb)
            throw HostGitRefusal.location(refusal, repositoryHash: hash)
        }
        let result = try await collect(
            lfsCommand, cwd: cwd, timeout: timeout, label: pinnedEndpoints == nil ? "git-lfs push \(push.remote)" : "git-lfs push",   // never the address
            limit: Self.effectiveOutputLimit(caller: nil, readWithoutProfile: false), logVerb: "push",
            confinement: confinement, after: after, target: target, confinementCleanup: cleanup)
        HostGitNotices.log(
            "hostgit.lfs.push repo=\(hash) ok=\(result.ok) exit=\(result.status) profile=app-owned", dedupeKey: nil)
        // A link below `lfs/` after git-lfs returned (planted during the call, or a write it made through one): logged,
        // the location quarantined as any change found after a call is (`recordLocationChange`: LOG3, the quarantine by
        // path key and baseline identity, LOG6, M5), and git's own push does not run.
        if walksLFSFolder && !HostGitLFS.storageHoldsNoLink(commonDirectory: location.commonDirectory) {
            HostGitNotices.log("hostgit.lfs.after repo=\(hash) links=found", dedupeKey: nil)
            if let identity = after.identity {
                Self.recordLocationChange(
                    .commonChildIdentity, location: location, commonIdentity: identity.common, verb: after.verb,
                    cleanup: cleanup)
            }
            throw HostGitRefusal.quarantined(repositoryHash: hash)
        }
        if !result.ok { throw HostGitImmediateResult(result: result) }
    }

    /// Step 9 of section 3.1, after the child exited (`status` nil when it was killed or its producer failed): for a
    /// profiled call, the identity check first (3.5.4); only when it passed, and only after success, the config replay by
    /// descriptor; then the lock is released; then the fix-up of the one path, the removal of a removed worktree's `S`, the
    /// link check, the M12 mapping and LOG18. Inert queries, no-location calls and pass-through programs have nothing here.
    /// Round 6h (H3-D167; review Y, Y6g-1 (3)): a `remote` or `config` call (the verb by bytes) whose replay is `lost`
    /// throws `HostGitRefusal.settingsChangeNotSaved` (M51) once everything above has run and LOG18 is written, so the
    /// caller (the Remotes card) shows that instead of success. Other verbs keep logging only. No notice is posted.
    private func finishAfterCall(
        _ after: HostGitAfterCall, status: Int32?, stderr: String, cleanup: @Sendable () -> Void
    ) async throws {
        guard let location = after.location, let profile = after.profile, let identity = after.identity else { return }
        let hash = HostGitNotices.repositoryHash(commonDirectory: location.commonDirectory)
        let logVerb = HostGitArgs.logVerb(after.verb)
        let dataRoot = NucleicPaths.dataRoot

        // The identity check (3.5.4). A change: LOG3, quarantine and LOG6, M5; no after-step runs, the replay is lost.
        if let change = HostGitLocationResolver.change(after: location, since: identity) {
            Self.recordLocationChange(
                change, location: location, commonIdentity: identity.common, verb: after.verb, cleanup: cleanup)
            return
        }

        // Round 6d (delta review 8 F1): an autostash that appeared during a call the gate covers. The gate found none
        // before the spawn, and the app never asks git for one (`--no-autostash`), so this is an instance of the known race
        // (planted between the check and git's own read): logged with its own code, not prevented.
        if HostGitArgs.isAutostashGated(verb: after.verb, rest: after.arguments),
           let found = HostGitAutostash.find(location: location, identity: identity)
        {
            HostGitNotices.log("hostgit.autostash.raced repo=\(hash) verb=\(logVerb) what=\(found.code)", dedupeKey: nil)
        }

        let trust = HostGitTrust.current
        let inherited = ProcessInfo.processInfo.environment
        let probeGit = await probeExecutable(callerEnvironment: [:], inherited: inherited, trust: trust)
        let probe = Self.makeProbe(git: probeGit, trust: trust)
        let succeeded = status == 0

        // The config replay (3.12.4): only after success, by descriptor of C, never `git config --file <C>/config`.
        var replay = "none"
        var replayed = 0
        if succeeded {
            // Only `S/config` is compared: git writes its config there and never writes the file it includes
            // (`config.worktree-carried`). Equal bytes: no listing and nothing to replay; an unreadable side counts as changed.
            let saved = after.profileConfigBytesBefore
            let current = Self.readProfileConfigBytes(profile)
            if saved == nil || current != saved {
                if after.journaled {
                    // A config-writing call: it holds the repository's lock until `cleanup` below.
                    (replay, replayed) = await Self.replayProfileConfig(
                        after, profile: profile, location: location, identity: identity, dataRoot: dataRoot,
                        probe: probe)
                } else if saved != nil, current != nil {
                    // A verb outside the config-writing list changed `S/config`, or a refresh by another call rewrote it
                    // meanwhile (review 5, S3): never replayed, since neither is a change the call made on the user's
                    // behalf, and replaying a refresh would revert a later change of theirs. What git wrote is not used as
                    // it is either: the builder re-renders `S/config` whenever its bytes differ from what it last wrote
                    // (review 5, S2, the builder's fast path).
                    HostGitNotices.log(
                        "hostgit.profile.replay repo=\(hash) verb=\(logVerb) unexpected=1", dedupeKey: nil)
                }
            }
        }
        // The journal entry is cleared and the repository lock released here, before anything below may take the lock.
        cleanup()

        // The pointer fix-up of the one path the app passed (3.12.4), and the removed worktree's `S` (H3-D104).
        var fixed = 0
        if succeeded, let path = after.fixUpPath,
           (try? HostGitProfile.fixUpWorktree(location: location, profile: profile, path: path, trust: trust)) == true
        {
            fixed = 1
        }
        var removedProfile = false
        if succeeded, let name = after.removedAdminDirectoryName {
            removedProfile = (try? HostGitProfile.removeProfile(
                commonDirectory: location.commonDirectory, adminDirectoryName: name, dataRoot: dataRoot)) != nil
        }

        // The link check (3.12.4): a link of `S` replaced by a file or folder is rebuilt by the builder.
        let replaced = HostGitProfileLinks.replaced(profile: profile.commonDirectory, commonDirectory: location.commonDirectory)
        var links = "ok"
        if !replaced.isEmpty {
            links = "rebuilt"
            let programs = await HostGitUserProgramCache.shared.programs(location: location, trust: trust, probe: probe)
            _ = await HostGitReadRepository.readLocation(
                for: location, userPrograms: programs, trust: trust,
                keepsRepositoryPrograms: trust.keepsRepositoryPrograms(commonDirectory: location.commonDirectory),
                dataRoot: dataRoot, probe: probe)
        }
        let head = replaced.contains("HEAD") ? "replaced" : "ok"

        // M12: git refused a filter only the repository defines (row g's required marker).
        if let status, status != 0, let filter = HostGitArgs.failedFilterName(stderr) {
            HostGitRunnerLog.post(.repositoryFilter, location: location, workTree: location.workTree, verb: logVerb, detail: filter)
        }

        if after.journaled || replay != "none" || fixed > 0 || links != "ok" || removedProfile {
            HostGitRunnerLog.after(
                hash: hash, verb: logVerb, replayed: replayed, replay: replay, fixed: fixed, links: links, head: head)
        }

        // Round 6h (Y6g-1 (3)): a settings change the replay could not keep is reported, not returned as success.
        if replay == "lost", HostPathBytes.same(after.verb, "remote") || HostPathBytes.same(after.verb, "config") {
            HostGitRunnerLog.refused(hash: hash, verb: logVerb, code: "settings-not-saved")
            throw HostGitRefusal.settingsChangeNotSaved(repositoryHash: hash)
        }
    }

    /// Section 3.7: git's "transport 'file' not allowed" becomes M4 and LOG7 (`run` only). Round 6d (T10): "transport 'git'
    /// not allowed" (a `git:` remote, unencrypted and unauthenticated, refused by `GIT_ALLOW_PROTOCOL`) becomes M28
    /// (`gitProtocolRemote`, detail the remote's name when it is a plain one) and LOG7 `reason=git-protocol`.
    private func mapRefusedFileTransport(_ result: GitCommandResult, after: HostGitAfterCall, args: [String]) {
        guard !after.verb.isEmpty, !result.ok else { return }
        let kind: HostGitNotice.Kind
        let reason: String
        if result.stderr.contains("transport 'file' not allowed") {
            kind = .localRemote
            reason = "local-remote"
        } else if result.stderr.contains("transport 'git' not allowed") {
            kind = .gitProtocolRemote
            reason = "git-protocol"
        } else {
            return
        }
        let common = after.location?.commonDirectory
        let hash = common.map { HostGitNotices.repositoryHash(commonDirectory: $0) } ?? "-"
        let logVerb = HostGitArgs.logVerb(after.verb)
        HostGitNotices.log("hostgit.transport.refused repo=\(hash) verb=\(logVerb) reason=\(reason)", dedupeKey: nil)
        HostGitNotices.post(HostGitNotice(
            kind: kind, commonDirectory: common, workTree: after.location?.workTree, redactedKeys: [],
            verb: logVerb, detail: HostGitArgs.remoteName(args)))
    }

    /// What `prepareHardened` hands `prepareSpawn`: the command, the after-call record, the repository lock a
    /// config-writing call holds, and the data root the journal entry was written under.
    private struct HostGitHardenedSpawn {
        let command: HostGitPreparedCommand
        let after: HostGitAfterCall
        let held: HostGitHeldRepositoryLock?
        let dataRoot: URL
        /// What the no-location rule accepted for an `init` or a `clone`, checked again before the spawn and after it.
        let target: HostGitNoLocationTarget
        /// Round 6f (RB-11): set for an inert located call inside a root: bounded, and a kill at the bound refuses.
        let unprofiledRead: HostGitUnprofiledRead?
        /// Round SB1 (region 2): what a confined call keeps from the decision to the after-call steps (its plan, its leased
        /// area, the helper, the compiled profile); nil for every call with the switch off, an ungoverned call and a
        /// read the confinement could not cover.
        let confinement: HostGitConfinementSpawnInfo?
    }

    // MARK: - Host git confinement (round SB1; freeze (b.8) regions 1 and 4)

    /// What `confineCall` decided.
    private enum HostGitConfinementResolution {
        /// Not confined: the switch's call is ungoverned, or a read the confinement could not cover (runs as before).
        case unconfined
        /// With the command to run when its argument files were moved into the area (`--pathspec-from-file`).
        case confined(HostGitConfinementSpawnInfo, command: HostGitPreparedCommand)
        /// A write that cannot be confined: refused before anything is spawned.
        case refused(HostGitRefusal)
    }

    /// Whether the call's commit is signed (class G): a commit-making verb whose signing plan signs, or a caller's own `-S`
    /// or `--gpg-sign` (plumbing passes it). Over-inclusive is safe (class G only adds reads); never consulted with the
    /// switch off.
    private static func confinedCallSigns(
        args: [String], arguments: [String], callerEnvironment: [String: String], userPrograms: HostGitUserPrograms,
        keepsRepositoryPrograms: Bool, trust: HostGitTrustSnapshot, inherited: [String: String], isGit: Bool
    ) -> Bool {
        guard isGit else { return false }
        if arguments.contains(where: { $0 == "-S" || $0.hasPrefix("--gpg-sign") || ($0.hasPrefix("-S") && $0.count > 2) }) {
            return true
        }
        guard HostGitArgs.makesCommits(args) else { return false }
        let plan = HostGitHardening.signingPlan(
            arguments: arguments, callerEnvironment: callerEnvironment, userPrograms: userPrograms,
            keepsRepositoryPrograms: keepsRepositoryPrograms,
            defaultPrograms: keepsRepositoryPrograms
                ? .notLookedUp : .located(inheritedEnvironment: inherited, trust: trust))
        return plan.decision != .unsigned
    }

    /// Removes the staging call folder of a set-up the call made before it was refused (the placeholder of a clone goes
    /// with the target's last reference).
    private static func discardSetupStage(_ target: HostGitNoLocationTarget) {
        #if !os(Windows)
        switch target {
        case .none:
            break
        case .initialise(_, _, _, let stage):
            stage?.removeCall(verb: HostGitSetupVerb.initialise.rawValue)
        case .clone(_, _, _, _, _, let stage):
            stage?.removeCall(verb: HostGitSetupVerb.clone.rawValue)
        }
        #endif
    }

    /// Region 1: the decision for one call, with the switch on. Leases the call's scratch area only when the call is
    /// governed and the protection is available; releases it on every path that does not hand it to the spawn. The area
    /// of a confined call is released by the call's cleanup (`prepareSpawn`).
    private func confineCall(
        isGit: Bool, location: HostGitLocation?, readLocation: HostGitReadLocation?, target: HostGitNoLocationTarget,
        verbClass: HostGitVerbClass, logVerb: String, command: HostGitPreparedCommand, signs: Bool,
        userPrograms: HostGitUserPrograms, gitLFSPath: String?, keepsRepositoryPrograms: Bool,
        trust: HostGitTrustSnapshot, cwd: String, globalConfigFile: String?, dataRoot: URL, hash: String
    ) async -> HostGitConfinementResolution {
        var setup: HostGitConfinementCall.Setup?
        var setupFolder: String?
        var stage: HostGitStage?
        switch target {
        case .none:
            break
        case .initialise(let folder, _, _, let made):
            setup = .initialise
            setupFolder = folder
            stage = made
        case .clone(let parent, _, _, _, _, let made):
            setup = .clone
            setupFolder = parent
            stage = made
        }
        var call = HostGitConfinementCall(
            isGit: isGit, location: location, readLocation: readLocation, setup: setup, setupFolder: setupFolder,
            stage: stage?.call.path, verbClass: verbClass, arguments: command.arguments,
            environment: command.environment, signs: signs, userPrograms: userPrograms, gitLFSPath: gitLFSPath,
            keepsRepositoryPrograms: keepsRepositoryPrograms, trust: trust,
            workingDirectory: target.spawnDirectory?.path ?? cwd, gitPath: command.executablePath,
            globalConfigFile: globalConfigFile)
        // An ungoverned call (an exempt location, a location outside every root, a program that is not git) runs as before:
        // no area, no wait for the self-test.
        guard HostGitConfinementAdapter.governed(call) else { return .unconfined }

        let state = HostGitConfinementAdapter.state
        var status = await state.status()
        #if DEBUG
        if let forced = HostGitTestHooks.confinementStatus { status = forced }
        #endif
        var area: HostGitConfinementArea?
        if status == .available, let key = HostGitConfinementAdapter.leaseKey(call) {
            area = state.leaseArea(repository: key)
        }
        func unavailable(_ reason: HostGitConfinementUnavailable) -> HostGitConfinementResolution {
            area?.release()
            guard verbClass != .read else {
                HostGitNotices.log(
                    "hostgit.confine.unavailable repo=\(hash) verb=\(logVerb) reason=\(reason.rawValue) read=1",
                    dedupeKey: "confine.unavailable.read.\(hash).\(reason.rawValue)")
                return .unconfined
            }
            HostGitRunnerLog.refused(hash: hash, verb: logVerb, code: "confine-" + reason.rawValue)
            HostGitRunnerLog.post(
                .confinementUnavailable, location: location, workTree: location == nil ? setupFolder : nil,
                verb: logVerb, detail: reason.rawValue)
            return .refused(HostGitRefusal.confinementUnavailable(reason, repositoryHash: hash))
        }
        // `runPathspecFile` (ruling R-3): the pathspec file git reads moves into the leased area's `args` folder, which the
        // confined git can read without an extra slot; the argument names the new path. Written with exclusive create. An
        // area that cannot hold it makes the call unavailable (a write is refused, nothing runs without its file).
        var spawned = command
        if let pending = HostGitConfinementAdapter.pendingPathspecFile, let area,
           let index = command.arguments.firstIndex(of: "--pathspec-from-file=" + pending.path)
        {
            guard let placed = HostGitConfinementAdapter.writeArgumentFile(pending.contents, named: "pathspec", in: area)
            else { return unavailable(.scratchUnavailable) }
            var arguments = command.arguments
            arguments[index] = "--pathspec-from-file=" + placed
            spawned = HostGitPreparedCommand(
                executablePath: command.executablePath, arguments: arguments, environment: command.environment)
            call.arguments = arguments
        }
        let request = HostGitConfinementAdapter.request(
            call, switchOn: true, roots: state.roots(), area: area, dataRoot: dataRoot)
        switch HostGitConfinement.decide(request, status: status) {
        case .off, .notGoverned:
            area?.release()
            return .unconfined
        case .unavailable(let reason):
            return unavailable(reason)
        case .confined(let plan):
            guard let area else { return unavailable(.scratchUnavailable) }
            guard let helper = HostGitConfinementAdapter.helperPath() else { return unavailable(.helperMissing) }
            let blob = await state.compiledProfile(for: plan)
            HostGitNotices.log(
                "hostgit.confine.call repo=\(hash) verb=\(logVerb) class=\(plan.profileClass.rawValue) "
                    + "profile=\(blob == nil ? "text" : "compiled")",
                dedupeKey: nil)
            return .confined(
                HostGitConfinementSpawnInfo(plan: plan, area: area, helperPath: helper, blob: blob, state: state),
                command: spawned)
        }
    }

    /// The command a call is spawned as: with the switch off (or an unconfined call) `command` itself, byte for byte; a
    /// confined one the helper's command line around it (`HostGitConfinement.wrap`: the helper, the protocol version, the
    /// class, the 43 values, `--`, git and its arguments; `TMPDIR` = the area's `tmp`). The argument ceiling
    /// (`pointAtExecutable`) therefore counts the helper's prefix.
    private static func spawnCommand(
        _ command: HostGitPreparedCommand, confinement: HostGitConfinementSpawnInfo?
    ) -> HostGitPreparedCommand {
        guard let confinement else {
            #if DEBUG
            HostGitTestHooks.spawnedCommand?(command)
            #endif
            return command
        }
        let wrapped = HostGitConfinement.wrap(
            executable: command.executablePath, arguments: command.arguments, environment: command.environment,
            plan: confinement.plan, helperPath: confinement.helperPath)
        // The confined call's environment (review r1, N3 and the classifier's English forms): no `DYLD_*` reaches the
        // helper or the git it starts, and git's messages are in English, because `classify` reads git's own words.
        var environment = wrapped.environment.filter { !$0.key.hasPrefix("DYLD_") }
        Self.pinConfinedMessageLocale(&environment)
        let confined = HostGitPreparedCommand(
            executablePath: wrapped.executable, arguments: wrapped.arguments, environment: environment)
        #if DEBUG
        HostGitTestHooks.spawnedCommand?(confined)
        #endif
        return confined
    }

    /// What the classifier needs from the locale: git's messages (and the C library's `strerror` text) in English, and
    /// nothing else changed. The message category is pinned: `LC_MESSAGES=C`, and `LANGUAGE` (GNU gettext's list, which
    /// beats `LC_MESSAGES`) dropped. A set `LC_ALL` would override `LC_MESSAGES`, so it is dissolved into the categories it
    /// stood for (`LC_CTYPE`, `LC_COLLATE`, `LC_NUMERIC`, `LC_MONETARY`, `LC_TIME`: the same effective locale as before
    /// for everything but messages); `LANG` is the lowest of all and needs no change. So with the switch on, a user's
    /// character classes, collation and formats still apply to git, its hooks, filters and helpers; only the language of
    /// git's own messages is English, as it is for the app's other git calls whose text the app reads. With the switch
    /// off this is never called: the environment is byte-identical to the one the rule prepared.
    static func pinConfinedMessageLocale(_ environment: inout [String: String]) {
        if let all = environment.removeValue(forKey: "LC_ALL"), !all.isEmpty {
            for category in ["LC_CTYPE", "LC_COLLATE", "LC_NUMERIC", "LC_MONETARY", "LC_TIME"] {
                environment[category] = all
            }
        }
        environment["LC_MESSAGES"] = "C"
        environment.removeValue(forKey: "LANGUAGE")
    }

    /// What `classify` is given as standard error (review r1, M2; fix round 1, "for the app writer"): everything the call's
    /// capture holds, a call that was killed included (its partial output may already hold the refusal). A capture that
    /// DROPPED part of the stream (a call that drains past its limit keeps only the first `limit` bytes, so git's last
    /// line, where its fatal message stands, is missing) is passed as its first 128 KiB, then a filler of lines that decide
    /// nothing, so that the string is longer than 256 KiB: `classify` then reads the head and the tail, knows that a
    /// middle was not read, and a failed call with no deciding line reads as a refusal inside (the safe side).
    /// - `droppedPart`: the call's output passed its limit and this stream kept (nearly) all the limit allows. The runner's
    ///   readers deliver chunks of at most a few hundred KiB, so a stream that kept less than the limit less one MiB did not
    ///   overflow, whatever the other stream did.
    static func confinedStderr(_ captured: String, overflowed: Bool, keptBytes: Int, limit: Int) -> String {
        guard overflowed, keptBytes + (1 << 20) > limit else { return captured }
        // The classifier's bound is 256 KiB, read as the first and the last 128 KiB (the module's own constants are not
        // visible here; a test pins that this string is over the bound).
        let bound = 256 * 1024
        let half = bound / 2
        var head = Array(captured.utf8.prefix(half))
        if let last = head.lastIndex(of: UInt8(ascii: "\n")) { head.removeSubrange((last + 1)...) } else { head = [] }
        // The filler alone is longer than the classifier's whole bound, so the result is over it whatever the head holds.
        let line = "(Nucleic: standard error was cut here)\n"
        let filler = String(repeating: line, count: bound / line.utf8.count + 2)
        return String(decoding: head, as: UTF8.self) + filler
    }

    /// Region 4: after the child ended (and `finishAfterCall` ran its identity check), the outcome of a confined call:
    /// the helper's status byte and git's own words, read by the module's `classify`.
    /// - `.helperFailed`: git never ran. One self-test re-run is asked for (bounded by the module), the call throws M117;
    ///   it is NEVER run again, confined or not.
    /// - `.refusedInsideLocation`: a link led a write out of the project. The repository is quarantined (as any change
    ///   found during a call is), the cleanup runs, the notice M118 is posted and the call throws.
    /// - `.acceptedLoss`, `.refusedElsewhere`: a log line only; the call's own result stands (git's failure, if any).
    private func finishConfinement(
        _ info: HostGitConfinementSpawnInfo?, child: GitSpawnedProcess, status: Int32?, stderr: String,
        after: HostGitAfterCall, target: HostGitNoLocationTarget, cleanup: @Sendable () -> Void
    ) async throws {
        guard let info else { return }
        let statusByte = child.takeConfinementStatusByte()
        let outcome = HostGitConfinement.classify(
            status: status, stderr: stderr, statusByte: statusByte, plan: info.plan)
        let logVerb = HostGitArgs.logVerb(after.verb)
        let gitDirectory = after.location?.commonDirectory ?? target.gitDirectory
        let hash = gitDirectory.map { HostGitNotices.repositoryHash(commonDirectory: $0) } ?? "-"
        switch outcome {
        case .clean:
            return
        case .acceptedLoss(let loss):
            HostGitNotices.log(
                "hostgit.confine.accepted repo=\(hash) verb=\(logVerb) loss=\(loss.rawValue)", dedupeKey: nil)
        case .refusedElsewhere:
            HostGitNotices.log("hostgit.confine.denied-outside repo=\(hash) verb=\(logVerb)", dedupeKey: nil)
        case .helperFailed(let code):
            await info.state.helperFailed(code: code)
            HostGitRunnerLog.refused(hash: hash, verb: logVerb, code: "confine-helper-failed")
            HostGitRunnerLog.post(
                .confinementUnavailable, location: after.location,
                workTree: after.location == nil ? target.gitDirectory.flatMap { HostPathBytes.parent($0) } : nil,
                verb: logVerb, detail: HostGitConfinementUnavailable.helperRefused.rawValue)
            throw HostGitRefusal.confinementUnavailable(.helperRefused, repositoryHash: hash)
        case .refusedInsideLocation(let halfDone):
            if let gitDirectory {
                HostGitQuarantine.add(
                    repositoryHash: HostGitProfile.repositoryKey(commonDirectory: gitDirectory),
                    commonDirectory: gitDirectory, commonIdentity: after.identity?.common)
            }
            HostGitNotices.log(
                "hostgit.confine.refused-inside repo=\(hash) verb=\(logVerb) markers=\(halfDone.markers.count)",
                dedupeKey: nil)
            HostGitNotices.log("hostgit.quarantine repo=\(hash) cause=confined-refusal", dedupeKey: nil)
            HostGitRunnerLog.post(
                .confinedRefusal, location: after.location, workTree: after.location?.workTree, verb: logVerb,
                detail: nil)
            cleanup()   // clears the journal entry, releases the repository lock and the area
            throw HostGitRefusal.confinedWriteStoppedOutside(repositoryHash: hash, halfDone: halfDone)
        }
    }

    /// Round 6f (review RB, RB-11; H3-D133; the package's correction two, h3-sdk-int-4): an inert located call inside an
    /// agent-writable root, a read that runs without the profile. It runs with at most `unprofiledReadTimeout`.
    /// Round 6g (review RA, RA6f-5; H3-D133 revised): a kill at that bound (not a cancellation), when the bound was the
    /// binding one (`capped`), throws `readTimedOut` (M38): a read without the profile that did not answer in time. A
    /// kill at a caller's own shorter bound stays the caller's `GitError.timedOut`.
    private struct HostGitUnprofiledRead: Sendable {
        let location: HostGitLocation
        let repositoryHash: String
        let verb: String

        /// The cap: `unprofiledReadTimeout` (DEBUG: `HostGitTestHooks.unprofiledReadTimeout` while set).
        private var cap: TimeInterval {
            #if DEBUG
            return HostGitTestHooks.unprofiledReadTimeout ?? GitRunner.unprofiledReadTimeout
            #else
            return GitRunner.unprofiledReadTimeout
            #endif
        }

        /// The call's bound: the caller's, capped at `unprofiledReadTimeout` (a caller's 0, no bound, gets the cap too).
        func bound(_ timeout: TimeInterval) -> TimeInterval {
            timeout > 0 ? min(timeout, cap) : cap
        }

        /// Round 6g (RA6f-5): whether the cap, not the caller's `timeout`, is the call's bound (a caller's 0 or less
        /// has none; a caller's bound equal to the cap counts as the caller's).
        func capped(_ timeout: TimeInterval) -> Bool {
            timeout <= 0 || cap < timeout
        }

        /// LOG2 `code=read-timed-out`, M38's notice, and the refusal to throw.
        func timedOut() -> HostGitRefusal {
            HostGitRunnerLog.refused(hash: repositoryHash, verb: verb, code: "read-timed-out")
            HostGitRunnerLog.postLocationNotice(
                .readTimedOut, commonDirectory: location.commonDirectory, workTree: location.workTree, verb: verb)
            return HostGitRefusal.location(.readTimedOut, repositoryHash: repositoryHash)
        }
    }

    /// Round 6f (RB-11, H3-D133): the bound of a read without the profile inside an agent-writable root (the package's
    /// `HostGitHardening.unprofiledReadTimeout`).
    static let unprofiledReadTimeout: TimeInterval = 30

    /// A call the rule answers without spawning git: no repository for a read (3.5.1 step 7), nothing to commit or a
    /// failed pre-check (3.12.4), a failed LFS step (3.11). The spawn paths return `result` as the call's result.
    private struct HostGitImmediateResult: Error {
        let result: GitCommandResult
    }

    /// Runs its action at most once, whoever calls first (the after-steps or the spawn path's `defer`).
    private final class HostGitOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var action: (@Sendable () -> Void)?

        init(_ action: @escaping @Sendable () -> Void) {
            self.action = action
        }

        func run() {
            let pending: (@Sendable () -> Void)? = lock.withLock {
                let taken = action
                action = nil
                return taken
            }
            pending?()
        }
    }

    /// The repository's `HostGitRepositoryLock` held across the spawn of a config-writing call, from its before-listing to
    /// its installed replay (3.12.2, H3-D105). `withLock` is scoped, so a detached task holds it until `release()`, which
    /// is idempotent. The holder never calls anything that takes the same lock while it holds it. Round 4a: the
    /// detached task, once it holds the in-process lock, also takes `P/.lock` (the cross-process half) and only then
    /// reports the lock held. `release()` lets go of `P/.lock` first (closing its descriptor at once), then wakes the task,
    /// which leaves the in-process lock: the reverse order. Nothing here waits for the in-process lock while holding
    /// `P/.lock`.
    private final class HostGitHeldRepositoryLock: @unchecked Sendable {
        private let state = NSLock()
        private var released = false
        private var waiter: CheckedContinuation<Void, Never>?
        private var fileLock: HostGitRepositoryFileLock?

        private init() {}

        /// Returns once both halves are held; a failure (and nothing held) when `P/.lock` was not taken within its bound
        /// (`repositoryBusy`, M26) or cannot be used (`buildFailed`: a link, not a regular file; round 6e, review A1 S3-6).
        /// Round 6f: also `repositoryBusy` when the in-process lock was not handed over by the same one deadline.
        /// Round 6g (review RA, RA6f-8): one fresh deadline per acquisition (`Context.current` is taken here, not the one
        /// `readLocation` used), so a config-writing call can wait up to about 2 × `fileLockWaitBound` before M26: once in
        /// `readLocation`, once here.
        /// The in-process lock and the file lock's context (the bound and the test hooks, task-local values) are taken
        /// here, in the calling task, since the detached task inherits no task-local value.
        static func acquire(key: String, dataRoot: URL) async -> Result<HostGitHeldRepositoryLock, HostGitProfileFailure> {
            let held = HostGitHeldRepositoryLock()
            let lock = HostGitRepositoryLock.forRepository(hash: key)
            let context = HostGitRepositoryFileLock.Context.current
            #if DEBUG
            // The tests' log capture is a task-local too: carried the same way, so that the lines written while the lock
            // is taken (`hostgit.profile.busy`, `hostgit.profile.lock`) reach it (fix round 6c, G7). Release: unchanged.
            let capture = HostGitNotices.testCapture
            #endif
            let failure: HostGitProfileFailure? = await withCheckedContinuation {
                (acquired: CheckedContinuation<HostGitProfileFailure?, Never>) in
                let hold: @Sendable () async -> Void = {
                    // Round 6f (found by W3; integration 5a open item d, H3-D134): the in-process wait ends at the call's
                    // one deadline (`context.deadline`, taken in the calling task), as `readLocation`'s does. The body
                    // below never throws, so a throw is only `withLock(until:)` giving up (it wrote `hostgit.profile.busy
                    // … site=in-process`): the body did not run and `acquired` was not resumed, so it is resumed here,
                    // once, with `repositoryBusy` (M26).
                    do {
                        try await lock.withLock(until: context.deadline) {
                            switch await lock.takeFileLockOutcome(dataRoot: dataRoot, site: "call", context: context) {
                            case .busy:
                                acquired.resume(returning: .repositoryBusy)
                            case .refused:
                                acquired.resume(returning: .buildFailed)
                            case .taken(let file):
                                held.state.withLock { held.fileLock = file }
                                acquired.resume(returning: nil)
                                await held.waitForRelease()
                            }
                        }
                    } catch {
                        acquired.resume(returning: .repositoryBusy)
                    }
                }
                Task.detached {
                    #if DEBUG
                    await HostGitNotices.$testCapture.withValue(capture) { await hold() }
                    #else
                    await hold()
                    #endif
                }
            }
            if let failure { return .failure(failure) }
            return .success(held)
        }

        func release() {
            let (pending, file): (CheckedContinuation<Void, Never>?, HostGitRepositoryFileLock?) = state.withLock {
                released = true
                let taken = waiter
                waiter = nil
                let held = fileLock
                fileLock = nil
                return (taken, held)
            }
            file?.release()
            pending?.resume()
        }

        private func waitForRelease() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let now: Bool = state.withLock {
                    if released { return true }
                    waiter = continuation
                    return false
                }
                if now { continuation.resume() }
            }
        }
    }

    /// The runner's log lines (section 3.13) and notices (3.10), all through `HostGitNotices` (H3-D123).
    private enum HostGitRunnerLog {
        /// LOG2, de-duplicated per repository and reason.
        static func refused(hash: String, verb: String, code: String) {
            HostGitNotices.log(
                "hostgit.location.refused repo=\(hash) verb=\(verb) reason=\(code)", dedupeKey: "\(hash)|\(code)")
        }

        /// LOG18.
        static func after(
            hash: String, verb: String, replayed: Int, replay: String, fixed: Int, links: String, head: String
        ) {
            HostGitNotices.log(
                "hostgit.profile.after repo=\(hash) verb=\(verb) replayed=\(replayed) replay=\(replay) "
                    + "fixedPointers=\(fixed) links=\(links) head=\(head) pruned=0",
                dedupeKey: nil)
        }

        static func post(
            _ kind: HostGitNotice.Kind, location: HostGitLocation?, workTree: String?, verb: String, detail: String?
        ) {
            HostGitNotices.post(HostGitNotice(
                kind: kind, commonDirectory: location?.commonDirectory, workTree: workTree ?? location?.workTree,
                redactedKeys: [], verb: verb, detail: detail))
        }

        /// M3 and its variants (M15, M21 to M25), or M8; nothing for `noRepository`, which has no message. Round 6d: the
        /// kind and the detail code come from the refusal itself (`noticeKind`, `detailCode`), so every cause has its own
        /// banner (delta review 9: the code was nil).
        static func postLocationNotice(
            _ refusal: HostGitLocationRefusal, commonDirectory: String?, workTree: String?, verb: String
        ) {
            guard let kind = refusal.noticeKind else { return }
            HostGitNotices.post(HostGitNotice(
                kind: kind, commonDirectory: commonDirectory, workTree: workTree, redactedKeys: [], verb: verb,
                detail: refusal.detailCode))
        }

        /// LOG2's `reason=` code of a location refusal (round 6d: the refusal's own `detailCode`).
        static func code(_ refusal: HostGitLocationRefusal) -> String {
            refusal.detailCode
        }
    }

    /// The runner's own reading of git argv (the forms of 3.3 and 3.12.4 the runner decides on). Global options are
    /// skipped exactly as `GitCredentialPolicy.subcommand(of:)` and part C skip them.
    private enum HostGitArgs {
        private static let globalOptionsWithValue: Set<String> = [
            "-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--super-prefix", "--config-env",
        ]

        /// Round 6d (review 10): an option is an argument whose first BYTE is `-` (as for `HostGitArgv.verbIndex`).
        static func verbIndex(_ args: [String]) -> Int? {
            var index = 0
            while index < args.count {
                guard HostPathBytes.startsWithDash(args[index]) else { return index }
                index += globalOptionsWithValue.contains(args[index]) ? 2 : 1
            }
            return nil
        }

        static func afterVerb(_ args: [String]) -> [String] {
            guard let index = verbIndex(args) else { return [] }
            return Array(args[(index + 1)...])
        }

        static func logVerb(_ verb: String) -> String {
            verb.isEmpty ? "-" : verb
        }

        /// By bytes (round 6d): a trailing `/` is the byte 0x2F.
        static func join(_ directory: String, _ name: String) -> String {
            HostGitPaths.hasSuffix(directory, "/") ? directory + name : directory + "/" + name
        }

        /// By bytes (round 6d): absolute when the first byte is `/` (a `/` followed by a combining mark is one cluster).
        static func absolute(_ path: String, cwd: String) -> String {
            path.utf8.first == HostPathBytes.slash ? path : join(cwd, path)
        }

        static func beforeDoubleDash(_ rest: [String]) -> [String] {
            guard let index = rest.firstIndex(of: "--") else { return rest }
            return Array(rest[..<index])
        }

        static func positionals(_ rest: [String]) -> [String] {
            var result: [String] = []
            var afterDoubleDash = false
            for argument in rest {
                if afterDoubleDash || !HostPathBytes.startsWithDash(argument) || argument == "-" {
                    result.append(argument)
                } else if argument == "--" {
                    afterDoubleDash = true
                }
            }
            return result
        }

        /// Section 3.12.4 (M13): the verbs that write the work tree from objects.
        static func writesWorkTreeFromObjects(_ args: [String]) -> Bool {
            guard let index = verbIndex(args) else { return false }
            let rest = Array(args[(index + 1)...])
            let before = beforeDoubleDash(rest)
            switch args[index] {
            case "checkout", "switch", "restore", "merge", "rebase", "cherry-pick", "revert":
                return true
            case "reset":
                return before.contains { ["--hard", "--merge", "--keep"].contains($0) }
            case "stash":
                return rest.first == "apply" || rest.first == "pop"
            case "read-tree":
                // Round 6g (review RB, RB6f-3; H3-D148): `-u` in any short-option cluster (`-mu`) counts, by the one rule.
                return HostGitLFS.readTreeUpdatesTheWorkTree(rest)
            case "worktree":
                return rest.first == "add" && !before.contains("--no-checkout")
            default:
                return false
            }
        }

        /// `stash`, `stash push` (or `save`), or `stash` with options only: the forms that set changes aside; and `stash
        /// create`, which builds the same stash commit (and compares the work tree the same way) without storing it.
        static func isStashPush(_ args: [String]) -> Bool {
            guard let index = verbIndex(args), args[index] == "stash" else { return false }
            guard index + 1 < args.count else { return true }
            let first = args[index + 1]
            return first == "push" || first == "save" || first == "create" || HostPathBytes.startsWithDash(first)
        }

        /// The calls the autostash gate refuses while an autostash exists (round 6d, delta review 8 F1; round 6e, review
        /// A1 S2-1): every form of `merge`, `pull`, `commit`, `rebase`, `cherry-pick`, `revert` and `am`, except a lone
        /// `--quit` (`<verb> --quit`, nothing else after the verb).
        /// - Applied (evidence `h3-6d-w1.md`, `h3-6d-review-a1.md` section (A)): `merge` (`finish`, the abort branch, the
        ///   fast-forward failure), `pull`, every `commit` (`cmd_commit`), the end of a rebase (`--continue`, `--skip`,
        ///   `--abort`), and, which round 6d missed, the STARTING forms that run a child `git commit`: `cherry-pick -e`,
        ///   `revert -e` and `rebase -r` with a merge in range (2.47.3: "Applied autostash."; `sequencer.c`
        ///   `run_git_commit`). Round 6e refuses every form of these verbs rather than chase each option that starts one.
        /// - Only stored, never applied, so NOT gated (review A1, section (A), confirmed by experiment on 2.47.3 and by
        ///   git's source at v2.39.0 and v2.54.0): `checkout`, `reset` in every form (`--merge`, `--hard`, `--keep`,
        ///   `--soft`, mixed: `remove_branch_state` runs `git stash store`), `stash` in every form, and the `--quit` forms
        ///   (`merge --quit`: `remove_merge_branch_state`; `rebase --quit`: `save_autostash`; `cherry-pick`, `revert`,
        ///   `am --quit`: `remove_branch_state`). Another part of round 6e relies on `reset --merge` passing this gate while
        ///   an autostash exists (the app ends its own merges with it, which keeps the autostash in the stash list): pinned
        ///   by `GitRunnerRoundSixETests.resetMergePassesTheAutostashGate`.
        /// An abbreviated `--qui` (or `--quit` beside any other argument) is gated: only the exact lone form is let through.
        static func isAutostashGated(_ args: [String]) -> Bool {
            guard let index = verbIndex(args) else { return false }
            return isAutostashGated(verb: args[index], rest: Array(args[(index + 1)...]))
        }

        static func isAutostashGated(verb: String, rest: [String]) -> Bool {
            switch verb {
            case "pull", "commit":
                return true
            case "merge", "rebase", "cherry-pick", "revert", "am":
                return !(rest.count == 1 && HostPathBytes.same(rest[0], "--quit"))
            default:
                return false
            }
        }

        /// Round 6d (T9): the verbs that make a commit git may sign (`commit.gpgSign`), for the `signingSkipped` notice.
        /// Round 6g (review RB, RB6f-8; H3-D148): the one list `HostGitCommitVerbs`, by bytes.
        static func makesCommits(_ args: [String]) -> Bool {
            guard let index = verbIndex(args) else { return false }
            return HostGitCommitVerbs.contains(args[index])
        }

        /// S0-10's config-writing calls (3.12.4), as a superset: `push -u`, `branch --track|-u|-d|-D|-c|-C`,
        /// `remote add|set-url|rename|remove|set-head|set-branches`, every `worktree add` (without `-b` git can still
        /// guess a branch from `origin/<branch>` and write its upstream: review 5, S3), `checkout` and `switch` without a
        /// `--` path list, and every `config` form that is not a read form.
        static func isConfigWriting(_ args: [String]) -> Bool {
            guard let index = verbIndex(args) else { return false }
            let rest = Array(args[(index + 1)...])
            let before = beforeDoubleDash(rest)
            switch args[index] {
            case "push":
                return before.contains { $0 == "-u" || $0 == "--set-upstream" }
            case "branch":
                let flags: Set<String> = [
                    "--track", "-t", "--set-upstream-to", "-u", "--unset-upstream", "-d", "-D", "--delete",
                    "-c", "-C", "--copy",
                ]
                return before.contains {
                    flags.contains($0) || HostGitPaths.hasPrefix($0, "--track=")
                        || HostGitPaths.hasPrefix($0, "--set-upstream-to=")
                }
            case "remote":
                let subcommand = positionals(rest).first ?? ""
                return ["add", "set-url", "rename", "remove", "rm", "set-head", "set-branches"].contains(subcommand)
            case "worktree":
                return rest.first == "add"
            case "checkout", "switch":
                return !rest.contains("--")
            case "config":
                // Round 6e (finding D): `config` reads are no longer inert queries (they run under the profile), so the
                // test is the read form itself, not the profile kind; the forms it calls a write are those of before.
                return !HostGitHardening.isConfigReadOfUsualSources(args)
            default:
                return false
            }
        }

        /// `merge` and `pull` in every form but `--ff-only` (the last of `--ff`, `--no-ff` and `--ff-only` before `--`
        /// decides, as git's option parser does), and not `merge --abort` or `merge --quit` alone. Every merge that is not a
        /// fast-forward runs `git stash create` first, which starts `git status` inside every populated submodule the index
        /// has an entry for (2.47.3 measured, 2.39.5 read: `cmd_merge`'s `save_state`, unconditional, `--no-autostash`
        /// included); a merge git can fast-forward starts none, but only `--ff-only` makes that certain before the spawn.
        /// `--abort` runs `reset --merge` and `--quit` nothing, which start none. `cherry-pick`, `revert` and `rebase`
        /// started none in the same fixture (`h3-c-fix-2.md`, E5).
        static func startsStatusInSubmodules(_ args: [String]) -> Bool {
            guard let index = verbIndex(args), args[index] == "merge" || args[index] == "pull" else { return false }
            let rest = Array(args[(index + 1)...])
            if args[index] == "merge", rest == ["--abort"] || rest == ["--quit"] { return false }
            let lastFastForwardOption = beforeDoubleDash(rest).last { ["--ff", "--no-ff", "--ff-only"].contains($0) }
            return lastFastForwardOption != "--ff-only"
        }

        /// The probe's closed argv set (review 5, N12; delta review 5, N10), with no global option before the verb:
        /// - `config --file <path> --null --list` (the listings of `S/config` and of the app's copies), and the replay's
        ///   writes to its own copy: `config --file <path>` then exactly one of `--rename-section <old> <new>`,
        ///   `--remove-section <name>`, `--unset-all <key>`, `--replace-all <key> <value>`, `--add <key> <value>`. All of
        ///   them run in the app's empty directory;
        /// - a `config` read form without `--file` (`--list`, `--get`, `--get-all`, `--get-regexp`, `--get-urlmatch`; the
        ///   user listings with `--show-scope --show-origin --includes -z`), with no option that writes.
        /// `rev-parse --show-object-format` is no longer a form: the stash gate takes the format from `S/config` (delta
        /// review 4, SC), and no other caller asked for it.
        /// Round 6g (decision a1, H3-D133 revised): also exactly `globalListing` (the user's global scope listed in the
        /// work tree, byte-equal); no other form with `--global` or `--system`. The programs probe's repository part
        /// (`config --no-includes --show-scope --show-origin -z --get-regexp <pattern>`) is a read form of the rule below.
        static func isProbeForm(_ args: [String]) -> Bool {
            guard let verb = args.first else { return false }
            let rest = Array(args.dropFirst())
            if args.count == globalListing.count,
               zip(args, globalListing).allSatisfy({ HostPathBytes.same($0, $1) })
            {
                return true
            }
            switch verb {
            case "config":
                if rest.first == "--file" {
                    guard rest.count >= 3 else { return false }
                    let operation = Array(rest.dropFirst(2))
                    switch operation.first {
                    case "--null": return operation == ["--null", "--list"]
                    case "--rename-section", "--replace-all", "--add": return operation.count == 3
                    case "--remove-section", "--unset-all": return operation.count == 2
                    default: return false
                    }
                }
                let reads: Set<String> = ["--list", "-l", "--get", "--get-all", "--get-regexp", "--get-urlmatch"]
                let writes: Set<String> = [
                    "--add", "--replace-all", "--unset", "--unset-all", "--rename-section", "--remove-section", "--edit",
                    "-e", "--file", "-f", "--blob", "--global", "--system", "--local", "--worktree",
                ]
                return rest.contains { reads.contains($0) } && !rest.contains { writes.contains($0) }
            default:
                return false
            }
        }

        /// Round 6g (decision a1): the one probe form with `--global`: the user's global records, with git evaluating
        /// their `includeIf` against the repository the probe runs in.
        static let globalListing = ["config", "--global", "--includes", "--show-scope", "--show-origin", "-z", "--list"]

        /// A `config` get form, whose status 1 means "not found".
        static func isConfigGetForm(_ args: [String]) -> Bool {
            guard let index = verbIndex(args), args[index] == "config" else { return false }
            return args[(index + 1)...].contains { ["--get", "--get-all", "--get-regexp", "--get-urlmatch"].contains($0) }
        }

        /// `worktree <sub>`'s positional arguments (the values of `-b`, `-B` and `--reason` skipped).
        private static func worktreePositionals(_ args: [String]) -> (subcommand: String, positionals: [String])? {
            guard let index = verbIndex(args), args[index] == "worktree", index + 1 < args.count else { return nil }
            var result: [String] = []
            var afterDoubleDash = false
            var cursor = index + 2
            while cursor < args.count {
                let argument = args[cursor]
                if afterDoubleDash || !HostPathBytes.startsWithDash(argument) || argument == "-" {
                    result.append(argument)
                } else if argument == "--" {
                    afterDoubleDash = true
                } else if ["-b", "-B", "--reason"].contains(argument) {
                    cursor += 1
                }
                cursor += 1
            }
            return (args[index + 1], result)
        }

        /// `<path>` of `worktree remove --force <path>`.
        static func worktreeRemovePath(_ args: [String], cwd: String) -> String? {
            guard let parsed = worktreePositionals(args), parsed.subcommand == "remove",
                  args.contains("--force") || args.contains("-f"),
                  let path = parsed.positionals.first
            else { return nil }
            return absolute(path, cwd: cwd)
        }

        /// The one path the fix-up may touch: `<path>` of `worktree add`, `<new>` of `worktree move` (3.12.4).
        static func worktreeFixUpPath(_ args: [String], cwd: String) -> String? {
            guard let parsed = worktreePositionals(args) else { return nil }
            switch parsed.subcommand {
            case "add": return parsed.positionals.first.map { absolute($0, cwd: cwd) }
            case "move": return parsed.positionals.count >= 2 ? absolute(parsed.positionals[1], cwd: cwd) : nil
            default: return nil
            }
        }

        private struct UnreadablePathspecFile: Error {}

        /// The paths of a `commit --pathspec-from-file=<f>` (the file `runPathspecFile` wrote); nil when the call has none.
        /// Throws for standard input or a file that cannot be read.
        static func pathspecFilePaths(_ args: [String], cwd: String) throws -> [String]? {
            guard let index = verbIndex(args) else { return nil }
            var file: String?
            var nul = false
            var cursor = index + 1
            while cursor < args.count {
                let argument = args[cursor]
                if argument == "--" { break }
                if let named = HostGitPaths.dropping("--pathspec-from-file=", from: argument) {
                    file = named
                } else if argument == "--pathspec-from-file", cursor + 1 < args.count {
                    file = args[cursor + 1]
                    cursor += 1
                } else if argument == "--pathspec-file-nul" {
                    nul = true
                }
                cursor += 1
            }
            guard let file else { return nil }
            guard file != "-", !file.isEmpty else { throw UnreadablePathspecFile() }
            let data: Data
            do {
                data = try SessionFileOpen.readRegularFile(absolute(file, cwd: cwd), limit: 256 << 20)
            } catch {
                throw UnreadablePathspecFile()
            }
            // Round 6d (review 10): each path is the file's own bytes; a path that is not UTF-8 cannot be handed to the
            // pre-check as git reads it (a repaired string names another file), so the call is refused.
            let separator: UInt8 = nul ? 0 : 0x0A
            var paths: [String] = []
            for piece in data.split(separator: separator, omittingEmptySubsequences: true) {
                guard let path = HostPathBytes.validUTF8(piece) else { throw UnreadablePathspecFile() }
                paths.append(path)
            }
            return paths
        }

        /// M4's remote name: the first positional after the verb when it is a plain name, never a path or URL.
        static func remoteName(_ args: [String]) -> String? {
            guard let first = positionals(afterVerb(args)).first else { return nil }
            return isPlainName(first) ? first : nil
        }

        /// M12's filter name, from git's "clean filter '<d>' failed" or "smudge filter '<d>' failed".
        static func failedFilterName(_ stderr: String) -> String? {
            for marker in ["clean filter '", "smudge filter '"] {
                guard let start = stderr.range(of: marker) else { continue }
                let tail = stderr[start.upperBound...]
                guard let end = tail.firstIndex(of: "'") else { continue }
                let name = String(tail[..<end])
                if isPlainName(name) { return name }
            }
            return nil
        }

        /// 1 to 40 ASCII letters, digits, `.`, `_` and `-`.
        private static func isPlainName(_ text: String) -> Bool {
            guard !text.isEmpty, text.unicodeScalars.count <= 40, !HostPathBytes.startsWithDash(text) else { return false }
            return text.unicodeScalars.allSatisfy { scalar in
                switch scalar.value {
                case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2E, 0x5F, 0x2D: return true
                default: return false
                }
            }
        }
    }

    /// M14's reading of an index `GitIndexFile.checked` accepted: whether any entry's mode is a gitlink (`160000`).
    private enum HostGitIndexModes {
        /// Whether the index holds a gitlink (`160000`) that git could compare with the work tree, and so start `git status`
        /// inside. With `skipWorktreeCovers` an entry that carries `skip-worktree` (bit `0x4000` of the extended flags,
        /// which git never compares with the work tree) does not count: the merge's shield marks every gitlink of the
        /// checked copy that way (`GitRunner.withGitlinksShielded`). Anything the loose walk cannot follow counts as holding
        /// one.
        static func containsGitlink(_ bytes: [UInt8], idLength: Int, skipWorktreeCovers: Bool = false) -> Bool {
            func be32(_ offset: Int) -> UInt32 {
                bytes[offset..<(offset + 4)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            }
            func be16(_ offset: Int) -> UInt16 {
                UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
            }
            guard bytes.count >= 12 + idLength else { return true }
            let version = Int(be32(4))
            let count = Int(be32(8))
            let end = bytes.count - idLength
            let flagsOffset = 40 + idLength
            var offset = 12
            for _ in 0..<count {
                guard flagsOffset + 2 <= end - offset else { return true }
                if be32(offset + 24) == 0o160000 {
                    guard skipWorktreeCovers, version >= 3,
                          be16(offset + flagsOffset) & 0x4000 != 0,
                          flagsOffset + 4 <= end - offset,
                          be16(offset + flagsOffset + 2) & 0x4000 != 0
                    else { return true }
                }
                var nameStart = offset + flagsOffset + 2
                if be16(offset + flagsOffset) & 0x4000 != 0 { nameStart += 2 }
                if version == 4 {
                    // The prefix-strip length: a varint whose bytes carry 0x80 while more follow.
                    while nameStart < end, bytes[nameStart] & 0x80 != 0 { nameStart += 1 }
                    nameStart += 1
                }
                guard nameStart <= end, let nul = bytes[nameStart..<end].firstIndex(of: 0) else { return true }
                offset = version == 4 ? nul + 1 : offset + ((nameStart - offset + (nul - nameStart) + 8) & ~7)
            }
            return false
        }
    }

    /// The after-call link check of 3.12.4: every link of `S` must still name its child of `C`.
    private enum HostGitProfileLinks {
        static let names = ["HEAD", "objects", "refs", "packed-refs", "reftable", "worktrees", "rr-cache", "lfs", "shallow"]

        /// The names whose entry in `S` is no longer that link (replaced by a file or a folder, or gone).
        static func replaced(profile: String, commonDirectory: String) -> [String] {
            names.filter { name in
                let path = HostGitArgs.join(profile, name)
                let attributes = try? FileManager.default.attributesOfItem(atPath: path)
                guard (attributes?[.type] as? FileAttributeType) == .typeSymbolicLink,
                      let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path)
                else { return true }
                return target != HostGitArgs.join(commonDirectory, name)
            }
        }
    }

    /// Point `process` at the prepared absolute program and its argv (section 3.1 step 8: never through `/usr/bin/env` for
    /// git or gh). `prepareSpawn` resolved it: git and gh by the filtered search of 3.4, a pass-through program through the
    /// one shared ``resolvedSpawnTarget(executable:args:path:)`` exactly as before.
    private func pointAtExecutable(_ process: Process, prepared command: HostGitPreparedCommand) throws {
        // The single choke point for every spawn path. Over the ceiling `NSTask`
        // raises an ObjC exception rather than returning an error, and an ObjC `@throw` unwinds
        // straight through the `do`/`catch` in `spawn`/`spawnRedirected` into libdispatch and
        // `abort()` — see ``maxSpawnArguments``. Checking here converts the app-killing condition
        // into an ordinary `GitError` the caller can handle.
        if let overflow = spawnArgumentOverflow(command.arguments) {
            throw GitError.spawnFailed("\(executable): \(overflow)")
        }
        process.executableURL = URL(fileURLWithPath: command.executablePath)
        process.arguments = command.arguments
        #if DEBUG
        HostGitTestHooks.spawnedArguments?(command.arguments)
        #endif
    }

    /// How many arguments one git invocation may carry: the hard ``maxSpawnArguments`` ceiling less
    /// one reserved slot (a bare pass-through name is spawned through `/usr/bin/env`) and less the
    /// host-git rule's prefix (pins, hook switches, helpers, verb flags; `HostGitHardening.maxPrefixCount`,
    /// section 3.1). The batching budget of `runSpliced`; a pass-through program is still checked
    /// against ``maxSpawnArguments`` itself.
    /// Round SB1: with the switch on, the helper's command line (47 more arguments in front of git) is counted too; with
    /// it off this is the number it always was.
    public static var maxArguments: Int {
        maxSpawnArguments - 1 - HostGitHardening.maxPrefixCount
            - (HostGitConfinementSwitch.isOn ? HostGitConfinementAdapter.helperPrefixCount : 0)
    }

    /// Split `items` into runs that each fit in one invocation alongside `leading` fixed arguments.
    /// Returns `[]` for empty input so a caller can tell "nothing to do" from "one empty batch".
    public static func batches(_ items: [String], leading: Int) -> [[String]] {
        guard !items.isEmpty else { return [] }
        // `max(1, …)` only matters for a nonsensically long `leading`; the spawn guard still
        // rejects that case with a clean error rather than letting this loop forever.
        let room = max(1, maxArguments - leading)
        guard items.count > room else { return [items] }
        return stride(from: 0, to: items.count, by: room).map {
            Array(items[$0..<min($0 + room, items.count)])
        }
    }

    /// `run(leading + items)`, transparently split across as many invocations as the argument
    /// ceiling requires — for the commands whose trailing pathspec/rev list is sized by the repo
    /// rather than by the code (a holder's whole lock set, a branch's whole divergence).
    ///
    /// Only for arguments each invocation may carry a *subset* of: a pathspec-filtered read
    /// (`ls-tree`, `diff`), or a repeated-application write (`add`, `checkout`). A command that
    /// must see the whole set at once (a path-scoped `commit`) takes ``runPathspecFile`` instead.
    ///
    /// stdout is the batches' output concatenated in order, which is exactly what the single
    /// invocation would have produced for every format used here (NUL- and newline-delimited
    /// records, and concatenated patches). `status`/`stderr` come from the first failing batch, so
    /// `ok` still means "all of it succeeded" and existing error handling is unchanged.
    ///
    /// Round 6i (X6h-3, H3-D178): `outputLimit` (nil: `defaultOutputLimit`) bounds the batches' standard output IN TOTAL:
    /// each batch may keep only what the earlier ones left (`room`), and a batch that finds no room left refuses the call
    /// (`HostGitRefusal.outputTooLarge`, LOG2 `code=output-too-large`) before it is spawned.
    @discardableResult
    public func runSpliced(
        _ leading: [String], _ items: [String], in cwd: String, env: [String: String] = [:],
        timeout: TimeInterval = GitRunner.defaultTimeout, outputLimit: Int? = nil
    ) async throws -> GitCommandResult {
        // Empty input runs `leading` alone rather than nothing at all: for most git commands an
        // absent pathspec means "everything", so skipping the call would silently change meaning.
        let runs = Self.batches(items, leading: leading.count)
        let total = outputLimit ?? Self.defaultOutputLimit
        var stdout = ""
        var failure: GitCommandResult?
        var last: GitCommandResult?
        for batch in (runs.isEmpty ? [[]] : runs) {
            let room = total - stdout.utf8.count
            guard room > 0 else {
                let verb = HostGitArgs.verbIndex(leading).map { leading[$0] } ?? ""
                HostGitRunnerLog.refused(hash: "-", verb: HostGitArgs.logVerb(verb), code: "output-too-large")
                throw HostGitRefusal.outputTooLarge
            }
            let result = try await run(leading + batch, in: cwd, env: env, timeout: timeout, outputLimit: room)
            stdout += result.stdout
            if !result.ok, failure == nil { failure = result }
            last = result
        }
        let representative = failure ?? last
        return GitCommandResult(
            status: representative?.status ?? 0,
            stdout: stdout,
            stderr: representative?.stderr ?? "")
    }

    /// ``runSpliced`` with `checked`'s contract: trimmed stdout, or `GitError.commandFailed` when
    /// any batch exited outside `acceptStatuses`.
    @discardableResult
    public func checkedSpliced(
        _ leading: [String], _ items: [String], in cwd: String, env: [String: String] = [:],
        acceptStatuses: Set<Int32> = [0], timeout: TimeInterval = GitRunner.defaultTimeout, outputLimit: Int? = nil
    ) async throws -> String {
        let result = try await runSpliced(
            leading, items, in: cwd, env: env, timeout: timeout, outputLimit: outputLimit)
        guard acceptStatuses.contains(result.status) else {
            throw GitError.commandFailed(
                command: "git " + leading.joined(separator: " ") + " (\(items.count) paths)",
                status: result.status,
                stderr: result.stderr)
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `run(args)` with `paths` delivered through a NUL-delimited **pathspec file** instead of
    /// argv — for the commands that must see the whole set in one invocation, where
    /// ``runSpliced`` would change the meaning rather than just the shape (splitting a path-scoped
    /// `commit` would split the commit). Supported by `add`/`commit`/`checkout`/`restore`/`rm`
    /// since git 2.25.
    ///
    /// `args` must NOT carry a `--` separator or command-line pathspecs of its own; git rejects
    /// the combination.
    @discardableResult
    public func runPathspecFile(
        _ args: [String], paths: [String], in cwd: String, env: [String: String] = [:],
        timeout: TimeInterval = GitRunner.defaultTimeout, outputLimit: Int? = nil
    ) async throws -> GitCommandResult {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-pathspec-\(UUID().uuidString)")
        // NUL-delimited (`--pathspec-file-nul`) so paths containing spaces, quotes or newlines
        // survive — the same reason the argv sites pass them as discrete arguments.
        let contents = Data(paths.joined(separator: "\0").utf8)
        try contents.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let arguments = args + ["--pathspec-from-file=\(file.path)", "--pathspec-file-nul"]
        // Round SB1 (ruling R-3): with the switch on, a confined call reads its pathspec file from the leased area's `args`
        // folder (`confineCall` copies these bytes there and points the argument at the copy); a call that is not confined
        // uses the file above, as always. With the switch off this is the call above, nothing else.
        guard HostGitConfinementSwitch.isOn else {
            return try await run(arguments, in: cwd, env: env, timeout: timeout, outputLimit: outputLimit)
        }
        return try await HostGitConfinementAdapter.$pendingPathspecFile.withValue(
            HostGitPathspecFile(path: file.path, contents: contents)
        ) {
            try await run(arguments, in: cwd, env: env, timeout: timeout, outputLimit: outputLimit)
        }
    }

    /// Wall-clock bound for one invocation. Generous because it exists to catch the
    /// *pathological* hang (a blocking hook, a wedged credential helper), not to police
    /// slow-but-honest work — killing honest work is strictly worse than waiting, since the
    /// killed op (a worktree checkout, a ship's `add -A`) fails the whole flow it serves.
    /// 10 minutes clears the heaviest local ops on a real checkout (a `worktree add` of a
    /// multi-GB tree, a full-tree re-hash) even on a machine saturated by session builds —
    /// at 120s those honest ops were regularly killed (2026-08-03 canary). Network ops
    /// (clone/fetch/push) pass a larger explicit `timeout` at their call sites.
    public static let defaultTimeout: TimeInterval = 600

    /// Round 6h (supervisor's item to W1; the package's S8-1): every captured stream (standard output and standard error)
    /// has a limit, counted as the bytes arrive: `outputLimit` bytes each (nil: `defaultOutputLimit`, 64 MiB since round
    /// 6i), and never more than `readOutputLimit` (8 MiB) for a read without the profile. Past it the call throws
    /// `HostGitRefusal.outputTooLarge`: never a cut answer.
    /// Round 6i (X6h-4, H3-D178): a READ past its limit is killed (its whole process group, reaped as at a time-out). A
    /// call that is not a read (a write, a hook-firing or a network call) with a location or a set-up target is NOT
    /// killed: the runner stops keeping its output, drains the pipes to the end (still bounded by the call's time limit),
    /// runs the after-call steps with git's real exit status, and only then throws (`drains`).
    @discardableResult
    public func run(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        timeout: TimeInterval = GitRunner.defaultTimeout, outputLimit: Int? = nil
    ) async throws -> GitCommandResult {
        let captured = try await runCaptured(args, in: cwd, env: env, timeout: timeout, outputLimit: outputLimit)
        // Round 6i (X6h-3): standard output decoded once, here; standard error was decoded once by `runCaptured`.
        return GitCommandResult(
            status: captured.status, stdout: String(decoding: captured.out, as: UTF8.self), stderr: captured.err)
    }

    /// Round 6i (X-(f), H3-D176): `run` with standard output as the bytes git printed, never decoded (the carried patch: a
    /// file that is not UTF-8 must reach `git apply` unchanged). Everything else is `run`'s: the rule, the limits, the
    /// drain of a write past its limit, the refusals; standard error is decoded as in `run`.
    @discardableResult
    public func runBytes(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        timeout: TimeInterval = GitRunner.defaultTimeout, outputLimit: Int? = nil
    ) async throws -> GitBytesResult {
        let captured = try await runCaptured(args, in: cwd, env: env, timeout: timeout, outputLimit: outputLimit)
        return GitBytesResult(status: captured.status, stdout: captured.out, stderr: captured.err)
    }

    /// Round 6i (X-(f)): `run`'s body. Returns the exit status, standard output as bytes and standard error decoded once.
    /// The M4/M28 mapping (`mapRefusedFileTransport`, which reads only the status and standard error) runs here, so both
    /// `run` and `runBytes` get it; an answer the rule gives itself (`HostGitImmediateResult`) is returned as before,
    /// without it.
    private func runCaptured(
        _ args: [String], in cwd: String, env: [String: String],
        timeout: TimeInterval, outputLimit: Int?
    ) async throws -> (status: Int32, out: Data, err: String) {
        // Deliberately NOT QoS-clamped (unlike ProcessHost's agent/build children): a git child
        // here runs under `run`'s hard wall-clock bound, and it is usually work a user or a
        // control loop is blocked on (worktree creation, ship's `add -A`, the landed-check
        // diff). A `.utility` clamp confined these to efficiency cores and deprioritized their
        // I/O; under a session build/test storm that pushed honest multi-GB operations past
        // the deadline, and every git op in the app died `timedOut` (2026-08-03 canary).
        // The host-git rule (section 3.1): the Managed Git splice first, on the caller's own argv,
        // then the absolute program, the location, the profile, the pins and the environment. A
        // refusal throws before anything is spawned; a call the rule answers itself (no repository
        // for a read, nothing to commit) returns that answer. `cleanup` shreds the temp key and
        // releases what a config-writing call holds, on every exit path.
        let prepared: (
            command: HostGitPreparedCommand, after: HostGitAfterCall, cleanup: @Sendable () -> Void,
            target: HostGitNoLocationTarget, unprofiledRead: HostGitUnprofiledRead?,
            confinement: HostGitConfinementSpawnInfo?
        )
        do {
            prepared = try await prepareSpawn(args, env, cwd: cwd)
        } catch let immediate as HostGitImmediateResult {
            return (immediate.result.status, Data(immediate.result.stdout.utf8), immediate.result.stderr)
        }
        defer { prepared.cleanup() }
        let after = prepared.after
        // Round 6f (RB-11): an inert located call inside a root is bounded as a read without the profile.
        let callTimeout = prepared.unprofiledRead?.bound(timeout) ?? timeout

        // Git LFS before git's own push (section 3.11); a failed step is the call's result. The location is compared with
        // its baseline before each spawn (3.5.4): git-lfs's inside the step, after its last await (delta review 5, SF2),
        // and git's below. The first comparison, before the step, only fails early.
        try checkBeforeSpawn(after: after, cwd: cwd, cleanup: prepared.cleanup, target: prepared.target)
        do {
            try await lfsPushStep(
                args, after: after, command: prepared.command, cwd: cwd, timeout: timeout, cleanup: prepared.cleanup,
                confinement: prepared.confinement, target: prepared.target)
        } catch let immediate as HostGitImmediateResult {
            return (immediate.result.status, Data(immediate.result.stdout.utf8), immediate.result.stderr)
        }
        try checkBeforeSpawn(after: after, cwd: cwd, cleanup: prepared.cleanup, target: prepared.target)
        #if DEBUG
        HostGitTestHooks.afterLastCheck?(after.verb)
        #endif

        let process = Process()
        // Round SB1: with the switch off (or an unconfined call) the spawn command is `prepared.command` itself.
        let spawnCommand = Self.spawnCommand(prepared.command, confinement: prepared.confinement)
        try pointAtExecutable(process, prepared: spawnCommand)
        // Review 1, MF5: gh starts in the app's empty directory, which `HostGitHardening.prepare` also names as its
        // `GIT_WORK_TREE`, so the git gh runs by itself has no work tree to walk; git and every other program start in `cwd`.
        let spawnDirectory = HostGitExecutableKind.of(resolvedPath: executable) == .gh
            ? try HostGitExecutables.emptyWorkingDirectory() : cwd
        process.currentDirectoryURL = URL(fileURLWithPath: spawnDirectory)
        process.environment = spawnCommand.environment

        // Foundation leaves this invocation's pipe write-ends briefly open in the parent while it
        // forks/execs. If a *concurrent* Process spawn forks during that window, its child inherits —
        // and then holds open past its own exit — these write ends, so `readToEnd` below never sees
        // EOF and blocks on `read()` forever. Under the parallel test suite that leaks enough stuck
        // reads to exhaust libdispatch's 64-thread pool and freeze the whole process at ~0% CPU.
        // Serializing just the pipe-create → fork/exec window across every git spawn closes that
        // race without changing how git itself runs (the child still runs fully concurrently).
        let outPipe: Pipe
        let errPipe: Pipe
        let child: GitSpawnedProcess
        do {
            (outPipe, errPipe, child) = try await Self.spawn(
                process, pipes: pipeFactory,
                workingDirectory: heldWorkingDirectory(for: process, args: args, cwd: cwd, target: prepared.target),
                confinement: prepared.confinement)
        } catch {
            // Report what we actually tried to launch, not just the requested name: on Windows
            // `executable` is a bare `git` while `executableURL` is the PATH × PATHEXT match, and
            // corelibs' "The file doesn't exist" is otherwise unattributable to either the
            // resolved binary or the working directory.
            throw GitError.spawnFailed(
                "\(process.executableURL?.path ?? executable) (cwd \(cwd)): "
                    + error.localizedDescription)
        }

        // Drain both pipes concurrently *before* awaiting exit: a command that fills
        // a 64KB pipe buffer would otherwise block on write and never terminate.
        // Round 6h: each stream has its limit; past it the call is refused below (`overflowed`).
        // Round 6i (X6h-4, H3-D178): a read is killed there; a call that `drains` is not: its readers stop keeping
        // bytes and read on to the end, so git finishes and the after-call steps see its real status.
        let limit = Self.effectiveOutputLimit(caller: outputLimit, readWithoutProfile: Self.isReadWithoutProfile(after))
        let drains = Self.drainsPastLimit(after, target: prepared.target)
        let overflowed = OverflowFlag()
        let onOverflow: @Sendable () -> Void = {
            if overflowed.claim(), !drains { Self.terminateProcessGroup(child, afterGrace: Self.killGraceNanos) }
        }
        let outTask = Task {
            await Self.readToEnd(
                outPipe.fileHandleForReading, limit: limit, discardPastLimit: drains, onOverflow: onOverflow)
        }
        let errTask = Task {
            await Self.readToEnd(
                errPipe.fileHandleForReading, limit: limit, discardPastLimit: drains, onOverflow: onOverflow)
        }

        // Bounded, cancellation-aware wait. The spawn put the child in its own process group
        // before exec, so descendants remain targetable even after they reparent.
        let command = "\(executable) \(args.joined(separator: " "))"
        let killed = KilledFlag()
        let deadline: Task<Void, Never>? = callTimeout > 0
            ? Task {
                try? await Task.sleep(nanoseconds: UInt64(callTimeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                killed.set()
                Self.terminateProcessGroup(child, afterGrace: Self.killGraceNanos)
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
            Self.terminateProcessGroup(child, afterGrace: Self.cancellationKillGraceNanos)
        }
        deadline?.cancel()

        // The after-call check and the profile's after-steps (3.1 step 9), killed or not. Round 6h: a call whose output
        // passed its limit counts as killed (no exit status). Round 6i (X6h-4): unless it `drains`: it ran to its end,
        // so the steps get its real status. Standard error is decoded once (X6h-3).
        let cut = killed.isSet || (overflowed.isSet && !drains)
        let errText = String(decoding: err, as: UTF8.self)
        try await finishAfterCall(
            after, status: cut ? nil : child.terminationStatus, stderr: cut ? "" : errText, cleanup: prepared.cleanup)
        try finishNoLocationAfterCall(prepared.target, cwd: cwd, status: cut ? nil : child.terminationStatus)
        try await finishConfinement(
            prepared.confinement, child: child, status: cut ? nil : child.terminationStatus,
            stderr: Self.confinedStderr(errText, overflowed: overflowed.isSet, keptBytes: err.count, limit: limit),
            after: after, target: prepared.target, cleanup: prepared.cleanup)

        if cut {
            // A killed tree normally closes the pipes, but a survivor (an unkillable or
            // reparented straggler) could hold a write-end open forever — bound the drains and
            // abandon them rather than trading one hang for another.
            _ = await withTimeout(2.0) { await outTask.value as Data? }
            _ = await withTimeout(2.0) { await errTask.value as Data? }
            if Task.isCancelled { throw CancellationError() }
            // Round 6h: more output than the call keeps: refused, never a cut answer.
            if overflowed.isSet { throw Self.outputTooLarge(after) }
            // Round 6f (RB-11), round 6g (RA6f-5): killed at the cap of a read without the profile, when the cap was
            // the binding bound: `readTimedOut` (M38). A caller's own shorter bound stays `GitError.timedOut`.
            if let read = prepared.unprofiledRead, read.capped(timeout) { throw read.timedOut() }
            throw GitError.timedOut(command: command, seconds: callTimeout)
        }
        // Round 6i (X6h-4, H3-D178): a call that drained past its limit ran to its end and its after-steps ran; its output
        // is still not an answer.
        if overflowed.isSet {
            if Task.isCancelled { throw CancellationError() }
            throw Self.outputTooLarge(after)
        }

        let status = child.terminationStatus
        mapRefusedFileTransport(GitCommandResult(status: status, stdout: "", stderr: errText), after: after, args: args)
        return (status, out, errText)
    }

    /// How long a SIGTERMed tree gets to exit cleanly before the SIGKILL sweep.
    private static let killGraceNanos: UInt64 = 3_000_000_000

    /// The same grace, but for a *cancelled* call. A timeout's three seconds are spent on a call
    /// that is already over its budget and whose caller is waiting on nothing in particular; a
    /// cancel is the opposite — the caller is parked on this unwind and measures it. A child that
    /// ignores SIGTERM must therefore not hold the return for seconds: this is long enough for a
    /// well-behaved child to run its handler and exit, short enough that the unwind stays prompt.
    private static let cancellationKillGraceNanos: UInt64 = 250_000_000

    private static func signalProcessGroup(_ pgid: pid_t, _ signal: Int32) {
        guard pgid > 0 else { return }
        #if os(Windows)
        for pid in [pgid] + hostDescendantPIDs(of: pgid) where pid > 0 { kill(pid, signal) }
        #else
        while kill(-pgid, signal) != 0 {
            if errno == EINTR { continue }
            return
        }
        #endif
    }

    /// SIGTERM the child's process group now, then SIGKILL whatever is still standing once
    /// `graceNanos` has passed.
    ///
    /// The second signal is the delicate one: it goes out seconds after the first, and by then the
    /// leader has usually exited — a shell that backgrounds a straggler and returns is the common
    /// case, not the exotic one. A pid whose process has been *reaped* is the kernel's to reissue,
    /// and with it the group id named after it, so a post-grace `kill(-pgid, SIGKILL)` aimed at a
    /// captured number can land on a stranger. The fix is to keep the number: the child is left a
    /// zombie until this call is finished with it (``GitSpawnedProcess``), the kernel will not
    /// hand a zombie's pid out, and the group being swept is therefore still provably ours.
    private static func terminateProcessGroup(
        _ child: GitSpawnedProcess, afterGrace graceNanos: UInt64
    ) {
        signalProcessGroup(child.pid, SIGTERM)
        Task.detached {
            try? await Task.sleep(nanoseconds: graceNanos)
            child.withUnreapedGroup { Self.signalProcessGroup($0, SIGKILL) }
        }
    }

    /// Runs a command with stdin and/or stdout redirected to **files** — for git's binary
    /// plumbing (`pack-objects --stdout`, `index-pack --fix-thin --stdin`), whose byte streams
    /// must not round-trip through the String-decoding pipe path above (Hydrangea, spec §6.1/§9.1).
    /// File redirection also sidesteps pipe-buffer deadlocks for multi-hundred-MB packs.
    /// stderr still rides the drained pipe for diagnostics; `result.stdout` is empty when
    /// `stdoutFile` is set.
    ///
    /// Round 6h (supervisor's item to W1): the captured standard error has `run`'s limit (`outputLimit`, nil: the
    /// default; at most `readOutputLimit` for a read without the profile), with `run`'s kill and refusal
    /// (`HostGitRefusal.outputTooLarge`). Standard output goes to `stdoutFile` or `/dev/null`, never into memory.
    @discardableResult
    public func runRedirected(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        stdinFile: URL? = nil, stdoutFile: URL? = nil,
        timeout: TimeInterval = GitRunner.defaultTimeout, outputLimit: Int? = nil
    ) async throws -> GitCommandResult {
        // The same host-git rule as `run` (section 3.1), the Managed Git splice included; see the
        // comment there.
        let prepared: (
            command: HostGitPreparedCommand, after: HostGitAfterCall, cleanup: @Sendable () -> Void,
            target: HostGitNoLocationTarget, unprofiledRead: HostGitUnprofiledRead?,
            confinement: HostGitConfinementSpawnInfo?
        )
        do {
            prepared = try await prepareSpawn(args, env, cwd: cwd)
        } catch let immediate as HostGitImmediateResult {
            return GitCommandResult(status: immediate.result.status, stdout: "", stderr: immediate.result.stderr)
        }
        defer { prepared.cleanup() }
        // Round 6f (RB-11): as `run`.
        let callTimeout = prepared.unprofiledRead?.bound(timeout) ?? timeout
        // The location against its baseline, after the last await (3.5.4).
        try checkBeforeSpawn(after: prepared.after, cwd: cwd, cleanup: prepared.cleanup, target: prepared.target)
        #if DEBUG
        HostGitTestHooks.afterLastCheck?(prepared.after.verb)
        #endif

        // Not QoS-clamped, for the same reason as `run` (see the comment there).
        let process = Process()
        let spawnCommand = Self.spawnCommand(prepared.command, confinement: prepared.confinement)
        try pointAtExecutable(process, prepared: spawnCommand)
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = spawnCommand.environment

        var inHandle: FileHandle?
        var outHandle: FileHandle?
        let errPipe: Pipe
        let child: GitSpawnedProcess
        do {
            if let stdinFile {
                let h = try FileHandle(forReadingFrom: stdinFile)
                inHandle = h
                process.standardInput = h
            } else {
                process.standardInput = FileHandle.nullDevice
            }
            if let stdoutFile {
                FileManager.default.createFile(atPath: stdoutFile.path, contents: nil)
                let h = try FileHandle(forWritingTo: stdoutFile)
                outHandle = h
                process.standardOutput = h
            } else {
                // The documented contract is "`result.stdout` is empty when `stdoutFile` is set" and
                // this caller asked for no file, so the output is discarded *by request*. Leaving
                // `standardOutput` unset would mean "inherit the runner's stdout", which this API
                // never promises. That is the caller's choice, not a failure fallback: a failed
                // pipe creation always throws (see ``PipeFactory``) and never reaches here.
                process.standardOutput = FileHandle.nullDevice
            }
            (errPipe, child) = try await Self.spawnRedirected(
                process, pipes: pipeFactory,
                workingDirectory: heldWorkingDirectory(for: process, args: args, cwd: cwd, target: prepared.target),
                confinement: prepared.confinement)
        } catch {
            try? inHandle?.close()
            try? outHandle?.close()
            // Report what we actually tried to launch, not just the requested name: on Windows
            // `executable` is a bare `git` while `executableURL` is the PATH × PATHEXT match, and
            // corelibs' "The file doesn't exist" is otherwise unattributable to either the
            // resolved binary or the working directory.
            throw GitError.spawnFailed(
                "\(process.executableURL?.path ?? executable) (cwd \(cwd)): "
                    + error.localizedDescription)
        }
        defer {
            try? inHandle?.close()
            try? outHandle?.close()
        }

        // Round 6h: stderr has its limit, as in `run`. Round 6i (X6h-4): and `run`'s drain for a call that is not a read.
        let limit = Self.effectiveOutputLimit(
            caller: outputLimit, readWithoutProfile: Self.isReadWithoutProfile(prepared.after))
        let drains = Self.drainsPastLimit(prepared.after, target: prepared.target)
        let overflowed = OverflowFlag()
        let onOverflow: @Sendable () -> Void = {
            if overflowed.claim(), !drains { Self.terminateProcessGroup(child, afterGrace: Self.killGraceNanos) }
        }
        let errTask = Task {
            await Self.readToEnd(
                errPipe.fileHandleForReading, limit: limit, discardPastLimit: drains, onOverflow: onOverflow)
        }

        let command = "\(executable) \(args.joined(separator: " "))"
        let killed = KilledFlag()
        let deadline: Task<Void, Never>? = callTimeout > 0
            ? Task {
                try? await Task.sleep(nanoseconds: UInt64(callTimeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                killed.set()
                Self.terminateProcessGroup(child, afterGrace: Self.killGraceNanos)
            }
            : nil
        var err = Data()
        await withTaskCancellationHandler {
            await child.termination.wait()
            err = await errTask.value
        } onCancel: {
            killed.set()
            Self.terminateProcessGroup(child, afterGrace: Self.cancellationKillGraceNanos)
        }
        deadline?.cancel()

        // The after-call check and the profile's after-steps (3.1 step 9), killed or not (round 6h: or cut; round 6i: a
        // call that drained ran to its end and gets its real status). Standard error decoded once (X6h-3).
        let cut = killed.isSet || (overflowed.isSet && !drains)
        let errText = String(decoding: err, as: UTF8.self)
        try await finishAfterCall(
            prepared.after, status: cut ? nil : child.terminationStatus, stderr: cut ? "" : errText,
            cleanup: prepared.cleanup)
        try finishNoLocationAfterCall(prepared.target, cwd: cwd, status: cut ? nil : child.terminationStatus)
        try await finishConfinement(
            prepared.confinement, child: child, status: cut ? nil : child.terminationStatus,
            stderr: Self.confinedStderr(errText, overflowed: overflowed.isSet, keptBytes: err.count, limit: limit),
            after: prepared.after, target: prepared.target, cleanup: prepared.cleanup)

        if cut {
            _ = await withTimeout(2.0) { await errTask.value as Data? }
            if Task.isCancelled { throw CancellationError() }
            if overflowed.isSet { throw Self.outputTooLarge(prepared.after) }
            if let read = prepared.unprofiledRead, read.capped(timeout) { throw read.timedOut() }
            throw GitError.timedOut(command: command, seconds: callTimeout)
        }
        // Round 6i (X6h-4): drained past its limit: the after-steps ran; still refused.
        if overflowed.isSet {
            if Task.isCancelled { throw CancellationError() }
            throw Self.outputTooLarge(prepared.after)
        }

        return GitCommandResult(
            status: child.terminationStatus,
            stdout: "",
            stderr: errText)
    }

    /// `spawn(_:)`'s sibling for file-redirected IO: only stderr gets a pipe, created on the same
    /// serial spawn queue so no concurrent spawn inherits its write end.
    static func spawnRedirected(
        _ process: Process, pipes: PipeFactory = .system, workingDirectory: HostGitHeldDirectory? = nil,
        confinement: HostGitConfinementSpawnInfo? = nil
    ) async throws -> (err: Pipe, child: GitSpawnedProcess) {
        let box = ProcessBox(process)
        // Round 6e: as `spawn`'s `workingDirectory`.
        let held = workingDirectory
        return try await withCheckedThrowingContinuation { continuation in
            spawnQueue.async {
                let errPipe: Pipe
                do {
                    errPipe = try pipes.makeAll(1)[0]
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                box.process.standardError = errPipe
                do {
                    let child = try GitSpawnedProcess.launch(box.process, workingDirectory: held, confinement: confinement)
                    GitSpawnedProcess.closeParentPipeEndsAfterSpawn(
                        stdin: nil, stdout: nil, stderr: errPipe)
                    continuation.resume(returning: (errPipe, child))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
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
    /// an early child exit — the writer closes the descriptor as it unwinds *and* the captured
    /// process group is torn down with the same SIGTERM → grace → SIGKILL discipline `run` uses, so
    /// a truncated stream is never presented to the child as a whole one.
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
    /// Round 6h (supervisor's item to W1): both drained streams have `run`'s limit (`outputLimit`, nil: the default; at
    /// most `readOutputLimit` for a read without the profile); past it the stream is torn down as at the deadline (the
    /// pump aborted, the group killed) and the call throws `HostGitRefusal.outputTooLarge`.
    @discardableResult
    public func runStreamingInput(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        timeout: TimeInterval = GitRunner.defaultTimeout, outputLimit: Int? = nil,
        produce: @escaping @Sendable (GitStreamingInputSink) async throws -> Void
    ) async throws -> GitCommandResult {
        // The same host-git rule as `run` (section 3.1), the Managed Git splice included; see the
        // comment there. A call the rule answers itself never starts the producer.
        let prepared: (
            command: HostGitPreparedCommand, after: HostGitAfterCall, cleanup: @Sendable () -> Void,
            target: HostGitNoLocationTarget, unprofiledRead: HostGitUnprofiledRead?,
            confinement: HostGitConfinementSpawnInfo?
        )
        do {
            prepared = try await prepareSpawn(args, env, cwd: cwd)
        } catch let immediate as HostGitImmediateResult {
            return immediate.result
        }
        defer { prepared.cleanup() }
        // Round 6f (RB-11): as `run`; here the idle window is capped.
        let callTimeout = prepared.unprofiledRead?.bound(timeout) ?? timeout
        // The location against its baseline, after the last await (3.5.4).
        try checkBeforeSpawn(after: prepared.after, cwd: cwd, cleanup: prepared.cleanup, target: prepared.target)
        #if DEBUG
        HostGitTestHooks.afterLastCheck?(prepared.after.verb)
        #endif

        // Not QoS-clamped, for the same reason as `run` (see the comment there).
        let process = Process()
        let spawnCommand = Self.spawnCommand(prepared.command, confinement: prepared.confinement)
        try pointAtExecutable(process, prepared: spawnCommand)
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = spawnCommand.environment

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
        let idle = StreamingIdleDeadline(window: callTimeout)

        // Three pipes, created and inherited on the serial spawn queue — see `spawnStreaming`.
        let inPipe: Pipe
        let outPipe: Pipe
        let errPipe: Pipe
        let child: GitSpawnedProcess
        do {
            (inPipe, outPipe, errPipe, child) = try await Self.spawnStreaming(
                process, pipes: pipeFactory,
                workingDirectory: heldWorkingDirectory(for: process, args: args, cwd: cwd, target: prepared.target),
                confinement: prepared.confinement
            ) {
                idle.noteChildExited()
            }
        } catch {
            throw GitError.spawnFailed(
                "\(process.executableURL?.path ?? executable) (cwd \(cwd)): "
                    + error.localizedDescription)
        }

        let command = "\(executable) \(args.joined(separator: " "))"
        let killed = KilledFlag()

        // Drain both pipes from the first byte: `index-pack` reports progress on stderr for the
        // whole life of the transfer, and a full stderr buffer would stop it reading stdin — the
        // producer would then park forever on a chunk the child can never take.
        // Round 6h: each stream has its limit. Past it the group is killed and the shared abort fired, so the writer and
        // the other drain let go at once; the call is refused below.
        // Round 6i (X6h-4, H3-D178): a call that drains is not torn down at its limit: the drains drop what passes it and
        // read on, the pump keeps feeding, and the call is refused once it has run to its end and its after-steps ran.
        let limit = Self.effectiveOutputLimit(
            caller: outputLimit, readWithoutProfile: Self.isReadWithoutProfile(prepared.after))
        let drains = Self.drainsPastLimit(prepared.after, target: prepared.target)
        let overflowed = OverflowFlag()
        let onOverflow: @Sendable () -> Void = {
            guard overflowed.claim(), !drains else { return }
            Self.terminateProcessGroup(child, afterGrace: Self.killGraceNanos)
            streamAbort.fire()
        }
        let outTask = Task {
            await Self.drainStreamingOutput(
                outPipe.fileHandleForReading, abort: streamAbort, limit: limit, discardPastLimit: drains,
                onOverflow: onOverflow)
        }
        let errTask = Task {
            await Self.drainStreamingOutput(
                errPipe.fileHandleForReading, abort: streamAbort, limit: limit, discardPastLimit: drains,
                onOverflow: onOverflow)
        }

        // The pump owns stdin's write end from here on — the only thing that writes it and the
        // only thing that closes it, so no teardown can pull the fd out from under a `write(2)`
        // still in flight (and hand that number to an unrelated open).
        let pump = Self.pumpStreamingInput(inPipe.fileHandleForWriting, abort: streamAbort) {
            reason in
            // The teardown is the same either way; only the patience differs. A cancelled call is
            // one the caller is waiting on, so its grace is the short one.
            Self.terminateProcessGroup(
                child,
                afterGrace: reason is CancellationError
                    ? Self.cancellationKillGraceNanos : Self.killGraceNanos)
        }

        // The bound covers production as well as the child: a producer parked on a child that
        // stopped reading is exactly the hang this exists to catch. It is a *stall* detector,
        // though — `idle` is re-armed by every chunk the child swallows — so a long, healthy
        // transfer is never mistaken for one. Aborting the pump runs the tree teardown above,
        // which is what makes a blocked write return.
        let deadline: Task<Void, Never>? = callTimeout > 0
            ? Task {
                while let remaining = idle.remaining() {
                    if remaining <= 0, idle.claimExpiry() {
                        killed.set()
                        pump.abort(GitError.timedOut(command: command, seconds: callTimeout))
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

        await Self.finishStreamingProcess(child.termination, killed: killed, pump: pump)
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
            Self.terminateProcessGroup(child, afterGrace: Self.killGraceNanos)
        }

        // The after-call check and the profile's after-steps (3.1 step 9). A killed child or a failed producer counts as
        // no exit status: only the identity check runs. Round 6h: so does a call whose output passed its limit. Round 6i
        // (X6h-4): unless it drained (it ran to its end). Standard error decoded once (X6h-3).
        let completed = !killed.isSet && producerError == nil && (!overflowed.isSet || drains)
        let errText = String(decoding: err, as: UTF8.self)
        try await finishAfterCall(
            prepared.after, status: completed ? child.terminationStatus : nil,
            stderr: completed ? errText : "", cleanup: prepared.cleanup)
        try finishNoLocationAfterCall(prepared.target, cwd: cwd, status: completed ? child.terminationStatus : nil)
        try await finishConfinement(
            prepared.confinement, child: child, status: completed ? child.terminationStatus : nil,
            stderr: Self.confinedStderr(errText, overflowed: overflowed.isSet, keptBytes: err.count, limit: limit),
            after: prepared.after, target: prepared.target, cleanup: prepared.cleanup)

        if overflowed.isSet {
            if Task.isCancelled { throw CancellationError() }
            throw Self.outputTooLarge(prepared.after)
        }
        if killed.isSet {
            if Task.isCancelled { throw CancellationError() }
            if let read = prepared.unprofiledRead, read.capped(timeout) { throw read.timedOut() }
            throw GitError.timedOut(command: command, seconds: callTimeout)
        }
        // A producer failure is the more specific diagnosis than the non-zero exit it caused.
        if let producerError { throw producerError }

        return GitCommandResult(
            status: child.terminationStatus,
            stdout: String(decoding: out, as: UTF8.self),
            stderr: errText)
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

    /// Drain `handle` to EOF on a **dedicated thread**, or until `abort` fires. Deliberately not
    /// ``readToEnd(_:)``: that one's POSIX leg is a `DispatchIO` channel, and a channel whose
    /// descriptor is torn down by the process-tree kill while a read is in flight has crashed the
    /// process on Linux (SIGSEGV inside libdispatch's IO machinery) — which is the ordinary path
    /// here, since a cancelled or timed-out stream *always* kills the child out from under these
    /// reads. A thread parked in `poll(2)` costs one thread for the life of one command and
    /// unwinds cleanly at EOF; the pool-exhaustion `readToEnd` was rewritten to avoid does not
    /// apply, because this is a thread of our own rather than a libdispatch or cooperative worker.
    ///
    /// `readToEnd` would also outlive the child: an orphaned grandchild holding the pipe's write
    /// end keeps it from ever reaching EOF. Polling the abort signal alongside the descriptor is
    /// what bounds that.
    /// Round 6h: `limit` bytes at most are kept; past it `onOverflow` runs once and the drain lets go (the caller refuses
    /// the call, so what was kept is never its answer).
    /// Round 6i (X6h-4): with `discardPastLimit` the drain does not let go: it drops what passes the limit and reads on
    /// to EOF (or the abort), so a draining call's child is never blocked on a full pipe.
    private static func drainStreamingOutput(
        _ handle: FileHandle, abort: StreamingAbortSignal, limit: Int = .max, discardPastLimit: Bool = false,
        onOverflow: (@Sendable () -> Void)? = nil
    ) async -> Data {
        await withCheckedContinuation { (continuation: CheckedContinuation<Data, Never>) in
            let box = StreamingHandleBox(handle)
            let thread = Thread {
                // Partial data on error is the honest answer, matching `readToEnd`.
                #if os(Windows)
                var data = Data()
                var over = false
                while true {
                    guard let chunk = try? box.handle.read(upToCount: 64 << 10), !chunk.isEmpty else { break }
                    if over { continue }
                    if chunk.count > limit - data.count {
                        onOverflow?()
                        if discardPastLimit {
                            over = true
                            continue
                        }
                        break
                    }
                    data.append(chunk)
                }
                try? box.handle.close()
                continuation.resume(returning: data)
                #else
                let data = Self.readToEndOrAbort(
                    box.handle.fileDescriptor, abort: abort, limit: limit, discardPastLimit: discardPastLimit,
                    onOverflow: onOverflow)
                try? box.handle.close()
                continuation.resume(returning: data)
                #endif
            }
            thread.name = "nucleic.gitrunner.stream-drain"
            thread.start()
        }
    }

    #if !os(Windows)
    /// Read `fd` to EOF, parking in `poll(2)` on the descriptor *and* the abort signal. On abort
    /// the bytes already buffered in the pipe are taken and the thread lets go — a survivor may
    /// hold the write end open forever, and partial output on a torn-down stream is the honest
    /// answer, matching `readToEnd`.
    /// Round 6h: at most `limit` bytes are kept; a read that would pass it runs `onOverflow` and returns what was kept.
    /// Round 6i (X6h-4): with `discardPastLimit`, `onOverflow` runs once and the loop reads on into the same reused
    /// buffer, appending nothing, until EOF or the abort.
    private static func readToEndOrAbort(
        _ fd: Int32, abort: StreamingAbortSignal, limit: Int = .max, discardPastLimit: Bool = false,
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
                    // Round 6j (X6i-2, H3-D210): the abort is seen at once, not only on `EAGAIN`.
                    if abort.hasFired { break }
                    continue
                }
                if read > limit - data.count {
                    onOverflow?()
                    if discardPastLimit {
                        discarding = true
                        continue
                    }
                    return data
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

        /// Round 6j (X6i-2, H3-D210): whether `fire()` has run. A draining reader looks at it before it reads on, so a writer
        /// that outlives git cannot keep a discarding drain going: the reader's loop reaches `poll(2)` only on `EAGAIN`.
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
    /// Cancellation here aborts the pump rather than signalling inline: the pump's teardown *is*
    /// the process-group SIGTERM → grace → SIGKILL sweep, and routing through it also unwinds a
    /// writer still parked in `write(2)`.
    private static func finishStreamingProcess(
        _ termination: TerminationSignal, killed: KilledFlag,
        pump: StreamingInputPump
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
            thread.name = "nucleic.gitrunner.stream-stdin"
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
            // the whole app down with it. Blocking the signal on *this* thread leaves the
            // process-wide disposition untouched (other subsystems rely on theirs), and a
            // thread-directed SIGPIPE left pending is discarded when the thread exits below.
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

    /// Hands a pipe's `FileHandle` (not `Sendable`) to the streaming thread that owns it from
    /// there on. Unlike the Windows-only `HandleBox`, this one exists on every platform, because
    /// the streaming drains take the thread path everywhere.
    fileprivate struct StreamingHandleBox: @unchecked Sendable {
        let handle: FileHandle
        init(_ handle: FileHandle) { self.handle = handle }
    }

    /// Runs a command and returns trimmed stdout, throwing `GitError.commandFailed`
    /// on a non-zero exit. `acceptStatuses` lets callers treat expected non-zero exits
    /// (e.g. `git diff --no-index` returning 1 for "files differ") as success.
    @discardableResult
    public func checked(
        _ args: [String], in cwd: String, env: [String: String] = [:],
        acceptStatuses: Set<Int32> = [0], timeout: TimeInterval = GitRunner.defaultTimeout, outputLimit: Int? = nil
    ) async throws -> String {
        // Round 6i (X6h-3, H3-D178): the caller's own limit of each captured stream (nil: `defaultOutputLimit`).
        let result = try await run(args, in: cwd, env: env, timeout: timeout, outputLimit: outputLimit)
        guard acceptStatuses.contains(result.status) else {
            throw GitError.commandFailed(
                command: "git " + args.joined(separator: " "),
                status: result.status,
                stderr: result.stderr)
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A stdio pipe that could not be created. Carries the `errno` of the failed `pipe(2)` so the
    /// `GitError.spawnFailed` message a caller sees says *why* (`EMFILE` under descriptor
    /// exhaustion) rather than that git "ran" and produced nothing.
    struct StdioPipeFailure: Error, LocalizedError, Equatable, Sendable {
        /// The failed call's `errno`, or 0 when the platform gave no pipe and left none behind.
        let code: Int32

        var errorDescription: String? {
            code == 0
                ? "could not create a stdio pipe (pipe(2) reported no errno)"
                : "could not create a stdio pipe: errno \(code) (\(String(cString: strerror(code))))"
        }
    }

    /// Creates the pipes a spawn wires to the child's stdio. A failure **throws**
    /// ``StdioPipeFailure`` and never degrades: a pipe the child doesn't get must not turn into
    /// "inherit the runner's stdout" or "/dev/null", because the caller would then read empty
    /// output as if git had produced it (the 2026-10-21 descriptor-exhaustion cascade, where
    /// `rev-parse` SHAs landed in the test log while `blobSha` returned "").
    struct PipeFactory: Sendable {
        let make: @Sendable () throws -> Pipe

        init(_ make: @escaping @Sendable () throws -> Pipe) { self.make = make }

        static let system = PipeFactory { try makeSystemPipe() }

        /// `count` pipes, all or none: a failure closes the ones already made, so a half-built
        /// set never holds descriptors nobody can see.
        func makeAll(_ count: Int) throws -> [Pipe] {
            var pipes: [Pipe] = []
            pipes.reserveCapacity(count)
            for _ in 0..<count {
                do {
                    pipes.append(try make())
                } catch {
                    for made in pipes {
                        try? made.fileHandleForReading.close()
                        try? made.fileHandleForWriting.close()
                    }
                    throw error
                }
            }
            return pipes
        }

        /// Foundation's `Pipe()` is not failable, so exhaustion has to be detected from what it
        /// returns. Darwin's `NSPipe` hands back a **nil object** when `pipe(2)` fails (assigning it
        /// to `Process.standardOutput` then silently means "inherit"); other platforms can return a
        /// pipe whose handles wrap fd -1. Both are refused here.
        private static func makeSystemPipe() throws -> Pipe {
            #if os(Windows)
            return Pipe()
            #else
            errno = 0
            let created = Pipe()
            var code = errno
            // The nil check must not be spelled `created == nil`: the reference is declared
            // non-null, so the compiler is entitled to fold that away. Compare its bits instead.
            let missing = unsafeBitCast(created, to: Int.self) == 0
            if !missing,
               created.fileHandleForReading.fileDescriptor >= 0,
               created.fileHandleForWriting.fileDescriptor >= 0 {
                return created
            }
            if !missing {
                try? created.fileHandleForReading.close()
                try? created.fileHandleForWriting.close()
            }
            if code == 0 {
                // Foundation didn't leave an errno behind: ask the kernel directly. If this probe
                // succeeds the pressure has already cleared, but the failure is still reported.
                var fds: [Int32] = [-1, -1]
                if pipe(&fds) != 0 {
                    code = errno
                } else {
                    close(fds[0])
                    close(fds[1])
                }
            }
            throw StdioPipeFailure(code: code)
            #endif
        }
    }

    /// Create the stdio pipes and fork/exec `process` on `spawnQueue` — serialized process-wide so
    /// no concurrent spawn can inherit this invocation's pipe write-ends during the exec window,
    /// and off the cooperative pool so the caller suspends instead of blocking in `posix_spawn`.
    ///
    /// Pipe creation failure throws ``StdioPipeFailure`` *before* anything is launched: the child
    /// is never started without a stdio stream it was meant to have.
    ///
    /// Round 6e: `workingDirectory`, when given, is the child's working directory by descriptor
    /// (`launchPOSIX`); the process's own `currentDirectoryURL` is then not used. The closure below
    /// holds the reference until the launch has returned.
    static func spawn(
        _ process: Process, pipes: PipeFactory = .system, workingDirectory: HostGitHeldDirectory? = nil,
        confinement: HostGitConfinementSpawnInfo? = nil
    ) async throws -> (out: Pipe, err: Pipe, child: GitSpawnedProcess) {
        let box = ProcessBox(process)
        let held = workingDirectory
        return try await withCheckedThrowingContinuation { continuation in
            spawnQueue.async {
                let made: [Pipe]
                do {
                    made = try pipes.makeAll(2)
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let outPipe = made[0]
                let errPipe = made[1]
                box.process.standardOutput = outPipe
                box.process.standardError = errPipe
                box.process.standardInput = FileHandle.nullDevice
                do {
                    let child = try GitSpawnedProcess.launch(box.process, workingDirectory: held, confinement: confinement)
                    GitSpawnedProcess.closeParentPipeEndsAfterSpawn(
                        stdin: nil, stdout: outPipe, stderr: errPipe)
                    continuation.resume(returning: (outPipe, errPipe, child))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// `runStreamingInput`'s spawn: three pipes (stdin, stdout, stderr) created and inherited on
    /// the serial spawn queue for the fd-inheritance reason `run` documents. `spawn(_:)` itself
    /// can't be reused: it nails stdin to /dev/null, which is precisely the descriptor this call
    /// has to keep. Pipe creation failure throws ``StdioPipeFailure`` before anything is launched.
    static func spawnStreaming(
        _ process: Process, pipes: PipeFactory = .system, workingDirectory: HostGitHeldDirectory? = nil,
        confinement: HostGitConfinementSpawnInfo? = nil, onExit: @escaping @Sendable () -> Void
    ) async throws -> (stdin: Pipe, out: Pipe, err: Pipe, child: GitSpawnedProcess) {
        let box = ProcessBox(process)
        // Round 6e: as `spawn`'s `workingDirectory`.
        let held = workingDirectory
        return try await withCheckedThrowingContinuation { continuation in
            spawnQueue.async {
                let made: [Pipe]
                do {
                    made = try pipes.makeAll(3)
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let stdinPipe = made[0]
                let stdoutPipe = made[1]
                let stderrPipe = made[2]
                box.process.standardInput = stdinPipe
                box.process.standardOutput = stdoutPipe
                box.process.standardError = stderrPipe
                do {
                    let child = try GitSpawnedProcess.launch(
                        box.process, onExit: onExit, workingDirectory: held, confinement: confinement)
                    GitSpawnedProcess.closeParentPipeEndsAfterSpawn(
                        stdin: stdinPipe, stdout: stdoutPipe, stderr: stderrPipe)
                    continuation.resume(returning: (stdinPipe, stdoutPipe, stderrPipe, child))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Handler queue for the `DispatchIO` pipe drains — short chunk-append callbacks only.
    private static let ioQueue = DispatchQueue(label: "nucleic.gitrunner.io", qos: .utility)

    /// Drain `handle` to EOF without pinning a thread. The previous implementation parked a
    /// libdispatch *global-pool* worker in a blocking `read()` per pipe for the whole life of the
    /// command — two threads per invocation, which under a git storm (dozens of concurrent
    /// invocations) exhausted the 64-thread dispatch pool and stalled unrelated queue work (the
    /// 2026-07-28 hang reports show 30+ workers in this read). `DispatchIO` delivers chunks via
    /// callbacks instead; an idle pipe costs a kqueue registration, not a thread.
    ///
    /// Windows takes the blocking path instead, on a thread of its own — see the leg below.
    private static func readToEnd(_ handle: FileHandle) async -> Data {
        #if os(Windows)
        // There is no descriptor to give `DispatchIO` here: Foundation's `FileHandle` wraps a Win32
        // `HANDLE`, and `fileDescriptor` is `@available(Windows, unavailable)` — "cannot perform
        // non-owning handle to fd conversion" — so the POSIX path can't be spelled at all, never
        // mind cast into place. Blocking read on a **dedicated** thread: the exhaustion this
        // function was rewritten to avoid is specifically about parking libdispatch's global pool
        // (and, from an async caller, the cooperative pool), neither of which a thread of our own
        // touches. Costs two threads per invocation, parked in `ReadFile` and released at EOF.
        return await withCheckedContinuation { continuation in
            let box = HandleBox(handle)
            let thread = Thread {
                // Partial data on error is the honest answer, matching the POSIX leg's `done`.
                let data = (try? box.handle.readToEnd()) ?? nil
                try? box.handle.close()
                continuation.resume(returning: data ?? Data())
            }
            thread.name = "nucleic.gitrunner.drain"
            thread.start()
        }
        #else
        return await withCheckedContinuation { continuation in
            let accumulated = PipeAccumulator()
            let io = DispatchIO(
                type: .stream, fileDescriptor: handle.fileDescriptor, queue: ioQueue
            ) { _ in
                // Cleanup owns the fd's end-of-life: runs once DispatchIO is done with it.
                try? handle.close()
            }
            io.setLimit(lowWater: 1)
            io.read(offset: 0, length: .max, queue: ioQueue) { done, chunk, _ in
                if let chunk { accumulated.append(chunk) }
                guard done else { return }
                // `done` fires exactly once (EOF or error — either way the partial data is the
                // honest answer, matching the old `(try? readToEnd()) ?? Data()` behavior).
                io.close()
                continuation.resume(returning: accumulated.take())
            }
        }
        #endif
    }

    /// Round 6h (supervisor's item to W1; the package's S8-1, Y6g-3): `readToEnd(_:)` with a byte limit, counted as the
    /// chunks arrive, so no more than `limit` bytes of the stream are ever held. When the stream passes it, `onOverflow`
    /// runs once (the caller marks the call and kills the child's process group), the read stops and this end of the pipe
    /// is closed (a writer then also gets `SIGPIPE`), and what was kept is returned: the caller never uses it as the
    /// call's answer. The same thread discipline as `readToEnd(_:)` (no pinned thread on POSIX).
    ///
    /// Round 6i (X6h-4, H3-D178): with `discardPastLimit` (a call that drains), passing the limit runs `onOverflow` once
    /// and the read goes ON to the end of the stream, appending nothing more (the chunks are dropped as they arrive), so
    /// the writer is never blocked or sent `SIGPIPE` and runs to its end; what was kept (at most `limit` bytes) is
    /// returned at EOF. Without it, as round 6h: the read stops at the limit.
    private static func readToEnd(
        _ handle: FileHandle, limit: Int, discardPastLimit: Bool = false, onOverflow: @escaping @Sendable () -> Void
    ) async -> Data {
        #if os(Windows)
        return await withCheckedContinuation { continuation in
            let box = HandleBox(handle)
            let thread = Thread {
                var data = Data()
                var over = false
                while true {
                    guard let chunk = try? box.handle.read(upToCount: 64 << 10), !chunk.isEmpty else { break }
                    // Draining past the limit: the chunk is dropped, the read goes on to EOF.
                    if over { continue }
                    if chunk.count > limit - data.count {
                        over = true
                        if discardPastLimit {
                            onOverflow()
                            continue
                        }
                        break
                    }
                    data.append(chunk)
                }
                try? box.handle.close()
                if over && !discardPastLimit { onOverflow() }
                continuation.resume(returning: data)
            }
            thread.name = "nucleic.gitrunner.drain"
            thread.start()
        }
        #else
        // Darwin, Glibc and Musl alike: the `DispatchIO` leg.
        return await withCheckedContinuation { continuation in
            let accumulated = LimitedPipeAccumulator(limit: limit)
            let io = DispatchIO(
                type: .stream, fileDescriptor: handle.fileDescriptor, queue: ioQueue
            ) { _ in
                // Cleanup owns the fd's end-of-life: runs once DispatchIO is done with it.
                try? handle.close()
            }
            io.setLimit(lowWater: 1)
            io.read(offset: 0, length: .max, queue: ioQueue) { done, chunk, _ in
                if let chunk, !chunk.isEmpty, !accumulated.append(chunk) {
                    if discardPastLimit {
                        // Round 6i: over the limit while draining: told once, the chunk dropped, the read goes on; the
                        // continuation is resumed at `done` below like any other read.
                        if accumulated.claimOverflowNotice() { onOverflow() }
                    } else {
                        // Over the limit: stop reading; the pending read ends (`done` with ECANCELED) and the cleanup
                        // above closes the descriptor. Resumed once, here, whatever the handler is called with afterwards.
                        guard accumulated.claimResume() else { return }
                        onOverflow()
                        io.close(flags: .stop)
                        continuation.resume(returning: accumulated.take())
                        return
                    }
                }
                guard done else { return }
                io.close()
                if accumulated.claimResume() { continuation.resume(returning: accumulated.take()) }
            }
        }
        #endif
    }

    /// Round 6h (supervisor's item to W1; Y6g-3 (b), H3-D169): the most a read without the profile (an inert located
    /// call: `rev-parse`, `worktree list`) and the runner's probe keep of one captured stream.
    static let readOutputLimit = 8 << 20

    /// Round 6h (supervisor's item to W1): the most every other call keeps of one captured stream (profiled calls, calls
    /// with no location, pass-through programs), unless its caller passes its own `outputLimit`.
    /// Round 6i (X6h-3, H3-D178): 64 MiB (was 256 MiB), parity with the package's runner. A site whose honest output can
    /// pass it passes its own, larger limit with its reason.
    static let defaultOutputLimit = 64 << 20

    /// Round 6h: the limit of each captured stream of one call. `caller` is the call's own `outputLimit` (nil: the
    /// default); a read without the profile never keeps more than `readOutputLimit`. DEBUG: the task-local
    /// `HostGitTestHooks.capturedOutputLimit` replaces the answer while set, except for the runner's own probes
    /// (`isProbe`) while `HostGitTestHooks.capturedOutputLimitSparesProbes` is true.
    private static func effectiveOutputLimit(caller: Int?, readWithoutProfile: Bool, isProbe: Bool = false) -> Int {
        #if DEBUG
        if let forced = HostGitTestHooks.capturedOutputLimit,
           !(isProbe && HostGitTestHooks.capturedOutputLimitSparesProbes)
        {
            return max(0, forced)
        }
        #endif
        let limit = max(0, caller ?? defaultOutputLimit)
        return readWithoutProfile ? min(limit, readOutputLimit) : limit
    }

    /// Round 6h: whether `after` is a located call without the profile (an inert query: `prepareHardened` gives it a
    /// location and no `S`). Profiled calls carry their profile; calls with no location and pass-through programs carry
    /// no location.
    private static func isReadWithoutProfile(_ after: HostGitAfterCall) -> Bool {
        after.location != nil && after.profile == nil
    }

    /// Round 6i (X6h-4, H3-D178; the owner's decision of 2026-11-24): whether a call whose captured output passes its
    /// limit is let finish instead of killed: a call that is not a read (a write, a hook-firing or a network call) with a
    /// location or a set-up target (`init`/`clone` the no-location rule governs). Reads, the probe, pass-through programs
    /// (`.nothing`: no location, class read) and calls with neither are killed as before. The ONE switch of the drain:
    /// `run`, `runBytes`, `runRedirected` and `runStreamingInput` all ask it. A draining call runs to its end or to its
    /// time limit (600 s by default), which still kills it.
    private static func drainsPastLimit(_ after: HostGitAfterCall, target: HostGitNoLocationTarget) -> Bool {
        let setsUp: Bool
        if case .none = target { setsUp = false } else { setsUp = true }
        let drains = after.verbClass != .read && (after.location != nil || setsUp)
        return drains
    }

    /// Round 6h (supervisor's item to W1): LOG2 `code=output-too-large` (no path, no value) and the refusal a call whose
    /// captured stream passed its limit throws.
    private static func outputTooLarge(_ after: HostGitAfterCall) -> HostGitRefusal {
        let hash = after.location.map { HostGitNotices.repositoryHash(commonDirectory: $0.commonDirectory) } ?? "-"
        HostGitRunnerLog.refused(hash: hash, verb: HostGitArgs.logVerb(after.verb), code: "output-too-large")
        return HostGitRefusal.outputTooLarge
    }
}

#if os(Windows)
/// Hands a pipe's `FileHandle` (not `Sendable`) to the drain thread that owns it from there on —
/// the reader thread is the only thing that touches it, and it closes it before resuming.
private struct HandleBox: @unchecked Sendable {
    let handle: FileHandle
    init(_ handle: FileHandle) { self.handle = handle }
}
#endif

/// One direct child launched by GitRunner. POSIX children are born into a new process group before
/// exec and reaped exactly once on a dedicated thread; Windows retains Foundation.Process.
final class GitSpawnedProcess: @unchecked Sendable {
    let termination: TerminationSignal
    private let onExit: @Sendable () -> Void

    #if os(Windows)
    private let process: Process
    var pid: pid_t { process.processIdentifier }
    var terminationStatus: Int32 { process.terminationStatus }

    /// Foundation owns the reap here, so `isRunning` is the same question the POSIX leg asks its
    /// own waiter thread: is this identifier still ours to signal? There is correspondingly
    /// nothing for the sweep interlock to hold open.
    func withUnreapedGroup(_ body: (pid_t) -> Void) {
        guard process.isRunning else { return }
        body(process.processIdentifier)
    }

    private init(
        process: Process, termination: TerminationSignal,
        onExit: @escaping @Sendable () -> Void
    ) {
        self.process = process
        self.termination = termination
        self.onExit = onExit
    }

    /// Round SB1: no confinement on Windows (the switch is never on there).
    func takeConfinementStatusByte() -> UInt8? { nil }
    #else
    let pid: pid_t
    private let statusLock = NSLock()
    private var status: Int32 = 0
    /// Exit is *detected* and *collected* separately — `waitid(WNOWAIT)` then `waitpid` — and the
    /// gap between them is the whole point. A zombie still owns its pid, so leaving the child
    /// uncollected keeps the kernel from reissuing the number its process group is named after,
    /// which is what makes a post-grace `kill(-pgid, SIGKILL)` provably ours to send. The zombie is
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

    /// Run `body` with this child's process-group id, but only while the reap is still pending.
    /// The lock spans the call rather than just the check, so nothing can collect the leader — and
    /// nothing can recycle its id — between the two.
    func withUnreapedGroup(_ body: (pid_t) -> Void) {
        statusLock.lock()
        defer { statusLock.unlock() }
        guard !reaped, pid > 0 else { return }
        body(pid)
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

    /// Round SB1: the read end of a confined spawn's status pipe (descriptor 3 of the helper); nil for every other spawn.
    private let confinementStatus: HostGitHelperStatusPipe?

    /// Round SB1: the byte the helper wrote when it could not start git (usage, parameters, apply, exec), or nil. Read
    /// once, after the child ended; the pipe is closed by it. Always nil for a spawn without the helper.
    func takeConfinementStatusByte() -> UInt8? {
        confinementStatus?.takeByte()
    }

    private init(
        pid: pid_t, termination: TerminationSignal,
        onExit: @escaping @Sendable () -> Void, confinementStatus: HostGitHelperStatusPipe? = nil
    ) {
        self.pid = pid
        self.termination = termination
        self.onExit = onExit
        self.confinementStatus = confinementStatus
    }
    #endif

    /// Round 6e: `workingDirectory` (POSIX only; ignored on Windows, which never holds one) is the child's working
    /// directory by descriptor, in place of `process.currentDirectoryURL` (`launchPOSIX`).
    static func launch(
        _ process: Process, onExit: @escaping @Sendable () -> Void = {},
        workingDirectory: HostGitHeldDirectory? = nil, confinement: HostGitConfinementSpawnInfo? = nil
    ) throws -> GitSpawnedProcess {
        let termination = TerminationSignal()
        #if os(Windows)
        _ = workingDirectory
        // Round SB1: a confined call is never started without the helper (the switch is never on here).
        if confinement != nil { throw GitError.spawnFailed("confinement is not available on this platform") }
        process.terminationHandler = { _ in
            onExit()
            termination.fire()
        }
        try process.run()
        return GitSpawnedProcess(process: process, termination: termination, onExit: onExit)
        #else
        let launched = try launchPOSIX(process, workingDirectory: workingDirectory, confinement: confinement)
        let child = GitSpawnedProcess(
            pid: launched.pid, termination: termination, onExit: onExit, confinementStatus: launched.status)
        child.startWaiter()
        return child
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
        thread.name = "nucleic.gitrunner.waitpid"
        thread.start()
    }

    /// Round 6e: with `workingDirectory`, the child's working directory is that held folder, set by
    /// `posix_spawn_file_actions_addfchdir` on Darwin (`…_np` on glibc 2.29 and later). In that case no
    /// path-based working directory is set at all: `process.currentDirectoryURL` is ignored. The action runs in the child
    /// before exec and before the stdio `dup2`s, so the descriptor's `O_CLOEXEC` does not stop it. The child does not
    /// inherit it. The caller keeps ownership: the reference is held across `posix_spawn` (`withExtendedLifetime`), and
    /// the object's `deinit` closes the descriptor when its last owner lets go.
    private static func launchPOSIX(
        _ process: Process, workingDirectory: HostGitHeldDirectory? = nil,
        confinement: HostGitConfinementSpawnInfo? = nil
    ) throws -> (pid: pid_t, status: HostGitHelperStatusPipe?) {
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
        // Round 6f (integration 5a, open item c, cause 2; H3-D138): on Darwin the child starts with every descriptor
        // closed except those the file actions below name (the three stdio targets, by `dup2`, `open` or, for a stream
        // already at its own number, `addinherit_np`). A descriptor of this process opened without `O_CLOEXEC` (a
        // concurrent probe's Foundation `Pipe`) then never reaches a git child, which would keep its write end open and
        // hold that reader's EOF until the child exits. The held working directory is used by `addfchdir` before exec,
        // so closing it at exec changes nothing. glibc has no such flag: today's behaviour there.
        // Integration 6a (finding S-T): an ignored disposition and a blocked mask survive exec, so a child of a host that
        // ignores SIGTERM/SIGINT (nucleicd does on purpose, Nucleicd.swift:265-266; the test host does too) ignored the
        // runner's own SIGTERM and git's: a `fetch` that died waited for ever on its `upload-pack`, which git's clean-up
        // ends with SIGTERM. Every child starts with the default action for these signals and an empty mask.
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
            // Darwin: the POSIX.1-2024 name (the SDK deprecates the `_np` twin since macOS 26; the deployment target is
            // above it). glibc: the `_np` name.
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
            // Every launch wires all three streams explicitly (a pipe, an open file, or
            // `FileHandle.nullDevice`), so a missing one means a requested redirect never got its
            // stream. Skipping it would let the child inherit our stdio while the caller reads
            // empty output as if it were valid — fail the launch instead.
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
                // Round 6f: a stream that already sits at its target number gets no `dup2`; with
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

        // Round SB1 (region 3): a confined spawn hands the helper its two descriptors: 3, the status pipe's write end (the
        // helper writes one byte when it cannot start git), and 4, the compiled profile's read end (written here before the
        // spawn: at most 16 KiB, so the write never blocks). The parent's copies of the child ends are closed right after
        // `posix_spawn`, or when this function throws; the read end of the status pipe is kept for the after-call steps.
        // Both pipes are made here, on the spawn queue, close-on-exec and at descriptor 10 or above. A spawn with no
        // confinement takes none of this: the code below is today's.
        var helperStatus: HostGitHelperStatusPipe?
        #if os(macOS)
        var helperChildEnds: [Int32] = []
        defer { for descriptor in helperChildEnds { close(descriptor) } }
        if let confinement {
            guard let pipes = HostGitHelperPipes.make(profile: confinement.blob) else {
                throw POSIXSpawnFailure("the helper's pipes could not be made")
            }
            helperChildEnds = [pipes.statusWrite] + (pipes.profileRead.map { [$0] } ?? [])
            helperStatus = HostGitHelperStatusPipe(readEnd: pipes.statusRead)
            code = HostGitConfinement.addHelperPipes(
                to: &actions, statusWriteEnd: pipes.statusWrite, profileReadEnd: pipes.profileRead)
            guard code == 0 else { throw POSIXSpawnFailure(code) }
        }
        #else
        // Never a confined call without the helper: the switch is off on this platform, so this is unreachable.
        if confinement != nil { throw POSIXSpawnFailure("confinement is not available on this platform") }
        #endif

        let argv = try CStringVector([executable] + (process.arguments ?? []))
        let environment = process.environment ?? ProcessInfo.processInfo.environment
        let envp = try CStringVector(environment.sorted(by: { $0.key < $1.key }).map {
            "\($0.key)=\($0.value)"
        })
        var argvValues = argv.values
        var environmentValues = envp.values
        var pid: pid_t = 0
        // Round 6e: the held folder's descriptor stays open until `posix_spawn` has run the child's file actions.
        code = withExtendedLifetime(workingDirectory) {
            posix_spawn(&pid, executable, &actions, &attributes, &argvValues, &environmentValues)
        }
        guard code == 0, pid > 0 else { throw POSIXSpawnFailure(code == 0 ? EINVAL : code) }
        return (pid, helperStatus)
    }

    #endif
}

#if !os(Windows)
/// Round SB1: the read end of one confined spawn's status pipe. The helper writes one byte on descriptor 3 only when it
/// fails before it starts git, and closes the descriptor on exec, so once the child ended the pipe holds that byte or
/// nothing; one non-blocking read answers. Closed by `takeByte` or when the last owner lets go.
final class HostGitHelperStatusPipe: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32

    init(readEnd: Int32) {
        descriptor = readEnd
    }

    func takeByte() -> UInt8? {
        lock.lock()
        defer { lock.unlock() }
        guard descriptor >= 0 else { return nil }
        let flags = fcntl(descriptor, F_GETFL)
        if flags >= 0 { _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) }
        var byte: UInt8 = 0
        var count: Int
        repeat { count = read(descriptor, &byte, 1) } while count < 0 && errno == EINTR
        close(descriptor)
        descriptor = -1
        return count == 1 ? byte : nil
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
    }
}

#if os(macOS)
/// Round SB1: the two pipes of one confined spawn (status: helper writes, this process reads; profile: this process
/// writes the compiled rules and closes its end, the helper reads). Every descriptor is close-on-exec and at 10 or above,
/// so the helper's own descriptors 3 and 4 are never one of these.
struct HostGitHelperPipes {
    let statusRead: Int32
    let statusWrite: Int32
    let profileRead: Int32?

    /// A pipe with both ends at descriptor 10 or above, close-on-exec.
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

    /// The pipes, with `profile` (at most 16 KiB, the helper's bound) already written and its write end closed; nil when a pipe cannot be made
    /// or the profile does not fit (the caller then does not start the call: a confined call never runs without them).
    static func make(profile: [UInt8]?) -> HostGitHelperPipes? {
        if let profile, profile.count > 16384 { return nil }
        guard let status = highPipe() else { return nil }
        guard let profile else {
            return HostGitHelperPipes(statusRead: status.read, statusWrite: status.write, profileRead: nil)
        }
        guard let made = highPipe() else {
            close(status.read)
            close(status.write)
            return nil
        }
        let written = profile.withUnsafeBytes { write(made.write, $0.baseAddress, $0.count) }
        close(made.write)
        guard written == profile.count else {
            close(made.read)
            close(status.read)
            close(status.write)
            return nil
        }
        return HostGitHelperPipes(statusRead: status.read, statusWrite: status.write, profileRead: made.read)
    }
}
#endif
#endif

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

/// Hands a configured `Process` (not `Sendable`) across to the spawn queue. Safe: the caller
/// finishes configuring before the hop, doesn't touch the process until the continuation resumes,
/// and every post-spawn read (pid, exit status) happens-after that resume.
private struct ProcessBox: @unchecked Sendable {
    let process: Process
    init(_ process: Process) { self.process = process }
}

/// Collects pipe chunks across `DispatchIO` callbacks. All access happens on the serial
/// `GitRunner.ioQueue`, which is what makes the unchecked `Sendable` sound.
private final class PipeAccumulator: @unchecked Sendable {
    private var data = Data()
    func append(_ chunk: DispatchData) { data.append(contentsOf: chunk) }
    func take() -> Data { data }
}

/// Round 6h (supervisor's item to W1; the package's S8-1): `PipeAccumulator` with a byte limit, counted as the chunks
/// arrive; never holds more than `limit` bytes. Lock-guarded (the read handler runs on the serial `ioQueue`, the guard
/// only makes the once-only answers independent of that).
private final class LimitedPipeAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var data = Data()
    private var over = false
    private var resumed = false
    private var overflowTold = false

    init(limit: Int) {
        self.limit = max(0, limit)
    }

    /// Appends `chunk`; false (nothing appended, from then on) once the total would pass the limit.
    func append(_ chunk: DispatchData) -> Bool {
        lock.withLock {
            if over { return false }
            if chunk.count > limit - data.count {
                over = true
                return false
            }
            data.append(contentsOf: chunk)
            return true
        }
    }

    /// True for the first caller only: the one that resumes the reader's continuation.
    func claimResume() -> Bool {
        lock.withLock {
            if resumed { return false }
            resumed = true
            return true
        }
    }

    /// Round 6i (X6h-4): true for the first caller only: the draining reader that tells its call the limit was passed.
    func claimOverflowNotice() -> Bool {
        lock.withLock {
            if overflowTold { return false }
            overflowTold = true
            return true
        }
    }

    func take() -> Data { lock.withLock { data } }
}

/// Round 6h (supervisor's item to W1): set once when a captured stream passed its limit. `claim()` answers true to the
/// first caller only (the one that kills the process group).
private final class OverflowFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func claim() -> Bool {
        lock.withLock {
            if value { return false }
            value = true
            return true
        }
    }

    var isSet: Bool { lock.withLock { value } }
}

/// Lock-guarded one-way flag: set once (by the deadline task or the cancellation handler, both
/// off-actor) and read after the wait to tell "exited on its own" from "was killed" — the
/// termination handler fires either way, so the exit alone can't distinguish them.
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

/// One-shot await of a `Process` termination handler: `fire()` from the handler, `wait()` from the
/// caller. Lets `run` install the handler before spawning (no exit-before-handler race) yet await
/// exit *outside* the spawn lock. Idempotent; if termination beat the waiter, `wait()` returns at once.
final class TerminationSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var continuation: CheckedContinuation<Void, Never>?

    func fire() {
        lock.lock()
        fired = true
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume()
    }

    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if fired {
                lock.unlock()
                c.resume()
            } else {
                continuation = c
                lock.unlock()
            }
        }
    }
}

// MARK: - Round 6e: git's working directory by held descriptor

/// Round 6e (reviews of round 6d: A1 (E), B7, C-5). A folder opened by a walk that followed no link, and held open so
/// that git can be started with it as its working directory (`posix_spawn_file_actions_addfchdir_np`, `launchPOSIX`) and
/// told relative names (`.`, a bare name).
/// - The kernel resolves those names from this descriptor. A link swapped in afterwards at any component of `path`
///   changes nothing, because the path is not walked again.
/// - git turns them into absolute names through `getcwd()` at its start (measured, git 2.47.3), and `getcwd` answers
///   where this folder really is at that moment.
///
/// Ownership: the object owns `descriptor` from `init(adopting:…)` on, and its `deinit` closes it exactly once; nothing
/// else ever closes it. A user borrows the descriptor by holding a strong reference for as long as it needs it:
/// - the spawn holds it until `posix_spawn` has returned (`withExtendedLifetime`; the child's working directory is set
///   before exec, and from then on the child holds the folder itself);
/// - the after-call checks hold it until they are done.
/// The descriptor is opened `O_CLOEXEC`, so no child inherits it (measured: the child's descriptor table holds 0, 1, 2
/// only).
///
/// A folder the app made itself for a call (`makeChild`: a new worktree's folder; round 6f: the staging call folder of an
/// `init` or a clone, which is empty again once its result has been moved into place) remembers its
/// parent and its name. Its `deinit` removes it with `unlinkat(…, AT_REMOVEDIR)`, relative to the parent's held
/// descriptor, only when that name is still this folder (device and inode). The kernel removes only an EMPTY folder:
/// - a clone or worktree that git filled stays;
/// - one the call never reached (a refusal, a failed spawn), or one git left empty after a failure, goes, as git
///   removes a clone destination it made itself.
///
/// Equality is identity of the object.
final class HostGitHeldDirectory: Sendable, Equatable {
    let descriptor: Int32
    /// The absolute path the folder was opened from; what the gates and the location rule see.
    let path: String
    /// Device and inode of the folder (`fstat` of `descriptor` when opened).
    let identity: SessionFileOpen.Identity
    private let createdIn: HostGitHeldDirectory?
    private let createdName: String?

    /// Adopts `descriptor`, which must be open on a folder whose identity is `identity`: from here on this object owns
    /// it, and the caller never closes it.
    init(adopting descriptor: Int32, path: String, identity: SessionFileOpen.Identity) {
        self.descriptor = descriptor
        self.path = path
        self.identity = identity
        createdIn = nil
        createdName = nil
    }

    private init(
        adoptingMade descriptor: Int32, path: String, identity: SessionFileOpen.Identity, parent: HostGitHeldDirectory,
        name: String
    ) {
        self.descriptor = descriptor
        self.path = path
        self.identity = identity
        createdIn = parent
        createdName = name
    }

    static func == (left: HostGitHeldDirectory, right: HostGitHeldDirectory) -> Bool {
        left === right
    }

    #if !os(Windows)
    /// Opens `path` by `HostGitDescriptorFiles.openWalking`: from `/`, no link at any component. `path` must be
    /// absolute, lexical and link-free (the answer of `HostGitLocationResolver.linkFreePath`). With `creatingMode`, the
    /// missing folders are made with `mkdirat` through the walk's descriptors. Throws `SessionFileOpen.Failure`.
    static func open(walking path: String, creatingMode: Int? = nil) throws -> HostGitHeldDirectory {
        let opened = try HostGitDescriptorFiles.openWalking(path, creatingMode: creatingMode)
        guard let last = opened.chain.last else {
            HostGitDescriptorFiles.close(opened.descriptor)
            throw SessionFileOpen.Failure(code: EIO)
        }
        return HostGitHeldDirectory(adopting: opened.descriptor, path: path, identity: last)
    }

    /// Makes the NEW folder `name` inside this one (`mkdirat`; an existing entry of any kind, a planted link included,
    /// throws `EEXIST`) and holds it. 0777 under the process umask, as git's own `mkdir` of a destination. See the type's
    /// note for what happens to it when it is released empty.
    func makeChild(named name: String, mode: Int = 0o777) throws -> HostGitHeldDirectory {
        let made = try HostGitDescriptorFiles.makeDirectory(named: name, in: descriptor, mode: mode)
        return HostGitHeldDirectory(
            adoptingMade: made.descriptor, path: Self.join(path, name), identity: made.identity, parent: self,
            name: name)
    }

    /// Opens the existing real folder `name` inside this one (`O_NOFOLLOW`: a link throws) and holds it.
    func openChild(named name: String) throws -> HostGitHeldDirectory {
        let child = try HostGitDescriptorFiles.openDirectory(named: name, in: descriptor)
        guard let identity = SessionFileOpen.identity(ofDescriptor: child) else {
            HostGitDescriptorFiles.close(child)
            throw SessionFileOpen.Failure(code: EIO)
        }
        return HostGitHeldDirectory(adopting: child, path: Self.join(path, name), identity: identity)
    }

    /// The identity of the entry `name` of this folder (`fstatat … AT_SYMLINK_NOFOLLOW`) when it is a real directory;
    /// nil when it is missing, a link or anything else.
    func childFolderIdentity(_ name: String) -> SessionFileOpen.Identity? {
        guard HostPathBytes.isComponent(name), let kernel = HostPathBytes.kernelPath(name) else { return nil }
        var info = stat()
        guard fstatat(descriptor, kernel, &info, AT_SYMLINK_NOFOLLOW) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            return nil
        }
        return SessionFileOpen.Identity(info)
    }

    /// Whether `path` names this folder now: `stat` (following links: what any user of the path reaches) gives this
    /// identity, and so does the held descriptor.
    var pathStillNamesIt: Bool {
        Self.identity(atPath: path) == identity && SessionFileOpen.identity(ofDescriptor: descriptor) == identity
    }

    /// `stat` of `path` (links followed), by its own bytes; nil when it cannot be taken.
    static func identity(atPath path: String) -> SessionFileOpen.Identity? {
        guard let kernel = HostPathBytes.kernelPath(path) else { return nil }
        var info = stat()
        guard stat(kernel, &info) == 0 else { return nil }
        return SessionFileOpen.Identity(info)
    }
    #endif

    private static func join(_ directory: String, _ name: String) -> String {
        directory.utf8.last == HostPathBytes.slash ? directory + name : directory + "/" + name
    }

    deinit {
        #if !os(Windows)
        if let createdIn, let createdName, let kernel = HostPathBytes.kernelPath(createdName) {
            var info = stat()
            if fstatat(createdIn.descriptor, kernel, &info, AT_SYMLINK_NOFOLLOW) == 0,
               (info.st_mode & S_IFMT) == S_IFDIR, SessionFileOpen.Identity(info) == identity
            {
                // Fails with ENOTEMPTY for a folder git filled: only an empty one goes.
                _ = unlinkat(createdIn.descriptor, kernel, AT_REMOVEDIR)
            }
        }
        #endif
        HostGitDescriptorFiles.close(descriptor)
    }
}

/// Round 6e: what git may be told about its work tree when its working directory is a held folder
/// (`GitRunner.run(_:inHeld:workTree:env:timeout:)`). The rewrite is made at the spawn, after every gate has seen the
/// absolute values.
enum HostGitHeldWorkTree: Sendable, Equatable {
    /// The call's work tree is the held folder. The location's absolute `GIT_WORK_TREE` must name that folder (device and
    /// inode, checked before the spawn and again at it) and is replaced by `.`. Any other folder refuses
    /// (`HostGitRefusal.location(.pointerMismatch)`). Measured: an absolute `GIT_WORK_TREE` is realpath'd by git BY PATH
    /// and chdir'd to, so a swapped-in link there would take the checkout elsewhere.
    /// Round 6f (review RA, S5-1): the `.` is no full cure either. git realpaths `.` at its start-up too (from the held
    /// working directory, through `getcwd`) and then chdirs to that PATH, so a folder swapped in the moment between git's
    /// start and that `chdir` still moves the checkout. That start-up window (sub-millisecond, not something an agent can
    /// time) is an accepted limit of landing 1 (H3-D125, review RA S2-2); `init` and `clone` avoid it by staging.
    case heldFolder
    /// The call needs no work tree. Only `worktree add` (with `--no-checkout`, run in the new folder as `.`) is accepted;
    /// any other verb refuses. `GIT_WORK_TREE` is removed and `GIT_IMPLICIT_WORK_TREE=0` set. Measured: git then makes
    /// no `chdir` at all and creates the worktree relative to the held folder.
    case noWorkTree
}

/// Round 6e: what `run(_:inHeld:workTree:env:timeout:)` hands the spawn of its own call, through a task-local value. It
/// is matched by the spawn path (and by `checkBeforeSpawn`) through the working directory's path, by bytes, and the
/// whole argument list, so a nested git call made in the same task never takes it (a probe, a profile build, the LFS
/// step).
struct HostGitHeldCall: Sendable {
    let directory: HostGitHeldDirectory
    let arguments: [String]
    let workTree: HostGitHeldWorkTree

    @TaskLocal static var current: HostGitHeldCall? = nil

    /// The call `run(args, in: cwd, …)` is this one.
    func matches(arguments args: [String], cwd: String) -> Bool {
        HostPathBytes.same(directory.path, cwd) && args.count == arguments.count
            && zip(args, arguments).allSatisfy { HostPathBytes.same($0, $1) }
    }
}

extension GitRunner {
    /// Round 6e: `run(_:in:env:timeout:)` with git's working directory given as the held folder `directory`, instead of a
    /// path. `directory.path`, the path it was opened from, is what the location rule and every gate see, exactly as
    /// for `run(args, in: directory.path, …)`. git itself is started at the descriptor
    /// (`posix_spawn_file_actions_addfchdir_np`), and `workTree` says what it is told about its work tree
    /// (`HostGitHeldWorkTree`).
    /// - Before anything runs, the pair is verified: `directory.path` must name the held folder (device and inode),
    ///   or the call is refused (`HostGitRefusal.location(.pointerMismatch)`, LOG2). The same check, and the work-tree
    ///   rule, are made again right before the spawn (`checkBeforeSpawn`).
    /// - The caller passes relative names only for what lies below the held folder (`.`).
    /// - git only (a gh runner throws `GitError.spawnFailed`).
    /// - Windows: the call by path, as before.
    /// The caller keeps `directory`; this call borrows it until it returns.
    @discardableResult
    func run(
        _ args: [String], inHeld directory: HostGitHeldDirectory, workTree: HostGitHeldWorkTree,
        env: [String: String] = [:], timeout: TimeInterval = GitRunner.defaultTimeout
    ) async throws -> GitCommandResult {
        #if os(Windows)
        return try await run(args, in: directory.path, env: env, timeout: timeout)
        #else
        guard HostGitExecutableKind.of(resolvedPath: executable) == .git else {
            throw GitError.spawnFailed("\(executable): a held working directory is for git only")
        }
        guard directory.pathStillNamesIt else {
            let verb = HostGitArgs.verbIndex(args).map { args[$0] } ?? ""
            HostGitRunnerLog.refused(
                hash: "-", verb: HostGitArgs.logVerb(verb), code: HostGitRunnerLog.code(.pointerMismatch))
            throw HostGitRefusal.location(.pointerMismatch, repositoryHash: HostGitRefusal.routeKey(forWorkTree: directory.path))
        }
        let call = HostGitHeldCall(directory: directory, arguments: args, workTree: workTree)
        return try await HostGitHeldCall.$current.withValue(call) {
            try await run(args, in: directory.path, env: env, timeout: timeout)
        }
        #endif
    }

    #if !os(Windows)
    /// Round 6e, `checkBeforeSpawn`'s part for a held call: the path still names the held folder, and the work-tree rule
    /// holds (`.heldFolder`: the location's work tree IS the held folder, by device and inode; `.noWorkTree`: the call is
    /// `worktree add`). Otherwise LOG2, M3 (`pointerMismatch`) and the refusal; nothing is spawned.
    private static func checkHeldCall(_ call: HostGitHeldCall, after: HostGitAfterCall, cwd: String) throws {
        var sound = call.directory.pathStillNamesIt
        switch call.workTree {
        case .heldFolder:
            let tree = after.location?.workTree.flatMap { HostGitHeldDirectory.identity(atPath: $0) }
            sound = sound && tree == call.directory.identity
        case .noWorkTree:
            sound = sound && after.verb == "worktree" && after.arguments.first == "add"
        }
        guard !sound else { return }
        let logVerb = HostGitArgs.logVerb(after.verb)
        let hash = after.location.map { HostGitNotices.repositoryHash(commonDirectory: $0.commonDirectory) }
        HostGitRunnerLog.refused(hash: hash ?? "-", verb: logVerb, code: HostGitRunnerLog.code(.pointerMismatch))
        HostGitRunnerLog.postLocationNotice(
            .pointerMismatch, commonDirectory: after.location?.commonDirectory, workTree: cwd, verb: logVerb)
        throw HostGitRefusal.location(.pointerMismatch, repositoryHash: hash)
    }
    #endif

    /// Round 6e: git's working directory for the spawn about to be made, when it is a held folder. Called on the spawn line
    /// of `run`, `runRedirected` and `runStreamingInput`, after every gate and after `checkBeforeSpawn`:
    /// - an `init` the no-location rule governs: the folder the rule's walk opened (its `GIT_DIR` is already the relative
    ///   `.git`); round 6f: the staging call folder when it is staged;
    /// - a `clone` the rule governs: the destination the app made inside the walked parent (its operand is already `.`);
    ///   round 6f: always the staging call folder (`HostGitNoLocationTarget.spawnDirectory`);
    /// - a call of `run(_:inHeld:…)` (matched by path and argument list): the caller's folder. Here the environment is
    ///   rewritten as `HostGitHeldWorkTree` says. For `.heldFolder`, `GIT_WORK_TREE` must still name the held folder
    ///   (device and inode, taken now); otherwise `HostGitRefusal.location(.pointerMismatch)` is thrown, which the spawn
    ///   path reports as `GitError.spawnFailed` (`checkBeforeSpawn` refused the same case a moment before, as itself).
    /// nil otherwise (gh, every other call, Windows): the working directory is the path, as before.
    private func heldWorkingDirectory(
        for process: Process, args: [String], cwd: String, target: HostGitNoLocationTarget
    ) throws -> HostGitHeldDirectory? {
        #if os(Windows)
        return nil
        #else
        guard HostGitExecutableKind.of(resolvedPath: executable) == .git else { return nil }
        if let held = target.spawnDirectory { return held }
        guard let call = HostGitHeldCall.current, call.matches(arguments: args, cwd: cwd) else { return nil }
        var environment = process.environment ?? [:]
        switch call.workTree {
        case .heldFolder:
            guard let tree = environment["GIT_WORK_TREE"],
                  HostGitHeldDirectory.identity(atPath: tree) == call.directory.identity
            else { throw HostGitRefusal.location(.pointerMismatch, repositoryHash: HostGitRefusal.routeKey(forWorkTree: cwd)) }
            environment["GIT_WORK_TREE"] = "."
        case .noWorkTree:
            environment.removeValue(forKey: "GIT_WORK_TREE")
            environment["GIT_IMPLICIT_WORK_TREE"] = "0"
        }
        process.environment = environment
        return call.directory
        #endif
    }
}
