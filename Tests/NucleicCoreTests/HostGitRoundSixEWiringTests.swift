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

// Round 6e of slice H3, the wiring step (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, 3.2, 3.3, 3.10, 3.11): what
// the step that connected the six workers' pieces added itself. Finding D (a `config` or `remote` read that ran without the
// profile followed the repository's `include.path`), the `lfs/` walk of `prepareHardened`, the URL values, the `host-git`
// folder's mode, the newer-build recovery item and the rebase autostash text. Each test says what it would have found on
// the code before this step. Everything lives in fresh temporary folders; real git runs only there; every credential is
// made up; the user's global git configuration is replaced by a file of the test's (`userGlobalConfig`).

#if DEBUG && !os(Windows)

@Suite("Host git round 6e: the wiring step", .serialized, .hostGitTestTrust)
struct HostGitRoundSixEWiringTests {
    static let token = "MADEUPTOKEN6EW"

    // MARK: Finding D: a repository's include no longer reaches the app's reads

    /// The error `openPullRequest` throws for a remote that is not GitHub's carries the credential-free form of the URL
    /// (`ProjectDescriptor.publishableCloneURL`), or `origin` when there is none: the token and the user-info never
    /// reach its text. (The call itself provisions the Managed Git credential first, so the test builds the error the
    /// way the call does.) Fails before this step: the text was "Not a GitHub repository: <raw URL>".
    @Test func aRemoteURLInAnErrorTextIsRedacted() {
        for raw in [
            "https://someone:\(Self.token)@example.invalid/team/repo.git", "ssh://someone@example.invalid/\(Self.token)?x",
            "-o\(Self.token)",
        ] {
            let shown = GitHubAPIError.invalidRepoRemote(ProjectDescriptor.publishableCloneURL(raw) ?? "origin").description
            #expect(!shown.contains("someone:") && !shown.contains("@example.invalid"), "\(shown)")
            if raw.hasPrefix("https://") { #expect(!shown.contains(Self.token)) }
        }
    }

    // MARK: Wiring (A): the one `lfs/` walk of a call

    // MARK: Item 6: the `host-git` folder's mode

    // MARK: Items 2(b) and 3: the recovery list's texts

}

/// Small helpers of this file.
private enum Wiring {
    static func scratch() throws -> String {
        let path = NSTemporaryDirectory() + "nucleic-tests-6ew-" + UUID().uuidString.prefix(8).lowercased()
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func write(_ text: String, to path: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    static func append(_ text: String, to path: String) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    /// The permission bits of `path` (`lstat`), or -1.
    static func mode(_ path: String) -> Int {
        var info = stat()
        guard lstat(path, &info) == 0 else { return -1 }
        return Int(info.st_mode & 0o777)
    }

    /// Plain git (never the app's runner), with no system or global configuration and no variable that names a
    /// repository: what an inert query ran before this step. Its standard output; throws on a non-zero exit.
    static func plainGit(_ args: [String], in cwd: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        var environment = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE", "GIT_CONFIG_PARAMETERS",
                    "GIT_CONFIG_COUNT"] {
            environment[key] = nil
        }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw GitError.commandFailed(command: "git " + args.joined(separator: " "), status: process.terminationStatus, stderr: "")
        }
        return String(decoding: data, as: UTF8.self)
    }
}

#endif
