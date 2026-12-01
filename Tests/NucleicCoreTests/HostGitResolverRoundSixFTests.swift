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

// Round 6f of slice H3, writer W3 (.orchestra-notes/h3-6f-plan.md, section 3, W3): the resolver's part of RB-13
// (`symbolic-ref`'s reading forms) and RB-1 (b) (an `update-ref`'s named ref). Each test names the one edit that makes it
// fail. Everything lives in a fresh temporary folder; real git runs only there (bounded, with no system or global
// configuration and no hooks); no test reads the developer's own configuration or data root. (Round 6g, RC-T1: the
// include look and its test are gone, H3-D133 revised.)

#if DEBUG && !os(Windows)

@Suite("Host git round 6f: symbolic-ref reads, update-ref operands", .hostGitTestTrust)
struct HostGitResolverRoundSixFTests {
    init() {
        TestProcessGuards.install()
    }

    // MARK: RB-13: `symbolic-ref`'s reading forms walk no ref

    /// A link below `refs` (`<C>/refs/remotes/origin`, which no check but the walk of every ref looks at): the reading
    /// forms of `symbolic-ref` (one operand, only `-q`/`--quiet`/`--short`/`--no-short`/`--recurse`/`--no-recurse`) resolve,
    /// and the identity for them is taken; every writing form (a second operand, `-d`, `--delete`, `-m`, an
    /// abbreviation) is still walked and refused. Fails with `symbolic-ref` back in `ResolverCall.updatesOtherRefs`'
    /// `always` (HostGitLocationResolver.swift): the reading forms are `.linkBelowRoot`.
    @Test func symbolicRefReadingFormsDoNotWalk() throws {
        let scratch = try F6Scratch()
        defer { scratch.remove() }
        let layout = try F6Layout(scratch)
        let elsewhere = try scratch.directory("elsewhere")
        try FileManager.default.createDirectory(atPath: layout.common + "/refs/remotes", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: layout.common + "/refs/remotes/origin", withDestinationPath: elsewhere)

        let reading: [[String]] = [
            ["symbolic-ref", "HEAD"], ["symbolic-ref", "-q", "HEAD"], ["symbolic-ref", "--quiet", "--short", "HEAD"],
            ["symbolic-ref", "--short", "HEAD"], ["symbolic-ref", "--no-short", "HEAD"], ["symbolic-ref", "--recurse", "HEAD"],
            ["symbolic-ref", "--no-recurse", "HEAD"], ["symbolic-ref", "-q", "--", "HEAD"],
        ]
        for args in reading {
            #expect(f6Resolve(layout.repo, layout.trust, args: args) == .success(layout.main), "\(args)")
            #expect(HostGitLocationResolver.identity(of: layout.main, forCall: args) != nil, "\(args): identity")
        }
        let writing: [[String]] = [
            ["symbolic-ref", "HEAD", "refs/heads/n"], ["symbolic-ref", "-d", "HEAD"], ["symbolic-ref", "--delete", "HEAD"],
            ["symbolic-ref", "-m", "r", "HEAD", "refs/heads/n"], ["symbolic-ref", "--sho", "HEAD"], ["symbolic-ref"],
            ["symbolic-ref", "-q", "HEAD", "refs/heads/n"],
        ]
        for args in writing {
            #expect(f6Resolve(layout.repo, layout.trust, args: args) == .failure(.linkBelowRoot), "\(args)")
            #expect(HostGitLocationResolver.identity(of: layout.main, forCall: args) == nil, "\(args): identity")
        }
    }

    // MARK: RB-1 (b): an `update-ref`'s named ref is checked like `HEAD`'s target

    /// Inside a root, the ref an `update-ref` names is checked as `HEAD`'s target is: a loose file holding
    /// `ref: refs/heads/victim` (git follows it without `--no-deref`; the walk of every ref sees only a regular file) is
    /// refused, before the call and (planted after the identity) as a change after it; a link at its reflog is refused;
    /// `ORIG_HEAD`, a malformed name, `--stdin` and an unknown option are refused; `HEAD`, the app's own forms
    /// (`--no-deref -m … --end-of-options refs/…`, `-d`, `-m<reason>`) resolve. Outside every root nothing changes.
    /// Fails with `alsoRefs` passed as `[]` in `resolve` and `identity(of:forCall:)` (HostGitLocationResolver.swift): the
    /// symbolic named ref resolves, and the one planted after the identity is no change.
    @Test func anUpdateRefOperandIsCheckedLikeHead() throws {
        let scratch = try F6Scratch()
        defer { scratch.remove() }
        let layout = try F6Layout(scratch)
        let sha = try layout.mainCommit()

        // A symbolic ref at the named ref.
        try f6Write("ref: refs/heads/victim\n", to: layout.common + "/refs/heads/alias")
        for args in [
            ["update-ref", "refs/heads/alias", sha], ["update-ref", "-m", "x", "refs/heads/alias", sha],
            ["update-ref", "--no-deref", "-m", "x", "--end-of-options", "refs/heads/alias", sha, ""],
        ] {
            #expect(f6Resolve(layout.repo, layout.trust, args: args) == .failure(.linkBelowRoot), "\(args)")
            #expect(HostGitLocationResolver.identity(of: layout.main, forCall: args) == nil, "\(args): identity")
        }
        try FileManager.default.removeItem(atPath: layout.common + "/refs/heads/alias")

        // Operands that are not a well-formed `refs/…` name, `--stdin`, an unknown option.
        for args in [
            ["update-ref", "ORIG_HEAD", sha], ["update-ref", "MERGE_AUTOSTASH", sha], ["update-ref", "refs/heads/a..b", sha],
            ["update-ref", "refs/", sha], ["update-ref", "--stdin"], ["update-ref", "--bogus", "refs/heads/x", sha],
            ["update-ref", "-", sha],
        ] {
            #expect(f6Resolve(layout.repo, layout.trust, args: args) == .failure(.linkBelowRoot), "\(args)")
        }

        // The honest forms.
        for args in [
            ["update-ref", "HEAD", sha], ["update-ref", "--no-deref", "-m", "nucleic", "HEAD", sha, ""],
            ["update-ref", "--no-deref", "-m", "nucleic recovery pin", "--end-of-options", "refs/nucleic/pin", sha, ""],
            ["update-ref", "--no-deref", "-d", "--end-of-options", "refs/nucleic/pin", sha],
            ["update-ref", "-mreason", "refs/heads/topic", sha], ["update-ref", "--create-reflog", "refs/heads/t2", sha],
            ["update-ref", "refs/heads/main", sha],
        ] {
            #expect(f6Resolve(layout.repo, layout.trust, args: args) == .success(layout.main), "\(args)")
        }

        // A link at the named ref's reflog (the walk refuses it too: a pin).
        let victim = scratch.path("victim-log")
        try f6Write("", to: victim)
        try FileManager.default.createDirectory(
            atPath: layout.common + "/logs/refs/heads", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: layout.common + "/logs/refs/heads/linked", withDestinationPath: victim)
        #expect(f6Resolve(layout.repo, layout.trust, args: ["update-ref", "refs/heads/linked", sha])
            == .failure(.linkBelowRoot))
        try FileManager.default.removeItem(atPath: layout.common + "/logs/refs/heads/linked")

        // Planted after the identity: a change after the call. An identity for another call records no named ref.
        let call = ["update-ref", "--no-deref", "-m", "m", "refs/heads/topic", sha, ""]
        #expect(f6Resolve(layout.repo, layout.trust, args: call) == .success(layout.main))
        let taken = try #require(HostGitLocationResolver.identity(of: layout.main, forCall: call))
        let status = try #require(HostGitLocationResolver.identity(of: layout.main, forCall: ["status"]))
        #expect(HostGitLocationResolver.change(after: layout.main, since: taken) == nil)
        try f6Write("ref: refs/heads/victim\n", to: layout.common + "/refs/heads/topic")
        #expect(HostGitLocationResolver.change(after: layout.main, since: taken) == .commonChildIdentity)
        #expect(HostGitLocationResolver.change(after: layout.main, since: status) == nil)
        // An honest result (a plain ref written by the call) is no change.
        try f6Write(sha + "\n", to: layout.common + "/refs/heads/topic")
        #expect(HostGitLocationResolver.change(after: layout.main, since: taken) == nil)

        // Outside every root: as before.
        let outsideScratch = try F6Scratch()
        defer { outsideScratch.remove() }
        let outside = try F6Layout(outsideScratch)
        let noRoots = HostGitTrustSnapshot(
            recordedCommonDirectories: [outside.common], agentWritableRoots: [], exemptCommonDirectories: [])
        try f6Write("ref: refs/heads/victim\n", to: outside.common + "/refs/heads/alias")
        #expect(f6Resolve(outside.repo, noRoots, args: ["update-ref", "refs/heads/alias", sha]) == .success(outside.main))
        #expect(f6Resolve(outside.repo, noRoots, args: ["update-ref", "ORIG_HEAD", sha]) == .success(outside.main))
    }
}

// MARK: - Helpers (this file's own)

private struct F6Error: Error, CustomStringConvertible {
    let description: String
}

/// A fresh temporary directory, canonical (`realpath`), removed by `remove()`.
private struct F6Scratch {
    let base: String

    init() throws {
        let raw = NSTemporaryDirectory() + "/hostgit-6f-r-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        guard let resolved = realpath(raw, nil) else { throw F6Error(description: "realpath failed") }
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

/// Real git, run directly (not through `GitRunner`), with no system or global config and no hooks; each run bounded at
/// 60 s (killed after it), its output through a file (no pipe to fill).
private enum F6Git {
    static func run(_ arguments: [String], in directory: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "git", "-c", "user.name=Nucleic Test", "-c", "user.email=test@nucleic.invalid",
            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "-c", "init.defaultBranch=main",
        ] + arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let deadline = Date().addingTimeInterval(60)
        while process.isRunning {
            if Date() > deadline {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
                throw F6Error(description: "git \(arguments.first ?? "") did not finish within 60 s")
            }
            usleep(5_000)
        }
        guard process.terminationStatus == 0 else {
            throw F6Error(description: "git \(arguments.first ?? "") exited \(process.terminationStatus)")
        }
    }
}

/// An agent-writable root `<scratch>/q` holding a recorded repository `q/r` with one commit on `main`.
private struct F6Layout {
    let root: String
    let repo: String

    var common: String { repo + "/.git" }
    var trust: HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [common], agentWritableRoots: [root], exemptCommonDirectories: [])
    }
    var main: HostGitLocation {
        HostGitLocation(workTree: repo, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
    }

    init(_ scratch: F6Scratch) throws {
        root = try scratch.directory("q")
        repo = root + "/r"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try F6Git.run(["init", "-q", "-b", "main", repo], in: repo)
        try F6Git.run(["commit", "-q", "--allow-empty", "-m", "initial"], in: repo)
    }

    /// The commit `main` names, from its loose ref file.
    func mainCommit() throws -> String {
        let text = try String(contentsOfFile: common + "/refs/heads/main", encoding: .utf8)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private func f6Resolve(
    _ cwd: String, _ trust: HostGitTrustSnapshot, args: [String]
) -> Result<HostGitLocation?, HostGitLocationRefusal> {
    HostGitLocationResolver.resolve(cwd: cwd, args: args, callerEnvironment: [:], trust: trust)
}

private func f6Write(_ text: String, to path: String) throws {
    try FileManager.default.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

#endif
