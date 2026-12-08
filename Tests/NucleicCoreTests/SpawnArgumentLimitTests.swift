import Foundation
import Testing

@testable import NucleicCore

/// Regression cover for the nucleic-canary 0.7.1 crash (2026-08-29): a `git` spawned with more
/// than 4096 arguments didn't fail its call — Darwin's `NSTask` reports that overflow by *raising*
/// an Objective-C exception, which unwinds straight through the Swift `do`/`catch` in
/// `GitRunner.spawn` into libdispatch and `abort()`s the process.
///
/// Every test in the first suite would therefore have killed the whole test run before the fix,
/// not merely failed. `executable` is injectable, so none of them needs git.
@Suite("Spawn argument ceiling — over-limit argv fails the call, never the process")
struct SpawnArgumentLimitTests {
    /// The budget one pass-through invocation carries, reserving the `/usr/bin/env` slot a bare
    /// executable name spends on itself. `echo` is not git, so the host-git prefix is not spent
    /// (plan section 3.1 step 2): its ceiling is `maxSpawnArguments` less that one slot.
    private var budget: Int { maxSpawnArguments - 1 }

    @Test func overTheCeilingThrowsInsteadOfAborting() async {
        // Absolute path ⇒ spawned directly, so the whole ceiling is available to `args`.
        let runner = GitRunner(executable: "/bin/echo")
        do {
            _ = try await runner.run(
                Array(repeating: "x", count: maxSpawnArguments + 1), in: "/tmp")
            Issue.record("an over-limit argv must throw, not return")
        } catch let GitError.spawnFailed(message) {
            #expect(message.contains("too many arguments"))
            #expect(message.contains("\(maxSpawnArguments + 1)"))
        } catch {
            Issue.record("expected GitError.spawnFailed, got \(error)")
        }
    }

}

@Suite("Spawn argument ceiling — batching")
struct SpliceBatchingTests {
}

@Suite("Spawn argument ceiling — real git over an oversized path set")
struct OversizedPathSetTests {
    /// How many paths to build: comfortably past the ceiling, so the splice must produce more
    /// than one invocation.
    private static let fileCount = GitRunner.maxArguments + 120

    /// `NvrsionTrunk.land` commits an unbounded edit set as ONE path-scoped commit, so its
    /// pathspecs travel in a file rather than argv. The commit must still be scoped: a sibling's
    /// dirty file present in the same shared trunk must not be swept in.
    @Test func landCommitsAnOversizedEditSetAsOneScopedCommit() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let trunk = NvrsionTrunk()
        let trunkBranch = "nucleic/trunk"
        let trunkPath = repo.project().resolvedTrunkPath
        try await trunk.ensureTrunk(
            root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")

        var paths: [String] = []
        for index in 0..<Self.fileCount {
            let path = "many/f\(index).txt"
            try repo.write(path, "\(index)\n", in: trunkPath)
            paths.append(path)
        }
        // A sibling session's in-flight file, which this land must leave alone.
        try repo.write("sibling.txt", "not mine\n", in: trunkPath)

        let result = await trunk.land(
            trunkPath: trunkPath, session: .generate(), paths: paths, message: "many")
        guard case .landed = result else {
            Issue.record("expected .landed, got \(result)")
            return
        }

        let committed = try await repo.run(
            ["show", "--name-only", "--format=", "HEAD"], in: trunkPath)
        let names = Set(committed.stdout.split(separator: "\n").map(String.init))
        #expect(names == Set(paths))
        #expect(!names.contains("sibling.txt"))
    }
}
