// Part H of H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.12.4, 3.14 and 5.3 H; chain 9; H3-D24,
// D34, D35, D70): nvrsion's trailers as a message paragraph, the trunk's own prune, and `land` and `recover` staging
// through part K0's checked index copy. Real git in a throwaway repository under a fresh temporary directory, with
// marker programs that only append a word. The suites are grouped by what they wait for:
// - the first needs only `NvrsionTrunk.trailerParagraph` and real git run through `Process`;
// - the second goes through `NvrsionTrunk.ensureTrunk`, so it reaches R6's `HostGitWorktreeAdmin.prune` and B's
//   resolver, and the app's runner, which part D rewires later;
// - the third goes through `land` and `recover`, so it reaches K0 (`HostGitStaging.withCheckedIndex`), R6's
//   descriptor files, A, B and C, and the app's runner (part D).
// No trait: each repository is an uncontrolled temporary one with no remote, and the trust snapshot is injected.
// The file uses links, `lstat` and executable markers, so it is POSIX only.
#if !os(Windows)
import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import NucleicCore

// MARK: - Suite 1: the paragraph (needs only part H)

@Suite("nvrsion trailers as a message paragraph (part H; needs only H)")
struct NvrsionTrailerParagraphTests {
    /// The four trailer sets `NvrsionTrunk` writes, in its own order.
    private static var trailerSets: [[String]] {
        [
            ["Nucleic-Session: h-session-1", NvrsionTrunk.coauthorTrailer],
            ["Nucleic-Recovery: 1", NvrsionTrunk.coauthorTrailer],
            ["Nucleic-Promote: 1", NvrsionTrunk.coauthorTrailer],
            ["Nucleic-Promote: 1", "Nucleic-Session: h-session-1", NvrsionTrunk.coauthorTrailer],
        ]
    }

    @Test func trailerAliasCommandDoesNotRun() throws {
        let fixture = try PlainRepo()
        defer { fixture.remove() }
        // A trailer alias whose key matches nvrsion's, with a marker as its command (chain 9).
        let markerLog = fixture.scratch + "/marker.log"
        let marker = try writeMarker(named: "trailer-marker", appending: "trailer-cmd", to: markerLog, in: fixture.scratch)
        try plainGit(["config", "trailer.h3.key", "Nucleic-Session"], in: fixture.repo)
        try plainGit(["config", "trailer.h3.cmd", marker], in: fixture.repo)

        // The paragraph, through plain git that reads the repository's config: no `interpret-trailers`, no marker.
        let lines = ["Nucleic-Session: h-session-2", NvrsionTrunk.coauthorTrailer]
        try plainGit(
            ["commit", "-q", "--allow-empty", "-m", "edit", "-m", NvrsionTrunk.trailerParagraph(lines)],
            in: fixture.repo)
        #expect(!pathExists(markerLog))
        let session = try plainGit(
            ["log", "-1", "--format=%(trailers:key=Nucleic-Session,valueonly)"], in: fixture.repo)
        #expect(session == "h-session-2")

        // The control: the flag form does run the command, so the fixture is live.
        try plainGit(
            ["commit", "-q", "--allow-empty", "-m", "edit", "--trailer", "Nucleic-Session: h-session-3"],
            in: fixture.repo)
        #expect(pathExists(markerLog))
    }
}

// MARK: - Suite 2: the trunk's own prune (needs R6, then D)

@Suite("nvrsion ensureTrunk prunes its own registration only (part H; needs R6 and D)")
struct NvrsionEnsureTrunkPruneTests {
}

// MARK: - Suite 3: land and recover through the checked index (needs K0, R6 and D)

@Suite("nvrsion land and recover through the checked index (part H; needs K0, R6 and D)")
struct NvrsionCheckedIndexTests {
    @Test func landRefusesIndexEntryOutsideWorkTree() async throws {
        let fixture = try TrunkFixture()
        defer { fixture.remove() }
        let trunk = NvrsionTrunk()
        try await HostGitTrust.$override.withValue(fixture.trust) {
            try await trunk.ensureTrunk(
                root: fixture.repo, trunkPath: fixture.trunkPath, trunkBranch: fixture.trunkBranch, base: "main")
        }
        let trunkPath = fixture.trunkPath
        let head = try plainGit(["rev-parse", "HEAD"], in: trunkPath)
        // A file outside the work tree, and an index entry under the spec `a/foo` (a directory) that climbs to it.
        let secret = try fixture.writeOutsideFile()
        let blob = try plainGit(["hash-object", secret], in: trunkPath)
        let index = try renameIndexEntry(in: trunkPath, to: TrunkFixture.outsideEntry)
        try writeFile("a/foo/edit.txt", "the agent's edit\n", in: trunkPath)
        let indexBefore = try Data(contentsOf: URL(fileURLWithPath: index))

        let capture = HostGitLogCapture()
        let result = await HostGitTrust.$override.withValue(fixture.trust) {
            await HostGitNotices.$testCapture.withValue(capture) {
                await trunk.land(
                    trunkPath: trunkPath, session: SessionID.generate(), paths: ["a/foo"], message: "edit a/foo")
            }
        }

        guard case .failed = result else {
            Issue.record("expected a refusal, got \(result)")
            return
        }
        // Nothing hashed from outside, nothing committed, the real index untouched, no lock left, the name never logged.
        #expect(try plainRun(["cat-file", "-e", blob], in: trunkPath).status != 0)
        #expect(try plainGit(["rev-parse", "HEAD"], in: trunkPath) == head)
        #expect(try Data(contentsOf: URL(fileURLWithPath: index)) == indexBefore)
        #expect(!pathExists(index + ".lock"))
        #expect(capture.lines.contains {
            $0.line.hasPrefix("hostgit.index.refused repo=") && $0.line.hasSuffix(" reason=entry-name")
        })
        #expect(!capture.lines.contains { $0.line.contains("secret") })
    }
}

// MARK: - Helpers (private to this file)

/// A throwaway repository `<scratch>/repo` on `main` with one commit, under a canonical temporary directory.
private struct PlainRepo {
    let scratch: String
    let repo: String

    init() throws {
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("h-nvrsion-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        scratch = canonicalPath(raw)
        repo = scratch + "/repo"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try plainGit(["init", "-q", "-b", "main"], in: repo)
        try plainGit(["config", "user.name", "H Test"], in: repo)
        try plainGit(["config", "user.email", "test@nucleic.invalid"], in: repo)
        try plainGit(["config", "commit.gpgsign", "false"], in: repo)
        try writeFile("README.md", "# part H\n", in: repo)
        try plainGit(["add", "-A"], in: repo)
        try plainGit(["commit", "-q", "-m", "initial"], in: repo)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: scratch)
    }
}

/// A `PlainRepo` with nvrsion's trunk at `<repo>/.nucleic/trunk` (not yet added) and a trust snapshot with no
/// agent-writable root, so the repository is located without being recorded.
private struct TrunkFixture {
    /// From the trunk's work tree, `a/foo/../..` is the trunk and three more `..` reach `<scratch>`.
    static let outsideEntry = "a/foo/../../../../../secret/id_key"

    let plain: PlainRepo
    let trunkBranch = "nucleic/trunk"
    let trust = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])

    init() throws {
        plain = try PlainRepo()
        try FileManager.default.createDirectory(atPath: plain.repo + "/.nucleic", withIntermediateDirectories: true)
    }

    var scratch: String { plain.scratch }
    var repo: String { plain.repo }
    var trunkPath: String { plain.repo + "/.nucleic/trunk" }

    /// `<scratch>/secret/id_key`, the file `outsideEntry` names; returns its path.
    func writeOutsideFile() throws -> String {
        try writeFile("secret/id_key", "OUTSIDE-MARKER-1\n", in: scratch)
        return scratch + "/secret/id_key"
    }

    func remove() { plain.remove() }
}

private struct PlainGitFailure: Error, CustomStringConvertible {
    let description: String
}

private struct PlainGitResult {
    let status: Int32
    let output: String
    let errors: String
}

/// `realpath` (the resolver's canonical form; Foundation's `resolvingSymlinksInPath` drops `/private` on macOS).
private func canonicalPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

private func pathExists(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0
}

private func writeFile(_ relative: String, _ contents: String, in directory: String) throws {
    let url = URL(fileURLWithPath: directory + "/" + relative)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(contents.utf8).write(to: url)
}

/// An executable that appends `word` to `log` and prints nothing.
private func writeMarker(named name: String, appending word: String, to log: String, in directory: String) throws
    -> String
{
    let path = directory + "/" + name
    try Data("#!/bin/sh\necho \(word) >> '\(log)'\n".utf8).write(to: URL(fileURLWithPath: path))
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return path
}

/// The admin directory a linked worktree's `.git` file names.
private func adminDirectory(ofWorktree workTree: String) throws -> String {
    let pointer = try String(contentsOfFile: workTree + "/.git", encoding: .utf8)
    guard let line = pointer.split(separator: "\n").first, line.hasPrefix("gitdir: ") else {
        throw PlainGitFailure(description: "no gitdir pointer in \(workTree)/.git")
    }
    let target = String(line.dropFirst("gitdir: ".count))
    return target.hasPrefix("/") ? target : canonicalPath(workTree + "/" + target)
}

/// The second critic's fixture: a placeholder of the same length as `name` is staged with plain git under the
/// linked worktree `workTree`, its entry renamed to `name` in the index file, and the trailer fixed. The placeholder
/// file is then removed. Returns the index file's path.
private func renameIndexEntry(in workTree: String, to name: String) throws -> String {
    let prefix = "a/foo/"
    let placeholder = prefix + String(repeating: "p", count: name.utf8.count - prefix.utf8.count)
    try writeFile(placeholder, "placeholder\n", in: workTree)
    try plainGit(["add", "--", placeholder], in: workTree)
    try FileManager.default.removeItem(atPath: workTree + "/" + placeholder)
    let index = try adminDirectory(ofWorktree: workTree) + "/index"
    let url = URL(fileURLWithPath: index)
    let original = [UInt8](try Data(contentsOf: url))
    let needle = Array(placeholder.utf8)
    guard original.count >= needle.count,
          let start = (0...(original.count - needle.count)).first(where: {
              original[$0..<($0 + needle.count)].elementsEqual(needle)
          })
    else {
        throw PlainGitFailure(description: "placeholder not found in the index")
    }
    var bytes = original
    bytes.replaceSubrange(start..<(start + needle.count), with: Array(name.utf8))
    let body = Array(bytes.dropLast(20))
    bytes = body + Array(Insecure.SHA1.hash(data: body))
    try Data(bytes).write(to: url)
    return index
}

/// Real git, outside the app's runner: no user or system config, no prompt.
private func plainRun(_ arguments: [String], in directory: String) throws -> PlainGitResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git"] + arguments
    process.currentDirectoryURL = URL(fileURLWithPath: directory)
    var environment = ProcessInfo.processInfo.environment
    for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY"] {
        environment.removeValue(forKey: key)
    }
    environment["GIT_CONFIG_NOSYSTEM"] = "1"
    environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
    environment["GIT_TERMINAL_PROMPT"] = "0"
    process.environment = environment
    let output = FileManager.default.temporaryDirectory.appendingPathComponent("h-git-\(UUID().uuidString)")
    let errors = FileManager.default.temporaryDirectory.appendingPathComponent("h-git-\(UUID().uuidString)")
    FileManager.default.createFile(atPath: output.path, contents: nil)
    FileManager.default.createFile(atPath: errors.path, contents: nil)
    defer {
        try? FileManager.default.removeItem(at: output)
        try? FileManager.default.removeItem(at: errors)
    }
    let outputHandle = try FileHandle(forWritingTo: output)
    let errorHandle = try FileHandle(forWritingTo: errors)
    process.standardOutput = outputHandle
    process.standardError = errorHandle
    process.standardInput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    try outputHandle.close()
    try errorHandle.close()
    return PlainGitResult(
        status: process.terminationStatus,
        output: (try? String(contentsOf: output, encoding: .utf8)) ?? "",
        errors: (try? String(contentsOf: errors, encoding: .utf8)) ?? "")
}

/// `plainRun`'s output exactly as git wrote it; throws on a non-zero exit.
private func plainGitRaw(_ arguments: [String], in directory: String) throws -> String {
    let result = try plainRun(arguments, in: directory)
    guard result.status == 0 else {
        throw PlainGitFailure(description: "git \(arguments.joined(separator: " ")): \(result.errors)")
    }
    return result.output
}

/// `plainGitRaw`, trimmed of surrounding whitespace and newlines.
@discardableResult
private func plainGit(_ arguments: [String], in directory: String) throws -> String {
    try plainGitRaw(arguments, in: directory).trimmingCharacters(in: .whitespacesAndNewlines)
}
#endif
