import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTransfer

@testable import HydrangeaNode

/// The node's orchestration of a step-boundary move (platform plan B2): when it asks the host to
/// pause, what it does when the 2PC fails after a pause, and how the payload wrapper places a step
/// handoff's extra files and hands an activated arrival's checkpoint to the host.
@Suite struct HydrangeaNodeStepHandoffTests {
    static let sessionID = SessionID(rawValue: "s-step")

    static let checkpoint = AgentStepCheckpoint(
        sessionID: sessionID, backend: .claudeCode,
        turn: .init(turnIndex: 1, nativeTurnID: nil), stepIndex: 2,
        native: .init(
            backendSessionID: "native-1", relativePath: nil, byteLength: nil, sha256: nil,
            boundary: .claudeDeferMarker(toolUseID: "call-2")),
        pendingToolCall: .init(toolCallID: "call-2", toolName: "Bash", input: .object([:])),
        pendingApprovals: [],
        worktree: .init(path: "/w", branch: "nucleic/step", headCommit: nil, uncommittedDigest: nil),
        resume: .init(model: nil, effort: nil, autoApprove: false, sandbox: nil),
        createdAt: Date(timeIntervalSince1970: 1_800_000_000))

    static func request(stepHandoff: Bool) -> TransferRequest {
        TransferRequest(sessionID: sessionID, destinationDeviceID: "refuge", stepHandoff: stepHandoff)
    }

    static func completion() -> TransferCompletion {
        TransferCompletion(
            transferID: "t-1", sessionID: sessionID, destinationDeviceID: "refuge",
            tombstonedAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    // MARK: Source

    @Test func aFailureBeforeTheTombstoneContinuesThePausedTurnHere() async throws {
        let host = ScriptedStepHandoffHost(pause: .paused(TransferStepHandoff(checkpoint: Self.checkpoint)))
        await #expect(throws: SessionTransferError.self) {
            try await HydrangeaNode.runStepHandoffMove(
                Self.request(stepHandoff: true), host: host
            ) { _, hook in
                _ = try await hook?(stepHandoffTestLease(transferID: "t-2"))
                throw SessionTransferError.disconnected("gone")
            }
        }
        let continuations = await host.continuations
        #expect(continuations.map(\.kind) == [.restored])
        #expect(continuations.first?.checkpoint == Self.checkpoint)
        #expect(continuations.first?.transferID == "t-2")
        #expect(continuations.first?.peerDeviceID == "refuge")
    }

    @Test func aCommittedButUnconfirmedMoveLeavesTheTurnToTheDestination() async throws {
        let host = ScriptedStepHandoffHost(pause: .paused(TransferStepHandoff(checkpoint: Self.checkpoint)))
        await #expect(throws: SessionTransferError.committedButUnconfirmed) {
            try await HydrangeaNode.runStepHandoffMove(
                Self.request(stepHandoff: true), host: host
            ) { _, hook in
                _ = try await hook?(stepHandoffTestLease(transferID: "t-3"))
                throw SessionTransferError.committedButUnconfirmed
            }
        }
        #expect(await host.continuations.isEmpty)
    }

    // MARK: Destination

    // MARK: Fixtures

    static func descriptor(_ itemID: String) -> TransferBackendPayloadDescriptor {
        TransferBackendPayloadDescriptor(
            itemID: itemID, backendID: .codex, payloadVersion: 1, metadata: Data(),
            restoresBackendSession: true, byteCount: 1, sha256: "x", chunkCount: 1)
    }

    static let project = TransferDestinationProject(
        projectID: ProjectID(rawValue: "p"), root: URL(fileURLWithPath: "/r"),
        defaultBranch: "main", worktreeBase: URL(fileURLWithPath: "/w"),
        transcriptsRoot: URL(fileURLWithPath: "/t"))

    static let record = SessionTransferRecord(
        sessionID: sessionID, backend: .codex, backendSessionID: "native-1", title: "Step",
        branch: "nucleic/step", baseSHA: "base", model: nil, effort: nil, lastSeq: 3,
        createdAt: Date(timeIntervalSince1970: 1_800_000_000))

    static func batch(_ items: [TransferBackendPayloadDescriptor]) -> TransferPayloadDestinationBatchRequest {
        TransferPayloadDestinationBatchRequest(
            transferID: "t", sourceDeviceID: "source", record: record, project: project,
            worktree: URL(fileURLWithPath: "/w/step"), items: items)
    }

    static func manifest(
        checkpoint: AgentStepCheckpoint?, payloads: [TransferStagedPayload]
    ) -> TransferStagedSessionManifest {
        TransferStagedSessionManifest(
            transferID: "t", sourceDeviceID: "source", record: record, project: project,
            worktree: TransferStagedWorktree(
                path: URL(fileURLWithPath: "/w/step"), branch: "nucleic/step", baseSHA: "base"),
            transcriptURL: URL(fileURLWithPath: "/t/step.jsonl"), payloads: payloads,
            effectiveBackendSessionID: "native-1",
            nativeTranscriptPath: "/claude/projects/w/native-1.jsonl", revertEpoch: 0,
            stagedAt: Date(timeIntervalSince1970: 1_800_000_000), stepCheckpoint: checkpoint)
    }
}

/// A source lease for `HydrangeaNodeStepHandoffTests.sessionID`, as an engine would hand the hook.
func stepHandoffTestLease(
    transferID: String, sessionID: SessionID = HydrangeaNodeStepHandoffTests.sessionID
) -> TransferSourceLease {
    let leaseID = UUID()
    let at = Date(timeIntervalSince1970: 1_800_000_000)
    return TransferSourceLease(
        leaseID: leaseID, transferID: transferID,
        record: SessionTransferRecord(
            sessionID: sessionID, backend: .claudeCode, backendSessionID: "native-1",
            title: "Step", branch: "nucleic/step", baseSHA: "base", model: nil, effort: nil,
            lastSeq: 3, createdAt: at),
        project: ProjectDescriptor(
            projectID: ProjectID(rawValue: "p"), name: "p", rootCommitSHA: nil,
            normalizedRemote: nil, defaultBranch: "main"),
        worktree: TransferSourceWorktreeFacts(
            projectRoot: URL(fileURLWithPath: "/r"), worktree: URL(fileURLWithPath: "/w/step"),
            branch: "nucleic/step", baseSHA: "base", branchTipSHA: "tip",
            availableBaseSHAs: ["base", "tip"]),
        payloads: TransferPayloadInventory(
            transcript: TransferTranscriptSource(
                sourceURL: URL(fileURLWithPath: "/t/step.jsonl"), headerVersion: 1),
            backendPayloads: []),
        stagingRoot: URL(fileURLWithPath: "/staging"),
        quiesce: TransferSourceQuiesceProof(
            leaseID: leaseID, sessionID: sessionID, reservedAt: at, detachedAt: at,
            committedAt: at, committedHeadSHA: "tip", disposition: .committedWithoutMerge))
}

/// A step-boundary host that answers every pause from a script and records what it was asked.
actor ScriptedStepHandoffHost: HydrangeaStepHandoffDelegate {
    struct Refused: Error {}

    private let pause: HydrangeaStepHandoffPause?
    private let destination: URL?
    private(set) var pauses: [HydrangeaStepHandoffPauseRequest] = []
    private(set) var continuations: [HydrangeaStepHandoffContinuation] = []
    private(set) var payloadRequests: [HydrangeaStepHandoffPayloadRequest] = []

    /// A nil `pause` refuses every pause.
    init(pause: HydrangeaStepHandoffPause?, destination: URL? = nil) {
        self.pause = pause
        self.destination = destination
    }

    func pauseForHandoff(
        _ request: HydrangeaStepHandoffPauseRequest
    ) async throws -> HydrangeaStepHandoffPause {
        pauses.append(request)
        guard let pause else { throw Refused() }
        return pause
    }

    func continueAfterHandoff(_ continuation: HydrangeaStepHandoffContinuation) async {
        continuations.append(continuation)
    }

    func stepHandoffPayloadDestination(
        _ request: HydrangeaStepHandoffPayloadRequest
    ) async -> URL? {
        payloadRequests.append(request)
        return destination
    }
}

