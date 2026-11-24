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

    /// The reserved slot is real, not defensive padding: a *bare* executable name is run through
    /// `/usr/bin/env`, which spends one of the 4096 on the executable itself. So `maxArguments`
    /// args launch and one more does not — the off-by-one every batching caller depends on.
    @Test func theReservedEnvSlotIsExact() async throws {
        // The git batching budget names its two constants: the env slot and the host-git prefix.
        #expect(GitRunner.maxArguments == maxSpawnArguments - 1 - HostGitHardening.maxPrefixCount)
        let runner = GitRunner(executable: "echo")

        let atBudget = try await runner.run(Array(repeating: "x", count: budget), in: "/tmp")
        #expect(atBudget.ok)

        do {
            _ = try await runner.run(Array(repeating: "x", count: budget + 1), in: "/tmp")
            Issue.record("one argument past the budget must throw")
        } catch let GitError.spawnFailed(message) {
            #expect(message.contains("too many arguments"))
        }
    }

    @Test func runRedirectedIsGuardedToo() async {
        do {
            _ = try await GitRunner(executable: "/bin/echo").runRedirected(
                Array(repeating: "x", count: maxSpawnArguments + 1), in: "/tmp")
            Issue.record("an over-limit argv must throw, not return")
        } catch let GitError.spawnFailed(message) {
            #expect(message.contains("too many arguments"))
        } catch {
            Issue.record("expected GitError.spawnFailed, got \(error)")
        }
    }

    /// The agent/build spawn path (`ChildProcess`) carries the same guard: it is the same
    /// `NSTask`, and an uncaught raise there kills the app just as dead.
    @Test func processHostIsGuardedToo() async {
        let spec = ProcessSpec(
            executable: "/bin/echo",
            args: Array(repeating: "x", count: maxSpawnArguments + 1),
            cwd: "/tmp")
        do {
            _ = try await ProcessHost().launch(spec)
            Issue.record("an over-limit argv must throw, not return")
        } catch let BackendError.spawnFailed(message) {
            #expect(message.contains("too many arguments"))
        } catch {
            Issue.record("expected BackendError.spawnFailed, got \(error)")
        }
    }
}

@Suite("Spawn argument ceiling — batching")
struct SpliceBatchingTests {
    @Test func batchesFitBesideTheLeadingArguments() {
        let leading = 6
        let room = GitRunner.maxArguments - leading

        #expect(GitRunner.batches([], leading: leading).isEmpty)
        #expect(GitRunner.batches(["a", "b"], leading: leading) == [["a", "b"]])

        // Exactly full: still one invocation.
        let exact = (0..<room).map(String.init)
        #expect(GitRunner.batches(exact, leading: leading).count == 1)

        // One past: splits, every batch fits, and nothing is lost or reordered.
        let over = (0..<(room + 1)).map(String.init)
        let split = GitRunner.batches(over, leading: leading)
        #expect(split.count == 2)
        #expect(split.allSatisfy { $0.count + leading <= GitRunner.maxArguments })
        #expect(split.flatMap { $0 } == over)
    }

    /// A spliced run is transparent: the caller sees one result whose stdout is what the single
    /// (impossible) invocation would have produced.
    @Test func runSplicedConcatenatesEveryBatchInOrder() async throws {
        let items = (0..<(GitRunner.maxArguments + 250)).map { "item\($0)" }
        // Plain `echo`, so each batch ends its own line and the boundary stays visible instead
        // of gluing two items into one token. The marker is a stand-in for real leading
        // arguments (`ls-tree -z HEAD --`): it must be re-sent with *every* batch, not just the
        // first, or the later invocations would be a different command.
        let result = try await GitRunner(executable: "/bin/echo").runSpliced(
            ["marker"], items, in: "/tmp")
        #expect(result.ok)

        let expected = GitRunner.batches(items, leading: 1).flatMap { ["marker"] + $0 }
        #expect(expected.count > items.count + 1)  // i.e. it really did split
        #expect(result.stdout.split(whereSeparator: \.isWhitespace).map(String.init) == expected)
    }

    /// Empty input must still run the command once: for most git verbs an absent pathspec means
    /// "everything", so silently skipping the call would change the answer rather than the shape.
    @Test func emptyItemsStillRunTheCommandOnce() async throws {
        let result = try await GitRunner(executable: "/bin/echo").runSpliced(
            ["-n", "ran"], [], in: "/tmp")
        #expect(result.stdout == "ran")
    }
}

@Suite("Spawn argument ceiling — real git over an oversized path set")
struct OversizedPathSetTests {
    /// How many paths to build: comfortably past the ceiling, so the splice must produce more
    /// than one invocation.
    private static let fileCount = GitRunner.maxArguments + 120

    /// End-to-end cover for the exact command in the crash report — `git ls-tree -- <paths>`
    /// carrying a holder's whole lock set (`GitWorktreeManager.blobSHAs`). Every path must come
    /// back, from across the batch boundary.
    @Test func lsTreeOverEveryPathReturnsThemAll() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }

        var paths: [String] = []
        for index in 0..<Self.fileCount {
            let path = "many/f\(index).txt"
            try repo.write(path, "\(index)\n")
            paths.append(path)
        }
        _ = try await repo.run(["add", "-A"])
        _ = try await repo.run(["commit", "-m", "many"])

        let out = try await GitRunner().checkedSpliced(
            ["-c", "core.quotePath=false", "ls-tree", "-z", "HEAD", "--"], paths, in: repo.root)
        let listed = out.split(separator: "\0").compactMap {
            $0.split(separator: "\t", maxSplits: 1).last.map(String.init)
        }
        #expect(Set(listed) == Set(paths))
    }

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
