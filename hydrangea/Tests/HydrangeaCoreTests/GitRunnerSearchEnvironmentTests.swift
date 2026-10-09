import Foundation
import Testing

@testable import HydrangeaCore

/// `GitRunner.searchEnvironmentAugmenter`: an embedder (a GUI app with a login-shell PATH) widens
/// where a bare executable name is looked up. The executable here has a name nothing else uses, so
/// installing the hook for the duration of the test cannot change which `git` concurrent tests run.
@Suite(.serialized) struct GitRunnerSearchEnvironmentTests {
    #if !os(Windows)
    @Test func theAugmenterWidensExecutableLookup() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("gitrunner-search-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let name = "hydrangea-test-git-\(UUID().uuidString.prefix(8))"
        let script = directory.appendingPathComponent(name)
        try Data("#!/bin/sh\necho augmented-lookup\n".utf8).write(to: script)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: script.path)
        let runner = GitRunner(executable: name)

        // Not on the PATH as given.
        await #expect(throws: GitError.self) {
            _ = try await runner.run(["--version"], in: directory.path)
        }

        let dir = directory.path
        GitRunner.searchEnvironmentAugmenter = { environment in
            var widened = environment
            widened["PATH"] = [environment["PATH"], dir].compactMap { $0 }.joined(separator: ":")
            return widened
        }
        defer { GitRunner.searchEnvironmentAugmenter = nil }
        let result = try await runner.run(["--version"], in: directory.path)
        #expect(result.ok)
        #expect(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "augmented-lookup")
    }
    #endif
}
