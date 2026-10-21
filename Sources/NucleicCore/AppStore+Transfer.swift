import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import HydrangeaProtocol
import HydrangeaTransfer
import HydrangeaNode
import HydrangeaPluginClaude

// The app's step-boundary port (hydrangea/docs/HYDRANGEA_PLATFORM_PLAN.md B2). The node drives a
// step-handoff move (`HydrangeaNodeTransferStepHandoff.swift`); the store only pauses and
// continues its own sessions' backends:
//
// - **Source.** With the lease held, `pauseForHandoff` asks the detached controller to park its
//   turn at the next durable step (`AgentBackend.pauseAtNextStep`). The controller commits the
//   worktree the pause left and stamps the checkpoint with the turn index and the approvals still
//   pending. A Codex pause also ships the rollout cut to the checkpoint's `byteLength`
//   (`codex-step-rollout`), because the lease's inventory carries only Claude's native transcript.
// - **Destination.** Once the node has activated the arrival, `continueAfterHandoff(.arrived)`
//   continues the same turn with `resume(at:spec:)`. Carried approvals come back as the same
//   cards, never asked again. A checkpoint the backend refuses (`StepResumeError`, or step
//   boundaries off here) leaves the session waiting for the user, who re-prompts, and says so in
//   the chat and the activity feed.
// - **Restore.** A move that failed before the source's tombstone continues the turn on the
//   source (`.restored`).
//
// The node finds this conformance through the transfer payload delegate (`effectiveStepHandoff`).

extension AppStore: HydrangeaStepHandoffDelegate {
    /// Why the store could not pause a session for a step handoff.
    public enum StepHandoffPauseError: Error, Equatable, Sendable {
        /// The lease no longer holds a detached controller.
        case noLeasedSession
        /// The Codex rollout could not be read up to the checkpoint's `byteLength`.
        case rolloutUnreadable(String)
    }

    public func pauseForHandoff(
        _ request: HydrangeaStepHandoffPauseRequest
    ) async throws -> HydrangeaStepHandoffPause {
        guard let controller = transferLeaseController(request.leaseID) else {
            throw StepHandoffPauseError.noLeasedSession
        }
        guard let checkpoint = try await controller.pauseForHandoff() else { return .quiescent }
        var extras: [TransferBackendPayloadSource] = []
        if case .codexFunctionCallOutput = checkpoint.native.boundary {
            do {
                extras.append(try Self.stageCodexRollout(
                    for: checkpoint,
                    in: storageLocations.dataRoot
                        .appendingPathComponent("transfers", isDirectory: true)
                        .appendingPathComponent(request.transferID, isDirectory: true)))
            } catch {
                // Paused but not movable: continue the turn here before the move gives up.
                _ = await controller.resumeAfterHandoff(at: checkpoint)
                throw error
            }
        }
        meshDiag(.transfer,
            "transfer out: paused at step \(checkpoint.stepIndex) for \(meshHostLabel(request.destinationDeviceID))",
            detail: "id \(request.transferID.prefix(8))")
        return .paused(TransferStepHandoff(checkpoint: checkpoint, extraPayloads: extras))
    }

    public func continueAfterHandoff(_ continuation: HydrangeaStepHandoffContinuation) async {
        guard let controller = await remoteController(for: continuation.sessionID) else { return }
        let peer = meshHostLabel(continuation.peerDeviceID)
        switch continuation.kind {
        case .heldForUser:
            meshDiag(.transfer, level: .warning,
                "transfer in: activated by hand; its paused turn was not continued",
                detail: "id \(continuation.transferID.prefix(8))")
            await controller.note(
                "This chat moved from \(peer) in the middle of a turn. Its source stopped answering, "
                    + "so the turn was not continued here. Send a message to carry on.",
                icon: "pause.circle")
            return
        case .arrived, .restored:
            break
        }
        let checkpoint = continuation.kind == .arrived
            ? Self.localized(continuation.checkpoint, nativeTranscriptPath: continuation.nativeTranscriptPath)
            : continuation.checkpoint
        // The commit reply must not wait on the agent's spawn: the run starts on its own task.
        Task { [weak self] in
            let refusal = await controller.resumeAfterHandoff(at: checkpoint)
            await self?.noteStepHandoffContinued(
                continuation, controller: controller, refusal: refusal)
        }
    }

    public func stepHandoffPayloadDestination(
        _ request: HydrangeaStepHandoffPayloadRequest
    ) async -> URL? {
        guard request.item.itemID == TransferBackendPayloadSource.codexStepRolloutItemID,
              request.item.payloadVersion == 1, request.item.restoresBackendSession,
              request.item.backendID == .codex, request.record.backend == .codex,
              let metadata = try? JSONDecoder().decode(
                  CodexStepRolloutMetadata.self, from: request.item.metadata),
              Self.isSafeCodexRelativePath(metadata.relativePath)
        else { return nil }
        return URL(fileURLWithPath: Self.codexHome(), isDirectory: true)
            .appendingPathComponent(metadata.relativePath)
    }

    private func noteStepHandoffContinued(
        _ continuation: HydrangeaStepHandoffContinuation, controller: SessionController,
        refusal: (any Error)?
    ) async {
        let step = continuation.checkpoint.stepIndex
        guard let refusal else {
            meshDiag(.transfer,
                continuation.kind == .arrived
                    ? "transfer in: continued the paused turn at step \(step)"
                    : "transfer out: move failed; continued the paused turn here at step \(step)",
                detail: "id \(continuation.transferID.prefix(8))")
            return
        }
        let why = (refusal as? LocalizedError)?.errorDescription ?? String(describing: refusal)
        meshDiag(.transfer, level: .warning,
            "transfer: the paused turn could not continue at step \(step) — \(why)",
            detail: "id \(continuation.transferID.prefix(8))")
        await controller.note(
            "The turn paused at step \(step) could not continue here (\(why)). "
                + "Send a message to carry on.",
            icon: "exclamationmark.triangle")
        let session = await controller.snapshot.session
        recordFeedEvent(
            .error, session: session, detail: "Paused turn not continued: \(why)",
            counterpartHostID: continuation.peerDeviceID,
            counterpartHostName: meshHostLabel(continuation.peerDeviceID))
    }

    // MARK: Native positions

    /// What the `codex-step-rollout` item says about itself.
    struct CodexStepRolloutMetadata: Codable, Equatable {
        var relativePath: String
        var byteLength: UInt64
        var sha256: String?
    }

    /// The checkpoint as this host must read it: Claude's native transcript was placed under this
    /// host's worktree directory, not the source's (the CLI files a session under its cwd).
    nonisolated static func localized(
        _ checkpoint: AgentStepCheckpoint, nativeTranscriptPath: String?
    ) -> AgentStepCheckpoint {
        guard case .claudeDeferMarker = checkpoint.native.boundary,
              let relative = ClaudeStepBoundary.relativeTranscriptPath(nativeTranscriptPath),
              relative != checkpoint.native.relativePath
        else { return checkpoint }
        let native = checkpoint.native
        return AgentStepCheckpoint(
            version: checkpoint.version, sessionID: checkpoint.sessionID,
            backend: checkpoint.backend, turn: checkpoint.turn, stepIndex: checkpoint.stepIndex,
            native: .init(
                backendSessionID: native.backendSessionID, relativePath: relative,
                byteLength: native.byteLength, sha256: native.sha256, boundary: native.boundary),
            pendingToolCall: checkpoint.pendingToolCall,
            pendingApprovals: checkpoint.pendingApprovals, worktree: checkpoint.worktree,
            resume: checkpoint.resume, createdAt: checkpoint.createdAt)
    }

    /// Copy the Codex rollout's first `byteLength` bytes into `directory` (the transfer's staging
    /// directory, which the engine removes with the move) as an opaque payload source. A5's resume
    /// requires exactly that prefix: anything the killed app-server wrote after the boundary is
    /// left behind.
    nonisolated static func stageCodexRollout(
        for checkpoint: AgentStepCheckpoint, in directory: URL,
        codexHome: String = AppStore.codexHome()
    ) throws -> TransferBackendPayloadSource {
        let native = checkpoint.native
        guard let relative = native.relativePath, isSafeCodexRelativePath(relative),
              let length = native.byteLength
        else { throw StepHandoffPauseError.rolloutUnreadable("no rollout position") }
        let source = URL(fileURLWithPath: codexHome, isDirectory: true)
            .appendingPathComponent(relative)
        guard let data = FileManager.default.contents(atPath: source.path),
              UInt64(data.count) >= length
        else { throw StepHandoffPauseError.rolloutUnreadable(source.path) }
        let prefix = data.prefix(Int(length))
        let digest = SHA256.hash(data: prefix).map { String(format: "%02x", $0) }.joined()
        if let expected = native.sha256, expected != digest {
            throw StepHandoffPauseError.rolloutUnreadable("\(source.path) changed below the boundary")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let staged = directory.appendingPathComponent("codex-step-rollout.source")
        try Data(prefix).write(to: staged, options: .atomic)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let metadata = try encoder.encode(CodexStepRolloutMetadata(
            relativePath: relative, byteLength: length, sha256: digest))
        return TransferBackendPayloadSource(
            itemID: TransferBackendPayloadSource.codexStepRolloutItemID,
            backendID: checkpoint.backend, payloadVersion: 1, metadata: metadata,
            restoresBackendSession: true, sourceURL: staged)
    }

    /// `CODEX_HOME` for a host run, where the A5 resume looks for the rollout.
    nonisolated static func codexHome(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let named = environment["CODEX_HOME"], !named.isEmpty { return named }
        return NSHomeDirectory() + "/.codex"
    }

    /// `sessions/…/rollout-….jsonl` with no traversal: the only place a rollout may land.
    nonisolated static func isSafeCodexRelativePath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts.first == "sessions", path.hasSuffix(".jsonl") else {
            return false
        }
        return parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}
