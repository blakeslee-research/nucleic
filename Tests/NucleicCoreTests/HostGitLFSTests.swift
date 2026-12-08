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

// Parts I and R5 of slice H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.11, 5.3 I and 5.4 R5; H3-D9,
// H3-D41, H3-D51, H3-D77, H3-D119, H3-D123): the app's own Git LFS push and the check of the LFS endpoints before it.
//
// Three suites, by the parts each reaches:
//   `HostGitLFSTests`                 parts A and C only (types, `HostGitHardening.prepare`, `HostGitNotices`, the executable
//                                     search); the `S/config` it reads is written by hand in R1's format.
//   `HostGitLFSAppOwnedDirectoryTests` also part R1 (its builder writes the `S` the push and the endpoint check read).
//   `HostGitLFSRunnerTests`           also part D (the app runner's LFS step); named after `.localGitTransport` and
//                                     `.hostGitTestTrust`, so it runs after D0.
// No real git-lfs: a program that appends a word stands in for it. Real git runs only in throwaway repositories.

// MARK: - Parts A and C

@Suite("Git LFS push, parts A and C")
struct HostGitLFSTests {
    // MARK: Part I: the push forms

    // MARK: Part I: usesLFS and "a repository that does not use LFS is left untouched"

    // MARK: Part I: where git-lfs comes from

    // MARK: Part I: the command

    #if !os(Windows)
    @Test func aliasLfsNeverRuns() throws {
        let folder = try ScratchFolder()
        defer { folder.remove() }
        let bin = try folder.directory("bin")
        let log = folder.path + "/lfs.log"
        let aliasLog = folder.path + "/alias.log"
        let marker = bin + "/git-lfs"
        try folder.script(marker, standInForGitLFS(log: log))
        // A throwaway repository whose own config defines `alias.lfs`, and whose `alias.push` and `lfs` look-alikes too.
        let repository = try folder.directory("repository")
        try plainGit(["init", "-q"], in: repository)
        try plainGit(["config", "alias.lfs", "!echo alias-ran >> '\(aliasLog)'; :"], in: repository)
        try plainGit(["config", "alias.push", "!echo push-alias-ran >> '\(aliasLog)'; :"], in: repository)

        // The control: `git lfs push` is exactly what an alias captures. git runs an external `git-lfs` found on its search
        // path before it considers an alias of that name, so a machine that has git-lfs (as a Mac with Homebrew's does)
        // would never fire the alias: the control runs git by a search path that holds nothing but a link to this machine's
        // own git, which is also what a machine without git-lfs looks like.
        let searchDirectories = (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin")
            .split(separator: ":").map(String.init)
        let machineGit = try #require(
            searchDirectories.map { $0 + "/git" }.first { FileManager.default.isExecutableFile(atPath: $0) })
        let gitOnly = try folder.directory("git-only")
        try FileManager.default.createSymbolicLink(atPath: gitOnly + "/git", withDestinationPath: machineGit)
        let control = Process()
        control.executableURL = URL(fileURLWithPath: gitOnly + "/git")
        control.arguments = ["lfs", "push", "origin", "HEAD"]
        var controlEnvironment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        controlEnvironment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        controlEnvironment["GIT_CONFIG_NOSYSTEM"] = "1"
        controlEnvironment["GIT_TERMINAL_PROMPT"] = "0"
        controlEnvironment["PATH"] = gitOnly
        control.environment = controlEnvironment
        control.currentDirectoryURL = URL(fileURLWithPath: repository)
        control.standardInput = FileHandle.nullDevice
        control.standardOutput = FileHandle.nullDevice
        control.standardError = FileHandle.nullDevice
        try control.run()
        control.waitUntilExit()
        #expect(folder.lines(aliasLog) == ["alias-ran"])
        try? FileManager.default.removeItem(atPath: aliasLog)

        // The app's command: `git-lfs` by its absolute path with the verb `push`. Neither alias is a word it can be given.
        let location = HostGitLocation(
            workTree: canonical(repository), gitDirectory: canonical(repository) + "/.git",
            commonDirectory: canonical(repository) + "/.git", isLinkedWorktree: false)
        let prepared = try preparedPush(["push", "-u", "origin", "main"], profile: .inertQuery, location: location)
        let command = HostGitLFS.pushCommand(gitLFSPath: marker, remote: "origin", sources: ["main"], prepared: prepared)
        #expect(try run(command, in: repository) == 0)
        #expect(folder.lines(log).first == "argv:push origin main")
        #expect(folder.lines(aliasLog).isEmpty)
        #expect(command.executablePath == marker)
        #expect(command.arguments.first == "push")
    }
    #endif

    // MARK: Part R5: the endpoint check, with an `S/config` written by hand in R1's format

    @Test func lfsEndpointFileSchemeRefused() throws {
        // A `file://` `lfs.url` in the tree's `.lfsconfig`: no push, LOG9 `endpoint` and the notice.
        let refused = try endpointCheck(lfsconfig: "[lfs]\n\turl = file:///srv/lfs-store\n")
        #expect(refused.refused)
        let hash = HostGitNotices.repositoryHash(commonDirectory: refused.commonDirectory)
        #expect(refused.capture.lines.map { $0.line } == ["hostgit.lfs.missing repo=\(hash) reason=endpoint"])
        #expect(refused.capture.lines.map { $0.level } == ["notice"])
        #expect(refused.capture.notices == [HostGitNotice(
            kind: .lfsMissing, commonDirectory: refused.commonDirectory, workTree: refused.workTree, redactedKeys: [],
            verb: "push", detail: "endpoint")])

        // The error is the one a missing git-lfs throws, and its text covers both.
        #expect(refused.error == HostGitRefusal.gitLFSMissing)

        // A carried `insteadOf` rewriting an https remote to a local path or to a `file:` URL (the plan's second case).
        let rewriting = """
            [remote "origin"]
            \turl = "https://example.com/team/repo.git"
            [url "/srv/mirror/"]
            \tinsteadOf = "https://example.com/"
            """
        #expect(try endpointCheck(config: rewriting).refused)
        let rewritingToFile = """
            [remote "origin"]
            \turl = "https://example.com/team/repo.git"
            [url "file:///srv/mirror/"]
            \tinsteadOf = "https://example.com/"
            """
        #expect(try endpointCheck(config: rewritingToFile).refused)
        // `pushInsteadOf` rewrites the push URL, and the longest `insteadOf` prefix wins.
        let pushRewriting = """
            [remote "origin"]
            \turl = "https://example.com/team/repo.git"
            [url "/srv/mirror/"]
            \tpushInsteadOf = "https://example.com/"
            """
        #expect(try endpointCheck(config: pushRewriting).refused)
        let longest = """
            [remote "origin"]
            \turl = "https://example.com/team/repo.git"
            [url "https://other.example/"]
            \tinsteadOf = "https://example.com/"
            [url "file:///srv/"]
            \tinsteadOf = "https://example.com/team/"
            """
        #expect(try endpointCheck(config: longest).refused)

        // Every key that can name an endpoint, from either file; a plain path, `file:` without slashes, `ext::`, `git://`.
        for text in [
            "[lfs]\n\tpushurl = /srv/lfs\n",
            "[remote \"origin\"]\n\tlfsurl = file:///srv/lfs\n",
            "[remote \"origin\"]\n\tlfspushurl = ../lfs\n",
            "[remote \"origin\"]\n\turl = file:/srv/repo\n",
            "[lfs]\n\turl = ext::sh -c touch% /tmp/x\n",
            "[lfs]\n\turl = git://example.com/repo\n",
            "[lfs]\n\turl\n",
        ] {
            #expect(try endpointCheck(lfsconfig: text).refused, "\(text)")
        }
        let carriedBad = "[remote \"origin\"]\n\turl = \"/srv/repo.git\"\n"
        #expect(try endpointCheck(config: carriedBad).refused)
        #expect(try endpointCheck(config: "[lfs]\n\turl = \"file:///x\"\n").refused)
        // An `S/config` that is missing or not the app's own is not trusted either.
        #expect(try endpointCheck(config: nil).refused)
    }

}

#if !os(Windows)

// MARK: - Part R1: the push and the check against an `S` the profile builder wrote

// MARK: - Part D: the app runner's LFS step

@Suite("Git LFS push in the app runner, part D", .localGitTransport, .hostGitTestTrust)
struct HostGitLFSRunnerTests {
    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).
    @Test(.pinIgnored) func lfsPushRunsBeforePush() async throws {
        let repo = try await GitTestRepo(controlled: true)
        defer { repo.cleanup() }
        let remote = try await repo.addBareRemote()
        let folder = try ScratchFolder()
        defer { folder.remove() }
        let bin = try folder.directory("bin")
        let log = folder.path + "/lfs.log"
        // The stand-in records its argv and whether the remote already had the branch when it ran.
        try folder.script(bin + "/git-lfs", """
            #!/bin/sh
            {
              echo "argv:$*"
              echo "common:$GIT_COMMON_DIR"
              if [ -e '\(remote)/refs/heads/main' ]; then echo "remote:had-branch"; else echo "remote:empty"; fi
            } >> '\(log)'
            """ + "\n")

        // A repository that defines `filter.lfs` and routes files to it (nothing is added that the filter would touch).
        for key in ["clean", "smudge"] {
            try plainGit(["config", "filter.lfs.\(key)", "git-lfs \(key) -- %f"], in: repo.root)
        }
        try plainGit(["config", "filter.lfs.process", "git-lfs filter-process"], in: repo.root)
        try plainGit(["config", "filter.lfs.required", "true"], in: repo.root)
        try repo.write(".gitattributes", "*.bin filter=lfs diff=lfs merge=lfs -text\n")
        try plainGit(["add", ".gitattributes"], in: repo.root)
        try plainGit(["commit", "-q", "-m", "route binaries to LFS"], in: repo.root)

        // The endpoint rule (part I) refuses a push in an LFS repository when ANY URL git-lfs could use is not https, ssh or
        // http, and the remote's own `url` is one of them (git-lfs derives its endpoint from it): a remote that is a local
        // folder is refused whatever `lfs.url` says. So the remote is named by an allowed `ssh://` URL on a host that does not
        // exist, and `ssh` itself is a stand-in (the caller's `GIT_SSH_COMMAND`, which the runner keeps) that ignores the host
        // and runs the command git gives it on this Mac, against the local bare repository. Nothing contacts that host: the
        // stand-in for git-lfs makes no request, and git reaches the repository only through the stand-in for ssh.
        try plainGit(["remote", "set-url", "origin", "ssh://lfs.example.invalid" + remote], in: repo.root)
        let ssh = folder.path + "/fake-ssh"
        try folder.script(ssh, """
            #!/bin/sh
            while [ $# -gt 0 ]; do
              case "$1" in
                -o|-p|-i|-l|-F) shift 2 ;;
                -*) shift ;;
                *) break ;;
              esac
            done
            shift
            exec sh -c "$*"
            """ + "\n")

        // Round 6d (item 8a, delta review 8 F9): the form `WorktreeManager.push` builds, `--end-of-options` included (the
        // test pushed `push -u origin HEAD:…`, which no app call site builds since round 6b, and so missed F4).
        let result = try await HostGitLFS.$testSearchPath.withValue([bin]) {
            try await repo.git.run(
                ["push", "-u", "--end-of-options", "origin", "HEAD:refs/heads/main"], in: repo.root,
                env: ["GIT_SSH_COMMAND": "'\(ssh)'"])
        }
        #expect(result.ok, "\(result.stderr)")

        // git-lfs ran once, by the push's own arguments, before git pushed, against the app-owned directory.
        let lines = folder.lines(log)
        #expect(lines.filter { $0.hasPrefix("argv:") } == ["argv:push origin HEAD"])
        #expect(lines.contains("remote:empty"))
        let common = try #require(lines.first { $0.hasPrefix("common:") })
        #expect(common != "common:" && common != "common:" + canonical(repo.root + "/.git"))
        let head = try await repo.revParse("HEAD").trimmingCharacters(in: .whitespacesAndNewlines)
        let pushed = try plainGitOutput(["--git-dir", remote, "rev-parse", "refs/heads/main"], in: remote)
        #expect(pushed.trimmingCharacters(in: .whitespacesAndNewlines) == head)
    }

    // Landing 1b, class T: the subject is other machinery, so the origin pin is ignored here (the inside-root counterpart is in the report).

}

#endif

// MARK: - Helpers (private to this file)

private func emptyTrust() -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])
}

private func canonical(_ path: String) -> String {
    #if os(Windows)
    return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    #else
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
    #endif
}

/// A temporary directory, removed by `remove()`.
private struct ScratchFolder {
    let path: String

    init() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hostgit-lfs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        path = url.path
    }

    func directory(_ relative: String) throws -> String {
        let directory = path + "/" + relative
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        return directory
    }

    func write(_ file: String, _ contents: String) throws {
        try Data(contents.utf8).write(to: URL(fileURLWithPath: file))
    }

    func script(_ file: String, _ contents: String) throws {
        try write(file, contents)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file)
    }

    func lines(_ file: String) -> [String] {
        guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    /// Every path below the folder, sorted: the comparison of "nothing was touched".
    func listing() -> [String] {
        ((try? FileManager.default.subpathsOfDirectory(atPath: path)) ?? []).sorted()
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: path)
    }
}

/// A git directory laid out by hand (enough for the LFS rules, which look at `<C>/lfs` and `.gitattributes` only).
private struct Skeleton {
    let workTree: String
    let common: String
    let location: HostGitLocation
}

private func skeleton(
    _ folder: ScratchFolder, _ name: String, attributes: String? = nil, lfsDirectory: Bool = false, bare: Bool = false
) throws -> Skeleton {
    let root = try folder.directory(name)
    let common = bare ? root : root + "/.git"
    for child in ["objects", "refs"] {
        try FileManager.default.createDirectory(atPath: common + "/" + child, withIntermediateDirectories: true)
    }
    try folder.write(common + "/HEAD", "ref: refs/heads/main\n")
    if lfsDirectory {
        try FileManager.default.createDirectory(atPath: common + "/lfs/objects", withIntermediateDirectories: true)
    }
    if let attributes, !bare { try folder.write(root + "/.gitattributes", attributes) }
    let canonicalCommon = canonical(common)
    return Skeleton(
        workTree: canonical(root), common: canonicalCommon,
        location: HostGitLocation(
            workTree: bare ? nil : canonical(root), gitDirectory: canonicalCommon, commonDirectory: canonicalCommon,
            isLinkedWorktree: false))
}

// MARK: Commands

/// What stands in for git-lfs: records its argv and the two variables the push step sets.
private func standInForGitLFS(log: String) -> String {
    """
    #!/bin/sh
    {
      echo "argv:$*"
      echo "common:$GIT_COMMON_DIR"
      echo "params:$GIT_CONFIG_PARAMETERS"
    } >> '\(log)'

    """
}

private let defaultLocation = HostGitLocation(
    workTree: "/nucleic-tests/project", gitDirectory: "/nucleic-tests/project/.git",
    commonDirectory: "/nucleic-tests/project/.git", isLinkedWorktree: false)

/// The prepared command of git's own push, from part C's `prepare` with the pins of 3.6.1 (git is a placeholder path: nothing
/// starts). `.inertQuery` keeps the location's common directory in `GIT_COMMON_DIR`; `.appOwned` puts `S` there.
private func preparedPush(
    _ arguments: [String], profile: HostGitProfileKind, location: HostGitLocation = defaultLocation,
    readLocation: HostGitReadLocation? = nil
) throws -> HostGitPreparedCommand {
    let executable = HostGitExecutable(
        path: "/nucleic-tests/bin/git", version: HostGitVersion(major: 2, minor: 47, patch: 1))
    let inherited = [
        "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
        "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "HOME": NSTemporaryDirectory(),
    ]
    let request = HostGitSpawnRequest(
        executable: executable, isGit: true, arguments: arguments, callerEnvironment: [:], inheritedEnvironment: inherited,
        cwd: location.workTree ?? location.gitDirectory, location: location, profileKind: profile,
        readLocation: readLocation, noLocationGlobalConfigPath: "/nucleic-tests/data/global", userPrograms: .none,
        gitLFSPath: nil, policy: .standard, trust: emptyTrust(), extraPins: [], keepsRepositoryPrograms: false)
    return try HostGitHardening.prepare(request).get()
}

/// Starts the command as prepared, with nothing added, and returns its exit status.
@discardableResult
private func run(_ command: HostGitPreparedCommand, in directory: String) throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: command.executablePath)
    process.arguments = command.arguments
    process.environment = command.environment
    process.currentDirectoryURL = URL(fileURLWithPath: directory)
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus
}

private struct PlainGitFailure: Error, CustomStringConvertible {
    let arguments: [String]
    let status: Int32
    var description: String { "git \(arguments.joined(separator: " ")) exited \(status)" }
}

/// Plain git in a throwaway repository, with no system or global config.
private func plainGit(_ arguments: [String], in directory: String, allowFailure: Bool = false) throws {
    _ = try plainGitOutput(arguments, in: directory, allowFailure: allowFailure)
}

private func plainGitOutput(_ arguments: [String], in directory: String, allowFailure: Bool = false) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git"] + arguments
    var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
    environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
    environment["GIT_CONFIG_NOSYSTEM"] = "1"
    environment["GIT_TERMINAL_PROMPT"] = "0"
    process.environment = environment
    process.currentDirectoryURL = URL(fileURLWithPath: directory)
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard allowFailure || process.terminationStatus == 0 else {
        throw PlainGitFailure(arguments: arguments, status: process.terminationStatus)
    }
    return String(decoding: data, as: UTF8.self)
}

// MARK: The endpoint check with an `S/config` written by hand

private let defaultCarriedConfig = """
    [core]
    \trepositoryformatversion = "0"
    [remote "origin"]
    \turl = "https://example.com/team/repo.git"
    """ + "\n"

private struct EndpointOutcome {
    let refused: Bool
    let error: HostGitRefusal?
    let capture: HostGitLogCapture
    let commonDirectory: String
    let workTree: String
}

/// Runs `checkEndpoints` for `remote` in a fresh layout: a work tree (with `lfsconfig` as its `.lfsconfig`, then
/// `workTreeSetup`) and an app-owned directory whose `config` is `config` (absent when nil), outside every root.
private func endpointCheck(
    lfsconfig: String? = nil, config: String? = defaultCarriedConfig, remote: String = "origin",
    workTreeSetup: (String) throws -> Void = { _ in }
) throws -> EndpointOutcome {
    let folder = try ScratchFolder()
    defer { folder.remove() }
    let layout = try skeleton(folder, "work")
    let profile = try folder.directory("data/s")
    if let config { try folder.write(profile + "/config", config) }
    if let lfsconfig { try folder.write(layout.workTree + "/.lfsconfig", lfsconfig) }
    try workTreeSetup(layout.workTree)
    let readLocation = HostGitReadLocation(
        commonDirectory: canonical(profile), globalConfigPath: canonical(profile) + "/global", requiredFilters: [],
        isPartialClone: false, partialCloneFetchMatchesPlainGit: true, stagingUnavailable: nil)
    let capture = HostGitLogCapture()
    var failure: HostGitRefusal?
    try HostGitNotices.$testCapture.withValue(capture) {
        do {
            try HostGitLFS.checkEndpoints(
                location: layout.location, readLocation: readLocation, remote: remote, trust: emptyTrust())
        } catch let refusal as HostGitRefusal {
            failure = refusal
        }
    }
    return EndpointOutcome(
        refused: failure != nil, error: failure, capture: capture, commonDirectory: layout.common,
        workTree: layout.workTree)
}

// MARK: The profile as part R1 builds it

#if !os(Windows)

#endif
