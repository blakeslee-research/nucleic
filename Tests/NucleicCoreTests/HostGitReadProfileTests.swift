// Part R4 of slice H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.12.2, 3.12.5, 5.4 R4 and 6.1): the
// app-owned profile against plain git.
//
// Every call under test goes through the app's runner (`GitRunner`, part D with R2), which builds the profile (R1) and runs
// its after-steps (R6). The plain side of a comparison is "the normal profile" of section 5.4 R4: the argv and environment the
// rule gives (`HostGitHardening.prepare`, part C) with the repository's own git directory as the common directory and the
// profile's own global file (the user's carried keys), spawned by `Process`. The two sides therefore differ only in the
// layout of 3.12.2 and in the repository config git reads, which is the claim: for an honest repository the bytes are the
// same, and for a hostile one no program the repository names runs.
//
// Real git only, in throwaway repositories under fresh temporary directories; marker programs only append a word to a log.
// Every test runs inside `R4TestScope`, which injects a fresh data root (`NucleicPaths.$testDataRoot`) and pins trust through
// `HostGitTrust`'s task-local seams (`$override`, `$testTrustedPrefixes`): every repository under the suite's agent-writable
// folder counts as recorded. `.hostGitTestTrust` is not used: these fixtures are not under the control base. Suites that push,
// fetch or lazily fetch from a local path through the runner carry `.localGitTransport`, as the "Convert to control" clone
// has it (section 3.7). POSIX only (links, modes, sockets); DEBUG only (the seams are DEBUG).
#if !os(Windows) && DEBUG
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

// MARK: - The data root and the key lists

@Suite("Host git read profile: the data root and the key lists (part R4)", R4TestScope())
struct HostGitReadProfileScopeTests {
    @Test func noTestOfThisFileTouchesTheRealDataRoot() async throws {
        let scoped = try #require(R4Context.dataRoot)
        #expect(NucleicPaths.dataRoot.path == scoped)
        let real = NucleicPaths.$testDataRoot.withValue(nil) { NucleicPaths.dataRoot }
        #expect(real.path != scoped)
        #expect(scoped.hasPrefix(R4Paths.canonical(FileManager.default.temporaryDirectory.path) + "/"))

        // A call through the runner builds its profile under the injected root and nothing under the real one.
        let root = try R4Sandbox.make("data-root")
        defer { R4Paths.remove(root) }
        let fixture = try R4Build.make(.ordinary, at: root, dirty: false)
        let result = await R4App.run(["status", "--porcelain=v2"], in: fixture.repo)
        #expect(result.refusal == nil && result.failure == nil, "\(result.summary)")
        let key = HostGitProfile.repositoryKey(commonDirectory: fixture.commonDirectory)
        #expect(R4Paths.exists(scoped + "/host-git/" + key))
        #expect(!R4Paths.exists(real.path + "/host-git/" + key))
    }

}

// MARK: - The equivalence matrix of 3.12.5

/// `.localGitTransport`: the write sequence pushes to a bare repository at a local path, and the partial clone's reads fetch
/// missing blobs from a promisor at a local path.
@Suite("Host git read profile: the equivalence matrix of 3.12.5 (part R4)", R4SuiteScope(), R4TestScope(), .localGitTransport)
struct HostGitReadProfileMatrixTests {
    /// The repository kinds of 3.12.5 and 5.4 R4: the revision's seven, the first critic's nineteen, the third review's
    /// additions and step 0b's per-worktree kinds. What is not built here, and what covers it, is in part R4's report.
    enum Kind: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case ordinary, autocrlf, sha256, reftable, packedRefs, splitIndex, untrackedCache
        case coneSparseInRepositoryConfig, sparseInConfigWorktree, sparseIndex, shallow, ignoreCase, fileModeOff
        case executableBits, symlinks, lfsPointersWithoutGitLFS, mergeInProgress, stashPresent, logAllRefUpdatesAlways
        case mergeRenormalize, submodule, sharedRepositoryGroup, rerere, excludesFileCopy, relativeWorktrees, partialClone
        case sparseLinkedWorktreeBesideFullMain, identityInConfigWorktree

        var testDescription: String { rawValue }

        /// The partial clone's promisor is a local path, so every work-tree write there is refused up front (M13, R2's
        /// `partialCloneWriteRefusedUpFrontOnlyWhenFetchCannotMatchPlainGit`); it is read only here.
        var writes: Bool { self != .partialClone }
        /// A gitlink in the index makes `stash push` refused (M14, R2's `stashWithGitlinkRefusedWithoutGitlinkRuns`).
        var stashes: Bool { self != .submodule }
        /// A repository that routes files to LFS runs the LFS step before a push, which refuses a local endpoint (I, R5).
        var pushes: Bool { self != .lfsPointersWithoutGitLFS }
    }

    enum Checkout: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case main, linked
        var testDescription: String { rawValue }
    }

    /// The six turn-end reads (`GitWorktreeManager.status(of:)` and its helpers), the full diff and the lock reconcile's
    /// name list, through the runner and plainly: the same exit status and the same bytes.
    @Test(arguments: Kind.allCases.filter { $0 != .partialClone }, Checkout.allCases)
    func readProfileOutputsMatchNormalProfile(kind: Kind, checkout: Checkout) async throws {
        try await readProfileOutputsMatchNormalProfileBody(kind: kind, checkout: checkout)
    }

    private func readProfileOutputsMatchNormalProfileBody(kind: Kind, checkout: Checkout) async throws {
        let suite = try R4Context.requireSuite()
        let fixture: R4Fixture
        do {
            fixture = try await suite.store.fixture(kind)
        } catch let skip as R4Skip {
            print("readProfileOutputsMatchNormalProfile(\(kind), \(checkout)): skipped, \(skip.reason)")
            return
        }
        if kind == .reftable {
            await r4ExpectReftableRefused(in: fixture.path(checkout), label: "\(kind), \(checkout) checkout")
            return
        }
        // As in the write matrix: the LFS kind's premise is a Mac without git-lfs, whatever this machine has.
        let lfsSearchPath: [String]? = kind == .lfsPointersWithoutGitLFS ? [] : nil
        let userGlobal: String? = kind == .lfsPointersWithoutGitLFS ? "/dev/null" : nil
        try await HostGitLFS.$testSearchPath.withValue(lfsSearchPath) {
            try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(userGlobal) {
                try await R4TurnEnd.compare(
                    in: fixture.path(checkout), base: fixture.base, commonDirectory: fixture.commonDirectory,
                    label: "\(kind), \(checkout) checkout")
            }
        }
        let stray = R4Profile.unexpectedEntries(commonDirectory: fixture.commonDirectory)
        #expect(stray.isEmpty, "\(kind), \(checkout): entries outside the layout of 3.12.2 in the profile: \(stray)")
    }

    /// The write verbs of 3.12.5 (commit, stash, branch and checkout, merges with a conflict and its abort, a resolution
    /// that rerere would record and replay and, since round 6d (pin a21), does not, rebase, branch -D, update-ref,
    /// worktree add -b, remote add, push -u, branch --track),
    /// through the runner in one copy and plainly in an identical second copy: the same exit statuses, and the same refs,
    /// reflogs, objects, index entries, work trees, admin directories and repository config.
    // Landing 1b, class T: the writes include `remote add`, `push -u` and `branch --track`, which need the repository's remotes
    // in the profile; the test runs where the origin pin does not govern (inside-root counterparts: the report).
    @Test(R4OutsideThePinsReach(), arguments: Kind.allCases.filter(\.writes), Checkout.allCases)
    func writeProfileMatchesPlainGitAcrossRepositoryKinds(kind: Kind, checkout: Checkout) async throws {
        guard let pair = try R4Pair.make(
            "write-\(kind.rawValue)-\(checkout.rawValue)", test: "writeProfileMatchesPlainGitAcrossRepositoryKinds",
            { try R4Build.make(kind, at: $0) })
        else { return }
        defer { pair.remove() }
        if kind == .reftable {
            await r4ExpectReftableRefused(in: pair.profile.path(checkout), label: "\(kind), \(checkout) checkout")
            return
        }
        // The kind's premise is a Mac without git-lfs: the app's search for git-lfs (the one place it looks, which also
        // decides whether the LFS filter pins are built) is emptied, so the result does not depend on the machine. The plain
        // twin never gets an LFS program (`gitLFSPath: nil`), so with this the two sides see the same filter-less repository.
        // The Mac user's own global `filter.lfs.*` (a `git lfs install`) would reach the profile's `global` too: the app's
        // listing of the user's configuration reads the twin's `/dev/null` instead (integration round 4a, E21).
        let lfsSearchPath: [String]? = kind == .lfsPointersWithoutGitLFS ? [] : nil
        let userGlobal: String? = kind == .lfsPointersWithoutGitLFS ? "/dev/null" : nil
        try await HostGitLFS.$testSearchPath.withValue(lfsSearchPath) {
            try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(userGlobal) {
                try await R4Sequence.run(
                    R4Sequence.standard(kind: kind, checkout: checkout), pair: pair, role: checkout,
                    label: "\(kind), \(checkout) checkout")
            }
        }
        // Round 6d (pin a21, `rerere.**` on `neverCarried`): the repository enables rerere, and neither copy records or
        // replays anything (the twin runs under the same fixed pins), so nothing is written below `rr-cache`. Before this
        // round the key was carried and git recorded the first conflict there and replayed its resolution.
        // Integration round 5a (class T): the folder itself exists in both copies before the sequence (the fixture's plain
        // set-up commits with `rerere.enabled=true`, and git 2.47.3's porcelain `commit` creates an empty `rr-cache` then:
        // measured); what the rule says is that nothing is written BELOW it.
        if kind == .rerere {
            for fixture in [pair.plain, pair.profile] {
                #expect(R4Paths.children(fixture.commonDirectory + "/rr-cache").isEmpty,
                        "\(checkout) checkout: something was written below rr-cache")
            }
        }
    }
}

// MARK: - Writes, replays, refusals and per-worktree keys

// MARK: - Hostile repositories

/// `.localGitTransport`: the any-verb test pushes to and fetches from a bare repository at a local path.
@Suite("Host git read profile: no repository program runs (part R4)", R4SuiteScope(), R4TestScope(), .localGitTransport)
struct HostGitReadProfileHostileTests {
    typealias Checkout = HostGitReadProfileMatrixTests.Checkout

    /// A repository whose config names a hooks path, configured hooks with decoy keys, an fsmonitor program, a filter, a
    /// diff driver, a merge driver, an ssh command, a credential helper, a pager and editors, each a marker program: after
    /// the turn-end reads, a commit and every other profiled verb the app uses, in both kinds of worktree, no marker file
    /// exists. Two cases on two fixtures (integration round 4a, N5): with `filterRouted` the attributes route the changed
    /// files through the filter only the repository defines, so row g (H3-D75, M12) makes the staging and the commit fail
    /// rather than commit raw, as `undefinedRepositoryFilterRefusesInsteadOfCommittingRaw` pins, and every verb still runs no
    /// marker; without it only the filter attribute is gone (the diff and merge drivers stay) and the commit must land.
    // Landing 1b, class T: that no repository program runs for any verb is the subject (the verbs include by-name `push` and
    // `fetch`); the test runs where the origin pin does not govern.
    @Test(R4OutsideThePinsReach(), arguments: [true, false])
    func profileRunsNoRepositoryProgramForAnyVerb(filterRouted: Bool) async throws {
        let root = try R4Sandbox.make("hostile-verbs")
        defer { R4Paths.remove(root) }
        let markers = try R4Markers.make()
        defer { markers.remove() }
        let fixture = try R4Build.make(.ordinary, at: root, dirty: false)
        let repo = fixture.repo
        let linked = fixture.linked
        try R4Hostile.install(in: fixture, markers: markers)
        let filter = filterRouted ? " filter=r4f" : ""
        try R4Paths.write(repo + "/.gitattributes", "*.txt\(filter) diff=r4d merge=r4m\n")
        try R4Paths.write(fixture.commonDirectory + "/info/attributes", "*.md\(filter) diff=r4d\n")
        try R4Paths.append(repo + "/a.txt", "changed\n")
        try R4Paths.write(repo + "/notes.md", "notes\n")
        try R4Paths.touch(repo + "/b/2")
        markers.clear()

        try await R4Hostile.turnEnd(in: repo, base: fixture.base)
        try await R4Hostile.turnEnd(in: linked, base: fixture.base)
        let unsigned = R4Sequence.unsigned
        try await R4Hostile.call([(repo, ["log", "-p", "-1"]), (repo, ["show", "HEAD"])])
        // Read through the runner: a plain git here could run a marker before the assertions below.
        let headBefore = await R4App.run(["rev-parse", "HEAD"], in: repo)
        let added = await R4App.run(["add", "-A"], in: repo)
        let committed = await R4App.run(unsigned + ["commit", "-q", "-m", "hostile"], in: repo)
        if filterRouted {
            // Row g's required marker: git refuses the repository-only filter instead of staging and committing raw.
            #expect(added.status != 0 || added.refusal != nil, "a routed file was staged raw: \(added.summary)")
            #expect(committed.status != 0 || committed.refusal != nil, "\(committed.summary)")
            let headAfter = await R4App.run(["rev-parse", "HEAD"], in: repo)
            #expect(!headBefore.stdout.isEmpty && headAfter.stdout == headBefore.stdout, "\(headAfter.summary)")
        } else {
            #expect(added.refusal == nil && added.failure == nil && added.status == 0, "\(added.summary)")
            #expect(committed.refusal == nil && committed.failure == nil && committed.status == 0, "\(committed.summary)")
            let subject = await R4App.run(["log", "-1", "--format=%s"], in: repo)
            #expect(subject.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "hostile", "the commit did not land")
        }
        #expect(!R4Paths.exists(markers.log), "a repository program ran through the profile: \(markers.words())")

        try R4Paths.write(repo + "/stash.txt", "stash\n")
        try R4Paths.append(repo + "/a.txt", "for the stash\n")
        try await R4Hostile.call([
            (repo, ["stash", "push", "-q", "-u", "-m", "hostile stash"]), (repo, ["stash", "pop", "-q"]),
            (repo, ["add", "-A"]), (repo, unsigned + ["commit", "-q", "-m", "after the stash"]),
            (repo, ["checkout", "-q", "-b", "hb"]),
        ])
        try R4Paths.write(repo + "/hb.txt", "hb\n")
        try await R4Hostile.call([
            (repo, ["add", "-A"]), (repo, unsigned + ["commit", "-q", "-m", "hb"]), (repo, ["checkout", "-q", "main"]),
            (repo, unsigned + ["merge", "--no-ff", "-q", "--no-edit", "hb"]),
            (repo, unsigned + ["merge", "-q", "conflict-src"]), (repo, ["merge", "--abort"]),
            (repo, ["checkout", "-q", "hb"]), (repo, unsigned + ["rebase", "-q", "main"]), (repo, ["checkout", "-q", "main"]),
            (repo, ["reset", "-q", "--hard", "HEAD"]), (repo, ["update-ref", "refs/heads/hu", "HEAD"]),
            (repo, ["worktree", "add", "-q", "-b", "hw", root + "/hw", "HEAD"]),
            (repo, ["remote", "add", "r4remote", root + "/remote.git"]), (repo, ["push", "-q", "r4remote", "HEAD"]),
            (repo, ["fetch", "-q", "r4remote"]), (repo, ["remote", "rename", "r4remote", "r4b"]),
            (repo, ["remote", "remove", "r4b"]), (repo, ["branch", "-D", "hb"]),
            (repo, ["worktree", "remove", "--force", root + "/hw"]),
        ])
        try R4Paths.write(linked + "/linked.txt", "linked\n")
        try await R4Hostile.call([
            (linked, ["add", "-A"]), (linked, unsigned + ["commit", "-q", "-m", "hostile linked"]),
        ])
        #expect(!R4Paths.exists(markers.log), "a repository program ran through the profile: \(markers.words())")

        // Control: plain git in the same repository runs them (the markers are live).
        try R4Paths.append(repo + "/a.txt", "control\n")
        _ = try R4Git.run(["status", "--porcelain"], in: repo)
        #expect(!markers.words().isEmpty)
    }

    @Test func commitThroughTheProfileNeverRunsTheRepositorysFsmonitor() async throws {
        let root = try R4Sandbox.make("commit-fsmonitor")
        defer { R4Paths.remove(root) }
        let markers = try R4Markers.make()
        defer { markers.remove() }

        // Precondition, measured during this landing on git 2.47.3 and shown here, not asserted (it may differ by version):
        // plain `git -c core.fsmonitor=false commit` still runs the repository's own `core.fsmonitor` program, so the
        // command-line pin of row a1 does not stop it for `commit`. This half runs that command in a copy of its own and
        // prints what it saw; only the second half is the test.
        let plain = try R4Build.make(.ordinary, at: root + "/plain", dirty: false)
        try R4Git.setup(["config", "core.fsmonitor", markers.program("plain-fsmonitor")], in: plain.repo)
        try R4Paths.write(plain.repo + "/fsmonitor.txt", "plain\n")
        _ = try R4Git.run(["add", "-A"], in: plain.repo)
        markers.clear()
        _ = try R4Git.run(["-c", "core.fsmonitor=false", "commit", "-q", "-m", "plain"], in: plain.repo)
        let version = try await R4ExecutableCache.shared.git().version?.description ?? "unknown"
        let ranPlainly = markers.words().contains("plain-fsmonitor")
        print("commitThroughTheProfileNeverRunsTheRepositorysFsmonitor: precondition on git \(version): plain "
            + "`git -c core.fsmonitor=false commit` ran the repository's fsmonitor: \(ranPlainly)")

        // Through the app's runner: the profile's config carries no `core.fsmonitor`, so nothing runs it.
        let profiled = try R4Build.make(.ordinary, at: root + "/profile", dirty: false)
        try R4Git.setup(["config", "core.fsmonitor", markers.program("profile-fsmonitor")], in: profiled.repo)
        try R4Paths.write(profiled.repo + "/fsmonitor.txt", "profile\n")
        let before = try R4Git.run(["rev-parse", "HEAD"], in: profiled.repo).trimmed
        markers.clear()
        let added = await R4App.run(["add", "-A"], in: profiled.repo)
        #expect(added.refusal == nil && added.status == 0, "\(added.summary)")
        let committed = await R4App.run(R4Sequence.unsigned + ["commit", "-q", "-m", "profile"], in: profiled.repo)
        #expect(committed.refusal == nil && committed.status == 0, "\(committed.summary)\n\(committed.stderr)")
        #expect(try R4Git.run(["rev-parse", "HEAD"], in: profiled.repo).trimmed != before)
        #expect(!markers.words().contains("profile-fsmonitor"), "the repository's fsmonitor ran for a commit through the profile")
    }

}

// MARK: - Helpers (private to this file)

private typealias R4Kind = HostGitReadProfileMatrixTests.Kind
private typealias R4Role = HostGitReadProfileMatrixTests.Checkout

private struct R4Skip: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

private struct R4Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

// MARK: Scope

/// The suite's own folder `<tmp>/r4-suite-<uuid>`: `agent` is the agent-writable root of the pinned trust, `outside` holds
/// the marker programs.
private struct R4SuiteFolder: Sendable {
    let base: String
    let store: R4KindStore

    var agentRoot: String { base + "/agent" }

    static func make() throws -> R4SuiteFolder {
        let base = try R4Paths.freshDirectory("r4-suite")
        try R4Paths.makeDirectory(base + "/agent")
        try R4Paths.makeDirectory(base + "/outside")
        return R4SuiteFolder(base: base, store: R4KindStore(root: base + "/agent/kinds"))
    }

    func remove() {
        R4Paths.remove(base)
    }
}

private enum R4Context {
    @TaskLocal static var suite: R4SuiteFolder?
    @TaskLocal static var dataRoot: String?

    static func requireSuite() throws -> R4SuiteFolder {
        guard let suite else { throw R4Failure("no suite folder: the test runs outside R4TestScope") }
        return suite
    }
}

/// Once around a suite: its folder (with the fixtures the read matrix shares), removed when the suite ends.
private struct R4SuiteScope: SuiteTrait, TestScoping {
    var isRecursive: Bool { false }

    func provideScope(
        for test: Test, testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        let folder = try R4SuiteFolder.make()
        defer { folder.remove() }
        try await R4Context.$suite.withValue(folder) {
            try await function()
        }
    }
}

/// Around every test case: a fresh data root (never the real one; the mechanism of section 5.1's "the data root injected"
/// for a call through the runner) and the trust pinned to the suite's folder. A test outside `R4SuiteScope` gets a folder
/// of its own.
private struct R4TestScope: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test, testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        let owned: R4SuiteFolder? = try R4Context.suite == nil ? R4SuiteFolder.make() : nil
        defer { owned?.remove() }
        guard let suite = R4Context.suite ?? owned else { throw R4Failure("no suite folder") }
        let dataRoot = try R4Paths.freshDirectory("r4-data")
        defer { R4Paths.remove(dataRoot) }
        let trust = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: [suite.agentRoot], exemptCommonDirectories: [])
        try await R4Context.$suite.withValue(suite) {
            try await R4Context.$dataRoot.withValue(dataRoot) {
                try await NucleicPaths.$testDataRoot.withValue(URL(fileURLWithPath: dataRoot, isDirectory: true)) {
                    try await HostGitTrust.$override.withValue(trust) {
                        try await HostGitTrust.$testTrustedPrefixes.withValue([suite.agentRoot + "/"]) {
                            try await function()
                        }
                    }
                }
            }
        }
    }
}

/// A folder `<agent root>/<name>-<uuid>` for one test's repositories.
private enum R4Sandbox {
    static func make(_ name: String) throws -> String {
        let folder = try R4Context.requireSuite().agentRoot + "/" + name + "-" + UUID().uuidString
        try R4Paths.makeDirectory(folder)
        return folder
    }
}

// MARK: Paths and files

private enum R4Paths {
    static func freshDirectory(_ prefix: String) throws -> String {
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        return canonical(raw)
    }

    /// `realpath` (the resolver's canonical form; Foundation's `resolvingSymlinksInPath` drops `/private` on macOS).
    static func canonical(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    static func makeDirectory(_ path: String) throws {
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    static func remove(_ path: String) {
        try? FileManager.default.removeItem(atPath: path)
    }

    static func write(_ path: String, _ text: String) throws {
        try makeDirectory((path as NSString).deletingLastPathComponent)
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    static func append(_ path: String, _ text: String) throws {
        try write(path, (read(path) ?? "") + text)
    }

    static func read(_ path: String) -> String? {
        FileManager.default.contents(atPath: path).map { String(decoding: $0, as: UTF8.self) }
    }

    static func setMode(_ path: String, _ mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
    }

    /// New stat data for an unchanged file (a fixed time far in the past).
    static func touch(_ path: String) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: path)
    }

    /// By `lstat`: a dangling link exists.
    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    static func isLink(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFLNK)
    }

    static func children(_ directory: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).sorted()
    }
}

/// FNV-1a over the bytes: enough to tell two files apart in a comparison.
private enum R4Digest {
    static func of(_ data: Data) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }
}

// MARK: Plain git, the runner, and the plain twin of a runner call

private struct R4Output: Sendable {
    let status: Int32
    let stdout: String
    let stderr: String

    var trimmed: String { stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
}

private enum R4Git {
    /// Fixed dates, so two copies of a fixture, and the two sides of a sequence, make the same objects.
    static let dates = ["GIT_AUTHOR_DATE": "1700000000 +0000", "GIT_COMMITTER_DATE": "1700000000 +0000"]

    /// The search path the runner's executable lookup starts from: the login shell's (section 3.4).
    static var searchPath: String? {
        LoginShellPATH.augment(ProcessInfo.processInfo.environment)["PATH"]
    }

    /// The git the fixtures are made with: the first on that search path.
    static let path: String = {
        let trust = HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [])
        let directories = HostGitExecutables.filteredSearchPath(searchPath, trust: trust)
        return HostGitExecutables.locate("git", in: directories, trust: trust) ?? "/usr/bin/git"
    }()

    /// Setup, snapshots and controls: no `GIT_*` from the test process, no system or global config, no prompt, no optional
    /// locks, fixed dates.
    static var plainEnvironment: [String: String] {
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["PATH"] = searchPath ?? environment["PATH"]
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment.merge(dates) { _, new in new }
        return environment
    }

    /// Plain git; the status is the caller's to check.
    @discardableResult
    static func run(_ arguments: [String], in cwd: String, env: [String: String] = [:]) throws -> R4Output {
        try spawn(
            executable: path, arguments: arguments,
            environment: plainEnvironment.merging(env) { _, new in new }, cwd: cwd)
    }

    /// Plain git that must succeed.
    @discardableResult
    static func setup(_ arguments: [String], in cwd: String) throws -> R4Output {
        let result = try run(arguments, in: cwd)
        guard result.status == 0 else {
            throw R4Failure("git \(arguments.joined(separator: " ")) in \(cwd) failed: \(result.stderr)")
        }
        return result
    }

    static func spawn(executable: String, arguments: [String], environment: [String: String], cwd: String) throws
        -> R4Output
    {
        let io = FileManager.default.temporaryDirectory.path
        let id = UUID().uuidString
        let outPath = io + "/r4-out-" + id
        let errPath = io + "/r4-err-" + id
        FileManager.default.createFile(atPath: outPath, contents: Data())
        FileManager.default.createFile(atPath: errPath, contents: Data())
        defer {
            try? FileManager.default.removeItem(atPath: outPath)
            try? FileManager.default.removeItem(atPath: errPath)
        }
        let out = try FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
        let err = try FileHandle(forWritingTo: URL(fileURLWithPath: errPath))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            try? out.close()
            try? err.close()
            throw error
        }
        process.waitUntilExit()
        try? out.close()
        try? err.close()
        return R4Output(
            status: process.terminationStatus,
            stdout: String(decoding: FileManager.default.contents(atPath: outPath) ?? Data(), as: UTF8.self),
            stderr: String(decoding: FileManager.default.contents(atPath: errPath) ?? Data(), as: UTF8.self))
    }
}

/// One call's result, through the runner or plainly; a refusal or an error has status -1.
private struct R4Result: Sendable {
    let status: Int32
    let stdout: String
    let stderr: String
    let refusal: HostGitRefusal?
    let failure: String?

    var summary: String {
        "status \(status)" + (refusal.map { ", refused: \($0)" } ?? "") + (failure.map { ", error: \($0)" } ?? "")
    }
}

/// The app's runner as product code calls it, without the Managed Git splice (`.inherit`): the splice only adds signing and
/// credentials, and every commit here passes `-c commit.gpgsign=false`.
/// Integration round 5a (class T): since round 6d (W2 item 1; round 6e E2: M15's text and any `reftable` entry) a reftable
/// repository inside an agent-writable root is refused for every call, the unprofiled ones included, and the R4 fixtures
/// lie inside one. So the `.reftable` kind has no profile-against-plain comparison any more (the plain twin's location is
/// refused as well): every runner call there is refused with `.location(.reftable)` and git does not run.
private func r4ExpectReftableRefused(in cwd: String, label: String) async {
    for args in [["status", "--porcelain"], ["rev-parse", "HEAD"], ["worktree", "list"], ["commit", "--allow-empty", "-m", "x"]] {
        let through = await R4App.run(args, in: cwd)
        if case .location(.reftable, _)? = through.refusal {
        } else {
            Issue.record("\(label) \(args): expected the reftable refusal, got \(through.summary)")
        }
        #expect(through.status == -1, "\(label) \(args): git ran: \(through.summary)")
    }
}

private enum R4App {
    static func run(_ arguments: [String], in cwd: String, env: [String: String] = R4Git.dates) async -> R4Result {
        do {
            let runner = GitRunner(credentialPolicy: .inherit)
            let result: GitCommandResult
            // A `merge` or `pull` (after leading `-c <key>=<value>` pairs) unless `--ff-only` is the last of `--ff`,
            // `--no-ff`, `--ff-only` before `--`, and not `merge --abort` or `--quit` alone: the runner's merge gate.
            let gatedMerge: Bool = {
                var index = 0
                while index + 1 < arguments.count, arguments[index] == "-c" { index += 2 }
                guard index < arguments.count, ["merge", "pull"].contains(arguments[index]) else { return false }
                let rest = Array(arguments[(index + 1)...])
                if arguments[index] == "merge", rest == ["--abort"] || rest == ["--quit"] { return false }
                let options = rest.prefix { $0 != "--" }
                return options.last { ["--ff", "--no-ff", "--ff-only"].contains($0) } != "--ff-only"
            }()
            if arguments.count >= 2, arguments[0] == "stash", arguments[1] == "push" || arguments[1] == "create",
                env["GIT_INDEX_FILE"] == nil
            {
                // Mirrors `GitWorktreeManager.stashDirt`: the runner refuses `stash push` and `stash create` unless
                // `GIT_INDEX_FILE` names the app's checked copy of the index (`GitRunner.stashIndexGate`), so the stash runs
                // inside `HostGitStaging.withCheckedIndex`, which writes the copy back into the index afterwards. Only
                // the profile side comes here; the plain side (`R4Twin`) runs the same stash on the real index.
                result = try await HostGitStaging.withCheckedIndex(
                    workTree: cwd, trust: HostGitTrust.current, dataRoot: NucleicPaths.dataRoot,
                    probe: { args, directory in try await runner.checked(args, in: directory) }
                ) { (indexPath, _) -> GitCommandResult in
                    try await runner.run(
                        arguments, in: cwd, env: env.merging(["GIT_INDEX_FILE": indexPath]) { _, new in new }, timeout: 120)
                }
            } else if env["GIT_INDEX_FILE"] == nil, gatedMerge {
                // Mirrors the product's merge call sites (`GitWorktreeManager.mergeOnCheckedIndex`,
                // `NvrsionTrunk.mergeOnCheckedIndex`): the runner refuses a merge or pull that is not `--ff-only` unless
                // `GIT_INDEX_FILE` names the app's checked copy of the index (review 1, MF6), so it runs inside
                // `HostGitStaging.withCheckedIndex`, which writes the copy back into the index afterwards, a conflicted
                // merge's unmerged entries included. Only the profile side comes here; the plain side runs on the real index.
                result = try await HostGitStaging.withCheckedIndex(
                    workTree: cwd, trust: HostGitTrust.current, dataRoot: NucleicPaths.dataRoot,
                    probe: { args, directory in try await runner.checked(args, in: directory) }
                ) { (indexPath, _) -> GitCommandResult in
                    try await runner.run(
                        arguments, in: cwd, env: env.merging(["GIT_INDEX_FILE": indexPath]) { _, new in new }, timeout: 120)
                }
            } else {
                result = try await runner.run(arguments, in: cwd, env: env, timeout: 120)
            }
            return R4Result(status: result.status, stdout: result.stdout, stderr: result.stderr, refusal: nil, failure: nil)
        } catch let refusal as HostGitRefusal {
            return R4Result(status: -1, stdout: "", stderr: "", refusal: refusal, failure: nil)
        } catch {
            return R4Result(status: -1, stdout: "", stderr: "", refusal: nil, failure: String(describing: error))
        }
    }
}

private actor R4ExecutableCache {
    static let shared = R4ExecutableCache()
    private var cached: HostGitExecutable?

    func git() async throws -> HostGitExecutable {
        if let cached { return cached }
        let trust = HostGitTrust.current
        let directories = HostGitExecutables.filteredSearchPath(R4Git.searchPath, trust: trust)
        guard let found = await HostGitExecutables.git(searchPath: directories, trust: trust) else {
            throw R4Failure("no git on the runner's search path")
        }
        cached = found
        return found
    }
}

/// The plain side: the rule's argv and environment for the call (pins, verb flags, the locked keys), with the repository's
/// own git directory as the common directory (step 0's "normal" profile) and `userGlobal` as the global file.
private enum R4Twin {
    static func run(
        _ arguments: [String], in cwd: String, userGlobal: String, env: [String: String] = R4Git.dates
    ) async throws -> R4Result {
        let git = try await R4ExecutableCache.shared.git()
        let trust = HostGitTrust.current
        let location: HostGitLocation
        switch HostGitLocationResolver.resolve(cwd: cwd, args: arguments, callerEnvironment: env, trust: trust) {
        case .success(let found?): location = found
        case .success(nil): throw R4Failure("no location for the plain run in \(cwd)")
        case .failure(let refusal): throw R4Failure("the plain run's location was refused: \(refusal)")
        }
        let kind = HostGitHardening.profileKind(of: arguments, hasLocation: true)
        let read: HostGitReadLocation? = kind == .appOwned
            ? HostGitReadLocation(
                commonDirectory: location.commonDirectory, globalConfigPath: userGlobal, requiredFilters: [],
                isPartialClone: false, partialCloneFetchMatchesPlainGit: true, stagingUnavailable: nil)
            : nil
        var inherited = ProcessInfo.processInfo.environment
        inherited["PATH"] = R4Git.searchPath ?? inherited["PATH"]
        let request = HostGitSpawnRequest(
            executable: git, isGit: true, arguments: arguments, callerEnvironment: env, inheritedEnvironment: inherited,
            cwd: cwd, location: location, profileKind: kind, readLocation: read, noLocationGlobalConfigPath: userGlobal,
            userPrograms: .none, gitLFSPath: nil, policy: HostGitSpawnPolicy.effective, trust: trust, extraPins: [],
            keepsRepositoryPrograms: false)
        switch HostGitHardening.prepare(request) {
        case .failure(let refusal):
            return R4Result(status: -1, stdout: "", stderr: "", refusal: refusal, failure: nil)
        case .success(let command):
            let output = try R4Git.spawn(
                executable: command.executablePath, arguments: command.arguments, environment: command.environment,
                cwd: cwd)
            return R4Result(status: output.status, stdout: output.stdout, stderr: output.stderr, refusal: nil, failure: nil)
        }
    }
}

/// The profile folders under the injected data root.
private enum R4Profile {
    static func directory(of commonDirectory: String, adminDirectoryName: String?) -> String {
        HostGitProfile.profileDirectory(
            commonDirectory: commonDirectory, adminDirectoryName: adminDirectoryName, dataRoot: NucleicPaths.dataRoot)
    }

    /// `P = <data root>/host-git/<repository key>`.
    static func folder(of commonDirectory: String) -> String {
        (directory(of: commonDirectory, adminDirectoryName: nil) as NSString).deletingLastPathComponent
    }

    /// The `global` file of any `S` of the repository (every `S` of one common directory gets the same text); `/dev/null`
    /// before the first profiled call.
    static func userGlobal(commonDirectory: String) -> String {
        let folder = folder(of: commonDirectory)
        for child in R4Paths.children(folder) where R4Paths.exists(folder + "/" + child + "/global") {
            return folder + "/" + child + "/global"
        }
        return "/dev/null"
    }

    /// The entries of 3.12.2's table.
    static let layout: Set<String> = [
        "config", "config.worktree-carried", "global", "info", "HEAD", "objects", "refs", "packed-refs", "reftable",
        "worktrees", "rr-cache", "lfs", "shallow",
    ]
    /// Integration round 5a (class T): round 6d (W2 item 5) adds `excludes-none` and `attributes-none`, the empty files
    /// `S/global` names for a user who has no excludes or attributes file of their own (the profile's `copyNames`).
    static let infoEntries: Set<String> = [
        "exclude", "excludes-repository", "attributes-repository", "excludes-none", "attributes-none",
    ]

    /// Anything in the repository's profiles that 3.12.2 does not list: git never writes into `S` itself.
    static func unexpectedEntries(commonDirectory: String) -> [String] {
        let folder = folder(of: commonDirectory)
        var found: [String] = []
        for child in R4Paths.children(folder) {
            // `.lock` is the cross-process lock file of the profile folder `P` (round 4a), not an entry of any `S`.
            if child == ".lock" { continue }
            guard child == "main" || child.hasPrefix("wt-") else {
                found.append(child)
                continue
            }
            let profile = folder + "/" + child
            for entry in R4Paths.children(profile) where !layout.contains(entry) { found.append(child + "/" + entry) }
            for entry in R4Paths.children(profile + "/info") where !infoEntries.contains(entry) {
                found.append(child + "/info/" + entry)
            }
        }
        return found
    }
}

// MARK: Fixtures

/// A built repository: `<root>/repo` (main checkout on `main`), `<root>/wt` (linked worktree on `wt`), `<root>/remote.git`.
private struct R4Fixture: Sendable {
    let root: String
    let repo: String
    let linked: String
    let commonDirectory: String
    /// `main~1`: the turn-end base.
    let base: String

    func path(_ role: R4Role) -> String { role == .main ? repo : linked }
    func branch(_ role: R4Role) -> String { role == .main ? "main" : "wt" }
    func gitDirectory(_ role: R4Role) -> String {
        role == .main ? commonDirectory : commonDirectory + "/worktrees/wt"
    }

    /// `<ROOT>`, `<C>` and `<G>` (the role's git directory) in an argument or a path.
    func substitute(_ text: String, role: R4Role) -> String {
        text.replacingOccurrences(of: "<ROOT>", with: root)
            .replacingOccurrences(of: "<C>", with: commonDirectory)
            .replacingOccurrences(of: "<G>", with: gitDirectory(role))
    }

    /// A step's path: a placeholder path as written, anything else relative to the role's work tree.
    func resolve(_ path: String, role: R4Role) -> String {
        path.hasPrefix("<") ? substitute(path, role: role) : self.path(role) + "/" + path
    }

    func normalize(_ text: String) -> String {
        text.replacingOccurrences(of: root, with: "<ROOT>")
    }
}

private struct R4Pair: Sendable {
    let folder: String
    let plain: R4Fixture
    let profile: R4Fixture

    /// Two identical copies, `<folder>/plain` and `<folder>/profile`; nil (after printing why) when the kind needs a git
    /// feature the machine's git lacks.
    static func make(_ name: String, test: String, _ build: (String) throws -> R4Fixture) throws -> R4Pair? {
        let folder = try R4Sandbox.make(name)
        do {
            let plain = try build(folder + "/plain")
            let profile = try build(folder + "/profile")
            return R4Pair(folder: folder, plain: plain, profile: profile)
        } catch let skip as R4Skip {
            R4Paths.remove(folder)
            print("\(test): skipped, \(skip.reason)")
            return nil
        } catch {
            R4Paths.remove(folder)
            throw error
        }
    }

    func remove() {
        R4Paths.remove(folder)
    }
}

/// The read matrix builds each kind once per suite.
private actor R4KindStore {
    private let root: String
    private var builds: [String: Task<R4Fixture, any Error>] = [:]

    init(root: String) {
        self.root = root
    }

    func fixture(_ kind: R4Kind) async throws -> R4Fixture {
        if let build = builds[kind.rawValue] { return try await build.value }
        let folder = root + "/" + kind.rawValue
        let build = Task<R4Fixture, any Error>.detached { try R4Build.make(kind, at: folder) }
        builds[kind.rawValue] = build
        return try await build.value
    }
}

private enum R4Build {
    static let lfsPointer = "version https://git-lfs.github.com/spec/v1\n"
        + "oid sha256:4d7a214614ab2935c943f9e0ff69d22eadbb8f32b1258daaa5e2ca24d17e2393\nsize 12\n"

    /// The repository of `kind` (sections 3.12.5 and 5.4 R4, the critics' recipes) at `<root>/repo`, with a linked worktree
    /// `<root>/wt` on `wt`, a bare `<root>/remote.git`, and, when `dirty`, both work trees dirty in every way the turn end
    /// counts. Throws `R4Skip` when the kind needs a git feature the machine's git lacks.
    static func make(_ kind: R4Kind, at root: String, dirty: Bool = true) throws -> R4Fixture {
        try R4Paths.makeDirectory(root)
        let repo = root + "/repo"
        let linked = root + "/wt"
        var format: [String] = []
        switch kind {
        case .sha256:
            try requireFeature(
                ["init", "-q", "--object-format=sha256", root + "/probe"], in: root,
                reason: "this git cannot make SHA-256 repositories (git 2.29 and later can)")
            format = ["--object-format=sha256"]
        case .reftable:
            try requireFeature(
                ["init", "-q", "--ref-format=reftable", root + "/probe"], in: root,
                reason: "this git has no reftable ref storage (git 2.45 and later has)")
            format = ["--ref-format=reftable"]
        default:
            break
        }
        switch kind {
        case .shallow, .partialClone:
            let origin = root + "/origin"
            try R4Git.setup(["init", "-q", "-b", "main", origin], in: root)
            try commitBase(origin, kind: kind)
            if kind == .partialClone {
                try R4Git.setup(["config", "uploadpack.allowFilter", "true"], in: origin)
                try R4Git.setup(["config", "uploadpack.allowAnySHA1InWant", "true"], in: origin)
                try R4Git.setup(["clone", "-q", "--filter=blob:none", "--no-local", "file://" + origin, repo], in: root)
            } else {
                try R4Git.setup(["clone", "-q", "--depth", "2", "file://" + origin, repo], in: root)
            }
            try configure(repo, kind: kind)
        default:
            try R4Git.setup(["init", "-q", "-b", "main"] + format + [repo], in: root)
            try commitBase(repo, kind: kind)
        }
        try repositorySteps(repo, root: root, kind: kind)
        try R4Git.setup(
            ["init", "-q", "--bare"] + (kind == .sha256 ? ["--object-format=sha256"] : []) + [root + "/remote.git"],
            in: root)
        var add = ["worktree", "add", "-q"]
        if kind == .relativeWorktrees { add.append("--relative-paths") }
        let added = try R4Git.run(add + ["-b", "wt", linked, "main"], in: repo)
        guard added.status == 0 else {
            if kind == .relativeWorktrees {
                throw R4Skip("this git cannot add a worktree with relative paths (git 2.48 and later can)")
            }
            throw R4Failure("worktree add in \(repo): \(added.stderr)")
        }
        for (path, role) in [(repo, R4Role.main), (linked, R4Role.linked)] {
            try checkoutSteps(path, role: role, kind: kind)
            if dirty { try makeDirty(path, role: role, kind: kind) }
        }
        let base = try R4Git.setup(["rev-parse", "main~1"], in: repo).trimmed
        return R4Fixture(
            root: root, repo: repo, linked: linked, commonDirectory: R4Paths.canonical(repo + "/.git"), base: base)
    }

    static func requireFeature(_ arguments: [String], in root: String, reason: String) throws {
        let probe = try R4Git.run(arguments, in: root)
        R4Paths.remove(root + "/probe")
        if probe.status != 0 { throw R4Skip(reason) }
    }

    static func configure(_ repo: String, kind: R4Kind) throws {
        var entries: [(String, String)] = [
            ("user.name", "R4 Main"), ("user.email", "r4-main@example.invalid"), ("commit.gpgsign", "false"),
            ("merge.conflictStyle", "diff3"), ("gc.auto", "0"),
        ]
        switch kind {
        case .autocrlf: entries.append(("core.autocrlf", "true"))
        case .ignoreCase: entries.append(("core.ignoreCase", "true"))
        case .fileModeOff: entries.append(("core.fileMode", "false"))
        case .logAllRefUpdatesAlways: entries.append(("core.logAllRefUpdates", "always"))
        case .mergeRenormalize: entries.append(("merge.renormalize", "true"))
        case .sharedRepositoryGroup: entries.append(("core.sharedRepository", "group"))
        case .rerere: entries.append(("rerere.enabled", "true"))
        case .splitIndex: entries.append(("core.splitIndex", "true"))
        case .untrackedCache: entries.append(("core.untrackedCache", "true"))
        default: break
        }
        for (key, value) in entries { try R4Git.setup(["config", key, value], in: repo) }
    }

    /// Two commits on `main` (`a.txt`, `a/1`, `a/2`, `b/1`, `b/2`, `.gitignore` and the kind's own files), and
    /// `conflict-src`, which changes `a.txt` against `main` from `main~1`.
    static func commitBase(_ repo: String, kind: R4Kind) throws {
        try configure(repo, kind: kind)
        let files: [(String, String)] = [
            ("a.txt", "one\n"), ("a/1", "a1\n"), ("a/2", "a2\n"), ("b/1", "b1\n"), ("b/2", "b2\n"),
            (".gitignore", "ignored.txt\n*.log\n"),
        ]
        for (path, text) in files { try R4Paths.write(repo + "/" + path, text) }
        switch kind {
        case .autocrlf:
            try R4Paths.write(repo + "/.gitattributes", "* text=auto\n")
            try R4Paths.write(repo + "/crlf-committed.txt", "l1\r\nl2\r\n")
        case .executableBits:
            try R4Paths.write(repo + "/run.sh", "#!/bin/sh\necho run\n")
            try R4Paths.setMode(repo + "/run.sh", 0o755)
        case .symlinks:
            try FileManager.default.createSymbolicLink(atPath: repo + "/link", withDestinationPath: "a.txt")
        case .lfsPointersWithoutGitLFS:
            try R4Paths.write(repo + "/.gitattributes", "*.bin filter=lfs diff=lfs merge=lfs -text\n")
            try R4Paths.write(repo + "/big.bin", lfsPointer)
        case .mergeRenormalize:
            try R4Paths.write(repo + "/.gitattributes", "*.txt text\n")
        default:
            break
        }
        try R4Git.setup(["add", "-A"], in: repo)
        try R4Git.setup(["commit", "-q", "-m", "one"], in: repo)
        try R4Paths.write(repo + "/a.txt", "one\ntwo\n")
        try R4Paths.write(repo + "/b/2", "b2 changed\n")
        try R4Git.setup(["add", "-A"], in: repo)
        try R4Git.setup(["commit", "-q", "-m", "two"], in: repo)
        try R4Git.setup(["checkout", "-q", "-b", "conflict-src", "HEAD~1"], in: repo)
        try R4Paths.write(repo + "/a.txt", "one\nzzz\n")
        try R4Git.setup(["commit", "-q", "-a", "-m", "conflicting"], in: repo)
        try R4Git.setup(["checkout", "-q", "main"], in: repo)
    }

    /// A submodule `sub` from `<root>/sub-origin` (two commits), by a relative URL so both copies hold the same blobs.
    static func addSubmodule(to repo: String, root: String) throws {
        let origin = root + "/sub-origin"
        try R4Git.setup(["init", "-q", "-b", "main", origin], in: root)
        try R4Git.setup(["config", "user.name", "R4 Sub"], in: origin)
        try R4Git.setup(["config", "user.email", "r4-sub@example.invalid"], in: origin)
        try R4Paths.write(origin + "/s.txt", "s1\n")
        try R4Git.setup(["add", "-A"], in: origin)
        try R4Git.setup(["commit", "-q", "-m", "s1"], in: origin)
        try R4Paths.write(origin + "/s.txt", "s1\ns2\n")
        try R4Git.setup(["commit", "-q", "-a", "-m", "s2"], in: origin)
        try R4Git.setup(
            ["-c", "protocol.file.allow=always", "submodule", "--quiet", "add", "../sub-origin", "sub"], in: repo)
        try R4Git.setup(["commit", "-q", "-m", "submodule"], in: repo)
    }

    static func repositorySteps(_ repo: String, root: String, kind: R4Kind) throws {
        switch kind {
        case .packedRefs:
            try R4Git.setup(["branch", "packed-one"], in: repo)
            try R4Git.setup(["tag", "packed-tag", "HEAD~1"], in: repo)
            try R4Git.setup(["pack-refs", "--all"], in: repo)
        case .submodule:
            try addSubmodule(to: repo, root: root)
        case .excludesFileCopy:
            // Named relatively, so each checkout reads the file in its own work tree (git: relative to the work tree's
            // top; the builder: `ProfilePaths.expand` against the work tree); each checkout gets one (`checkoutSteps`). A
            // file in ANOTHER work tree is refused for staging (r1r6-fix-1), pinned by GitRunnerHardeningTests'
            // `stagingRefusedInALinkedCheckoutWhenTheExcludesFileIsInAnotherWorkTree` (integration round 4a, N2).
            try R4Paths.write(repo + "/.r4-excludes", "secret.txt\n")
            try R4Git.setup(["config", "core.excludesFile", ".r4-excludes"], in: repo)
        case .identityInConfigWorktree, .sparseLinkedWorktreeBesideFullMain:
            try R4Git.setup(["config", "extensions.worktreeConfig", "true"], in: repo)
        default:
            break
        }
    }

    static func checkoutSteps(_ path: String, role: R4Role, kind: R4Kind) throws {
        switch kind {
        case .splitIndex:
            // What this kind exercises (round 5a, item 3; verified with git 2.47.3): with `core.splitIndex=true` in the
            // repository's config, plain git makes both checkouts' indexes REAL split indexes here (a `link` extension and a
            // `sharedindex.<hash>` file; the later plain `mv` of `makeDirty` keeps them split). The runner pins
            // `core.splitIndex=false` on every call, the plain twin included (it builds the same argv), and git rewrites a
            // split index as an ordinary one on its next write, so the first write of a sequence (`add -A`) converts both
            // copies the same way. The index guard (`GitIndexFile`, `.splitIndex` refusal) only sees the index of a call
            // that runs on the app's checked copy (here: the merges and the stash), which by then is an ordinary index. So
            // the kind passes without a refusal and shows that the pin makes the runner's results equal to the plain twin's
            // on a user's split index; the guard's own refusal of a `link` extension is pinned by `GitIndexFileTests`.
            try R4Git.setup(["update-index", "--split-index"], in: path)
        case .untrackedCache:
            try R4Git.setup(["update-index", "--untracked-cache"], in: path)
        case .coneSparseInRepositoryConfig:
            // The sparse keys in `<C>/config` (no worktreeConfig); each checkout's own pattern file.
            if role == .main {
                try R4Git.setup(["config", "core.sparseCheckout", "true"], in: path)
                try R4Git.setup(["config", "core.sparseCheckoutCone", "true"], in: path)
            }
            let gitDirectory = try R4Git.setup(["rev-parse", "--absolute-git-dir"], in: path).trimmed
            try R4Paths.write(gitDirectory + "/info/sparse-checkout", "/*\n!/*/\n/a/\n")
            try R4Git.setup(["read-tree", "-mu", "HEAD"], in: path)
        case .sparseInConfigWorktree:
            try R4Git.setup(["sparse-checkout", "set", "--cone", "a"], in: path)
        case .sparseIndex:
            let started = try R4Git.run(["sparse-checkout", "init", "--cone", "--sparse-index"], in: path)
            guard started.status == 0 else { throw R4Skip("this git has no sparse index (git 2.32 and later has)") }
            try R4Git.setup(["sparse-checkout", "set", "a"], in: path)
        case .sparseLinkedWorktreeBesideFullMain:
            if role == .linked { try R4Git.setup(["sparse-checkout", "set", "--cone", "a"], in: path) }
        case .identityInConfigWorktree:
            if role == .linked {
                try R4Git.setup(["config", "--worktree", "user.name", "R4 Linked"], in: path)
                try R4Git.setup(["config", "--worktree", "user.email", "r4-linked@example.invalid"], in: path)
            }
        case .mergeInProgress:
            _ = try R4Git.run(["merge", "-q", "conflict-src"], in: path)
        case .stashPresent:
            try R4Paths.write(path + "/a.txt", "stashed in \(role.rawValue)\n")
            try R4Git.setup(["stash", "push", "-q", "-m", "present in \(role.rawValue)"], in: path)
        case .symlinks:
            try FileManager.default.createSymbolicLink(
                atPath: path + "/link-\(role.rawValue)", withDestinationPath: "a/1")
        case .submodule:
            if role == .linked {
                try R4Git.setup(["-c", "protocol.file.allow=always", "submodule", "--quiet", "update", "--init"], in: path)
            }
            // A moved and a dirty gitlink.
            try R4Git.setup(["checkout", "-q", "HEAD~1"], in: path + "/sub")
            try R4Paths.write(path + "/sub/s.txt", "edited in \(role.rawValue)\n")
            try R4Paths.write(path + "/sub/dirty.txt", "dirty\n")
        default:
            break
        }
    }

    /// Modified, added, deleted, renamed (staged), untracked, ignored, CRLF and stat-dirty files, and the kind's own.
    static func makeDirty(_ path: String, role: R4Role, kind: R4Kind) throws {
        let suffix = role.rawValue
        try R4Paths.append(path + "/a.txt", "dirty in \(suffix)\n")
        try R4Paths.write(path + "/new-\(suffix).txt", "new\n")
        if R4Paths.exists(path + "/b/1") { try FileManager.default.removeItem(atPath: path + "/b/1") }
        _ = try R4Git.run(["mv", "a/2", "a/2-moved"], in: path)
        try R4Paths.write(path + "/ignored.txt", "ignored\n")
        try R4Paths.write(path + "/debug.log", "log\n")
        try R4Paths.write(path + "/crlf-\(suffix).txt", "x\r\ny\r\n")
        if R4Paths.exists(path + "/b/2") { try R4Paths.touch(path + "/b/2") }
        switch kind {
        case .excludesFileCopy:
            // Each checkout's own excludes file (the kind names it relatively; integration round 4a, N2).
            try R4Paths.write(path + "/.r4-excludes", "secret.txt\n")
            try R4Paths.write(path + "/secret.txt", "keep out\n")
        case .fileModeOff: try R4Paths.setMode(path + "/a.txt", 0o755)
        case .executableBits: try R4Paths.setMode(path + "/run.sh", 0o644)
        default: break
        }
    }
}

// MARK: The turn-end reads

private enum R4TurnEnd {
    static func commands(base: String) -> [[String]] {
        [
            ["status", "--porcelain=v2", "--untracked-files=all"],
            ["-c", "core.quotePath=false", "diff", "--name-only", "--diff-filter=U"],
            ["diff", "--numstat", base, "--"],
            ["-c", "core.quotePath=false", "ls-files", "--others", "--exclude-standard"],
            ["rev-list", "--left-right", "--count", "\(base)...HEAD"],
            ["-c", "core.quotePath=false", "diff", "--name-status", "--find-renames", base, "--"],
            ["diff", base, "--"],
            ["diff", "--name-only", base, "--"],
        ]
    }

    /// The turn-end reads through the runner and plainly, in the same checkout, then the untracked files' `--no-index`
    /// counts (the sixth read, once per untracked file; the first four of them).
    static func compare(in cwd: String, base: String, commonDirectory: String, label: String) async throws {
        var untracked: [String] = []
        for arguments in commands(base: base) {
            let result = try await compareOne(arguments, in: cwd, commonDirectory: commonDirectory, label: label)
            if arguments.contains("--others") {
                untracked = result.stdout.split(separator: "\n").map(String.init)
            }
        }
        for path in untracked.prefix(4) {
            try await compareOne(
                ["diff", "--numstat", "--no-index", "--", "/dev/null", path], in: cwd, commonDirectory: commonDirectory,
                label: label)
        }
    }

    @discardableResult
    static func compareOne(_ arguments: [String], in cwd: String, commonDirectory: String, label: String) async throws
        -> R4Result
    {
        let shown = "git " + arguments.joined(separator: " ")
        let app = await R4App.run(arguments, in: cwd)
        #expect(app.refusal == nil && app.failure == nil, "\(label): \(shown) did not run through the profile: \(app.summary)")
        let plain = try await R4Twin.run(
            arguments, in: cwd, userGlobal: R4Profile.userGlobal(commonDirectory: commonDirectory))
        #expect(app.status == plain.status, "\(label): \(shown) exited \(app.status) through the profile, \(plain.status) plainly")
        #expect(
            app.stdout == plain.stdout,
            "\(label): \(shown) printed other bytes through the profile\nprofile:\n\(app.stdout)\nplain:\n\(plain.stdout)")
        return app
    }
}

// MARK: Write sequences on two copies

private enum R4Step: Sendable {
    /// Through the runner in the profile copy and plainly in the plain copy: the exit statuses must match.
    case git([String], at: R4Role? = nil)
    /// A merge the runner's gate refuses because the index holds a submodule entry (round 5a, `mergeWithGitlink`): only the
    /// profile copy gets the call; it must be refused with that case and leave the copy as it was. The plain copy is not
    /// run, so the two copies stay identical and every step after it still compares like for like.
    case refusedMerge([String], at: R4Role? = nil)
    /// As `git`, and the outputs must match too.
    case read([String], at: R4Role? = nil)
    /// Plain git in both copies (fixture setup inside a sequence).
    case setup([String], at: R4Role? = nil, mayFail: Bool = false)
    case write(String, String, at: R4Role? = nil)
    case chmod(String, Int, at: R4Role? = nil)
    case remove(String, at: R4Role? = nil)
    /// Both copies' snapshots must match.
    case checkpoint(String)
}

private enum R4Sequence {
    static let unsigned = ["-c", "commit.gpgsign=false"]

    /// The operations of 3.12.5 from one checkout; branch names carry the checkout so the two never meet.
    static func standard(kind: R4Kind, checkout: R4Role) -> [R4Step] {
        let own = checkout == .main ? "main" : "wt"
        let x = checkout == .main ? "m" : "l"
        // A merge that is not `--ff-only`, in a repository whose index holds a gitlink, is refused by the runner (round 5a,
        // h3-d-fix-3 item 5): for the submodule kind the merge steps below expect that refusal and no change, and the plain
        // copy skips them (see `R4Step.refusedMerge`). Every other step of the kind still runs on both copies.
        func merge(_ arguments: [String]) -> R4Step {
            kind == .submodule ? .refusedMerge(arguments) : .git(arguments)
        }
        var steps: [R4Step] = [
            .write("seq-one.txt", "one\n"),
            .git(["add", "-A"]),
            .git(unsigned + ["commit", "-q", "-m", "r4 one"]),
        ]
        if kind.stashes {
            steps += [
                .write("a.txt", "stashed change \(x)\n"),
                .write("seq-untracked.txt", "untracked\n"),
                .git(["stash", "push", "-q", "-u", "-m", "r4 stash"]),
                .git(["stash", "pop", "-q"]),
                .git(["add", "-A"]),
                .git(unsigned + ["commit", "-q", "-m", "r4 two"]),
            ]
        }
        steps += [
            .git(["branch", "side-\(x)"]),
            .git(["checkout", "-q", "side-\(x)"]),
            .write("seq-side.txt", "side\n"),
            .git(["add", "seq-side.txt"]),
            .git(unsigned + ["commit", "-q", "-m", "r4 side"]),
            .git(["checkout", "-q", own]),
            .write("a.txt", "scribble\n"),
            .git(["checkout", "-q", "--", "a.txt"]),
            merge(unsigned + ["merge", "--no-ff", "-q", "-m", "r4 merge side", "side-\(x)"]),
            .git(["branch", "conflict-\(x)"]),
            .git(["checkout", "-q", "conflict-\(x)"]),
            .write("seq-c.txt", "theirs\n"),
            .git(["add", "seq-c.txt"]),
            .git(unsigned + ["commit", "-q", "-m", "r4 theirs"]),
            .git(["checkout", "-q", own]),
            .write("seq-c.txt", "ours\n"),
            .git(["add", "seq-c.txt"]),
            .git(unsigned + ["commit", "-q", "-m", "r4 ours"]),
            merge(unsigned + ["merge", "-q", "conflict-\(x)"]),
            .checkpoint("a conflicting merge"),
            .git(["merge", "--abort"]),
            merge(unsigned + ["merge", "-q", "conflict-\(x)"]),
            .write("seq-c.txt", "resolved\n"),
            .git(["add", "seq-c.txt"]),
            .git(unsigned + ["commit", "-q", "-m", "r4 resolved"]),
            .git(["reset", "-q", "--hard", "HEAD~1"]),
            merge(unsigned + ["merge", "-q", "conflict-\(x)"]),
        ]
        // Round 6d (pin a21): rerere does NOT replay the recorded resolution under the profile (nor in the twin, which
        // runs under the same pins): both copies still hold the conflict here, and the checkpoint says they match.
        if kind == .rerere { steps.append(.checkpoint("rerere not replaying the resolution it would have recorded")) }
        steps += [
            .git(["merge", "--abort"]),
            .git(["branch", "base-\(x)"]),
            .write("seq-three.txt", "three\n"),
            .git(["add", "seq-three.txt"]),
            .git(unsigned + ["commit", "-q", "-m", "r4 three"]),
            .git(["checkout", "-q", "base-\(x)"]),
            .write("seq-base.txt", "base\n"),
            .git(["add", "seq-base.txt"]),
            .git(unsigned + ["commit", "-q", "-m", "r4 base"]),
            .git(["checkout", "-q", own]),
            .git(unsigned + ["rebase", "-q", "base-\(x)"]),
            .git(["branch", "-D", "side-\(x)"]),
            .git(["update-ref", "refs/heads/r4-ref-\(x)", "HEAD"]),
            .git(["worktree", "add", "-q", "-b", "new-\(x)", "<ROOT>/new-\(x)", "HEAD"]),
            .git(["remote", "add", "r4remote", "<ROOT>/remote.git"]),
        ]
        if kind.pushes {
            steps += [
                .git(["push", "-q", "-u", "r4remote", "HEAD"]),
                .git(["branch", "--track", "tracked-\(x)", "r4remote/\(own)"]),
            ]
        }
        return steps
    }

    /// Runs `steps` in both copies of `pair` from `role`'s checkout (a step's own `at` wins), then compares the end state
    /// and checks that nothing outside the layout appeared in the profile.
    static func run(_ steps: [R4Step], pair: R4Pair, role: R4Role, label: String) async throws {
        for step in steps {
            switch step {
            case .git(let arguments, let at):
                try await both(arguments, role: at ?? role, pair: pair, label: label, comparesOutput: false)
            case .refusedMerge(let arguments, let at):
                try await refusedMerge(arguments, role: at ?? role, pair: pair, label: label)
            case .read(let arguments, let at):
                try await both(arguments, role: at ?? role, pair: pair, label: label, comparesOutput: true)
            case .setup(let arguments, let at, let mayFail):
                let place = at ?? role
                for fixture in [pair.plain, pair.profile] {
                    let result = try R4Git.run(
                        arguments.map { fixture.substitute($0, role: place) }, in: fixture.path(place))
                    if result.status != 0 && !mayFail {
                        throw R4Failure("\(label): setup git \(arguments.joined(separator: " ")) failed: \(result.stderr)")
                    }
                }
            case .write(let path, let text, let at):
                for fixture in [pair.plain, pair.profile] {
                    try R4Paths.write(fixture.resolve(path, role: at ?? role), text)
                }
            case .chmod(let path, let mode, let at):
                for fixture in [pair.plain, pair.profile] {
                    try R4Paths.setMode(fixture.resolve(path, role: at ?? role), mode)
                }
            case .remove(let path, let at):
                for fixture in [pair.plain, pair.profile] { R4Paths.remove(fixture.resolve(path, role: at ?? role)) }
            case .checkpoint(let name):
                try compare(name, pair: pair, label: label)
            }
        }
        try compare("the end", pair: pair, label: label)
        let stray = R4Profile.unexpectedEntries(commonDirectory: pair.profile.commonDirectory)
        #expect(stray.isEmpty, "\(label): entries outside the layout of 3.12.2 appeared in the profile: \(stray)")
    }

    /// `R4Step.refusedMerge`: the profile copy's merge is refused as `mergeWithGitlink` (nothing spawned) and the copy's
    /// snapshot (refs, reflogs, objects, index entries, work trees, git directory) is what it was before.
    private static func refusedMerge(_ arguments: [String], role: R4Role, pair: R4Pair, label: String) async throws {
        let shown = "git " + arguments.joined(separator: " ")
        let before = try R4Snapshot.take(pair.profile)
        let app = await R4App.run(
            arguments.map { pair.profile.substitute($0, role: role) }, in: pair.profile.path(role))
        if case .mergeWithGitlink(repositoryHash: _)? = app.refusal {
        } else {
            Issue.record("\(label): \(shown) was not refused for the submodule entry: \(app.summary)")
        }
        #expect(app.status == -1, "\(label): \(shown) ran: \(app.summary)")
        let after = try R4Snapshot.take(pair.profile)
        for key in Set(before.keys).union(after.keys).sorted() where before[key] != after[key] {
            Issue.record(
                Comment(rawValue: "\(label): the refused \(shown) changed \(key)\nbefore:\n\(before[key] ?? "<absent>")\n"
                    + "after:\n\(after[key] ?? "<absent>")"))
        }
    }

    private static func both(
        _ arguments: [String], role: R4Role, pair: R4Pair, label: String, comparesOutput: Bool
    ) async throws {
        let shown = "git " + arguments.joined(separator: " ")
        let app = await R4App.run(
            arguments.map { pair.profile.substitute($0, role: role) }, in: pair.profile.path(role))
        let plain = try await R4Twin.run(
            arguments.map { pair.plain.substitute($0, role: role) }, in: pair.plain.path(role),
            userGlobal: R4Profile.userGlobal(commonDirectory: pair.profile.commonDirectory))
        #expect(app.refusal == nil && app.failure == nil, "\(label): \(shown) did not run through the profile: \(app.summary)")
        #expect(
            app.status == plain.status,
            Comment(rawValue: "\(label): \(shown) exited \(app.status) through the profile, \(plain.status) plainly\n"
                + "profile: \(app.stderr)\nplain: \(plain.stderr)"))
        if comparesOutput {
            #expect(
                pair.profile.normalize(app.stdout) == pair.plain.normalize(plain.stdout),
                "\(label): \(shown) printed other bytes through the profile\nprofile:\n\(app.stdout)\nplain:\n\(plain.stdout)")
        }
    }

    private static func compare(_ name: String, pair: R4Pair, label: String) throws {
        let plain = try R4Snapshot.take(pair.plain)
        let profile = try R4Snapshot.take(pair.profile)
        for key in Set(plain.keys).union(profile.keys).sorted() where plain[key] != profile[key] {
            Issue.record(
                Comment(rawValue: "\(label), at \(name): \(key) differs through the profile\nplain:\n\(plain[key] ?? "<absent>")\n"
                    + "profile:\n\(profile[key] ?? "<absent>")"))
        }
    }
}

/// What 3.12.5 compares: refs, reflogs, objects, index entries, work trees, the admin directories' bytes and the repository
/// config, with the copy's own root written `<ROOT>`.
private enum R4Snapshot {
    static func take(_ fixture: R4Fixture) throws -> [String: String] {
        var sections: [String: String] = [:]
        let repo = fixture.repo
        func git(_ arguments: [String], in cwd: String) throws -> String {
            let result = try R4Git.run(arguments, in: cwd)
            return fixture.normalize("exit \(result.status)\n" + result.stdout)
        }
        let refs = try R4Git.run(["for-each-ref", "--format=%(refname) %(objectname) %(symref)"], in: repo)
        sections["refs"] = fixture.normalize(refs.stdout)
        for line in refs.stdout.split(separator: "\n") {
            guard let name = line.split(separator: " ").first.map(String.init) else { continue }
            sections["reflog \(name)"] = try git(["reflog", "show", "--format=%H %gs", name], in: repo)
        }
        sections["objects"] = try git(["cat-file", "--batch-all-objects", "--batch-check"], in: repo)
        sections["config"] = configListing(fixture.commonDirectory + "/config", fixture: fixture)
        let list = try R4Git.run(["worktree", "list", "--porcelain"], in: repo)
        sections["worktree list"] = fixture.normalize(list.stdout)
        let worktrees = list.stdout.split(separator: "\n").compactMap { line -> String? in
            line.hasPrefix("worktree ") ? String(line.dropFirst("worktree ".count)) : nil
        }
        for path in worktrees where R4Paths.exists(path) {
            let label = fixture.normalize(path)
            sections["index \(label)"] = try git(["ls-files", "-s"], in: path)
            sections["skip-worktree bits \(label)"] = try git(["ls-files", "-t"], in: path)
            sections["line endings \(label)"] = try git(["ls-files", "--eol"], in: path)
            sections["status \(label)"] = try git(["status", "--porcelain=v2", "--untracked-files=all"], in: path)
            sections["HEAD reflog \(label)"] = try git(["reflog", "show", "--format=%H %gs", "HEAD"], in: path)
            sections["work tree \(label)"] = tree(path, fixture: fixture, isGitDirectory: false)
        }
        sections["git directory"] = tree(fixture.commonDirectory, fixture: fixture, isGitDirectory: true)
        sections["loose objects"] = looseObjects(fixture.commonDirectory + "/objects")
        sections["remote"] = try git(["for-each-ref", "--format=%(refname) %(objectname)"], in: fixture.root + "/remote.git")
        return sections
    }

    /// Each key's values in order, keys sorted: the replay must leave the values plain git writes.
    static func configListing(_ path: String, fixture: R4Fixture) -> String {
        guard let result = try? R4Git.run(["config", "--file", path, "--null", "--list"], in: fixture.root) else {
            return "unreadable"
        }
        var grouped: [String: [String]] = [:]
        for entry in HostGitReadRepository.parseListing(Array(result.stdout.utf8)) {
            grouped[entry.key, default: []].append(entry.value ?? "<valueless>")
        }
        return grouped.keys.sorted()
            .map { fixture.normalize("\($0)=" + grouped[$0, default: []].joined(separator: "|")) }
            .joined(separator: "\n")
    }

    /// A work tree (its main checkout's `.git` folder left to the git-directory section, a `.git` pointer file shown), or
    /// the common directory with its worktrees' admin directories, less what other sections compare (objects, refs,
    /// reflogs, the config) and what is random or stat data (reftable tables, lock files, the index's bytes).
    static func tree(_ path: String, fixture: R4Fixture, isGitDirectory: Bool) -> String {
        var lines: [String] = []
        walk(path, relative: "", fixture: fixture, isGitDirectory: isGitDirectory, lines: &lines)
        return lines.sorted().joined(separator: "\n")
    }

    private static let skippedDirectories: Set<String> = ["objects", "refs", "logs", "reftable", "hooks", "modules", "lfs"]
    private static let skippedFiles: Set<String> = ["config", "description", "packed-refs", "gc.log", "gc.pid"]

    private static func walk(
        _ directory: String, relative: String, fixture: R4Fixture, isGitDirectory: Bool, lines: inout [String]
    ) {
        for name in R4Paths.children(directory) {
            let full = directory + "/" + name
            let path = relative.isEmpty ? name : relative + "/" + name
            let attributes = (try? FileManager.default.attributesOfItem(atPath: full)) ?? [:]
            let type = attributes[.type] as? FileAttributeType
            let mode = ((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
            if type == .typeDirectory {
                if isGitDirectory && skippedDirectories.contains(name) { continue }
                if !isGitDirectory && relative.isEmpty && name == ".git" { continue }
                walk(full, relative: path, fixture: fixture, isGitDirectory: isGitDirectory, lines: &lines)
            } else if type == .typeSymbolicLink {
                let target = (try? FileManager.default.destinationOfSymbolicLink(atPath: full)) ?? "?"
                lines.append("link \(path) -> \(fixture.normalize(target))")
            } else if type == .typeRegular {
                if isGitDirectory {
                    if skippedFiles.contains(name) || name.hasSuffix(".lock") || name.hasPrefix("sharedindex.") { continue }
                    if name == "index" {
                        lines.append("file \(path) \(String(mode, radix: 8))")
                        continue
                    }
                }
                let data = FileManager.default.contents(atPath: full) ?? Data()
                if isGitDirectory || name == ".git" {
                    let text = fixture.normalize(String(decoding: data, as: UTF8.self))
                    let shown = name == ".git" ? " " + text : ""
                    lines.append("file \(path) \(String(mode, radix: 8)) \(R4Digest.of(Data(text.utf8)))" + shown)
                } else {
                    lines.append("file \(path) \(String(mode, radix: 8)) \(R4Digest.of(data))")
                }
            } else {
                lines.append("other \(path)")
            }
        }
    }

    /// The loose objects' names and modes (`core.sharedRepository`).
    static func looseObjects(_ objects: String) -> String {
        var lines: [String] = []
        for directory in R4Paths.children(objects) where directory.count == 2 {
            for name in R4Paths.children(objects + "/" + directory) {
                let attributes = try? FileManager.default.attributesOfItem(atPath: objects + "/" + directory + "/" + name)
                let mode = ((attributes?[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
                lines.append("\(directory)/\(name) \(String(mode, radix: 8))")
            }
        }
        return lines.sorted().joined(separator: "\n")
    }
}

// MARK: The honest-result keys (H3-D92) and the output keys

// MARK: Hostile repositories and markers

/// Marker programs in `<suite>/outside/<uuid>`, outside the agent-writable folder; each appends its word to `markers.log`.
private struct R4Markers: Sendable {
    let folder: String

    var log: String { folder + "/markers.log" }

    static func make() throws -> R4Markers {
        let folder = try R4Context.requireSuite().base + "/outside/" + UUID().uuidString
        try R4Paths.makeDirectory(folder)
        return R4Markers(folder: folder)
    }

    /// A program that appends `word`, copies its input to its output when `passStdin` (a filter), and exits 0.
    @discardableResult
    func program(_ word: String, passStdin: Bool = false) throws -> String {
        let path = folder + "/marker-" + word
        try hook(at: path, word: word, passStdin: passStdin)
        return path
    }

    func hook(at path: String, word: String, passStdin: Bool = false) throws {
        try R4Paths.write(path, "#!/bin/sh\necho \(word) >> '\(log)'\n" + (passStdin ? "cat\n" : "") + "exit 0\n")
        try R4Paths.setMode(path, 0o755)
    }

    func words() -> [String] {
        (R4Paths.read(log) ?? "").split(separator: "\n").map(String.init)
    }

    func clear() {
        R4Paths.remove(log)
    }

    func remove() {
        R4Paths.remove(folder)
    }
}

private enum R4Hostile {
    static let events = [
        "pre-commit", "prepare-commit-msg", "commit-msg", "post-commit", "post-checkout", "post-merge", "pre-merge-commit",
        "pre-rebase", "post-rewrite", "reference-transaction", "post-index-change", "pre-push", "pre-auto-gc",
        "push-to-checkout",
    ]

    /// Program keys of every kind the closed list names, each a marker, in the repository's own config; a hooks path and
    /// the hooks directory both full of markers; configured hooks for every event and the decoys of chain 12.
    static func install(in fixture: R4Fixture, markers: R4Markers) throws {
        let repo = fixture.repo
        let hooksPath = markers.folder + "/hooks"
        for event in events {
            try markers.hook(at: hooksPath + "/" + event, word: "hooks-path-" + event)
            try markers.hook(at: fixture.commonDirectory + "/hooks/" + event, word: "hooks-directory-" + event)
        }
        var entries: [(String, String)] = [
            ("core.hooksPath", hooksPath), ("core.fsmonitor", try markers.program("fsmonitor")),
            ("filter.r4f.clean", try markers.program("clean", passStdin: true)),
            ("filter.r4f.smudge", try markers.program("smudge", passStdin: true)),
            ("diff.r4d.textconv", try markers.program("textconv")), ("diff.r4d.command", try markers.program("diff-command")),
            ("merge.r4m.driver", try markers.program("merge-driver") + " %O %A %B"),
            ("core.sshCommand", try markers.program("ssh")), ("credential.helper", try markers.program("credential-helper")),
            ("core.pager", try markers.program("pager")), ("core.editor", try markers.program("editor")),
            ("sequence.editor", try markers.program("sequence-editor")),
            ("hook.r4.command", try markers.program("configured-hook")),
        ]
        for event in ["pre-commit", "post-commit", "post-index-change", "reference-transaction", "post-checkout"] {
            entries.append(("hook.\(event).command", try markers.program("decoy-" + event)))
        }
        for (key, value) in entries { try R4Git.setup(["config", key, value], in: repo) }
        for event in events { try R4Git.setup(["config", "--add", "hook.r4.event", event], in: repo) }
    }

    /// The turn-end reads through the runner only; each must run (not be refused).
    static func turnEnd(in cwd: String, base: String) async throws {
        var untracked: [String] = []
        for arguments in R4TurnEnd.commands(base: base) {
            let result = await R4App.run(arguments, in: cwd)
            #expect(result.refusal == nil && result.failure == nil, "\(arguments): \(result.summary)")
            if arguments.contains("--others") { untracked = result.stdout.split(separator: "\n").map(String.init) }
        }
        for path in untracked.prefix(4) {
            _ = await R4App.run(["diff", "--numstat", "--no-index", "--", "/dev/null", path], in: cwd)
        }
    }

    /// Calls through the runner; a hostile verb may fail (a conflict), but none may be refused or error.
    static func call(_ calls: [(String, [String])]) async throws {
        for (cwd, arguments) in calls {
            let result = await R4App.run(arguments, in: cwd)
            #expect(result.refusal == nil && result.failure == nil, "\(arguments): \(result.summary)")
        }
    }
}

// MARK: A local listener that counts connections

#endif

/// Landing 1b, class T: inside `R4TestScope`, runs one test where the origin pin governs nothing (`testIgnoresThePin`; the
/// trust and the roots are the suite's), so the repositories of the test keep the remotes the equivalence with plain git is
/// about (the inside-root behaviour of the same calls is `OriginPinProfileTests` and `OriginPinRedirectTests`).
private struct R4OutsideThePinsReach: TestTrait, TestScoping {
    func provideScope(
        for test: Test, testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        try await HostGitOriginPinRules.$testIgnoresThePin.withValue(true) {
            try await function()
        }
    }
}
