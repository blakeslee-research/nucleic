import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// H3 landing 1b, the origin pin (plan section 4, proof rows R1 to R6): what an agent writes into the repository's own git
// settings cannot redirect the app's pinned push or fetch, and a call site that names a remote, sets an upstream or passes a
// `remote.*` entry is refused before git starts. Each of R1, R2, R3 and R6 first runs a PLAIN-GIT CONTROL (git by absolute
// path through `/usr/bin/env`, no system file, an empty global file, `GIT_ALLOW_PROTOCOL=file`) in the same fixture that must
// show the redirect; a control that does not bite makes the test fail with "control did not redirect: the fact is not as
// measured" and never passes silently. Real git runs only in throwaway repositories: `GitTestRepo(controlled: true)` for the
// project (under the redirected control base, removed at the end) and bare repositories beside it for the remotes. No test
// reaches the network: every address is a `file://` path of the fixture.

#if DEBUG && !os(Windows)

/// The fixture the pin's integration suites share: a project repository under the redirected control base (not exempt), a
/// bare `good.git` and a bare `evil.git` beside it, and plain git for what an agent or a user does outside the app.
struct PinFixture {
    let repo: GitTestRepo
    let good: String
    let evil: String
    let projectID = ProjectID.generate()

    var goodURL: String { "file://" + good }
    var evilURL: String { "file://" + evil }

    static func make() async throws -> PinFixture {
        let repo = try await GitTestRepo(controlled: true)
        let good = repo.container + "/good.git"
        let evil = repo.container + "/evil.git"
        for bare in [good, evil] {
            try FileManager.default.createDirectory(atPath: bare, withIntermediateDirectories: true)
            _ = try PinPlain.run(["init", "-q", "--bare", "-b", "main"], in: bare)
        }
        return PinFixture(repo: repo, good: good, evil: evil)
    }

    /// A pin of this project for `url` (the good repository by default).
    func pin(_ url: String? = nil, name: String = "origin") -> HostGitOriginPin {
        HostGitOriginPin(
            projectID: projectID, name: name, fetchURL: url ?? goodURL, source: .confirmed,
            confirmedOnDeviceID: "pin-tests")
    }

    /// Registers `pin` as the project's, as `AppStore` does after a save: by project, by canonical root and by the common
    /// git directory as the resolver spells it.
    func register(_ pin: HostGitOriginPin) throws {
        guard case .success(let location) = HostGitLocationResolver.checkWorkTree(repo.root, trust: HostGitTrust.current)
        else { throw PinPlainError(description: "the fixture's location was refused") }
        HostGitOriginPinRegistry.shared.set(
            pin, canonicalRoot: GitWorktreeManager.canonical(repo.root), commonDirectory: location.commonDirectory)
    }

    func unregister() { HostGitOriginPinRegistry.shared.remove(projectID: projectID) }

    /// What an agent does: writes the repository's own settings (plain git, outside the app).
    func agentSets(_ key: String, _ value: String, add: Bool = false) throws {
        _ = try PinPlain.run(["config"] + (add ? ["--add"] : []) + [key, value], in: repo.root)
    }

    /// The ref names of a bare repository.
    func refs(of bare: String) throws -> [String] {
        try PinPlain.run(["for-each-ref", "--format=%(refname)"], in: bare).stdout
            .split(separator: "\n").map(String.init)
    }

    /// The commit a ref names in `directory`'s repository, or nil.
    func resolve(_ ref: String, in directory: String? = nil) throws -> String? {
        let out = try PinPlain.run(["rev-parse", "--verify", "--quiet", ref], in: directory ?? repo.root, allowFailure: true)
        return out.status == 0 ? out.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    /// A new commit on the checked-out branch, by plain git.
    @discardableResult
    func commit(_ message: String) throws -> String {
        try repo.write("file-\(UUID().uuidString.prefix(6)).txt", message)
        _ = try PinPlain.run(["add", "-A"], in: repo.root)
        _ = try PinPlain.run(["commit", "-q", "-m", message], in: repo.root)
        return try PinPlain.run(["rev-parse", "HEAD"], in: repo.root).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct PinPlainError: Error, CustomStringConvertible { let description: String }

/// Plain git (`/usr/bin/env git`): no system file, an empty global file, no hooks, the file transport allowed, prompts off;
/// bounded at 60 s. Stands for the user's or the agent's own git, and for the controls.
enum PinPlain {
    struct Output { let status: Int32; let stdout: String }

    @discardableResult
    static func run(
        _ arguments: [String], in directory: String, extraEnvironment: [String: String] = [:], allowFailure: Bool = false
    ) throws -> Output {
        let outPath = NSTemporaryDirectory() + "/nucleic-tests-pin-out-" + UUID().uuidString
        guard FileManager.default.createFile(atPath: outPath, contents: nil) else {
            throw PinPlainError(description: "could not make the output file")
        }
        defer { try? FileManager.default.removeItem(atPath: outPath) }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "git", "-c", "user.name=Nucleic Test", "-c", "user.email=test@nucleic.invalid", "-c", "commit.gpgsign=false",
            "-c", "core.hooksPath=/dev/null", "-c", "init.defaultBranch=main",
        ] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_ALLOW_PROTOCOL"] = "file"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment.merge(extraEnvironment) { _, new in new }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { try? handle.close(); throw error }
        let deadline = Date().addingTimeInterval(60)
        while process.isRunning {
            if Date() > deadline {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
                try? handle.close()
                throw PinPlainError(description: "git \(arguments.first ?? "") did not finish within 60 s")
            }
            usleep(5_000)
        }
        try? handle.close()
        let status = process.terminationStatus
        let text = String(decoding: FileManager.default.contents(atPath: outPath) ?? Data(), as: UTF8.self)
        if status != 0, !allowFailure { throw PinPlainError(description: "git \(arguments.first ?? "") exited \(status)") }
        return Output(status: status, stdout: text)
    }
}

/// The argument of the `verbRefusedInProfile` refusal a runner call throws; nil when the call did not throw one (a result
/// or another error).
func pinRefusedArgument<T>(_ operation: () async throws -> T) async -> String? {
    do {
        _ = try await operation()
        return nil
    } catch let refusal as HostGitRefusal {
        if case .verbRefusedInProfile(let argument) = refusal { return argument }
        return nil
    } catch {
        return nil
    }
}

/// A thread-safe list of what the runner spawned (the DEBUG seam `spawnedArguments`).
final class PinSpawned: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [[String]] = []
    func add(_ arguments: [String]) { lock.withLock { calls.append(arguments) } }
    var all: [[String]] { lock.withLock { calls } }
    /// The spawns that ran `verb` (the verb is the first argument after the rule's leading `-c` pairs).
    func spawns(verb: String) -> [[String]] {
        all.filter { arguments in
            var index = 0
            while index + 1 < arguments.count, arguments[index] == "-c" { index += 2 }
            return index < arguments.count && arguments[index] == verb
        }
    }
}

@Suite("Origin pin: nothing the repository says redirects a pinned call", .serialized, .hostGitTestTrust, .localGitTransport)
struct OriginPinRedirectTests {
    init() {
        TestProcessGuards.install()
    }

    /// R1. A `[remote "<pinned URL>"]` section with another `url` in the repository's own config does not move the app's
    /// push: git looks a URL argument up as a remote NAME (fact F10), so in plain git the push lands in `evil.git`; under the
    /// app's profile the section is not carried and it lands in `good.git`. Fails with `isRoutingKeyFromRepository`
    /// returning false (HostGitReadRepository.swift): the ref is in `evil.git`.
    @Test(.timeLimit(.minutes(2))) func aURLSectionForThePinnedAddressDoesNotRedirectThePush() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        try f.agentSets("remote.\(f.goodURL).url", f.evilURL)
        // The control: plain git, same fixture.
        _ = try PinPlain.run(["push", f.goodURL, "HEAD:refs/heads/control"], in: f.repo.root, allowFailure: true)
        let controlRedirected = try f.refs(of: f.evil).contains("refs/heads/control")
            && !f.refs(of: f.good).contains("refs/heads/control")
        #expect(controlRedirected, "control did not redirect: the fact is not as measured")
        // The app.
        let result = try await f.repo.git.run(
            HostGitOriginPinArguments.push(f.pin(), source: "HEAD", branch: "chat"), in: f.repo.root)
        #expect(result.ok, "the pinned push failed (status \(result.status))")
        #expect(try f.refs(of: f.good).contains("refs/heads/chat"))
        #expect(try !f.refs(of: f.evil).contains("refs/heads/chat"), "the push went where the repository said")
    }

    /// R2. The same with `pushurl`. Fails with `isRoutingKeyFromRepository` returning false AND `"remote.*.pushurl"` removed
    /// from `HostGitProfileKeys.userFilesOnly` (two edits: `pushurl` is also a user-files-only key since H3-D132).
    @Test(.timeLimit(.minutes(2))) func aPushURLSectionForThePinnedAddressDoesNotRedirectThePush() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        try f.agentSets("remote.\(f.goodURL).pushurl", f.evilURL)
        _ = try PinPlain.run(["push", f.goodURL, "HEAD:refs/heads/control"], in: f.repo.root, allowFailure: true)
        let controlRedirected = try f.refs(of: f.evil).contains("refs/heads/control")
            && !f.refs(of: f.good).contains("refs/heads/control")
        #expect(controlRedirected, "control did not redirect: the fact is not as measured")
        let result = try await f.repo.git.run(
            HostGitOriginPinArguments.push(f.pin(), source: "HEAD", branch: "chat"), in: f.repo.root)
        #expect(result.ok, "the pinned push failed (status \(result.status))")
        #expect(try f.refs(of: f.good).contains("refs/heads/chat"))
        #expect(try !f.refs(of: f.evil).contains("refs/heads/chat"), "the push went where the repository said")
    }

    /// R6. A `fetch` refspec in a `[remote "<pinned URL>"]` section makes git's opportunistic update move a LOCAL branch
    /// when the app fetches that address with an explicit refspec (plain git: the control); under the profile the section
    /// is not carried and the local branch stays where it was, while the app's own tracking ref is written. Fails with
    /// `isRoutingKeyFromRepository` returning false: `refs/heads/other` moves.
    @Test(.timeLimit(.minutes(2))) func aFetchRefspecSectionForThePinnedAddressDoesNotMoveLocalBranches() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        let first = try #require(try f.resolve("HEAD"))
        _ = try PinPlain.run(["branch", "other"], in: f.repo.root)
        let second = try f.commit("second")
        _ = try PinPlain.run(["push", f.goodURL, "main:refs/heads/other"], in: f.repo.root)
        try f.agentSets("remote.\(f.goodURL).fetch", "+refs/heads/*:refs/heads/*")
        // The control.
        _ = try PinPlain.run(["fetch", f.goodURL, "+refs/heads/other:refs/remotes/origin/other"], in: f.repo.root, allowFailure: true)
        let controlMoved = try f.resolve("refs/heads/other") == second
        #expect(controlMoved, "control did not redirect: the fact is not as measured")
        _ = try PinPlain.run(["update-ref", "refs/heads/other", first], in: f.repo.root)
        _ = try PinPlain.run(["update-ref", "-d", "refs/remotes/origin/other"], in: f.repo.root, allowFailure: true)
        // The app.
        let result = try await f.repo.git.run(
            HostGitOriginPinArguments.fetchBranch(f.pin(), branch: "other"), in: f.repo.root)
        #expect(result.ok, "the pinned fetch failed (status \(result.status))")
        #expect(try f.resolve("refs/remotes/origin/other") == second, "the app's tracking ref is missing")
        #expect(try f.resolve("refs/heads/other") == first, "a local branch was moved by the repository's refspec")
    }

    /// R3. A caller's `remote.*` config entry is refused before git starts: a leading `-c remote.<url>.pushurl=<evil>`, a
    /// `GIT_CONFIG_COUNT` entry `remote.<url>.url` and `remote.pushDefault`. The plain-git control shows that the `-c` form
    /// does redirect. Fails with the `("remote", "-c remote")` pair deleted from `refusedConfigKey` (HostGitHardening.swift):
    /// the push runs and lands in `evil.git`.
    @Test(.timeLimit(.minutes(2))) func aCallersRemoteEntryIsRefusedBeforeGitStarts() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        // The control (the `-c` form of fact F10).
        _ = try PinPlain.run(
            ["-c", "remote.\(f.goodURL).pushurl=\(f.evilURL)", "push", f.goodURL, "HEAD:refs/heads/control"],
            in: f.repo.root, allowFailure: true)
        let controlRedirected = try f.refs(of: f.evil).contains("refs/heads/control")
        #expect(controlRedirected, "control did not redirect: the fact is not as measured")

        let pushArguments = HostGitOriginPinArguments.push(f.pin(), source: "HEAD", branch: "chat")
        let spawned = PinSpawned()
        let record: @Sendable ([String]) -> Void = { spawned.add($0) }
        let leading = await NucleicCore.GitRunner.HostGitTestHooks.$spawnedArguments.withValue(record) {
            await pinRefusedArgument {
                try await f.repo.git.run(["-c", "remote.\(f.goodURL).pushurl=\(f.evilURL)"] + pushArguments, in: f.repo.root)
            }
        }
        #expect(leading == "-c remote")
        let counted = await NucleicCore.GitRunner.HostGitTestHooks.$spawnedArguments.withValue(record) {
            await pinRefusedArgument {
                try await f.repo.git.run(
                    pushArguments, in: f.repo.root,
                    env: ["GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "remote.\(f.goodURL).url", "GIT_CONFIG_VALUE_0": f.evilURL])
            }
        }
        #expect(counted == "-c remote")
        let pushDefault = await NucleicCore.GitRunner.HostGitTestHooks.$spawnedArguments.withValue(record) {
            await pinRefusedArgument {
                try await f.repo.git.run(["-c", "remote.pushDefault=origin"] + pushArguments, in: f.repo.root)
            }
        }
        #expect(pushDefault == "-c remote")
        #expect(spawned.spawns(verb: "push").isEmpty, "git was started for a refused call")
        #expect(try !f.refs(of: f.good).contains("refs/heads/chat") && !f.refs(of: f.evil).contains("refs/heads/chat"))
    }

    /// R4. A push of a project that is not exempt never sets an upstream: `-u`, `--set-upstream`, a prefix git accepts as
    /// it and a short cluster holding `u` are refused before git starts, and a pinned push writes no `branch.*` key into the
    /// repository. Fails with the `--set-upstream` branch of `originRefusal` deleted (HostGitHardening.swift).
    @Test(.timeLimit(.minutes(2))) func aSandboxedPushNeverSetsAnUpstream() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        let spawned = PinSpawned()
        let record: @Sendable ([String]) -> Void = { spawned.add($0) }
        for flag in ["-u", "--set-upstream", "--set-up", "-fu"] {
            let refused = await NucleicCore.GitRunner.HostGitTestHooks.$spawnedArguments.withValue(record) {
                await pinRefusedArgument {
                    try await f.repo.git.run(
                        ["push", flag, "--end-of-options", f.goodURL, "HEAD:refs/heads/chat"], in: f.repo.root)
                }
            }
            #expect(refused == "--set-upstream", "\(flag) was not refused")
        }
        #expect(spawned.spawns(verb: "push").isEmpty, "git was started for a refused call")
        let result = try await f.repo.git.run(
            HostGitOriginPinArguments.push(f.pin(), source: "HEAD", branch: "chat"), in: f.repo.root)
        #expect(result.ok)
        let keys = try PinPlain.run(["config", "--get-regexp", "^branch\\."], in: f.repo.root, allowFailure: true).stdout
        #expect(keys.isEmpty, "a branch key was written into the repository")
    }

    /// R5. A network call of a project that is not exempt that names a remote (`push origin`, `fetch origin`,
    /// `ls-remote origin`), names none (`fetch`) or runs `remote update` is refused before git starts; a fetch from a bundle
    /// outside every root still runs. Fails with the `isURLShaped` test replaced by `true` in `originRefusal`
    /// (HostGitHardening.swift).
    @Test(.timeLimit(.minutes(2))) func aSandboxedNetworkCallNamingARemoteIsRefused() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        let spawned = PinSpawned()
        let record: @Sendable ([String]) -> Void = { spawned.add($0) }
        let calls: [[String]] = [
            ["push", "--end-of-options", "origin", "HEAD:refs/heads/chat"],
            ["fetch", "--end-of-options", "origin", "+refs/heads/*:refs/remotes/origin/*"],
            ["ls-remote", "--heads", "--end-of-options", "origin", "refs/heads/main"],
            ["fetch", "--prune", "origin"],
            ["fetch"],
            ["push", "origin", "HEAD:refs/heads/chat"],
            ["remote", "update"],
        ]
        for call in calls {
            let refused = await NucleicCore.GitRunner.HostGitTestHooks.$spawnedArguments.withValue(record) {
                await pinRefusedArgument { try await f.repo.git.run(call, in: f.repo.root) }
            }
            let expected = call.first == "remote" ? "remote update" : "remote name"
            #expect(refused == expected, "\(call.first ?? "") with a remote name was not refused")
        }
        for verb in ["push", "fetch", "ls-remote"] {
            #expect(spawned.spawns(verb: verb).isEmpty, "git was started for a refused \(verb)")
        }
        #expect(spawned.spawns(verb: "remote").isEmpty, "git was started for a refused remote update")

        // A bundle outside every agent-writable root is not a network call.
        let outside = NSTemporaryDirectory() + "/nucleic-tests-pin-bundle-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: outside) }
        let bundle = outside + "/b.bundle"
        _ = try PinPlain.run(["bundle", "create", bundle, "main"], in: f.repo.root)
        let fetched = try await f.repo.git.run(
            ["fetch", "--end-of-options", bundle, "refs/heads/main:refs/heads/from-bundle"], in: f.repo.root)
        #expect(fetched.ok, "a bundle fetch was refused or failed (status \(fetched.status))")
        #expect(try f.resolve("refs/heads/from-bundle") != nil)
    }
}

#endif

#if DEBUG && !os(Windows)

/// Setup for tests of other suites that push or fetch in a project whose repository is governed by the pin: registers a
/// pin of `address` for the repository whose work tree is `root`, as `AppStore` does after a save, and returns the
/// project id the caller removes with `HostGitOriginPinRegistry.shared.remove(projectID:)`.
func pinRegisterForExistingRepository(root: String, address: String, name: String = "origin") throws -> ProjectID {
    guard case .success(let location) = HostGitLocationResolver.checkWorkTree(root, trust: HostGitTrust.current) else {
        throw PinPlainError(description: "the repository's location was refused")
    }
    let id = ProjectID.generate()
    let pin = HostGitOriginPin(
        projectID: id, name: name, fetchURL: address, source: .confirmed, confirmedOnDeviceID: "pin-tests")
    HostGitOriginPinRegistry.shared.set(
        pin, canonicalRoot: GitWorktreeManager.canonical(root), commonDirectory: location.commonDirectory)
    return id
}

#endif

#if DEBUG && !os(Windows)

/// Landing 1b, class T of the existing suites: runs a test (or every test of a suite) where the origin pin governs nothing
/// (`HostGitOriginPinRules.testIgnoresThePin`), for tests whose subject is other machinery (the journal and replay, the LFS
/// step, a notice, the checked index, the hardening pins) and that name a remote the way they always did. Everything else of
/// the test, its trust and its roots included, is as it was; the inside-root behaviour of the same calls is the OriginPin
/// suites'.
struct OriginPinIgnoredTrait: TestTrait, SuiteTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test, testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        try await HostGitOriginPinRules.$testIgnoresThePin.withValue(true) {
            try await function()
        }
    }
}

extension Trait where Self == OriginPinIgnoredTrait {
    static var pinIgnored: Self { Self() }
}

#endif
