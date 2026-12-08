import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

// h3-sdk-fix-10, writer WC (the parked-edit Discard by descriptor, P10-4, H3-D235): `discardParkedEdit` puts the lane's
// version of a path back in the checkout (or removes a path the lane does not have) only through the replica's
// descriptor gate (`LaneFolder`), never by path. A link that stands on one of the path's folders is never followed:
// the answer is `.laneVersionUnavailable` with nothing changed (the edit stays parked), or, for a path the lane does not
// have, the removal is skipped. Every test builds its own mesh (the harness of the parked-edit tests, copied, not
// edited); the "outside" folder a planted link points to lies inside the mesh's own scratch folder (`container`), which
// the test removes in `defer`; made-up values only.

#if !os(Windows)
@Suite("Host git (SDK): round ten, the parked-edit discard", .serialized)
struct DiscardRoundTenTests {
    private typealias Mesh = LaneTestMesh
    private typealias Authority = HydrangeaNodeLanesL1Tests.FakeAuthority

    // MARK: Harness

    /// A mesh whose owner's root lane is gated by `authority`, with a follower copy (the harness of the parked-edit
    /// tests in `HydrangeaNodeLanesL1Tests`). `prepare` runs on the worktree after the mesh made and committed it and
    /// before the lane is seeded, so what it adds (and commits) is the lane's version.
    private static func r10Mesh(
        authority: Authority, files: [String: Data],
        prepare: (String) async throws -> Void = { _ in }
    ) async throws -> Mesh {
        let clock = HydrangeaDrillVirtualClock(start: Date(timeIntervalSince1970: 1_800_000_000))
        let locks = ImplicitPathLocks(
            port: authority, now: { clock.nodeClock.now() },
            park: { await authority.park($0) }, unpark: { await authority.unpark($0) })
        let mesh = try await Mesh.make(
            files: files, committed: true, ownerImplicitLocks: { _ in locks }, clock: clock)
        try await prepare(mesh.worktree)
        let namespace = Mesh.projectUUID
        mesh.ownerDelegate.setProjects([HydrangeaConvergenceProject(
            projectID: "origin", name: "P", projectUUID: namespace, rootPath: mesh.worktree)])
        let copy = (mesh.container as NSString).appendingPathComponent("copy")
        try FileManager.default.createDirectory(atPath: copy, withIntermediateDirectories: true)
        mesh.standbyDelegate.setCandidates([])
        mesh.standbyDelegate.setProjects([HydrangeaConvergenceProject(
            projectID: "copy", name: "P", projectUUID: UUID(), rootPath: copy,
            sourceNamespaces: [namespace], rootSourceDeviceID: Mesh.ownerID)])
        mesh.standbyDelegate.setFollowsRootLanes(true)
        await mesh.advance(0)
        return mesh
    }

    /// A folder inside the mesh's scratch folder, holding `files` (name → text), made private (0700) so that nothing
    /// outside the test could be reached through it; each file is 0600.
    private static func r10Outside(_ mesh: Mesh, files: [String: String]) throws -> String {
        let folder = (mesh.container as NSString).appendingPathComponent("outside")
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        for (name, text) in files {
            let path = (folder as NSString).appendingPathComponent(name)
            try Data(text.utf8).write(to: URL(fileURLWithPath: path))
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        }
        return folder
    }

    /// What the agent (or the user) does while an edit is parked: the folder or file at `path` below the worktree is
    /// replaced by a link to `target`.
    private static func r10Replace(_ mesh: Mesh, _ path: String, withLinkTo target: String) throws {
        let full = (mesh.worktree as NSString).appendingPathComponent(path)
        try FileManager.default.removeItem(atPath: full)
        try FileManager.default.createSymbolicLink(atPath: full, withDestinationPath: target)
    }

    private static func r10Names(_ folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted()
    }

    private static func r10Mode(_ path: String) -> Int? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
            let mode = attributes[.posixPermissions] as? NSNumber
        else { return nil }
        return mode.intValue & 0o777
    }

    private static func r10Parked(_ mesh: Mesh) async -> Set<String> {
        Set((await mesh.owner.parkedEditStates()[Mesh.projectUUID] ?? []).map(\.path))
    }

    // MARK: A link on a folder of the path

    /// Protects the file branch of `discardParkedEdit` (H3-D235, Q-A11): the lane has `d/f`, the user's edit of it is
    /// parked, and the folder `d` is then replaced by a link to a folder outside the checkout that holds a file `f` of
    /// its own (mode 0600). The discard answers `.laneVersionUnavailable` and changes nothing: the outside `f` is still
    /// the made-up original with its mode and no other entry appeared there, `d` is still the link, and the edit is
    /// still parked with its aside copy. Fails with `try folder.writeFile(path, contents: bytes, permissions: …)`
    /// (the file branch, `HydrangeaNodeLanes.swift`) replaced by `try bytes.write(to: URL(fileURLWithPath: root + "/"
    /// + path), options: .atomic)` (row r10-wc-1): the write goes through the link and the outside `f` holds the lane's
    /// version.
    @Test(.timeLimit(.minutes(2)))
    func aDiscardNeverWritesThroughALinkedFolder() async throws {
        let authority = Authority()
        let mesh = try await Self.r10Mesh(
            authority: authority, files: ["d/f": Data("lane\n".utf8), "README.md": Data("# lane\n".utf8)])
        defer { mesh.cleanup() }
        await authority.block(["d/f"])
        try mesh.write("d/f", "my edit\n")
        await mesh.advance(2)
        #expect(await Self.r10Parked(mesh) == ["d/f"])

        let outside = try Self.r10Outside(mesh, files: ["f": "victim\n"])
        try Self.r10Replace(mesh, "d", withLinkTo: outside)

        #expect(await mesh.owner.discardParkedEdit(Mesh.projectUUID, path: "d/f") == .laneVersionUnavailable)

        let victim = (outside as NSString).appendingPathComponent("f")
        #expect(FileManager.default.contents(atPath: victim) == Data("victim\n".utf8))
        #expect(Self.r10Mode(victim) == 0o600)
        #expect(Self.r10Names(outside) == ["f"], "nothing was made beside the outside file")
        let link = (mesh.worktree as NSString).appendingPathComponent("d")
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link)) == outside)
        #expect(await Self.r10Parked(mesh) == ["d/f"], "the edit stays parked")
        #expect(await authority.parkedPaths == ["d/f"], "its aside copy stays")
    }

    // MARK: A link AT the path, and the honest cases

    /// Pins the honest discard through the gate (nothing is linked): an executable file the user edited is the lane's
    /// bytes again with its mode 0755; a link the user re-pointed is the lane's link again; a folder that is not there
    /// any more is made with the file; no temp the gate used (`LaneReplica.temporaryPrefix`) is left behind; nothing is
    /// parked afterwards and the next captures stream nothing. Fails with `entry.executable ? 0o755 : 0o644` in the
    /// file branch's `writeFile` call replaced by `0o644` (the mode row: `run.sh` is 0644), or with the file branch's
    /// `writeFile` replaced by `return .laneVersionUnavailable`.
    @Test(.timeLimit(.minutes(2)))
    func anHonestDiscardPutsTheLaneVersionBack() async throws {
        let authority = Authority()
        let mesh = try await Self.r10Mesh(
            authority: authority,
            files: ["run.sh": Data("echo lane\n".utf8), "sub/deep/g.txt": Data("lane g\n".utf8)],
            prepare: { worktree in
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o755],
                    ofItemAtPath: (worktree as NSString).appendingPathComponent("run.sh"))
                try FileManager.default.createSymbolicLink(
                    atPath: (worktree as NSString).appendingPathComponent("ln"), withDestinationPath: "target-a")
                try await Self.r10Commit(worktree)
            })
        defer { mesh.cleanup() }
        await authority.block(["run.sh", "ln", "sub/deep/g.txt"])
        try mesh.write("run.sh", "echo mine\n")
        try Self.r10Replace(mesh, "ln", withLinkTo: "target-b")
        try mesh.write("sub/deep/g.txt", "mine g\n")
        await mesh.advance(2)
        #expect(await Self.r10Parked(mesh) == ["run.sh", "ln", "sub/deep/g.txt"])
        // The user then removes the folder the third edit sits in.
        try mesh.remove("sub")

        let namespace = Mesh.projectUUID
        #expect(await mesh.owner.discardParkedEdit(namespace, path: "run.sh") == .discarded)
        #expect(await mesh.owner.discardParkedEdit(namespace, path: "ln") == .discarded)
        #expect(await mesh.owner.discardParkedEdit(namespace, path: "sub/deep/g.txt") == .discarded)

        let run = (mesh.worktree as NSString).appendingPathComponent("run.sh")
        #expect(FileManager.default.contents(atPath: run) == Data("echo lane\n".utf8))
        #expect(Self.r10Mode(run) == 0o755)
        let link = (mesh.worktree as NSString).appendingPathComponent("ln")
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link)) == "target-a")
        #expect(FileManager.default.contents(
            atPath: (mesh.worktree as NSString).appendingPathComponent("sub/deep/g.txt")) == Data("lane g\n".utf8))
        for folder in [mesh.worktree, (mesh.worktree as NSString).appendingPathComponent("sub/deep")] {
            let strays = Self.r10Names(folder).filter { $0.hasPrefix(LaneReplica.temporaryPrefix) }
            #expect(strays.isEmpty)
        }
        #expect(await Self.r10Parked(mesh).isEmpty)
        #expect(await authority.parkedPaths.isEmpty)

        // The re-seat is the version the capture holds: nothing is parked afresh.
        await mesh.advance(2)
        await mesh.advance(2)
        #expect(await Self.r10Parked(mesh).isEmpty)
    }

    /// Commits whatever the worktree holds now (the harness's own commit used a message and identity of its own; this
    /// one only records what `prepare` added), with the identity given on the command line and no global file read.
    private static func r10Commit(_ worktree: String) async throws {
        let git = GitRunner()
        try await git.checked(["add", "-A"], in: worktree)
        try await git.checked(
            ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "--allow-empty", "-q", "-m", "prepare"],
            in: worktree)
    }
}
#endif
