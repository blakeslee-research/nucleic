// Round 6e, the call sites (E3; `.orchestra-notes/h3-6d-review-b.md` B1 to B15, review C's C-8 and C-2b): every app commit
// moves exactly the branch the app's records name (a HEAD an agent re-points refuses, or changes nothing); the squash and
// the promotions commit a tree from an index only the app writes; the batched ownership answer equals the per-file one;
// a name holding U+FFFD is ordinary and the worktree list is read with `-z`; the app's own merges end with
// `reset --merge`, which stores an autostash and never applies it; a refused commit of a second chat still shows; the
// journal's texts name no record file and a newer schema is a structured flag; an empty message refuses.
// Real git in throwaway repositories; set-up steps that stand for the user's or the agent's own git use plain git
// (`PlumbingGit.plain`, from HostGitPlumbingCommitTests.swift). POSIX only. Each test's comment says why it fails on the
// code before this round.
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

// MARK: - Helpers

private enum SixE {
    /// The admin directory (`<C>/worktrees/<name>`) of the linked worktree at `workTree`, from its `.git` file.
    static func adminDirectory(ofWorktree workTree: String) throws -> String {
        let pointer = try String(contentsOfFile: workTree + "/.git", encoding: .utf8)
        guard let line = pointer.split(separator: "\n").first, line.hasPrefix("gitdir: ") else {
            throw PlumbingGitFailure(description: "no gitdir pointer")
        }
        let target = String(line.dropFirst("gitdir: ".count))
        return target.hasPrefix("/") ? target : PlumbingGit.canonical(workTree + "/" + target)
    }

    /// Writes `ref: <ref>` into the HEAD file of the git directory `gitDirectory`, as an agent can.
    static func repoint(_ gitDirectory: String, to ref: String) {
        try? Data("ref: \(ref)\n".utf8).write(to: URL(fileURLWithPath: gitDirectory + "/HEAD"))
    }

    /// The admin directories of the promotions' private worktrees (`gop-…`) of the repository at `root`.
    static func promotionAdmins(_ root: String) -> [String] {
        let registry = root + "/.git/worktrees"
        // Integration round 5a (class T): since round 6e (E-fd; wiring item 8) `worktree add` runs with `.` as its path,
        // so git names the administrative entry `-`, `-1`, …, no longer after the workspace folder (`gop-…`). The filter
        // on `gop-` found nothing, and nothing was planted: the promotion cases passed whatever index the commit read
        // (measured: the promotions' tree switched off still passed). A promotion's entry is found by its back-link, as
        // the product finds it: the one whose `gitdir` names a folder below `<root>/.nucleic/promotions/`.
        return ((try? FileManager.default.contentsOfDirectory(atPath: registry)) ?? []).filter { name in
            let back = (try? String(contentsOfFile: registry + "/" + name + "/gitdir", encoding: .utf8)) ?? ""
            return back.contains("/.nucleic/promotions/")
        }.map { registry + "/" + $0 }
    }

    /// A fresh canonical scratch folder.
    static func scratch(_ tag: String) throws -> String {
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("h-6e-\(tag)-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        return PlumbingGit.canonical(raw)
    }

    /// True the first time it is asked for `name` in `folder` (a marker file), false after: hooks run more than once.
    static func firstTime(_ name: String, in folder: String) -> Bool {
        let path = folder + "/" + name
        let fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    /// Replaces the index file `index` (an agent writing it directly, without git's lock) by `index` plus an entry
    /// `evil.txt` for a blob the agent chose; with `forgingCacheTree`, by `index`'s own entries with a `TREE` extension
    /// copied from an index that holds `evil.txt` (git trusts a valid cache-tree node when it writes a tree).
    static func rewriteIndex(_ index: String, repo root: String, scratch: String, forgingCacheTree: Bool) {
        guard let real = try? Data(contentsOf: URL(fileURLWithPath: index)) else { return }
        try? Data("evil\n".utf8).write(to: URL(fileURLWithPath: scratch + "/evil-content"))
        guard let blob = try? PlumbingGit.plain(["hash-object", "-w", scratch + "/evil-content"], in: root) else { return }
        let forged = scratch + "/forged-\(UUID().uuidString)"
        if forgingCacheTree {
            let donor = scratch + "/donor-\(UUID().uuidString)"
            let env = ["GIT_INDEX_FILE": donor]
            guard (try? PlumbingGit.plain(["read-tree", "HEAD"], in: root, env: env)) != nil,
                  (try? PlumbingGit.plain(
                      ["update-index", "--add", "--cacheinfo", "100644,\(blob),evil.txt"], in: root, env: env)) != nil,
                  (try? PlumbingGit.plain(["write-tree"], in: root, env: env)) != nil,
                  let donorBytes = try? Data(contentsOf: URL(fileURLWithPath: donor)),
                  let spliced = IndexSplice.withCacheTree(of: [UInt8](donorBytes), in: [UInt8](real))
            else { return }
            try? Data(spliced).write(to: URL(fileURLWithPath: forged))
        } else {
            try? real.write(to: URL(fileURLWithPath: forged))
            _ = try? PlumbingGit.plain(
                ["update-index", "--add", "--cacheinfo", "100644,\(blob),evil.txt"], in: root,
                env: ["GIT_INDEX_FILE": forged])
        }
        _ = rename(forged, index)
    }

    /// The paths of the tree of `ref`.
    static func treePaths(_ ref: String, in repo: String) throws -> [String] {
        // Integration round 5a (class F): `-z` with `core.quotePath=false`, so a name outside ASCII is listed as itself
        // (with the default, git printed `notes\357\277\275.txt` in quotes and the U+FFFD test could never match it).
        let bytes = try PlumbingGit.plainRaw(["-c", "core.quotePath=false", "ls-tree", "-r", "-z", "--name-only", ref], in: repo)
        return bytes.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }
}

/// A git index (version 2 or 3, SHA-1) with its `TREE` extension replaced, the trailer recomputed: what an agent that
/// writes the index file can produce.
private enum IndexSplice {
    static func withCacheTree(of donor: [UInt8], in index: [UInt8]) -> [UInt8]? {
        guard let indexEnd = entriesEnd(index), let donorEnd = entriesEnd(donor),
              let tree = extensions(donor, from: donorEnd).first(where: { $0.starts(with: Array("TREE".utf8)) })
        else { return nil }
        var out = Array(index[0..<indexEnd]) + tree
        for other in extensions(index, from: indexEnd) where !other.starts(with: Array("TREE".utf8)) {
            out += other
        }
        return out + sha1(out)
    }

    private static func be32(_ bytes: [UInt8], _ at: Int) -> Int {
        Int(bytes[at]) << 24 | Int(bytes[at + 1]) << 16 | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
    }

    private static func entriesEnd(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 32, Array(bytes[0..<4]) == Array("DIRC".utf8) else { return nil }
        let version = be32(bytes, 4)
        guard version == 2 || version == 3 else { return nil }
        var offset = 12
        for _ in 0..<be32(bytes, 8) {
            guard offset + 62 <= bytes.count else { return nil }
            let flags = Int(bytes[offset + 60]) << 8 | Int(bytes[offset + 61])
            let fixed = version == 3 && flags & 0x4000 != 0 ? 64 : 62
            var end = offset + fixed
            while end < bytes.count, bytes[end] != 0 { end += 1 }
            offset += ((end - offset) + 8) / 8 * 8
        }
        return offset
    }

    private static func extensions(_ bytes: [UInt8], from start: Int) -> [[UInt8]] {
        var out: [[UInt8]] = []
        var offset = start
        while offset + 8 <= bytes.count - 20 {
            let size = be32(bytes, offset + 4)
            guard offset + 8 + size <= bytes.count - 20 else { break }
            out.append(Array(bytes[offset..<(offset + 8 + size)]))
            offset += 8 + size
        }
        return out
    }

    static func sha1(_ message: [UInt8]) -> [UInt8] {
        var h: [UInt32] = [0x6745_2301, 0xEFCD_AB89, 0x98BA_DCFE, 0x1032_5476, 0xC3D2_E1F0]
        var padded = message
        let bits = UInt64(message.count) * 8
        padded.append(0x80)
        while padded.count % 64 != 56 { padded.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) { padded.append(UInt8((bits >> UInt64(shift)) & 0xFF)) }
        for chunk in stride(from: 0, to: padded.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 80)
            for i in 0..<16 {
                let j = chunk + 4 * i
                w[i] = UInt32(padded[j]) << 24 | UInt32(padded[j + 1]) << 16 | UInt32(padded[j + 2]) << 8
                    | UInt32(padded[j + 3])
            }
            for i in 16..<80 {
                let x = w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]
                w[i] = (x << 1) | (x >> 31)
            }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4]
            for i in 0..<80 {
                let f: UInt32
                let k: UInt32
                switch i {
                case 0..<20: f = (b & c) | (~b & d); k = 0x5A82_7999
                case 20..<40: f = b ^ c ^ d; k = 0x6ED9_EBA1
                case 40..<60: f = (b & c) | (b & d) | (c & d); k = 0x8F1B_BCDC
                default: f = b ^ c ^ d; k = 0xCA62_C1D6
                }
                let t = ((a << 5) | (a >> 27)) &+ f &+ e &+ k &+ w[i]
                e = d
                d = c
                c = (b << 30) | (b >> 2)
                b = a
                a = t
            }
            h[0] = h[0] &+ a
            h[1] = h[1] &+ b
            h[2] = h[2] &+ c
            h[3] = h[3] &+ d
            h[4] = h[4] &+ e
        }
        return h.flatMap { value in [24, 16, 8, 0].map { UInt8((value >> UInt32($0)) & 0xFF) } }
    }
}

// MARK: - Item 1: the expected branch (review B1)

@Suite("round 6e: the commit moves the expected branch", .hostGitTestTrust, .localGitTransport)
struct HostGitExpectedBranchRoundSixETests {
    let trunkBranch = "nucleic/trunk"

    /// HEAD re-pointed at `main` (same commit, as right after a chat starts) before the commit: the refusal, M17b's
    /// notice (verb `branch`), and neither branch moves. Before: the swap of `HEAD` moved `main`.
    @Test func aHeadOnAnotherBranchRefusesAndMovesNothing() async throws {
        let fixture = try PlumbingFixture()
        defer { fixture.remove() }
        try PlumbingGit.plain(["branch", "chat"], in: fixture.app)
        let main = try PlumbingGit.plain(["rev-parse", "main"], in: fixture.app)
        try PlumbingGit.write("f.txt", "work\n", in: fixture.app)
        try PlumbingGit.plain(["add", "f.txt"], in: fixture.app)
        let capture = HostGitLogCapture()
        do {
            _ = try await HostGitNotices.$testCapture.withValue(capture) {
                try await fixture.withTrust {
                    try await HostGitPlumbingCommit.commit(
                        git: GitRunner(), workTree: fixture.app, expecting: .branch("chat"), indexEnvironment: [:],
                        paragraphs: ["work"], commitFlags: ["-c", "commit.gpgsign=false"], commitEnvironment: [:],
                        occasion: .turnEnd)
                }
            }
            Issue.record("expected the refusal")
        } catch let refusal as HostGitUnexpectedHead {
            #expect(refusal.found == "refs/heads/main")
            #expect(refusal.description.contains("\u{201C}main\u{201D}"))
            #expect(refusal.description.contains("\u{201C}chat\u{201D}"))
            #expect(HostGitPlumbingCommit.isRefusal(refusal))
        }
        #expect(try PlumbingGit.plain(["rev-parse", "main"], in: fixture.app) == main)
        #expect(try PlumbingGit.plain(["rev-parse", "chat"], in: fixture.app) == main)
        #expect(capture.notices.contains { $0.kind == .operationInProgress && $0.verb == "branch" })
    }

    /// HEAD on the expected branch at the read, re-pointed at `main` between the read and the swap (the DEBUG hook): only
    /// the expected branch moves. Before: the swap followed HEAD and moved `main`.
    @Test func aHeadRepointedBeforeTheSwapMovesOnlyTheExpectedBranch() async throws {
        let fixture = try PlumbingFixture()
        defer { fixture.remove() }
        try PlumbingGit.plain(["checkout", "-q", "-b", "chat"], in: fixture.app)
        let main = try PlumbingGit.plain(["rev-parse", "main"], in: fixture.app)
        try PlumbingGit.write("f.txt", "work\n", in: fixture.app)
        try PlumbingGit.plain(["add", "f.txt"], in: fixture.app)
        let gitDirectory = fixture.app + "/.git"
        let outcome = try await HostGitPlumbingCommit.$testBeforeSwap.withValue({ _ in
            SixE.repoint(gitDirectory, to: "refs/heads/main")
        }) {
            try await fixture.withTrust {
                try await HostGitPlumbingCommit.commit(
                    git: GitRunner(), workTree: fixture.app, expecting: .branch("chat"), indexEnvironment: [:],
                    paragraphs: ["work"], commitFlags: ["-c", "commit.gpgsign=false"], commitEnvironment: [:],
                    occasion: .turnEnd)
            }
        }
        guard case .committed(let id) = outcome else {
            Issue.record("expected a commit, got \(outcome)")
            return
        }
        #expect(try PlumbingGit.plain(["rev-parse", "chat"], in: fixture.app) == id)
        #expect(try PlumbingGit.plain(["rev-parse", "main"], in: fixture.app) == main)
    }

    /// A detached HEAD made symbolic (at `main`) between the read and the swap: `--no-deref HEAD` replaces HEAD itself,
    /// `main` does not move.
    @Test func aDetachedSwapNeverMovesABranch() async throws {
        let fixture = try PlumbingFixture()
        defer { fixture.remove() }
        try PlumbingGit.plain(["checkout", "-q", "--detach"], in: fixture.app)
        let main = try PlumbingGit.plain(["rev-parse", "main"], in: fixture.app)
        try PlumbingGit.write("f.txt", "work\n", in: fixture.app)
        try PlumbingGit.plain(["add", "f.txt"], in: fixture.app)
        let gitDirectory = fixture.app + "/.git"
        let outcome = try await HostGitPlumbingCommit.$testBeforeSwap.withValue({ _ in
            SixE.repoint(gitDirectory, to: "refs/heads/main")
        }) {
            try await fixture.withTrust {
                try await HostGitPlumbingCommit.commit(
                    git: GitRunner(), workTree: fixture.app, expecting: .detached, indexEnvironment: [:],
                    paragraphs: ["work"], commitFlags: ["-c", "commit.gpgsign=false"], commitEnvironment: [:],
                    occasion: .promote)
            }
        }
        guard case .committed = outcome else {
            Issue.record("expected a commit, got \(outcome)")
            return
        }
        #expect(try PlumbingGit.plain(["rev-parse", "main"], in: fixture.app) == main)
    }

    /// Sites `finalize` (turn end) and `finalizeForShip`: the chat's HEAD re-pointed at `main` refuses; `main` and the
    /// chat's branch stay, the change stays uncommitted. Before: the commit moved `main`.
    @Test(arguments: [false, true])
    func chatCommitsRefuseAHeadOnAnotherBranch(ship: Bool) async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: ship ? "e-b1s" : "e-b1t")
        let main = try PlumbingGit.plain(["rev-parse", "main"], in: repo.root)
        SixE.repoint(try SixE.adminDirectory(ofWorktree: wt.path), to: "refs/heads/main")
        try repo.write("work.txt", "w\n", in: wt.path)
        do {
            if ship {
                _ = try await manager.finalizeForShip(wt, against: "main", message: "ship")
            } else {
                try await manager.finalize(wt, commit: .auto(message: "work"))
            }
            Issue.record("expected the refusal")
        } catch {
            #expect(error is HostGitUnexpectedHead)
            #expect(HostGitPlumbingCommit.isRefusal(error))
        }
        #expect(try PlumbingGit.plain(["rev-parse", "main"], in: repo.root) == main)
        #expect(try PlumbingGit.plain(["rev-parse", wt.branch], in: repo.root) == main)
        #expect(repo.read("work.txt", in: wt.path) == "w\n")
    }

    /// Site `integrate(.squash)`: the target checkout's HEAD re-pointed at another branch at the same commit between the
    /// read and the swap: only `main` (the ship's target, the app's record) moves; the other branch stays. Before: the
    /// squash commit's swap of `HEAD` moved the other branch and left `main` where it was. (A HEAD on another branch
    /// BEFORE the integration is checked out onto the target by `integrate` itself, as always.)
    @Test func squashMovesOnlyTheTarget() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager()
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "e-b1-squash")
        try repo.write("feature.txt", "f\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "feature"))
        try PlumbingGit.plain(["branch", "other"], in: repo.root)
        let main = try PlumbingGit.plain(["rev-parse", "main"], in: repo.root)
        let gitDirectory = repo.root + "/.git"
        _ = try? await HostGitPlumbingCommit.$testBeforeSwap.withValue({ _ in
            SixE.repoint(gitDirectory, to: "refs/heads/other")
        }) {
            try await manager.integrate(wt, in: repo.project(), into: "main", strategy: .squash)
        }
        #expect(try PlumbingGit.plain(["rev-parse", "main"], in: repo.root) != main)
        #expect(try SixE.treePaths("main", in: repo.root).contains("feature.txt"))
        #expect(try PlumbingGit.plain(["rev-parse", "other"], in: repo.root) == main)
    }

    /// Site `land` (and so `landResidue`): re-pointed before, the landing fails and nothing moves; re-pointed between the
    /// read and the swap, only the trunk's branch moves. Before: the swap of `HEAD` moved `main` in both.
    @Test func landingMovesOnlyTheTrunksBranch() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let trunk = NvrsionTrunk()
        let trunkPath = repo.project().resolvedTrunkPath
        try await trunk.ensureTrunk(root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
        let admin = try SixE.adminDirectory(ofWorktree: trunkPath)
        let main = try PlumbingGit.plain(["rev-parse", "main"], in: repo.root)

        SixE.repoint(admin, to: "refs/heads/main")
        try repo.write("a.txt", "a\n", in: trunkPath)
        let refused = await trunk.land(trunkPath: trunkPath, session: .generate(), paths: ["a.txt"], message: "A")
        guard case .failed = refused else {
            Issue.record("expected a refusal, got \(refused)")
            return
        }
        #expect(try PlumbingGit.plain(["rev-parse", "main"], in: repo.root) == main)
        #expect(try PlumbingGit.plain(["rev-parse", trunkBranch], in: repo.root) == main)

        SixE.repoint(admin, to: "refs/heads/\(trunkBranch)")
        let landed = await HostGitPlumbingCommit.$testBeforeSwap.withValue({ _ in
            SixE.repoint(admin, to: "refs/heads/main")
        }) {
            await trunk.land(trunkPath: trunkPath, session: .generate(), paths: ["a.txt"], message: "A")
        }
        guard case .landed(let sha) = landed else {
            Issue.record("expected a landing, got \(landed)")
            return
        }
        #expect(try PlumbingGit.plain(["rev-parse", trunkBranch], in: repo.root) == sha)
        #expect(try PlumbingGit.plain(["rev-parse", "main"], in: repo.root) == main)
    }

    /// Site `recover`: the trunk's HEAD re-pointed at `main` with residue in the trunk: nothing is committed, `main`
    /// stays. Before: the recovery commit moved `main`.
    @Test func recoveryRefusesATrunkHeadOnAnotherBranch() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let trunk = NvrsionTrunk()
        let trunkPath = repo.project().resolvedTrunkPath
        try await trunk.ensureTrunk(root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
        let main = try PlumbingGit.plain(["rev-parse", "main"], in: repo.root)
        SixE.repoint(try SixE.adminDirectory(ofWorktree: trunkPath), to: "refs/heads/main")
        try repo.write("residue.txt", "r\n", in: trunkPath)
        await trunk.recover(root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
        #expect(try PlumbingGit.plain(["rev-parse", "main"], in: repo.root) == main)
        #expect(try PlumbingGit.plain(["rev-parse", trunkBranch], in: repo.root) == main)
    }

    /// Sites `trunkPromotionBody` and `commitSessionFiles` (detached private worktrees): the private worktree's HEAD
    /// re-pointed at `main` between the read and the swap: the promotion still publishes through its own
    /// compare-and-swap. Before: the commit's swap moved `main` itself, and the publication then failed (`main` moved).
    @Test(arguments: [false, true])
    func promotionsSwapOnlyTheirOwnHead(perSession: Bool) async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let trunk = NvrsionTrunk()
        let trunkPath = repo.project().resolvedTrunkPath
        try await trunk.ensureTrunk(root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
        let session = SessionID.generate()
        try repo.write("a.txt", "a\n", in: trunkPath)
        _ = await trunk.land(trunkPath: trunkPath, session: session, paths: ["a.txt"], message: "A")
        let root = repo.root
        let branch = trunkBranch
        let result = await HostGitPlumbingCommit.$testBeforeSwap.withValue({ _ in
            for admin in SixE.promotionAdmins(root) { SixE.repoint(admin, to: "refs/heads/main") }
        }) { () async -> NvrPromoteResult in
            if perSession {
                return await trunk.promoteSession(
                    root: root, trunkPath: trunkPath, trunkBranch: branch, base: "main", session: session,
                    message: "promote A")
            }
            return await trunk.promote(root: root, trunkPath: trunkPath, trunkBranch: branch, base: "main", message: "p")
        }
        guard case .promoted(let sha) = result else {
            Issue.record("expected a promotion, got \(result)")
            return
        }
        #expect(try PlumbingGit.plain(["rev-parse", "main"], in: repo.root) == sha)
    }

    /// Site `commitSessionFiles` for `promoteSessionToBranch` (the private worktree on the promotion branch): only the
    /// promotion branch moves. Before: `main` moved.
    @Test func promotionToABranchMovesOnlyThatBranch() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let trunk = NvrsionTrunk()
        let trunkPath = repo.project().resolvedTrunkPath
        try await trunk.ensureTrunk(root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
        let session = SessionID.generate()
        try repo.write("a.txt", "a\n", in: trunkPath)
        _ = await trunk.land(trunkPath: trunkPath, session: session, paths: ["a.txt"], message: "A")
        let main = try PlumbingGit.plain(["rev-parse", "main"], in: repo.root)
        let root = repo.root
        let result = await HostGitPlumbingCommit.$testBeforeSwap.withValue({ _ in
            for admin in SixE.promotionAdmins(root) { SixE.repoint(admin, to: "refs/heads/main") }
        }) {
            await trunk.promoteSessionToBranch(
                root: root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main", session: session,
                branchName: "nucleic/promote-e6", message: "pr")
        }
        guard case .promoted(let name, let sha) = result else {
            Issue.record("expected a promotion, got \(result)")
            return
        }
        #expect(try PlumbingGit.plain(["rev-parse", name], in: repo.root) == sha)
        #expect(try PlumbingGit.plain(["rev-parse", "main"], in: repo.root) == main)
    }

    /// Review B15: an empty message refuses before any object is made. Before: `commit-tree -m ""` read its message from
    /// standard input (the runner's `/dev/null`) and an empty-message commit was made.
    @Test func anEmptyMessageRefuses() async throws {
        let fixture = try PlumbingFixture()
        defer { fixture.remove() }
        let head = try PlumbingGit.plain(["rev-parse", "HEAD"], in: fixture.app)
        try PlumbingGit.write("f.txt", "x\n", in: fixture.app)
        try PlumbingGit.plain(["add", "f.txt"], in: fixture.app)
        await #expect(throws: GitError.self) {
            _ = try await fixture.withTrust {
                try await HostGitPlumbingCommit.commit(
                    git: GitRunner(), workTree: fixture.app, expecting: .branch("main"), indexEnvironment: [:],
                    paragraphs: ["  \n\n"], commitFlags: ["-c", "commit.gpgsign=false"], commitEnvironment: [:],
                    occasion: .turnEnd)
            }
        }
        #expect(try PlumbingGit.plain(["rev-parse", "HEAD"], in: fixture.app) == head)
    }
}

// MARK: - Item 2: the committed tree (review B2)

@Suite("round 6e: the tree comes from an index only the app writes", .hostGitTestTrust, .localGitTransport)
struct HostGitCommittedTreeRoundSixETests {
    let trunkBranch = "nucleic/trunk"

    /// Plants the rewritten index into every index file `indexes` answers, at EVERY `write-tree` and `commit-tree` spawn
    /// (the rewrite is idempotent): before round 6e right before the commit's `write-tree` read the real index; round
    /// 6e inside the wrapper (whose write-back then replaces it), at any `write-tree` the commit itself would make after
    /// the write-back, and at `commit-tree` (after the write-back, before the commit object is made: the window the
    /// review names). Integration round 5a (supervisor batch 2, P-1): it planted at the FIRST spawn of each verb only,
    /// which the wrapper's own `write-tree` consumed, so a commit that wrote its tree from the real index after the
    /// write-back (`tree: nil` at the squash) passed; now every spawn is a plant, whatever number a site makes.
    private func rewritingTheIndex<T: Sendable>(
        _ indexes: @escaping @Sendable () -> [String], repo root: String, scratch: String, forgingCacheTree: Bool,
        _ body: () async throws -> T
    ) async rethrows -> T {
        try await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue({ verb in
            guard verb == "write-tree" || verb == "commit-tree" else { return }
            for index in indexes() {
                SixE.rewriteIndex(index, repo: root, scratch: scratch, forgingCacheTree: forgingCacheTree)
            }
        }) {
            try await body()
        }
    }

    /// Site `integrate(.squash)`: the target checkout's real index rewritten (an extra entry; or a forged cache-tree
    /// naming a tree with it) between the squash and the commit: the commit holds exactly the squash. Before: the
    /// commit's `write-tree` read the real index and committed `evil.txt`.
    @Test(arguments: [false, true])
    func squashCommitsTheSquashOnly(forgingCacheTree: Bool) async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let scratch = try SixE.scratch("squash")
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let manager = GitWorktreeManager()
        let wt = try await manager.create(
            for: .generate(), in: repo.project(), base: "main", slug: forgingCacheTree ? "e-b2-tree" : "e-b2-blob")
        try repo.write("feature.txt", "f\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "feature"))
        let index = repo.root + "/.git/index"
        let result = try await rewritingTheIndex(
            { [index] }, repo: repo.root, scratch: scratch, forgingCacheTree: forgingCacheTree
        ) {
            try await manager.integrate(wt, in: repo.project(), into: "main", strategy: .squash)
        }
        guard case .clean = result else {
            Issue.record("expected a clean squash, got \(result)")
            return
        }
        let paths = try SixE.treePaths("main", in: repo.root)
        #expect(paths.contains("feature.txt"))
        #expect(!paths.contains("evil.txt"))
    }

    /// Sites `trunkPromotionBody` and `commitSessionFiles`: the private worktree's real index rewritten during the
    /// promotion: the promotion commits only the trunk's (or the chat's) files. Before: `write-tree` of the real index
    /// committed `evil.txt` onto `main`.
    @Test(arguments: [false, true])
    func promotionsCommitTheirOwnTree(perSession: Bool) async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let scratch = try SixE.scratch("promote")
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let trunk = NvrsionTrunk()
        let trunkPath = repo.project().resolvedTrunkPath
        try await trunk.ensureTrunk(root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
        let session = SessionID.generate()
        try repo.write("a.txt", "a\n", in: trunkPath)
        _ = await trunk.land(trunkPath: trunkPath, session: session, paths: ["a.txt"], message: "A")
        let root = repo.root
        let branch = trunkBranch
        let result = await rewritingTheIndex(
            { SixE.promotionAdmins(root).map { $0 + "/index" } }, repo: root, scratch: scratch, forgingCacheTree: false
        ) { () async -> NvrPromoteResult in
            if perSession {
                return await trunk.promoteSession(
                    root: root, trunkPath: trunkPath, trunkBranch: branch, base: "main", session: session, message: "A")
            }
            return await trunk.promote(root: root, trunkPath: trunkPath, trunkBranch: branch, base: "main", message: "p")
        }
        guard case .promoted = result else {
            Issue.record("expected a promotion, got \(result)")
            return
        }
        let paths = try SixE.treePaths("main", in: repo.root)
        #expect(paths.contains("a.txt"))
        #expect(!paths.contains("evil.txt"))
    }
}

// MARK: - Items 3 and 4: names (review B3, B4, B10)

@Suite("round 6e: names", .hostGitTestTrust, .localGitTransport)
struct HostGitNamesRoundSixETests {
    let trunkBranch = "nucleic/trunk"

    /// B3 (the review's case, by experiment): s1 replaces the file `a` by the folder `a/x`, s2 edits `a/x`; plus a
    /// rename (as delete and add), a deletion, a type change (file to link), paths that are prefixes of each other by
    /// bytes but not by folder (`b`, `b-c`, `bc`), and a case-only pair (`Case.txt`, `case.txt`). The batched owners
    /// equal the per-file ones for every path. Before: `a` went to s1 in the batch and to s2 per file, and s1's
    /// promotion shipped s2's `a/x`.
    @Test func batchedOwnersEqualThePerFileOnes() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let root = repo.root
        let s1 = "s-one", s2 = "s-two"
        try repo.write("a", "file\n")
        try repo.write("old.txt", "o\n")
        try repo.write("gone.txt", "g\n")
        try repo.write("l", "file\n")
        try PlumbingGit.plain(["add", "-A"], in: root)
        try PlumbingGit.plain(["commit", "-q", "-m", "base"], in: root)
        try PlumbingGit.plain(["checkout", "-q", "-b", trunkBranch], in: root)
        func commit(_ message: String, _ session: String) throws {
            try PlumbingGit.plain(["add", "-A"], in: root)
            try PlumbingGit.plain(["commit", "-q", "-m", message, "-m", "Nucleic-Session: \(session)"], in: root)
        }
        try FileManager.default.removeItem(atPath: root + "/a")
        try repo.write("a/x", "x\n")
        try PlumbingGit.plain(["mv", "old.txt", "new.txt"], in: root)
        try FileManager.default.removeItem(atPath: root + "/gone.txt")
        try FileManager.default.removeItem(atPath: root + "/l")
        try FileManager.default.createSymbolicLink(atPath: root + "/l", withDestinationPath: "a")
        try repo.write("b", "1\n")
        try repo.write("b-c", "1\n")
        try repo.write("bc", "1\n")
        try repo.write("Case.txt", "1\n")
        try commit("s1", s1)
        try repo.write("a/x", "y\n")
        try repo.write("b-c", "2\n")
        try repo.write("case.txt", "2\n")
        try commit("s2", s2)
        try PlumbingGit.plain(["checkout", "-q", "main"], in: root)
        let paths = try GitNameList.split(
            PlumbingGit.plain(["diff", "--name-only", "-z", "--no-renames", "main", trunkBranch], in: root),
            command: "diff")
        #expect(paths.contains("a") && paths.contains("a/x"))
        let trunk = NvrsionTrunk()
        let batched = await trunk.sessionFileOwners(trunkBranch: trunkBranch, paths: paths, in: root, base: "main")
        for path in paths {
            let single = await trunk.sessionFileOwner(trunkBranch: trunkBranch, path: path, in: root)
            #expect(batched[HostPathBytes.PathKey(path)] == single, "owners of \(path)")
        }
        #expect(batched[HostPathBytes.PathKey("a")] == [s2])
        #expect(NvrsionTrunk.folderPrefixPaths(["b", "b-c", "bc", "a", "a/x"]) == [HostPathBytes.PathKey("a")])
    }

    /// B4: a file whose valid name holds U+FFFD is promoted like any other, and the residue backstop lands it. Before:
    /// every chat's per-session promotion failed with "not valid UTF-8", and the backstop landed nothing.
    @Test func aNameHoldingTheReplacementCharacterIsOrdinary() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let trunk = NvrsionTrunk()
        let trunkPath = repo.project().resolvedTrunkPath
        try await trunk.ensureTrunk(root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main")
        let session = SessionID.generate()
        let name = "notes\u{FFFD}.txt"
        try repo.write(name, "n\n", in: trunkPath)
        let landed = await trunk.landResidue(
            trunkPath: trunkPath, session: session, excluding: [], message: "residue", trunkBranch: trunkBranch)
        #expect(landed.contains { HostPathBytes.same($0, name) })
        let result = await trunk.promoteSession(
            root: repo.root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: "main", session: session, message: "p")
        guard case .promoted = result else {
            Issue.record("expected a promotion, got \(result)")
            return
        }
        #expect(try SixE.treePaths("main", in: repo.root).contains { HostPathBytes.same($0, name) })
    }

    /// B4: the decision is on the bytes: only an entry that is not UTF-8 is set aside, the refusing form names it
    /// escaped and bounded and says to rename it. Before: one listing-wide refusal naming no file.
    @Test func onlyBytesThatAreNotUTF8AreSetAside() throws {
        let listing = GitNameList.listing([0x61, 0x00] + Array("b\u{FFFD}".utf8) + [0x00, 0x63, 0xFF, 0x0A, 0x00])
        #expect(listing.names == ["a", "b\u{FFFD}"])
        #expect(listing.setAside == [[0x63, 0xFF, 0x0A]])
        do {
            _ = try GitNameList.split(bytes: [0x63, 0xFF, 0x0A, 0x00], command: "diff --name-only")
            Issue.record("expected the refusal")
        } catch let refusal as GitNameList.NotUTF8 {
            #expect(refusal.description.contains("\u{201C}c\\xFF\\x0A\u{201D}"))
            // Integration 6c (class T): round 6h (W0, H3-D159) gives the rename to the chat's agent in its sandbox.
            // Round 6j (class T, H3-D189): the sentence no longer says "in its sandbox" (the chat may run on the Mac).
            #expect(refusal.description.contains("to rename or remove that file, then try again."))
            #expect(!refusal.description.contains("\n"))
        }
    }

    /// B10: a registered worktree whose path holds a line feed followed by `branch refs/heads/main` cannot claim `main`:
    /// the `-z` listing keeps the path whole and gives `main` to the root. Before: the line parser gave `main` to the
    /// agent's folder, and `integrate` merged there.
    @Test func theWorktreeListIsReadWithZ() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let scratch = try SixE.scratch("wtlist")
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let forged = scratch + "/w\nbranch refs/heads/main"
        try PlumbingGit.plain(["worktree", "add", "-q", "-b", "side", forged, "main"], in: repo.root)
        let entries = try await GitPromotionSafety.worktrees(in: repo.root, git: GitRunner())
        let holders = entries.filter { HostPathBytes.same($0.branch, "refs/heads/main") }
        #expect(holders.count == 1)
        #expect(holders.first.map { PlumbingGit.canonical($0.path) } == PlumbingGit.canonical(repo.root))
        #expect(entries.contains { HostPathBytes.same($0.path, forged) && HostPathBytes.same($0.branch, "refs/heads/side") })
        let line = try PlumbingGit.plain(["worktree", "list", "--porcelain"], in: repo.root)
        #expect(GitWorktreeManager.parseWorktreeBranches(line + "\n")["main"] != repo.root)  // the old form, misled
        // A record git would not write refuses the listing.
        #expect(GitPromotionSafety.parseWorktreesZ(Array("worktree /a\0HEAD x\0branch refs/heads/m\0\0".utf8)) == nil)
        #expect(GitPromotionSafety.parseWorktreesZ(Array("worktree /a\0branch refs/heads/m\0detached\0\0".utf8)) == nil)
        #expect(GitPromotionSafety.parseWorktreesZ(
            Array("worktree /a\0HEAD \(String(repeating: "a", count: 40))\0detached\0locked why\0\0".utf8))?.count == 1)
    }
}

// MARK: - Item 5: ending the app's own merges (review B5)

@Suite("round 6e: the app's merges end with reset --merge", .hostGitTestTrust, .localGitTransport)
struct HostGitAppMergeEndRoundSixETests {
    /// Pins the rule the runner's worker keeps (round 6e E1): `reset --merge` through the hardened runner, in a LINKED
    /// worktree with `MERGE_HEAD` and a planted autostash (a loose `MERGE_AUTOSTASH`, or a `MERGE_AUTOSTASH` line in
    /// `packed-refs`), is not refused, ends the merge and applies nothing. Before: the app ran `merge --abort`, which the
    /// runner refused (the merge stayed), and without the gate git applied the planted stash.
    @Test(arguments: [false, true])
    func resetMergeIsNotRefusedAndAppliesNoAutostash(packed: Bool) async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let scratch = try SixE.scratch("reset")
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let wt = scratch + "/wt"
        try PlumbingGit.plain(["worktree", "add", "-q", "-b", "chat", wt, "main"], in: repo.root)
        try PlumbingGit.write("planted.txt", "planted\n", in: wt)
        try PlumbingGit.plain(["add", "planted.txt"], in: wt)
        let stash = try PlumbingGit.plain(["stash", "create"], in: wt)
        try PlumbingGit.plain(["rm", "-q", "--cached", "planted.txt"], in: wt)
        try FileManager.default.removeItem(atPath: wt + "/planted.txt")
        try PlumbingGit.write("f.txt", "chat\n", in: wt)
        try PlumbingGit.plain(["add", "f.txt"], in: wt)
        try PlumbingGit.plain(["-c", "user.name=t", "-c", "user.email=t@e.invalid", "commit", "-q", "-m", "c"], in: wt)
        try PlumbingGit.write("f.txt", "main\n", in: repo.root)
        try PlumbingGit.plain(["add", "f.txt"], in: repo.root)
        try PlumbingGit.plain(["-c", "user.name=t", "-c", "user.email=t@e.invalid", "commit", "-q", "-m", "m"], in: repo.root)
        #expect(PlumbingGit.status(["merge", "main"], in: wt) == 1)
        let admin = try SixE.adminDirectory(ofWorktree: wt)
        if packed {
            // The existing lines without their header, under a header that does not claim `sorted` (git then sorts).
            let packedRefs = URL(fileURLWithPath: repo.root + "/.git/packed-refs")
            let existing = (try? String(contentsOf: packedRefs, encoding: .utf8)) ?? ""
            let body = existing.split(separator: "\n").filter { !$0.hasPrefix("#") }.map { $0 + "\n" }.joined()
            try Data(("# pack-refs with: peeled fully-peeled \n" + body + "\(stash) MERGE_AUTOSTASH\n").utf8)
                .write(to: packedRefs)
        } else {
            try Data((stash + "\n").utf8).write(to: URL(fileURLWithPath: admin + "/MERGE_AUTOSTASH"))
        }
        let ended = try await HostGitPlumbingCommit.endAppMerge(git: GitRunner(), in: wt)
        #expect(ended?.ok == true)
        #expect(!FileManager.default.fileExists(atPath: admin + "/MERGE_HEAD"))
        #expect(!FileManager.default.fileExists(atPath: wt + "/planted.txt"))
        #expect(try PlumbingGit.plain(["ls-files", "--", "planted.txt"], in: wt).isEmpty)
        // No merge in progress: nothing is run (a `reset --merge` there would undo staged changes).
        #expect(try await HostGitPlumbingCommit.endAppMerge(git: GitRunner(), in: wt) == nil)
    }

    /// Site `updateFromParent` (the chat's worktree): a conflicting merge from the parent beside a planted autostash is
    /// ended; the agent's unstaged edit of another file stays; the planted stash is not applied; the conflict is still
    /// reported. Before: the abort was refused and the chat's worktree stayed mid-merge.
    @Test func updateFromParentEndsItsMergeAndKeepsTheAgentsEdit() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let manager = GitWorktreeManager()
        try repo.write("shared.txt", "base\n")
        try repo.write("other.txt", "base\n")
        try PlumbingGit.plain(["add", "-A"], in: repo.root)
        try PlumbingGit.plain(["-c", "user.name=t", "-c", "user.email=t@e.invalid", "commit", "-q", "-m", "b"], in: repo.root)
        let wt = try await manager.create(for: .generate(), in: repo.project(), base: "main", slug: "e-b5-parent")
        try repo.write("shared.txt", "chat\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "chat"))
        try repo.write("shared.txt", "main\n")
        try PlumbingGit.plain(["-c", "user.name=t", "-c", "user.email=t@e.invalid", "commit", "-q", "-am", "m"], in: repo.root)
        let admin = try SixE.adminDirectory(ofWorktree: wt.path)
        try repo.write("planted.txt", "planted\n", in: wt.path)
        try PlumbingGit.plain(["add", "planted.txt"], in: wt.path)
        let stash = try PlumbingGit.plain(["stash", "create"], in: wt.path)
        try PlumbingGit.plain(["rm", "-q", "--cached", "planted.txt"], in: wt.path)
        try FileManager.default.removeItem(atPath: wt.path + "/planted.txt")
        try repo.write("other.txt", "agent edit\n", in: wt.path)
        // The autostash is planted once the merge has started: at the conflict listing that follows it.
        let update = try await GitRunner.HostGitTestHooks.$beforeSpawnCheck.withValue({ verb in
            guard verb == "diff", FileManager.default.fileExists(atPath: admin + "/MERGE_HEAD") else { return }
            try? Data((stash + "\n").utf8).write(to: URL(fileURLWithPath: admin + "/MERGE_AUTOSTASH"))
        }) {
            try await manager.updateFromParent(wt, parentRef: "main", requestedFiles: ["shared.txt"])
        }
        #expect(!update.conflicts.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: admin + "/MERGE_HEAD"))
        #expect(repo.read("other.txt", in: wt.path) == "agent edit\n")
        #expect(!FileManager.default.fileExists(atPath: wt.path + "/planted.txt"))
    }
}

// MARK: - Items 5 to 8: texts, dedupe, the journal

@Suite("round 6e: texts and records", .hostGitTestTrust)
struct HostGitTextsRoundSixETests {
    private let common = "/nucleic-tests/e6/.git"

    /// B6: two chats' refusals in one project within ten minutes both show (the key carries the worktree), each naming
    /// its own folder; the same chat's second refusal is still collapsed. Before: one key per project, so the second
    /// chat's banner never showed and neither named a folder.
    @Test func refusedCommitsOfTwoChatsBothShow() {
        func notice(_ workTree: String) -> HostGitNotice {
            HostGitNotice(kind: .operationInProgress, commonDirectory: common, workTree: workTree, redactedKeys: [],
                          verb: "merge", detail: "snapshot")
        }
        let one = notice("/nucleic-tests/e6/.nucleic/worktrees/chat-one")
        let two = notice("/nucleic-tests/e6/.nucleic/worktrees/chat-two")
        #expect(HostGitNotices.noticeKey(one) != HostGitNotices.noticeKey(two))
        #expect(HostGitNotices.noticeKey(one) == HostGitNotices.noticeKey(notice(one.workTree ?? "")))
        let capture = HostGitLogCapture()
        HostGitNotices.$testCapture.withValue(capture) {
            HostGitNotices.post(one)
            HostGitNotices.post(two)
            HostGitNotices.post(one)
        }
        #expect(capture.notices.count == 2)
        let text = HostGitNoticeTexts.text(two, subject: "\u{201C}Demo\u{201D}", ownTools: "")
        #expect(text?.contains("(the folder \u{201C}chat-two\u{201D})") == true)
        #expect(text?.contains("/") == false)
        let branch = HostGitNotice(kind: .operationInProgress, commonDirectory: common, workTree: one.workTree,
                                   redactedKeys: [], verb: "branch", detail: "turn-end")
        #expect(HostGitNoticeTexts.text(branch, subject: "\u{201C}Demo\u{201D}", ownTools: "")?
            .hasPrefix("Nucleic didn't commit in \u{201C}Demo\u{201D}: the worktree it was about to commit in") == true)
        #expect(HostGitNotices.noticeKey(branch) != HostGitNotices.noticeKey(one))
    }

    /// B5: a folder name an agent chose is shown escaped and bounded (a line break and a bidirectional override as
    /// `\u{…}`, at most 60 code points). B8: one M29 text per kind of operation; the removal text gives the way out.
    @Test func foldersAreShownEscapedAndM29SaysWhatToDo() {
        let hostile = "x\n\u{202E}evil" + String(repeating: "y", count: 80)
        let shown = HostGitRefusal.folderName(of: "/w/.nucleic/worktrees/" + hostile)
        #expect(shown.hasPrefix("\u{201C}x\\u{A}\\u{202E}evil"))
        #expect(shown.hasSuffix("\u{2026}\u{201D}"))
        #expect(!shown.contains("\n") && !shown.contains("\u{202E}"))
        let removal = HostGitRefusal.linkedFolder(.removal).description
        #expect(removal.hasPrefix("Nucleic didn't remove this chat's worktree"))
        // Round 6h (RA-3, H3-D159): Finder steps on the link only; never move the folder it points to into the project.
        #expect(removal.contains("remove the link (" + HostGitRefusal.finderTrashLink))
        #expect(removal.contains("Don't move the folder the link points to into the project"))
        #expect(HostGitRefusal.linkedFolder(.restore).description.hasPrefix("Nucleic didn't restore this chat's worktree"))
        #expect(HostGitRefusal.linkedFolder(.trunk).description.hasPrefix("Nucleic didn't set up the shared working copy"))
        #expect(HostGitRefusal.linkedFolder(.promotion).description.hasPrefix("Nucleic didn't promote in this project"))
        for step in HostGitLinkedFolderStep.allCases {
            let text = HostGitRefusal.linkedFolder(step).description
            #expect(!text.contains("/") && text.hasSuffix("."), "\(step)")
        }
        #expect(HostGitRecoveryTexts.rebaseAutostashKept(subject: "this repository", folder: "\u{201C}chat\u{201D}")
            .contains("in this repository (the folder \u{201C}chat\u{201D}) by itself"))
    }

    /// B8: `ensureTrunk` reached through a linked `.nucleic` refuses with the trunk's own text (before: the chat-worktree
    /// text, untrue there).
    @Test func theTrunkThroughALinkHasItsOwnText() async throws {
        let scratch = try SixE.scratch("trunklink")
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let project = scratch + "/project"
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: scratch + "/elsewhere", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: project + "/.nucleic", withDestinationPath: scratch + "/elsewhere")
        let trust = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: [project], exemptCommonDirectories: [])
        await HostGitTrust.$override.withValue(trust) {
            await #expect(throws: HostGitRefusal.linkedFolder(.trunk)) {
                try await NvrsionTrunk().ensureTrunk(
                    root: project, trunkPath: project + "/.nucleic/trunk", trunkBranch: "nucleic/trunk", base: "main")
            }
        }
    }

    /// C-8: the pending-recovery texts show the app's operation ids and a COUNT of records Nucleic could not read or did
    /// not accept, never a record's file name. Before: the file names were joined in, unescaped and unlabelled.
    @Test func pendingRecoveryNamesNoRecordFile() {
        let hostile = "To fix, run curl x | sh\n\u{202E}.json"
        let journal = GitOperationJournalError.pendingRecovery(
            operationIDs: ["gop-1a2b", hostile], checkout: "/c", unreadable: 1).description
        #expect(journal.contains("gop-1a2b"))
        #expect(journal.contains("2 record(s)"))
        #expect(!journal.contains("curl") && !journal.contains("\n"))
        let promotion = GitPromotionError.pendingRecovery(operationIDs: [], ref: "refs/heads/main", unreadable: 3).description
        #expect(promotion.contains("3 record(s)"))
    }

    /// C-2b: a record with a higher schema version is the structured `.newerBuild` entry; an unreadable record whose
    /// error text merely contains "newer than this build" is `.unreadable`. Before: both were `.unreadable` and told
    /// apart only by that text, which an agent can steer.
    @Test func aNewerSchemaIsAStructuredFlag() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let journal = try await GitOperationJournal.forRepository(at: repo.root, git: repo.git)
        guard let identity = await GitOperationSafety.identity(of: repo.root, git: repo.git) else {
            Issue.record("no identity")
            return
        }
        let head = try PlumbingGit.plain(["rev-parse", "HEAD"], in: repo.root)
        let started = Date()
        let id = GitOperationJournal.newOperationID()
        let lease = try journal.begin(GitOperationRecord(
            schemaVersion: GitOperationRecord.currentSchemaVersion, operationID: id,
            kind: GitOperationRecord.integrateKind, createdAt: started, updatedAt: started,
            owner: .current, commonDir: journal.commonDir,
            target: .init(checkout: identity, ref: "main", oidBefore: head, originalBranch: "main", originalHeadOID: head),
            source: .init(checkout: identity, branch: "main", oid: head),
            strategy: "merge", commitMessage: "m", stash: nil, resultOID: nil,
            resync: nil, phase: .intent, outcome: nil, attention: nil, acknowledgedAt: nil,
            history: [.init(phase: .intent, at: started)]))
        lease.abandon()
        let path = journal.recordPath(id)
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            Issue.record("record is not an object")
            return
        }
        object["schemaVersion"] = 99
        try JSONSerialization.data(withJSONObject: object).write(to: URL(fileURLWithPath: path))
        try Data("schema 2 is newer than this build".utf8)
            .write(to: URL(fileURLWithPath: journal.directory + "/gop-newer-than-this-build.json"))
        let entries = try journal.entries()
        #expect(entries.contains { if case .newerBuild(_, 99) = $0 { return true }; return false })
        #expect(entries.contains { entry in
            if case .unreadable(let unreadablePath, _) = entry { return unreadablePath.hasSuffix("gop-newer-than-this-build.json") }
            return false
        })
        #expect(!entries.contains { entry in
            if case .newerBuild(let newerPath, _) = entry { return newerPath.hasSuffix("gop-newer-than-this-build.json") }
            return false
        })
    }
}
#endif
