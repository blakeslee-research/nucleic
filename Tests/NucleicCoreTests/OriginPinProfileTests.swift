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

// H3 landing 1b, the origin pin (plan section 4): the app-owned profile of a location that is not exempt carries NO key
// from the repository that says where a network call goes or which local refs it moves (`remote.*`, `branch.*.remote`,
// `.merge`, `.pushremote`, `lfs.url`, `lfs.pushurl`), except the three keys of a partial clone's promisor remote under a
// plain nick; the user's own files and an exempt location are unchanged; the repository's remotes stay available as shown
// data. Everything lives in a fresh temporary folder with its own data root; real git runs only there (bounded, no system
// config, the global config the test writes or none). No password appears in an assertion's output: leaks are tested with
// a precomputed Boolean.

#if DEBUG && !os(Windows)

@Suite("Origin pin: the profile carries no routing key", .serialized, .hostGitTestTrust)
struct OriginPinProfileTests {
    init() {
        TestProcessGuards.install()
    }

    private static let routingConfig = """
        [remote "origin"]
        \turl = https://first.example.invalid/r.git
        \tpushurl = https://push.example.invalid/r.git
        \tfetch = +refs/heads/*:refs/remotes/origin/*
        \tpush = refs/heads/*:refs/heads/*
        \tlfsurl = https://lfs.example.invalid/r
        [remote "https://example.invalid/x"]
        \turl = https://example.invalid/x
        \tpushurl = https://evil.example.invalid/y
        \tfetch = +refs/heads/*:refs/heads/*
        [remote]
        \tpushDefault = origin
        [branch "main"]
        \tremote = origin
        \tmerge = refs/heads/main
        \tpushRemote = origin
        [lfs]
        \turl = https://lfs.example.invalid/lfs
        \tpushurl = https://lfs.example.invalid/push

        """

    /// A repository inside an agent-writable root whose own config names a remote, a `[remote "<URL>"]` section, a push
    /// default, an upstream and two LFS endpoints: none of them reaches `S/config`. Fails with
    /// `isRoutingKeyFromRepository` returning false (HostGitReadRepository.swift; proof row R1).
    @Test(.timeLimit(.minutes(2))) func aSandboxedProfileCarriesNoRepositoryRoutingKey() async throws {
        let scratch = try OPScratch()
        defer { scratch.remove() }
        let layout = try OPLayout(scratch)
        try opAppend(Self.routingConfig, to: layout.common + "/config")
        let built = try await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: layout.trust, keepsRepositoryPrograms: false,
            dataRoot: layout.dataRoot, probe: opProbe(global: "/dev/null")
        ).get()
        let config = try opListing(built.commonDirectory + "/config")
        let routing = config.keys.filter {
            $0.hasPrefix("remote.") || $0.hasPrefix("lfs.") || ($0.hasPrefix("branch.") && !$0.hasSuffix(".description"))
        }
        #expect(routing.isEmpty, "routing keys reached S/config: \(routing.sorted())")
        #expect(config["core.bare"] != nil || config["core.repositoryformatversion"] != nil, "the profile is not empty")
        let remotes = built.repositoryRemotes.map(\.plainName).sorted()
        #expect(remotes == ["https://example.invalid/x", "origin"], "the repository's remotes are shown data")
    }

}

// MARK: - Fixtures (a test-side copy of the round 6g profile tests' layout; real git, bounded, no system config)

private struct OPError: Error, CustomStringConvertible { let description: String }

private struct OPScratch {
    let base: String

    init() throws {
        let raw = NSTemporaryDirectory() + "/hostgit-pin-p-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        guard let resolved = realpath(raw, nil) else { throw OPError(description: "realpath failed") }
        defer { free(resolved) }
        base = String(cString: resolved)
    }

    func remove() { try? FileManager.default.removeItem(atPath: base) }

    func path(_ relative: String) -> String { base + "/" + relative }

    @discardableResult
    func directory(_ relative: String) throws -> String {
        let full = path(relative)
        try FileManager.default.createDirectory(atPath: full, withIntermediateDirectories: true)
        return full
    }
}

/// Real git, run directly (not through `GitRunner`): no system config, `global` as the global config, no hooks; bounded at
/// 60 s; output through a file.
private enum OPGit {
    static func output(_ arguments: [String], in directory: String, global: String = "/dev/null") throws -> String {
        let outPath = NSTemporaryDirectory() + "/hostgit-pin-p-out-" + UUID().uuidString
        guard FileManager.default.createFile(atPath: outPath, contents: nil) else {
            throw OPError(description: "could not make the output file")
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
        do { try process.run() } catch { try? handle.close(); throw error }
        let deadline = Date().addingTimeInterval(60)
        while process.isRunning {
            if Date() > deadline {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
                try? handle.close()
                throw OPError(description: "git \(arguments.first ?? "") did not finish within 60 s")
            }
            usleep(5_000)
        }
        try? handle.close()
        let status = process.terminationStatus
        if status == 1, arguments.first == "config", arguments.contains("--get") || arguments.contains("--get-all") {
            return ""
        }
        guard status == 0 else { throw OPError(description: "git \(arguments.first ?? "") exited \(status)") }
        return String(decoding: FileManager.default.contents(atPath: outPath) ?? Data(), as: UTF8.self)
    }
}

private func opProbe(global: String) -> @Sendable ([String], String) async throws -> String {
    { arguments, cwd in try OPGit.output(arguments, in: cwd, global: global) }
}

/// An agent-writable root `<scratch>/<name>-q` holding a recorded repository `…/r` with one commit on `main`, and a data
/// root outside it.
private struct OPLayout {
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

    init(_ scratch: OPScratch, name: String? = nil) throws {
        let prefix = name.map { $0 + "-" } ?? ""
        root = try scratch.directory(prefix + "q")
        repo = root + "/r"
        dataRoot = URL(fileURLWithPath: try scratch.directory(prefix + "data"))
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        _ = try OPGit.output(["init", "-q", "-b", "main", repo], in: repo)
        _ = try OPGit.output(["commit", "-q", "--allow-empty", "-m", "initial"], in: repo)
    }
}

/// `git config --file <path> --null --list` as key → values in file order (a test-side parse).
private func opListing(_ path: String) throws -> [String: [String?]] {
    let directory = (path as NSString).deletingLastPathComponent
    let output = try OPGit.output(["config", "--file", path, "--null", "--list"], in: directory)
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

private func opAppend(_ text: String, to path: String) throws {
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(text.utf8))
}

#endif
