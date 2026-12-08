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

    #if !os(Windows)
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
}
#endif
