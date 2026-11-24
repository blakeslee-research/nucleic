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

    @Test("production requests retain their required admission lease")
    func productionRequestRetainsRequiredAdmissionLease() throws {
        let lease = HydrangeaProjectMaterializationLease()
        let descriptor = makeDescriptor()
        let request = HydrangeaProjectMaterializationRequest(
            sourceDeviceID: "host-A", acquisitionRequestID: "leased", project: descriptor,
            pin: makePin(), destinationProjectID: descriptor.projectID,
            repositoryPath: "/tmp/unused", repositoryAlreadyExists: false,
            sourceCandidates: [], materializationLease: lease)
        try request.materializationLease.checkpoint()
        lease.invalidate()
        #expect(throws: HydrangeaProjectMaterializationAdmissionError.gateClosed) {
            try request.materializationLease.checkpoint()
        }
        try makeRequest().materializationLease.checkpoint()
    }

    // MARK: - Journal ladder

    /// The journal is a ladder, not a log: a crash that replays an earlier phase must not be able
    /// to walk the record backwards, and a terminal phase is the end of it.
    @Test func journalPhasesOnlyEverAdvance() {
        let ladder: [HydrangeaAcquisitionJournalPhase] = [
            .staging, .objectsVerified, .destinationReserved, .renamed, .registered,
        ]
        for (index, phase) in ladder.enumerated() {
            for (laterIndex, later) in ladder.enumerated() where laterIndex > index {
                #expect(phase.canAdvance(to: later))
                #expect(!later.canAdvance(to: phase))
            }
            #expect(!phase.canAdvance(to: phase))
            // Anything not yet terminal may still fail.
            #expect(phase.canAdvance(to: .failed) == !phase.isTerminal)
        }
        #expect(HydrangeaAcquisitionJournalPhase.registered.isTerminal)
        #expect(HydrangeaAcquisitionJournalPhase.failed.isTerminal)
        #expect(!HydrangeaAcquisitionJournalPhase.renamed.isTerminal)
        for phase in ladder where !phase.isTerminal {
            #expect(!HydrangeaAcquisitionJournalPhase.failed.canAdvance(to: phase))
            #expect(!HydrangeaAcquisitionJournalPhase.registered.canAdvance(to: phase))
        }
        // The wire spellings are frozen: a stored journal row outlives the process that wrote it.
        #expect(
            ladder.map(\.rawValue) + ["failed"] == [
                "staging", "objectsVerified", "destinationReserved", "renamed", "registered",
                "failed",
            ])
    }

    // MARK: - Naming

    /// Two different `(device, request)` pairs that concatenate to the same string must not share
    /// a staging directory — one acquisition would clean up the other's half-applied repository.
    @Test func stagingNamesCannotCollideAcrossSources() {
        let ab_c = HydrangeaMaterializationNaming.stagingDirectoryName(
            sourceDeviceID: "ab", acquisitionRequestID: "c")
        let a_bc = HydrangeaMaterializationNaming.stagingDirectoryName(
            sourceDeviceID: "a", acquisitionRequestID: "bc")
        #expect(ab_c != a_bc)
        #expect(
            ab_c
                == HydrangeaMaterializationNaming.stagingDirectoryName(
                    sourceDeviceID: "ab", acquisitionRequestID: "c"))
    }

    /// The acquisition digest is what makes a retried request the *same* request. Every field
    /// that changes what would be produced has to change it, or a replay would return a project
    /// built from a different pin under the same journal key.
    @Test func theAcquisitionDigestBindsEveryIdentityField() {
        let pin = makePin()
        let descriptor = makeDescriptor()
        func digest(
            source: String = "host-A", projectID: ProjectID? = nil, root: String? = nil,
            remote: String? = nil, branch: String = "main",
            pin: HydrangeaMaterializationPin? = nil,
            acquisition: HydrangeaProjectAcquisition = .materialized
        ) -> String {
            HydrangeaMaterializationNaming.acquisitionRequestDigest(
                sourceDeviceID: source, originProjectID: projectID ?? descriptor.projectID,
                projectUUID: projectUUID, rootCommitSHA: root, normalizedRemote: remote,
                defaultBranch: branch, pin: pin ?? makePin(), acquisition: acquisition)
        }
        let base = digest()
        #expect(base == digest())  // deterministic
        #expect(base != digest(source: "host-B"))
        #expect(base != digest(projectID: ProjectID(rawValue: "other")))
        #expect(base != digest(root: Self.tipA))
        #expect(base != digest(remote: "github.com/x/y"))
        #expect(base != digest(branch: "trunk"))
        #expect(base != digest(acquisition: .cloned))
        #expect(base != digest(pin: makePin(headTip: Self.tipB)))
        #expect(base != digest(pin: makePin(headBranch: "trunk")))
        #expect(
            base
                != digest(
                    pin: makePin(history: pinnedHead(.history, manifest: "history-2"))))
        #expect(
            base
                != digest(
                    pin: makePin(root: pinnedHead(.worktreeSnapshot, manifest: "root-2"))))
        // A rotation is a different acquisition even at the same manifest: the destination needs
        // a different key to open it.
        #expect(
            base
                != digest(
                    pin: makePin(
                        root: pinnedHead(.worktreeSnapshot, manifest: "root-1", generation: 2))))
        // …but generation 1 and "absent" are the same generation, so they must digest alike.
        #expect(
            base
                == digest(
                    pin: makePin(
                        history: pinnedHead(.history, manifest: "history-1", generation: 1),
                        root: pinnedHead(.worktreeSnapshot, manifest: "root-1", generation: 1))))
        #expect(pin == makePin())
    }

    /// Same rule for the start receipt: a retried dispatch must be refused as a duplicate only
    /// when it really is the same start.
    @Test func theStartDigestBindsEveryIdentityField() {
        func digest(
            source: String = "host-A", intent: String = "intent-1",
            project: String = "project-1", message: String = "hello", model: String? = "opus",
            pin: HydrangeaMaterializationPin? = nil
        ) -> String {
            HydrangeaMaterializationNaming.startRequestDigest(
                sourceDeviceID: source, dispatchIntentID: intent,
                projectID: ProjectID(rawValue: project), message: message, model: model, pin: pin)
        }
        let base = digest(pin: makePin())
        #expect(base == digest(pin: makePin()))
        #expect(base != digest(source: "host-B", pin: makePin()))
        #expect(base != digest(intent: "intent-2", pin: makePin()))
        #expect(base != digest(project: "project-2", pin: makePin()))
        #expect(base != digest(message: "hello ", pin: makePin()))
        #expect(base != digest(model: nil, pin: makePin()))
        #expect(base != digest(pin: makePin(headTip: Self.tipB)))
        // A pinned start and an unpinned one are never the same request, even field for field.
        #expect(base != digest(pin: nil))
    }

    /// The hidden namespace is attacker-facing: an incoming branch name reaches it verbatim.
    @Test func hiddenRefsEscapeEveryUnsafeByte() {
        #expect(HydrangeaMaterializationNaming.hiddenRefPrefix == "refs/nucleic/materialized/")
        let ref = HydrangeaMaterializationNaming.hiddenRef(
            acquisitionRequestID: "acq/1", branch: "../../../etc/passwd")
        #expect(ref.hasPrefix("refs/nucleic/materialized/"))
        let tail = ref.dropFirst("refs/nucleic/materialized/".count)
        // Exactly one separator: the request component and the branch component.
        #expect(tail.filter { $0 == "/" }.count == 1)
        #expect(!ref.contains(".."))
        #expect(!ref.contains(" "))
        #expect(HydrangeaMaterializationNaming.escapedRefComponent("-lead") == "_-lead")
        #expect(HydrangeaMaterializationNaming.escapedRefComponent("") == "_")
        #expect(HydrangeaMaterializationNaming.escapedRefComponent("ok_9-A") == "ok_9-A")
        // Escaping is injective enough that two distinct branches cannot share a hidden ref.
        #expect(
            HydrangeaMaterializationNaming.escapedRefComponent("a/b")
                != HydrangeaMaterializationNaming.escapedRefComponent("a-b"))
    }

    @Test func objectIDsAreFortyOrSixtyFourLowercaseHex() {
        #expect(HydrangeaMaterializationNaming.isObjectID(Self.tipA))
        #expect(HydrangeaMaterializationNaming.isObjectID(String(repeating: "a", count: 64)))
        #expect(!HydrangeaMaterializationNaming.isObjectID(String(repeating: "A", count: 40)))
        #expect(!HydrangeaMaterializationNaming.isObjectID(String(repeating: "a", count: 39)))
        #expect(!HydrangeaMaterializationNaming.isObjectID("HEAD"))
        #expect(!HydrangeaMaterializationNaming.isObjectID(""))
        #expect(HydrangeaMaterializationNaming.shortBranch(fromRef: "refs/heads/main") == "main")
        #expect(HydrangeaMaterializationNaming.shortBranch(fromRef: "refs/tags/v1") == nil)
        #expect(HydrangeaMaterializationNaming.shortBranch(fromRef: "refs/heads/") == nil)
    }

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

    @Test func aFailedStagedHeadCommitDiscardsTheUnpublishedTail() async {
        let staging = HydrangeaStagedHeads()
        staging.stage([HydrangeaHead(
            key: HydrangeaStreamKey(
                projectUUID: projectUUID, stream: .history, sessionID: nil),
            manifestID: "history-1", ownerGeneration: 1, snapshotSeq: 1,
            ownerDeviceID: "host-A")])
        #expect(staging.pending.count == 1)

        await #expect(throws: HydrangeaMaterializationError.refInstallFailed("commit failed")) {
            try await HydrangeaProjectMaterializer.commitStagedHeads(staging) {
                throw HydrangeaMaterializationError.refInstallFailed("commit failed")
            }
        }
        #expect(staging.pending.isEmpty)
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

    @MainActor
    @Test func materializationOriginUsesReceiverNormalizedScpURL() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        await service.tick(sessions: [], projects: [makeProject(f)])
        let pin = try await service.captureProjectForDispatch(makeProject(f))
        let descriptor = ProjectDescriptor(
            projectID: ProjectID(rawValue: projectUUID.uuidString), name: "Test Project",
            rootCommitSHA: nil, normalizedRemote: nil, defaultBranch: "main",
            cloneURL: "forge.example:team/repo.git")
        let request = makeRequest(
            pin: pin, descriptor: descriptor, requestID: "acq-receiver-origin",
            path: f.destination)

        _ = try await service.materializeProject(request)

        #expect(try await f.sh(["remote", "get-url", "origin"], in: f.destination)
            == "git@forge.example:team/repo.git")
    }

    /// h3-sdk-int-3 (the supervisor's decision: a remote's URL is read under the profile): materialization's check for
    /// an existing `origin` (`ensureRepository`, `remote get-url origin`) does not take a remote the destination's config
    /// only INCLUDES (here from a file defining `remote.origin.url` with made-up credentials, planted in a destination
    /// that already holds a `.git`): it sees no remote and configures the descriptor's, in the repository's own config.
    /// Fails on the code before (`remote get-url` was inert, so plain git saw the included URL and no origin was added).
    @MainActor
    @Test func materializationNeverTakesAnIncludedOriginForItsOwn() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        await service.tick(sessions: [], projects: [makeProject(f)])
        let pin = try await service.captureProjectForDispatch(makeProject(f))
        try FileManager.default.createDirectory(atPath: f.destination, withIntermediateDirectories: true)
        try await f.sh(["init", "-b", "main"], in: f.destination)
        let included = f.root.appendingPathComponent("other-config").path
        try f.write(
            "other-config",
            "[remote \"origin\"]\n\turl = https://made-up-user:made-up-token@forge.included.test/other/repo.git\n",
            in: f.root.path)
        let config = f.destination + "/.git/config"
        let own = try String(contentsOfFile: config, encoding: .utf8)
        try Data((own + "[include]\n\tpath = \(included)\n").utf8).write(to: URL(fileURLWithPath: config))
        let descriptor = ProjectDescriptor(
            projectID: ProjectID(rawValue: projectUUID.uuidString), name: "Test Project",
            rootCommitSHA: nil, normalizedRemote: nil, defaultBranch: "main",
            cloneURL: "forge.example:team/repo.git")
        let request = makeRequest(
            pin: pin, descriptor: descriptor, requestID: "acq-included-origin", path: f.destination)

        _ = try await service.materializeProject(request)

        #expect(try await f.sh(["remote", "get-url", "origin"], in: f.destination) == "git@forge.example:team/repo.git")
        let ownOrigin = try await f.sh(["config", "--file", config, "--get-all", "remote.origin.url"], in: f.root.path)
        #expect(ownOrigin == "git@forge.example:team/repo.git")
    }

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

    /// The engine's back-fill stages reach the request's observer, in order, and the observer is
    /// advisory: two requests that differ only by it are the same request.
    @MainActor
    @Test func backfillProgressReachesTheRequestsObserver() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = makeProject(f)
        await service.tick(sessions: [], projects: [project])
        let pin = try await service.captureProjectForDispatch(project)

        let seen = BackfillProgressRecorder()
        let destinationID = ProjectID(rawValue: projectUUID.uuidString)
        let lease = HydrangeaProjectMaterializationLease()
        func request(observer: (@Sendable (HydrangeaBackfillProgress) -> Void)?)
            -> HydrangeaProjectMaterializationRequest
        {
            HydrangeaProjectMaterializationRequest(
                sourceDeviceID: "host-A", acquisitionRequestID: "acq-progress",
                project: makeDescriptor(), pin: pin, destinationProjectID: destinationID,
                repositoryPath: f.destination, repositoryAlreadyExists: false,
                sourceCandidates: [], materializationLease: lease, backfillProgress: observer)
        }
        let observed = request(observer: { seen.append($0) })
        #expect(observed == request(observer: nil))

        _ = try await service.materializeProject(observed) { _ in }

        let stages = seen.values
        #expect(stages.first == .discoveringHeads)
        #expect(stages.contains(.materializing))
        // The last word is the apply; nothing reports after it.
        #expect(stages.last == .materializing)
    }

    /// Re-running the same acquisition against the repository it already produced is a no-op that
    /// still verifies — §5.7's idempotence, which is what lets a crashed acquisition be retried
    /// rather than cleaned up.
    @MainActor
    @Test func rematerializingAnAlreadyAppliedPinIsIdempotent() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = makeProject(f)
        await service.tick(sessions: [], projects: [project])
        let pin = try await service.captureProjectForDispatch(project)
        let destinationID = ProjectID(rawValue: projectUUID.uuidString)

        let first = try await service.materializeProject(
            HydrangeaProjectMaterializationRequest.unsafeForTesting(
                sourceDeviceID: "host-A", acquisitionRequestID: "acq-1",
                project: makeDescriptor(), pin: pin, destinationProjectID: destinationID,
                repositoryPath: f.destination, repositoryAlreadyExists: false,
                sourceCandidates: []))
        let second = try await service.materializeProject(
            HydrangeaProjectMaterializationRequest.unsafeForTesting(
                sourceDeviceID: "host-A", acquisitionRequestID: "acq-1",
                project: makeDescriptor(), pin: pin, destinationProjectID: destinationID,
                repositoryPath: f.destination, repositoryAlreadyExists: true,
                sourceCandidates: []))
        #expect(first.appliedPin == second.appliedPin)
        #expect(first.objects == second.objects)
        #expect(first.commonGitDirectory == second.commonGitDirectory)
    }

    /// A branch checked out in any live worktree is never moved behind that checkout's back.
    /// The incoming fast-forward is preserved under the hidden materialization namespace instead.
    @MainActor
    @Test func aCheckedOutBranchIsNotFastForwardedDuringMaterialization() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let oldTip = try await f.sh(["rev-parse", "HEAD"], in: f.repo)
        try await f.sh(["clone", f.repo, f.destination], in: f.root.path)
        try await f.sh(["switch", "--quiet", "-c", "local-work"], in: f.destination)
        let linked = f.root.appendingPathComponent("linked-main").path
        try await f.sh(["worktree", "add", linked, "main"], in: f.destination)

        try f.write("later.txt", "incoming fast-forward\n", in: f.repo)
        try await f.sh(["add", "-A"], in: f.repo)
        try await f.sh(["commit", "--allow-empty", "-m", "later"], in: f.repo)
        let service = makeService(f)
        let project = makeProject(f)
        await service.tick(sessions: [], projects: [project])
        let pin = try await service.captureProjectForDispatch(project)

        _ = try await service.materializeProject(HydrangeaProjectMaterializationRequest.unsafeForTesting(
            sourceDeviceID: "host-A", acquisitionRequestID: "acq-live-worktree",
            project: makeDescriptor(), pin: pin,
            destinationProjectID: ProjectID(rawValue: projectUUID.uuidString),
            repositoryPath: f.destination, repositoryAlreadyExists: true,
            sourceCandidates: []))

        #expect(try await f.sh(["rev-parse", "refs/heads/main"], in: f.destination) == oldTip)
        #expect(try await f.sh(["rev-parse", "HEAD"], in: linked) == oldTip)
        let hidden = HydrangeaMaterializationNaming.hiddenRef(
            acquisitionRequestID: "acq-live-worktree", branch: "main")
        #expect(try await f.sh(["rev-parse", hidden], in: f.destination) == pin.headTipSHA)
    }

    /// A generation holding only the root-checkout lane reports `.nothingToRestore` after staging
    /// it because it has no history locator. That answer must not stop the generation ladder.
    @MainActor
    @Test func materializationContinuesAfterARootOnlyGenerationHasNoLocator() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let service = makeService(f)
        let project = makeProject(f)
        await service.tick(sessions: [], projects: [project])
        let held = try await service.captureProjectForDispatch(project)
        let key = try #require(service.custody.key(for: projectUUID))
        let snapshotter = HydrangeaSnapshotter(
            store: service.store, keyProvider: { uuid in uuid == self.projectUUID ? key : nil })
        _ = try await snapshotter.snapshotProjectHistoryGroup(
            project: HydrangeaManifest.ProjectRef(uuid: projectUUID, localOnly: true),
            sessionID: nil, repoPath: f.repo, ref: "refs/heads/main",
            ownerDeviceID: held.history.writerDeviceID,
            ownerGeneration: held.history.ownerGeneration + 1, keyGeneration: 2,
            reseed: true, laneRestarted: true)
        let heads = try await service.store.strictWriterHeads(projectUUID: projectUUID)
        let generationTwoHistory = try #require(heads.first(where: {
            $0.key.streamKey.stream == .history && $0.value.keyGeneration == 2
        })?.value)
        let splitGeneration = HydrangeaMaterializationPin(
            sourceDeviceID: held.sourceDeviceID, projectUUID: held.projectUUID,
            history: HydrangeaPinnedHead(
                projectUUID: generationTwoHistory.key.projectUUID,
                stream: generationTwoHistory.key.stream,
                writerDeviceID: generationTwoHistory.ownerDeviceID ?? "",
                manifestID: generationTwoHistory.manifestID,
                ownerGeneration: generationTwoHistory.ownerGeneration,
                snapshotSeq: generationTwoHistory.snapshotSeq,
                keyGeneration: generationTwoHistory.keyGeneration),
            rootCheckout: held.rootCheckout, branches: held.branches,
            headBranch: held.headBranch, headTipSHA: held.headTipSHA)
        let coordinator = try #require(service.coordinator)

        let result = try await service.store.withProjectActivity(project: projectUUID) {
            try await coordinator.prepareProjectMaterialization(
                pin: splitGeneration, candidates: [], staging: HydrangeaStagedHeads(),
                keysByGeneration: [1: key, 2: key], progress: { _ in })
        }
        guard case .ready(let manifestID) = result else {
            Issue.record("the root-only generation stopped the source ladder: \(result)")
            return
        }
        #expect(manifestID == generationTwoHistory.manifestID)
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

    @MainActor
    @Test func materializationReportsTypedCustodyReadFailure() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let diagnosticProjectUUID = UUID()
        let producer = makeService(f)
        let project = makeProject(f, uuid: diagnosticProjectUUID)
        await producer.tick(sessions: [], projects: [project])
        let pin = try await producer.captureProjectForDispatch(project)
        try SecretFile.write(
            Data(repeating: 0x61, count: 31),
            to: f.hydrangeaRoot.appendingPathComponent(
                "keys/\(diagnosticProjectUUID.uuidString).key"))
        let receiver = makeService(f)
        let diagnostics = MaterializationKeyReadDiagnosticRecorder(
            projectUUID: diagnosticProjectUUID)
        let token = HydrangeaKeyReadDiagnosticSink.installTestingObserver(diagnostics.record)
        defer { HydrangeaKeyReadDiagnosticSink.removeTestingObserver(token) }

        await #expect(throws: HydrangeaMaterializationError.keyGenerationUnavailable(
            projectUUID: diagnosticProjectUUID, generation: 1)) {
            try await receiver.materializeProject(makeRequest(
                pin: pin, descriptor: makeDescriptor(projectUUID: diagnosticProjectUUID),
                requestID: "diagnostic-materialize", path: f.destination))
        }
        #expect(diagnostics.values.map(\.reason) == [.malformedKeyFile])
    }

    @MainActor
    @Test func appliedPinVerificationReportsTypedCustodyReadFailure() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let diagnosticProjectUUID = UUID()
        let producer = makeService(f)
        let project = makeProject(f, uuid: diagnosticProjectUUID)
        await producer.tick(sessions: [], projects: [project])
        let pin = try await producer.captureProjectForDispatch(project)
        _ = try await producer.materializeProject(makeRequest(
            pin: pin, descriptor: makeDescriptor(projectUUID: diagnosticProjectUUID),
            requestID: "diagnostic-verify-source", path: f.destination))
        try SecretFile.write(
            Data(repeating: 0x62, count: 31),
            to: f.hydrangeaRoot.appendingPathComponent(
                "keys/\(diagnosticProjectUUID.uuidString).key"))
        let verifier = makeService(f)
        let diagnostics = MaterializationKeyReadDiagnosticRecorder(
            projectUUID: diagnosticProjectUUID)
        let token = HydrangeaKeyReadDiagnosticSink.installTestingObserver(diagnostics.record)
        defer { HydrangeaKeyReadDiagnosticSink.removeTestingObserver(token) }

        await #expect(throws: HydrangeaMaterializationError.keyGenerationUnavailable(
            projectUUID: diagnosticProjectUUID, generation: 1)) {
            try await verifier.verifyAppliedPin(
                pin, projectID: ProjectID(rawValue: diagnosticProjectUUID.uuidString),
                repositoryPath: f.destination)
        }
        // One per key read: the strict head load reads the key once, not once per helper.
        #expect(diagnostics.values.map(\.reason) == [.malformedKeyFile, .malformedKeyFile])
    }

    @MainActor
    @Test func redirtyReportsTypedCustodyReadFailure() async throws {
        let f = try await makeFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let diagnosticProjectUUID = UUID()
        let producer = makeService(f)
        let project = makeProject(f, uuid: diagnosticProjectUUID)
        await producer.tick(sessions: [], projects: [project])
        let pin = try await producer.captureProjectForDispatch(project)
        try SecretFile.write(
            Data(repeating: 0x63, count: 31),
            to: f.hydrangeaRoot.appendingPathComponent(
                "keys/\(diagnosticProjectUUID.uuidString).key"))
        let receiver = makeService(f)
        let diagnostics = MaterializationKeyReadDiagnosticRecorder(
            projectUUID: diagnosticProjectUUID)
        let token = HydrangeaKeyReadDiagnosticSink.installTestingObserver(diagnostics.record)
        defer { HydrangeaKeyReadDiagnosticSink.removeTestingObserver(token) }

        await #expect(throws: HydrangeaMaterializationError.keyGenerationUnavailable(
            projectUUID: diagnosticProjectUUID, generation: 1)) {
            try await receiver.redirtyMaterializedWorktree(pin, at: f.repo)
        }
        #expect(diagnostics.values.map(\.reason) == [.malformedKeyFile])
    }
}

/// Ordered phase capture for an `async` progress callback.
private actor PhaseRecorder {
    private(set) var phases: [HydrangeaAcquisitionJournalPhase] = []
    func append(_ phase: HydrangeaAcquisitionJournalPhase) { phases.append(phase) }
}

private final class BackfillProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [HydrangeaBackfillProgress] = []
    var values: [HydrangeaBackfillProgress] { lock.withLock { storage } }
    func append(_ progress: HydrangeaBackfillProgress) { lock.withLock { storage.append(progress) } }
}

private final class MaterializationKeyReadDiagnosticRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let projectUUID: UUID
    private var storage: [HydrangeaKeyReadDiagnostic] = []

    init(projectUUID: UUID) { self.projectUUID = projectUUID }

    func record(_ diagnostic: HydrangeaKeyReadDiagnostic) {
        guard diagnostic.projectUUID == projectUUID else { return }
        lock.lock()
        storage.append(diagnostic)
        lock.unlock()
    }

    var values: [HydrangeaKeyReadDiagnostic] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
