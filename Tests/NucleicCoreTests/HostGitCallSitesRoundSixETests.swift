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

    /// A fresh canonical scratch folder.
    static func scratch(_ tag: String) throws -> String {
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("h-6e-\(tag)-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        return PlumbingGit.canonical(raw)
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

}

// MARK: - Item 2: the committed tree (review B2)

// MARK: - Items 3 and 4: names (review B3, B4, B10)

// MARK: - Item 5: ending the app's own merges (review B5)

// MARK: - Items 5 to 8: texts, dedupe, the journal

#endif
