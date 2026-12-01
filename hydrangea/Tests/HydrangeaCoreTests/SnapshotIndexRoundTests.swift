import Foundation
import Testing

#if canImport(CryptoKit)
import CryptoKit
#elseif canImport(Crypto)
// swift-crypto's `Insecure.SHA1` where CryptoKit is absent (Linux), for the recomputed trailers of the damaged-copy table.
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import HydrangeaCore
import HydrangeaProtocol

// The index round (part A): the snapshot step computes the staged tree with `write-tree` on a checked COPY of the real
// index, never on the index itself; an index that cannot be read whole and intact records nothing; an empty or missing
// index beside a non-empty HEAD (and work tree) is "unavailable", never "empty"; the restores never write an empty
// staged tree beside a full work tree. Real git in throwaway repositories (`nucleic-tests-idx-<8 hex>`), fixture git
// started directly with no system or global config (`idxRun`), every child bounded at 60 s.

#if !os(Windows)

@Suite("Hydrangea snapshot (SDK): the index round, staged copy", .serialized, .localGitTransport)
struct SnapshotIndexRoundTests {
    private let projectUUID = UUID(uuidString: "6A1D2E3F-4B5C-4D6E-8F70-81920A1B2C3D")!
    // A made-up test key (a fixed byte pattern), as the neighbouring snapshot suites use.
    private let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0 ^ 0x6B) }))

    // MARK: P1, P1b: no capture writes the real index

    /// P1 and P1b. The real index is left exactly as it was (sha256, size, inode, mtime in ns) by a session capture and
    /// by a root capture, both starting from a STALE cache-tree (a changed file and a new file in a new folder added
    /// through plain git: a state in which `write-tree` on the real index replaces it on Linux and on the Mac), and the
    /// recorded staged tree is the one git computes from a copy of that index.
    /// Fails with `HydrangeaSnapshotter.stagedTreeFromCopy`: `env: ["GIT_INDEX_FILE": copy]` dropped from the
    /// `write-tree` call (Linux: bytes, size, inode and mtime change; Mac: inode and mtime, and bytes).
    @Test(.timeLimit(.minutes(2))) func aCaptureLeavesTheRealIndexUntouchedFromAStaleCacheTree() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())

        // P1: the session stream.
        let session = try idxSession(base + "/s", git: git)
        try idxWrite("changed\n", to: session.worktree + "/README.md")
        try idxWrite("new in a new folder\n", to: session.worktree + "/fresh/new.txt")
        try idxRun(git, ["add", "README.md", "fresh/new.txt"], in: session.worktree)
        let expected = try idxStagedTreeOfCopy(git, index: session.realIndex, in: session.worktree, base: base)
        let before = try #require(idxIdentity(session.realIndex))
        let store = await makeStore(base + "/s-store")
        let outcome = try await snapshotter(store).snapshotWorktree(context(session))
        let manifest = try await manifestOf(outcome, store)
        #expect(idxIdentity(session.realIndex) == before)
        #expect(manifest.indexTreeSHA == expected)
        #expect(manifest.indexUnavailable == false)

        // P1b: the root lane, the same stale state in a root checkout.
        let root = try idxRootRepository(base + "/r", git: git)
        try idxWrite("changed at the root\n", to: root + "/README.md")
        try idxWrite("new in a new folder\n", to: root + "/fresh/new.txt")
        try idxRun(git, ["add", "README.md", "fresh/new.txt"], in: root)
        let rootIndex = root + "/.git/index"
        let rootExpected = try idxStagedTreeOfCopy(git, index: rootIndex, in: root, base: base)
        let rootBefore = try #require(idxIdentity(rootIndex))
        let rootStore = await makeStore(base + "/r-store")
        let captured = try await snapshotter(rootStore).captureStableRootCheckout(
            project: projectRef(), rootPath: root, ownerDeviceID: "host-A", ownerGeneration: 1, exact: true)
        guard case .captured(let checkout) = captured else {
            Issue.record("expected a captured root checkout, got \(captured)")
            return
        }
        #expect(idxIdentity(rootIndex) == rootBefore)
        let rootManifest = try #require(try await rootStore.manifest(id: checkout.manifestID, projectUUID: projectUUID))
        #expect(rootManifest.indexTreeSHA == rootExpected)
    }

    /// P1c. Right after a commit (a VALID cache-tree) a capture leaves the real index exactly as it was. On the Mac
    /// `write-tree` replaces the real index on every call (a new inode and mtime, the same bytes); on Linux it takes and
    /// removes the lock and writes nothing, so this row is a declared Linux pin.
    /// Fails with P1's revert (Mac only: inode and mtime).
    @Test(.timeLimit(.minutes(2))) func aCaptureLeavesAValidCacheTreeIndexUntouched() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        let session = try idxSession(base + "/s", git: git)
        try idxWrite("committed in the session\n", to: session.worktree + "/c.txt")
        try idxRun(git, ["add", "c.txt"], in: session.worktree)
        try idxRun(git, ["commit", "-q", "-m", "session"], in: session.worktree)
        try idxWrite("untracked, so the capture runs\n", to: session.worktree + "/u.txt")
        let before = try #require(idxIdentity(session.realIndex))
        let store = await makeStore(base + "/store")
        let outcome = try await snapshotter(store).snapshotWorktree(context(session))
        _ = try await manifestOf(outcome, store)
        #expect(idxIdentity(session.realIndex) == before)
    }

    // MARK: P2: the capture never takes index.lock

    /// P2. While another git holds `<git dir>/index.lock` (an empty lock, as a git mid-write leaves it), a capture
    /// succeeds with the staged tree of `index`, and `index` and `index.lock` are byte-identical afterwards. Any attempt
    /// of the capture to create the lock would die at once on `O_EXCL`, so success proves it never takes the lock (and so
    /// can never make an agent's `git add` fail on it).
    /// Fails with P1's revert (`write-tree` dies with "File exists", status 128; the capture throws).
    @Test(.timeLimit(.minutes(2))) func aCaptureSucceedsWhileAnotherGitHoldsTheIndexLock() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        let session = try idxSession(base + "/s", git: git)
        try idxWrite("staged before the lock\n", to: session.worktree + "/staged.txt")
        try idxRun(git, ["add", "staged.txt"], in: session.worktree)
        let expected = try idxStagedTreeOfCopy(git, index: session.realIndex, in: session.worktree, base: base)
        let lock = session.realIndex + ".lock"
        #expect(FileManager.default.createFile(atPath: lock, contents: Data()))
        let indexBefore = try #require(idxIdentity(session.realIndex))
        let lockBefore = try #require(idxIdentity(lock))
        let store = await makeStore(base + "/store")
        let outcome = try await snapshotter(store).snapshotWorktree(context(session))
        let manifest = try await manifestOf(outcome, store)
        #expect(manifest.indexTreeSHA == expected)
        #expect(idxIdentity(session.realIndex) == indexBefore)
        #expect(idxIdentity(lock) == lockBefore)
    }

    // MARK: P3, P3a, P3b, P3c, P3d: an empty or missing index is never "empty" beside a full HEAD

    /// P3. git's own empty index (65 bytes, `read-tree --empty` on the real index) beside committed files, nothing
    /// deleted on disk: recorded as "index unavailable" (no staged tree, no staged commit), the working-files tree is the
    /// full tree, and the real index is still the same file afterwards (the capture never repairs it).
    /// Fails with `HydrangeaSnapshotter.buildTwoTreeSnapshot`: the `if HydrangeaStagedTree.standsForUnavailableIndex(…)`
    /// condition replaced by `false`.
    @Test(.timeLimit(.minutes(2))) func anEmptyRealIndexIsRecordedAsUnavailable() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        let session = try idxSession(base + "/s", git: git)
        try idxRun(git, ["read-tree", "--empty"], in: session.worktree,
                   environment: ["GIT_INDEX_FILE": session.realIndex])
        let fullTree = try idxOutput(git, ["rev-parse", "HEAD^{tree}"], in: session.worktree, base: base)
        let before = try #require(idxIdentity(session.realIndex))
        let store = await makeStore(base + "/store")
        let outcome = try await snapshotter(store).snapshotWorktree(context(session))
        let manifest = try await manifestOf(outcome, store)
        #expect(manifest.indexTreeSHA == nil)
        #expect(manifest.idxCommitSHA == nil)
        #expect(manifest.indexUnavailable == true)
        #expect(manifest.worktreeTreeSHA == fullTree)
        #expect(idxIdentity(session.realIndex) == before)
    }

    /// P3a. The real index removed, HEAD full: recorded as "index unavailable", and afterwards `<git dir>/index` is STILL
    /// MISSING: no git of the capture created it (a `write-tree` given a missing index file creates one).
    /// Does NOT fail with `buildTwoTreeSnapshot`'s missing rule's `!HydrangeaStagedTree.isEmptyTree(headTree)` replaced
    /// by `false` (the empty tree is recorded): the empty-shape rule (P3) then records "unavailable" for this shape a
    /// second time; `aMissingRealIndexBesideAnEmptyWorkTreeIsStillUnavailable` (below) fails with the missing rule's
    /// revert alone.
    @Test(.timeLimit(.minutes(2))) func aMissingRealIndexIsRecordedAsUnavailableAndNotCreated() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        let session = try idxSession(base + "/s", git: git)
        try FileManager.default.removeItem(atPath: session.realIndex)
        let store = await makeStore(base + "/store")
        let outcome = try await snapshotter(store).snapshotWorktree(context(session))
        let manifest = try await manifestOf(outcome, store)
        #expect(manifest.indexTreeSHA == nil)
        #expect(manifest.idxCommitSHA == nil)
        #expect(manifest.indexUnavailable == true)
        #expect(idxIdentity(session.realIndex) == nil)
        #expect(!FileManager.default.fileExists(atPath: session.realIndex))
    }

    /// P3a, the case the empty-shape rule cannot cover. The real index removed AND every file deleted on disk, HEAD
    /// full: the missing-index rule alone says "unavailable" (the empty-shape rule would see an empty work tree and keep
    /// the empty staged tree), so only this case tells the two rules apart. Nothing is created.
    /// Fails with `buildTwoTreeSnapshot`: the missing rule's `!HydrangeaStagedTree.isEmptyTree(headTree)` replaced by
    /// `false` (the empty tree is recorded). (`aMissingRealIndexIsRecordedAsUnavailableAndNotCreated` passes under that
    /// revert: there the empty-shape rule records "unavailable" a second time.)
    @Test(.timeLimit(.minutes(2))) func aMissingRealIndexBesideAnEmptyWorkTreeIsStillUnavailable() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        let session = try idxSession(base + "/s", git: git)
        for entry in try FileManager.default.contentsOfDirectory(atPath: session.worktree) where entry != ".git" {
            try FileManager.default.removeItem(atPath: session.worktree + "/" + entry)
        }
        try FileManager.default.removeItem(atPath: session.realIndex)
        let store = await makeStore(base + "/store")
        let outcome = try await snapshotter(store).snapshotWorktree(context(session))
        let manifest = try await manifestOf(outcome, store)
        #expect(manifest.indexTreeSHA == nil)
        #expect(manifest.idxCommitSHA == nil)
        #expect(manifest.indexUnavailable == true)
        #expect(manifest.worktreeTreeSHA == "4b825dc642cb6eb9a060e54bf8d69288fbee4904")
        #expect(!FileManager.default.fileExists(atPath: session.realIndex))
    }

    /// P3b. The root lane refuses instead of recording: with the root checkout's index removed, and with git's empty
    /// index, `captureStableRootCheckout` throws an ordinary `GitError.commandFailed`, no root head is written, and the
    /// index is still missing / unchanged. The refusal names the rule: "missing" for the missing index, "empty" for the
    /// empty one.
    /// Fails with P3a's revert (the missing case: its refusal then comes from the empty-shape rule and says "empty") and
    /// with P3's revert (the empty case).
    @Test(.timeLimit(.minutes(2))) func aMissingOrEmptyRootIndexRefusesTheRootCapture() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        for missing in [true, false] {
            let root = try idxRootRepository(base + (missing ? "/missing" : "/empty"), git: git)
            let index = root + "/.git/index"
            if missing {
                try FileManager.default.removeItem(atPath: index)
            } else {
                try idxRun(git, ["read-tree", "--empty"], in: root, environment: ["GIT_INDEX_FILE": index])
            }
            let before = idxIdentity(index)
            let store = await makeStore(base + (missing ? "/missing-store" : "/empty-store"))
            do {
                let outcome = try await snapshotter(store).captureStableRootCheckout(
                    project: projectRef(), rootPath: root, ownerDeviceID: "host-A", ownerGeneration: 1, exact: true)
                Issue.record("expected a refusal (missing: \(missing)), got \(outcome)")
            } catch let error as GitError {
                guard case .commandFailed(_, _, let refusal) = error else {
                    Issue.record("expected commandFailed, got \(error)")
                    continue
                }
                // Which rule refused: the missing-index rule says "missing", the empty-shape rule says "empty" (a
                // missing index must not reach the second rule, which would also refuse it).
                #expect(refusal.contains(missing ? "missing" : "empty"), "refusal: \(refusal)")
            } catch {
                Issue.record("expected a GitError (missing: \(missing)), got \(error)")
            }
            let rootKey = HydrangeaStreamKey(projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: nil)
            #expect(await store.heads(projectUUID: projectUUID)[rootKey] == nil)
            #expect(idxIdentity(index) == before)
            if missing { #expect(!FileManager.default.fileExists(atPath: index)) }
        }
    }

    /// P3c. A repository whose only commit holds no file (`commit --allow-empty`), a session branch on it, one untracked
    /// file, the index removed: the empty staged tree is recorded (git's own meaning of a missing index on an empty
    /// commit), not "unavailable", and the index is still missing afterwards.
    /// Fails with `buildTwoTreeSnapshot`: the missing rule's condition replaced by `true` (always "unavailable").
    @Test(.timeLimit(.minutes(2))) func aMissingIndexOnAnEmptyHeadRecordsTheEmptyTree() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        let session = try idxSession(base + "/s", git: git, committedFiles: false)
        try idxWrite("untracked on an empty commit\n", to: session.worktree + "/u.txt")
        try? FileManager.default.removeItem(atPath: session.realIndex)
        let store = await makeStore(base + "/store")
        let outcome = try await snapshotter(store).snapshotWorktree(context(session))
        let manifest = try await manifestOf(outcome, store)
        #expect(manifest.indexTreeSHA == "4b825dc642cb6eb9a060e54bf8d69288fbee4904")
        #expect(manifest.indexUnavailable == false)
        #expect(!FileManager.default.fileExists(atPath: session.realIndex))
    }

    /// P3d. An index that is missing for an instant is read on the next attempt: `index` is renamed away before the
    /// capture and renamed back by the reader's seam before attempt 2; the real staged tree is recorded.
    /// Fails with `HydrangeaStagedTree.readIndex`: the attempt limit `1...3` replaced by `1...1` ("unavailable").
    @Test(.timeLimit(.minutes(2))) func anIndexMissingForAnInstantIsReadOnTheNextAttempt() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        let session = try idxSession(base + "/s", git: git)
        try idxWrite("staged\n", to: session.worktree + "/staged.txt")
        try idxRun(git, ["add", "staged.txt"], in: session.worktree)
        let expected = try idxStagedTreeOfCopy(git, index: session.realIndex, in: session.worktree, base: base)
        let index = session.realIndex
        let away = index + ".away"
        #expect(rename(index, away) == 0)
        let store = await makeStore(base + "/store")
        let snap = snapshotter(store)
        let ctx = context(session)
        let outcome = try await HydrangeaStagedTree.$testBeforeIndexReread.withValue({ attempt in
            if attempt == 2 { _ = rename(away, index) }
        }) {
            try await snap.snapshotWorktree(ctx)
        }
        let manifest = try await manifestOf(outcome, store)
        #expect(manifest.indexTreeSHA == expected)
        #expect(manifest.indexUnavailable == false)
    }

    // MARK: P4, P4b: the real empty staged state is kept; the predicate

    /// P4 (pin). A checkout whose every file is deleted and whose index is emptied (`git rm -r --cached .`) really has an
    /// empty staged state beside an empty work tree: the empty tree is recorded, not "unavailable".
    /// Fails with `HydrangeaStagedTree.standsForUnavailableIndex`: `&& !isEmptyTree(worktree)` dropped.
    @Test(.timeLimit(.minutes(2))) func aTrulyEmptyCheckoutKeepsItsEmptyStagedTree() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        let session = try idxSession(base + "/s", git: git)
        try idxRun(git, ["rm", "-r", "--cached", "-q", "."], in: session.worktree)
        for entry in try FileManager.default.contentsOfDirectory(atPath: session.worktree) where entry != ".git" {
            try FileManager.default.removeItem(atPath: session.worktree + "/" + entry)
        }
        let store = await makeStore(base + "/store")
        let outcome = try await snapshotter(store).snapshotWorktree(context(session))
        let manifest = try await manifestOf(outcome, store)
        #expect(manifest.indexTreeSHA == "4b825dc642cb6eb9a060e54bf8d69288fbee4904")
        #expect(manifest.worktreeTreeSHA == "4b825dc642cb6eb9a060e54bf8d69288fbee4904")
        #expect(manifest.indexUnavailable == false)
    }

    /// P4b. The predicate is true only for (empty staged, full work tree, full HEAD), in both object formats; the empty
    /// tree literals by id length.
    /// Fails with each conjunct of `HydrangeaStagedTree.standsForUnavailableIndex` dropped in turn (three edits, three
    /// runs).
    @Test(.timeLimit(.minutes(2))) func theUnavailableShapeNeedsAllThreeTrees() {
        let formats: [(empty: String, full: String)] = [
            ("4b825dc642cb6eb9a060e54bf8d69288fbee4904", String(repeating: "1a", count: 20)),
            ("6ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc5321", String(repeating: "2b", count: 32)),
        ]
        for format in formats {
            for staged in [format.empty, format.full] {
                for worktree in [format.empty, format.full] {
                    for head in [format.empty, format.full] {
                        let expected = staged == format.empty && worktree == format.full && head == format.full
                        #expect(
                            HydrangeaStagedTree.standsForUnavailableIndex(
                                staged: staged, worktree: worktree, headTree: head) == expected,
                            "staged \(staged) worktree \(worktree) head \(head)")
                    }
                }
            }
            #expect(HydrangeaStagedTree.isEmptyTree(format.empty))
            #expect(!HydrangeaStagedTree.isEmptyTree(format.full))
        }
        #expect(HydrangeaStagedTree.emptyTree(forObjectIDHexLength: 40) == formats[0].empty)
        #expect(HydrangeaStagedTree.emptyTree(forObjectIDHexLength: 64) == formats[1].empty)
        #expect(HydrangeaStagedTree.emptyTree(forObjectIDHexLength: 41) == nil)
    }

    // MARK: P5: an agent's add during the capture

    /// P5. An agent's `git add` on the REAL index while the capture runs (after the copy is written, before `write-tree`
    /// reads it: the copy seam runs it synchronously through plain git) is kept, and is not recorded halfway: the staged
    /// tree is the pre-add tree, the real index lists the added file afterwards, and the next capture records the
    /// post-add tree. Also checks where the copy lives (P12): the package's scratch folder, purpose `staged`, never the
    /// work tree, the repository or the git directory.
    /// Fails with P1's revert (the staged tree is the post-add tree).
    @Test(.timeLimit(.minutes(2))) func anAgentAddDuringTheCaptureIsKeptAndNotRecordedHalfway() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        let session = try idxSession(base + "/s", git: git)
        try idxWrite("changed, unstaged\n", to: session.worktree + "/README.md")
        try idxWrite("added by the agent mid-capture\n", to: session.worktree + "/extra.txt")
        let preAdd = try idxStagedTreeOfCopy(git, index: session.realIndex, in: session.worktree, base: base)
        let store = await makeStore(base + "/store")
        let snap = snapshotter(store)
        let ctx = context(session)
        let seen = IdxBox()
        let worktree = session.worktree
        let outcome = try await HydrangeaSnapshotter.$testAfterStagedCopy.withValue({ _, copy in
            seen.append(copy)
            try? idxRun(git, ["add", "extra.txt"], in: worktree)
        }) {
            try await snap.snapshotWorktree(ctx)
        }
        let manifest = try await manifestOf(outcome, store)
        #expect(manifest.indexTreeSHA == preAdd)
        #expect(try idxOutput(git, ["ls-files", "--", "extra.txt"], in: worktree, base: base) == "extra.txt")
        let postAdd = try idxStagedTreeOfCopy(git, index: session.realIndex, in: session.worktree, base: base)
        #expect(postAdd != preAdd)
        let second = try await manifestOf(try await snap.snapshotWorktree(ctx), store)
        #expect(second.indexTreeSHA == postAdd)

        let copies = seen.values
        #expect(copies.count == 1)
        let profileRoot = try #require(HostGitSDKProfile.root(augmentedSearchEnvironment: nil))
        for copy in copies {
            #expect(copy.hasPrefix(profileRoot + "/index/"))
            #expect((copy as NSString).lastPathComponent.contains("-staged-"))
            #expect(!copy.hasPrefix(session.repo + "/"))
            #expect(!copy.hasPrefix(session.worktree + "/"))
            #expect(!copy.hasPrefix(session.gitDirectory + "/"))
            #expect(!FileManager.default.fileExists(atPath: copy))
        }
    }

    // MARK: P6, P7: the restores of an older empty staged snapshot

    /// P6. A snapshot as an older app recorded it (the seam keeps the empty staged tree; the index removed beside a full
    /// HEAD) restores with every change STAGED: `indexUnavailable` is true, the restored index's tree is the snapshot's
    /// working-files tree, and every changed and formerly untracked path is staged against the tip.
    /// Fails with `HydrangeaRestore.materializeWorktreeWithActivity`: the skip condition
    /// (`HydrangeaStagedTree.standsForUnavailableIndex(…)`) replaced by `false`.
    @Test(.timeLimit(.minutes(2))) func restoringAnOlderEmptyStagedSnapshotKeepsEveryChangeStaged() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        let session = try idxSession(base + "/s", git: git)
        try idxWrite("landed on the session branch\n", to: session.worktree + "/committed.txt")
        try idxRun(git, ["add", "committed.txt"], in: session.worktree)
        try idxRun(git, ["commit", "-q", "-m", "session work"], in: session.worktree)
        try idxWrite("staged\n", to: session.worktree + "/staged.txt")
        try idxRun(git, ["add", "staged.txt"], in: session.worktree)
        try idxWrite("changed, unstaged\n", to: session.worktree + "/README.md")
        try idxWrite("never added\n", to: session.worktree + "/untracked.txt")
        try FileManager.default.removeItem(atPath: session.worktree + "/doomed.txt")
        try FileManager.default.removeItem(atPath: session.realIndex)

        let store = await makeStore(base + "/store")
        let snap = snapshotter(store)
        let ctx = context(session)
        let outcome = try await HydrangeaSnapshotter.$testKeepsEmptyStagedTree.withValue(true) {
            _ = try await snap.snapshotHistory(
                project: projectRef(), sessionID: ctx.sessionID, repoPath: session.worktree,
                ref: "refs/heads/\(ctx.branch)", baseSHA: session.baseSHA, originSafeSHA: session.baseSHA,
                ownerDeviceID: "host-A", ownerGeneration: 1)
            return try await snap.snapshotWorktree(ctx)
        }
        let manifest = try await manifestOf(outcome, store)
        #expect(manifest.indexTreeSHA == "4b825dc642cb6eb9a060e54bf8d69288fbee4904")  // precondition: the older shape
        let tip = try #require(manifest.branchTipSHA)
        let wtTree = try #require(manifest.worktreeTreeSHA)

        let receiver = base + "/receiver"
        try idxRun(git, ["clone", "--quiet", "--single-branch", "--branch", "main", session.repo, receiver], in: base)
        let restoredPath = base + "/restored"
        let restored = try await HydrangeaRestore(store: store, keyProvider: { [key] _ in key }).materializeWorktree(
            projectRepoPath: receiver, projectUUID: projectUUID, sessionID: ctx.sessionID, at: restoredPath)
        #expect(restored.indexUnavailable == true)
        #expect(try idxOutput(git, ["write-tree"], in: restoredPath, base: base) == wtTree)
        let staged = try idxOutput(git, ["diff", "--cached", "--name-only", tip], in: restoredPath, base: base)
        #expect(Set(staged.split(separator: "\n").map(String.init))
            == ["README.md", "doomed.txt", "staged.txt", "untracked.txt"])
    }

    /// P7. The root lane's replay of such an older root snapshot (captured under the seam with the root index removed)
    /// keeps every change staged: the receiver's index tree is the snapshot's working-files tree.
    /// Fails with `HydrangeaRestore.redirtyExistingWorktreeWithActivity`: the skip condition replaced by `false`.
    @Test(.timeLimit(.minutes(2))) func redirtyingAnOlderEmptyRootSnapshotKeepsEveryChangeStaged() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        let root = try idxRootRepository(base + "/r", git: git)
        try idxWrite("staged at the root\n", to: root + "/staged.txt")
        try idxRun(git, ["add", "staged.txt"], in: root)
        try idxWrite("changed, unstaged\n", to: root + "/README.md")
        try idxWrite("never added\n", to: root + "/untracked.txt")
        try FileManager.default.removeItem(atPath: root + "/doomed.txt")
        try FileManager.default.removeItem(atPath: root + "/.git/index")

        let store = await makeStore(base + "/store")
        let snap = snapshotter(store)
        let project = projectRef()
        let captured = try await HydrangeaSnapshotter.$testKeepsEmptyStagedTree.withValue(true) {
            try await snap.captureStableRootCheckout(
                project: project, rootPath: root, ownerDeviceID: "host-A", ownerGeneration: 1, exact: true)
        }
        guard case .captured(let checkout) = captured else {
            Issue.record("expected a captured root checkout, got \(captured)")
            return
        }
        let manifest = try #require(try await store.manifest(id: checkout.manifestID, projectUUID: projectUUID))
        #expect(manifest.indexTreeSHA == "4b825dc642cb6eb9a060e54bf8d69288fbee4904")  // precondition: the older shape
        let wtTree = try #require(manifest.worktreeTreeSHA)

        let receiver = base + "/receiver"
        try idxRun(git, ["clone", "--quiet", "--single-branch", "--branch", "main", root, receiver], in: base)
        try await HydrangeaRestore(store: store, keyProvider: { [key] _ in key }).redirtyExistingWorktree(
            projectUUID: projectUUID, manifestID: checkout.manifestID, at: receiver)
        #expect(try idxOutput(git, ["write-tree"], in: receiver, base: base) == wtTree)
        let staged = try idxOutput(git, ["diff", "--cached", "--name-only", "HEAD"], in: receiver, base: base)
        #expect(Set(staged.split(separator: "\n").map(String.init))
            == ["README.md", "doomed.txt", "staged.txt", "untracked.txt"])
    }

    // MARK: P9, P9b, P11: an index that cannot be read records nothing; no copy outlives its capture

    /// P9. A directory and a FIFO at `<git dir>/index` make the capture throw (at once, without blocking on the FIFO), the
    /// stream's head does not move, and no staged copy is left. The index is missing at the reader's first attempt and the
    /// seam puts the directory or FIFO in place before attempt 2: the capture's own `git status`, which runs before the
    /// reader, would itself die on a directory and block forever opening a FIFO (and the runner refuses every git call
    /// while `index` is not a regular file). So the test asserts that the throw is the READER's own (at attempt 2, no
    /// attempt 3: a non-regular file is never re-read), not a later refusal of the runner.
    /// Fails with `HydrangeaStagedTree.readIndex`: the not-`S_ISREG` branch of the read answering "missing" (`.absent`)
    /// instead of throwing (the capture then records "unavailable").
    @Test(.timeLimit(.minutes(2))) func anIndexThatCannotBeReadIsNeverRecorded() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        for fifo in [false, true] {
            let session = try idxSession(base + (fifo ? "/fifo" : "/directory"), git: git)
            try idxWrite("dirty\n", to: session.worktree + "/u.txt")
            let store = await makeStore(base + (fifo ? "/fifo-store" : "/directory-store"))
            let snap = snapshotter(store)
            let ctx = context(session)
            let first = try await manifestOf(try await snap.snapshotWorktree(ctx), store)
            let headKey = HydrangeaStreamKey(
                projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: ctx.sessionID)
            let headBefore = await store.heads(projectUUID: projectUUID)[headKey]?.manifestID
            #expect(headBefore != nil)
            try idxWrite("dirty again\n", to: session.worktree + "/u.txt")
            let index = session.realIndex
            try FileManager.default.removeItem(atPath: index)
            let attempts = IdxBox()
            do {
                let outcome = try await HydrangeaStagedTree.$testBeforeIndexReread.withValue({ attempt in
                    attempts.append(String(attempt))
                    if attempt == 2 {
                        if fifo { _ = mkfifo(index, 0o600) } else { _ = mkdir(index, 0o700) }
                    }
                }) {
                    try await snap.snapshotWorktree(ctx)
                }
                Issue.record("expected a throw (fifo: \(fifo)), got \(outcome); first \(first.indexTreeSHA ?? "nil")")
            } catch let error as GitError {
                // Expected: the reader's own refusal, nothing recorded.
                if case .commandFailed(_, _, let stderr) = error {
                    #expect(stderr.contains("not a regular file"), "\(stderr)")
                } else {
                    Issue.record("expected the reader's refusal, got \(error)")
                }
            } catch {
                // The runner refuses every call while `index` is not a regular file: a throw from anything but the
                // reader means the reader let the file through.
                Issue.record("expected the reader's refusal (fifo: \(fifo)), got \(error)")
            }
            #expect(attempts.values == ["2"])
            #expect(await store.heads(projectUUID: projectUUID)[headKey]?.manifestID == headBefore)
            #expect(try idxStagedCopies(gitDirectory: session.gitDirectory).isEmpty)
            try? FileManager.default.removeItem(atPath: index)
        }
    }

    /// P9b. The real index with its last trailer byte flipped (git reads it as the good tree, exit 0, silent): the capture
    /// throws and the stream's head does not move.
    /// Fails with `HydrangeaStagedTree.readOnce`: its call of `checkIndexBytes` replaced by `.intact` (the capture then
    /// records `.snapshotted`).
    @Test(.timeLimit(.minutes(2))) func aDamagedRealIndexIsNeverRecorded() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        let session = try idxSession(base + "/s", git: git)
        try idxWrite("dirty\n", to: session.worktree + "/u.txt")
        let store = await makeStore(base + "/store")
        let snap = snapshotter(store)
        let ctx = context(session)
        _ = try await manifestOf(try await snap.snapshotWorktree(ctx), store)
        let headKey = HydrangeaStreamKey(projectUUID: projectUUID, stream: .worktreeSnapshot, sessionID: ctx.sessionID)
        let headBefore = await store.heads(projectUUID: projectUUID)[headKey]?.manifestID
        try idxWrite("dirty again\n", to: session.worktree + "/u.txt")
        try idxFlipLastByte(session.realIndex)
        await #expect(throws: (any Error).self) { try await snap.snapshotWorktree(ctx) }
        #expect(await store.heads(projectUUID: projectUUID)[headKey]?.manifestID == headBefore)
    }

    /// P11. No staged copy (nor its `.lock`) outlives its capture: after a success, after a damaged index's failure,
    /// after a missing index ("unavailable", no copy made) and after a non-regular index's failure, the package's scratch
    /// folder holds no `<key>-staged-*` entry for this git directory.
    /// Fails with `HydrangeaSnapshotter.stagedTreeFromCopy`: its `defer` (removing the copy and its `.lock`) deleted.
    @Test(.timeLimit(.minutes(2))) func noStagedCopyOutlivesItsCapture() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        let session = try idxSession(base + "/s", git: git)
        let store = await makeStore(base + "/store")
        let snap = snapshotter(store)
        let ctx = context(session)
        let index = session.realIndex

        try idxWrite("one\n", to: session.worktree + "/u.txt")
        _ = try await manifestOf(try await snap.snapshotWorktree(ctx), store)
        #expect(try idxStagedCopies(gitDirectory: session.gitDirectory).isEmpty, "after a success")

        let saved = try Data(contentsOf: URL(fileURLWithPath: index))
        try idxWrite("two\n", to: session.worktree + "/u.txt")
        try idxFlipLastByte(index)
        await #expect(throws: (any Error).self) { try await snap.snapshotWorktree(ctx) }
        #expect(try idxStagedCopies(gitDirectory: session.gitDirectory).isEmpty, "after a damaged index")

        try FileManager.default.removeItem(atPath: index)
        try idxWrite("three\n", to: session.worktree + "/u.txt")
        let unavailable = try await manifestOf(try await snap.snapshotWorktree(ctx), store)
        #expect(unavailable.indexUnavailable == true)
        #expect(try idxStagedCopies(gitDirectory: session.gitDirectory).isEmpty, "after a missing index")

        try idxWrite("four\n", to: session.worktree + "/u.txt")
        await #expect(throws: (any Error).self) {
            try await HydrangeaStagedTree.$testBeforeIndexReread.withValue({ attempt in
                if attempt == 2 { _ = mkdir(index, 0o700) }
            }) {
                try await snap.snapshotWorktree(ctx)
            }
        }
        #expect(try idxStagedCopies(gitDirectory: session.gitDirectory).isEmpty, "after a non-regular index")
        try? FileManager.default.removeItem(atPath: index)
        try saved.write(to: URL(fileURLWithPath: index))
    }

    // MARK: P12: the scratch purpose

    /// P12. The purpose `staged` is accepted by `HostGitSDKProfile.scratchIndexPath`: a fresh name on every call, under the
    /// profile root's `index` folder, never under the repository.
    /// Fails with `HostGitProfile.swift`, `ScratchIndexes.unique`: `"staged"` removed (nil).
    @Test(.timeLimit(.minutes(2))) func theStagedScratchPurposeIsUniqueAndOutsideTheRepository() throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        let root = try idxRootRepository(base + "/r", git: git)
        let first = try #require(HostGitSDKProfile.scratchIndexPath(gitDirectory: root + "/.git", purpose: "staged"))
        let second = try #require(HostGitSDKProfile.scratchIndexPath(gitDirectory: root + "/.git", purpose: "staged"))
        #expect(first != second)
        let profileRoot = try #require(HostGitSDKProfile.root(augmentedSearchEnvironment: nil))
        #expect(first.hasPrefix(profileRoot + "/index/"))
        #expect((first as NSString).lastPathComponent.contains("-staged-"))
        #expect(!first.hasPrefix(root + "/"))
    }

    // MARK: P13, P13b: the validator and the reader

    /// P13. The damaged-copy table, against the validator alone: a good 9-entry SHA-1 index made by git, its damaged
    /// variants (the measured ones), git's own empty index, and a good SHA-256 index read with both trailer lengths.
    /// Fails with each one-edit revert of `HydrangeaStagedTree.checkIndexBytes`, each run alone: the trailer comparison
    /// made always equal (the rows "650 B", "last trailer byte", "byte 415", "7 zero bytes appended" fail); the entry
    /// bound removed ("300 B, last 20 zeroed" fails); the signature test removed ("byte 0" fails); the version test removed
    /// ("version 5" fails); the zero-trailer acceptance removed ("trailer zeroed" fails); the digest fixed to SHA-1 (the
    /// SHA-256 row with 32 fails).
    @Test(.timeLimit(.minutes(2))) func theDamagedCopyTable() throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        let good = try idxNineEntryIndex(git, at: base + "/sha1", objectFormat: nil)
        #expect(good.count > 670)
        #expect(HydrangeaStagedTree.checkIndexBytes(good, hashLength: 20) == .intact)

        func check(_ bytes: [UInt8]) -> HydrangeaStagedTree.IndexBytesCheck {
            HydrangeaStagedTree.checkIndexBytes(bytes, hashLength: 20)
        }
        func zeroingTail(_ bytes: [UInt8], _ count: Int) -> [UInt8] {
            var copy = bytes
            for offset in (copy.count - count)..<copy.count { copy[offset] = 0 }
            return copy
        }
        func flipping(_ bytes: [UInt8], at offset: Int) -> [UInt8] {
            var copy = bytes
            copy[offset] ^= 0xFF
            return copy
        }

        #expect(check([]) == .damaged("short"))
        #expect(check(Array(good.prefix(12))) == .damaged("short"))
        let emptyIndexPath = base + "/empty-index"
        try idxRun(git, ["read-tree", "--empty"], in: base + "/sha1", environment: ["GIT_INDEX_FILE": emptyIndexPath])
        let emptyIndex = [UInt8](try Data(contentsOf: URL(fileURLWithPath: emptyIndexPath)))
        #expect(check(emptyIndex) == .intact)
        #expect(check(Array(good.prefix(40))) == .damaged("entries"))
        #expect(check(Array(good.prefix(300))) == .damaged("entries"))
        #expect(check(zeroingTail(Array(good.prefix(300)), 20)) == .damaged("entries"))
        #expect(check(Array(good.prefix(650))) == .damaged("checksum"))
        #expect(check(flipping(good, at: good.count - 1)) == .damaged("checksum"))
        #expect(check(flipping(good, at: 415)) == .damaged("checksum"))
        #expect(check(zeroingTail(good, 20)) == .intact)
        #expect(check(good + [UInt8](repeating: 0, count: 7)) == .damaged("checksum"))

        let body = Array(good.dropLast(20))
        var badSignature = body
        badSignature[0] ^= 0xFF
        #expect(check(idxWithSHA1Trailer(badSignature)) == .damaged("signature"))
        var badVersion = body
        badVersion[4] = 0
        badVersion[5] = 0
        badVersion[6] = 0
        badVersion[7] = 5
        #expect(check(idxWithSHA1Trailer(badVersion)) == .damaged("version"))

        let sha256 = try idxNineEntryIndex(git, at: base + "/sha256", objectFormat: "sha256")
        #expect(HydrangeaStagedTree.checkIndexBytes(sha256, hashLength: 32) == .intact)
        #expect(HydrangeaStagedTree.checkIndexBytes(sha256, hashLength: 20) == .damaged("checksum"))
        #expect(HydrangeaStagedTree.checkIndexBytes(good, hashLength: 21) == .damaged("format"))
    }

    /// P13b. The reader against the filesystem: missing on every attempt is `.missing` (the seam sees attempts 2 and 3);
    /// a directory, a FIFO (returning at once), a link to a good index and a sparse file of 513 MiB throw; a good index is
    /// returned byte for byte.
    /// Fails with `HydrangeaStagedTree.readOnce`: `O_NOFOLLOW` dropped from the open (the link case returns `.bytes`); with
    /// `O_NONBLOCK` dropped the FIFO case blocks until the time limit.
    @Test(.timeLimit(.minutes(2))) func theReaderTable() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        let good = try idxNineEntryIndex(git, at: base + "/sha1", objectFormat: nil)
        let goodPath = base + "/good-index"
        try Data(good).write(to: URL(fileURLWithPath: goodPath))

        let attempts = IdxBox()
        let missing = try await HydrangeaStagedTree.$testBeforeIndexReread.withValue({ attempt in
            attempts.append(String(attempt))
        }) {
            try await HydrangeaStagedTree.readIndex(atPath: base + "/no-such-index", hashLength: 20)
        }
        #expect(missing == .missing)
        #expect(attempts.values == ["2", "3"])

        #expect(try await HydrangeaStagedTree.readIndex(atPath: goodPath, hashLength: 20) == .bytes(good))

        let directory = base + "/directory-index"
        #expect(mkdir(directory, 0o700) == 0)
        await #expect(throws: GitError.self) {
            _ = try await HydrangeaStagedTree.readIndex(atPath: directory, hashLength: 20)
        }

        let fifo = base + "/fifo-index"
        #expect(mkfifo(fifo, 0o600) == 0)
        await #expect(throws: GitError.self) {
            _ = try await HydrangeaStagedTree.readIndex(atPath: fifo, hashLength: 20)
        }

        let link = base + "/link-index"
        #expect(symlink(goodPath, link) == 0)
        await #expect(throws: GitError.self) {
            _ = try await HydrangeaStagedTree.readIndex(atPath: link, hashLength: 20)
        }

        let large = base + "/large-index"
        let descriptor = open(large, O_CREAT | O_WRONLY | O_CLOEXEC, 0o600)
        #expect(descriptor >= 0)
        #expect(ftruncate(descriptor, off_t(513 << 20)) == 0)
        _ = close(descriptor)
        await #expect(throws: GitError.self) {
            _ = try await HydrangeaStagedTree.readIndex(atPath: large, hashLength: 20)
        }
    }

    // MARK: P14, P14b: a git trace variable cannot make a capture throw

    /// P14. The environment of the one `write-tree` call on the copy, against the helper alone (pure): `GIT_INDEX_FILE` is
    /// the copy's path and each of the twelve git trace variables (`GIT_TRACE`, `GIT_TRACE2`, `GIT_TRACE2_EVENT`,
    /// `GIT_TRACE2_PERF`, `GIT_TRACE_PERFORMANCE`, `GIT_TRACE_SETUP`, `GIT_TRACE_PACK_ACCESS`, `GIT_TRACE_PACKET`,
    /// `GIT_TRACE_REFS`, `GIT_TRACE_SHALLOW`, `GIT_TRACE_FSMONITOR`, `GIT_TRACE_CURL`) is `"0"`; nothing else is in it.
    /// Fails with `HydrangeaSnapshotter.stagedWriteTreeEnvironment(copy:)` returning only `GIT_INDEX_FILE` (the twelve
    /// rows fail).
    @Test(.timeLimit(.minutes(2))) func theWriteTreeEnvironmentSwitchesEveryTraceVariableOff() {
        let copy = "/somewhere/index/0123456789abcdef-staged-UUID"
        let environment = HydrangeaSnapshotter.stagedWriteTreeEnvironment(copy: copy)
        #expect(environment["GIT_INDEX_FILE"] == copy)
        let names = [
            "GIT_TRACE", "GIT_TRACE2", "GIT_TRACE2_EVENT", "GIT_TRACE2_PERF", "GIT_TRACE_PERFORMANCE", "GIT_TRACE_SETUP",
            "GIT_TRACE_PACK_ACCESS", "GIT_TRACE_PACKET", "GIT_TRACE_REFS", "GIT_TRACE_SHALLOW", "GIT_TRACE_FSMONITOR",
            "GIT_TRACE_CURL",
        ]
        #expect(names.count == 12)
        for name in names { #expect(environment[name] == "0", "\(name) = \(String(describing: environment[name]))") }
        #expect(environment.count == 13)
    }

    /// P14b. The value wins, in a real child, without touching this process's environment (a trace variable set for the
    /// process would leak into every other suite's git children). Three steps in a throwaway repository, `write-tree` on
    /// a copy of its index. (1) The runner's own merge, `HostGitHardening.prepare` for a located, profiled call, given an
    /// inherited environment holding `GIT_TRACE=1`, `GIT_TRACE2=1` and the helper's environment as the caller's: every
    /// trace variable of the child's environment is `"0"` (control: with only `GIT_INDEX_FILE` as the caller's, the
    /// inherited `1` reaches the child). (2) Real git with `GIT_TRACE=1` or `GIT_TRACE2=1` alone prints on standard error
    /// with exit 0 (control: the test would notice if git stopped honouring the variables). (3) Real git with the helper's
    /// environment merged over the one that sets both: exit 0, an empty standard error, and the tree the call gives with
    /// no trace variable at all.
    /// Fails with `HydrangeaSnapshotter.stagedWriteTreeEnvironment(copy:)` returning only `GIT_INDEX_FILE`: step 1 finds
    /// the inherited `1` in the child's environment and step 3 finds trace lines on standard error.
    @Test(.timeLimit(.minutes(2))) func aTraceVariableInTheInheritedEnvironmentCannotReachTheWriteTreeCall() throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())
        let root = try idxRootRepository(base + "/r", git: git)
        let copy = base + "/copy-index"
        try FileManager.default.copyItem(atPath: root + "/.git/index", toPath: copy)
        let names = [
            "GIT_TRACE", "GIT_TRACE2", "GIT_TRACE2_EVENT", "GIT_TRACE2_PERF", "GIT_TRACE_PERFORMANCE", "GIT_TRACE_SETUP",
            "GIT_TRACE_PACK_ACCESS", "GIT_TRACE_PACKET", "GIT_TRACE_REFS", "GIT_TRACE_SHALLOW", "GIT_TRACE_FSMONITOR",
            "GIT_TRACE_CURL",
        ]
        let inheriting = ["PATH": "/usr/bin:/bin", "GIT_TRACE": "1", "GIT_TRACE2": "1"]
        let helper = HydrangeaSnapshotter.stagedWriteTreeEnvironment(copy: copy)

        // (1) The runner's merge for a located, profiled call: the caller's value beats the inherited one.
        guard case .success(let found?) = HostGitHardening.location(cwd: root, args: ["write-tree"]) else {
            Issue.record("the throwaway repository was not located")
            return
        }
        func childEnvironment(caller: [String: String]) -> [String: String]? {
            guard case .success(let prepared) = HostGitHardening.prepare(
                args: ["write-tree"], callerEnvironment: caller, inheritedEnvironment: inheriting, cwd: root,
                gitVersion: "2.56.0", profileCommonDirectory: base + "/S", requiredFilters: [],
                commonDirectory: found.commonDirectory)
            else { return nil }
            return prepared.environment
        }
        let merged = try #require(childEnvironment(caller: helper))
        for name in names { #expect(merged[name] == "0", "merged \(name) = \(String(describing: merged[name]))") }
        #expect(merged["GIT_INDEX_FILE"] == copy)
        let control = try #require(childEnvironment(caller: ["GIT_INDEX_FILE": copy]))
        #expect(control["GIT_TRACE"] == "1")
        #expect(control["GIT_TRACE2"] == "1")

        // (2) Real git: the variables alone print on standard error with exit 0.
        let quiet = try idxWriteTree(git, in: root, base: base, environment: ["GIT_INDEX_FILE": copy])
        #expect(quiet.status == 0)
        #expect(quiet.stderr.isEmpty)
        #expect(!quiet.stdout.isEmpty)
        for name in ["GIT_TRACE", "GIT_TRACE2"] {
            let traced = try idxWriteTree(git, in: root, base: base, environment: ["GIT_INDEX_FILE": copy, name: "1"])
            #expect(traced.status == 0, "\(name)")
            #expect(!traced.stderr.isEmpty, "\(name) printed nothing on standard error")
            #expect(traced.stdout == quiet.stdout, "\(name)")
        }

        // (3) The helper's environment merged over the one that sets both: the same tree, nothing on standard error.
        var overInherited = ["GIT_TRACE": "1", "GIT_TRACE2": "1"]
        for (name, value) in helper { overInherited[name] = value }
        let result = try idxWriteTree(git, in: root, base: base, environment: overInherited)
        #expect(result.status == 0)
        #expect(result.stderr.isEmpty, "standard error: \(result.stderr)")
        #expect(result.stdout == quiet.stdout)
    }

    /// `git write-tree` started directly (no system or global config, `HOME` the working folder) with the caller's extra
    /// variables, bounded at 60 s; what it printed on both streams (through files under `base`) and its exit status.
    private func idxWriteTree(
        _ git: String, in cwd: String, base: String, environment extra: [String: String]
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        let outPath = base + "/wt-out-\(UUID().uuidString)"
        let errPath = base + "/wt-err-\(UUID().uuidString)"
        guard FileManager.default.createFile(atPath: outPath, contents: nil),
            FileManager.default.createFile(atPath: errPath, contents: nil)
        else { throw CocoaError(.fileWriteUnknown) }
        let out = try FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
        let err = try FileHandle(forWritingTo: URL(fileURLWithPath: errPath))
        defer {
            try? out.close()
            try? err.close()
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: git)
        process.arguments = ["write-tree"]
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        var environment = [
            "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "HOME": cwd, "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0",
        ]
        for (name, value) in extra { environment[name] = value }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = err
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        if exited.wait(timeout: .now() + 60) == .timedOut {
            process.terminate()
            _ = exited.wait(timeout: .now() + 5)
            throw IdxFailure(what: "git write-tree ran past its bound")
        }
        let text = { (path: String) in
            String(decoding: FileManager.default.contents(atPath: path) ?? Data(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (process.terminationStatus, text(outPath), text(errPath))
    }

    // MARK: - Fixture (this suite)

    private func projectRef() -> HydrangeaManifest.ProjectRef {
        .init(uuid: projectUUID, localOnly: false)
    }

    private func makeStore(_ path: String) async -> HydrangeaShardStore {
        let store = HydrangeaShardStore(root: URL(fileURLWithPath: path), keyProvider: { [key] _ in key })
        await store.setGarbageCollectionUnchangedSettle(seconds: .infinity)
        return store
    }

    private func snapshotter(_ store: HydrangeaShardStore) -> HydrangeaSnapshotter {
        HydrangeaSnapshotter(store: store, keyProvider: { [key] _ in key })
    }

    private func context(_ session: IdxSession) -> HydrangeaSnapshotter.SessionContext {
        .init(
            sessionID: "idx-1", worktreePath: session.worktree, branch: "idx/s1", baseSHA: session.baseSHA,
            project: projectRef(), ownerDeviceID: "host-A", ownerGeneration: 1)
    }

    /// The manifest a `.snapshotted` outcome names; throws for any other outcome.
    private func manifestOf(
        _ outcome: HydrangeaSnapshotter.Outcome, _ store: HydrangeaShardStore
    ) async throws -> HydrangeaManifest {
        guard case .snapshotted(let id) = outcome else {
            throw IdxFailure(what: "expected a snapshot, got \(outcome)")
        }
        guard let manifest = try await store.manifest(id: id, projectUUID: projectUUID) else {
            throw IdxFailure(what: "no manifest \(id)")
        }
        return manifest
    }
}

// MARK: - Helpers (this file only)

/// A throwaway repository `repo` on `main` and a linked session worktree `worktree` on `idx/s1`.
private struct IdxSession {
    let repo: String
    let worktree: String
    let gitDirectory: String
    let baseSHA: String
    var realIndex: String { gitDirectory + "/index" }
}

private struct IdxFailure: Error {
    let what: String
}

/// Strings set from a `@Sendable` closure and read by the test.
private final class IdxBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    func append(_ value: String) {
        lock.lock()
        stored.append(value)
        lock.unlock()
    }

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// An index file's identity: sha256 of its bytes, size, inode and modification time in ns (`lstat`); nil when absent.
private struct IdxIdentity: Equatable {
    let digest: String
    let size: Int64
    let inode: UInt64
    let modifiedNanoseconds: Int64
}

private func idxIdentity(_ path: String) -> IdxIdentity? {
    var info = stat()
    guard lstat(path, &info) == 0, let data = FileManager.default.contents(atPath: path) else { return nil }
    #if canImport(Darwin)
    let modified = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
    #else
    let modified = Int64(info.st_mtim.tv_sec) * 1_000_000_000 + Int64(info.st_mtim.tv_nsec)
    #endif
    return IdxIdentity(
        digest: HydrangeaCrypto.blobID(data), size: Int64(info.st_size), inode: UInt64(info.st_ino),
        modifiedNanoseconds: modified)
}

/// A fresh folder under the temporary directory (`nucleic-tests-idx-<8 hex>`), canonical; the caller removes it.
private func idxTemporary() throws -> String {
    let suffix = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("nucleic-tests-idx-\(suffix)").path
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

private func idxWrite(_ text: String, to path: String) throws {
    try FileManager.default.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// The machine's git for direct runs; nil when there is none.
private func idxGit() -> String? {
    ["/usr/bin/git", "/usr/local/bin/git", "/opt/homebrew/bin/git"].first {
        FileManager.default.isExecutableFile(atPath: $0)
    }
}

/// git started directly (not through the runner), with no system or global config, `HOME` the working folder, a
/// made-up identity and the caller's extra variables; standard output to `stdoutPath` (else discarded); bounded at 60 s
/// (then terminated). Throws on a non-zero exit or the bound.
private func idxRun(
    _ git: String, _ args: [String], in cwd: String, environment extra: [String: String] = [:],
    stdoutPath: String? = nil
) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: git)
    process.arguments = args
    process.currentDirectoryURL = URL(fileURLWithPath: cwd)
    var environment = [
        "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "HOME": cwd, "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t.invalid",
        "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t.invalid", "GIT_TERMINAL_PROMPT": "0",
    ]
    for (name, value) in extra { environment[name] = value }
    process.environment = environment
    process.standardInput = FileHandle.nullDevice
    var output: FileHandle?
    if let stdoutPath {
        guard FileManager.default.createFile(atPath: stdoutPath, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        output = try FileHandle(forWritingTo: URL(fileURLWithPath: stdoutPath))
        process.standardOutput = output
    } else {
        process.standardOutput = FileHandle.nullDevice
    }
    defer { try? output?.close() }
    process.standardError = FileHandle.nullDevice
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    try process.run()
    if exited.wait(timeout: .now() + 60) == .timedOut {
        process.terminate()
        _ = exited.wait(timeout: .now() + 5)
        throw IdxFailure(what: "git \(args.joined(separator: " ")) ran past its bound")
    }
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
        throw IdxFailure(what: "git \(args.joined(separator: " ")) exited \(process.terminationStatus)")
    }
}

/// `idxRun` returning what git printed on standard output, trimmed (through a file under `base`, so no pipe can fill).
private func idxOutput(
    _ git: String, _ args: [String], in cwd: String, base: String, environment: [String: String] = [:]
) throws -> String {
    let path = base + "/output-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: path) }
    try idxRun(git, args, in: cwd, environment: environment, stdoutPath: path)
    return String(decoding: FileManager.default.contents(atPath: path) ?? Data(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

/// A repository on `main` at `path` with `README.md`, `doomed.txt` and `notes/a.txt` committed (or one empty commit).
private func idxRepository(_ git: String, at path: String, committedFiles: Bool = true) throws -> String {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try idxRun(git, ["init", "-q", "-b", "main", path], in: path)
    if committedFiles {
        try idxWrite("hello index round\n", to: path + "/README.md")
        try idxWrite("this file will be deleted\n", to: path + "/doomed.txt")
        try idxWrite("a note\n", to: path + "/notes/a.txt")
        try idxRun(git, ["add", "-A"], in: path)
        try idxRun(git, ["commit", "-q", "-m", "first"], in: path)
    } else {
        try idxRun(git, ["commit", "-q", "--allow-empty", "-m", "first"], in: path)
    }
    return HostGitHardening.canonicalPath(path) ?? path
}

/// A root checkout (the repository itself on `main`), canonical.
private func idxRootRepository(_ base: String, git: String) throws -> String {
    try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
    return try idxRepository(git, at: base + "/repo")
}

/// A repository and a linked worktree on `idx/s1` forked from `main`.
private func idxSession(_ base: String, git: String, committedFiles: Bool = true) throws -> IdxSession {
    try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
    let repo = try idxRepository(git, at: base + "/repo", committedFiles: committedFiles)
    let worktree = base + "/wt"
    try idxRun(git, ["worktree", "add", "-q", "-b", "idx/s1", worktree, "main"], in: repo)
    let gitDirectory = try idxOutput(git, ["rev-parse", "--absolute-git-dir"], in: worktree, base: base)
    let baseSHA = try idxOutput(git, ["rev-parse", "main"], in: repo, base: base)
    return IdxSession(
        repo: repo, worktree: HostGitHardening.canonicalPath(worktree) ?? worktree, gitDirectory: gitDirectory,
        baseSHA: baseSHA)
}

/// The staged tree git computes from a COPY of the index at `index` (the real index is only read).
private func idxStagedTreeOfCopy(_ git: String, index: String, in cwd: String, base: String) throws -> String {
    let copy = base + "/expected-index-\(UUID().uuidString)"
    defer {
        try? FileManager.default.removeItem(atPath: copy)
        try? FileManager.default.removeItem(atPath: copy + ".lock")
    }
    try FileManager.default.copyItem(atPath: index, toPath: copy)
    return try idxOutput(git, ["write-tree"], in: cwd, base: base, environment: ["GIT_INDEX_FILE": copy])
}

/// The index at `path` rewritten with its last byte (the trailer's) flipped.
private func idxFlipLastByte(_ path: String) throws {
    var bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: path)))
    bytes[bytes.count - 1] ^= 0xFF
    try Data(bytes).write(to: URL(fileURLWithPath: path))
}

/// This git directory's staged copies (and their `.lock`s) in the package's scratch folder.
private func idxStagedCopies(gitDirectory: String) throws -> [String] {
    guard let persistent = HostGitSDKProfile.scratchIndexPath(gitDirectory: gitDirectory, purpose: "snapshot") else {
        throw IdxFailure(what: "no scratch folder")
    }
    let folder = (persistent as NSString).deletingLastPathComponent
    let key = String((persistent as NSString).lastPathComponent.dropLast("-snapshot".count))
    return try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0.hasPrefix(key + "-staged-") }
}

/// A good index of 9 entries made by git (`add -A` of 9 files with long names, so it is larger than 670 bytes), in a
/// throwaway repository at `path` of the given object format (nil: SHA-1).
private func idxNineEntryIndex(_ git: String, at path: String, objectFormat: String?) throws -> [UInt8] {
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    var initArgs = ["init", "-q", "-b", "main"]
    if let objectFormat { initArgs.append("--object-format=\(objectFormat)") }
    try idxRun(git, initArgs + [path], in: path)
    for number in 1...9 {
        try idxWrite(
            "entry \(number) of the table\n", to: path + "/table-entry-number-\(number)-of-nine-with-a-long-name.txt")
    }
    try idxRun(git, ["add", "-A"], in: path)
    return [UInt8](try Data(contentsOf: URL(fileURLWithPath: path + "/.git/index")))
}

/// `body` followed by its SHA-1 (a version-2 index's trailer).
private func idxWithSHA1Trailer(_ body: [UInt8]) -> [UInt8] {
    #if canImport(CryptoKit) || canImport(Crypto)
    return body + Array(Insecure.SHA1.hash(data: Data(body)))
    #else
    return body
    #endif
}

#endif
