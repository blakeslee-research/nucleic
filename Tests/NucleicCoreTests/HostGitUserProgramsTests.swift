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

// Part C of slice H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.6.5 and 5.3 C; H3-D3, H3-D88): the
// user-program snapshot. The probe is injected: it returns `git config --show-scope --show-origin --includes -z
// --get-regexp` output built here, so no git runs. Each test uses its own cache instance and its own paths. The suite reaches
// part A's types and part C's own code only.

@Suite("Host git user programs")
struct HostGitUserProgramsTests {
    @Test func keepsOnlySystemAndGlobalScopes() {
        // Integration round 5a (class F): the repository's own records carry the origin git prints for the probe's call,
        // `<GIT_COMMON_DIR>/config` and `<GIT_DIR>/config.worktree` (absolute); since round 6e (E1, `parse`) only those two
        // files count as the repository's (an included file's records are dropped), so the old relative `file:.git/config`
        // no longer stood for them.
        let output = [
            record("system", "file:/etc/gitconfig", "credential.helper", "osxkeychain"),
            record("global", "file:/nucleic-tests/home/.gitconfig", "credential.https://example.invalid.helper", "manager"),
            record("local", "file:/nucleic-tests/project/.git/config", "credential.helper", "store"),
            record("worktree", "file:/nucleic-tests/project/.git/config.worktree", "core.sshcommand", "ssh -i /nucleic-tests/agent-key"),
            record("command", "command line:", "credential.helper", "cache"),
            record("global", "file:/nucleic-tests/home/.gitconfig", "core.sshcommand", "ssh -i /nucleic-tests/user-key"),
            record("global", "file:/nucleic-tests/home/.gitconfig", "user.signingkey", "/nucleic-tests/home/.ssh/id.pub"),
            record("global", "file:/nucleic-tests/home/.gitconfig", "gpg.ssh.program", "/nucleic-tests/op-ssh-sign"),
            record("global", "file:/nucleic-tests/home/.gitconfig", "filter.lfs.clean", "git-lfs clean -- %f"),
            record("local", "file:/nucleic-tests/project/.git/config", "filter.lfs.smudge", "/nucleic-tests/agent-lfs"),
            record("global", "file:/nucleic-tests/home/.gitconfig", "core.editor", "vi"),
        ].joined()
        let programs = HostGitUserProgramCache.parse(zOutput: output, location: location(), trust: trust())
        #expect(programs.credentialHelpers == [
            HostGitKeyValue(key: "credential.helper", value: "osxkeychain"),
            HostGitKeyValue(key: "credential.https://example.invalid.helper", value: "manager"),
        ])
        #expect(programs.sshCommand == "ssh -i /nucleic-tests/user-key")
        #expect(programs.signing == [
            HostGitKeyValue(key: "user.signingkey", value: "/nucleic-tests/home/.ssh/id.pub"),
            HostGitKeyValue(key: "gpg.ssh.program", value: "/nucleic-tests/op-ssh-sign"),
        ])
        #expect(programs.lfsFilter == [HostGitKeyValue(key: "filter.lfs.clean", value: "git-lfs clean -- %f")])
        #expect(programs.repositoryDefinesLFS)
        #expect(programs.droppedEntries == 0)
        #expect(!programs.truncated)

        // Without any entry the snapshot is `.none`.
        #expect(HostGitUserProgramCache.parse(zOutput: "", location: location(), trust: trust()) == .none)
    }

    @Test func valuelessEntryKeptAsNil() {
        let output = [
            record("global", "file:/nucleic-tests/home/.gitconfig", "commit.gpgsign", nil),
            record("global", "file:/nucleic-tests/home/.gitconfig", "tag.gpgsign", ""),
        ].joined()
        let programs = HostGitUserProgramCache.parse(zOutput: output, location: location(), trust: trust())
        #expect(programs.signing == [
            HostGitKeyValue(key: "commit.gpgsign", value: nil), HostGitKeyValue(key: "tag.gpgsign", value: ""),
        ])
    }

    @Test func dropsEntriesFromAgentWritableFiles() async throws {
        let output = [
            // A global include into the control base (an agent-writable root).
            record("global", "file:/nucleic-tests/control/project/evil.gitconfig", "credential.helper", "!evil"),
            // Inside the repository's common directory and its work tree.
            record("global", "file:/nucleic-tests/project/.git/included", "core.sshcommand", "evil"),
            record("global", "file:/nucleic-tests/project/tools/included", "gpg.program", "evil"),
            // Not an absolute file.
            record("global", "file:relative/included", "filter.lfs.clean", "evil"),
            record("global", "blob:HEAD:.gitconfig", "credential.helper", "evil"),
            // The user's own.
            record("global", "file:/nucleic-tests/home/.gitconfig", "credential.helper", "osxkeychain"),
        ].joined()
        let programs = HostGitUserProgramCache.parse(zOutput: output, location: location(), trust: trust())
        #expect(programs.credentialHelpers == [HostGitKeyValue(key: "credential.helper", value: "osxkeychain")])
        #expect(programs.sshCommand == nil)
        #expect(programs.signing.isEmpty)
        #expect(programs.lfsFilter.isEmpty)
        #expect(programs.droppedEntries == 5)

        #if !os(Windows)
        // An include whose path is outside every root but resolves (through a link) into one is dropped by the cache.
        let folder = try Scratch()
        defer { folder.remove() }
        let control = try folder.directory("control")
        try folder.write(control + "/evil.gitconfig", "[credential]\n\thelper = !evil\n")
        let link = folder.path + "/looks-like-home.gitconfig"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: control + "/evil.gitconfig")
        let linked = record("global", "file:" + link, "credential.helper", "!evil")
        // Roots are canonical (on macOS the temporary directory lies behind `/var`, a link to `/private/var`).
        let rootedTrust = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [canonicalPath(control)],
                                               exemptCommonDirectories: [])
        let place = HostGitLocation(workTree: folder.path + "/project", gitDirectory: folder.path + "/project/.git",
                                    commonDirectory: folder.path + "/project/.git", isLinkedWorktree: false)
        let cached = await HostGitUserProgramCache().programs(location: place, trust: rootedTrust) { _, _ in linked }
        #expect(cached.credentialHelpers.isEmpty)
        #expect(cached.droppedEntries == 1)
        #endif
    }

    @Test func capsAndTruncation() {
        var records = (0..<12).map {
            record("global", "file:/nucleic-tests/home/.gitconfig", "credential.https://host\($0).invalid.helper", "h\($0)")
        }
        let lfsKeys = ["filter.lfs.clean", "filter.lfs.smudge", "filter.lfs.process", "filter.lfs.required"]
        records += (0..<20).map { record("global", "file:/nucleic-tests/home/.gitconfig", lfsKeys[$0 % 4], "v\($0)") }
        let programs = HostGitUserProgramCache.parse(zOutput: records.joined(), location: location(), trust: trust())
        #expect(programs.credentialHelpers.count == HostGitUserProgramCache.maxHelpers)
        #expect(programs.credentialHelpers.last?.value == "h7")
        #expect(programs.lfsFilter.count == HostGitUserProgramCache.maxFilterEntries)
        #expect(programs.truncated)

        let few = HostGitUserProgramCache.parse(zOutput: records.prefix(3).joined(), location: location(), trust: trust())
        #expect(!few.truncated)
        // An incomplete trailing record (output cut short) is ignored.
        let cut = HostGitUserProgramCache.parse(zOutput: records[0] + "global\0file:/nucleic-tests/home/.gitconfig",
                                                location: location(), trust: trust())
        #expect(cut.credentialHelpers.count == 1)
    }

    #if !os(Windows)
    @Test func cacheInvalidatedByGlobalConfigChange() async throws {
        let folder = try Scratch()
        defer { folder.remove() }
        let global = folder.path + "/global.gitconfig"
        try folder.write(global, "[credential]\n\thelper = osxkeychain\n")
        let output = record("global", "file:" + global, "credential.helper", "osxkeychain")
        let probes = Counter()
        let cache = HostGitUserProgramCache()
        let place = HostGitLocation(workTree: folder.path + "/project", gitDirectory: folder.path + "/project/.git",
                                    commonDirectory: folder.path + "/project/.git", isLinkedWorktree: false)
        let probe: @Sendable ([String], String) async throws -> String = { arguments, cwd in
            probes.increment()
            #expect(arguments.prefix(6) == ["config", "--show-scope", "--show-origin", "--includes", "-z", "--get-regexp"])
            #expect(cwd == place.workTree)
            return output
        }

        let first = await cache.programs(location: place, trust: trust(), probe: probe)
        let second = await cache.programs(location: place, trust: trust(), probe: probe)
        #expect(first == second)
        #expect(first.credentialHelpers == [HostGitKeyValue(key: "credential.helper", value: "osxkeychain")])
        #expect(probes.value == 1)

        // The origin file changes size: the snapshot is dropped at once.
        try folder.write(global, "[credential]\n\thelper = osxkeychain\n\thelper = manager\n")
        _ = await cache.programs(location: place, trust: trust(), probe: probe)
        #expect(probes.value == 2)

        // A probe that fails gives no user programs, and is not cached.
        let failing = HostGitUserProgramCache()
        let failures = Counter()
        let broken: @Sendable ([String], String) async throws -> String = { _, _ in
            failures.increment()
            throw CocoaError(.fileReadUnknown)
        }
        // Round 6f (S2-3, class T): a failed probe is `.none` with `probeFailed` set (commit-making calls are refused).
        var unknown = HostGitUserPrograms.none
        unknown.probeFailed = true
        #expect(await failing.programs(location: place, trust: trust(), probe: broken) == unknown)
        #expect(await failing.programs(location: place, trust: trust(), probe: broken) == unknown)
        #expect(failures.value == 2)
    }
    #endif

    #if DEBUG
    @Test func valuesNeverLogged() async {
        let output = [
            record("global", "file:/nucleic-tests/home/.gitconfig", "credential.https://VALUE-MARKER-1@example.invalid.helper",
                   "VALUE-MARKER-2"),
            record("global", "file:/nucleic-tests/home/.gitconfig", "core.sshcommand", "ssh -i VALUE-MARKER-3"),
            record("global", "file:/nucleic-tests/home/.gitconfig", "user.signingkey", "VALUE-MARKER-4"),
            record("global", "file:/nucleic-tests/control/VALUE-MARKER-5", "gpg.program", "VALUE-MARKER-6"),
        ].joined()
        let capture = HostGitLogCapture()
        let place = HostGitLocation(workTree: "/nucleic-tests/values-project", gitDirectory: "/nucleic-tests/values-project/.git",
                                    commonDirectory: "/nucleic-tests/values-project/.git", isLinkedWorktree: false)
        let programs = await HostGitNotices.$testCapture.withValue(capture) {
            await HostGitUserProgramCache().programs(location: place, trust: trust()) { _, _ in output }
        }
        #expect(programs.credentialHelpers.count == 1)
        #expect(programs.droppedEntries == 1)
        let lines = capture.lines.map { $0.line }
        #expect(lines.count == 1)
        #expect(lines.first?.hasPrefix("hostgit.userPrograms repo=") == true)
        #expect(lines.allSatisfy { !$0.contains("VALUE-MARKER") && !$0.contains("example.invalid") })
    }
    #endif
}

// MARK: - Helpers (private to this file)

/// One record of the probe's `-z` output: `<scope>\0<origin>\0<key>[\n<value>]\0`.
private func record(_ scope: String, _ origin: String, _ key: String, _ value: String?) -> String {
    "\(scope)\u{0}\(origin)\u{0}\(key)" + (value.map { "\n" + $0 } ?? "") + "\u{0}"
}

private func location() -> HostGitLocation {
    HostGitLocation(workTree: "/nucleic-tests/project", gitDirectory: "/nucleic-tests/project/.git",
                    commonDirectory: "/nucleic-tests/project/.git", isLinkedWorktree: false)
}

private func trust() -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: ["/nucleic-tests/project/.git"],
                         agentWritableRoots: ["/nucleic-tests/control"], exemptCommonDirectories: [])
}

#if !os(Windows)
private func canonicalPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}
#endif

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// A temporary directory, removed by `remove()`.
private struct Scratch {
    let path: String

    init() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hostgit-programs-\(UUID().uuidString)")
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

    func remove() {
        try? FileManager.default.removeItem(atPath: path)
    }
}

#if !os(Windows)
extension HostGitUserProgramsTests {
    /// Integration round 5a (E12): the listing is kept until a file it depends on changes, and the repository's own
    /// `<C>/config` (and `<G>/config.worktree`) is one of them even when the first listing found no record there: a
    /// repository that gains an LFS filter in its own config after a first call (as `git lfs install --local` writes it)
    /// is seen as defining LFS by the next call, not up to `lifetime` later. Before, only the user's files and the files
    /// that had contributed a record were watched, so the push right after such a change skipped git-lfs.
    @Test func aChangeToTheRepositorysOwnConfigIsSeenByTheNextCall() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let git = try scratch.directory("project/.git")
        let config = git + "/config"
        let output = scratch.path + "/probe-output"
        try scratch.write(config, "[core]\n\tbare = false\n")
        try scratch.write(output, "")
        let here = HostGitLocation(
            workTree: scratch.path + "/project", gitDirectory: git, commonDirectory: git, isLinkedWorktree: false)
        let probe: @Sendable ([String], String) async throws -> String = { _, _ in
            (try? String(contentsOfFile: output, encoding: .utf8)) ?? ""
        }
        let cache = HostGitUserProgramCache()
        let first = await cache.programs(location: here, trust: trust(), probe: probe)
        #expect(!first.repositoryDefinesLFS)
        try scratch.write(config, "[core]\n\tbare = false\n[filter \"lfs\"]\n\tclean = git-lfs clean -- %f\n")
        try scratch.write(output, record("local", "file:" + config, "filter.lfs.clean", "git-lfs clean -- %f"))
        let second = await cache.programs(location: here, trust: trust(), probe: probe)
        #expect(second.repositoryDefinesLFS, "the change to the repository's own config was not seen")
    }
}
#endif
