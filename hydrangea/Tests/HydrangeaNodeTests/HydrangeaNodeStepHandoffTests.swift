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

    @Test func withoutAHostTheMoveIsPlainAndNeverAsksForALift() async throws {
        let seen = RequestLog()
        _ = try await HydrangeaNode.runStepHandoffMove(Self.request(stepHandoff: true), host: nil) {
            request, hook in
            await seen.record(request, hasHook: hook != nil)
            return .committed(Self.completion())
        }
        #expect(await seen.entries.map(\.stepHandoff) == [false])
        #expect(await seen.entries.map(\.hasHook) == [false])
    }

    @Test func aPlainRequestNeverPausesEvenWithAHost() async throws {
        let host = ScriptedStepHandoffHost(pause: .paused(TransferStepHandoff(checkpoint: Self.checkpoint)))
        let seen = RequestLog()
        _ = try await HydrangeaNode.runStepHandoffMove(Self.request(stepHandoff: false), host: host) {
            request, hook in
            await seen.record(request, hasHook: hook != nil)
            return .committed(Self.completion())
        }
        #expect(await seen.entries.map(\.hasHook) == [false])
        #expect(await host.pauses.isEmpty)
    }

    @Test func theHookPausesWithTheLeaseAndACommitNeedsNothingMore() async throws {
        let host = ScriptedStepHandoffHost(pause: .paused(TransferStepHandoff(checkpoint: Self.checkpoint)))
        let result = try await HydrangeaNode.runStepHandoffMove(
            Self.request(stepHandoff: true), host: host
        ) { request, hook in
            #expect(request.stepHandoff)
            let handoff = try await hook?(stepHandoffTestLease(transferID: "t-1"))
            #expect(handoff?.checkpoint == Self.checkpoint)
            return .committed(Self.completion())
        }
        guard case .committed = result else { Issue.record("expected committed"); return }
        let pauses = await host.pauses
        #expect(pauses.map(\.transferID) == ["t-1"])
        #expect(pauses.map(\.destinationDeviceID) == ["refuge"])
        #expect(pauses.map(\.branch) == ["nucleic/step"])
        // The destination continues the turn; the source does nothing more.
        #expect(await host.continuations.isEmpty)
    }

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

    @Test func aQuiescentSessionMovesWithoutACheckpointAndNothingToContinue() async throws {
        let host = ScriptedStepHandoffHost(pause: .quiescent)
        await #expect(throws: SessionTransferError.self) {
            try await HydrangeaNode.runStepHandoffMove(
                Self.request(stepHandoff: true), host: host
            ) { _, hook in
                let handoff = try await hook?(stepHandoffTestLease(transferID: "t-4"))
                #expect(handoff == nil)
                throw SessionTransferError.disconnected("gone")
            }
        }
        #expect(await host.pauses.count == 1)
        #expect(await host.continuations.isEmpty)
    }

    @Test func aPauseThatThrowsEndsTheMoveWithNothingToContinue() async throws {
        let host = ScriptedStepHandoffHost(pause: nil)
        await #expect(throws: ScriptedStepHandoffHost.Refused.self) {
            try await HydrangeaNode.runStepHandoffMove(
                Self.request(stepHandoff: true), host: host
            ) { _, hook in
                _ = try await hook?(stepHandoffTestLease(transferID: "t-5"))
                return .committed(Self.completion())
            }
        }
        #expect(await host.continuations.isEmpty)
    }

    // MARK: Destination

    @Test func theWrapperIsTransparentWithoutAHost() {
        let inner = RecordingTransferPayloads()
        #expect(HydrangeaNodeStepHandoffPayloads.wrap(nil, stepHandoff: nil) == nil)
        #expect(HydrangeaNodeStepHandoffPayloads.wrap(inner, stepHandoff: nil) as? RecordingTransferPayloads === inner)
        let host = ScriptedStepHandoffHost(pause: .quiescent)
        #expect(HydrangeaNodeStepHandoffPayloads.wrap(inner, stepHandoff: host) is HydrangeaNodeStepHandoffPayloads)
    }

    @Test func theHostPlacesTheStepItemsAndTheAppPlacesTheRest() async throws {
        let inner = RecordingTransferPayloads()
        let host = ScriptedStepHandoffHost(
            pause: .quiescent, destination: URL(fileURLWithPath: "/codex/sessions/r.jsonl"))
        let wrapper = try #require(HydrangeaNodeStepHandoffPayloads.wrap(inner, stepHandoff: host))
        let items = [
            Self.descriptor(TransferBackendPayloadSource.claudeNativeTranscriptItemID),
            Self.descriptor(TransferBackendPayloadSource.codexStepRolloutItemID),
        ]
        let result = await wrapper.resolveTransferPayloadDestinations(Self.batch(items))
        let byID = Dictionary(uniqueKeysWithValues: result.decisions.map { ($0.itemID, $0) })
        #expect(byID[TransferBackendPayloadSource.codexStepRolloutItemID]?.destinationURL?.path
            == "/codex/sessions/r.jsonl")
        #expect(byID[TransferBackendPayloadSource.claudeNativeTranscriptItemID]?.destinationURL?.path
            == "/app/native.jsonl")
        // The app's policy never sees the step item.
        #expect(await inner.batches.map { $0.items.map(\.itemID) }
            == [[TransferBackendPayloadSource.claudeNativeTranscriptItemID]])
        #expect(await host.payloadRequests.map(\.item.itemID)
            == [TransferBackendPayloadSource.codexStepRolloutItemID])

        // A host that cannot continue the turn skips the item.
        let refusing = ScriptedStepHandoffHost(pause: .quiescent, destination: nil)
        let skipped = await HydrangeaNodeStepHandoffPayloads(inner: inner, host: refusing)
            .resolveTransferPayloadDestinations(Self.batch([items[1]]))
        #expect(skipped.decisions.map(\.disposition) == [.skip])
    }

    @Test func anActivatedArrivalHandsItsCheckpointToTheHost() async throws {
        let inner = RecordingTransferPayloads()
        let host = ScriptedStepHandoffHost(pause: .quiescent)
        let wrapper = HydrangeaNodeStepHandoffPayloads(inner: inner, host: host)
        let rollout = URL(fileURLWithPath: "/codex/sessions/r.jsonl")
        let manifest = Self.manifest(
            checkpoint: Self.checkpoint,
            payloads: [TransferStagedPayload(
                descriptor: Self.descriptor(TransferBackendPayloadSource.codexStepRolloutItemID),
                destinationURL: rollout, disposition: .receive, verified: true)])

        await wrapper.activateTransferredSession(TransferDestinationActivation(
            manifest: manifest, status: .awaitingInput, activatedAt: Date()))
        await wrapper.activateTransferredSession(TransferDestinationActivation(
            manifest: manifest, status: .awaitingInput, activatedAt: Date(), origin: .recovery))
        await wrapper.activateTransferredSession(TransferDestinationActivation(
            manifest: Self.manifest(checkpoint: nil, payloads: []), status: .idle,
            activatedAt: Date()))

        // The app activates first, every time; only arrivals with a checkpoint reach the host.
        #expect(await inner.activations.count == 3)
        let continuations = await host.continuations
        #expect(continuations.map(\.kind) == [.arrived, .heldForUser])
        #expect(continuations.first?.checkpoint == Self.checkpoint)
        #expect(continuations.first?.peerDeviceID == "source")
        #expect(continuations.first?.nativeTranscriptPath == "/claude/projects/w/native-1.jsonl")
        #expect(continuations.first?.payloadLocations
            == [TransferBackendPayloadSource.codexStepRolloutItemID: rollout])
    }

    @Test func theHostIsFoundThroughTheTransferDelegate() {
        let both = RecordingTransferPayloadsWithStepHandoff()
        var delegates = HydrangeaNode.Delegates(
            host: NodeTestHostDelegate(), durability: NodeTestEmptyDurabilityDataSource(),
            dispatch: nil, transferPayloads: both)
        #expect(delegates.effectiveStepHandoff as? RecordingTransferPayloadsWithStepHandoff === both)
        let explicit = ScriptedStepHandoffHost(pause: .quiescent)
        delegates.stepHandoff = explicit
        #expect(delegates.effectiveStepHandoff as? ScriptedStepHandoffHost === explicit)
        delegates = HydrangeaNode.Delegates(
            host: NodeTestHostDelegate(), durability: NodeTestEmptyDurabilityDataSource(),
            dispatch: nil, transferPayloads: RecordingTransferPayloads())
        #expect(delegates.effectiveStepHandoff == nil)
    }

    @Test func thePortDTOsRoundTrip() throws {
        let pause = HydrangeaStepHandoffPause.paused(TransferStepHandoff(checkpoint: Self.checkpoint))
        #expect(try JSONDecoder().decode(
            HydrangeaStepHandoffPause.self, from: JSONEncoder().encode(pause)) == pause)
        #expect(try JSONDecoder().decode(
            HydrangeaStepHandoffPause.self,
            from: JSONEncoder().encode(HydrangeaStepHandoffPause.quiescent)) == .quiescent)
        let continuation = HydrangeaStepHandoffContinuation(
            kind: .restored, transferID: "t", sessionID: Self.sessionID, peerDeviceID: "p",
            checkpoint: Self.checkpoint)
        #expect(try JSONDecoder().decode(
            HydrangeaStepHandoffContinuation.self, from: JSONEncoder().encode(continuation))
            == continuation)
    }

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

/// The app's payload delegate as the wrapper sees it: places Claude's native transcript at a fixed
/// path and records batches and activations.
class RecordingTransferPayloads: HydrangeaTransferPayloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedBatches: [TransferPayloadDestinationBatchRequest] = []
    private var recordedActivations: [TransferDestinationActivation] = []

    var batches: [TransferPayloadDestinationBatchRequest] {
        get async { lock.withLock { recordedBatches } }
    }
    var activations: [TransferDestinationActivation] {
        get async { lock.withLock { recordedActivations } }
    }

    func acquireTransferSourceLease(
        _ request: TransferSourceLeaseRequest
    ) async -> TransferSourceLeaseAcquisition {
        TransferSourceLeaseAcquisition(eligibility: .unavailable)
    }
    func releaseTransferSourceLease(_ release: TransferSourceLeaseRelease) async {}
    func resolveTransferDestinationProject(
        _ request: TransferDestinationProjectRequest
    ) async -> TransferDestinationProjectResolution { .projectNotFound }
    func resolveTransferPayloadDestinations(
        _ request: TransferPayloadDestinationBatchRequest
    ) async -> TransferPayloadDestinationBatchResult {
        lock.withLock { recordedBatches.append(request) }
        return TransferPayloadDestinationBatchResult(decisions: request.items.map {
            TransferPayloadDestinationDecision(
                itemID: $0.itemID, disposition: .receive,
                destinationURL: URL(fileURLWithPath: "/app/native.jsonl"))
        })
    }
    func finalizeRecoveredTransfer(_ recovery: TransferSourceRecoveryFinalize) async {}
    func activateTransferredSession(_ activation: TransferDestinationActivation) async {
        lock.withLock { recordedActivations.append(activation) }
    }
    func discardTransferredSession(_ discard: TransferDestinationDiscard) async throws {}
}

/// A host object that is both the payload delegate and the step-boundary port, like the app.
final class RecordingTransferPayloadsWithStepHandoff: RecordingTransferPayloads,
    HydrangeaStepHandoffDelegate, @unchecked Sendable
{
    func pauseForHandoff(
        _ request: HydrangeaStepHandoffPauseRequest
    ) async throws -> HydrangeaStepHandoffPause { .quiescent }
    func continueAfterHandoff(_ continuation: HydrangeaStepHandoffContinuation) async {}
    func stepHandoffPayloadDestination(
        _ request: HydrangeaStepHandoffPayloadRequest
    ) async -> URL? { nil }
}

private actor RequestLog {
    struct Entry { let stepHandoff: Bool; let hasHook: Bool }
    private(set) var entries: [Entry] = []
    func record(_ request: TransferRequest, hasHook: Bool) {
        entries.append(Entry(stepHandoff: request.stepHandoff, hasHook: hasHook))
    }
}
