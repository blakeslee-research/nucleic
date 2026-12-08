import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore

@testable import HydrangeaTransfer

/// The transfer layer's half of the step-boundary handoff (platform plan B2): the classifier
/// lifts `notQuiescent` only for a step handoff the backend can honor, the lease request says
/// which kind of move it is (and never asks for a lift without a pause hook), the hook's
/// checkpoint, pending approvals and extra backend payloads reach the destination, a hook that
/// throws restores the session before any offer, and only a live commit is resumable.
@Suite struct StepHandoffTransferTests {
    private typealias Harness = SessionTransferTests
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private static let sessionID = SessionID(rawValue: "s1")

    private static let approval = AgentStepCheckpoint.PendingApproval(
        approvalID: ApprovalID(rawValue: "approval-1"), toolCallID: "call_2", toolName: "shell",
        input: .object(["command": .string("make test")]), title: "Run make test",
        createdAt: Date(timeIntervalSince1970: 1_700_000_000))

    private static let checkpoint = AgentStepCheckpoint(
        sessionID: sessionID, backend: .codex,
        turn: .init(turnIndex: 2, nativeTurnID: "turn-7"), stepIndex: 3,
        native: .init(
            backendSessionID: "thread-1",
            relativePath: "sessions/2026/10/13/rollout-thread-1.jsonl", byteLength: 6,
            sha256: nil, boundary: .codexFunctionCallOutput(callID: "call_1")),
        pendingToolCall: nil, pendingApprovals: [approval],
        worktree: .init(
            path: "/work", branch: "nucleic/step", headCommit: "tip", uncommittedDigest: nil),
        resume: .init(model: "gpt", effort: nil, autoApprove: false, sandbox: nil),
        createdAt: Date(timeIntervalSince1970: 1_700_000_000))

    // MARK: Classifier

    // MARK: Requests

    // MARK: Moves

    @Test func theHandoffReachesTheDestinationWithItsApprovalsAndRollout() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let rollout = f.root.appendingPathComponent("source/rollout.source")
        try Data("prefix".utf8).write(to: rollout)
        let placed = f.root.appendingPathComponent("destination/codex/rollout.jsonl")
        let destination = Harness.Delegate(
            project: f.project,
            destinations: [TransferBackendPayloadSource.codexStepRolloutItemID: placed])
        let source = LeaseRecorder(lease: lease(f, "handoff"))
        let persistence = Harness.Persistence()
        let channel = Harness.Loopback(importer(f, persistence, destination))
        let extra = TransferBackendPayloadSource(
            itemID: TransferBackendPayloadSource.codexStepRolloutItemID, backendID: .codex,
            payloadVersion: 1, metadata: Data(#"{"relativePath":"sessions/x.jsonl"}"#.utf8),
            restoresBackendSession: true, sourceURL: rollout)
        let order = EventLog()

        let result = try await engine(f, source: source, channel: channel, transferID: "handoff")
            .transfer(
                TransferRequest(
                    sessionID: Self.sessionID, destinationDeviceID: "host-B", stepHandoff: true),
                stepHandoff: { lease in
                    await order.append("pause:\(lease.transferID)")
                    return TransferStepHandoff(checkpoint: Self.checkpoint, extraPayloads: [extra])
                })
        guard case .committed = result else { Issue.record("expected committed"); return }

        // Lease first (asked as a step handoff), then the pause, then the offer.
        #expect(await source.requests.map(\.stepHandoff) == [true])
        #expect(await order.events == ["pause:handoff"])
        let offer = try #require(channel.offer)
        #expect(offer.stepCheckpoint == Self.checkpoint)
        #expect(offer.backendPayloadItems.map(\.itemID)
            == [TransferBackendPayloadSource.codexStepRolloutItemID])
        // The rollout restores the backend session, so its native ID travels with the record.
        #expect(offer.record.backendSessionID == "native-1")
        #expect(try Data(contentsOf: placed) == Data("prefix".utf8))
        let activation = try #require(await destination.activations.first)
        #expect(activation.origin == .commit)
        #expect(activation.stepCheckpointToResume == Self.checkpoint)
        #expect(activation.carriedApprovals == [Self.approval])
        #expect(activation.manifest.effectiveBackendSessionID == "native-1")
    }

    @Test func aHookThatThrowsRestoresTheSessionBeforeAnyOffer() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let destination = Harness.Delegate(project: f.project)
        let source = LeaseRecorder(lease: lease(f, "refused"))
        let channel = Harness.Loopback(importer(f, Harness.Persistence(), destination))
        await #expect(throws: PauseRefused.self) {
            try await engine(f, source: source, channel: channel, transferID: "refused").transfer(
                TransferRequest(
                    sessionID: Self.sessionID, destinationDeviceID: "host-B", stepHandoff: true),
                stepHandoff: { _ in throw PauseRefused() })
        }
        #expect(channel.offer == nil)
        let release = try #require(await source.releases.first)
        guard case .restore = release.outcome else {
            Issue.record("expected restore, got \(release.outcome)")
            return
        }
        #expect(await destination.activations.isEmpty)
    }

    // MARK: Harness

    private struct PauseRefused: Error {}

    private struct Fixture {
        let root: URL
        let transcript: URL
        let sourceWorktree: URL
        let project: TransferDestinationProject
        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-step-handoff-\(UUID().uuidString)")
        let transcript = root.appendingPathComponent("source/transcript.jsonl")
        let worktree = root.appendingPathComponent("source/worktree")
        let destinationRoot = root.appendingPathComponent("destination/repository")
        for directory in [transcript.deletingLastPathComponent(), worktree, destinationRoot] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        var data = try encoder.encode(Harness.Header(
            version: 1, sessionID: Self.sessionID, backend: .codex,
            backendSessionID: "native-1", worktree: worktree.path, model: "gpt",
            nativeTranscriptPath: nil, createdAt: now, revertEpoch: 0))
        data.append(0x0A)
        data.append(Data(#"{"seq":0,"kind":"assistant"}"#.utf8))
        data.append(0x0A)
        try data.write(to: transcript)
        return Fixture(
            root: root, transcript: transcript, sourceWorktree: worktree,
            project: TransferDestinationProject(
                projectID: .generate(), root: destinationRoot, defaultBranch: "main",
                worktreeBase: root.appendingPathComponent("destination/worktrees"),
                transcriptsRoot: root.appendingPathComponent("destination/sessions")))
    }

    private func lease(_ f: Fixture, _ transferID: String) -> TransferSourceLease {
        let leaseID = UUID()
        return TransferSourceLease(
            leaseID: leaseID, transferID: transferID,
            record: SessionTransferRecord(
                sessionID: Self.sessionID, backend: .codex, backendSessionID: "native-1",
                title: "Mid-turn", branch: "nucleic/step", baseSHA: "base", model: "gpt",
                effort: nil, lastSeq: 4, createdAt: now),
            project: ProjectDescriptor(
                projectID: f.project.projectID, name: "portable", rootCommitSHA: nil,
                normalizedRemote: nil, defaultBranch: "main"),
            worktree: TransferSourceWorktreeFacts(
                projectRoot: f.root.appendingPathComponent("source/repository"),
                worktree: f.sourceWorktree, branch: "nucleic/step",
                baseSHA: "base", branchTipSHA: "tip", availableBaseSHAs: ["base", "tip"]),
            payloads: TransferPayloadInventory(
                transcript: TransferTranscriptSource(sourceURL: f.transcript, headerVersion: 1),
                backendPayloads: []),
            stagingRoot: f.root.appendingPathComponent("source/staging"),
            quiesce: TransferSourceQuiesceProof(
                leaseID: leaseID, sessionID: Self.sessionID, reservedAt: now, detachedAt: now,
                committedAt: now, committedHeadSHA: "tip", disposition: .committedWithoutMerge))
    }

    private func importer(
        _ f: Fixture, _ persistence: Harness.Persistence, _ delegate: Harness.Delegate
    ) -> SessionTransferImporter {
        SessionTransferImporter(
            persistence: persistence, repository: Harness.Repository(), payloadDelegate: delegate,
            mirrorSource: EmptyHydrangeaTransferMirrorSource(),
            stagingRoot: f.root.appendingPathComponent("destination/staging"), now: { self.now })
    }

    private func engine(
        _ f: Fixture, source: LeaseRecorder, channel: Harness.Loopback, transferID: String
    ) -> HydrangeaTransferEngine {
        HydrangeaTransferEngine(dependencies: .init(
            payloadDelegate: source, persistence: Harness.Persistence(),
            repository: Harness.Repository(),
            transport: ClosureHydrangeaTransferTransport(open: { _ in
                HydrangeaTransferTransportHandle(channel: channel, close: {})
            }),
            mirrorSource: EmptyHydrangeaTransferMirrorSource(),
            claimAuthority: HydrangeaTransferClaimAuthority(),
            claimProjection: NoopHydrangeaTransferClaimProjection(),
            stagingRoot: f.root.appendingPathComponent("source/engine-staging"),
            now: { self.now }, makeTransferID: { transferID }))
    }

    private static func manifest(checkpoint: AgentStepCheckpoint?) -> TransferStagedSessionManifest {
        TransferStagedSessionManifest(
            transferID: "t", sourceDeviceID: "host-A",
            record: SessionTransferRecord(
                sessionID: sessionID, backend: .codex, backendSessionID: "native-1",
                title: "Mid-turn", branch: "nucleic/step", baseSHA: "base", model: nil,
                effort: nil, lastSeq: 4, createdAt: Date(timeIntervalSince1970: 1_700_000_000)),
            project: TransferDestinationProject(
                projectID: ProjectID(rawValue: "p"), root: URL(fileURLWithPath: "/r"),
                defaultBranch: "main", worktreeBase: URL(fileURLWithPath: "/w"),
                transcriptsRoot: URL(fileURLWithPath: "/t")),
            worktree: TransferStagedWorktree(
                path: URL(fileURLWithPath: "/w/step"), branch: "nucleic/step", baseSHA: "base"),
            transcriptURL: URL(fileURLWithPath: "/t/step.jsonl"), payloads: [],
            effectiveBackendSessionID: "native-1", nativeTranscriptPath: nil, revertEpoch: 0,
            stagedAt: Date(timeIntervalSince1970: 1_700_000_000), stepCheckpoint: checkpoint)
    }
}

/// A source payload delegate that hands out one lease and records what it was asked.
private actor LeaseRecorder: HydrangeaTransferPayloadDelegate {
    let lease: TransferSourceLease
    private(set) var requests: [TransferSourceLeaseRequest] = []
    private(set) var releases: [TransferSourceLeaseRelease] = []

    init(lease: TransferSourceLease) { self.lease = lease }

    func acquireTransferSourceLease(
        _ request: TransferSourceLeaseRequest
    ) async -> TransferSourceLeaseAcquisition {
        requests.append(request)
        return TransferSourceLeaseAcquisition(eligibility: .eligible, lease: lease)
    }
    func releaseTransferSourceLease(_ release: TransferSourceLeaseRelease) async {
        releases.append(release)
    }
    func resolveTransferDestinationProject(
        _ request: TransferDestinationProjectRequest
    ) async -> TransferDestinationProjectResolution { .projectNotFound }
    func resolveTransferPayloadDestinations(
        _ request: TransferPayloadDestinationBatchRequest
    ) async -> TransferPayloadDestinationBatchResult {
        TransferPayloadDestinationBatchResult(decisions: [])
    }
    func finalizeRecoveredTransfer(_ recovery: TransferSourceRecoveryFinalize) async {}
    func activateTransferredSession(_ activation: TransferDestinationActivation) async {}
    func discardTransferredSession(_ discard: TransferDestinationDiscard) async throws {}
}

private actor EventLog {
    private(set) var events: [String] = []
    func append(_ event: String) { events.append(event) }
}
