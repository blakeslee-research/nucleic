import Foundation
import Testing
import HydrangeaCore
import HydrangeaMesh
import HydrangeaMirror
import HydrangeaNode

@testable import NucleicCore

/// AGENT_RESUSCITATION §12, item 2: manual Resuscitate end to end over real parts, two Macs in one
/// process. Mac A runs a chat with committed, staged, unstaged and untracked work and captures it
/// into a real shard store. A dies. Mac B, a fresh clone of only the default branch, rebuilds the
/// chat from those shards and its transcript mirror through the real AppStore destination half,
/// then claims it. A comes back and steps down: exactly one owner throughout.
@MainActor
@Suite("Resuscitation loopback", .serialized, .isolatedContainerSettings, .localGitTransport)
struct ResuscitationLoopbackTests {
    private let key = try! HydrangeaCrypto.ProjectKey(bytes: Data((0..<32).map { UInt8($0) }))

    private static func makeBackend() -> @Sendable (Session) -> any AgentBackend {
        { session in
            let cwd = session.worktreePath ?? ""
            return ScriptedBackend { e, _ in
                e.emit(.sessionStarted(SessionStarted(
                    backendSessionID: "be", model: "m", cwd: cwd, toolNames: [])))
                e.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
    }

    /// What a user would see of a checkout: status, tip, and the content of every touched file.
    private func fingerprint(_ worktree: String, git: NucleicCore.GitRunner) async throws -> [String] {
        let status = try await git.checked(
            ["status", "--porcelain=v1", "--untracked-files=all"], in: worktree)
        let tip = try await git.checked(["rev-parse", "HEAD"], in: worktree)
        let files = try ["README.md", "committed.txt", "staged.txt", "untracked.txt"].map {
            try String(contentsOfFile: (worktree as NSString).appendingPathComponent($0),
                encoding: .utf8)
        }
        return [status, tip] + files
    }

    @Test func aDeadMacsSessionIsRebuiltHereAndTheReturningOriginalStepsDown() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let git = NucleicCore.GitRunner()
        let base = repo.container as NSString
        let worktrees = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })

        // Mac A: a chat with every kind of work in its checkout.
        let dbA = try GRDBMetadataStore(path: nil)
        let macA = AppStore(
            database: dbA, worktrees: worktrees,
            transcriptsDir: URL(fileURLWithPath: base.appendingPathComponent("a-transcripts")),
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            backendFactory: Self.makeBackend())
        macA.hydrangeaOwnerDeviceIDProvider.install("dev-A")
        let project = try #require(
            await macA.addProject(name: "demo", rootPath: repo.root, defaultBranch: "main"))
        let id = try await macA.createSession(in: project, title: "fix the bug", startRun: false)
        let row = try #require(try await dbA.loadSession(id: id))
        let worktree = try #require(row.worktreePath)
        let branch = try #require(row.branch)
        let baseSHA = try #require(row.baseSHA)
        func write(_ name: String, _ text: String) throws {
            try text.write(
                toFile: (worktree as NSString).appendingPathComponent(name), atomically: true,
                encoding: .utf8)
        }
        try write("committed.txt", "landed on the session branch\n")
        _ = try await git.checked(["add", "committed.txt"], in: worktree)
        _ = try await git.checked(["commit", "-m", "session work"], in: worktree)
        try write("staged.txt", "staged, not committed\n")
        _ = try await git.checked(["add", "staged.txt"], in: worktree)
        try write("README.md", "# test repo, edited and not staged\n")
        try write("untracked.txt", "never added\n")
        let before = try await fingerprint(worktree, git: git)

        // A captures it into the shard store, as its cadence producer would.
        let projectUUID = UUID(uuidString: project.id.rawValue)
            ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue)
        let ref = HydrangeaManifest.ProjectRef(uuid: projectUUID, localOnly: false)
        let shards = HydrangeaShardStore(
            root: URL(fileURLWithPath: base.appendingPathComponent("shards")),
            keyProvider: { [key] _ in key })
        let snapshotter = HydrangeaSnapshotter(store: shards, keyProvider: { [key] _ in key })
        _ = try await snapshotter.snapshotHistory(
            project: ref, sessionID: id.rawValue, repoPath: worktree,
            ref: "refs/heads/\(branch)", baseSHA: baseSHA, originSafeSHA: baseSHA,
            ownerDeviceID: "dev-A", ownerGeneration: 1)
        guard case .snapshotted = try await snapshotter.snapshotWorktree(
            HydrangeaSnapshotter.SessionContext(
                sessionID: id.rawValue, worktreePath: worktree, branch: branch, baseSHA: baseSHA,
                project: ref, ownerDeviceID: "dev-A", ownerGeneration: 1))
        else {
            Issue.record("Mac A's snapshot should land")
            return
        }
        #expect(try await fingerprint(worktree, git: git) == before)  // capture changed nothing

        // A publishes its stamp; B's ledger would have kept this summary when A went silent.
        let published = try #require(await macA.sessionSummaries().first { $0.sessionID == id })
        #expect(published.ownership == .baseline(ownerDeviceID: "dev-A"))
        let candidate = try #require(
            HydrangeaResuscitationCandidate(summary: published, observedAt: Date()))

        // Mac B: a clone holding only main, the same project, and a mirror of A's transcript.
        let repoB = base.appendingPathComponent("repoB")
        _ = try await git.checked(
            ["clone", "--quiet", "--single-branch", "--branch", "main", repo.root, repoB],
            in: repo.container)
        _ = try await git.checked(["config", "user.name", "Mac B"], in: repoB)
        _ = try await git.checked(["config", "user.email", "b@nucleic.invalid"], in: repoB)
        let dbB = try GRDBMetadataStore(path: base.appendingPathComponent("b.sqlite"))
        try await dbB.saveProject(Project(
            id: project.id, name: "demo", rootPath: repoB, defaultBranch: "main"))
        let macB = AppStore(
            database: dbB, worktrees: worktrees,
            transcriptsDir: URL(fileURLWithPath: base.appendingPathComponent("b-transcripts")),
            now: { Date(timeIntervalSince1970: 1_700_000_100) },
            backendFactory: Self.makeBackend())
        macB.hydrangeaOwnerDeviceIDProvider.install("dev-B")
        await macB.loadProjects()
        let mirrorRoot = URL(fileURLWithPath: base.appendingPathComponent("b-mirror"))
        let mirrored = mirrorRoot.appendingPathComponent("dev-A/\(id.rawValue)/transcript.jsonl")
        try FileManager.default.createDirectory(
            at: mirrored.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: URL(fileURLWithPath: row.transcriptPath), to: mirrored)
        let mirror = TranscriptMirrorStore(root: mirrorRoot)

        // A dies; B resuscitates. The environment is AppStore.resuscitateSession's, with the
        // shard restore called directly instead of through a running node.
        let resuscitator = HydrangeaSessionResuscitator(
            localDeviceID: "dev-B",
            persistence: SessionMetadataTransferPersistence(dbB),
            ownership: SessionMetadataOwnershipPersistence(dbB, localDeviceID: "dev-B"),
            delegate: macB,
            environment: HydrangeaResuscitationEnvironment(
                confirmOwnerGone: { _ in .hostAbsent },
                mirroredTranscript: { id in
                    guard let url = await mirror.url(id) else { return nil }
                    return (url, await mirror.heldSeq(id))
                },
                projectUUID: { _ in projectUUID },
                restoreWorktree: { [key] root, uuid, sessionID, at in
                    .restored(try await HydrangeaRestore(
                        store: shards, keyProvider: { _ in key }
                    ).materializeWorktree(
                        projectRepoPath: root.path, projectUUID: uuid,
                        sessionID: sessionID.rawValue, at: at.path))
                },
                restoreFromRemote: { _, _, _ in nil },
                restoreNativeTranscript: { _, _, _ in nil }))
        let activation = try await resuscitator.resuscitate(candidate)

        // B holds the code byte for byte, including the uncommitted work.
        let restored = activation.manifest.worktree.path.path
        #expect(restored != worktree)
        #expect(try await fingerprint(restored, git: git) == before)
        #expect(activation.manifest.effectiveBackendSessionID == nil)  // fresh context

        // B owns it one generation up, runs it, and says so on the wire.
        #expect(
            try await dbB.sessionOwnership(id: id, localDeviceID: "dev-B")
                == SessionOwnership(ownerDeviceID: "dev-B", generation: 2))
        let fromB = try #require(await macB.sessionSummaries().first { $0.sessionID == id })
        #expect(fromB.ownership == SessionOwnership(ownerDeviceID: "dev-B", generation: 2))
        #expect(fromB.movedTo == nil && !fromB.archived)
        #expect(await macB.snapshot(id, sinceSeq: nil) != nil)

        // A comes back, sees B's stamp, and steps down.
        var presenceB = PeerClient.PeerPresence(
            deviceID: "dev-B", label: "Mac B", kind: .mac, connected: true,
            canAcknowledgeDispatch: true)
        presenceB.sessions = [fromB]
        await macA.observeSessionOwnership(in: [presenceB])
        #expect(await macA.snapshot(id, sinceSeq: nil) == nil)
        #expect(try await dbA.loadSession(id: id)?.movedToDeviceID == "dev-B")
        #expect(
            try await dbA.sessionOwnership(id: id, localDeviceID: "dev-A")
                == SessionOwnership(ownerDeviceID: "dev-B", generation: 2))
        #expect(await macA.sessionSummaries().first { $0.sessionID == id }?.ownership == nil)
    }
}
