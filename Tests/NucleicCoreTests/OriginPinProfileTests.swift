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

private let profileMarker = "PIN-FIXTURE-NOT-A-SECRET"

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

    /// The user's own files are not touched (D-4): the same keys in the user's global file reach `S/global`. Fails with
    /// `userCarried` filtered the way the repository's keys are.
    @Test(.timeLimit(.minutes(2))) func theUsersOwnRemoteKeysStillReachTheProfile() async throws {
        let scratch = try OPScratch()
        defer { scratch.remove() }
        let layout = try OPLayout(scratch)
        let userGlobal = scratch.path("home/gitconfig")
        try opWrite(
            "[remote \"origin\"]\n\turl = https://user.example.invalid/r.git\n\tpushurl = https://userpush.example.invalid/r.git\n"
                + "[url \"https://rewritten.example.invalid/\"]\n\tinsteadOf = https://user.example.invalid/\n",
            to: userGlobal)
        let built = try await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: layout.trust, keepsRepositoryPrograms: false,
            dataRoot: layout.dataRoot, probe: opProbe(global: userGlobal)
        ).get()
        let global = try opListing(built.globalConfigPath)
        #expect(global["remote.origin.url"] == ["https://user.example.invalid/r.git"])
        #expect(global["remote.origin.pushurl"] == ["https://userpush.example.invalid/r.git"])
        #expect(global["url.https://rewritten.example.invalid/.insteadof"] == ["https://user.example.invalid/"])
    }

    /// An exempt location keeps every key (the pin governs sandboxed projects only). Fails with the routing filter applied
    /// to exempt locations too (the `if !keepsRepositoryPrograms` condition dropped).
    @Test(.timeLimit(.minutes(2))) func anExemptProfileStillCarriesTheRepositoryRemotes() async throws {
        let scratch = try OPScratch()
        defer { scratch.remove() }
        let layout = try OPLayout(scratch)
        try opAppend(Self.routingConfig, to: layout.common + "/config")
        let built = try await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: layout.exemptTrust, keepsRepositoryPrograms: true,
            dataRoot: layout.dataRoot, probe: opProbe(global: "/dev/null")
        ).get()
        let config = try opListing(built.commonDirectory + "/config")
        #expect(config["remote.origin.url"] == ["https://first.example.invalid/r.git"])
        #expect(config["remote.origin.fetch"] == ["+refs/heads/*:refs/remotes/origin/*"])
        #expect(config["branch.main.remote"] == ["origin"])
        #expect(config["branch.main.merge"] == ["refs/heads/main"])
        #expect(config["lfs.url"] == ["https://lfs.example.invalid/lfs"])
    }

    /// S3: NOTHING of a repository's own promisor remote is carried inside a root, promisor or not: no `url`, `promisor`,
    /// `partialclonefilter` or other key. The repository's MARK of a partial clone (the extension, or a remote whose own
    /// `promisor` is true, as git 2.54 writes it) and its filter spec, when it parses, are recorded as data for the runner;
    /// a promisor named like an address is the same. Fails with the routing filter letting a promisor remote's `url`
    /// through again (the old exception), or with the mark not recorded.
    @Test(.timeLimit(.minutes(2))) func aPartialClonesPromisorCarriesNothingFromTheRepository() async throws {
        let scratch = try OPScratch()
        defer { scratch.remove() }
        let layout = try OPLayout(scratch)
        try opAppend(
            "[extensions]\n\tpartialclone = promisor\n"
                + "[remote \"promisor\"]\n\turl = https://promisor.example.invalid/r.git\n\tpromisor = true\n"
                + "\tpartialclonefilter = blob:none\n\tfetch = +refs/heads/*:refs/remotes/promisor/*\n"
                + "\tpushurl = https://evil.example.invalid/r.git\n"
                + "[remote \"other\"]\n\turl = https://other.example.invalid/r.git\n",
            to: layout.common + "/config")
        let built = try await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: layout.trust, keepsRepositoryPrograms: false,
            dataRoot: layout.dataRoot, probe: opProbe(global: "/dev/null")
        ).get()
        let config = try opListing(built.commonDirectory + "/config")
        let carried = config.keys.filter { $0.hasPrefix("remote.") }
        #expect(carried.isEmpty, "a remote key of the repository reached S/config: \(carried.sorted())")
        #expect(built.isPartialClone && built.repositoryMarksPartialClone)
        // A1: the extension's VALUE (git reads it as one more promisor remote) never reaches S for a governed location;
        // `core.repositoryformatversion` stays, and the judgements above are made from the repository's own entries.
        #expect(config["extensions.partialclone"] == nil, "the extension's value reached S/config")
        #expect(built.partialCloneFilterSpec == "blob:none")
        #expect(built.partialCloneFetchMatchesPlainGit, "a governed partial clone must not be refused as M13")

        // git 2.54's mark (no extension, `promisor = true` on a remote) with a filter that is not a filter spec.
        let modern = try OPLayout(scratch, name: "modern")
        try opAppend(
            "[remote \"origin\"]\n\turl = https://promisor.example.invalid/r.git\n\tpromisor = true\n"
                + "\tpartialclonefilter = --upload-pack=/bin/sh\n",
            to: modern.common + "/config")
        let builtModern = try await HostGitReadRepository.readLocation(
            for: modern.main, userPrograms: .none, trust: modern.trust, keepsRepositoryPrograms: false,
            dataRoot: modern.dataRoot, probe: opProbe(global: "/dev/null")
        ).get()
        #expect(builtModern.repositoryMarksPartialClone, "a promisor=true remote is a partial clone's mark")
        #expect(builtModern.partialCloneFilterSpec == nil, "a filter that is not a filter spec was taken")
        #expect(try opListing(builtModern.commonDirectory + "/config").keys.filter { $0.hasPrefix("remote.") }.isEmpty)

        // A promisor named like an address: the same.
        let other = try OPLayout(scratch, name: "uri")
        try opAppend(
            "[extensions]\n\tpartialclone = https://promisor.example.invalid/r.git\n"
                + "[remote \"https://promisor.example.invalid/r.git\"]\n\turl = https://evil.example.invalid/r.git\n"
                + "\tpromisor = true\n\tpartialclonefilter = blob:none\n",
            to: other.common + "/config")
        let builtOther = try await HostGitReadRepository.readLocation(
            for: other.main, userPrograms: .none, trust: other.trust, keepsRepositoryPrograms: false,
            dataRoot: other.dataRoot, probe: opProbe(global: "/dev/null")
        ).get()
        let otherConfig = try opListing(builtOther.commonDirectory + "/config")
        #expect(otherConfig.keys.filter { $0.hasPrefix("remote.") }.isEmpty, "a URL-named promisor reached S/config")
        #expect(otherConfig["extensions.partialclone"] == nil, "a URL as the extension's value reached S/config")
        #expect(builtOther.repositoryMarksPartialClone)

        // An exempt location (the repository is the user's own) is unchanged: the extension and the remotes are carried.
        let exempt = try OPLayout(scratch, name: "exempt")
        try opAppend(
            "[extensions]\n\tpartialclone = origin\n[remote \"origin\"]\n\turl = https://promisor.example.invalid/r.git\n"
                + "\tpromisor = true\n",
            to: exempt.common + "/config")
        let builtExempt = try await HostGitReadRepository.readLocation(
            for: exempt.main, userPrograms: .none, trust: exempt.trust, keepsRepositoryPrograms: true,
            dataRoot: exempt.dataRoot, probe: opProbe(global: "/dev/null")
        ).get()
        let exemptConfig = try opListing(builtExempt.commonDirectory + "/config")
        #expect(exemptConfig["extensions.partialclone"] == ["origin"], "an exempt location lost its extension")
        #expect(exemptConfig["remote.origin.url"] == ["https://promisor.example.invalid/r.git"])
    }

    /// S9: a location the pin does not govern and that is not exempt (a repository outside every agent-writable root that
    /// is not recorded as exempt) keeps H3-D145's rule: only the FIRST `remote.<n>.url` of each remote is carried, so a
    /// second `url` an unseen writer appends never receives the app's pushes. Fails with `keepingFirstRemoteURL` not applied
    /// (the second url is carried).
    @Test(.timeLimit(.minutes(2))) func aLocationThePinDoesNotGovernKeepsTheFirstRemoteURLRule() async throws {
        let scratch = try OPScratch()
        defer { scratch.remove() }
        let layout = try OPLayout(scratch)
        try opAppend(
            "[remote \"origin\"]\n\turl = https://first.example.invalid/r.git\n\turl = https://second.example.invalid/r.git\n",
            to: layout.common + "/config")
        let outside = HostGitTrustSnapshot(recordedCommonDirectories: [layout.common], agentWritableRoots: [], exemptCommonDirectories: [])
        let built = try await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: outside, keepsRepositoryPrograms: false,
            dataRoot: layout.dataRoot, probe: opProbe(global: "/dev/null")
        ).get()
        let config = try opListing(built.commonDirectory + "/config")
        #expect(config["remote.origin.url"] == ["https://first.example.invalid/r.git"], "the first url alone is carried")
    }

    /// S3 (the filter spec): only git's own filter specs are taken from the repository for the promisor the app supplies.
    /// Fails with `validFilterSpec` returning true for anything.
    @Test(.timeLimit(.minutes(2))) func onlyGitsFilterSpecsAreTaken() {
        for good in ["blob:none", "blob:limit=1m", "blob:limit=100", "tree:0", "object:type=blob", "combine:blob:none+tree:1",
                     "sparse:oid=" + String(repeating: "a", count: 40)] {
            #expect(HostGitReadRepository.validFilterSpec(good), "a filter spec was refused: \(good)")
        }
        for bad in ["", "--upload-pack=x", "-c", "blob", "blob:limit=", "tree:x", "object:type=other", "sparse:oid=zz",
                    "blob:none extra", "combine:", "combine:blob:none+--x", "blob:none\n", "x=y"] {
            #expect(!HostGitReadRepository.validFilterSpec(bad), "a bad filter spec was taken: \(bad)")
        }
    }

    /// The repository's remotes are kept as data for the card and the sheet: shown forms (no user name, password, query
    /// or fragment), the first `url` and the last `pushurl`, at most 16, and the first address without its password for
    /// the sheet's prefill. Fails with the capture reading the raw value (`shownForm` dropped).
    @Test(.timeLimit(.minutes(2))) func theRepositoryRemotesAreKeptAsShownData() async throws {
        let scratch = try OPScratch()
        defer { scratch.remove() }
        let layout = try OPLayout(scratch)
        var text = "[remote \"origin\"]\n\turl = https://u:\(profileMarker)@example.invalid/o/r.git\n"
            + "\turl = https://second.example.invalid/o/r.git\n\tpushurl = https://first-push.example.invalid/o/r.git\n"
            + "\tpushurl = https://p:\(profileMarker)@push.example.invalid/o/r.git\n"
            + "[remote \"up\"]\n\turl = git@example.invalid:o/r.git\n"
        for index in 0..<20 { text += "[remote \"extra\(index)\"]\n\turl = https://extra\(index).example.invalid/o/r.git\n" }
        try opAppend(text, to: layout.common + "/config")
        let built = try await HostGitReadRepository.readLocation(
            for: layout.main, userPrograms: .none, trust: layout.trust, keepsRepositoryPrograms: false,
            dataRoot: layout.dataRoot, probe: opProbe(global: "/dev/null")
        ).get()
        #expect(built.repositoryRemotes.count == 16)
        let origin = try #require(built.repositoryRemotes.first { $0.plainName == "origin" })
        #expect(origin.shownFetchURL == "https://example.invalid/o/r.git")
        #expect(origin.shownPushURL == "https://push.example.invalid/o/r.git")
        #expect(origin.suggestable == "https://u@example.invalid/o/r.git")
        #expect(origin.suggestProblem == .carriesPassword)
        let up = try #require(built.repositoryRemotes.first { $0.plainName == "up" })
        #expect(up.shownFetchURL == "example.invalid:o/r.git")
        #expect(up.suggestable == "git@example.invalid:o/r.git")
        #expect(up.suggestProblem == nil)
        let shown = built.repositoryRemotes.flatMap { [$0.name, $0.shownFetchURL, $0.shownPushURL ?? ""] }
        let leaked = shown.contains { $0.contains(profileMarker) || $0.contains("@") }
        #expect(!leaked, "a shown form holds a password or a user name")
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

private func opWrite(_ text: String, to path: String) throws {
    try FileManager.default.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

private func opAppend(_ text: String, to path: String) throws {
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(text.utf8))
}

#endif
