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

// Round 6f, writer W2 (integration 5a open item c, cause 1; H3-D138): the git lookups are single-flight. Three cold
// lookups started together run one `git version` probe (and, on macOS behind the Apple shim, one `xcrun --find git`);
// before, each ran its own, and with the global dispatch pool busy each could pass its 10 s bound. Every stand-in
// program here is a temporary script; each test uses its own folder, so its file identity and xcrun key are new to the
// process-wide caches.

#if !os(Windows)
@Suite("Round 6f: host git lookups are single-flight")
struct HostGitExecutablesRoundSixFTests {
    init() { TestProcessGuards.install() }

    /// Three concurrent lookups of one cold git (its `version` sleeps 1 s and logs each run) start ONE probe and all get
    /// its version. Fails with the single-flight off (`HostGitExecutableInFlight.versionProbe` running `work()` for every
    /// caller): three runs. Protects `HostGitExecutables.git`.
    @Test func threeColdVersionProbesRunOneGit() async throws {
        let folder = try R6FScratch()
        defer { folder.remove() }
        let bin = try folder.directory("bin")
        let runs = folder.path + "/version.log"
        // The probe's PATH is `bin` alone: programs by absolute path.
        // Round 6g (review RB, RB-T2): 3 s, so the three lookups overlap even on a loaded runner.
        try folder.script(bin + "/git", "#!/bin/sh\nif [ \"$1\" = version ]; then echo run >> '\(runs)'; /bin/sleep 3; "
            + "echo 'git version 2.50.1'; fi\n")
        let versions = await withTaskGroup(of: HostGitVersion?.self) { group in
            for _ in 0..<3 {
                group.addTask { await HostGitExecutables.git(searchPath: [bin], trust: r6fNoRoots())?.version }
            }
            var found: [HostGitVersion?] = []
            for await version in group { found.append(version) }
            return found
        }
        let expected: HostGitVersion? = HostGitVersion(major: 2, minor: 50, patch: 1)
        #expect(versions == [expected, expected, expected])
        #expect(folder.lines(runs).count == 1)
        // Afterwards the identity is cached: no further run.
        _ = await HostGitExecutables.git(searchPath: [bin], trust: r6fNoRoots())
        #expect(folder.lines(runs).count == 1)
    }

    #if os(macOS) && DEBUG
    /// Behind the Apple shim (DEBUG `testAppleShim`), three concurrent cold lookups run ONE `xcrun --find git` (the
    /// stand-in sleeps 1 s and logs each run) and all get the real git. Fails with the single-flight off
    /// (`HostGitExecutableInFlight.xcrunLookup` running `work()` for every caller): three runs. Protects
    /// `HostGitExecutables.resolveThroughXcrun`.
    @Test func threeColdLookupsRunOneXcrun() async throws {
        let folder = try R6FScratch()
        defer { folder.remove() }
        let shimBin = try folder.directory("usr-bin")
        let real = try folder.directory("developer/usr/bin")
        let calls = folder.path + "/xcrun.log"
        try folder.script(shimBin + "/git", "#!/bin/sh\necho 'git version 2.39.5'\n")
        try folder.script(real + "/git", "#!/bin/sh\necho 'git version 2.50.1 (Apple Git-155)'\n")
        let resolved = R6FScratch.canonical(real + "/git")
        let xcrun = folder.path + "/xcrun"
        // Round 6g (review RB, RB-T2): 3 s, so the three lookups overlap even on a loaded runner.
        try folder.script(xcrun, "#!/bin/sh\necho \"$*\" >> '\(calls)'\n/bin/sleep 3\necho '\(resolved)'\n")
        let selection = folder.path + "/xcode_select_link"
        try FileManager.default.createSymbolicLink(atPath: selection, withDestinationPath: "/Applications/Xcode-W2.app")
        let paths = HostGitAppleShimPaths(shim: shimBin + "/git", xcrun: xcrun, selectionLink: selection)

        let found = await HostGitExecutables.$testAppleShim.withValue(paths) {
            await withTaskGroup(of: String?.self) { group in
                for _ in 0..<3 {
                    group.addTask { await HostGitExecutables.git(searchPath: [shimBin], trust: r6fNoRoots())?.path }
                }
                var paths: [String?] = []
                for await path in group { paths.append(path) }
                return paths
            }
        }
        #expect(found == [resolved, resolved, resolved])
        #expect(folder.lines(calls) == ["--find git"])
    }
    #endif
}

// MARK: - Helpers (this file only)

private func r6fNoRoots() -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])
}

/// A temporary folder, removed by `remove()`.
private struct R6FScratch {
    let path: String

    init() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hostgit-6f-exec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        path = R6FScratch.canonical(url.path)
    }

    func directory(_ relative: String) throws -> String {
        let directory = path + "/" + relative
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        return directory
    }

    func script(_ file: String, _ contents: String) throws {
        try Data(contents.utf8).write(to: URL(fileURLWithPath: file))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file)
    }

    func lines(_ file: String) -> [String] {
        guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: path)
    }

    static func canonical(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
#endif
