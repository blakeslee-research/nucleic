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

// Part C of slice H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.4 and 5.3 C; H3-D16, H3-D21, H3-D38,
// H3-D54): which git runs, its version and PATH. Fake `git` programs are shell scripts in temporary directories; each test's
// paths are its own, so the process-wide version cache keeps them apart. The suite reaches part A's types and part C's own
// code only.

#if !os(Windows)
@Suite("Host git executables")
struct HostGitExecutablesTests {
    @Test func relativeAndAgentRootPathEntriesDropped() throws {
        let folder = try ScratchFolder()
        defer { folder.remove() }
        let first = try folder.directory("first")
        let second = try folder.directory("second")
        let control = try folder.directory("control")
        let controlBin = try folder.directory("control/bin")
        let link = folder.path + "/link-into-control"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: controlBin)
        let trust = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [canonical(control)],
                                         exemptCommonDirectories: [])
        let path = ["node_modules/.bin", "", ".", first, controlBin, first + "/", link, second, "/nucleic-tests/missing",
                    first + "/../first", canonical(controlBin) + "/x/.."].joined(separator: ":")

        #expect(HostGitExecutables.filteredSearchPath(path, trust: trust) == [first, second])
        #expect(HostGitExecutables.filteredSearchPath(nil, trust: trust).isEmpty)
        #expect(HostGitExecutables.filteredSearchPath("", trust: trust).isEmpty)
    }

    @Test func gitResolvedToAbsoluteRealpath() async throws {
        let folder = try ScratchFolder()
        defer { folder.remove() }
        let control = try folder.directory("control")
        let inRoot = try folder.directory("control/bin")
        let notExecutable = try folder.directory("plain")
        let asDirectory = try folder.directory("dir")
        let real = try folder.directory("real")
        let linked = try folder.directory("linked")
        try folder.script(inRoot + "/git", "#!/bin/sh\necho 'git version 2.47.1'\n")
        try folder.write(notExecutable + "/git", "not a program\n")
        try FileManager.default.createDirectory(atPath: asDirectory + "/git", withIntermediateDirectories: true)
        try folder.script(real + "/git-2.47", "#!/bin/sh\necho 'git version 2.47.1'\n")
        try FileManager.default.createSymbolicLink(atPath: linked + "/git", withDestinationPath: real + "/git-2.47")
        let trust = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [canonical(control)],
                                         exemptCommonDirectories: [])
        let searchPath = [inRoot, notExecutable, asDirectory, linked]

        let located = HostGitExecutables.locate("git", in: searchPath, trust: trust)
        #expect(located == canonical(real + "/git-2.47"))
        #expect(HostGitExecutables.locate("git", in: [inRoot], trust: trust) == nil)
        #expect(HostGitExecutables.locate("../git", in: searchPath, trust: trust) == nil)

        // Which file runs does not depend on the version probe finishing inside its 10-second bound (a fake `git` is a
        // `/bin/sh` script, about 0.55 s to start on an idle Mac and once 10 s under another build's load); parsing the
        // probe's output is the subject of `versionProbedOncePerIdentityAndAgainAfterChange` and
        // `unparseableVersionTreatedAsAboveCeiling`. A probe that timed out is recorded like one that did not parse, so
        // the same file is returned again, with the same version, from the cache.
        let executable = try #require(await HostGitExecutables.git(searchPath: searchPath, trust: trust))
        #expect(executable.path == canonical(real + "/git-2.47"))
        let again = try #require(await HostGitExecutables.git(searchPath: searchPath, trust: trust))
        #expect(again == executable)
    }

    @Test func versionProbedOncePerIdentityAndAgainAfterChange() async throws {
        let folder = try ScratchFolder()
        defer { folder.remove() }
        let bin = try folder.directory("bin")
        let probes = folder.path + "/probes.log"
        try folder.script(bin + "/git", "#!/bin/sh\necho probe >> '\(probes)'\necho 'git version 2.47.1'\n")
        let trust = emptyTrust()
        let capture = HostGitLogCapture()

        try await HostGitNotices.$testCapture.withValue(capture) {
            let first = try #require(await HostGitExecutables.git(searchPath: [bin], trust: trust))
            let second = try #require(await HostGitExecutables.git(searchPath: [bin], trust: trust))
            #expect(first == second)
            #expect(folder.lines(probes).count == 1)

            // A new modification time is a new identity (a Homebrew upgrade), seen at the next call.
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)],
                                                  ofItemAtPath: bin + "/git")
            let third = try #require(await HostGitExecutables.git(searchPath: [bin], trust: trust))
            #expect(third.version == HostGitVersion(major: 2, minor: 47, patch: 1))
            #expect(folder.lines(probes).count == 2)
        }
        // LOG1 once per identity.
        let lines = capture.lines.filter { $0.line.hasPrefix("hostgit.executable ") }
        #expect(lines.count == 2)
        #expect(lines.first?.line == "hostgit.executable runner=app kind=other version=2.47.1 ceiling=within hooks=none")
        #expect(lines.first?.level == "info")
    }

    @Test func unparseableVersionTreatedAsAboveCeiling() async throws {
        let folder = try ScratchFolder()
        defer { folder.remove() }
        let bin = try folder.directory("bin")
        try folder.script(bin + "/git", "#!/bin/sh\necho 'this is not a version'\n")
        let capture = HostGitLogCapture()

        let executable = try await HostGitNotices.$testCapture.withValue(capture) {
            try #require(await HostGitExecutables.git(searchPath: [bin], trust: emptyTrust()))
        }
        #expect(executable.version == nil)
        #expect(executable.hookPolicy == .pinEventSwitches)
        #expect(capture.lines.map { $0.line }
            == ["hostgit.executable runner=app kind=other version=unknown ceiling=above hooks=pinned"])

        // Nothing is refused, and row b is emitted.
        for call in [["commit", "-m", "x"], ["merge", "topic"], ["status"], ["push", "origin", "main"]] {
            let request = HostGitSpawnRequest(
                executable: executable, isGit: true, arguments: call, callerEnvironment: [:], inheritedEnvironment: [:],
                cwd: "/nucleic-tests/project", location: HostGitLocation(
                    workTree: "/nucleic-tests/project", gitDirectory: "/nucleic-tests/project/.git",
                    commonDirectory: "/nucleic-tests/project/.git", isLinkedWorktree: false),
                profileKind: .appOwned, readLocation: HostGitReadLocation(
                    commonDirectory: "/nucleic-tests/data/s", globalConfigPath: "/nucleic-tests/data/s/global",
                    requiredFilters: [], isPartialClone: false, partialCloneFetchMatchesPlainGit: true,
                    stagingUnavailable: nil),
                noLocationGlobalConfigPath: "/nucleic-tests/data/global", userPrograms: .none, gitLFSPath: nil,
                policy: .standard, trust: emptyTrust(), extraPins: [], keepsRepositoryPrograms: false)
            let command = try HostGitHardening.prepare(request).get()
            let hookPins = command.arguments.filter { $0.hasPrefix("hook.") && $0.hasSuffix(".enabled=false") }
            #expect(hookPins.count == HostGitHardening.hookEvents.count, "\(call)")
        }
    }

    @Test func probeRunsInEmptyDirectory() async throws {
        let folder = try ScratchFolder()
        defer { folder.remove() }
        let bin = try folder.directory("bin")
        let report = folder.path + "/report.txt"
        let environment = folder.path + "/environment.txt"
        // `env` by its absolute path: the probe's PATH is `bin` alone, where a bare `env` is not found (`pwd` is a builtin).
        try folder.script(bin + "/git", "#!/bin/sh\npwd -P > '\(report)'\n/usr/bin/env > '\(environment)'\n"
            + "echo 'git version 2.50.1'\n")

        _ = await HostGitExecutables.git(searchPath: [bin], trust: emptyTrust())
        let empty = try HostGitExecutables.emptyWorkingDirectory()
        #expect(folder.lines(report) == [empty])
        let variables = Set(folder.lines(environment))
        #expect(variables.contains("GIT_CONFIG_NOSYSTEM=1"))
        #expect(variables.contains("GIT_CONFIG_GLOBAL=/dev/null"))
        #expect(variables.contains("PATH=\(bin)"))
        #expect(!variables.contains { $0.hasPrefix("GIT_DIR=") || $0.hasPrefix("GIT_WORK_TREE=") })

        // The directory itself: app-owned, mode 0700, empty, and the same at every call.
        #expect(empty.hasSuffix("/nucleic-hostgit-empty"))
        let attributes = try FileManager.default.attributesOfItem(atPath: empty)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect(try FileManager.default.contentsOfDirectory(atPath: empty).isEmpty)
        #expect(try HostGitExecutables.emptyWorkingDirectory() == empty)
    }

    #if os(macOS) && DEBUG
    @Test func appleShimResolvedThroughXcrun() async throws {
        let folder = try ScratchFolder()
        defer { folder.remove() }
        let shimBin = try folder.directory("usr-bin")
        let real = try folder.directory("developer-a/usr/bin")
        let calls = folder.path + "/xcrun.log"
        let shimRuns = folder.path + "/shim.log"
        try folder.script(shimBin + "/git", "#!/bin/sh\necho shim >> '\(shimRuns)'\necho 'git version 2.39.5'\n")
        try folder.script(real + "/git", "#!/bin/sh\necho 'git version 2.50.1 (Apple Git-155)'\n")
        let xcrun = folder.path + "/xcrun"
        try folder.script(xcrun, "#!/bin/sh\necho \"$*\" >> '\(calls)'\necho '\(canonical(real + "/git"))'\n")
        let selection = folder.path + "/xcode_select_link"
        try FileManager.default.createSymbolicLink(atPath: selection, withDestinationPath: "/Applications/Xcode-A.app")
        let paths = HostGitAppleShimPaths(shim: shimBin + "/git", xcrun: xcrun, selectionLink: selection)

        try await HostGitExecutables.$testAppleShim.withValue(paths) {
            let first = try #require(await HostGitExecutables.git(searchPath: [shimBin], trust: emptyTrust()))
            #expect(first.path == canonical(real + "/git"))
            #expect(first.version == HostGitVersion(major: 2, minor: 50, patch: 1))
            _ = await HostGitExecutables.git(searchPath: [shimBin], trust: emptyTrust())
            #expect(folder.lines(calls) == ["--find git"])

            // `xcode-select -s` rewrites the link: the lookup runs again.
            try FileManager.default.removeItem(atPath: selection)
            try FileManager.default.createSymbolicLink(atPath: selection, withDestinationPath: "/Applications/Xcode-B.app")
            _ = await HostGitExecutables.git(searchPath: [shimBin], trust: emptyTrust())
            #expect(folder.lines(calls).count == 2)
        }
        // The shim itself is never probed or spawned.
        #expect(folder.lines(shimRuns).isEmpty)
    }
    #endif
}

// MARK: - Helpers (private to this file)

private func emptyTrust() -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])
}

private func canonical(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// A temporary directory, removed by `remove()`.
private struct ScratchFolder {
    let path: String

    init() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hostgit-executables-\(UUID().uuidString)")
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

    func remove() {
        try? FileManager.default.removeItem(atPath: path)
    }
}
#endif
