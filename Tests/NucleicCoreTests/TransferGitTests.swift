import Foundation
import Testing
import HydrangeaProtocol

@testable import NucleicCore

/// Mesh P5 — git bundle round-trip + repo-shape/identity probes against real temp repos.
@Suite(.localGitTransport) struct TransferGitTests {

    /// A source worktree with a committed change bundles, and the destination (a clone sharing
    /// the base commit) verifies + fetches + checks it out with byte-identical contents.
    @Test func bundleRoundTripPrerequisiteBased() async throws {
        let source = try await GitTestRepo()
        defer { source.cleanup() }
        let wm = GitWorktreeManager()

        // Destination: an independent clone taken BEFORE the session branch exists — it shares
        // the base commit (main) but not the session's later work (the realistic case).
        let destContainer = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-dest-\(UUID().uuidString)")
        let destRoot = (destContainer as NSString).appendingPathComponent("repo")
        defer { try? FileManager.default.removeItem(atPath: destContainer) }
        try await source.run(["clone", source.root, destRoot], in: NSTemporaryDirectory())
        let destProject = Project(name: "dest", rootPath: destRoot, defaultBranch: "main")

        // Source: a session worktree + branch with a new commit past the shared base.
        let wt = try await wm.create(for: SessionID(rawValue: "s1"), in: source.project(),
                                     base: "main", slug: "feature")
        try source.write("feature.txt", "hello from the source\n", in: wt.path)
        try await source.run(["add", "-A"], in: wt.path)
        try await source.run(["commit", "-m", "add feature"], in: wt.path)
        let tip = try await source.revParse("HEAD", in: wt.path)

        // Destination has the base commit but not the branch tip → prerequisite-based bundle.
        let have = try await wm.presentSHAs([wt.baseSHA, tip], in: destProject)
        #expect(have.contains(wt.baseSHA))
        #expect(!have.contains(tip))  // the branch tip only exists on the source

        let bundle = URL(fileURLWithPath: (destContainer as NSString).appendingPathComponent("x.bundle"))
        try await wm.createTransferBundle(wt, in: source.project(), haveSHAs: have, to: bundle)
        #expect(FileManager.default.fileExists(atPath: bundle.path))

        #expect(try await wm.branchExists("nucleic/feature", in: destProject) == false)
        let destWtPath = (destContainer as NSString).appendingPathComponent("wt-feature")
        let imported = try await wm.createFromTransfer(
            bundle: bundle, branch: "nucleic/feature", baseSHA: wt.baseSHA,
            destPath: destWtPath, in: destProject)

        #expect(imported.branch == "nucleic/feature")
        #expect(imported.baseSHA == wt.baseSHA)
        // The branch tip and file contents match the source exactly.
        #expect(try await source.revParse("HEAD", in: destWtPath) == tip)
        #expect(source.read("feature.txt", in: destWtPath) == "hello from the source\n")
        #expect(try await wm.branchExists("nucleic/feature", in: destProject) == true)
    }

    /// A dirty worktree is auto-committed by `finalize(.auto)` before bundling, so uncommitted
    /// work still travels — the quiesce path.
    @Test func finalizeCapturesUncommittedWorkBeforeBundle() async throws {
        let source = try await GitTestRepo()
        defer { source.cleanup() }
        let wm = GitWorktreeManager()
        let wt = try await wm.create(for: SessionID(rawValue: "s1"), in: source.project(),
                                     base: "main", slug: "wip")
        // Uncommitted (tracked + untracked) work.
        try source.write("dirty.txt", "unsaved\n", in: wt.path)
        try await wm.finalize(wt, commit: .auto(message: "nucleic: transfer snapshot"), onCommit: nil)

        let destContainer = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-dest-\(UUID().uuidString)")
        let destRoot = (destContainer as NSString).appendingPathComponent("repo")
        defer { try? FileManager.default.removeItem(atPath: destContainer) }
        try await source.run(["clone", source.root, destRoot], in: NSTemporaryDirectory())
        let destProject = Project(name: "dest", rootPath: destRoot, defaultBranch: "main")

        let have = try await wm.presentSHAs([wt.baseSHA], in: destProject)
        let bundle = URL(fileURLWithPath: (destContainer as NSString).appendingPathComponent("x.bundle"))
        try await wm.createTransferBundle(wt, in: source.project(), haveSHAs: have, to: bundle)
        let destWt = (destContainer as NSString).appendingPathComponent("wt")
        let imported = try await wm.createFromTransfer(
            bundle: bundle, branch: "nucleic/wip", baseSHA: wt.baseSHA, destPath: destWt, in: destProject)
        #expect(source.read("dirty.txt", in: imported.path) == "unsaved\n")
    }

    // MARK: repo shape + identity probes

}
