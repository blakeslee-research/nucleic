import Foundation
import Testing

@testable import NucleicCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// Round 6f of slice H3, writer W3 (.orchestra-notes/h3-6f-plan.md, section 3, W3): the profile's part. RC-2 (b) (the push
// and rewrite keys from the user's files only), D-3 (no `-`-named remote carried), E(d) (the in-process repository lock
// waits until the call's one deadline). (Round 6g, decision a1: the E(e) / RB-11 (2) test of the include look is replaced
// by `HostGitProfileRoundSixGTests.aFifoIncludeNeverReachesTheListing`, which proves git never opens such a FIFO.) Each
// test names the one edit that makes it fail. Everything lives in a fresh temporary folder, with
// its own data root; real git runs only there (bounded, no system config, a global config the test writes or none); the
// lock tests use their own in-process lock registry (`HostGitRepositoryLock.$testProcess`), so no other suite's lock is
// touched. No wait is unbounded: every wait for a lock is raced against a 10 s timer or polled for at most 5 s.

#if DEBUG && !os(Windows)

@Suite("Host git round 6f: profile keys, the repository lock's deadline", .hostGitTestTrust)
struct HostGitProfileRoundSixFTests {
    init() {
        TestProcessGuards.install()
    }

    // MARK: RC-2 (b): `remote.*.pushurl`, `url.*.insteadOf`, `url.*.pushInsteadOf`

    /// A repository inside an agent-writable root whose config names its own push URL and URL rewrites: none of the three
    /// reaches `S/config`, while its fetch URL does and the user's own global rewrite reaches `S/global`. The same
    /// repository exempt (section 3.6.6) keeps all three. Fails with the three keys taken off
    /// `HostGitProfileKeys.userFilesOnly` (HostGitProfile.swift): `S/config` holds the repository's `pushurl` and rewrites.
    @Test(.timeLimit(.minutes(1))) func rewriteKeysComeFromTheUsersFilesOnly() async throws {
        let scratch = try F6PScratch()
        defer { scratch.remove() }
        let layout = try F6PLayout(scratch)
        let userGlobal = scratch.path("home/gitconfig")
        try f6pWrite("[url \"https://user-mirror.invalid/\"]\n\tinsteadOf = https://user.invalid/\n", to: userGlobal)
        try f6pAppend(
            "[remote \"origin\"]\n\turl = https://example.invalid/r.git\n\tpushurl = ssh://git@agent.invalid/r.git\n"
                + "[url \"https://agent-mirror.invalid/\"]\n\tinsteadOf = https://example.invalid/\n"
                + "[url \"ssh://git@agent-push.invalid/\"]\n\tpushInsteadOf = https://example.invalid/\n",
            to: layout.common + "/config")
        let probe = f6pProbe(global: userGlobal)
        let repositoryKeys = [
            "remote.origin.pushurl", "url.https://agent-mirror.invalid/.insteadof",
            "url.ssh://git@agent-push.invalid/.pushinsteadof",
        ]

        let inside = try await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: layout.trust, keepsRepositoryPrograms: false,
            dataRoot: layout.dataRoot, probe: probe
        ).get()
        let config = try f6pListing(inside.commonDirectory + "/config")
        // Landing 1b, class P (pre-approved shape): the repository's own remote.<n>.url no longer reaches S inside a root.
        #expect(config["remote.origin.url"] == nil)
        for key in repositoryKeys {
            #expect(config[key] == nil, "\(key)")
        }
        let global = try f6pListing(inside.globalConfigPath)
        #expect(global["url.https://user-mirror.invalid/.insteadof"] == ["https://user.invalid/"], "the user's own rule")

        let exemptTrust = HostGitTrustSnapshot(
            recordedCommonDirectories: [layout.common], agentWritableRoots: [], exemptCommonDirectories: [layout.common])
        let exempt = try await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: exemptTrust, keepsRepositoryPrograms: true,
            dataRoot: URL(fileURLWithPath: try scratch.directory("data-exempt")), probe: probe
        ).get()
        let exemptConfig = try f6pListing(exempt.commonDirectory + "/config")
        #expect(exemptConfig["remote.origin.pushurl"] == ["ssh://git@agent.invalid/r.git"])
        #expect(exemptConfig["url.https://agent-mirror.invalid/.insteadof"] == ["https://example.invalid/"])
        #expect(exemptConfig["url.ssh://git@agent-push.invalid/.pushinsteadof"] == ["https://example.invalid/"])
    }

    // MARK: D-3: a remote whose name starts with `-`

    /// git hands a remote's name to `fetch` as an argument, so a remote named `-x` would be an option there. No key of
    /// such a remote reaches `S/config` (the other remotes' do), and a replayed change of one never reaches `<C>/config`;
    /// a `-`-named promisor still makes the profile unavailable (its hard guard, as before).
    /// Fails with the dash guard removed from `ProfileBuilder.isCarriedFromRepository` (HostGitReadRepository.swift):
    /// `S/config` holds `remote.-x.url`; and with it removed from `ReplayNarrowing.isCarriedFromRepository`
    /// (HostGitProfile.swift): the replay applies `remote.-x.tagopt`.
    @Test(.timeLimit(.minutes(1))) func aDashNamedRemoteIsNotCarried() async throws {
        let scratch = try F6PScratch()
        defer { scratch.remove() }
        let layout = try F6PLayout(scratch)
        try f6pAppend(
            "[remote \"origin\"]\n\turl = https://example.invalid/r.git\n"
                + "[remote \"-x\"]\n\turl = https://example.invalid/x.git\n\tfetch = +refs/heads/*:refs/remotes/x/*\n",
            to: layout.common + "/config")
        let probe = f6pProbe(global: "/dev/null")
        let built = try await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: layout.trust, keepsRepositoryPrograms: false,
            dataRoot: layout.dataRoot, probe: probe
        ).get()
        let config = try f6pListing(built.commonDirectory + "/config")
        // Landing 1b, class P (pre-approved shape): the repository's own remote.<n>.url no longer reaches S inside a root.
        #expect(config["remote.origin.url"] == nil)
        #expect(!config.keys.contains { $0.hasPrefix("remote.-x.") }, "\(config.keys.sorted())")

        // The replay narrowing: nothing of `remote.-x` is written back into `<C>/config`.
        let identity = try #require(HostGitLocationResolver.identity(of: layout.main))
        let plan = HostGitReplayPlan(renames: [], removals: [], changes: [
            HostGitConfigChange(key: "remote.-x.tagopt", values: ["--no-tags"]),
        ])
        let outcome = try await HostGitProfile.applyReplay(
            plan, before: [], location: layout.main, identity: identity, dataRoot: layout.dataRoot, probe: probe)
        #expect(outcome.installed)
        #expect(outcome.applied == 0)
        let repositoryConfig = try f6pListing(layout.common + "/config")
        #expect(repositoryConfig["remote.-x.tagopt"] == nil)

        // A `-`-named promisor: the profile is unavailable, as before (the hard guard, not a silent drop).
        let promisorScratch = try F6PScratch()
        defer { promisorScratch.remove() }
        let promisor = try F6PLayout(promisorScratch)
        try f6pAppend("[remote \"-y\"]\n\tpromisor = true\n\turl = https://example.invalid/y.git\n",
                      to: promisor.common + "/config")
        let refused = await HostGitReadRepository.readLocation(
            for: promisor.main, userPrograms: .none, trust: promisor.trust, keepsRepositoryPrograms: false,
            dataRoot: promisor.dataRoot, probe: probe)
        if case .success = refused { Issue.record("a `-`-named promisor was accepted") }
    }

    // MARK: E(d): the in-process wait ends at the call's one deadline

    /// Another task of this process holds the repository's in-process lock and does not let go. `readLocation` waits at
    /// most until its one deadline (`HostGitRepositoryFileLock.testWaitBound`, 1 s here) and fails `repositoryBusy`
    /// (M26) with one `hostgit.profile.busy … site=in-process` line; the holder then finishes normally and leaves the lock
    /// free. Raced against 10 s: on a timeout the holder is released, so a wait that never ends cannot hang the run.
    /// Fails with `readLocation` back to the plain `withLock` (HostGitReadRepository.swift, `readLocation`): it waits
    /// past 10 s.
    @Test(.timeLimit(.minutes(1))) func anInProcessWaitEndsAtTheDeadline() async throws {
        let scratch = try F6PScratch()
        defer { scratch.remove() }
        let work = scratch.path("nowhere")
        let common = work + "/.git"
        let location = HostGitLocation(
            workTree: work, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
        let trust = HostGitTrustSnapshot(
            recordedCommonDirectories: [common], agentWritableRoots: [], exemptCommonDirectories: [])
        let dataRoot = URL(fileURLWithPath: try scratch.directory("data"))
        let capture = HostGitLogCapture()
        try await HostGitRepositoryLock.$testProcess.withValue("f6-wait-" + UUID().uuidString) {
            try await HostGitRepositoryFileLock.$testWaitBound.withValue(1) {
                try await HostGitNotices.$testCapture.withValue(capture) {
                    let lock = HostGitRepositoryLock.forRepository(
                        hash: HostGitProfile.repositoryKey(commonDirectory: common))
                    let gate = F6Gate()
                    let holder = Task { await lock.withLock { await gate.wait() } }
                    try await f6WaitUntil { lock.isHeld }
                    let started = Date()
                    let raced: F6Raced<Result<HostGitReadLocation, HostGitProfileFailure>> = await withTaskGroup(
                        of: F6Raced<Result<HostGitReadLocation, HostGitProfileFailure>>.self
                    ) { group in
                        group.addTask {
                            let result = await HostGitReadRepository.readLocation(
                                for: location, userPrograms: .none, trust: trust, keepsRepositoryPrograms: false,
                                dataRoot: dataRoot, probe: { _, _ in "" })
                            return .finished(result)
                        }
                        group.addTask {
                            try? await Task.sleep(nanoseconds: 10_000_000_000)
                            return .timedOut
                        }
                        let first = await group.next() ?? .timedOut
                        gate.open()   // lets a wait that did not end by itself end now
                        group.cancelAll()
                        for await _ in group {}
                        return first
                    }
                    let elapsed = Date().timeIntervalSince(started)
                    gate.open()
                    await holder.value
                    guard case .finished(let result) = raced else {
                        Issue.record("readLocation was still waiting for the in-process lock after 10 s")
                        return
                    }
                    #expect(result == .failure(.repositoryBusy))
                    #expect(elapsed < 10)
                    #expect(capture.lines.contains {
                        $0.line.contains("hostgit.profile.busy") && $0.line.contains("site=in-process")
                    })
                    try await f6WaitUntil { !lock.isHeld }
                    #expect(lock.testWaiterCount == 0)
                }
            }
        }
    }

    /// The hand-over (pin): a bounded waiter that gives up is gone from the queue and never takes a later turn; the
    /// unbounded waiter queued behind it gets the lock when the holder lets go; afterwards the lock is free (a call whose
    /// deadline has already passed takes a free lock at once). Then 40 rounds of a bounded waiter whose deadline falls
    /// around the holder's release: each waiter either ran or was refused (its continuation resumed exactly once: a
    /// second resume traps), and the lock always ends free with no waiter left (no lost wake-up, no leaked hold).
    @Test(.timeLimit(.minutes(1))) func aTimedOutWaiterNeverTakesALaterTurn() async throws {
        try await HostGitRepositoryLock.$testProcess.withValue("f6-turn-" + UUID().uuidString) {
            try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                let lock = HostGitRepositoryLock.forRepository(hash: "f6f6f6f6f6f6f6f6")
                let gate = F6Gate()
                let holder = Task { await lock.withLock { await gate.wait() } }
                try await f6WaitUntil { lock.isHeld }

                let first = F6Flag()
                do {
                    try await lock.withLock(until: DispatchTime.now().uptimeNanoseconds + 200_000_000) { first.set() }
                    Issue.record("the bounded waiter ran while the lock was held")
                } catch let failure as HostGitProfileFailure {
                    #expect(failure == .repositoryBusy)
                }
                #expect(lock.testWaiterCount == 0)
                #expect(lock.isHeld, "the holder still holds it")

                let second = F6Flag()
                let waiter = Task { await lock.withLock { second.set() } }
                try await f6WaitUntil { lock.testWaiterCount == 1 }
                gate.open()
                await holder.value
                await waiter.value
                #expect(second.isSet)
                #expect(!first.isSet)
                try await f6WaitUntil { !lock.isHeld }
                #expect(lock.testWaiterCount == 0)

                let third = F6Flag()
                try await lock.withLock(until: DispatchTime.now().uptimeNanoseconds) { third.set() }
                #expect(third.isSet, "a free lock is taken whatever the deadline")

                for round in 0..<40 {
                    let roundGate = F6Gate()
                    let roundHolder = Task { await lock.withLock { await roundGate.wait() } }
                    try await f6WaitUntil { lock.isHeld }
                    let ran = F6Flag()
                    let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(1 + round % 5) * 1_000_000
                    let bounded = Task { () -> Bool in
                        do {
                            try await lock.withLock(until: deadline) { ran.set() }
                            return true
                        } catch {
                            return false
                        }
                    }
                    try await Task.sleep(nanoseconds: UInt64(round % 5) * 1_000_000)
                    roundGate.open()
                    await roundHolder.value
                    let tookIt = await bounded.value
                    #expect(tookIt == ran.isSet, "round \(round)")
                    try await f6WaitUntil { !lock.isHeld }
                    #expect(lock.testWaiterCount == 0, "round \(round)")
                }
            }
        }
    }
}

// MARK: - Helpers (this file's own)

private struct F6PError: Error, CustomStringConvertible {
    let description: String
}

/// A fresh temporary directory, canonical (`realpath`), removed by `remove()`.
private struct F6PScratch {
    let base: String

    init() throws {
        let raw = NSTemporaryDirectory() + "/hostgit-6f-p-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        guard let resolved = realpath(raw, nil) else { throw F6PError(description: "realpath failed") }
        defer { free(resolved) }
        base = String(cString: resolved)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: base)
    }

    func path(_ relative: String) -> String {
        base + "/" + relative
    }

    @discardableResult
    func directory(_ relative: String) throws -> String {
        let full = path(relative)
        try FileManager.default.createDirectory(atPath: full, withIntermediateDirectories: true)
        return full
    }
}

/// Real git, run directly (not through `GitRunner`): no system config, `global` as the global config, no hooks; bounded
/// at 60 s (killed after it); output through a file (no pipe to fill).
private enum F6PGit {
    static func output(_ arguments: [String], in directory: String, global: String = "/dev/null") throws -> String {
        let outPath = NSTemporaryDirectory() + "/hostgit-6f-p-out-" + UUID().uuidString
        guard FileManager.default.createFile(atPath: outPath, contents: nil) else {
            throw F6PError(description: "could not make the output file")
        }
        defer { try? FileManager.default.removeItem(atPath: outPath) }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "git", "-c", "user.name=Nucleic Test", "-c", "user.email=test@nucleic.invalid",
            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "-c", "init.defaultBranch=main",
        ] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = global
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            try? handle.close()
            throw error
        }
        let deadline = Date().addingTimeInterval(60)
        while process.isRunning {
            if Date() > deadline {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
                try? handle.close()
                throw F6PError(description: "git \(arguments.first ?? "") did not finish within 60 s")
            }
            usleep(5_000)
        }
        try? handle.close()
        let status = process.terminationStatus
        // As the runner's probe: status 1 of a `config` get form is "not found".
        if status == 1, arguments.first == "config", arguments.contains("--get") || arguments.contains("--get-all") {
            return ""
        }
        guard status == 0 else { throw F6PError(description: "git \(arguments.first ?? "") exited \(status)") }
        return String(decoding: FileManager.default.contents(atPath: outPath) ?? Data(), as: UTF8.self)
    }
}

/// The builder's probe: real git with `global` as the user's global config.
private func f6pProbe(global: String) -> @Sendable ([String], String) async throws -> String {
    { arguments, cwd in try F6PGit.output(arguments, in: cwd, global: global) }
}

/// An agent-writable root `<scratch>/q` holding a recorded repository `q/r` with one commit on `main`, and a data root
/// `<scratch>/data` outside it.
private struct F6PLayout {
    let root: String
    let repo: String
    let dataRoot: URL

    var common: String { repo + "/.git" }
    var trust: HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [root], exemptCommonDirectories: [])
    }
    var main: HostGitLocation {
        HostGitLocation(workTree: repo, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
    }

    init(_ scratch: F6PScratch) throws {
        root = try scratch.directory("q")
        repo = root + "/r"
        dataRoot = URL(fileURLWithPath: try scratch.directory("data"))
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        _ = try F6PGit.output(["init", "-q", "-b", "main", repo], in: repo)
        _ = try F6PGit.output(["commit", "-q", "--allow-empty", "-m", "initial"], in: repo)
    }
}

/// `git config --file <path> --null --list`, as key → values in file order (a valueless entry is nil). Split as H3-D88
/// says (a test-side copy, so the test does not read the code under test's own parser).
private func f6pListing(_ path: String) throws -> [String: [String?]] {
    let directory = (path as NSString).deletingLastPathComponent
    let output = try F6PGit.output(["config", "--file", path, "--null", "--list"], in: directory)
    var result: [String: [String?]] = [:]
    for entry in Array(output.utf8).split(separator: 0) {
        guard let newline = entry.firstIndex(of: 0x0A) else {
            result[String(decoding: entry, as: UTF8.self), default: []].append(nil)
            continue
        }
        let key = String(decoding: entry[..<newline], as: UTF8.self)
        result[key, default: []].append(String(decoding: entry[(newline + 1)...], as: UTF8.self))
    }
    return result
}

private func f6pWrite(_ text: String, to path: String) throws {
    try FileManager.default.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

private func f6pAppend(_ text: String, to path: String) throws {
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(text.utf8))
}

/// Polls `condition` every 2 ms for at most 5 s; throws when it never held.
private func f6WaitUntil(_ condition: @Sendable () -> Bool) async throws {
    for _ in 0..<2_500 {
        if condition() { return }
        try await Task.sleep(nanoseconds: 2_000_000)
    }
    if condition() { return }
    throw F6PError(description: "a condition did not hold within 5 s")
}

/// What a race against the 10 s timer gave.
private enum F6Raced<Value: Sendable>: Sendable {
    case finished(Value)
    case timedOut
}

/// A one-shot gate a parked lock holder waits on; `open()` lets it (and any later waiter) through. Idempotent.
private final class F6Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var parked: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let now: Bool = lock.withLock {
                if opened { return true }
                parked = continuation
                return false
            }
            if now { continuation.resume() }
        }
    }

    func open() {
        let waiting: CheckedContinuation<Void, Never>? = lock.withLock {
            opened = true
            let waiting = parked
            parked = nil
            return waiting
        }
        waiting?.resume()
    }
}

private final class F6Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.withLock { value = true }
    }

    var isSet: Bool { lock.withLock { value } }
}

#endif
