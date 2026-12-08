import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// HYDRANGEA_MATERIALIZATION §10.3, portable half: the identity rules a request must satisfy
/// before a byte moves, the ref-install ladder, the acquisition/start digests a durable journal
/// is keyed on, generation-aware custody reads, and one end-to-end acquisition that proves a
/// pinned project reproduces into a repository that never saw the origin.
///
/// Everything here is hermetic — one temp root per test, no network, no Keychain.
@Suite("Hydrangea project materialization", .serialized, .localGitTransport)
struct HydrangeaProjectMaterializationTests {
    private let projectUUID = UUID(uuidString: "0AC0FFEE-1234-4567-89AB-CDEF01234567")!

    // MARK: - Fixture

    private struct Fixture {
        let git = GitRunner()
        let root: URL
        var repo: String { root.appendingPathComponent("repo").path }
        var destination: String { root.appendingPathComponent("destination").path }
        var hydrangeaRoot: URL { root.appendingPathComponent("hydrangea-root") }

        @discardableResult
        func sh(_ args: [String], in path: String) async throws -> String {
            try await git.checked(args, in: path)
        }

        func write(_ name: String, _ contents: String, in dir: String) throws {
            try Data(contents.utf8).write(
                to: URL(fileURLWithPath: dir).appendingPathComponent(name))
        }
    }

    private func makeFixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-materialize-\(UUID().uuidString)", isDirectory: true)
        let f = Fixture(root: root)
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: f.repo), withIntermediateDirectories: true)
        try await f.sh(["init", "-b", "main"], in: f.repo)
        try await f.sh(["config", "user.name", "Fixture"], in: f.repo)
        try await f.sh(["config", "user.email", "fixture@test.local"], in: f.repo)
        // A throwaway fixture repo must not inherit the developer's commit signing.
        try await f.sh(["config", "commit.gpgsign", "false"], in: f.repo)
        try await f.sh(["config", "tag.gpgsign", "false"], in: f.repo)
        try f.write("README.md", "hydrangea materialization fixture\n", in: f.repo)
        try await f.sh(["add", "-A"], in: f.repo)
        try await f.sh(["commit", "--allow-empty", "-m", "init"], in: f.repo)
        return f
    }

    @MainActor
    private func makeService(_ f: Fixture) -> HydrangeaService {
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: f.hydrangeaRoot, ownerDeviceID: { "host-A" })
        service.projectMutationFence = HydrangeaProjectMutationFence()
        // A coordinator is required (materialization acquires through it) but no peer may be
        // reached: every closure this suite applies is already local, which is exactly the
        // "origin unreachable, content already held" case a retried acquisition lands in.
        service.activateReplication(
            transport: .init(
                fetchHeads: { _, _ in nil },
                fetchManifests: { _, _, _ in [:] },
                fetchShards: { _, _, _ in [:] }))
        return service
    }

    private func makeProject(
        _ f: Fixture, uuid: UUID? = nil
    ) -> HydrangeaService.ProjectInput {
        HydrangeaService.ProjectInput(
            uuid: uuid ?? projectUUID, displayName: "Test Project", rootPath: f.repo,
            defaultBranch: "main")
    }

    /// The origin's descriptor. Its `projectID` spells the pinned UUID, which is what §5.3 has a
    /// fresh destination adopt so the locally derived UUID equals `pin.projectUUID`.
    private func makeDescriptor(
        destination: ProjectID? = nil, projectUUID: UUID? = nil
    ) -> ProjectDescriptor {
        let projectUUID = projectUUID ?? self.projectUUID
        return ProjectDescriptor(
            projectID: destination ?? ProjectID(rawValue: projectUUID.uuidString),
            name: "Test Project", rootCommitSHA: nil, normalizedRemote: nil,
            defaultBranch: "main")
    }

    private func pinnedHead(
        _ stream: HydrangeaStreamKind, writer: String = "host-A", manifest: String = "m-1",
        generation: UInt64? = nil, uuid: UUID? = nil
    ) -> HydrangeaPinnedHead {
        HydrangeaPinnedHead(
            projectUUID: uuid ?? projectUUID, stream: stream, writerDeviceID: writer,
            manifestID: manifest, ownerGeneration: 1, snapshotSeq: 1, keyGeneration: generation)
    }

    private static let tipA = "1111111111111111111111111111111111111111"
    private static let tipB = "2222222222222222222222222222222222222222"

    private func makePin(
        history: HydrangeaPinnedHead? = nil, root: HydrangeaPinnedHead? = nil,
        branches: [HydrangeaPinnedBranch]? = nil, headBranch: String = "main",
        headTip: String = tipA, source: String = "host-A"
    ) -> HydrangeaMaterializationPin {
        HydrangeaMaterializationPin(
            sourceDeviceID: source, projectUUID: projectUUID,
            history: history ?? pinnedHead(.history, manifest: "history-1"),
            rootCheckout: root ?? pinnedHead(.worktreeSnapshot, manifest: "root-1"),
            branches: branches ?? [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: headTip)],
            headBranch: headBranch, headTipSHA: headTip)
    }

    private func makeRequest(
        pin: HydrangeaMaterializationPin? = nil, descriptor: ProjectDescriptor? = nil,
        requestID: String = "acq-1", source: String = "host-A", path: String = "/tmp/unused"
    ) -> HydrangeaProjectMaterializationRequest {
        let descriptor = descriptor ?? makeDescriptor()
        return HydrangeaProjectMaterializationRequest.unsafeForTesting(
            sourceDeviceID: source, acquisitionRequestID: requestID, project: descriptor,
            pin: pin ?? makePin(), destinationProjectID: descriptor.projectID,
            repositoryPath: path, repositoryAlreadyExists: false, sourceCandidates: [])
    }

    // MARK: - Journal ladder

    // MARK: - Naming

    // MARK: - Ref install ladder (§5.6)

    /// Create, leave alone, fast-forward, preserve — and never a force or a delete. The command
    /// each decision emits is the assertion that matters: `update-ref --stdin` is where the
    /// destination's existing work would be lost.
    @Test func theRefLadderNeverForcesAndNeverDeletes() {
        let local = "3333333333333333333333333333333333333333"
        let pin = makePin(branches: [
            HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: Self.tipA),
            HydrangeaPinnedBranch(ref: "refs/heads/kept", tipSHA: Self.tipA),
            HydrangeaPinnedBranch(ref: "refs/heads/behind", tipSHA: Self.tipA),
            HydrangeaPinnedBranch(ref: "refs/heads/mine", tipSHA: Self.tipB),
            // A duplicate ref must be planned once, or the transaction contradicts itself.
            HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: Self.tipB),
        ])
        let decisions = HydrangeaRefInstallPlanner.plan(
            pin: pin, acquisitionRequestID: "acq-1",
            localState: [
                "refs/heads/kept": .atPinnedTip,
                "refs/heads/behind": .behindPinnedTip(local: local),
                "refs/heads/mine": .divergent(local: local),
            ])
        #expect(decisions.count == 4)
        #expect(decisions[0] == .create(ref: "refs/heads/main", tip: Self.tipA))
        #expect(decisions[1] == .leaveAlone(ref: "refs/heads/kept"))
        #expect(
            decisions[2] == .fastForward(ref: "refs/heads/behind", from: local, tip: Self.tipA))
        #expect(
            decisions[3]
                == .preserveDivergent(
                    ref: "refs/heads/mine",
                    hiddenRef: HydrangeaMaterializationNaming.hiddenRef(
                        acquisitionRequestID: "acq-1", branch: "mine"),
                    tip: Self.tipB))

        let commands = decisions.compactMap(\.updateRefCommand)
        // Leaving a ref alone emits nothing at all.
        #expect(commands.count == 3)
        let joined = commands.joined()
        #expect(!joined.contains("delete"))
        // Every write is a compare-and-swap. In `-z` mode an empty old value means "must not
        // exist", so a create still cannot clobber a ref that appeared underneath us, and a
        // fast-forward names the exact local SHA it expects to move off. Nothing lands
        // unconditionally.
        #expect(commands.allSatisfy { $0.hasPrefix("update ") })
        #expect(commands[0] == "update refs/heads/main\u{0}\(Self.tipA)\u{0}\u{0}")
        #expect(commands[1] == "update refs/heads/behind\u{0}\(Self.tipA)\u{0}\(local)\u{0}")
        #expect(commands[2].contains("refs/nucleic/materialized/"))
        #expect(commands[2].hasSuffix("\u{0}\u{0}"))
        // The divergent local branch is never mentioned as a write target.
        #expect(!commands[2].contains(" refs/heads/mine"))
    }

    // MARK: - Identity (§5.2)

    /// A pin the destination cannot prove is a pin it must not half-apply. Each of these is
    /// decidable from the request alone, before any network or disk cost is paid.
    @Test func structuralValidationRefusesEveryUnprovablePin() throws {
        // Baseline: the well-formed request validates.
        #expect(throws: Never.self) {
            try HydrangeaProjectMaterializer.validateStructure(makeRequest())
        }

        func expectError(
            _ expected: HydrangeaMaterializationError,
            _ request: HydrangeaProjectMaterializationRequest
        ) {
            #expect(throws: expected) {
                try HydrangeaProjectMaterializer.validateStructure(request)
            }
        }

        // The destination's derived UUID must equal the pinned UUID, or the project row and the
        // shard namespace would name different projects.
        expectError(
            .identityConflict("pin project UUID does not derive from the origin project ID"),
            makeRequest(descriptor: makeDescriptor(destination: ProjectID(rawValue: "not-a-uuid"))))
        // One writer, both lanes: the applied marker records exactly one.
        expectError(
            .malformedPin("the pinned lanes name different writers"),
            makeRequest(
                pin: makePin(root: pinnedHead(.worktreeSnapshot, writer: "host-B"))))
        // The lanes are the two project-content lanes, in their assigned roles.
        expectError(
            .malformedPin("the pin's two lanes are not history and root checkout"),
            makeRequest(pin: makePin(history: pinnedHead(.worktreeSnapshot))))
        expectError(
            .malformedPin("a pinned lane names a different project"),
            makeRequest(
                pin: makePin(
                    root: pinnedHead(.worktreeSnapshot, uuid: UUID()))))
        expectError(
            .malformedPin("a pinned lane names no manifest"),
            makeRequest(pin: makePin(history: pinnedHead(.history, manifest: ""))))
        expectError(
            .malformedPin("the pin promises no branch"), makeRequest(pin: makePin(branches: [])))
        expectError(
            .malformedPin("the pin names no source device"),
            makeRequest(pin: makePin(source: "")))
        // A promised ref must be a branch, and a promised tip must be an object ID — both reach
        // a command line.
        expectError(
            .invalidRefName("refs/tags/v1"),
            makeRequest(
                pin: makePin(branches: [
                    HydrangeaPinnedBranch(ref: "refs/tags/v1", tipSHA: Self.tipA)
                ])))
        expectError(
            .invalidObjectID("HEAD"),
            makeRequest(
                pin: makePin(branches: [
                    HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: "HEAD")
                ])))
        expectError(
            .invalidObjectID("--all"),
            makeRequest(pin: makePin(headTip: "--all")))
        // An acquisition is journalled under an authenticated source and a request ID; neither
        // may be empty or two different requests would share one row.
        expectError(
            .identityConflict("an acquisition needs an authenticated source and a request ID"),
            makeRequest(requestID: ""))
        expectError(
            .identityConflict("an acquisition needs an authenticated source and a request ID"),
            makeRequest(source: ""))
    }

    // MARK: - Custody (§5.4)

    /// Generation-aware reads, and the one thing this path may never do: mint a key for a project
    /// this device does not own. A destination that cannot read a generation has to say so.
    @Test func custodyReadsAGenerationAndNeverMintsOne() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-custody-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let custody = HydrangeaKeyCustody.unsafeUnlatchedForTesting(root: root)
        let foreign = UUID()

        // No key on disk, no escrow: every generation is unreadable. Custody creates and opens the
        // owner-only directory during initialization to establish its physical coordinator ID.
        #expect(custody.key(for: foreign) == nil)
        #expect(custody.key(for: foreign, generation: 2) == nil)
        #expect((try FileManager.default.contentsOfDirectory(
            atPath: root.appendingPathComponent("keys").path)).isEmpty)

        // Generation 1 keeps the pre-rotation filename exactly — a rotation-aware reader must
        // still find a key an older build wrote.
        let owned = UUID()
        let gen1 = try custody.ensureKey(for: owned)
        let keysDir = root.appendingPathComponent("keys", isDirectory: true)
        #expect(
            FileManager.default.fileExists(
                atPath: keysDir.appendingPathComponent("\(owned.uuidString).key").path))
        #expect(custody.key(for: owned, generation: 1) == gen1)
        // 0 and "absent" both mean generation 1.
        #expect(custody.key(for: owned, generation: 0) == gen1)
        #expect(HydrangeaMaterializationNaming.normalizedKeyGeneration(nil) == 1)
        #expect(HydrangeaMaterializationNaming.normalizedKeyGeneration(0) == 1)
        #expect(HydrangeaMaterializationNaming.normalizedKeyGeneration(7) == 7)
        // A generation this device never received stays unreadable rather than being invented.
        #expect(custody.key(for: owned, generation: 2) == nil)

        // A second generation lands beside the first without disturbing it.
        let gen2 = HydrangeaCrypto.ProjectKey.random()
        custody.bindGenerationAware(
            escrow: nil,
            recover: { uuid, generation in
                uuid == owned && generation == 2 ? gen2 : nil
            })
        #expect(custody.key(for: owned, generation: 2) == gen2)
        #expect(custody.key(for: owned, generation: 1) == gen1)
        #expect(
            FileManager.default.fileExists(
                atPath: keysDir.appendingPathComponent("\(owned.uuidString).g2.key").path))
        // Still nothing for the foreign project: generation-aware recovery is a read, not a mint.
        #expect(custody.key(for: foreign, generation: 2) == nil)
    }

    // MARK: - End to end (§5.5–§5.7)

    /// The whole point of slice 3: a pinned project reproduces into a repository that was never
    /// cloned from anywhere, the promised refs land, `HEAD` sits on the pinned branch at the
    /// pinned tip, and the applied marker the destination writes verifies against Git afterwards.
    @MainActor
    @Test func aPinnedProjectMaterializesIntoAFreshRepositoryAndVerifies() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = makeProject(f)
        try await f.sh(["switch", "--quiet", "-c", "feature"], in: f.repo)
        try f.write("feature.txt", "work that only exists on feature\n", in: f.repo)
        try await f.sh(["add", "-A"], in: f.repo)
        try await f.sh(["commit", "--allow-empty", "-m", "feature work"], in: f.repo)
        // Unstaged and staged changes both: the root checkout is what a redirty replays.
        try f.write("dirty.txt", "uncommitted\n", in: f.repo)
        await service.tick(sessions: [], projects: [project])
        let pin = try await service.captureProjectForDispatch(project)

        let destinationID = ProjectID(rawValue: projectUUID.uuidString)
        let request = HydrangeaProjectMaterializationRequest.unsafeForTesting(
            sourceDeviceID: "host-A", acquisitionRequestID: "acq-e2e",
            project: makeDescriptor(), pin: pin, destinationProjectID: destinationID,
            repositoryPath: f.destination, repositoryAlreadyExists: false, sourceCandidates: [])

        var phases: [HydrangeaAcquisitionJournalPhase] = []
        let recorder = PhaseRecorder()
        let materialized = try await service.materializeProject(request) { phase in
            await recorder.append(phase)
        }
        phases = await recorder.phases

        // The two phases this layer can honestly observe, in order.
        #expect(phases == [.staging, .objectsVerified])
        #expect(materialized.projectID == destinationID)
        #expect(materialized.verifiedRepositoryPath == f.destination)
        #expect(materialized.appliedPin.sourceProjectUUID == projectUUID)
        #expect(materialized.appliedPin.writerDeviceID == "host-A")
        #expect(materialized.appliedPin.historyManifestID == pin.history.manifestID)
        #expect(materialized.appliedPin.rootCheckoutManifestID == pin.rootCheckout.manifestID)
        #expect(materialized.objects.branchTipSHA == pin.headTipSHA)

        // Every promised branch resolves, with its whole object graph present, in a repository
        // that has no remote to fetch the rest from.
        #expect(try await f.sh(["remote"], in: f.destination).isEmpty)
        for branch in pin.branches {
            let resolved = try await f.sh(
                ["rev-parse", "--verify", "\(branch.ref)^{commit}"], in: f.destination)
            #expect(resolved == branch.tipSHA)
        }
        let traversal = try await f.sh(
            ["rev-list", "--objects", "--no-object-names", "--missing=print"]
                + pin.branches.map(\.tipSHA), in: f.destination)
        #expect(!traversal.contains("?"))
        // HEAD is the pinned branch at the pinned tip, checked out clean.
        #expect(
            try await f.sh(["symbolic-ref", "--short", "HEAD"], in: f.destination)
                == pin.headBranch)
        #expect(try await f.sh(["rev-parse", "HEAD"], in: f.destination) == pin.headTipSHA)

        // The marker the destination is about to persist verifies against Git right now…
        let verification = try await service.verifyAppliedPin(
            pin, projectID: destinationID, repositoryPath: f.destination)
        #expect(verification.appliedPin == materialized.appliedPin)
        #expect(verification.objects == materialized.objects)
        #expect(verification.commonGitDirectory == materialized.commonGitDirectory)

        // …and the pinned dirt replays onto a worktree cut from the pinned tip.
        let worktree = f.root.appendingPathComponent("wt-prepared").path
        try await f.sh(
            ["worktree", "add", "--detach", worktree, pin.headTipSHA], in: f.destination)
        try await service.redirtyMaterializedWorktree(pin, at: worktree)
        let status = try await f.sh(
            ["status", "--porcelain=v2", "--no-renames", "--untracked-files=all"], in: worktree)
        #expect(status.contains("dirty.txt"))
    }

    /// A generation this device cannot read is refused before any bandwidth is spent, and the
    /// destination directory is left exactly as it was found.
    @MainActor
    @Test func anUnreadableKeyGenerationIsRefusedBeforeAnythingIsWritten() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = makeProject(f)
        await service.tick(sessions: [], projects: [project])
        let held = try await service.captureProjectForDispatch(project)
        // The same pin, claiming a generation this device never received.
        let rotated = HydrangeaMaterializationPin(
            sourceDeviceID: held.sourceDeviceID, projectUUID: held.projectUUID,
            history: HydrangeaPinnedHead(
                projectUUID: held.history.projectUUID, stream: .history,
                writerDeviceID: held.history.writerDeviceID, manifestID: held.history.manifestID,
                ownerGeneration: held.history.ownerGeneration,
                snapshotSeq: held.history.snapshotSeq, keyGeneration: 4),
            rootCheckout: held.rootCheckout, branches: held.branches,
            headBranch: held.headBranch, headTipSHA: held.headTipSHA)

        await #expect(
            throws: HydrangeaMaterializationError.keyGenerationUnavailable(
                projectUUID: projectUUID, generation: 4)
        ) {
            try await service.materializeProject(
                HydrangeaProjectMaterializationRequest.unsafeForTesting(
                    sourceDeviceID: "host-A", acquisitionRequestID: "acq-rot",
                    project: makeDescriptor(), pin: rotated,
                    destinationProjectID: ProjectID(rawValue: projectUUID.uuidString),
                    repositoryPath: f.destination, repositoryAlreadyExists: false,
                    sourceCandidates: []))
        }
        #expect(!FileManager.default.fileExists(atPath: f.destination))
    }

    /// An acquisition no holder can complete fails as incomplete rather than producing a
    /// repository with a plausible-looking subset of the pinned history.
    @MainActor
    @Test func anUnreachableClosureFailsRatherThanProducingAPartialRepository() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = makeProject(f)
        await service.tick(sessions: [], projects: [project])
        let held = try await service.captureProjectForDispatch(project)
        // A manifest nobody holds, on a lane nobody can serve.
        let missing = HydrangeaMaterializationPin(
            sourceDeviceID: held.sourceDeviceID, projectUUID: held.projectUUID,
            history: HydrangeaPinnedHead(
                projectUUID: held.history.projectUUID, stream: .history,
                writerDeviceID: held.history.writerDeviceID,
                manifestID: "0000000000000000000000000000000000000000000000000000000000000000",
                ownerGeneration: held.history.ownerGeneration,
                snapshotSeq: held.history.snapshotSeq + 9, keyGeneration: nil),
            rootCheckout: held.rootCheckout, branches: held.branches,
            headBranch: held.headBranch, headTipSHA: held.headTipSHA)

        await #expect(throws: (any Error).self) {
            try await service.materializeProject(
                HydrangeaProjectMaterializationRequest.unsafeForTesting(
                    sourceDeviceID: "host-A", acquisitionRequestID: "acq-missing",
                    project: makeDescriptor(), pin: missing,
                    destinationProjectID: ProjectID(rawValue: projectUUID.uuidString),
                    repositoryPath: f.destination, repositoryAlreadyExists: false,
                    sourceCandidates: []))
        }
        // Nothing was promised on the way out: the destination never gained a branch from a
        // closure that was never acquired.
        let refs = try? await f.sh(["for-each-ref", "--format=%(refname)"], in: f.destination)
        #expect(refs?.isEmpty != false)
    }

}

/// Ordered phase capture for an `async` progress callback.
private actor PhaseRecorder {
    private(set) var phases: [HydrangeaAcquisitionJournalPhase] = []
    func append(_ phase: HydrangeaAcquisitionJournalPhase) { phases.append(phase) }
}
