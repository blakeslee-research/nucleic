import Foundation
import Testing
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaMesh
import HydrangeaMirror
import HydrangeaProtocol

@testable import HydrangeaNode

/// B5 wave 3 in the node: git-worktree lanes, the transcript and native file on the stream, the
/// mirror exclusion, coverage at a finished reset, promotion and its abort, the root-lane
/// follower and key generations, over the lane fake mesh on virtual time.
@Suite(.serialized, .localGitTransport) struct HydrangeaNodeLanesWave3Tests {
    private typealias Mesh = LaneTestMesh

    private func git(_ args: [String], in path: String) async throws -> String {
        try await GitRunner().checked(args, in: path).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A step's native cut with no bytes: it carries the step index, and the backend resumes from
    /// it, so a lane rolls back to it on promotion.
    static func cut(_ step: Int) -> NativeCut {
        NativeCut(
            backend: .codex, backendSessionID: "b", relativePath: "r.jsonl", byteLength: 0,
            sha256: "", stepIndex: step)
    }

    private func commit(_ path: String, _ message: String) async throws {
        _ = try await GitRunner().checked(["add", "-A"], in: path)
        _ = try await GitRunner().checked(
            ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "--allow-empty", "-q", "-m", message], in: path)
    }

    /// Waits, on real time and bounded, until the standby has finished attaching a worktree (its
    /// HEAD and index are set, which is after the lane's `.git` link appears).
    private func waitForWorktreeAttach(_ mesh: Mesh, timeout: Duration = .seconds(30)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while await mesh.standby.stats.worktreesAttached == 0 {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }

    // MARK: - Git-worktree lanes

    @Test func aCommittedLaneIsAWorktreeOfTheStandbysCheckoutThatFollowsTheBase() async throws {
        let mesh = try await Mesh.make(committed: true)
        defer { mesh.cleanup() }
        let repo = try #require(mesh.standbyRepo)
        await mesh.advance(0)
        #expect(await mesh.standbyMatchesOwner())
        // The attach runs git inside the frame handler that completed the reset, after the
        // cursor the settle samples has moved: on a slow git it is still in flight here.
        #expect(await waitForWorktreeAttach(mesh))
        let lane = try #require(await mesh.standby.replica(Mesh.subject)).treeRoot
        #expect(LaneWorktree.isAttached(lane))
        let ownerHead = try await git(["rev-parse", "HEAD"], in: mesh.worktree)
        #expect(try await git(["rev-parse", "HEAD"], in: lane.path) == ownerHead)
        // Detached, and the lane equals its base: nothing uncommitted.
        #expect(try await git(["status", "--porcelain"], in: lane.path).isEmpty)
        #expect((try? await git(["symbolic-ref", "-q", "HEAD"], in: lane.path)) == nil)
        #expect(try await git(["worktree", "list", "--porcelain"], in: repo).contains(lane.path))

        // An uncommitted edit on the owner shows up as one in the lane.
        try mesh.write("new.txt", "fresh\n")
        await mesh.advance(2)
        #expect(await mesh.standbyMatchesOwner())
        #expect(try await git(["status", "--porcelain"], in: lane.path) == "?? new.txt")

        // The owner commits: HEAD follows once the commit is in the standby's checkout.
        try await commit(mesh.worktree, "second")
        await mesh.advance(2)
        let second = try await git(["rev-parse", "HEAD"], in: mesh.worktree)
        #expect(await mesh.standby.replica(Mesh.subject)?.state.base == second)
        _ = try await git(["fetch", "-q", "origin"], in: repo)
        // The HEAD move that failed before the commit was here waits out its 5 s back-off.
        await mesh.advance(5)
        #expect(try await git(["rev-parse", "HEAD"], in: lane.path) == second)
        #expect(try await git(["status", "--porcelain"], in: lane.path).isEmpty)
        // The lane never moved the session branch or the checkout's own HEAD.
        #expect(try await git(["symbolic-ref", "HEAD"], in: repo) == "refs/heads/standby-main")

        // Unassigned: the worktree is removed, and git forgets it.
        mesh.standbyDelegate.setCandidates([])
        await mesh.advance(1)
        #expect(!FileManager.default.fileExists(atPath: lane.path))
        #expect(!(try await git(["worktree", "list", "--porcelain"], in: repo)).contains(lane.path))
    }

    // MARK: - Transcript, mirror exclusion

    @Test func theTranscriptStreamsIntoTheMirrorAndAFenceWaitsForIt() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        await mesh.transcript.append(3)
        // The coordinator wrote the first full copy; from here the stream appends.
        await mesh.mirror.writeFull([], epoch: 0)
        await mesh.advance(0)
        #expect(await mesh.mirror.held?.seq == 3)
        #expect(await mesh.streamed.current == [Mesh.session])

        await mesh.transcript.append(2)
        await mesh.advance(1)
        #expect(await mesh.mirror.held?.seq == 5)

        // A fence with no transcript seq names the last event sent.
        await mesh.owner.noteStepCheckpoint(
            Mesh.session, stepIndex: 1, transcriptSeq: nil, checkpoint: nil,
            nativeCut: Self.cut(1))
        await mesh.settle()
        let replica = try #require(await mesh.standby.replica(Mesh.subject))
        #expect(replica.state.checkpoint?.transcriptSeq == 5)
        #expect(replica.state.checkpoint?.stepIndex == 1)

        // A fence ahead of the mirror waits until the events arrive.
        await mesh.owner.noteStepCheckpoint(
            Mesh.session, stepIndex: 2, transcriptSeq: 9, checkpoint: nil, nativeCut: Self.cut(2))
        await mesh.settle()
        #expect(replica.state.checkpoint?.stepIndex == 1)
        await mesh.transcript.append(4)
        await mesh.advance(1)
        #expect(await mesh.mirror.held?.seq == 9)
        #expect(replica.state.checkpoint?.stepIndex == 2)
        #expect(replica.state.checkpoint?.transcriptSeq == 9)

        // A revert on the owner: the mirror is truncated and refilled at the new epoch.
        await mesh.transcript.revert(through: 4)
        await mesh.advance(1)
        #expect(await mesh.mirror.held?.seq == 4)
        #expect(await mesh.mirror.held?.epoch == 1)

        // The stream ends: the coordinator gets the session back.
        mesh.standbyDelegate.setCandidates([])
        await mesh.advance(1)
        #expect(await mesh.streamed.current.isEmpty)
        #expect(await mesh.streamed.history.contains([Mesh.session]))
    }

    @Test func withNoMirrorYetTheStreamCarriesNoTranscriptAndPicksItUpLater() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        await mesh.transcript.append(2)
        await mesh.advance(0)
        #expect(await mesh.mirror.held == nil)
        #expect(await mesh.streamed.current.isEmpty)
        // A fence's transcript seq cannot be checked without a mirror: the lane cut is enough.
        await mesh.owner.noteStepCheckpoint(
            Mesh.session, stepIndex: 1, transcriptSeq: 2, checkpoint: nil, nativeCut: Self.cut(1))
        await mesh.settle()
        #expect(await mesh.standby.replica(Mesh.subject)?.state.checkpoint?.stepIndex == 1)

        // The coordinator's first copy lands: the next pass re-attaches by cursor to stream.
        let resumesBefore = await mesh.owner.servedStats(Mesh.subject)?.cursorResumes ?? 0
        await mesh.mirror.writeFull(await mesh.transcript.events, epoch: 0)
        await mesh.transcript.append(1)
        await mesh.advance(1)
        await mesh.advance(1)
        #expect(await mesh.mirror.held?.seq == 3)
        #expect(await mesh.streamed.current == [Mesh.session])
        #expect((await mesh.owner.servedStats(Mesh.subject)?.cursorResumes ?? 0) > resumesBefore)
    }

    @Test func theMirrorPolicySkipsStreamedSessionsUntilTheExclusionIsCleared() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lane-mirror-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fetched = LaneFetchLog()
        let policy = HydrangeaMirrorPolicy(
            store: TranscriptMirrorStore(root: root),
            fetch: { sessionID, _, _ in
                AsyncStream { continuation in
                    Task {
                        await fetched.record(sessionID)
                        continuation.finish()
                    }
                }
            })
        let summary = SessionSummary(
            sessionID: Mesh.session, projectID: "p", projectName: "P", backend: .codex,
            status: .running, title: "t", branch: "b", lastSeq: 4, diffStat: nil,
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000))
        let snapshot = HydrangeaPeerSnapshot(generationID: 1, sequence: 1, peers: [
            MeshPeer(
                deviceID: Mesh.ownerID, label: "owner", kind: .mac, connected: true,
                transport: .lan, sessions: [summary]),
        ])

        await policy.excluding(streamed: [Mesh.session])
        await policy.reconcile(from: snapshot)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await fetched.sessions.isEmpty)

        // The lane ended: the coordinator mirrors the session again.
        await policy.excluding(streamed: [])
        await policy.reconcile(from: snapshot)
        for _ in 0..<40 where await fetched.sessions.isEmpty {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await fetched.sessions == [Mesh.session])
    }

    // MARK: - Native file

    @Test func nativeBytesStreamAndANativeCutIsAcceptedOnlyWithItsBytes() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        let native = URL(fileURLWithPath: mesh.container).appendingPathComponent("native.jsonl")
        let first = Data((0..<100).map { UInt8($0) })
        try first.write(to: native)
        mesh.ownerDelegate.setNative(
            HydrangeaNativeTranscriptLocation(
                url: native, backendSessionID: "backend-1", relativePath: "lane-chat.jsonl"),
            for: Mesh.session)
        await mesh.advance(0)
        await mesh.advance(1)
        let replica = try #require(await mesh.standby.replica(Mesh.subject))
        let copy = try #require(replica.nativeFile("lane-chat.jsonl"))
        #expect(FileManager.default.contents(atPath: copy.path) == first)

        var whole = first
        whole.append(Data(repeating: 7, count: 50))
        try whole.write(to: native)
        await mesh.owner.noteStepCheckpoint(
            Mesh.session, stepIndex: 3, transcriptSeq: nil, checkpoint: nil,
            nativeCut: NativeCut(
                backend: .claudeCode, backendSessionID: "backend-1",
                relativePath: "lane-chat.jsonl", byteLength: 150,
                sha256: HydrangeaLaneKey.digest(whole), stepIndex: 3))
        await mesh.settle()
        #expect(FileManager.default.contents(atPath: copy.path) == whole)
        #expect(replica.state.checkpoint?.stepIndex == 3)
        #expect(replica.state.checkpoint?.nativeCut?.byteLength == 150)

        // A cut whose digest the copy does not have is never accepted.
        await mesh.owner.noteStepCheckpoint(
            Mesh.session, stepIndex: 4, transcriptSeq: nil, checkpoint: nil,
            nativeCut: NativeCut(
                backend: .claudeCode, backendSessionID: "backend-1",
                relativePath: "lane-chat.jsonl", byteLength: 150,
                sha256: String(repeating: "0", count: 64), stepIndex: 4))
        await mesh.settle()
        #expect(replica.state.checkpoint?.stepIndex == 3)

        // Rewritten from scratch (a new backend session): reset, then the new bytes.
        let other = Data("{\"fresh\":true}\n".utf8)
        try other.write(to: native)
        await mesh.advance(1)
        #expect(FileManager.default.contents(atPath: copy.path) == other)
    }

    // MARK: - Coverage

    @Test func coverageStartsAtTheFirstFinishedResetAndSurvivesAPartition() async throws {
        let mesh = try await Mesh.make()
        defer { mesh.cleanup() }
        let expected = HydrangeaStandbyCoverage(
            sessionID: Mesh.session, ownerDeviceID: Mesh.ownerID, ownerGeneration: 1)
        #expect(await mesh.standby.laneCoverage.isEmpty)
        await mesh.advance(0)
        #expect(await mesh.standby.laneCoverage == [expected])
        #expect(await mesh.standby.coverageState.held == [Mesh.session])

        await mesh.link.setPartitioned(true)
        for _ in 0..<20 { await mesh.advance(1) }
        #expect(await mesh.standby.laneCoverage == [expected])

        // The owner generation moved: the lane is discarded, and its coverage with it.
        mesh.standbyDelegate.setCandidates([HydrangeaStandbyCandidate(
            sessionID: Mesh.session, ownerDeviceID: "someone-else", ownerGeneration: 2,
            complete: true, projectUUID: Mesh.projectUUID)])
        await mesh.advance(1)
        #expect(await mesh.standby.laneCoverage.isEmpty)
    }

    // MARK: - Promotion

    @Test func promotionRollsBackToTheCheckpointAdoptsTheLaneAndAnAbortPutsItBack() async throws {
        let mesh = try await Mesh.make(committed: true)
        defer { mesh.cleanup() }
        let repo = try #require(mesh.standbyRepo)
        await mesh.advance(0)
        let branchRef = "refs/heads/nucleic/lane-chat"
        let base = try await git(["rev-parse", "HEAD"], in: mesh.worktree)

        // Step 1 completes (a native cut, so the backend resumes from it).
        try mesh.write("step-1.txt", "one\n")
        await mesh.owner.noteStepCheckpoint(
            Mesh.session, stepIndex: 1, transcriptSeq: nil, checkpoint: nil,
            nativeCut: NativeCut(
                backend: .codex, backendSessionID: "b", relativePath: "r.jsonl", byteLength: 0,
                sha256: "", stepIndex: 1))
        await mesh.settle()
        let atStep1 = Mesh.files(under: mesh.worktree)
        // Step 2 is half done when the owner dies: one new file, one edit, one removal.
        try mesh.write("partial.txt", "half\n")
        try mesh.write("README.md", "# edited mid-step\n")
        try mesh.remove("step-1.txt")
        await mesh.advance(2)
        #expect(await mesh.standbyMatchesOwner())
        let tip = Mesh.files(under: mesh.worktree)

        let replica = try #require(await mesh.standby.replica(Mesh.subject))
        let lane = replica.treeRoot
        let destination = URL(fileURLWithPath: mesh.container).appendingPathComponent("adopted")
        let promoted = await mesh.standby.promote(
            Mesh.session, ownerGeneration: 1, repoPath: repo, destination: destination,
            branch: "nucleic/lane-chat", rollBackToCheckpoint: true, nativePlacement: nil)
        guard case .success(let promotion) = promoted else {
            Issue.record("not promoted: \(promoted)")
            return
        }
        #expect(promotion.adopted.rolledBack)
        #expect(promotion.adopted.cut?.stepIndex == 1)
        #expect(Mesh.files(under: destination.path) == atStep1)
        #expect(!FileManager.default.fileExists(atPath: lane.path))
        #expect(try await git(["symbolic-ref", "HEAD"], in: destination.path) == branchRef)
        #expect(try await git(["rev-parse", branchRef], in: repo) == base)
        // The index is HEAD's tree: step 1's file is untracked, nothing else differs.
        #expect(try await git(["status", "--porcelain"], in: destination.path) == "?? step-1.txt")

        // Frozen: the owner's next change does not reach it.
        try mesh.write("after.txt", "late\n")
        await mesh.advance(2)
        #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("after.txt").path))

        // The activation failed: everything goes back, and the lane follows again.
        await mesh.standby.finishPromotion(Mesh.session, committed: false)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(Mesh.files(under: lane.path) == tip)
        #expect(LaneWorktree.isAttached(lane))
        #expect((try? await git(["symbolic-ref", "-q", "HEAD"], in: lane.path)) == nil)
        #expect(try await git(["rev-parse", branchRef], in: repo) == base)
        await mesh.advance(1)
        await mesh.advance(2)
        #expect(await mesh.standbyMatchesOwner())

        // A diverged local branch is parked, and a committed promotion forgets the lane.
        let stray = try await git(
            ["-c", "user.name=t", "-c", "user.email=t@t", "commit-tree", "-m", "stray",
             "\(base)^{tree}", "-p", base], in: repo)
        _ = try await git(["update-ref", branchRef, stray], in: repo)
        let again = await mesh.standby.promote(
            Mesh.session, ownerGeneration: 1, repoPath: repo, destination: destination,
            branch: "nucleic/lane-chat", rollBackToCheckpoint: false, nativePlacement: nil)
        guard case .success(let second) = again else {
            Issue.record("not promoted again: \(again)")
            return
        }
        #expect(!second.adopted.rolledBack)
        #expect(Mesh.files(under: destination.path) == Mesh.files(under: mesh.worktree))
        let parked = "refs/nucleic/convergence/incoming/\(Mesh.ownerID)/nucleic/lane-chat"
        #expect(second.adopted.parkedRef == parked)
        #expect(try await git(["rev-parse", parked], in: repo) == stray)
        #expect(try await git(["rev-parse", branchRef], in: repo) == base)
        await mesh.standby.finishPromotion(Mesh.session, committed: true)
        #expect(await mesh.standby.replica(Mesh.subject) == nil)
        #expect(FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func promotionRefusesALaneItCannotAdopt() async throws {
        let mesh = try await Mesh.make()   // never committed: the lane has no base
        defer { mesh.cleanup() }
        let destination = URL(fileURLWithPath: mesh.container).appendingPathComponent("adopted")
        func refusal(_ generation: UInt64) async -> HydrangeaNodeLanes.PromotionRefusal? {
            let result = await mesh.standby.promote(
                Mesh.session, ownerGeneration: generation, repoPath: mesh.worktree,
                destination: destination, branch: nil, rollBackToCheckpoint: true,
                nativePlacement: nil)
            if case .failure(let refusal) = result { return refusal }
            return nil
        }
        #expect(await refusal(1) == .noLane)
        await mesh.advance(0)
        #expect(await refusal(2) == .wrongGeneration(1))
        #expect(await refusal(1) == .adoption(.noBase))
        // Refused, so still following.
        try mesh.write("more.txt", "x\n")
        await mesh.advance(2)
        #expect(await mesh.standbyMatchesOwner())
    }

    // MARK: - Root lanes

    @Test func aMaterializedCheckoutFollowsItsRootSourcesRootLaneAndBacksUpLocalEdits() async throws {
        // Verifies the destructive mode the owner paused on 2026-10-25 (D4-D6): the backup path.
        let mesh = try await Mesh.make(files: [
            "README.md": Data("# root\n".utf8), "keep.txt": Data("same\n".utf8),
        ], standbyFollowerPolicy: .destructive)
        defer { mesh.cleanup() }
        let namespace = Mesh.projectUUID
        let subject = LaneSubject.projectRoot(projectUUID: namespace, writerDeviceID: Mesh.ownerID)
        mesh.ownerDelegate.setProjects([HydrangeaConvergenceProject(
            projectID: "origin", name: "P", projectUUID: namespace, rootPath: mesh.worktree)])
        let copy = (mesh.container as NSString).appendingPathComponent("copy")
        try FileManager.default.createDirectory(atPath: copy, withIntermediateDirectories: true)
        try Data("same\n".utf8).write(to: URL(fileURLWithPath: copy).appendingPathComponent("keep.txt"))
        try Data("mine\n".utf8).write(to: URL(fileURLWithPath: copy).appendingPathComponent("local.txt"))
        mesh.standbyDelegate.setCandidates([])
        mesh.standbyDelegate.setProjects([HydrangeaConvergenceProject(
            projectID: "copy", name: "P", projectUUID: UUID(), rootPath: copy,
            sourceNamespaces: [namespace], rootSourceDeviceID: Mesh.ownerID)])

        // Opted out (the default): nothing is followed.
        await mesh.advance(0)
        #expect(await mesh.standby.replica(subject) == nil)

        mesh.standbyDelegate.setFollowsRootLanes(true)
        await mesh.advance(0)
        let replica = try #require(await mesh.standby.replica(subject))
        #expect(replica.cursor != nil)
        #expect(Mesh.files(under: copy) == Mesh.files(under: mesh.worktree))
        // The local file the owner does not have was moved aside, not lost.
        #expect(await mesh.standby.stats.localBackups == 1)
        let backups = Mesh.files(under: replica.stateRoot.appendingPathComponent("backup").path)
        #expect(backups.values.contains(Data("mine\n".utf8)))
        #expect(await mesh.standby.rootLaneLive(namespace, writer: Mesh.ownerID))

        try mesh.write("added.txt", "from the source\n")
        await mesh.advance(2)
        #expect(Mesh.files(under: copy) == Mesh.files(under: mesh.worktree))
    }

    // MARK: - Key generations

    @Test func aFollowerHoldingSeveralGenerationsOpensFramesUnderTheOneTheyName() async throws {
        let older = Mesh.key
        let newer = HydrangeaLaneKey(
            projectKey: try .init(bytes: Data(repeating: 6, count: 32)), generation: 2)
        // The owner seals under generation 1; the standby's newest is 2, and it holds 1 too.
        let mesh = try await Mesh.make(keys: [1: older], standbyKeys: [1: older, 2: newer])
        defer { mesh.cleanup() }
        await mesh.advance(0)
        #expect(await mesh.standbyMatchesOwner())
        try mesh.write("x.txt", "y\n")
        await mesh.advance(2)
        #expect(await mesh.standbyMatchesOwner())
    }

    @Test func theOwnerSealsUnderItsNewestGenerationAndAFollowerWithoutItCannotFollow() async throws {
        let newer = HydrangeaLaneKey(
            projectKey: try .init(bytes: Data(repeating: 6, count: 32)), generation: 2)
        let mesh = try await Mesh.make(keys: [1: Mesh.key, 2: newer], standbyKeys: [1: Mesh.key])
        defer { mesh.cleanup() }
        await mesh.advance(0)
        #expect(await mesh.owner.servedStats(Mesh.subject) != nil)
        #expect(await mesh.standby.replica(Mesh.subject)?.cursor == nil)
        #expect(!(await mesh.standbyMatchesOwner()))
    }

    // MARK: - The summary stamp

    @Test func aSummaryWithoutAStandbyEncodesExactlyAsBefore() throws {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        func summary(_ standby: String?) -> SessionSummary {
            SessionSummary(
                sessionID: Mesh.session, projectID: "p", projectName: "P", backend: .codex,
                status: .running, title: "t", branch: "b", lastSeq: 4, diffStat: nil,
                updatedAt: at, standbyDeviceID: standby)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let plain = SessionSummary(
            sessionID: Mesh.session, projectID: "p", projectName: "P", backend: .codex,
            status: .running, title: "t", branch: "b", lastSeq: 4, diffStat: nil, updatedAt: at)
        #expect(try encoder.encode(summary(nil)) == encoder.encode(plain))
        #expect(!String(decoding: try encoder.encode(summary(nil)), as: UTF8.self)
            .contains("standbyDeviceID"))
        let stamped = try encoder.encode(summary("standby-mac"))
        #expect(String(decoding: stamped, as: UTF8.self).contains("\"standbyDeviceID\":\"standby-mac\""))
        #expect(try JSONDecoder().decode(SessionSummary.self, from: stamped).standbyDeviceID
            == "standby-mac")
    }
}

actor LaneFetchLog {
    private(set) var sessions: [SessionID] = []
    func record(_ id: SessionID) { sessions.append(id) }
}
