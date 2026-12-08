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

    #if os(macOS) && DEBUG
    #endif
}

// MARK: - Helpers (private to this file)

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
