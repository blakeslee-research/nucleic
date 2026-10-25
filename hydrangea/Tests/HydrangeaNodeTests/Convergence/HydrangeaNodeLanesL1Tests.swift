import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

@testable import HydrangeaNode

/// B5's last slice in the node: phase 4's implicit path locks gating a root lane, the root lane
/// moving phase 1's applied marker, and rolling checkpoints cut from the transcript's
/// `stepCompleted` events, all over the lane fake mesh on virtual time.
@Suite(.serialized) struct HydrangeaNodeLanesL1Tests {
    private typealias Mesh = LaneTestMesh

    // MARK: - Fakes

    /// A lock authority that answers per path: free, or held by someone else.
    actor FakeAuthority: ImplicitLockPort {
        private(set) var blocked: Set<String> = []
        private(set) var held: Set<String> = []
        private(set) var released: [String] = []
        private(set) var parkedPaths: Set<String> = []

        func block(_ paths: Set<String>) { blocked.formUnion(paths) }
        func unblock(_ paths: Set<String>) { blocked.subtract(paths) }
        func park(_ paths: Set<String>) { parkedPaths.formUnion(paths) }
        func unpark(_ paths: Set<String>) { parkedPaths.subtract(paths) }
        func holder(of path: String) async -> String? { blocked.contains(path) ? "Studio" : nil }

        func tryAcquire(paths: [String]) async -> [String: ImplicitLockOutcome] {
            var result: [String: ImplicitLockOutcome] = [:]
            for path in paths {
                if blocked.contains(path) { result[path] = .denied } else {
                    held.insert(path)
                    result[path] = .granted
                }
            }
            return result
        }

        func release(paths: [String]) async {
            for path in paths {
                held.remove(path)
                released.append(path)
            }
        }
    }

    private func git(_ args: [String], in path: String) async throws -> String {
        try await GitRunner().checked(args, in: path).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Rolling checkpoints

    @Test func aCompletedStepInTheTranscriptFencesTheLaneWithANativeCutAtItsOffset() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        let native = URL(fileURLWithPath: mesh.container).appendingPathComponent("native.jsonl")
        let body = Data((0..<150).map { UInt8($0 % 251) })
        try body.write(to: native)
        mesh.ownerDelegate.setNative(
            HydrangeaNativeTranscriptLocation(
                url: native, backendSessionID: "backend-1", relativePath: "lane-chat.jsonl"),
            for: Mesh.session)
        await mesh.mirror.writeFull([], epoch: 0)
        await mesh.transcript.append(2)
        await mesh.advance(0)
        await mesh.advance(1)

        // The controller's step 1 completed with the result on disk at byte 100.
        try Data(body + Data(repeating: 9, count: 20)).write(to: native)
        await mesh.transcript.appendStep(1, byteOffset: 100)
        await mesh.advance(1)
        let replica = try #require(await mesh.standby.replica(Mesh.subject))
        #expect(await mesh.owner.stepFencesSent == 1)
        let checkpoint = try #require(replica.state.checkpoint)
        #expect(checkpoint.stepIndex == 1)
        #expect(checkpoint.transcriptSeq == 3)
        let cut = try #require(checkpoint.nativeCut)
        #expect(cut.byteLength == 100)
        #expect(cut.sha256 == HydrangeaLaneKey.digest(body.prefix(100)))
        #expect(cut.lastToolCallID == "call-1")
        #expect(cut.backend == .claudeCode)

        // The same step seen again fences nothing more.
        await mesh.advance(1)
        #expect(await mesh.owner.stepFencesSent == 1)

        // Several steps in one pump: the newest is fenced, the others folded into it.
        await mesh.transcript.appendStep(2, byteOffset: 120)
        await mesh.transcript.appendStep(3, byteOffset: 170)
        try body.write(to: native)
        try Data(body + Data(repeating: 9, count: 20)).write(to: native)
        await mesh.advance(1)
        #expect(await mesh.owner.stepFencesSent == 2)
        #expect(await mesh.owner.stepFencesCoalesced == 1)
        // Step 3's offset (170) is exactly the file's length now.
        #expect(replica.state.checkpoint?.stepIndex == 3)

        // A step that names no offset still fences files and transcript (a bare, turn-boundary
        // fence), so the lane's accepted checkpoint carries no cut: promotion keeps its tip.
        await mesh.transcript.appendStep(4, byteOffset: nil)
        await mesh.advance(1)
        #expect(await mesh.owner.stepFencesSent == 3)
        #expect(replica.state.checkpoint?.nativeCut == nil)
        #expect(replica.state.checkpoint?.checkpoint == nil)
    }

    @Test func aStepWhoseOffsetTheNativeFileDoesNotReachCarriesNoCut() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("cut-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(repeating: 1, count: 10).write(to: file)
        let location = HydrangeaNativeTranscriptLocation(
            url: file, backendSessionID: "b", relativePath: "r.jsonl")
        let step = StepCompleted(
            stepIndex: 2, toolCallID: "c", toolName: nil,
            durability: StepDurabilityMarker(source: .codexRollout, byteOffset: 50))
        #expect(HydrangeaNodeLanes.nativeCut(for: step, location: location) == nil)
        let reached = StepCompleted(
            stepIndex: 2, toolCallID: "c", toolName: nil,
            durability: StepDurabilityMarker(source: .codexRollout, byteOffset: 10))
        let cut = try #require(HydrangeaNodeLanes.nativeCut(for: reached, location: location))
        #expect(cut.backend == .codex && cut.byteLength == 10)
        #expect(HydrangeaNodeLanes.nativeCut(for: reached, location: nil) == nil)
    }

    // MARK: - Root lane marker

    @Test func theRootLanesFilesMoveTheAppliedMarkerAndItCarriesTheFloor() async throws {
        // Verifies the destructive mode the owner paused on 2026-10-25 (D4-D6): removals apply.
        let mesh = try await Mesh.make(
            files: ["README.md": Data("# root\n".utf8)], committed: true,
            standbyRootApplied: { writer, repo, floor, touched in
                do {
                    _ = try await ProjectConvergenceFollower().recordLaneApplied(
                        writer: writer, repoPath: repo, floor: floor, touched: touched)
                } catch {
                    Issue.record(error)
                }
            },
            latestRootPin: .init(generation: 1, seq: 7), standbyFollowerPolicy: .destructive)
        defer { mesh.cleanup() }
        let namespace = Mesh.projectUUID
        let subject = LaneSubject.projectRoot(projectUUID: namespace, writerDeviceID: Mesh.ownerID)
        mesh.ownerDelegate.setProjects([HydrangeaConvergenceProject(
            projectID: "origin", name: "P", projectUUID: namespace, rootPath: mesh.worktree)])
        let copy = try #require(mesh.standbyRepo)
        // commit-tree needs an identity, as the user's own checkout has one.
        _ = try await git(["config", "user.name", "t"], in: copy)
        _ = try await git(["config", "user.email", "t@t"], in: copy)
        mesh.standbyDelegate.setCandidates([])
        mesh.standbyDelegate.setProjects([HydrangeaConvergenceProject(
            projectID: "copy", name: "P", projectUUID: UUID(), rootPath: copy,
            sourceNamespaces: [namespace], rootSourceDeviceID: Mesh.ownerID)])
        mesh.standbyDelegate.setFollowsRootLanes(true)

        try mesh.write("from-lane.txt", "one\n")
        await mesh.advance(0)
        await mesh.advance(2)
        #expect(await mesh.standby.rootLaneLive(namespace, writer: Mesh.ownerID))
        #expect(Mesh.files(under: copy) == Mesh.files(under: mesh.worktree))

        // The marker names what the lane wrote, and says which pin it covers.
        let marker = ProjectConvergenceFollower.appliedRefPrefix + Mesh.ownerID
        // The write runs in a task `tick` detaches (several git spawns), which `settle` does not
        // wait for: look until the marker names the path, rather than once.
        func markerNames(containing path: String) async throws -> String {
            var names = ""
            for _ in 0..<400 {
                if let listed = try? await git(["ls-tree", "-r", "--name-only", marker], in: copy) {
                    names = listed
                    if names.contains(path) { break }
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            return names
        }
        var names = try await markerNames(containing: "from-lane.txt")
        #expect(names.contains("from-lane.txt"))
        #expect(try await git(["log", "-1", "--format=%B", marker], in: copy).contains("lane-floor=1.7"))
        #expect(await mesh.standby.markerWritesStarted >= 1)

        // A later edit moves it by just that path; a removal takes the path out.
        try mesh.write("second.txt", "two\n")
        try mesh.remove("from-lane.txt")
        await mesh.advance(2)
        names = try await markerNames(containing: "second.txt")
        #expect(names.contains("second.txt") && !names.contains("from-lane.txt"))

        // Dropping the lane flushes whatever the marker has not caught up with.
        try mesh.write("last.txt", "three\n")
        await mesh.advance(0)
        mesh.standbyDelegate.setFollowsRootLanes(false)
        await mesh.advance(2)
        #expect(await mesh.standby.replica(subject) == nil)
        names = try await git(["ls-tree", "-r", "--name-only", marker], in: copy)
        #expect(names.contains("last.txt"))
    }

    // MARK: - Pending reconcile (D4-D6 pause)

    @Test func aRootLaneFollowerParksDeletesAndOverwritesAndReportsThemButStillTakesNewFiles() async throws {
        let mesh = try await Mesh.make(files: [
            "README.md": Data("# root\n".utf8), "keep.txt": Data("same\n".utf8),
        ])
        defer { mesh.cleanup() }
        let namespace = Mesh.projectUUID
        mesh.ownerDelegate.setProjects([HydrangeaConvergenceProject(
            projectID: "origin", name: "P", projectUUID: namespace, rootPath: mesh.worktree)])
        let copy = (mesh.container as NSString).appendingPathComponent("copy")
        try FileManager.default.createDirectory(atPath: copy, withIntermediateDirectories: true)
        let copyURL = URL(fileURLWithPath: copy)
        try Data("same\n".utf8).write(to: copyURL.appendingPathComponent("keep.txt"))
        try Data("mine\n".utf8).write(to: copyURL.appendingPathComponent("local.txt"))
        mesh.standbyDelegate.setCandidates([])
        mesh.standbyDelegate.setProjects([HydrangeaConvergenceProject(
            projectID: "copy", name: "P", projectUUID: UUID(), rootPath: copy,
            sourceNamespaces: [namespace], rootSourceDeviceID: Mesh.ownerID)])
        mesh.standbyDelegate.setFollowsRootLanes(true)

        // The default policy: the reset would remove local.txt, so it is parked and left alone.
        await mesh.advance(0)
        #expect(Mesh.files(under: copy)["local.txt"] == Data("mine\n".utf8))
        #expect(await mesh.standby.stats.localBackups == 0)
        var rows = await mesh.standby.rootLanePendingReconciles()
        #expect(rows.map(\.count) == [1] && rows.first?.writerDeviceID == Mesh.ownerID)
        #expect(rows.first?.deletes == 1 && rows.first?.overwrites == 0)

        // A new file still arrives; an upstream edit of an untouched local copy is applied, its
        // pre-image kept in the follower's backup.
        try mesh.write("added.txt", "from the source\n")
        try mesh.write("keep.txt", "changed upstream\n")
        await mesh.advance(2)
        #expect(Mesh.files(under: copy)["added.txt"] == Data("from the source\n".utf8))
        #expect(Mesh.files(under: copy)["keep.txt"] == Data("changed upstream\n".utf8))
        let backedUp = FileManager.default.enumerator(atPath: mesh.container)?.allObjects
            .compactMap { $0 as? String }
            .filter { $0.contains("/backup/") && $0.hasSuffix("/keep.txt") } ?? []
        #expect(backedUp.compactMap {
            FileManager.default.contents(atPath: (mesh.container as NSString).appendingPathComponent($0))
        } == [Data("same\n".utf8)])
        rows = await mesh.standby.rootLanePendingReconciles()
        #expect(rows.map(\.count) == [1] && rows.first?.overwrites == 0)

        // An upstream edit of a copy the follower changed itself is parked, the local copy kept.
        try Data("my edit\n".utf8).write(to: copyURL.appendingPathComponent("keep.txt"))
        try mesh.write("keep.txt", "changed again\n")
        await mesh.advance(2)
        #expect(Mesh.files(under: copy)["keep.txt"] == Data("my edit\n".utf8))
        rows = await mesh.standby.rootLanePendingReconciles()
        #expect(rows.map(\.count) == [2] && rows.first?.overwrites == 1)
        #expect(await mesh.standby.stats.reconcilesParked == 2)
    }

    // MARK: - Implicit locks on the root lane

    @Test func aRootEditWaitsOnAnotherHoldersLockAndStreamsOnceItIsGranted() async throws {
        let clock = HydrangeaDrillVirtualClock(start: Date(timeIntervalSince1970: 1_800_000_000))
        let authority = FakeAuthority()
        let locks = ImplicitPathLocks(
            port: authority, now: { clock.nodeClock.now() }, park: { await authority.park($0) })
        // Verifies the destructive mode the owner paused on 2026-10-25 (D4-D6): overwrites apply.
        let mesh = try await Mesh.make(
            ownerImplicitLocks: { _ in locks }, clock: clock, standbyFollowerPolicy: .destructive)
        defer { mesh.cleanup() }
        let namespace = Mesh.projectUUID
        let subject = LaneSubject.projectRoot(projectUUID: namespace, writerDeviceID: Mesh.ownerID)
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
        #expect(await mesh.standby.replica(subject)?.cursor != nil)

        // Another holder (an agent session, or another Mac's user) has blocked.txt.
        await authority.block(["blocked.txt"])
        try mesh.write("free.txt", "free\n")
        try mesh.write("blocked.txt", "mine\n")
        await mesh.advance(2)
        #expect(Mesh.files(under: copy)["free.txt"] == Data("free\n".utf8))
        #expect(Mesh.files(under: copy)["blocked.txt"] == nil)
        var status = try #require(await mesh.owner.implicitLockStatus(namespace))
        #expect(status.held == ["free.txt"] && status.parked == ["blocked.txt"])
        #expect(await authority.parkedPaths == ["blocked.txt"])
        // The edit is still here, untouched: parked, not discarded.
        #expect(Mesh.files(under: mesh.worktree)["blocked.txt"] == Data("mine\n".utf8))

        // The holder lets go: the next pass takes the lock, and the waiting edit streams.
        await authority.unblock(["blocked.txt"])
        await mesh.advance(2)
        await mesh.advance(1)
        #expect(Mesh.files(under: copy)["blocked.txt"] == Data("mine\n".utf8))
        status = try #require(await mesh.owner.implicitLockStatus(namespace))
        #expect(status.parked.isEmpty && status.held == ["free.txt", "blocked.txt"])

        // A further edit refreshes the hold; an idle minute ends it, once the follower applied
        // the lane through the end of the hold.
        await mesh.advance(40)
        try mesh.write("free.txt", "free again\n")
        await mesh.advance(30)
        // The hold on blocked.txt ended against the lane's tip, which that very pass extended
        // with free.txt's edit; the next pass sees the follower's ack and gives it back.
        await mesh.advance(1)
        status = try #require(await mesh.owner.implicitLockStatus(namespace))
        #expect(status.held == ["free.txt"])
        #expect(await authority.released == ["blocked.txt"])
        await mesh.advance(65)
        await mesh.advance(1)
        #expect(await authority.released.sorted() == ["blocked.txt", "free.txt"])
        status = try #require(await mesh.owner.implicitLockStatus(namespace))
        #expect(status.held.isEmpty && status.releasing.isEmpty)
        #expect(Mesh.files(under: copy)["free.txt"] == Data("free again\n".utf8))
    }

    // MARK: - Parked edits: list, retry, discard

    /// A mesh whose owner's root lane is gated by `authority`, with a follower copy.
    private func lockedMesh(
        authority: FakeAuthority, files: [String: Data], committed: Bool
    ) async throws -> (mesh: Mesh, copy: String) {
        let clock = HydrangeaDrillVirtualClock(start: Date(timeIntervalSince1970: 1_800_000_000))
        let locks = ImplicitPathLocks(
            port: authority, now: { clock.nodeClock.now() },
            park: { await authority.park($0) }, unpark: { await authority.unpark($0) })
        let mesh = try await Mesh.make(
            files: files, committed: committed, ownerImplicitLocks: { _ in locks }, clock: clock)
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
        return (mesh, copy)
    }

    @Test func theNodeListsParkedEditsAndRetryAsksForTheLockNowAndDropsTheAsideCopy() async throws {
        let authority = FakeAuthority()
        let (mesh, copy) = try await lockedMesh(
            authority: authority, files: ["README.md": Data("# lane\n".utf8)], committed: false)
        defer { mesh.cleanup() }
        let namespace = Mesh.projectUUID
        await authority.block(["notes.txt"])
        try mesh.write("notes.txt", "mine\n")
        await mesh.advance(2)

        let listed = try #require(await mesh.owner.parkedEditStates()[namespace])
        #expect(listed.map(\.path) == ["notes.txt"] && listed.first?.holder == "Studio")
        #expect(await authority.parkedPaths == ["notes.txt"])
        #expect(Mesh.files(under: copy)["notes.txt"] == nil)

        // The holder lets go; the retry asks now, inside the 2 s interval, and the edit streams.
        await authority.unblock(["notes.txt"])
        #expect(await mesh.owner.retryParkedEdits(namespace))
        await mesh.settle()
        #expect(await mesh.owner.parkedEditStates()[namespace] == nil)
        #expect(await authority.parkedPaths.isEmpty, "a granted edit's aside copy is removed")
        #expect(Mesh.files(under: copy)["notes.txt"] == Data("mine\n".utf8))
        // A namespace the node serves no locks for has nothing to retry.
        #expect(await !mesh.owner.retryParkedEdits(UUID()))
    }

    @Test func discardingAParkedEditPutsTheCommittedLaneVersionBackAndNothingIsStreamed() async throws {
        let authority = FakeAuthority()
        let (mesh, copy) = try await lockedMesh(
            authority: authority, files: ["doc.txt": Data("base\n".utf8)], committed: true)
        defer { mesh.cleanup() }
        let namespace = Mesh.projectUUID
        await authority.block(["doc.txt", "new.txt"])
        try mesh.write("doc.txt", "my local edit\n")
        try mesh.write("new.txt", "only mine\n")
        await mesh.advance(2)
        #expect(Set(try #require(await mesh.owner.parkedEditStates()[namespace]).map(\.path))
            == ["doc.txt", "new.txt"])

        #expect(await mesh.owner.discardParkedEdit(namespace, path: "doc.txt") == .discarded)
        #expect(await mesh.owner.discardParkedEdit(namespace, path: "new.txt") == .discarded)
        // Back to the lane's version; a file the lane never had is gone with the edit.
        #expect(Mesh.files(under: mesh.worktree)["doc.txt"] == Data("base\n".utf8))
        #expect(Mesh.files(under: mesh.worktree)["new.txt"] == nil)
        #expect(await mesh.owner.parkedEditStates()[namespace] == nil)
        #expect(await authority.parkedPaths.isEmpty)
        #expect(await mesh.owner.discardParkedEdit(namespace, path: "doc.txt") == .notParked)

        // The re-seat is not captured again: nothing streams, nothing is parked afresh.
        await mesh.advance(2)
        await mesh.advance(2)
        #expect(await mesh.owner.parkedEditStates()[namespace] == nil)
        #expect(Mesh.files(under: copy)["doc.txt"] == Data("base\n".utf8))
        #expect(Mesh.files(under: copy)["new.txt"] == nil)
        #expect(await mesh.owner.implicitLockStatus(namespace)?.parked.isEmpty == true)
    }

    @Test func discardRebuildsTheLanesVersionFromTheOpRingWhenGitDoesNotHaveIt() async throws {
        let authority = FakeAuthority()
        let (mesh, copy) = try await lockedMesh(
            authority: authority, files: ["README.md": Data("# lane\n".utf8)], committed: false)
        defer { mesh.cleanup() }
        let namespace = Mesh.projectUUID
        // v1 streams (the op ring holds its bytes); once the hold ends, another holder takes it.
        try mesh.write("doc.txt", "v1\n")
        await mesh.advance(2)
        #expect(Mesh.files(under: copy)["doc.txt"] == Data("v1\n".utf8))
        await mesh.advance(65)
        await mesh.advance(1)
        await authority.block(["doc.txt"])
        try mesh.write("doc.txt", "v2 mine\n")
        await mesh.advance(2)
        #expect(try #require(await mesh.owner.parkedEditStates()[namespace]).map(\.path) == ["doc.txt"])

        #expect(await mesh.owner.discardParkedEdit(namespace, path: "doc.txt") == .discarded)
        #expect(Mesh.files(under: mesh.worktree)["doc.txt"] == Data("v1\n".utf8))
        await mesh.advance(2)
        #expect(Mesh.files(under: copy)["doc.txt"] == Data("v1\n".utf8))
        #expect(await mesh.owner.parkedEditStates()[namespace] == nil)
    }

    @Test func discardChangesNothingWhenTheLanesVersionCannotBeRebuilt() async throws {
        let authority = FakeAuthority()
        // Not committed and never streamed: the lane's copy of `doc.txt` is only its shadow.
        let (mesh, _) = try await lockedMesh(
            authority: authority, files: ["doc.txt": Data("base\n".utf8)], committed: false)
        defer { mesh.cleanup() }
        let namespace = Mesh.projectUUID
        await authority.block(["doc.txt"])
        try mesh.write("doc.txt", "my local edit\n")
        await mesh.advance(2)
        #expect(await mesh.owner.discardParkedEdit(namespace, path: "doc.txt")
            == .laneVersionUnavailable)
        #expect(Mesh.files(under: mesh.worktree)["doc.txt"] == Data("my local edit\n".utf8))
        #expect(try #require(await mesh.owner.parkedEditStates()[namespace]).map(\.path) == ["doc.txt"])
        #expect(await authority.parkedPaths == ["doc.txt"], "the aside copy stays")
    }

    @Test func asideCopiesAreFoundAndRemovedPerPathWithTheirEmptyFolders() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("aside-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for stamp in ["100", "200"] {
            for path in ["src/a.txt", "b.txt"] {
                let file = root.appendingPathComponent(stamp).appendingPathComponent(path)
                try FileManager.default.createDirectory(
                    at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("x".utf8).write(to: file)
            }
        }
        #expect(HydrangeaNode.asideCopies(root: root, path: "src/a.txt").count == 2)
        HydrangeaNode.removeAsideCopies(root: root, paths: ["src/a.txt"])
        #expect(HydrangeaNode.asideCopies(root: root, path: "src/a.txt").isEmpty)
        #expect(HydrangeaNode.asideCopies(root: root, path: "b.txt").count == 2)
        // `src/` held only that copy and is gone; the stamp keeps `b.txt`.
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("100/src").path))
        HydrangeaNode.removeAsideCopies(root: root, paths: ["b.txt"])
        #expect((try? FileManager.default.contentsOfDirectory(atPath: root.path))?.isEmpty == true)
    }

    @Test func asideCopiesAreRemovedFromARootReachedThroughASymlink() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory
            .appendingPathComponent("aside-link-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        let real = base.appendingPathComponent("real", isDirectory: true)
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        let link = base.appendingPathComponent("link", isDirectory: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: real)
        // The root is named through the symlink; the enumeration may report the resolved form.
        let root = link.appendingPathComponent("ns", isDirectory: true)
        let file = root.appendingPathComponent("100/src/a.txt")
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: file)
        HydrangeaNode.removeAsideCopies(root: root, paths: ["src/a.txt"])
        #expect(HydrangeaNode.asideCopies(root: root, path: "src/a.txt").isEmpty)
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("100").path))
        // The namespace root itself stays, empty.
        #expect((try? fm.contentsOfDirectory(atPath: root.path))?.isEmpty == true)
    }

    @Test func withImplicitLocksOffTheRootLaneStreamsEveryEdit() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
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
        try mesh.write("any.txt", "x\n")
        await mesh.advance(2)
        #expect(Mesh.files(under: copy)["any.txt"] == Data("x\n".utf8))
        #expect(await mesh.owner.implicitLockStatus(namespace) == nil)
    }

    // MARK: - The production port over the real engine

    @Test func theNodePortHoldsPathsInTheEnginesDomainAgainstSessionsAndOtherDevices() async throws {
        let engine = HydrangeaLockManager()
        let domain = LockDomain("main")
        func port(_ device: String) -> HydrangeaNodeImplicitLockPort {
            HydrangeaNodeImplicitLockPort(
                deviceID: device, projectUUID: UUID(), domain: domain, engine: engine,
                remoteAuthority: { nil },
                wireAcquire: { _, _, _, _ in nil }, wireRelease: { _, _ in false })
        }
        let a = port("mac-a")
        let b = port("mac-b")
        #expect(await a.tryAcquire(paths: ["src/x.swift", "src/y.swift"])
            == ["src/x.swift": .granted, "src/y.swift": .granted])
        // Holding is idempotent for the holder, and refused for anyone else.
        #expect(await a.tryAcquire(paths: ["src/x.swift"]) == ["src/x.swift": .granted])
        #expect(await b.tryAcquire(paths: ["src/x.swift", "src/z.swift"])
            == ["src/x.swift": .denied, "src/z.swift": .granted])
        // A chat's lock on a file keeps a device-user edit to it out, and nothing queues.
        let chat = SessionID(rawValue: "chat-1")
        #expect(await engine.acquire(chat, domain: domain, files: ["docs/a.md"]) == .granted)
        #expect(await a.tryAcquire(paths: ["docs/a.md"]) == ["docs/a.md": .denied])
        #expect(await engine.state(in: domain).waiters.isEmpty)
        // Releasing hands the path to whoever asks next.
        await a.release(paths: ["src/x.swift"])
        #expect(await b.tryAcquire(paths: ["src/x.swift"]) == ["src/x.swift": .granted])
        await engine.releaseAll(chat)
        #expect(await a.tryAcquire(paths: ["docs/a.md"]) == ["docs/a.md": .granted])
    }

    @Test func overTheWireAQueuedAcquireIsCancelledAndAGrantedOneStands() async throws {
        actor Wire {
            var released: [String] = []
            var waiting: CheckedContinuation<HydrangeaLockDecisionMsg.Outcome?, Never>?
            func acquire(
                holder: String, path: String, onQueued: @escaping @Sendable () -> Void
            ) async -> HydrangeaLockDecisionMsg.Outcome? {
                if path == "free.txt" { return .granted }
                onQueued()
                return await withCheckedContinuation { waiting = $0 }
            }
            func release(holder: String) -> Bool {
                released.append(holder)
                waiting?.resume(returning: .cancelled)
                waiting = nil
                return true
            }
        }
        let wire = Wire()
        let port = HydrangeaNodeImplicitLockPort(
            deviceID: "mac-a", projectUUID: UUID(), domain: LockDomain("main"),
            engine: HydrangeaLockManager(), remoteAuthority: { "authority-mac" },
            wireAcquire: { holder, path, _, onQueued in
                await wire.acquire(holder: holder, path: path, onQueued: onQueued)
            },
            wireRelease: { holder, _ in await wire.release(holder: holder) })
        #expect(await port.tryAcquire(paths: ["free.txt"]) == ["free.txt": .granted])
        #expect(await port.tryAcquire(paths: ["busy.txt"]) == ["busy.txt": .denied])
        #expect(await wire.released == ["user@mac-a:busy.txt"])
        // No authority answering is its own answer, never a grant.
        let silent = HydrangeaNodeImplicitLockPort(
            deviceID: "mac-a", projectUUID: UUID(), domain: LockDomain("main"),
            engine: HydrangeaLockManager(), remoteAuthority: { "authority-mac" },
            wireAcquire: { _, _, _, _ in nil }, wireRelease: { _, _ in false })
        #expect(await silent.tryAcquire(paths: ["x.txt"]) == ["x.txt": .unavailable])
    }
}
