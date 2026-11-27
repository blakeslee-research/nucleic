// Round 6k (writer 6k-W1; `.orchestra-notes/h3-6k-w1.md`, plan section 4 "6k-W1" (g), finding RJ1-2): the runner's route key
// (decision H3-D188, text H3-D216) is proved THROUGH the runner. Round 6j changed ten sites to ask
// `HostGitRefusal.routeKey(forWorkTree:)` for the refusal's repository hash (so a folder outside every agent-writable
// folder is refused with the route key and its own text, M96, instead of a command for an agent's sandbox), and no test went
// through any of them: reverting a site to `nil` passed every test. Each test here makes a call whose working directory
// lies OUTSIDE the agent root, refuses it for the reason of one site, and checks BY VALUE that the refusal carries
// `HostGitRefusal.outsideAgentFoldersRouteKey` (equality with the whole `HostGitRefusal`) and, where the refusal's text is
// routed, that its description holds `HostGitRefusal.outsideAgentFoldersRouteText` and names no git command.
//
// Sites (GitRunner.swift unless named; lines as of round 6j): :226 `run`'s `refuse`; :716 the staged clone's reservation
// (`EEXIST`); :884 and :888 `signingDecision`; :1068 the runner's inert probe; :1565 the check right before an `init`'s
// spawn; :6476 `run(_:inHeld:…)`'s path check; HostGitIndexGuard.swift:181 `withCheckedIndex`. NOT reachable from a test
// without a product seam, listed in the report: GitRunner.swift:6533 (`heldWorkingDirectory`'s `GIT_WORK_TREE` rule: the
// same case was refused a moment before by `checkHeldCall`, as itself, so only a change of the environment between the two
// reaches it) and HostGitIndexGuard.swift:180 (`withCheckedIndex` resolves the fixed call `add -A`, which always needs a
// location, so `.success(nil)` cannot happen).
//
// Scratch folders `nucleic-tests-6k1-<8 hex>` below `NSTemporaryDirectory()` (removed in `defer`), each with its own data
// root (`NucleicPaths.$testDataRoot`) and trust snapshot (`HostGitTrust.$override`); a stand-in `git` answers `git version`
// and then runs the real git; set-up uses plain git with a temporary HOME; nothing touches the real home, data root or
// control base. No test starts a process that outlives it. Each test names the one-edit revert that makes it fail (the
// reverts are in files this writer does not edit: integration makes them). POSIX and DEBUG only.
#if DEBUG && !os(Windows)
import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore

@Suite("Round 6k (6k-W1): the runner's route key reaches the refusal's text", .serialized)
struct GitRunnerRoundSixKTests {
    init() {
        TestProcessGuards.install()
    }

    /// What every test expects of a refusal for a folder outside the roots: the whole value, with the route key.
    private func expectRouteKey(_ refusal: HostGitRefusal?, _ reason: HostGitLocationRefusal, _ site: String) {
        guard let refusal else {
            Issue.record("\(site): no refusal was thrown")
            return
        }
        #expect(
            refusal == .location(reason, repositoryHash: HostGitRefusal.outsideAgentFoldersRouteKey),
            "\(site): the refusal does not carry the route key")
    }

    /// The text of a routed refusal: M96, and no git command.
    private func expectRouteText(_ refusal: HostGitRefusal?, _ site: String) {
        guard let refusal else { return }
        let text = refusal.description
        #expect(text.contains(HostGitRefusal.outsideAgentFoldersRouteText), "\(site): the text lacks the route's own text")
        #expect(!text.contains("`git"), "\(site): the text names a git command")
        #expect(!text.contains(HostGitRefusal.agentRouteWithheld), "\(site): the text is the host-run project's")
    }

    // MARK: the sites that refuse a located call

    /// `run(["status"], in: moved)` for a work tree outside the root whose `.git` file names another repository's admin
    /// folder: refused as `pointerMismatch` with the route key, and the text is M96.
    /// Revert (row k-route-run): GitRunner.swift :226 (`run`'s `refuse`): `repositoryHash: HostGitRefusal.routeKey(forWorkTree:
    /// cwd)` → `repositoryHash: nil` → the refusal carries no key, its text names `git worktree repair`, and the test
    /// FAILS.
    @Test(.timeLimit(.minutes(1))) func aRunnerRefusalOutsideTheRootsWithholdsTheRoute() async throws {
        let f = try K1RunFixture()
        defer { f.cleanup() }
        let moved = try f.movedWorkTree()
        let refusal = await f.refusal { _ = try await f.runner.run(["status"], in: moved) }
        expectRouteKey(refusal, .pointerMismatch, "run")
        expectRouteText(refusal, "run")
    }

    /// `signingDecision(commitArguments: ["commit", "-m", "x"], in: moved, env: [:])` is refused the same way.
    /// Revert (row k-route-sign): GitRunner.swift :888 (`signingDecision`'s `.failure(let refusal)` arm): the same
    /// `routeKey(forWorkTree: cwd)` → `nil`.
    @Test(.timeLimit(.minutes(1))) func aSigningDecisionOutsideTheRootsWithholdsTheRoute() async throws {
        let f = try K1RunFixture()
        defer { f.cleanup() }
        let moved = try f.movedWorkTree()
        let refusal = await f.refusal {
            _ = try await f.runner.signingDecision(commitArguments: ["commit", "-m", "x"], in: moved, env: [:])
        }
        expectRouteKey(refusal, .pointerMismatch, "signingDecision")
        expectRouteText(refusal, "signingDecision")
    }

    /// The signing answer asked for a call that needs no location (`init`: the location rule gives "no location") is
    /// refused as `noRepository` (a commit needs one) with the route key of the folder. `noRepository`'s text names no
    /// command, so the proof is the key in the whole value.
    /// Revert (row k-route-sign-none): GitRunner.swift :884 (`signingDecision`'s `.success(.none)` arm): `routeKey(forWorkTree:
    /// cwd)` → `nil`.
    @Test(.timeLimit(.minutes(1))) func aSigningDecisionWithNoLocationOutsideTheRootsCarriesTheRoute() async throws {
        let f = try K1RunFixture()
        defer { f.cleanup() }
        let folder = f.outside + "/plain-folder"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let refusal = await f.refusal {
            _ = try await f.runner.signingDecision(commitArguments: ["init"], in: folder, env: [:])
        }
        expectRouteKey(refusal, .noRepository, "signingDecision (no location)")
    }

    /// The runner's own inert probe (what the profile builder and the checked index ask git through) is refused the same
    /// way for a work tree outside the root.
    /// Revert (row k-route-probe): GitRunner.swift :1068 (`makeProbe`'s `.failure(let refusal)` arm): `routeKey(forWorkTree:
    /// cwd)` → `nil`.
    @Test(.timeLimit(.minutes(1))) func aProbeOutsideTheRootsWithholdsTheRoute() async throws {
        let f = try K1RunFixture()
        defer { f.cleanup() }
        let moved = try f.movedWorkTree()
        let refusal = await f.refusal {
            let probe = await f.runner.inertProbe(trust: f.trust())
            _ = try await probe(["config", "--get-regexp", "^user[.]"], moved)
        }
        expectRouteKey(refusal, .pointerMismatch, "probe")
        expectRouteText(refusal, "probe")
    }

    /// `HostGitStaging.withCheckedIndex(workTree: moved, …)` resolves the staging call's location first and is refused the
    /// same way; its probe and its body never run.
    /// Revert (row k-route-index): HostGitIndexGuard.swift :181 (`withCheckedIndex`'s `.failure(let refusal)` arm):
    /// `routeKey(forWorkTree: workTree)` → `nil`.
    @Test(.timeLimit(.minutes(1))) func aCheckedIndexOutsideTheRootsWithholdsTheRoute() async throws {
        let f = try K1RunFixture()
        defer { f.cleanup() }
        let moved = try f.movedWorkTree()
        let reached = K1Flag()
        let refusal = await f.refusal {
            _ = try await HostGitStaging.withCheckedIndex(
                workTree: moved, trust: f.trust(), dataRoot: f.dataRoot,
                probe: { _, _ in
                    reached.set()
                    return ""
                }
            ) { _, _ in
                reached.set()
                return 0
            }
        }
        expectRouteKey(refusal, .pointerMismatch, "withCheckedIndex")
        expectRouteText(refusal, "withCheckedIndex")
        #expect(!reached.isSet, "the probe or the body ran for a refused location")
    }

    // MARK: the sites of the no-location rule

    /// A staged clone whose destination name is taken right before its reservation (the DEBUG seam plants a folder there):
    /// refused as `pointerMismatch` before git runs, with the route key of the destination (outside the root).
    /// Integration 6f (class T, where the call is made; every expectation kept): the call's working directory is INSIDE
    /// the agent root and its destination operand (an absolute path) is OUTSIDE it, the one shape the no-location rule
    /// stages with a destination outside the roots (GitRunner.swift :2422 accepts `cwdInside`). With the working directory
    /// outside as well the rule answers `.outsideRoots`: no set-up target, git just runs, and the reservation is never reached.
    /// Revert (row k-route-clone): GitRunner.swift :716 (the reservation's `EEXIST` arm): `routeKey(forWorkTree:
    /// HostGitArgs.join(parent, name))` → `nil`.
    @Test(.timeLimit(.minutes(1))) func aCloneNameTakenOutsideTheRootsWithholdsTheRoute() async throws {
        let f = try K1RunFixture()
        defer { f.cleanup() }
        let source = try f.sourceRepository()
        let parent = f.outside + "/clones"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let plant: @Sendable (String, String) -> Void = { folder, name in
            try? FileManager.default.createDirectory(atPath: folder + "/" + name, withIntermediateDirectories: false)
        }
        let refusal = await f.refusal {
            try await NucleicCore.GitRunner.HostGitTestHooks.$beforeReservation.withValue(plant) {
                _ = try await f.runner.run(["clone", "-q", source, parent + "/copy"], in: f.agent)
            }
        }
        expectRouteKey(refusal, .pointerMismatch, "clone reservation")
        expectRouteText(refusal, "clone reservation")
    }

    /// An `init` whose folder gets a `.git` entry right before the spawn (the DEBUG seam `beforeSpawnCheck` makes it) is
    /// refused as `pointerMismatch` before git runs, with the route key of the folder (outside the root).
    /// Revert (row k-route-init): GitRunner.swift :1565 (`checkBeforeSpawn`'s `.entryAppeared` arm): `routeKey(forWorkTree:
    /// cwd)` → `nil`.
    @Test(.timeLimit(.minutes(1))) func anEntryThatAppearsBeforeAnInitWithholdsTheRoute() async throws {
        let f = try K1RunFixture()
        defer { f.cleanup() }
        // Integration 6f (class T, where the call is made; every expectation kept): an `init` governed by the no-location
        // rule always has its working directory INSIDE the root (GitRunner.swift :2406-2410), where `routeKey(forWorkTree:)`
        // is nil by construction, and an `init` outside every root is `.outsideRoots` (no target, nothing compared). The site
        // is reached with a key by a staged CLONE whose working directory is OUTSIDE the root and whose destination is
        // INSIDE it: an entry planted in the clone's placeholder right after its reservation is `.entryAppeared`.
        let source = try f.sourceRepository()
        let parent = f.agent + "/clones"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let appear: @Sendable (String) -> Void = { placeholder in
            _ = chmod(placeholder, 0o700)
            _ = FileManager.default.createFile(atPath: placeholder + "/planted", contents: Data())
        }
        let refusal = await f.refusal {
            try await NucleicCore.GitRunner.HostGitTestHooks.$afterReservation.withValue(appear) {
                _ = try await f.runner.run(["clone", "-q", source, parent + "/copy"], in: f.outside)
            }
        }
        expectRouteKey(refusal, .pointerMismatch, "init entry")
        expectRouteText(refusal, "init entry")
    }

    /// A call held at a folder whose path no longer names it (the folder was moved aside and another made at the path) is
    /// refused as `pointerMismatch` with the route key of the held folder's path (outside the root).
    /// Revert (row k-route-held): GitRunner.swift :6476 (`run(_:inHeld:…)`'s `guard directory.pathStillNamesIt` arm):
    /// `routeKey(forWorkTree: directory.path)` → `nil`.
    @Test(.timeLimit(.minutes(1))) func aHeldFolderThatLostItsPathWithholdsTheRoute() async throws {
        let f = try K1RunFixture()
        defer { f.cleanup() }
        let path = f.outside + "/held"
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        let held = try HostGitHeldDirectory.open(walking: path)
        try FileManager.default.moveItem(atPath: path, toPath: path + ".moved")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        let refusal = await f.refusal {
            _ = try await f.runner.run(["status"], inHeld: held, workTree: .heldFolder)
        }
        expectRouteKey(refusal, .pointerMismatch, "held folder")
        expectRouteText(refusal, "held folder")
    }

    /// Pin of the other side of the switch: the same refusal for a work tree INSIDE the root keeps the agent's route (no
    /// key: `routeKey(forWorkTree:)` is nil there), so a refusal that is routed through the key never loses the sandboxed
    /// text for a project's own folders.
    @Test(.timeLimit(.minutes(1))) func aRefusalInsideTheRootsKeepsTheAgentRoute() async throws {
        let f = try K1RunFixture()
        defer { f.cleanup() }
        let inside = f.agent + "/moved"
        let plainFolder = f.scratch + "/plain"
        for folder in [inside, plainFolder] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        // A `.git` file that names a plain folder (no pointer files in it): `pointerMismatch` inside a root too.
        try "gitdir: \(plainFolder)\n".write(toFile: inside + "/.git", atomically: true, encoding: .utf8)
        let refusal = await f.refusal { _ = try await f.runner.run(["status"], in: inside) }
        #expect(refusal == .location(.pointerMismatch, repositoryHash: nil), "a folder inside the root carries no key")
        if let refusal {
            #expect(refusal.description.contains("`git worktree repair`"))
            #expect(!refusal.description.contains(HostGitRefusal.outsideAgentFoldersRouteText))
        }
    }
}

// MARK: - Fixture

private struct K1Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// A flag a `@Sendable` closure sets and the test reads.
private final class K1Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}

/// A throwaway agent root `<scratch>/agent` (the only agent-writable folder of the trust snapshot), a folder `outside` that
/// lies outside it, a data root, and a stand-in `git` that answers `git version` and then runs the real git. Below
/// `<tmp>/nucleic-tests-6k1-<8 hex>`. Immutable, so a test can hand it to a task.
private final class K1RunFixture: Sendable {
    let scratch: String
    let agent: String
    let outside: String
    let dataRoot: URL
    let bin: String
    let realGit: String

    var runner: NucleicCore.GitRunner { NucleicCore.GitRunner(executable: bin + "/git") }

    init() throws {
        TestProcessGuards.install()
        let tag = String(UUID().uuidString.lowercased().filter { $0 != "-" }.prefix(8))
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6k1-\(tag)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = K1RunFixture.realPath(base)
        agent = scratch + "/agent"
        outside = scratch + "/outside"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        for folder in [agent, outside, dataRoot.path, bin] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = K1RunFixture.findRealGit() else {
            try? FileManager.default.removeItem(atPath: scratch)
            throw NucleicCore.GitError.spawnFailed("git: not found on PATH (the stand-in needs a real git)")
        }
        realGit = found
        let script = """
            #!/bin/sh
            if [ "$#" -eq 1 ] && [ "$1" = "version" ]; then echo "git version 2.56.1"; exit 0; fi
            exec '\(realGit)' "$@"

            """
        try script.write(toFile: bin + "/git", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/git")
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    /// The trust snapshot: no repository recorded, the agent folder the one agent-writable root.
    func trust() -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    /// Runs `body` under this fixture's data root and trust snapshot; the `HostGitRefusal` it throws, nil when it throws
    /// none (an issue is recorded for any other error, or when nothing is thrown).
    func refusal(_ body: () async throws -> Void) async -> HostGitRefusal? {
        do {
            try await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
                try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
                    try await HostGitTrust.$override.withValue(trust()) {
                        try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                            try await body()
                        }
                    }
                }
            }
            Issue.record("expected a refusal, the call returned")
            return nil
        } catch let refusal as HostGitRefusal {
            return refusal
        } catch {
            Issue.record("expected a HostGitRefusal, got another error")
            return nil
        }
    }

    /// A work tree `<outside>/moved` whose `.git` file names the admin folder of a worktree of ANOTHER repository
    /// (`<outside>/other`, with its worktree `<outside>/ow`); that admin folder's `gitdir` names `<outside>/ow/.git`, not
    /// this folder, so the location rule refuses it as `pointerMismatch`.
    func movedWorkTree() throws -> String {
        let other = outside + "/other"
        try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
        try plain(["init", "-q", "-b", "main"], in: other)
        try plain(["config", "user.name", "Runner Test"], in: other)
        try plain(["config", "user.email", "runner@test.invalid"], in: other)
        try plain(["config", "commit.gpgsign", "false"], in: other)
        try plain(["commit", "-q", "--allow-empty", "-m", "initial"], in: other)
        try plain(["worktree", "add", "-q", outside + "/ow", "-b", "ow"], in: other)
        let moved = outside + "/moved"
        try FileManager.default.createDirectory(atPath: moved, withIntermediateDirectories: true)
        try "gitdir: \(other)/.git/worktrees/ow\n".write(toFile: moved + "/.git", atomically: true, encoding: .utf8)
        return moved
    }

    /// A repository with one commit outside the agent root (plain git): a clone source.
    func sourceRepository() throws -> String {
        let source = scratch + "/source repo"
        try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: true)
        try plain(["init", "-q", "-b", "main"], in: source)
        try "# source\n".write(toFile: source + "/README.md", atomically: true, encoding: .utf8)
        try plain(["add", "README.md"], in: source)
        try plain(
            ["-c", "user.name=s", "-c", "user.email=s@test.invalid", "-c", "commit.gpgsign=false", "commit", "-q",
             "-m", "one"], in: source)
        return source
    }

    /// Plain git (never the runner), its trimmed standard output; throws on a non-zero exit. Bounded: 60 s, then killed.
    @discardableResult
    func plain(_ args: [String], in cwd: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: realGit)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = [
            "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let box = K1RunProcessBox(process)
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) { box.terminateIfRunning() }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw K1Failure("git \(args.first ?? "") exited \(process.terminationStatus)")
        }
        return String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func findRealGit() -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let entries = path.split(separator: ":").map(String.init) + ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        for entry in entries where entry.hasPrefix("/") {
            let candidate = entry + "/git"
            if FileManager.default.isExecutableFile(atPath: candidate) { return realPath(candidate) }
        }
        return nil
    }
}

/// The child, for the watchdog's queue block.
private final class K1RunProcessBox: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) { self.process = process }

    func terminateIfRunning() {
        if process.isRunning { process.terminate() }
    }
}
#endif
