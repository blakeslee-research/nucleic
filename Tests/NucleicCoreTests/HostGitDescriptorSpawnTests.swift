// Round 6e (worker E-fd): git's working directory by held descriptor for the three calls that CREATE at a path (`init`,
// `clone`, `worktree add`) and for the removal of a worktree's folder. In each race test, a folder the app checked is
// replaced by a link to a victim folder after the check and before git runs (the DEBUG hooks
// `GitRunner.HostGitTestHooks.afterSetupCheck`, at the end of the runner's last check before the spawn, and
// `WorktreeFolders.TestHooks.afterFolderCheck`, once the worktree code holds its folders). Nothing may appear in, and
// nothing may disappear from, the victim; the operation either completes in the original folder or is refused. The honest
// cases run each of the four normally, with paths that hold spaces and non-ASCII names, and with a worktree base outside
// the project. Real git through a stand-in that answers `git version` (as the round 6d fixture does). POSIX only.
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

@testable import NucleicCore

@Suite("Round 6e: git started in a held folder")
struct HostGitDescriptorSpawnTests {
    // MARK: init

    /// The `init` folder's parent is swapped for a link to a victim at the runner's LAST check (the second of `run`'s two),
    /// right before git starts. git starts in the held folder by descriptor with `GIT_DIR=.git`, so the repository is made
    /// in the ORIGINAL folder (now renamed), and the victim stays empty. The after-call walk sees that the path no longer
    /// leads there and refuses the result (`setupDestinationReplaced`), as round 6d does. Before this round git was given
    /// `GIT_DIR=<absolute>/.git` and the repository landed in the victim (the round 6d test
    /// `initFolderSwappedDuringTheCallIsReported` asserted exactly that).
    @Test func initFolderSwappedBeforeGitStartsLandsInTheHeldFolder() async throws {
        let f = try EFDFixture()
        defer { f.cleanup() }
        let parent = f.agent + "/p é"
        let folder = parent + "/fresh one"
        let victim = f.scratch + "/victim é"
        for path in [folder, victim + "/fresh one"] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        let counter = f.scratch + "/count-init"
        let swap: @Sendable (String) -> Void = { verb in
            guard verb == "init", nextCall(counter) == 2 else { return }
            try? FileManager.default.moveItem(atPath: parent, toPath: parent + ".moved")
            try? FileManager.default.createSymbolicLink(atPath: parent, withDestinationPath: victim)
        }
        do {
            try await GitRunner.HostGitTestHooks.$afterSetupCheck.withValue(swap) {
                _ = try await f.scope { try await f.runner.run(["init", "-q", "-b", "main"], in: folder) }
            }
            Issue.record("expected the result to be refused: the path no longer leads to the folder git used")
        } catch let refusal as HostGitRefusal {
            guard case .setupDestinationReplaced(.initialise, _, _) = refusal else {
                Issue.record("unexpected refusal \(refusal)")
                return
            }
        }
        #expect(FileManager.default.fileExists(atPath: parent + ".moved/fresh one/.git/HEAD"), "git ran elsewhere")
        #expect(try FileManager.default.contentsOfDirectory(atPath: victim + "/fresh one").isEmpty)
    }

    // MARK: clone

    /// The app's own destination folder is renamed away and a link to a victim put at its name, at the runner's last
    /// check. git clones into the held folder (renamed); the victim stays empty; the after-call check finds that the
    /// destination's name is no longer that folder (`worktree-identity`) and quarantines the would-be repository.
    ///
    /// Round 6f (class T, review RA S1-1, H3-D124; restated by W1): the destination no longer exists while git runs (git
    /// clones into the app's staging folder), so the hook's `mv` finds nothing and its link is planted at the name. The
    /// move into place never replaces an entry: it meets the link, moves nothing, removes the staged clone, and throws M31
    /// (after the call), quarantining the would-be repository. The agent's link is left as it is, the victim stays
    /// empty, nothing appears beside it (round 6e: the clone stayed at `copy.moved`), and the staging folder is empty.
    ///
    /// Round 6g (class T, review RA, RA6f-1; H3-D124 revised): the destination's name is reserved by the app's empty
    /// placeholder before git runs, so the hook's `mv` now moves THAT folder to `copy.moved` and its link takes the name.
    /// The plain rename onto a link fails (`ENOTDIR`): M31 after the call, nothing moved, the staged clone removed. What
    /// the agent renamed is the app's own placeholder: it stays at `copy.moved` (it is no longer at the name the app
    /// holds, so the app does not remove it), EMPTY: no part of the clone is beside the link.
    @Test func cloneDestinationSwappedForALinkLeavesTheVictimEmpty() async throws {
        let f = try EFDFixture()
        defer { f.cleanup() }
        let source = try f.sourceRepository()
        let parent = f.agent + "/clones"
        let victim = f.scratch + "/victim dest"
        for path in [parent, victim] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        let destination = parent + "/copy"
        let counter = f.scratch + "/count-dest"
        let swap: @Sendable (String) -> Void = { verb in
            guard verb == "clone", nextCall(counter) == 2 else { return }
            try? FileManager.default.moveItem(atPath: destination, toPath: parent + "/copy.moved")
            try? FileManager.default.createSymbolicLink(atPath: destination, withDestinationPath: victim)
        }
        do {
            _ = try await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
                try await GitRunner.HostGitTestHooks.$afterSetupCheck.withValue(swap) {
                    try await f.scope { try await f.runner.run(["clone", "-q", source, "copy"], in: parent) }
                }
            }
            Issue.record("expected M31: a link holds the destination's name")
        } catch let refusal as HostGitRefusal {
            guard case .setupDestinationReplaced(.clone, _, false) = refusal else {
                Issue.record("unexpected refusal \(refusal)")
                return
            }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: victim).isEmpty)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: destination) == victim)
        // Round 6g (class T): `copy.moved` is the placeholder the hook renamed (so it exists: the name was reserved while
        // git ran); it holds nothing of the clone.
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent + "/copy.moved").isEmpty,
                "a clone was left beside the link")
        let staging = f.dataRoot.path + "/host-git/staging"
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: staging)) ?? []).isEmpty)
        #expect(HostGitQuarantine.contains(
            repositoryHash: HostGitProfile.repositoryKey(commonDirectory: destination + "/.git")))
    }

    // MARK: worktree add

    // MARK: worktree removal

    // MARK: the entry for a held folder

}

// MARK: - Fixture

/// The number of the call (1, 2, …) for this counter file; a file, so a `@Sendable` hook needs no shared state.
private func nextCall(_ counter: String) -> Int {
    let url = URL(fileURLWithPath: counter)
    let calls = ((try? Data(contentsOf: url))?.count ?? 0) + 1
    try? Data(repeating: 0x2E, count: calls).write(to: url)
    return calls
}

/// A throwaway agent root with (optionally) one project repository, a data root, and a stand-in `git` that answers
/// `git version` and runs the real git for everything else. Used from one test task only.
private final class EFDFixture {
    let scratch: String
    let agent: String
    let dataRoot: URL
    let bin: String
    let realGit: String
    let repo: String

    var runner: GitRunner { GitRunner(executable: bin + "/git") }

    init() throws {
        TestProcessGuards.install()  // integration round 5a: the developer-free git settings (assigned item a)
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-6e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = PlumbingGit.canonical(base)
        agent = scratch + "/agent root é"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        repo = agent + "/proj ü x"
        for folder in [agent, dataRoot.path, bin] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = EFDFixture.findRealGit() else {
            throw GitError.spawnFailed("git: not found on PATH (the stand-in needs a real git)")
        }
        realGit = found
        let script = """
            #!/bin/sh
            if [ "$#" -eq 1 ] && [ "$1" = "version" ]; then echo "git version 2.56.1"; exit 0; fi
            printf '%s\\n' "$*" >> '\(bin)/calls.log'
            exec '\(realGit)' "$@"

            """
        try script.write(toFile: bin + "/git", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/git")
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    /// The project repository at `repo` (one commit on `main`), by plain git.
    func makeProject() throws {
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try PlumbingGit.plain(["init", "-q", "-b", "main"], in: repo)
        try PlumbingGit.plain(["config", "user.name", "Held Test"], in: repo)
        try PlumbingGit.plain(["config", "user.email", "held@test.invalid"], in: repo)
        try PlumbingGit.plain(["config", "commit.gpgsign", "false"], in: repo)
        try "# held\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        try PlumbingGit.plain(["add", "README.md"], in: repo)
        try PlumbingGit.plain(["commit", "-q", "-m", "initial"], in: repo)
    }

    /// A repository outside the agent root to clone from (plain git).
    func sourceRepository() throws -> String {
        let source = scratch + "/source repo"
        try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: true)
        try PlumbingGit.plain(["init", "-q", "-b", "main"], in: source)
        try "# source\n".write(toFile: source + "/README.md", atomically: true, encoding: .utf8)
        try PlumbingGit.plain(["add", "README.md"], in: source)
        try PlumbingGit.plain(
            ["-c", "user.name=s", "-c", "user.email=s@test.invalid", "-c", "commit.gpgsign=false", "commit", "-q",
             "-m", "one"], in: source)
        return source
    }

    func project(worktreeBase: String? = nil) -> Project {
        Project(name: "held", rootPath: repo, defaultBranch: "main", worktreeBase: worktreeBase)
    }

    func trust() -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(
            recordedCommonDirectories: [repo + "/.git"], agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    func scope<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            try await HostGitTrust.$override.withValue(trust()) {
                try await HostGitNotices.$testCapture.withValue(HostGitLogCapture()) {
                    try await body()
                }
            }
        }
    }

    private static func findRealGit() -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let entries = path.split(separator: ":").map(String.init) + ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        for entry in entries where entry.hasPrefix("/") {
            let candidate = entry + "/git"
            if FileManager.default.isExecutableFile(atPath: candidate) { return PlumbingGit.canonical(candidate) }
        }
        return nil
    }
}
#endif
