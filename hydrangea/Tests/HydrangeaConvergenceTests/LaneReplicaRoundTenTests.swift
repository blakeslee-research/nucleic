import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

@testable import HydrangeaConvergence

/// A throwaway folder `nucleic-tests-r10-<8 hex>` under the temporary directory.
private func r10Scratch() throws -> URL {
    let hex = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("nucleic-tests-r10-\(hex)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// h3-sdk-fix-10 (R9-1 H3-D234, R9-7 H3-D237, P10-4 H3-D235): the lane replica after a failed undo, `LaneGitSeeder.export`'s
/// bound and the folder `LaneFolder` writes through. Made-up values only; every folder is under the test's own scratch
/// folder (the place a planted link points to included).
@Suite("Host git (SDK): round ten, the lane replica", .serialized)
struct LaneReplicaRoundTenTests {
    // MARK: R9-1: what the disk holds after a failed undo

    // MARK: R9-7: export is bounded by its entries' sizes

    // MARK: P10-4: LaneFolder writes only through its walk

    #if !os(Windows)
    /// A folder `R` holds a link `d` to a folder outside it. `writeFile`, `createSymbolicLink` and `removeItem` at a
    /// path below `d` each throw, and the outside folder is unchanged (no file, no link, no temp file, `x` still
    /// there). `writeFile("e/f", …)` makes `e` and writes `f` with the mode asked for, exactly (0644, then 0755, whatever
    /// the umask), leaving no temp file; a link planted at `R/e/f` is replaced as an object, and the file it pointed at
    /// is unchanged. `kind(at:)` says what stands where, a link as itself, nothing as nil, and refuses a path below a
    /// link. `removeItem` removes a folder with what is in it, and nothing there is not a failure. Fails with
    /// `LaneFolder.writeFile`'s body replaced by `try contents.write(to: root.appendingPathComponent(path))` (the write
    /// goes through `d`: the outside folder gains `f`).
    @Test(.timeLimit(.minutes(2)))
    func aLaneFolderWritesOnlyThroughItsWalk() throws {
        let scratch = try r10Scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let fm = FileManager.default
        let outside = scratch.appendingPathComponent("outside")
        let root = scratch.appendingPathComponent("R")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("kept\n".utf8).write(to: outside.appendingPathComponent("x"))
        try Data("target\n".utf8).write(to: outside.appendingPathComponent("target.txt"))
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("d").path, withDestinationPath: outside.path)
        let before = LaneReplicaContainmentTests.snapshot(outside)
        let folder = LaneFolder(root: root, anchor: nil)

        #expect(throws: (any Error).self) {
            try folder.writeFile("d/f", contents: Data("planted\n".utf8), permissions: 0o644)
        }
        #expect(throws: (any Error).self) { try folder.createSymbolicLink("d/l", target: "elsewhere") }
        #expect(throws: (any Error).self) { try folder.removeItem("d/x") }
        #expect(LaneReplicaContainmentTests.snapshot(outside) == before, "something outside was changed")
        #expect(throws: (any Error).self) { _ = try folder.kind(at: "d/x") }
        #expect(try folder.kind(at: "d") == .symlink)

        try folder.writeFile("e/f", contents: Data("one\n".utf8), permissions: 0o644)
        try folder.writeFile("e/g", contents: Data("two\n".utf8), permissions: 0o755)
        func mode(_ name: String) -> Int {
            ((try? fm.attributesOfItem(atPath: root.appendingPathComponent(name).path))?[.posixPermissions] as? NSNumber)?
                .intValue ?? -1
        }
        #expect(mode("e/f") == 0o644)
        #expect(mode("e/g") == 0o755)
        #expect(fm.contents(atPath: root.appendingPathComponent("e/f").path) == Data("one\n".utf8))
        #expect(try fm.contentsOfDirectory(atPath: root.appendingPathComponent("e").path).sorted() == ["f", "g"])
        #expect(try folder.kind(at: "e") == .directory)
        #expect(try folder.kind(at: "e/f") == .regular)
        #expect(try folder.kind(at: "e/missing") == nil)
        #expect(try folder.kind(at: "nothing/below") == nil)

        // A link planted where the file goes is replaced as an object; its target is not written.
        try fm.removeItem(atPath: root.appendingPathComponent("e/f").path)
        try fm.createSymbolicLink(
            atPath: root.appendingPathComponent("e/f").path,
            withDestinationPath: outside.appendingPathComponent("target.txt").path)
        try folder.writeFile("e/f", contents: Data("three\n".utf8), permissions: 0o644)
        let attributes = try fm.attributesOfItem(atPath: root.appendingPathComponent("e/f").path)
        #expect(attributes[.type] as? FileAttributeType == .typeRegular, "the link was written through")
        #expect(fm.contents(atPath: root.appendingPathComponent("e/f").path) == Data("three\n".utf8))
        #expect(fm.contents(atPath: outside.appendingPathComponent("target.txt").path) == Data("target\n".utf8))

        // A link is made as an object too, over a file, and removed as itself.
        try folder.createSymbolicLink("e/g", target: "f")
        #expect(try folder.kind(at: "e/g") == .symlink)
        #expect(try fm.destinationOfSymbolicLink(atPath: root.appendingPathComponent("e/g").path) == "f")
        try folder.removeItem("e/g")
        #expect(try folder.kind(at: "e/g") == nil)
        try folder.removeItem("e")
        #expect(try folder.kind(at: "e") == nil)
        try folder.removeItem("e")
        #expect(LaneReplicaContainmentTests.snapshot(outside) == before)
    }
    #endif
}

/// h3-sdk-fix-10 (INT7-GUARD, owner's answer Q-D): the follower's marker size guard. Real git, through the production
/// runner, in throwaway repositories (`GitTestRepo`); the planted markers are 128 KiB at most.
@Suite("Host git (SDK): round ten, the follower's marker guard", .serialized, .localGitTransport)
struct ProjectConvergenceFollowerRoundTenTests {
    private let writer = "origin-device"

    /// A marker commit with HEAD's tree and a message of `messageBytes` bytes (`a`), planted at `ref`.
    private func r10Marker(_ repo: GitTestRepo, messageBytes: Int, ref: String) async throws -> String {
        let head = try await repo.revParse("HEAD")
        let tree = try await repo.revParse("HEAD^{tree}")
        let file = (repo.container as NSString).appendingPathComponent("r10-message-\(messageBytes)")
        try Data(repeating: 0x61, count: messageBytes).write(to: URL(fileURLWithPath: file))
        let commit = try await repo.git.checked(["commit-tree", tree, "-p", head, "-F", file], in: repo.root)
        try await repo.git.checked(["update-ref", "--no-deref", ref, commit], in: repo.root)
        return commit
    }

    /// A marker commit with a 128 KiB message is refused with `.repositoryStateTooLarge` before git inflates it (the
    /// guard reads the object's size from its header); the marker is not moved. An honest marker follows as before.
    /// Fails with the body of `ProjectConvergenceFollower.refuseHugeMarker` replaced by `return` (the call then fails
    /// later, with `.readOutputTooLarge` from `laneFloor`).
    @Test(.timeLimit(.minutes(2)))
    func aHugeMarkerIsRefusedBeforeItIsInflated() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let follower = ProjectConvergenceFollower()
        let head = try await repo.revParse("HEAD")
        let tree = try await repo.revParse("HEAD^{tree}")
        let markerRef = ProjectConvergenceFollower.appliedRefPrefix + writer

        let huge = try await r10Marker(repo, messageBytes: 128 << 10, ref: markerRef)
        await #expect(throws: HostGitSDKRefusal.repositoryStateTooLarge) {
            try await follower.recordLaneApplied(writer: writer, repoPath: repo.root, floor: nil)
        }
        #expect(try await repo.revParse(markerRef) == huge, "the refused call moved the marker")

        let honest = try await repo.git.checked(
            ["commit-tree", tree, "-p", head, "-m", "Nucleic convergence marker\n\nlane-floor=1.5"], in: repo.root)
        try await repo.git.checked(["update-ref", "--no-deref", markerRef, honest], in: repo.root)
        let moved = try await follower.recordLaneApplied(
            writer: writer, repoPath: repo.root, floor: .init(generation: 1, seq: 5))
        #expect(moved == false)
        #expect(try await repo.revParse(markerRef) == honest)
    }

    /// Row r10-fd-1 (RR4-1): the guard fails CLOSED when its own `for-each-ref` cannot answer. The marker names a commit
    /// with a 128 KiB message; `.git/packed-refs` (header line as git writes it, sorted) also lists `<oid> <marker>/x`
    /// where `.git/objects/aa/<38 hex>` is a file of garbage bytes. The ASSUMPTION about git is that it lists the ref
    /// below the marker's name and then dies on the object, so the test first runs the guard's own call through the
    /// runner and branches on what git really does:
    /// - the call exits non-zero (the plant works): `recordLaneApplied` must throw `.repositoryStateTooLarge` from the
    ///   guard's non-zero-exit refusal, never go on to read the marker (`laneFloor` would throw `.readOutputTooLarge`);
    /// - the call exits zero ("plant not effective on this git": git tolerates the plant): only the follow's refusal to
    ///   inflate the huge commit is asserted (the guard's size rule answers with the same error).
    /// In both branches the marker is not moved. Fails (in the first branch) with the guard's `guard result.ok else {
    /// throw HostGitSDKRefusal.repositoryStateTooLarge }` in `refuseHugeMarker` made `... else { return }`: the follow
    /// then reads the marker and throws `.readOutputTooLarge`, the wrong error. The second branch does not bite on that
    /// revert.
    @Test(.timeLimit(.minutes(2)))
    func aMarkerGuardGitCannotAnswerRefuses() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let follower = ProjectConvergenceFollower()
        let markerRef = ProjectConvergenceFollower.appliedRefPrefix + writer
        let head = try await repo.revParse("HEAD")
        let huge = try await r10Marker(repo, messageBytes: 128 << 10, ref: markerRef)

        let planted = "aa" + String(repeating: "b", count: 38)
        let dotGit = (repo.root as NSString).appendingPathComponent(".git")
        let objectFolder = (dotGit as NSString).appendingPathComponent("objects/aa")
        try FileManager.default.createDirectory(atPath: objectFolder, withIntermediateDirectories: true)
        try Data("these bytes are not a git object".utf8).write(
            to: URL(fileURLWithPath: (objectFolder as NSString).appendingPathComponent(String(planted.dropFirst(2)))))
        let packed = "# pack-refs with: peeled fully-peeled sorted \n"
            + "\(head) refs/heads/main\n\(huge) \(markerRef)\n\(planted) \(markerRef)/x\n"
        try Data(packed.utf8).write(to: URL(fileURLWithPath: (dotGit as NSString).appendingPathComponent("packed-refs")))

        let probe = try await repo.run(
            ["for-each-ref", "--format=%(refname) %(objecttype) %(objectsize)", markerRef])
        if probe.ok {
            // Plant not effective on this git: the follow must still not inflate the huge commit.
            await #expect(throws: HostGitSDKRefusal.repositoryStateTooLarge) {
                try await follower.recordLaneApplied(writer: writer, repoPath: repo.root, floor: nil)
            }
        } else {
            await #expect(throws: HostGitSDKRefusal.repositoryStateTooLarge) {
                try await follower.recordLaneApplied(writer: writer, repoPath: repo.root, floor: nil)
            }
        }
        #expect(try await repo.revParse(markerRef) == huge, "the refused call moved the marker")
    }
}
