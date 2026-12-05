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

    @Test func everyDocumentedKeyIsClassified() throws {
        let url = try #require(
            Bundle.module.url(forResource: "git-config-keys", withExtension: "txt", subdirectory: "Fixtures"))
        let text = try String(contentsOf: url, encoding: .utf8)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        let keys = lines.filter { !$0.hasPrefix("#") }
        #expect(!keys.isEmpty)

        let carried = Set(keys.filter { key in
            HostGitProfileKeys.carried.contains { HostGitProfileKeys.matches($0, key: key, caseInsensitiveSubsection: false) }
        })
        let neverCarried = Set(keys.filter { key in
            HostGitProfileKeys.neverCarried.contains {
                HostGitProfileKeys.matches($0, key: key, caseInsensitiveSubsection: true)
            }
        })
        let irrelevant = Set(keys.filter { key in
            HostGitProfileKeys.irrelevant.contains {
                HostGitProfileKeys.matches($0, key: key, caseInsensitiveSubsection: false)
            }
        })
        let unclassified = keys.filter { !carried.contains($0) && !neverCarried.contains($0) && !irrelevant.contains($0) }
        #expect(unclassified.isEmpty, "documented keys that no list classifies: \(unclassified.joined(separator: ", "))")
        // The one overlap the constant's comment names, settled by precedence: never carried.
        let overlap = keys.filter { carried.contains($0) && neverCarried.contains($0) }
        #expect(overlap == ["fetch.fsck.skiplist"], "carried and neverCarried both match: \(overlap)")
        #expect(!HostGitProfileKeys.isCarried("fetch.fsck.skiplist"))

        // The header's counts (R6's) are the lists' counts against the file: a list changed without regenerating the
        // header, or the file changed without the lists, fails here.
        let header = R4KeyCounts.parse(lines.first { $0.hasPrefix("# Counts: ") } ?? "")
        #expect(header["keys"] == keys.count)
        #expect(header["carried"] == carried.count)
        #expect(header["neverCarried"] == neverCarried.count)
        #expect(header["irrelevant"] == irrelevant.count)
        #expect(header["none"] == unclassified.count)
        #expect(header["carried and neverCarried"] == overlap.count)
    }

    @Test func everyCarriedKeyHasAFixtureOrAReason() {
        let carried = HostGitProfileKeys.carried
        let exercised = Set(R4CarriedKeys.exercised)
        let reasons = R4CarriedKeys.reasons
        let neither = carried.filter { !exercised.contains($0) && reasons[$0] == nil }
        #expect(neither.isEmpty, "carried keys with no honest fixture in this file and no reason: \(neither)")
        let both = carried.filter { exercised.contains($0) && reasons[$0] != nil }
        #expect(both.isEmpty, "carried keys listed as exercised and given a reason: \(both)")
        let stale = (Array(exercised) + Array(reasons.keys)).filter { !carried.contains($0) }.sorted()
        #expect(stale.isEmpty, "entries that are no carried pattern any more: \(stale)")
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

    // Landing 1b, class T: the one kind whose app reads need an object the clone lacks. Inside a root without a pin the app has no
    // lazy fetch (the pin is the only promisor), so this kind runs where the origin pin does not govern; the inside-root
    // counterparts are `aPartialCloneWithAPinFetchesFromThePinAlone` and `aPartialCloneWithoutAPinFetchesNothing`.
    @Test(R4OutsideThePinsReach(), arguments: [Kind.partialClone], Checkout.allCases)
    func readProfileOutputsMatchNormalProfileForAPartialClone(kind: Kind, checkout: Checkout) async throws {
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

/// `.localGitTransport`: pushes and fetches through the runner name a repository at a local path.
@Suite("Host git read profile: writes and the after-steps (part R4)", R4SuiteScope(), R4TestScope(), .localGitTransport)
struct HostGitReadProfileWriteTests {
    typealias Kind = HostGitReadProfileMatrixTests.Kind
    typealias Checkout = HostGitReadProfileMatrixTests.Checkout

    enum HonestKey: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case attrTree, branchDescription, replaceRefs, addIgnoreErrors, mergeRenormalize, submoduleActive
        case mergeFastForward, diffOutput
        var testDescription: String { rawValue }
    }

    @Test(arguments: [Kind.ordinary, .sparseInConfigWorktree, .identityInConfigWorktree, .reftable], Checkout.allCases)
    func worktreeAddThroughProfileMatchesPlainGit(kind: Kind, checkout: Checkout) async throws {
        guard let pair = try R4Pair.make(
            "worktree-add", test: "worktreeAddThroughProfileMatchesPlainGit", { try R4Build.make(kind, at: $0) })
        else { return }
        defer { pair.remove() }
        if kind == .reftable {
            await r4ExpectReftableRefused(in: pair.profile.path(checkout), label: "worktree add, \(kind), \(checkout)")
            return
        }
        try await R4Sequence.run(
            [.git(["worktree", "add", "-q", "-b", "added", "<ROOT>/added", "HEAD"])], pair: pair, role: checkout,
            label: "worktree add from the \(checkout) checkout of \(kind)")
        // The new worktree's pointer names the repository, never the profile (the fix-up on gits before 2.48).
        let pointer = R4Paths.read(pair.profile.root + "/added/.git")?.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(pointer == "gitdir: \(pair.profile.commonDirectory)/worktrees/added")
        #expect(try R4Git.run(["status", "--porcelain"], in: pair.profile.root + "/added").status == 0)
    }

    // Landing 1b, class T: `push -u` and its replay are the subject; the test runs where the origin pin does not govern.
    @Test(R4OutsideThePinsReach(), arguments: Checkout.allCases)
    func pushSetUpstreamReplayedIntoRepositoryConfig(checkout: Checkout) async throws {
        guard let pair = try R4Pair.make(
            "push-u", test: "pushSetUpstreamReplayedIntoRepositoryConfig", { try R4Build.make(.ordinary, at: $0) })
        else { return }
        defer { pair.remove() }
        try await R4Sequence.run(
            [.git(["remote", "add", "r4remote", "<ROOT>/remote.git"]), .git(["push", "-q", "-u", "r4remote", "HEAD"])],
            pair: pair, role: checkout, label: "push -u from the \(checkout) checkout")
        let branch = pair.profile.branch(checkout)
        #expect(R4Config.get("branch.\(branch).remote", in: pair.profile) == "r4remote")
        #expect(R4Config.get("branch.\(branch).merge", in: pair.profile) == "refs/heads/\(branch)")
    }

    // Landing 1b, class T: the subject is the replay of a remote rename and remove, which needs the repository's remote in
    // the profile; it runs where the origin pin does not govern (the suite's folder is no agent-writable root for this test).
    @Test(R4OutsideThePinsReach()) func remoteRenameAndRemoveReplayed() async throws {
        guard let pair = try R4Pair.make(
            "remote-rename", test: "remoteRenameAndRemoveReplayed", { try R4Build.make(.ordinary, at: $0) })
        else { return }
        defer { pair.remove() }
        // `remote.<name>.proxy` is not carried: the rename must keep it in the repository's config, as plain git does.
        try await R4Sequence.run(
            [
                .git(["remote", "add", "r4a", "<ROOT>/remote.git"]),
                .setup(["config", "remote.r4a.proxy", "http://proxy.invalid:3128"]),
                .git(["remote", "rename", "r4a", "r4b"]),
                .checkpoint("after remote rename"),
                .git(["remote", "remove", "r4b"]),
            ],
            pair: pair, role: .main, label: "remote rename and remove")
        #expect(R4Config.get("remote.r4b.url", in: pair.profile) == nil)
        #expect(R4Config.get("remote.r4b.proxy", in: pair.profile) == nil)
    }

    // Landing 1b, class T: `branch --track` and its replay are the subject; the test runs where the origin pin does not govern.
    @Test(R4OutsideThePinsReach(), arguments: Checkout.allCases)
    func trackingBranchReplayed(checkout: Checkout) async throws {
        guard let pair = try R4Pair.make(
            "track", test: "trackingBranchReplayed", { try R4Build.make(.ordinary, at: $0) })
        else { return }
        defer { pair.remove() }
        let branch = pair.profile.branch(checkout)
        try await R4Sequence.run(
            [
                .git(["remote", "add", "r4remote", "<ROOT>/remote.git"]),
                .git(["push", "-q", "r4remote", "HEAD"]),
                .git(["branch", "--track", "tracked", "r4remote/\(branch)"]),
            ],
            pair: pair, role: checkout, label: "branch --track from the \(checkout) checkout")
        #expect(R4Config.get("branch.tracked.remote", in: pair.profile) == "r4remote")
        #expect(R4Config.get("branch.tracked.merge", in: pair.profile) == "refs/heads/\(branch)")
    }

    /// `push -u` and `branch --track` from a linked worktree whose `config.worktree` sets the same keys (H3-D87): the
    /// repository's config and the worktree's own file end as plain git leaves them.
    // Landing 1b, class T: `push -u` and `branch --track` are the subject; they run where the origin pin does not govern.
    @Test(R4OutsideThePinsReach()) func configWriteFromLinkedWorktreeMatchesPlainGit() async throws {
        guard let pair = try R4Pair.make(
            "linked-config", test: "configWriteFromLinkedWorktreeMatchesPlainGit",
            { try R4Build.make(.identityInConfigWorktree, at: $0) })
        else { return }
        defer { pair.remove() }
        try await R4Sequence.run(
            [
                .setup(["config", "--worktree", "branch.wt.remote", "elsewhere"]),
                .setup(["config", "--worktree", "push.default", "current"]),
                .git(["remote", "add", "r4remote", "<ROOT>/remote.git"]),
                .git(["push", "-q", "-u", "r4remote", "HEAD"]),
                .git(["branch", "--track", "tracked-l", "r4remote/wt"]),
            ],
            pair: pair, role: .linked, label: "config writes from a linked worktree with its own config.worktree")
        #expect(R4Config.get("branch.wt.remote", in: pair.profile) == "r4remote")
    }

    @Test(arguments: Checkout.allCases)
    func commonDirQueriesRunInPlainLocation(checkout: Checkout) async throws {
        let root = try R4Sandbox.make("common-dir")
        defer { R4Paths.remove(root) }
        let fixture = try R4Build.make(.ordinary, at: root, dirty: false)
        let cwd = fixture.path(checkout)
        let dataRoot = try #require(R4Context.dataRoot)
        let queries: [[String]] = [
            ["rev-parse", "--git-dir"], ["rev-parse", "--git-common-dir"], ["rev-parse", "--absolute-git-dir"],
            ["rev-parse", "--show-toplevel"], ["rev-parse", "--path-format=absolute", "--git-common-dir"],
            ["rev-parse", "--git-path", "objects"], ["rev-parse", "--git-path", "HEAD"],
            ["rev-parse", "--is-inside-work-tree"], ["rev-parse", "--show-cdup"],
        ]
        for query in queries {
            #expect(HostGitHardening.profileKind(of: query, hasLocation: true) == .inertQuery, "\(query)")
            let compared = try await R4TurnEnd.compareOne(
                query, in: cwd, commonDirectory: fixture.commonDirectory, label: "\(checkout) checkout")
            #expect(!compared.stdout.contains(dataRoot), "git \(query.joined(separator: " ")) answered with the profile")
        }
        let common = await R4App.run(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: cwd)
        #expect(R4Paths.canonical(common.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) == fixture.commonDirectory)
    }

    @Test func crlfRepositoryCommitsIdentically() async throws {
        guard let pair = try R4Pair.make(
            "crlf", test: "crlfRepositoryCommitsIdentically", { try R4Build.make(.autocrlf, at: $0) })
        else { return }
        defer { pair.remove() }
        try await R4Sequence.run(
            [
                .write("crlf-new.txt", "a\r\nb\r\n"),
                .git(["add", "-A"]),
                .git(R4Sequence.unsigned + ["commit", "-q", "-m", "crlf"]),
            ],
            pair: pair, role: .main, label: "a CRLF commit with core.autocrlf=true")
        #expect(try R4Git.run(["cat-file", "-p", "HEAD:crlf-new.txt"], in: pair.profile.repo).stdout == "a\nb\n")
    }

    @Test(arguments: Checkout.allCases)
    func excludesFileCopyMatchesPlainGit(checkout: Checkout) async throws {
        guard let pair = try R4Pair.make(
            "excludes", test: "excludesFileCopyMatchesPlainGit", { try R4Build.make(.excludesFileCopy, at: $0) })
        else { return }
        defer { pair.remove() }
        try await R4Sequence.run(
            [
                .read(["-c", "core.quotePath=false", "ls-files", "--others", "--exclude-standard"]),
                .read(["status", "--porcelain=v2", "--untracked-files=all"]),
                .git(["add", "-A"]),
                .git(R4Sequence.unsigned + ["commit", "-q", "-m", "everything but the excluded"]),
            ],
            pair: pair, role: checkout, label: "the repository's own excludes file, \(checkout) checkout")
        #expect(try R4Git.run(["ls-files", "secret.txt"], in: pair.profile.path(checkout)).stdout.isEmpty)
    }

    @Test(arguments: HonestKey.allCases)
    func honestResultKeysMatchPlainGit(key: HonestKey) async throws {
        guard let pair = try R4Pair.make("honest-\(key.rawValue)", test: "honestResultKeysMatchPlainGit", { root in
            let fixture = try R4Build.make(.ordinary, at: root, dirty: false)
            if key == .submoduleActive { try R4Build.addSubmodule(to: fixture.repo, root: root) }
            return fixture
        })
        else { return }
        defer { pair.remove() }
        try await R4Sequence.run(R4HonestKeys.steps(key), pair: pair, role: .main, label: "honest key \(key)")
    }

    @Test func sparseLinkedWorktreeMergeStaysInsideCone() async throws {
        guard let pair = try R4Pair.make("sparse-merge", test: "sparseLinkedWorktreeMergeStaysInsideCone", { root in
            let fixture = try R4Build.make(.sparseLinkedWorktreeBesideFullMain, at: root, dirty: false)
            // `other`, made in the full main checkout: a change and a new file outside the linked worktree's cone, one in it.
            try R4Git.setup(["checkout", "-q", "-b", "other"], in: fixture.repo)
            try R4Paths.write(fixture.repo + "/b/1", "b1 on other\n")
            try R4Paths.write(fixture.repo + "/b/new", "new on other\n")
            try R4Paths.write(fixture.repo + "/a/x", "x on other\n")
            try R4Git.setup(["add", "-A"], in: fixture.repo)
            try R4Git.setup(["commit", "-q", "-m", "other"], in: fixture.repo)
            try R4Git.setup(["checkout", "-q", "main"], in: fixture.repo)
            return fixture
        })
        else { return }
        defer { pair.remove() }
        try await R4Sequence.run(
            [.git(R4Sequence.unsigned + ["merge", "-q", "other"])], pair: pair, role: .linked,
            label: "a merge in a sparse linked worktree beside a full main checkout")
        let linked = pair.profile.linked
        #expect(!R4Paths.exists(linked + "/b/1"))
        #expect(!R4Paths.exists(linked + "/b/new"))
        #expect(R4Paths.exists(linked + "/a/x"))
        let flags = try R4Git.run(["ls-files", "-t", "b"], in: linked).stdout.split(separator: "\n")
        #expect(!flags.isEmpty && flags.allSatisfy { $0.hasPrefix("S ") }, "\(flags)")
    }

    @Test func perWorktreeIdentityStaysInItsWorktree() async throws {
        guard let pair = try R4Pair.make(
            "identity", test: "perWorktreeIdentityStaysInItsWorktree",
            { try R4Build.make(.identityInConfigWorktree, at: $0, dirty: false) })
        else { return }
        defer { pair.remove() }
        var steps: [R4Step] = []
        for (word, place) in [("m1", Checkout.main), ("l1", .linked), ("m2", .main)] {
            steps += [
                .write("identity-\(word).txt", "\(word)\n", at: place),
                .git(["add", "-A"], at: place),
                .git(R4Sequence.unsigned + ["commit", "-q", "-m", "identity \(word)"], at: place),
            ]
        }
        try await R4Sequence.run(steps, pair: pair, role: .main, label: "identity keys in one worktree's config.worktree")
        // An identity in the test process's environment would beat both files; the comparison above holds either way.
        let environment = ProcessInfo.processInfo.environment
        if environment["GIT_AUTHOR_NAME"] == nil && environment["GIT_COMMITTER_NAME"] == nil {
            let main = try R4Git.run(["log", "-1", "--format=%an|%cn", "main"], in: pair.profile.repo).trimmed
            let linked = try R4Git.run(["log", "-1", "--format=%an|%cn", "wt"], in: pair.profile.repo).trimmed
            #expect(main == "R4 Main|R4 Main")
            #expect(linked == "R4 Linked|R4 Linked")
        }
    }

    @Test func valuelessKeyStaysValueless() async throws {
        let root = try R4Sandbox.make("valueless")
        defer { R4Paths.remove(root) }
        let fixture = try R4Build.make(.ordinary, at: root, dirty: false)
        let repo = fixture.repo
        // Written by hand, as people and other tools do: git reads both as `true` (H3-D88).
        try R4Paths.append(fixture.commonDirectory + "/config", "[rerere]\n\tenabled\n[core]\n\tautocrlf\n")
        let warm = await R4App.run(["status", "--porcelain=v2"], in: repo)
        #expect(warm.refusal == nil && warm.failure == nil, "\(warm.summary)")
        let profile = R4Profile.directory(of: fixture.commonDirectory, adminDirectoryName: nil)
        // Round 6d (pin a21, `rerere.**` moved to `neverCarried`): `rerere.enabled` is no longer carried, so the
        // repository's valueless `[rerere] enabled` is not in the profile's config at all (the runner pins it off).
        // `core.autocrlf` stays the carried valueless key of this test.
        for key in ["core.autocrlf"] {
            let value = try R4Git.run(["config", "--file", profile + "/config", "--type=bool", "--get", key], in: root)
            #expect(value.trimmed == "true", "\(key) in the profile's config: \(value.stdout)\(value.stderr)")
        }
        let rerereInProfile = try R4Git.run(["config", "--file", profile + "/config", "--get-regexp", "^rerere\\."], in: root)
        #expect(rerereInProfile.stdout.isEmpty, "rerere in the profile's config: \(rerereInProfile.stdout)")
        // CRLF conversion is on in the profile: the blob holds LF.
        try R4Paths.write(repo + "/crlf.txt", "p\r\nq\r\n")
        let added = await R4App.run(["add", "crlf.txt"], in: repo)
        #expect(added.status == 0, "\(added.summary)")
        let committed = await R4App.run(R4Sequence.unsigned + ["commit", "-q", "-m", "crlf"], in: repo)
        #expect(committed.status == 0, "\(committed.summary)")
        #expect(try R4Git.run(["cat-file", "-p", "HEAD:crlf.txt"], in: repo).stdout == "p\nq\n")
        // Round 6d (pin a21): rerere is off under the profile even though the repository enables it, so a conflicting
        // merge records no preimage and writes nothing below `rr-cache` (git writes through links there). Before this
        // round the key was carried and the merge created `rr-cache`.
        let merged = await R4App.run(R4Sequence.unsigned + ["merge", "-q", "conflict-src"], in: repo)
        #expect(merged.refusal == nil && merged.status != 0, "\(merged.summary)")
        #expect(!R4Paths.exists(fixture.commonDirectory + "/rr-cache"))
        _ = await R4App.run(["merge", "--abort"], in: repo)
    }

    @Test func bareLocationProfileStaysBare() async throws {
        let root = try R4Sandbox.make("bare")
        defer { R4Paths.remove(root) }
        let source = try R4Build.make(.ordinary, at: root + "/source", dirty: false)
        // Outside the agent-writable root: the resolver takes a directory that is itself a bare repository only outside
        // every root (plan 3.5.1 step 7; inside one it is "no repository"). Integration round 4a, E24.
        let bare = try R4Context.requireSuite().base + "/outside/bare-\(UUID().uuidString).git"
        defer { R4Paths.remove(bare) }
        try R4Git.setup(["clone", "-q", "--bare", source.repo, bare], in: root)
        try R4Paths.write(source.repo + "/a.txt", "after the bare clone\n")
        try R4Git.setup(["commit", "-q", "-a", "-m", "after the bare clone"], in: source.repo)
        let newHead = try R4Git.setup(["rev-parse", "HEAD"], in: source.repo).trimmed

        let isBare = await R4App.run(["rev-parse", "--is-bare-repository"], in: bare)
        #expect(isBare.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true", "\(isBare.summary)")
        let verify = await R4App.run(["rev-parse", "--verify", "HEAD"], in: bare)
        #expect(verify.refusal == nil && verify.status == 0, "\(verify.summary)")
        let plainVerify = try R4Git.run(["rev-parse", "--verify", "HEAD"], in: bare)
        #expect(verify.stdout == plainVerify.stdout)
        let fetched = await R4App.run(["fetch", "-q", source.repo, "main:main"], in: bare)
        #expect(fetched.refusal == nil && fetched.status == 0, "\(fetched.summary)\n\(fetched.stderr)")
        #expect(try R4Git.run(["rev-parse", "refs/heads/main"], in: bare).trimmed == newHead)
        let profile = R4Profile.directory(of: R4Paths.canonical(bare), adminDirectoryName: nil)
        let bareKey = try R4Git.run(["config", "--file", profile + "/config", "--type=bool", "--get", "core.bare"], in: root)
        #expect(bareKey.trimmed == "true")
    }

    @Test func relativeWorktreesRepositoryKeepsTheProfile() async throws {
        guard let pair = try R4Pair.make(
            "relative", test: "relativeWorktreesRepositoryKeepsTheProfile",
            { try R4Build.make(.relativeWorktrees, at: $0) })
        else { return }
        defer { pair.remove() }
        for checkout in Checkout.allCases {
            try await R4TurnEnd.compare(
                in: pair.profile.path(checkout), base: pair.profile.base,
                commonDirectory: pair.profile.commonDirectory, label: "relative worktrees, \(checkout) checkout")
        }
        try await R4Sequence.run(
            [
                .write("seq-relative.txt", "relative\n"),
                .git(["add", "-A"]),
                .git(R4Sequence.unsigned + ["commit", "-q", "-m", "in a relative worktree"]),
            ],
            pair: pair, role: .linked, label: "a commit in a relative worktree")
        let pointer = R4Paths.read(pair.profile.linked + "/.git") ?? ""
        #expect(pointer.hasPrefix("gitdir: ") && !pointer.hasPrefix("gitdir: /"), "\(pointer)")
    }

    // Landing 1b, class T: the lazy fetch of a partial clone is the subject; it runs where the origin pin does not govern.
    @Test(R4OutsideThePinsReach()) func partialCloneLazyFetchThroughProfileMatchesPlainGit() async throws {
        guard let pair = try R4Pair.make(
            "partial", test: "partialCloneLazyFetchThroughProfileMatchesPlainGit",
            { try R4Build.make(.partialClone, at: $0) })
        else { return }
        defer { pair.remove() }
        let configBefore = R4Paths.read(pair.profile.commonDirectory + "/config")
        // `HEAD~1:b/2` was changed by HEAD, so its blob is not in a blob:none clone until something reads it.
        try await R4Sequence.run(
            [
                .read(["cat-file", "-p", "HEAD~1:b/2"]),
                .read(["diff", "--stat", "HEAD~1", "HEAD"]),
                .read(["log", "-p", "-1", "--format=%H %s", "HEAD~1"]),
            ],
            pair: pair, role: .main, label: "a partial clone's lazy fetch")
        #expect(R4Paths.read(pair.profile.commonDirectory + "/config") == configBefore)
        let present = try R4Git.run(
            ["cat-file", "-e", "HEAD~1:b/2"], in: pair.profile.repo, env: ["GIT_NO_LAZY_FETCH": "1"])
        #expect(present.status == 0, "the blob fetched through the profile is not in the repository's own store")
    }

    @Test func inertQueryNeverFetches() async throws {
        let listener = try R4Listener()
        defer { listener.stop() }
        let root = try R4Sandbox.make("inert-fetch")
        defer { R4Paths.remove(root) }
        let fixture = try R4Build.make(.ordinary, at: root, dirty: false)
        let repo = fixture.repo
        let head = try R4Git.setup(["rev-parse", "HEAD"], in: repo).trimmed
        let object = fixture.commonDirectory + "/objects/" + String(head.prefix(2)) + "/" + String(head.dropFirst(2))
        try #require(R4Paths.exists(object), "HEAD's commit is not a loose object")
        let partial: [(String, String)] = [
            ("core.repositoryformatversion", "1"), ("extensions.partialClone", "origin"),
            ("remote.origin.url", "http://127.0.0.1:\(listener.port)/r4.git"), ("remote.origin.promisor", "true"),
        ]
        for (key, value) in partial { try R4Git.setup(["config", key, value], in: repo) }
        try FileManager.default.removeItem(atPath: object)

        let inert: [[String]] = [
            ["rev-parse", "--git-dir"], ["rev-parse", "--show-toplevel"], ["rev-parse", "--is-inside-work-tree"],
            ["rev-parse", "--absolute-git-dir"], ["worktree", "list"],
        ]
        for query in inert {
            #expect(HostGitHardening.profileKind(of: query, hasLocation: true) == .inertQuery, "\(query)")
            _ = await R4App.run(query, in: repo)
        }
        // Changed on purpose in round 6e (review A2, finding D; the wiring step): a `config` read is profiled now (as
        // plain git it followed the repository's `include.path`); it still reads no object, so it still contacts no
        // promisor.
        let configRead = ["config", "--get", "remote.origin.url"]
        #expect(HostGitHardening.profileKind(of: configRead, hasLocation: true) == .appOwned)
        _ = await R4App.run(configRead, in: repo)
        #expect(listener.connections == 0, "an inert query contacted the promisor")

        // A peeling query is not inert: it runs in the profile, where a fetch is git's to make (H3-D73).
        let peel = ["rev-parse", "--verify", "--quiet", "HEAD^{commit}"]
        #expect(HostGitHardening.profileKind(of: peel, hasLocation: true) == .appOwned)
        let peeled = await R4App.run(peel, in: repo)
        #expect(peeled.refusal == nil && peeled.failure == nil, "\(peeled.summary)")
    }

    @Test(arguments: Checkout.allCases)
    func heldRefLockFailsLikePlainGit(checkout: Checkout) async throws {
        guard let pair = try R4Pair.make(
            "ref-lock", test: "heldRefLockFailsLikePlainGit", { try R4Build.make(.ordinary, at: $0) })
        else { return }
        defer { pair.remove() }
        let branch = pair.profile.branch(checkout)
        try await R4Sequence.run(
            [
                .write("<C>/refs/heads/\(branch).lock", ""),
                .write("seq-locked.txt", "locked\n"),
                .git(["add", "-A"]),
                .git(R4Sequence.unsigned + ["commit", "-q", "-m", "under a held ref lock"]),
                .checkpoint("with the ref lock held"),
                .remove("<C>/refs/heads/\(branch).lock"),
            ],
            pair: pair, role: checkout, label: "a held ref lock, \(checkout) checkout")
    }

    @Test(arguments: Checkout.allCases)
    func heldIndexLockFailsLikePlainGit(checkout: Checkout) async throws {
        guard let pair = try R4Pair.make(
            "index-lock", test: "heldIndexLockFailsLikePlainGit", { try R4Build.make(.ordinary, at: $0) })
        else { return }
        defer { pair.remove() }
        try await R4Sequence.run(
            [
                .write("<G>/index.lock", ""),
                .write("seq-locked.txt", "locked\n"),
                .git(["add", "-A"]),
                .checkpoint("with the index lock held"),
                .remove("<G>/index.lock"),
            ],
            pair: pair, role: checkout, label: "a held index lock, \(checkout) checkout")
    }

    /// The first critic's M1: `S/HEAD` is a link, so git's other-worktree guards see the real HEAD files from both kinds of
    /// worktree; each operation exits as plain git's does and leaves the same refs and HEADs.
    @Test func branchGuardsMatchPlainGitFromBothWorktreeKinds() async throws {
        guard let pair = try R4Pair.make(
            "guards", test: "branchGuardsMatchPlainGitFromBothWorktreeKinds",
            { try R4Build.make(.ordinary, at: $0, dirty: false) })
        else { return }
        defer { pair.remove() }
        let fromMain: [[String]] = [
            ["checkout", "-q", "wt"], ["switch", "-q", "wt"], ["branch", "-D", "wt"], ["branch", "-f", "wt", "HEAD~1"],
            ["worktree", "add", "-q", "<ROOT>/guard-main", "wt"], ["symbolic-ref", "HEAD", "refs/heads/main"],
            ["merge", "-q", "--ff-only", "wt"],
        ]
        let fromLinked: [[String]] = [
            ["checkout", "-q", "main"], ["switch", "-q", "main"], ["branch", "-D", "main"],
            ["branch", "-f", "main", "HEAD~1"], ["worktree", "add", "-q", "<ROOT>/guard-linked", "main"],
            ["rebase", "-q", "main"], ["checkout", "-q", "wt"], ["reset", "-q", "--hard", "HEAD"],
            ["merge", "-q", "--ff-only", "main"], ["symbolic-ref", "HEAD", "refs/heads/wt"],
            ["worktree", "remove", "--force", "<ROOT>/repo"], ["update-ref", "-d", "refs/heads/main"],
        ]
        let steps: [R4Step] = fromMain.map { R4Step.git($0, at: .main) } + [.checkpoint("after the guards from main")]
            + fromLinked.map { R4Step.git($0, at: .linked) }
        try await R4Sequence.run(steps, pair: pair, role: .main, label: "the branch guards")
    }

    @Test func branchRenameRefusedInProfile() async throws {
        let root = try R4Sandbox.make("rename")
        defer { R4Paths.remove(root) }
        let fixture = try R4Build.make(.ordinary, at: root, dirty: false)
        let refsBefore = try R4Git.run(["for-each-ref"], in: fixture.repo).stdout
        let forms: [([String], String)] = [
            (["branch", "-m", "main", "main2"], "branch -m"), (["branch", "-M", "wt", "wt2"], "branch -M"),
            (["branch", "--move", "wt", "wt3"], "branch --move"),
        ]
        for (arguments, argument) in forms {
            let result = await R4App.run(arguments, in: fixture.linked)
            #expect(result.refusal == .verbRefusedInProfile(argument: argument), "\(arguments): \(result.summary)")
        }
        #expect(try R4Git.run(["for-each-ref"], in: fixture.repo).stdout == refsBefore)
        #expect(R4Paths.read(fixture.commonDirectory + "/HEAD") == "ref: refs/heads/main\n")
        let profile = R4Profile.directory(of: fixture.commonDirectory, adminDirectoryName: "wt")
        if R4Paths.exists(profile) { #expect(R4Paths.isLink(profile + "/HEAD")) }
    }

    @Test func shallowWritingFlagsRefusedInProfile() async throws {
        let root = try R4Sandbox.make("shallow-flags")
        defer { R4Paths.remove(root) }
        let fixture = try R4Build.make(.ordinary, at: root, dirty: false)
        try R4Git.setup(["remote", "add", "r4remote", root + "/remote.git"], in: fixture.repo)
        let warm = await R4App.run(["status", "--porcelain=v2"], in: fixture.repo)
        #expect(warm.refusal == nil, "\(warm.summary)")
        for flag in HostGitProfile.shallowWritingFlags {
            let argument: String
            switch flag {
            case "--depth", "--deepen": argument = flag + "=1"
            case "--shallow-since": argument = flag + "=2020-01-01"
            case "--shallow-exclude": argument = flag + "=main"
            default: argument = flag
            }
            let result = await R4App.run(["fetch", argument, "r4remote"], in: fixture.repo)
            #expect(result.refusal == .shallowWriteInProfile(flag: flag), "\(argument): \(result.summary)")
        }
        #expect(!R4Paths.exists(fixture.commonDirectory + "/shallow"))
        let profile = R4Profile.directory(of: fixture.commonDirectory, adminDirectoryName: nil)
        #expect(R4Paths.isLink(profile + "/shallow"))
    }

    @Test func replacedLinkRebuildsProfile() async throws {
        let root = try R4Sandbox.make("replaced-link")
        defer { R4Paths.remove(root) }
        let fixture = try R4Build.make(.ordinary, at: root, dirty: false)
        let repo = fixture.repo
        _ = await R4App.run(["status", "--porcelain=v2"], in: repo)
        let profile = R4Profile.directory(of: fixture.commonDirectory, adminDirectoryName: nil)
        try #require(R4Paths.isLink(profile + "/HEAD") && R4Paths.isLink(profile + "/objects"))
        let plainHead = try R4Git.run(["rev-parse", "HEAD"], in: repo)
        // What git's lock-and-rename does to a link (the `branch -m` probe of 3.12.4), and a directory in place of one.
        let replace: @Sendable () -> Void = {
            try? FileManager.default.removeItem(atPath: profile + "/HEAD")
            try? R4Paths.write(profile + "/HEAD", "ref: refs/heads/elsewhere\n")
            try? FileManager.default.removeItem(atPath: profile + "/objects")
            try? R4Paths.makeDirectory(profile + "/objects")
        }

        // Between two calls: the builder finds `S` not valid before the next call and rebuilds the links; that is LOG13
        // (`event=refreshed`), not LOG18. Plan 3.12.4 gives LOG18 `links=rebuilt` only to the after-call link check
        // (h3-round-6c-1, E25: the rule the test now states).
        replace()
        let between = HostGitLogCapture()
        let first = await HostGitNotices.$testCapture.withValue(between) { await R4App.run(["rev-parse", "HEAD"], in: repo) }
        #expect(first.stdout == plainHead.stdout, "\(first.summary)")
        #expect(R4Paths.isLink(profile + "/HEAD") && R4Paths.isLink(profile + "/objects"))
        #expect(between.lines.contains { $0.line.contains("event=refreshed") }, "\(between.lines.map(\.line))")

        // During a call (after the builder ran, right before the spawn): the after-call check finds the links replaced,
        // rebuilds them and logs LOG18 `links=rebuilt head=replaced`. Once: the hook fires before each spawn.
        let duringCall: @Sendable (String) -> Void = { verb in
            guard verb == "status", R4Paths.isLink(profile + "/HEAD") else { return }
            replace()
        }
        let capture = HostGitLogCapture()
        let (head, status) = await HostGitNotices.$testCapture.withValue(capture) {
            _ = await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue(duringCall) {
                await R4App.run(["status", "--porcelain=v2"], in: repo)   // its own output is not compared
            }
            return (await R4App.run(["rev-parse", "HEAD"], in: repo), await R4App.run(["status", "--porcelain=v2"], in: repo))
        }
        #expect(head.stdout == plainHead.stdout, "\(head.summary)")
        #expect(status.refusal == nil, "\(status.summary)")
        #expect(R4Paths.isLink(profile + "/HEAD"))
        #expect(R4Paths.canonical(profile + "/HEAD") == R4Paths.canonical(fixture.commonDirectory + "/HEAD"))
        #expect(R4Paths.isLink(profile + "/objects"))
        #expect(capture.lines.contains { $0.line.contains("links=rebuilt") && $0.line.contains("head=replaced") },
                "\(capture.lines.map(\.line))")
    }

    @Test func objectFormatOrRefStorageChangeRebuildsProfile() async throws {
        let root = try R4Sandbox.make("format-change")
        defer { R4Paths.remove(root) }
        let repo = root + "/repo"
        _ = try R4Build.make(.ordinary, at: root, dirty: false)
        let common = R4Paths.canonical(repo + "/.git")
        let first = await R4App.run(["rev-parse", "HEAD"], in: repo)
        let plainFirst = try R4Git.run(["rev-parse", "HEAD"], in: repo)
        #expect(first.stdout == plainFirst.stdout, "\(first.summary)")
        let profile = R4Profile.directory(of: common, adminDirectoryName: nil)

        // A change of the object format is a REFUSAL until the app restarts (fix of the index guard's round, r1r6 fix 1
        // item 3: the builder refuses when the effective format differs from the one this process last rendered for the
        // repository, `.unreadableConfig`, one log line `reason=object-format-changed`, and `S` keeps what it held). A
        // change of the ref storage that leaves the object format alone is still followed: it is rebuilt.
        let formats: [(arguments: [String], key: String, value: String, reason: String, refused: Bool)] = [
            (["--object-format=sha256"], "extensions.objectformat", "sha256", "SHA-256 needs git 2.29 or later", true),
            (["--ref-format=reftable"], "extensions.refstorage", "reftable", "reftable needs git 2.45 or later", false),
        ]
        for format in formats {
            let probe = try R4Git.run(["init", "-q"] + format.arguments + [root + "/probe-\(format.value)"], in: root)
            guard probe.status == 0 else {
                print("objectFormatOrRefStorageChangeRebuildsProfile: \(format.value) skipped, \(format.reason)")
                continue
            }
            // The same path, now a repository of another format: the profile follows a ref storage, refuses an object format.
            try FileManager.default.removeItem(atPath: repo)
            try R4Git.setup(["init", "-q", "-b", "main"] + format.arguments + [repo], in: root)
            try R4Build.configure(repo, kind: .ordinary)
            try R4Paths.write(repo + "/a.txt", "\(format.value)\n")
            try R4Git.setup(["add", "-A"], in: repo)
            try R4Git.setup(["commit", "-q", "-m", format.value], in: repo)
            let capture = HostGitLogCapture()
            for query in [["rev-parse", "HEAD"], ["for-each-ref"], ["log", "--format=%H %s"]] {
                let through = await HostGitNotices.$testCapture.withValue(capture) { await R4App.run(query, in: repo) }
                if format.refused {
                    if case .profileUnavailable(.unreadableConfig, _)? = through.refusal {
                    } else {
                        Issue.record("\(format.value) \(query): expected the unreadable-settings refusal, got \(through.summary)")
                    }
                    #expect(through.status == -1, "\(format.value) \(query): git ran: \(through.summary)")
                } else if format.value == "reftable" {
                    // Integration round 5a (class T): since round 6d (W2 item 1; E2's M15) a reftable repository inside an
                    // agent-writable root (this sandbox's) is refused for every call; nothing is rebuilt or run.
                    if case .location(.reftable, _)? = through.refusal {
                    } else {
                        Issue.record("\(format.value) \(query): expected the reftable refusal, got \(through.summary)")
                    }
                    #expect(through.status == -1, "\(format.value) \(query): git ran: \(through.summary)")
                } else {
                    let plain = try R4Git.run(query, in: repo)
                    #expect(through.refusal == nil && through.status == 0, "\(format.value) \(query): \(through.summary)")
                    #expect(through.stdout == plain.stdout, "\(format.value) \(query)")
                }
            }
            if format.value == "reftable" { continue }
            let carried = try R4Git.run(["config", "--file", profile + "/config", "--get", format.key], in: root)
            if format.refused {
                // One log line for the three refusals, and the profile still holds the format rendered before.
                let hash = HostGitNotices.repositoryHash(commonDirectory: common)
                let changed = "hostgit.read.profile repo=\(hash) event=fallback reason=object-format-changed dropped=0"
                #expect(capture.lines.filter { $0.line == changed }.count == 1, "\(capture.lines.map(\.line))")
                #expect(carried.trimmed != format.value, "\(format.key) in the profile after the refused change")
            } else {
                #expect(carried.trimmed == format.value, "\(format.key) in the profile after the change")
            }
        }
    }

    @Test func unknownExtensionMakesProfileUnavailable() async throws {
        let root = try R4Sandbox.make("unknown-extension")
        defer { R4Paths.remove(root) }
        let fixture = try R4Build.make(.ordinary, at: root, dirty: false)
        try R4Git.setup(["config", "core.repositoryformatversion", "1"], in: fixture.repo)
        try R4Git.setup(["config", "extensions.r4future", "true"], in: fixture.repo)
        let capture = HostGitLogCapture()
        let result = await HostGitNotices.$testCapture.withValue(capture) {
            await R4App.run(["status", "--porcelain=v2"], in: fixture.repo)
        }
        // Round 6d (T6, the runner's wiring of `unknownExtensionKey`): the refusal names the extension (git lists keys in
        // lower case); it was the unnamed `profileUnavailable(.unknownExtension, _)`. The profile is still unavailable and
        // the log line below is unchanged.
        if case .unknownExtension(name: "r4future", repositoryHash: _)? = result.refusal {
        } else {
            Issue.record("an unknown extension did not make the profile unavailable: \(result.summary)")
        }
        #expect(capture.lines.contains { $0.line.contains("event=fallback") && $0.line.contains("reason=unknown-extension") })
    }

    @Test func worktreeRemoveRunsWithForceOnly() async throws {
        let root = try R4Sandbox.make("worktree-remove")
        defer { R4Paths.remove(root) }
        let markers = try R4Markers.make()
        defer { markers.remove() }
        let fixture = try R4Build.make(.ordinary, at: root, dirty: false)
        let repo = fixture.repo
        let removable = root + "/removable"
        try R4Git.setup(["worktree", "add", "-q", "-b", "removable", removable, "main"], in: repo)
        try R4Git.setup(["config", "core.fsmonitor", markers.program("fsmonitor")], in: repo)
        try R4Git.setup(["config", "filter.r4f.clean", markers.program("clean", passStdin: true)], in: repo)
        try R4Paths.write(fixture.commonDirectory + "/info/attributes", "*.txt filter=r4f\n")
        try R4Paths.touch(removable + "/a.txt")
        try R4Paths.write(removable + "/untracked.txt", "untracked\n")
        _ = await R4App.run(["status", "--porcelain=v2"], in: removable)
        let profile = R4Profile.directory(of: fixture.commonDirectory, adminDirectoryName: "removable")
        #expect(R4Paths.exists(profile))
        markers.clear()

        let refused = await R4App.run(["worktree", "remove", removable], in: repo)
        #expect(refused.refusal == .verbRefusedInProfile(argument: "worktree remove without --force"), "\(refused.summary)")
        #expect(R4Paths.exists(removable))
        let removed = await R4App.run(["worktree", "remove", "--force", removable], in: repo)
        #expect(removed.refusal == nil && removed.status == 0, "\(removed.summary)\n\(removed.stderr)")
        #expect(!R4Paths.exists(removable))
        #expect(!R4Paths.exists(fixture.commonDirectory + "/worktrees/removable"))
        #expect(!R4Paths.exists(profile))
        #expect(markers.words().isEmpty, "\(markers.words())")
    }

    @Test func repairThroughProfileLeavesCanonicalPointers() async throws {
        let root = try R4Sandbox.make("repair")
        defer { R4Paths.remove(root) }
        let fixture = try R4Build.make(.ordinary, at: root, dirty: false)
        let moved = root + "/moved"
        try FileManager.default.moveItem(atPath: fixture.repo, toPath: moved)
        try await ProjectRelocator().repairGit(newRoot: moved, worktreePaths: [fixture.linked])
        let pointer = R4Paths.read(fixture.linked + "/.git")?.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(pointer == "gitdir: \(moved)/.git/worktrees/wt")
        let backLink = R4Paths.read(moved + "/.git/worktrees/wt/gitdir")?.trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(backLink == fixture.linked + "/.git")
        try await R4TurnEnd.compareOne(
            ["status", "--porcelain=v2", "--untracked-files=all"], in: fixture.linked,
            commonDirectory: moved + "/.git", label: "after the relocator's repair")
        let refused = await R4App.run(["worktree", "repair"], in: moved)
        #expect(refused.refusal == .verbRefusedInProfile(argument: "worktree repair"), "\(refused.summary)")
    }
}

// MARK: - Hostile repositories

/// `.localGitTransport`: the any-verb test pushes to and fetches from a bare repository at a local path.
@Suite("Host git read profile: no repository program runs (part R4)", R4SuiteScope(), R4TestScope(), .localGitTransport)
struct HostGitReadProfileHostileTests {
    typealias Checkout = HostGitReadProfileMatrixTests.Checkout

    @Test(arguments: Checkout.allCases)
    func readProfileRunsNoRepositoryProgram(checkout: Checkout) async throws {
        let root = try R4Sandbox.make("hostile-read")
        defer { R4Paths.remove(root) }
        let markers = try R4Markers.make()
        defer { markers.remove() }
        let fixture = try R4Build.make(.ordinary, at: root, dirty: false)
        let repo = fixture.repo
        try R4Git.setup(["config", "extensions.worktreeConfig", "true"], in: repo)
        try R4Git.setup(["config", "core.fsmonitor", markers.program("fsmonitor")], in: repo)
        try R4Git.setup(["config", "filter.r4f.clean", markers.program("clean", passStdin: true)], in: repo)
        try R4Git.setup(["config", "filter.r4f.smudge", markers.program("smudge", passStdin: true)], in: repo)
        try R4Paths.write(fixture.commonDirectory + "/info/attributes", "*.txt filter=r4f\n")
        for path in [repo, fixture.linked] {
            try R4Git.setup(["config", "--worktree", "core.fsmonitor", markers.program("fsmonitor-worktree")], in: path)
        }
        let cwd = fixture.path(checkout)
        try R4Paths.append(cwd + "/a.txt", "changed\n")
        try R4Paths.write(cwd + "/new.txt", "new\n")
        try R4Paths.touch(cwd + "/b/2")
        markers.clear()

        try await R4Hostile.turnEnd(in: cwd, base: fixture.base)
        #expect(markers.words().isEmpty, "a repository program ran for a turn-end read: \(markers.words())")

        // Control: plain git in the same repository runs them (the markers are live).
        _ = try R4Git.run(["status", "--porcelain"], in: cwd)
        #expect(!markers.words().isEmpty)
    }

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

    @Test(arguments: Checkout.allCases)
    func turnEndDiffFiresNoConfiguredHook(checkout: Checkout) async throws {
        let root = try R4Sandbox.make("index-hook")
        defer { R4Paths.remove(root) }
        let markers = try R4Markers.make()
        defer { markers.remove() }
        let fixture = try R4Build.make(.ordinary, at: root, dirty: false)
        let repo = fixture.repo
        // The hooks directory's hook, a configured hook (git 2.54 and later), and the decoy that turns the event switch of
        // row b into a switch for a hook of that name (chain 12, git 2.55 and later). Older gits ignore the configured keys.
        try markers.hook(at: fixture.commonDirectory + "/hooks/post-index-change", word: "hook-directory")
        try R4Git.setup(["config", "hook.r4.event", "post-index-change"], in: repo)
        try R4Git.setup(["config", "hook.r4.command", markers.program("configured")], in: repo)
        try R4Git.setup(["config", "hook.post-index-change.command", markers.program("decoy")], in: repo)
        let cwd = fixture.path(checkout)
        try R4Paths.touch(cwd + "/a.txt")
        try R4Paths.touch(cwd + "/b/2")
        markers.clear()

        let diffs: [[String]] = [
            ["diff", "--numstat", fixture.base, "--"], ["-c", "core.quotePath=false", "diff", "--name-only", "--diff-filter=U"],
            ["diff", "--name-only", fixture.base, "--"], ["diff", fixture.base, "--"],
        ]
        for arguments in diffs {
            let result = await R4App.run(arguments, in: cwd)
            #expect(result.refusal == nil && result.failure == nil, "\(arguments): \(result.summary)")
        }
        #expect(markers.words().isEmpty, "an index hook ran for a turn-end diff: \(markers.words())")
        if let version = try await R4ExecutableCache.shared.git().version, version < HostGitVersion.eventSwitchIntroduced {
            print("turnEndDiffFiresNoConfiguredHook: git \(version) has no event switch; the decoy key is inert here")
        }

        // Control: a plain index write runs the hooks directory's post-index-change (git 2.22 and later). The index-vs-work-
        // tree diff above may already have refreshed the index with the first `touch`'s time (git's `refresh_index_quietly`;
        // measured in integration round 4a, N6), so the control gives the file a time of its own, or `add` writes nothing.
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_600_000_100)], ofItemAtPath: cwd + "/a.txt")
        try R4Git.setup(["add", "a.txt"], in: cwd)
        #expect(markers.words().contains("hook-directory"))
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

    @Test func undefinedRepositoryFilterRefusesInsteadOfCommittingRaw() async throws {
        let root = try R4Sandbox.make("undefined-filter")
        defer { R4Paths.remove(root) }
        let markers = try R4Markers.make()
        defer { markers.remove() }
        let fixture = try R4Build.make(.ordinary, at: root, dirty: false)
        let repo = fixture.repo
        try R4Hostile.coverWithFilter(repo, markers: markers)
        let indexBefore = try R4Git.run(["ls-files", "-s", "secret.txt"], in: repo).stdout
        let headBefore = try R4Git.run(["rev-parse", "HEAD"], in: repo).trimmed
        try R4Paths.write(repo + "/secret.txt", "plaintext the filter would have encrypted\n")
        markers.clear()

        let added = await R4App.run(["add", "secret.txt"], in: repo)
        #expect(added.status != 0 || added.refusal != nil, "a covered file was staged raw: \(added.summary)")
        let committed = await R4App.run(R4Sequence.unsigned + ["commit", "-q", "-m", "raw"], in: repo)
        #expect(committed.status != 0 || committed.refusal != nil, "\(committed.summary)")
        #expect(try R4Git.run(["ls-files", "-s", "secret.txt"], in: repo).stdout == indexBefore)
        #expect(try R4Git.run(["rev-parse", "HEAD"], in: repo).trimmed == headBefore)
        #expect(markers.words().isEmpty, "\(markers.words())")
    }

    @Test(arguments: Checkout.allCases)
    func requiredMarkerNeverReachesReads(checkout: Checkout) async throws {
        let root = try R4Sandbox.make("required-marker")
        defer { R4Paths.remove(root) }
        let markers = try R4Markers.make()
        defer { markers.remove() }
        let fixture = try R4Build.make(.ordinary, at: root, dirty: false)
        try R4Hostile.coverWithFilter(fixture.repo, markers: markers)
        try R4Git.setup(["merge", "-q", "--ff-only", "main"], in: fixture.linked)
        let cwd = fixture.path(checkout)
        try R4Paths.write(cwd + "/secret.txt", "ciphertext\nmore\n")
        try R4Paths.touch(cwd + "/secret.txt")
        markers.clear()

        let reads: [[String]] = [
            ["status", "--porcelain=v2", "--untracked-files=all"],
            ["-c", "core.quotePath=false", "diff", "--name-only", "--diff-filter=U"],
            ["diff", "--numstat", "HEAD", "--"], ["-c", "core.quotePath=false", "ls-files", "--others", "--exclude-standard"],
            ["rev-list", "--left-right", "--count", "HEAD~1...HEAD"], ["diff", "HEAD", "--"],
            ["diff", "--name-only", "HEAD", "--"],
        ]
        for arguments in reads {
            let result = await R4App.run(arguments, in: cwd)
            #expect(result.refusal == nil && result.status == 0, "\(arguments): \(result.summary)\n\(result.stderr)")
            if arguments.contains("--numstat") {
                // Raw content is counted: one line added to the committed ciphertext.
                #expect(result.stdout.split(separator: "\n").contains("1\t0\tsecret.txt"), "\(result.stdout)")
            }
        }
        #expect(markers.words().isEmpty, "\(markers.words())")
    }

    /// Section 3.5.4 for reads: a linked worktree's `commondir` swapped to another (hostile) repository between calls.
    /// Whatever the rule decides (refuse, or run against the other repository's refs), no program of either runs and the
    /// project's own refs are untouched.
    @Test func commondirSwapChangesOnlyRefs() async throws {
        let root = try R4Sandbox.make("commondir-swap")
        defer { R4Paths.remove(root) }
        let markers = try R4Markers.make()
        defer { markers.remove() }
        let fixture = try R4Build.make(.ordinary, at: root + "/project", dirty: false)
        let other = try R4Build.make(.ordinary, at: root + "/other", dirty: false)
        try R4Hostile.install(in: other, markers: markers)
        try R4Paths.write(other.commonDirectory + "/info/attributes", "*.txt filter=r4f\n")
        let refsBefore = try R4Git.run(["for-each-ref"], in: fixture.repo).stdout
        let commondir = fixture.commonDirectory + "/worktrees/wt/commondir"
        let original = try #require(R4Paths.read(commondir))
        try R4Paths.write(commondir, other.commonDirectory + "\n")
        try R4Paths.append(fixture.linked + "/a.txt", "changed\n")
        try R4Paths.touch(fixture.linked + "/b/2")
        markers.clear()

        for arguments in R4TurnEnd.commands(base: fixture.base) {
            _ = await R4App.run(arguments, in: fixture.linked)
        }
        #expect(markers.words().isEmpty, "\(markers.words())")
        try R4Paths.write(commondir, original)
        #expect(try R4Git.run(["for-each-ref"], in: fixture.repo).stdout == refsBefore)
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

private enum R4Config {
    /// One value of the repository's own config, read from the file (never through the profile).
    static func get(_ key: String, in fixture: R4Fixture) -> String? {
        guard let result = try? R4Git.run(
            ["config", "--file", fixture.commonDirectory + "/config", "--get", key], in: fixture.root),
            result.status == 0
        else { return nil }
        return result.trimmed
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

private enum R4HonestKeys {
    static func steps(_ key: HostGitReadProfileWriteTests.HonestKey) -> [R4Step] {
        let unsigned = R4Sequence.unsigned
        switch key {
        case .attrTree:
            return [
                .write(".gitattributes", "*.dat binary\n"), .write("x.dat", "data\n"),
                .setup(["add", ".gitattributes", "x.dat"]), .setup(["commit", "-q", "-m", "attributes"]),
                .write(".gitattributes", "*.dat text eol=crlf\n"), .setup(["config", "attr.tree", "HEAD"]),
                .read(["check-attr", "-a", "x.dat"]), .write("y.dat", "y\n"), .git(["add", "-A"]),
                .read(["ls-files", "--eol"]),
            ]
        case .branchDescription:
            return [
                .setup(["config", "branch.side.description", "Side work for R4"]),
                .setup(["config", "merge.branchdesc", "true"]), .setup(["config", "merge.log", "true"]),
                .setup(["checkout", "-q", "-b", "side"]), .write("side.txt", "side\n"), .setup(["add", "side.txt"]),
                .setup(["commit", "-q", "-m", "side"]), .setup(["checkout", "-q", "main"]),
                .git(unsigned + ["merge", "--no-ff", "-q", "--no-edit", "side"]), .read(["log", "-1", "--format=%B"]),
            ]
        case .replaceRefs:
            return [
                .setup(["config", "core.useReplaceRefs", "false"]), .setup(["replace", "HEAD~1", "conflict-src"]),
                .read(["log", "--format=%H %s", "-3"]), .read(["cat-file", "-p", "HEAD~1"]),
            ]
        case .addIgnoreErrors:
            return [
                .setup(["config", "add.ignoreErrors", "true"]), .write("unreadable.txt", "unreadable\n"),
                .chmod("unreadable.txt", 0o000), .write("readable.txt", "readable\n"), .git(["add", "-A"]),
                .chmod("unreadable.txt", 0o644),
            ]
        case .mergeRenormalize:
            return [
                .setup(["config", "merge.renormalize", "true"]), .setup(["checkout", "-q", "-b", "renorm"]),
                .write("r.txt", "l1\r\nl2\r\n"), .setup(["add", "r.txt"]), .setup(["commit", "-q", "-m", "crlf"]),
                .setup(["checkout", "-q", "main"]), .write(".gitattributes", "*.txt text\n"),
                .setup(["add", ".gitattributes"]), .setup(["commit", "-q", "-m", "attributes"]),
                .git(unsigned + ["merge", "--no-ff", "-q", "--no-edit", "renorm"]),
            ]
        case .submoduleActive:
            return [
                .setup(["config", "--unset", "submodule.sub.active"], mayFail: true),
                .setup(["config", "submodule.active", "sub"]), .write("sub/s.txt", "changed\n"),
                .read(["status", "--porcelain=v2", "--untracked-files=all"]), .read(["diff", "--numstat", "HEAD", "--"]),
                .git(["add", "-A"]),
            ]
        case .mergeFastForward:
            return [
                .setup(["config", "merge.ff", "false"]), .setup(["checkout", "-q", "-b", "ffable"]),
                .write("ff.txt", "ff\n"), .setup(["add", "ff.txt"]), .setup(["commit", "-q", "-m", "ffable"]),
                .setup(["checkout", "-q", "main"]), .git(unsigned + ["merge", "-q", "--no-edit", "ffable"]),
                .read(["rev-list", "--parents", "-1", "HEAD"]),
            ]
        case .diffOutput:
            let keys: [(String, String)] = [
                ("diff.noprefix", "true"), ("diff.mnemonicPrefix", "true"), ("diff.context", "1"),
                ("diff.interHunkContext", "2"), ("diff.indentHeuristic", "false"), ("diff.algorithm", "patience"),
                ("diff.renames", "false"), ("diff.suppressBlankEmpty", "true"), ("status.renames", "false"),
            ]
            return keys.map { R4Step.setup(["config", $0.0, $0.1]) } + [
                .setup(["mv", "a/1", "a/1-renamed"]),
                .write("a.txt", "one\ntwo\n\nthree\nfour\nfive\nsix\nseven\n"),
                .read(["diff", "HEAD", "--"]), .read(["diff", "--numstat", "HEAD", "--"]),
                .read(["-c", "core.quotePath=false", "diff", "--name-status", "--find-renames", "HEAD", "--"]),
                .read(["status", "--porcelain=v2", "--untracked-files=all"]),
            ]
        }
    }
}

/// Section 3.12.2's test of the carried list: each carried pattern has an honest fixture in this file, or a reason why its
/// effect is not visible to the app's verbs.
private enum R4CarriedKeys {
    /// Set by a fixture of this file and compared through the profile.
    static let exercised: [String] = [
        "core.repositoryformatversion", "extensions.objectformat", "extensions.refstorage", "extensions.partialclone",
        "extensions.relativeworktrees", "core.autocrlf", "core.filemode", "core.ignorecase", "core.untrackedcache",
        "core.sparsecheckout", "core.sparsecheckoutcone", "index.sparse", "core.sharedrepository",
        "core.logallrefupdates", "user.name", "user.email", "branch.*.remote", "branch.*.merge", "remote.*.url",
        "remote.*.fetch", "remote.*.promisor", "remote.*.partialclonefilter", "submodule.*.url", "submodule.*.active",
        // Round 6d: `rerere.enabled` is no longer carried (pin a21; `rerere.**` is on `neverCarried`), so no fixture
        // exercises it as a carried key any more; `valuelessKeyStaysValueless` and the `rerere` matrix kind now test that it
        // is neither carried nor replayed.
        "merge.ff", "merge.conflictstyle", "merge.log", "merge.branchdesc", "diff.renames",
        "diff.algorithm", "diff.noprefix", "diff.mnemonicprefix", "diff.context", "diff.interhunkcontext",
        "diff.indentheuristic", "diff.suppressblankempty", "status.renames", "attr.tree", "branch.*.description",
        "core.usereplacerefs", "submodule.active", "add.ignoreerrors", "merge.renormalize",
    ]

    private static let speed = "changes speed, durability or file layout only; objects, refs and index entries stay the same"
    private static let protection = "only refuses or warns about paths or conversions; no honest fixture meets it"
    private static let platform = "acts only on a platform or file system these tests cannot assume (Windows, macOS)"
    private static let network = "a transport setting; the suite contacts no remote server (drills O6 and O25)"
    private static let userFiles = "carried from the user's own files only, which a test cannot set without the user's config"
    private static let lfs = "git-lfs reads it, not git; parts I and R5 test the LFS push"
    private static let noLocation = "read only by init and clone, which run with no location and never in the profile"
    private static let neverRun = "drives a command the app never runs (pull, an interactive rebase, a push it does not name)"
    private static let message = "changes only message text or encoding, and the app writes UTF-8 messages with -m"
    private static let identity = "read by the identity code that user.name and user.email exercise in every commit here"
    private static let explicitOption = "the app passes the option that decides it on the command line"
    private static let unreleased = "an extension no released git lets an honest repository rely on (noop, compat)"
    private static let renames = "changes rename detection inside a merge; the critics measured it (G2.3)"
    private static let lockWait = "how long a held lock is retried; the lock tests run with the default"

    static let reasons: [String: String] = [
        "extensions.compatobjectformat": unreleased, "extensions.noop": unreleased,
        "extensions.preciousobjects": "only stops pruning, which the app never runs",
        "core.eol": "acts with core.autocrlf unset only; the autocrlf kind covers the conversion",
        "core.safecrlf": protection, "core.checkroundtripencoding": "acts only with a working-tree-encoding attribute",
        // Round 6d: `core.protecthfs` and `core.protectntfs` moved to `neverCarried` (the user's own value is not carried
        // either), so they are no carried pattern to give a reason for.
        "core.symlinks": platform, "core.precomposeunicode": platform,
        "core.longpaths": platform, "core.bigfilethreshold": speed,
        "core.quotepath": explicitOption, "core.whitespace": "changes only diff highlighting and apply, neither parsed",
        "core.commentchar": message, "core.commentstring": message, "i18n.commitencoding": message,
        "i18n.logoutputencoding": message, "core.checkstat": speed, "core.trustctime": speed, "core.ignorestat": speed,
        "index.version": speed, "index.skiphash": speed, "index.maxpathlen": protection, "feature.manyfiles": speed,
        "sparse.expectfilesoutsideofpatterns": "a repair switch for sparse checkouts; the sparse kinds keep their patterns",
        "core.compression": speed,
        "core.loosecompression": speed, "pack.compression": speed, "core.createobject": speed, "core.fsync": speed,
        "core.fsyncmethod": speed, "core.filesreflocktimeout": lockWait, "core.packedrefstimeout": lockWait,
        "core.warnambiguousrefs": "warnings only", "core.abbrev": "the app reads full object names",
        "user.useconfigonly": identity, "author.name": identity, "author.email": identity, "committer.name": identity,
        "committer.email": identity, "commit.cleanup": message, "init.defaultbranch": noLocation,
        "branch.*.pushremote": neverRun, "branch.*.rebase": neverRun, "branch.autosetupmerge": explicitOption,
        "branch.autosetuprebase": neverRun, "remote.*.pushurl": network, "remote.*.push": explicitOption,
        "remote.*.tagopt": network, "remote.*.prune": network, "remote.*.prunetags": network, "remote.*.mirror": network,
        "remote.*.skipdefaultupdate": neverRun, "remote.*.lfsurl": lfs, "remote.*.lfspushurl": lfs,
        "remote.pushdefault": explicitOption, "url.*.insteadof": network, "url.*.pushinsteadof": network, "lfs.url": lfs,
        "lfs.pushurl": lfs, "push.default": explicitOption, "push.autosetupremote": explicitOption,
        "push.followtags": network, "pull.rebase": neverRun, "pull.ff": neverRun, "fetch.prune": network,
        "fetch.prunetags": network, "checkout.defaultremote": explicitOption,
        "checkout.guess": explicitOption, "credential.username": network, "credential.*.username": network,
        "credential.usehttppath": network, "submodule.*.path": "a .gitmodules key git never reads from config",
        "submodule.*.branch": neverRun, "merge.renames": renames, "merge.renamelimit": speed,
        "merge.directoryrenames": renames, "merge.defaulttoupstream": explicitOption, "merge.suppressdest": message,
        "merge.verbosity": "output only", "rebase.autosquash": neverRun,
        "rebase.updaterefs": neverRun, "rebase.missingcommitscheck": neverRun,
        // Round 6d: `rerere.autoupdate` is on `neverCarried` with every `rerere.*` key (pin a21), so it needs no reason.
        "diff.renamelimit": speed, "diff.relative": "acts only in a subdirectory; the app runs git at the work tree's top",
        "status.renamelimit": speed, "status.showuntrackedfiles": explicitOption, "http.**": userFiles,
        "protocol.version": userFiles, "transfer.fsckobjects": userFiles, "fetch.fsckobjects": userFiles,
        "fetch.fsck.*": userFiles, "transfer.credentialsinurl": network, "core.hidedotfiles": platform,
        "init.defaultobjectformat": noLocation, "init.defaultrefformat": noLocation,
    ]
}

private enum R4KeyCounts {
    /// `# Counts: keys 1011; carried 177; …; carried and neverCarried 1 (fetch.fsck.skiplist).` → name: number.
    static func parse(_ line: String) -> [String: Int] {
        var counts: [String: Int] = [:]
        let body = line.hasPrefix("# Counts: ") ? String(line.dropFirst("# Counts: ".count)) : line
        for segment in body.split(separator: ";") {
            let tokens = segment.split(separator: " ").map(String.init)
            guard let index = tokens.firstIndex(where: { Int($0.trimmingCharacters(in: .punctuationCharacters)) != nil })
            else { continue }
            let name = tokens[..<index].joined(separator: " ")
            counts[name] = Int(tokens[index].trimmingCharacters(in: .punctuationCharacters))
        }
        return counts
    }
}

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

    /// `secret.txt`, committed as "ciphertext", assigned in the tree's `.gitattributes` to a filter that only the
    /// repository's config defines (a git-crypt repository's shape).
    static func coverWithFilter(_ repo: String, markers: R4Markers) throws {
        try R4Paths.write(repo + "/.gitattributes", "secret.txt filter=r4crypt\n")
        try R4Paths.write(repo + "/secret.txt", "ciphertext\n")
        try R4Git.setup(["add", ".gitattributes", "secret.txt"], in: repo)
        try R4Git.setup(["commit", "-q", "-m", "covered"], in: repo)
        try R4Git.setup(["config", "filter.r4crypt.clean", markers.program("crypt-clean", passStdin: true)], in: repo)
        try R4Git.setup(["config", "filter.r4crypt.smudge", markers.program("crypt-smudge", passStdin: true)], in: repo)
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

/// Accepts connections on 127.0.0.1 and closes each at once (no response, so nothing is written to a closed socket).
private final class R4Listener: @unchecked Sendable {
    let port: UInt16
    private let descriptor: Int32
    private let lock = NSLock()
    private var count = 0
    private var stopping = false
    private let done = DispatchSemaphore(value: 0)

    init() throws {
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { throw R4Failure("socket() failed") }
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            close(fd)
            throw R4Failure("bind() or listen() failed")
        }
        var length = size
        let named = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard named == 0 else {
            close(fd)
            throw R4Failure("getsockname() failed")
        }
        descriptor = fd
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [self] in serve() }
    }

    var connections: Int { lock.withLock { count } }

    func stop() {
        lock.withLock { stopping = true }
        _ = done.wait(timeout: .now() + 5)
        close(descriptor)
    }

    private var isStopping: Bool { lock.withLock { stopping } }

    private func serve() {
        while !isStopping {
            var entry = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&entry, 1, 50) > 0 else { continue }
            let client = accept(descriptor, nil, nil)
            if client >= 0 {
                lock.withLock { count += 1 }
                close(client)
            }
        }
        done.signal()
    }
}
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
