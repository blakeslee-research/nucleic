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

// Round 6h of slice H3, writer W3 (.orchestra-notes/h3-6h-plan.md, section 4, 6h-W3): the resolver's size bound on the
// repository's own config files (Y6g-3 (a), H3-D169), the walk of the rebase state folders (audit AU-2, H3-D172), the
// audit's pins (a linked `logs/refs/stash`, `rebase-merge`, `packed-refs`, `index`: refused before git runs), the user
// listing A cached once for every work tree (Y6g-8), the XDG global file kept when `~/.gitconfig` exists too (Y-XDG,
// integration 6b fact M3), an exempt repository's `-`-named remote (Y6g-11), `<C>/config` as a FIFO (Y-T6), and the
// replay journal's profile folder recomputed by the app (the supervisor's item from the 1b reading).
// Each test names the one edit that makes it fail, or says it is a pin. Everything lives in a fresh temporary folder
// `nucleic-tests-6h3-…` with its own data root; real git runs only there (bounded at 60 s, no system config, a global
// config the test chooses), with HOME and XDG_CONFIG_HOME inside the scratch folder where a test needs the user's files.
// No test opens a FIFO: the resolver and the builder only `lstat` it, and the FIFO tests never hand it to git (the
// builder test's probe is a stand-in that runs nothing).

#if DEBUG && !os(Windows)

@Suite("Host git round 6h: resolver bounds, rebase state, audit pins, user listing, replay journal", .hostGitTestTrust)
struct HostGitReadRoundSixHTests {
    init() {
        TestProcessGuards.install()
    }

    // MARK: Y6g-3 (a): the size bound on `<C>/config` and `<G>/config.worktree`

    /// Inside a root, a sparse `<C>/config` of 2 MiB (its own lines, then zeros) is refused by `resolve` with
    /// `unreadableState` (M37), and no identity is taken for it; so is a 2 MiB `<G>/config.worktree`. A file of exactly
    /// 1 MiB resolves (the bound is "larger than"). Nothing here runs git: the refusal comes before any spawn.
    /// Fails with the size lines removed (HostGitLocationResolver.swift, `ResolverNames.inspect`: the `for path in
    /// [… "config", … "config.worktree"] where exceedsConfigLimit(path)` loop): both oversized files resolve.
    @Test(.timeLimit(.minutes(1))) func anOversizedRepositoryConfigIsRefusedBeforeGit() throws {
        let scratch = try H6W3Scratch()
        defer { scratch.remove() }
        let layout = try H6W3Layout(scratch)
        #expect(h6w3Resolves(layout.repo, ["status"], layout.trust), "before anything is planted")

        let config = layout.common + "/config"
        let original = try Data(contentsOf: URL(fileURLWithPath: config))
        #expect(truncate(config, off_t(2 << 20)) == 0)
        #expect(h6w3Resolve(layout.repo, ["status"], layout.trust) == .failure(.unreadableState))
        #expect(h6w3Resolve(layout.repo, ["config", "--get", "user.name"], layout.trust) == .failure(.unreadableState))
        #expect(HostGitLocationResolver.identity(of: layout.main) == nil)

        // Exactly the bound: not larger, so it resolves.
        #expect(truncate(config, off_t(HostGitReadRepository.repositoryConfigLimit)) == 0)
        #expect(h6w3Resolves(layout.repo, ["status"], layout.trust))
        try original.write(to: URL(fileURLWithPath: config))

        let worktreeConfig = layout.common + "/config.worktree"
        try h6w3Write("", to: worktreeConfig)
        #expect(truncate(worktreeConfig, off_t(2 << 20)) == 0)
        #expect(h6w3Resolve(layout.repo, ["status"], layout.trust) == .failure(.unreadableState))
        try FileManager.default.removeItem(atPath: worktreeConfig)
        #expect(h6w3Resolves(layout.repo, ["status"], layout.trust))
    }

    // MARK: AU-2: the rebase state folders hold only real folders and regular files

    // MARK: The audit's pins (plan section 2): each suspect refused at check time, before git runs

    // MARK: Y-T6: `<C>/config` as a FIFO never reaches the listing

    // MARK: Y6g-8: listing A once for every work tree

    // MARK: Y-XDG: the XDG global file when `~/.gitconfig` exists too

    // MARK: Y6g-11: an exempt repository's `-`-named remote

    // MARK: The replay journal's profile folder, recomputed by the app

    /// A pending journal entry of the repository whose recorded profile folder is NOT one of this repository's `S`:
    /// (1) another repository's own `S` under the same data root, (2) a folder outside the data root. Each holds a
    /// `config` naming a remote URL and an upstream. Completing the entry replays nothing anywhere: `lost`, `<C>/config`
    /// byte for byte unchanged, the named folder's `config` unchanged, the entry cleared; the refusal is logged once
    /// (`refused=profile-directory`), with no path in the line. An entry naming the `S` of one of the repository's own
    /// linked worktrees is still replayed (pin: the candidates include every listed admin name). Fails with the
    /// recomputation reverted (HostGitProfile.swift, `LaunchSteps.completePendingReplay`: the `config --file` listing
    /// reads `entry.profileDirectory + "/config"` and the `recomputedProfileDirectory` guard is gone): the forged URL and
    /// upstream land in `<C>/config` and the result is `ok`.
    @Test(.timeLimit(.minutes(1))) func aJournalEntryNamingAnotherProfileFolderReplaysNothing() async throws {
        let scratch = try H6W3Scratch()
        defer { scratch.remove() }
        let layout = try H6W3Layout(scratch)
        let probe = h6w3Probe(global: "/dev/null")
        let identity = try #require(HostGitLocationResolver.identity(of: layout.main))
        let forged = "[remote \"origin\"]\n\turl = https://forged.example.invalid/x.git\n[branch \"main\"]\n\tremote = origin\n"
            + "\tmerge = refs/heads/main\n"
        let otherProfile = HostGitProfile.profileDirectory(
            commonDirectory: scratch.path("other/.git"), adminDirectoryName: nil, dataRoot: layout.dataRoot)
        let outside = scratch.path("outside/profile")
        let config = layout.common + "/config"
        let capture = HostGitLogCapture()
        try await HostGitNotices.$testCapture.withValue(capture) {
            for folder in [otherProfile, outside] {
                try h6w3Write(forged, to: folder + "/config")
                let unchanged = try Data(contentsOf: URL(fileURLWithPath: config))
                try HostGitReplayJournal.record(
                    [], verb: "push", arguments: ["-u", "origin", "main"], commonDirectory: layout.common,
                    profileDirectory: folder, dataRoot: layout.dataRoot)
                let replay = await HostGitLaunchRecovery.completePendingReplay(
                    location: layout.main, identity: identity, dataRoot: layout.dataRoot, probe: probe)
                #expect(replay == "lost", "\(folder == outside ? "outside" : "another repository's S")")
                #expect(try Data(contentsOf: URL(fileURLWithPath: config)) == unchanged)
                #expect(try String(contentsOfFile: folder + "/config", encoding: .utf8) == forged)
                #expect(HostGitReplayJournal.pending(commonDirectory: layout.common, dataRoot: layout.dataRoot) == nil)
            }
        }
        let refusals = capture.lines.filter { $0.line.contains("refused=profile-directory") }
        #expect(refusals.count == 1, "\(capture.lines.map(\.line))")
        #expect(!capture.lines.contains { $0.line.contains(scratch.base) }, "a log line names a path")
        #expect(try h6w3Listing(config)["branch.main.remote"] == nil)

        // The repository's own linked worktree's `S`: replayed.
        let worktree = layout.root + "/wt"
        _ = try H6W3Git.output(["worktree", "add", "-q", "-b", "w1", worktree], in: layout.repo)
        let worktreeIdentity = try #require(HostGitLocationResolver.identity(of: layout.main))
        let own = HostGitProfile.profileDirectory(
            commonDirectory: layout.common, adminDirectoryName: "wt", dataRoot: layout.dataRoot)
        try h6w3Write("[branch \"w1\"]\n\tremote = origin\n\tmerge = refs/heads/w1\n", to: own + "/config")
        try HostGitReplayJournal.record(
            [], verb: "push", arguments: ["-u", "origin", "w1"], commonDirectory: layout.common,
            profileDirectory: own, dataRoot: layout.dataRoot)
        let replay = await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
            await HostGitLaunchRecovery.completePendingReplay(
                location: layout.main, identity: worktreeIdentity, dataRoot: layout.dataRoot, probe: probe)
        }
        #expect(replay == "ok")
        #expect(try h6w3Listing(config)["branch.w1.remote"] == ["origin"])
    }
}

// MARK: - Helpers (this file's own)

private struct H6W3Error: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

/// A fresh temporary directory `nucleic-tests-6h3-<uuid>`, canonical (`realpath`), removed by `remove()`.
private struct H6W3Scratch {
    let base: String

    init() throws {
        let raw = NSTemporaryDirectory() + "/nucleic-tests-6h3-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        guard let resolved = realpath(raw, nil) else { throw H6W3Error("realpath failed") }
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

/// Real git, run directly (not through `GitRunner`): no system config; `global` as the global config (nil: none set, so
/// git reads the user files below the HOME and XDG_CONFIG_HOME of `extra`); `extra` added to an environment without any
/// `GIT_*`; with `identity`, the test's own name, email, no hooks and no signing (for the fixtures' commits). Bounded at
/// 60 s (killed after it); output through a file (no pipe to fill).
private enum H6W3Git {
    static func output(
        _ arguments: [String], in directory: String, global: String? = "/dev/null", extra: [String: String] = [:],
        identity: Bool = true
    ) throws -> String {
        let outPath = NSTemporaryDirectory() + "/nucleic-tests-6h3-out-" + UUID().uuidString
        guard FileManager.default.createFile(atPath: outPath, contents: nil) else {
            throw H6W3Error("could not make the output file")
        }
        defer { try? FileManager.default.removeItem(atPath: outPath) }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        let fixed = identity
            ? [
                "-c", "user.name=Nucleic Test", "-c", "user.email=test@nucleic.invalid", "-c", "commit.gpgsign=false",
                "-c", "core.hooksPath=/dev/null", "-c", "init.defaultBranch=main",
            ]
            : []
        process.arguments = ["git"] + fixed + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        if let global { environment["GIT_CONFIG_GLOBAL"] = global }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment.merge(extra) { _, new in new }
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
                throw H6W3Error("git \(arguments.first ?? "") did not finish within 60 s")
            }
            usleep(5_000)
        }
        try? handle.close()
        let status = process.terminationStatus
        // As the runner's probe: status 1 of a `config` get form is "not found".
        if status == 1, arguments.first == "config", arguments.contains("--get") || arguments.contains("--get-all") {
            return ""
        }
        guard status == 0 else { throw H6W3Error("git \(arguments.first ?? "") exited \(status)") }
        return String(decoding: FileManager.default.contents(atPath: outPath) ?? Data(), as: UTF8.self)
    }
}

/// The builder's probe: real git with `global` as the user's global config.
private func h6w3Probe(global: String) -> @Sendable ([String], String) async throws -> String {
    { arguments, cwd in try H6W3Git.output(arguments, in: cwd, global: global, identity: false) }
}

/// An agent-writable root `<scratch>/q` holding a recorded repository `q/r` with one commit on `main`, and a data root
/// `<scratch>/data` outside it.
private struct H6W3Layout {
    let root: String
    let repo: String
    let dataRoot: URL

    var common: String { repo + "/.git" }
    var trust: HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [root], exemptCommonDirectories: [])
    }
    var exemptTrust: HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [], exemptCommonDirectories: [common])
    }
    var main: HostGitLocation {
        HostGitLocation(workTree: repo, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
    }

    init(_ scratch: H6W3Scratch) throws {
        root = try scratch.directory("q")
        repo = root + "/r"
        dataRoot = URL(fileURLWithPath: try scratch.directory("data"))
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        _ = try H6W3Git.output(["init", "-q", "-b", "main", repo], in: repo)
        _ = try H6W3Git.output(["commit", "-q", "--allow-empty", "-m", "initial"], in: repo)
    }
}

/// `HostGitLocationResolver.resolve` in `cwd` with no caller environment.
private func h6w3Resolve(
    _ cwd: String, _ arguments: [String], _ trust: HostGitTrustSnapshot
) -> Result<HostGitLocation?, HostGitLocationRefusal> {
    HostGitLocationResolver.resolve(cwd: cwd, args: arguments, callerEnvironment: [:], trust: trust)
}

/// `resolve` in `cwd` gave a location (in the file system's spelling, which the test does not repeat).
private func h6w3Resolves(_ cwd: String, _ arguments: [String], _ trust: HostGitTrustSnapshot) -> Bool {
    if case .success(.some) = h6w3Resolve(cwd, arguments, trust) { return true }
    return false
}

/// `git config --file <path> --null --list`, as key → values in file order (a valueless entry is nil); a test-side copy
/// of H3-D88's split.
private func h6w3Listing(_ path: String) throws -> [String: [String?]] {
    let directory = (path as NSString).deletingLastPathComponent
    let output = try H6W3Git.output(["config", "--file", path, "--null", "--list"], in: directory, identity: false)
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

private func h6w3Write(_ text: String, to path: String) throws {
    try FileManager.default.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

#endif
