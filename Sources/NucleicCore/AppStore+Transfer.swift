import Foundation
@_spi(HostSafety) import HydrangeaHostSafety
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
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
        // H3 6e (review C-14): the arriving session's own backend id, against which a peer's rollout path is held.
        // Round 6f (review RC-8, H3-D135): that id is the thread whose rollout THIS transfer placed here
        // (`stepHandoffPayloadDestination` recorded it), taken once; the controller's id came from the peer's record, so
        // a consistent peer could name another local session's rollout through it. Nothing placed: no path is kept.
        let placedThread = CodexPlacedRollouts.shared.take(transferID: continuation.transferID)
        let arrivingBackendSessionID = continuation.kind == .arrived ? placedThread : nil
        let checkpoint = continuation.kind == .arrived
            ? Self.localized(
                continuation.checkpoint, nativeTranscriptPath: continuation.nativeTranscriptPath,
                arrivingBackendSessionID: arrivingBackendSessionID)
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
              // H3 6d (review 10, S1-1): the peer's path must be exactly a rollout path Codex writes (decided by its
              // bytes), and the rollout must be the very session this transfer carries: its file name ends with the
              // thread id, which is the session's backend id. So an existing file this lands on is that session's own
              // earlier copy (a session moved away and back), never another session's.
              let shape = CodexRolloutPath.parse(metadata.relativePath),
              let thread = request.record.backendSessionID,
              CodexRolloutPath.sameThread(shape.threadID, thread)
        else { return nil }
        // H3 6e (review C-4): the record's thread id is the PEER's, and lane messages tell a follower another session's
        // id and exact rollout path. So an existing file may be replaced only when THIS device's own row of the arriving
        // session (looked up by its id) already records exactly that thread as its backend session: then the file is
        // that session's own earlier copy (a session moved away and back). In every other case only a new file may be
        // created; an existing entry of any kind refuses this item.
        // Round 6f (review RC-1, H3-D135): the row is loaded once; it must also be a tombstone of a session moved to the
        // very peer offering it now (a live local session of that thread is never replaced).
        let localRow = try? await database.loadSession(id: request.record.sessionID)
        let replacing = Self.mayReplaceCodexRollout(
            threadID: shape.threadID, localBackendSessionID: localRow?.backendSessionID,
            localMovedToDeviceID: localRow?.movedToDeviceID, offeringDeviceID: request.sourceDeviceID)
        let home = Self.codexHome()
        // The folders are made, and the entry at the name judged, through descriptors opened without following a link
        // (`CodexRolloutFiles`): a link at any level, or an entry other than the allowed one at the name, skips the item.
        guard CodexRolloutFiles.prepareDestination(codexHome: home, shape: shape, replacingExisting: replacing) else {
            meshDiag(.transfer, level: .warning,
                "transfer in: a Codex rollout item was not placed: its folder holds a link, or an entry this session may "
                    + "not replace",
                detail: "id \(request.transferID.prefix(8))")
            return nil
        }
        // Round 6f (review RC-8): this transfer placed the rollout of this thread; the resume keeps a rollout path only
        // for it (`continueAfterHandoff`).
        CodexPlacedRollouts.shared.record(transferID: request.transferID, threadID: shape.threadID)
        return CodexRolloutPath.url(codexHome: home, shape: shape)
    }

    /// Whether an existing rollout of `threadID` may be replaced (H3 6e, review C-4; round 6f, review RC-1, H3-D135): only
    /// when this device's own row of the arriving session records that very thread as its backend session (ASCII case
    /// folded) AND is the tombstone of a session moved to the very peer offering the rollout now (`localMovedToDeviceID`
    /// equal to `offeringDeviceID` by bytes, non-empty). Then the file is that session's own earlier copy (a session moved
    /// away and back). Nil anywhere (no row, a row with no backend session, a live row, no offering peer) never allows it.
    /// Only the step handoff's placement asks this (round 6g, review RD, RD6f-8: a standby placement has its own rule,
    /// `CodexStandbyRollouts`, and no longer calls it).
    nonisolated static func mayReplaceCodexRollout(
        threadID: String, localBackendSessionID: String?, localMovedToDeviceID: String?, offeringDeviceID: String?
    ) -> Bool {
        guard let localBackendSessionID, let localMovedToDeviceID, let offeringDeviceID, !offeringDeviceID.isEmpty,
              localMovedToDeviceID.utf8.elementsEqual(offeringDeviceID.utf8)
        else { return false }
        return CodexRolloutPath.sameThread(threadID, localBackendSessionID)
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
    /// `arrivingBackendSessionID` is the thread whose Codex rollout THIS transfer placed on this device (round 6f, review
    /// RC-8: recorded by `stepHandoffPayloadDestination`, taken by `continueAfterHandoff`). A Codex checkpoint keeps its
    /// rollout path only when that id is given and names the same thread; nil (nothing placed, or a caller that knows of
    /// no placement, such as a resuscitation's re-run) drops the path, and the resume then skips the rollout check.
    nonisolated static func localized(
        _ checkpoint: AgentStepCheckpoint, nativeTranscriptPath: String?, arrivingBackendSessionID: String? = nil
    ) -> AgentStepCheckpoint {
        func rebuilt(relativePath: String?) -> AgentStepCheckpoint {
            let native = checkpoint.native
            return AgentStepCheckpoint(
                version: checkpoint.version, sessionID: checkpoint.sessionID,
                backend: checkpoint.backend, turn: checkpoint.turn, stepIndex: checkpoint.stepIndex,
                native: .init(
                    backendSessionID: native.backendSessionID, relativePath: relativePath,
                    byteLength: native.byteLength, sha256: native.sha256, boundary: native.boundary),
                pendingToolCall: checkpoint.pendingToolCall,
                pendingApprovals: checkpoint.pendingApprovals, worktree: checkpoint.worktree,
                resume: checkpoint.resume, createdAt: checkpoint.createdAt)
        }
        // H3 6d (review 10, S1-1): a Codex checkpoint's rollout path came from the peer, and the backend reads
        // `<CODEX_HOME>/<relativePath>` to check the shipped rollout. One that is not a rollout path Codex writes names
        // nothing the resume may read, so the checkpoint carries none (the resume then skips that check).
        // H3 6e (review C-14): a whitelisted path of ANOTHER thread would have the resume read another session's
        // transcript (its existence, size and hash, an error naming it): the path is kept only when its thread is the
        // checkpoint's own backend session and, when known, the arriving session's.
        // Round 6f (review RC-8, H3-D135): and only when this transfer placed that thread's rollout here (no placement
        // known: the path is dropped).
        if case .codexFunctionCallOutput = checkpoint.native.boundary {
            guard let relative = checkpoint.native.relativePath else { return checkpoint }
            guard let shape = CodexRolloutPath.parse(relative),
                  CodexRolloutPath.sameThread(shape.threadID, checkpoint.native.backendSessionID),
                  arrivingBackendSessionID.map({ CodexRolloutPath.sameThread(shape.threadID, $0) }) ?? false
            else { return rebuilt(relativePath: nil) }
            return checkpoint
        }
        guard case .claudeDeferMarker = checkpoint.native.boundary else { return checkpoint }
        guard let relative = ClaudeStepBoundary.relativeTranscriptPath(nativeTranscriptPath) else {
            // No local placement is known, so the peer's own path stays only when it is plain (the Claude resume reads
            // `<config home>/<relativePath>` to look for the deferred marker): `projects/…`, no `.`, `..` or empty piece.
            if let own = checkpoint.native.relativePath,
               !(HostPathBytes.isPlainRelative(own, minComponents: 3)
                   && HostPathBytes.same(HostPathBytes.components(own).first, "projects"))
            {
                return rebuilt(relativePath: nil)
            }
            return checkpoint
        }
        return relative != checkpoint.native.relativePath ? rebuilt(relativePath: relative) : checkpoint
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
        // H3 6d (review 10, S1-1). `native.relativePath` is set where the checkpoint is made: `CodexStepBoundary.checkpoint`
        // takes it from the path the Codex app-server reports for the thread's rollout (the part after its last
        // `/sessions/`), so whatever runs as that app-server (a container's, whose home an agent can write) has a say in
        // it: it is read only when it is a rollout path Codex writes, of this very thread, and then through descriptors
        // opened without following a link, never by the path.
        guard let relative = native.relativePath, let shape = CodexRolloutPath.parse(relative),
              CodexRolloutPath.sameThread(shape.threadID, native.backendSessionID),
              let length = native.byteLength
        else { throw StepHandoffPauseError.rolloutUnreadable("no rollout position") }
        guard let data = try? CodexRolloutFiles.read(
                  codexHome: codexHome, shape: shape, limit: CodexRolloutFiles.readLimit),
              UInt64(data.count) >= length
        else { throw StepHandoffPauseError.rolloutUnreadable(shape.relativePath) }
        let prefix = data.prefix(Int(length))
        let digest = SHA256.hash(data: prefix).map { String(format: "%02x", $0) }.joined()
        if let expected = native.sha256, expected != digest {
            throw StepHandoffPauseError.rolloutUnreadable("\(shape.relativePath) changed below the boundary")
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

    #if DEBUG
    /// Round 6g (W5's tests, review RD, RD6f-8, RD-T1, RD-T2): while `testCodexHome` is set, `codexHome()` answers it
    /// instead of `CODEX_HOME` or the home's `.codex`, so a test that goes through the store's own placements (the step
    /// handoff's, the standby's) never touches the user's own rollouts. Release: compiled out.
    enum CodexHomeTestOverride {
        @TaskLocal static var testCodexHome: String? = nil
    }
    #endif

    /// `CODEX_HOME` for a host run, where the A5 resume looks for the rollout.
    nonisolated static func codexHome(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        #if DEBUG
        if let testHome = CodexHomeTestOverride.testCodexHome { return testHome }
        #endif
        if let named = environment["CODEX_HOME"], !named.isEmpty { return named }
        return NSHomeDirectory() + "/.codex"
    }

    /// Exactly `sessions/YYYY/MM/DD/rollout-YYYY-MM-DDThh-mm-ss-<thread id>.jsonl`, the path Codex itself writes a rollout
    /// at, decided on the path's bytes (``CodexRolloutPath``): the only place a rollout may land or be read from.
    nonisolated static func isSafeCodexRelativePath(_ path: String) -> Bool {
        CodexRolloutPath.parse(path) != nil
    }
}

/// The path of a Codex rollout below `CODEX_HOME`, as Codex itself writes it (H3 6d, byte review 10, S1-1).
///
/// A path from a peer (the step handoff's `codex-step-rollout` item, a standby lane's rollout name) used to be accepted
/// when its pieces, cut at `Character`s, held no `.`, `..` or empty one. A `Character` cut does not see a `/` that a
/// combining mark follows, or a prepended-class code point (U+0600) precedes, so `sessions/` followed by repeated
/// `../` U+0301 `q` U+0600 `/..` passed and climbed one folder per repetition: the importer then created folders and
/// wrote the transcript at any path the user can write that ends in `.jsonl`.
///
/// This is a whitelist of shape, decided on the UTF-8 bytes only. The shape is the one every local reader and writer of
/// rollouts uses: Codex files a thread's rollout at `<CODEX_HOME>/sessions/YYYY/MM/DD/rollout-<local start time as
/// YYYY-MM-DDThh-mm-ss>-<thread uuid>.jsonl` (the app's own tests and its comments say so: `CodexStepBoundary.relativeRolloutPath`
/// "sessions/YYYY/MM/DD/rollout-….jsonl", `locateCodexRollout` finds `rollout-…-<thread>.jsonl`). Nothing else is
/// accepted: five pieces, the first `sessions`, then four, two and two ASCII digits, then the file name, in all at most
/// 128 bytes, only ASCII letters, digits, `-`, `.` and the separator.
enum CodexRolloutPath {
    struct Shape: Equatable, Sendable {
        /// Four ASCII digits, two, two.
        let year: String
        let month: String
        let day: String
        /// `rollout-YYYY-MM-DDThh-mm-ss-<uuid>.jsonl`.
        let fileName: String
        /// The 36-character thread id that ends the file name (as written, case kept).
        let threadID: String

        /// The folders below `CODEX_HOME`, outermost first.
        var directories: [String] { ["sessions", year, month, day] }
        var relativePath: String { (directories + [fileName]).joined(separator: "/") }
    }

    static let maxBytes = 128

    private static let rolloutPrefix = Array("rollout-".utf8)
    private static let jsonlSuffix = Array(".jsonl".utf8)
    private static let sessionsFolder = Array("sessions".utf8)
    /// `d` is an ASCII digit; every other byte stands for itself.
    private static let stampTemplate = Array("dddd-dd-ddTdd-dd-dd".utf8)
    /// `h` is an ASCII hexadecimal digit (either case); every other byte stands for itself.
    private static let uuidTemplate = Array("hhhhhhhh-hhhh-hhhh-hhhh-hhhhhhhhhhhh".utf8)

    /// The shape of `path`, or nil when it is not exactly a rollout path Codex writes. Pure; never touches the disk.
    static func parse(_ path: String) -> Shape? {
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count <= maxBytes, bytes.allSatisfy(isPathByte) else { return nil }
        // Cut at the byte 0x2F only; every piece is kept, so an empty, `.` or `..` piece fails the digit and name checks.
        let pieces = HostPathBytes.components(bytes: bytes)
        guard pieces.count == 5, pieces[0] == sessionsFolder,
              pieces[1].count == 4, pieces[2].count == 2, pieces[3].count == 2,
              (pieces[1] + pieces[2] + pieces[3]).allSatisfy(isDigit)
        else { return nil }
        let name = pieces[4]
        let stampStart = rolloutPrefix.count
        let stampEnd = stampStart + stampTemplate.count
        let uuidStart = stampEnd + 1
        let uuidEnd = uuidStart + uuidTemplate.count
        guard name.count == uuidEnd + jsonlSuffix.count,
              Array(name[0..<stampStart]) == rolloutPrefix,
              matches(Array(name[stampStart..<stampEnd]), template: stampTemplate, wildcard: UInt8(ascii: "d"), isDigit),
              name[stampEnd] == HostPathBytes.dash,
              matches(Array(name[uuidStart..<uuidEnd]), template: uuidTemplate, wildcard: UInt8(ascii: "h"), isHex),
              Array(name[uuidEnd...]) == jsonlSuffix
        else { return nil }
        return Shape(
            year: ascii(pieces[1]), month: ascii(pieces[2]), day: ascii(pieces[3]),
            fileName: ascii(name), threadID: ascii(Array(name[uuidStart..<uuidEnd])))
    }

    /// Whether a rollout's thread id (from its file name) and a session's backend id are the same id (ASCII case folded:
    /// Codex prints the id in lower case, other writers may not).
    static func sameThread(_ fromFileName: String, _ backendSessionID: String) -> Bool {
        let left = Array(fromFileName.utf8).map(lowercased)
        let right = Array(backendSessionID.utf8).map(lowercased)
        return !left.isEmpty && left == right
    }

    /// `<codexHome>/<shape>`. Only for a shape that passed ``parse(_:)``, whose pieces are plain ASCII.
    static func url(codexHome: String, shape: Shape) -> URL {
        URL(fileURLWithPath: codexHome, isDirectory: true).appendingPathComponent(shape.relativePath)
    }

    /// Where a standby stages a lane's rollout so `thread/resume` on it finds the thread, and the thread it resumes
    /// (the id that ends the file name); nil for anything that is not exactly a rollout path Codex writes. The
    /// replacement of `CodexAppServerBackend.stagedRolloutPlacement` for this module's two uses of it (that function
    /// still cuts the path at `Character`s).
    static func placement(relativePath: String, codexHome: String) -> (url: URL, threadID: String)? {
        guard let shape = parse(relativePath) else { return nil }
        return (url(codexHome: codexHome, shape: shape), shape.threadID)
    }

    private static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }

    private static func isHex(_ byte: UInt8) -> Bool {
        isDigit(byte) || (byte >= 0x61 && byte <= 0x66) || (byte >= 0x41 && byte <= 0x46)
    }

    private static func lowercased(_ byte: UInt8) -> UInt8 {
        byte >= 0x41 && byte <= 0x5A ? byte + 0x20 : byte
    }

    /// ASCII letters and digits, `-`, `.` and the separator: nothing else can be in a rollout path.
    private static func isPathByte(_ byte: UInt8) -> Bool {
        isDigit(byte) || (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x41 && byte <= 0x5A)
            || byte == HostPathBytes.dash || byte == HostPathBytes.dot || byte == HostPathBytes.slash
    }

    private static func matches(
        _ bytes: [UInt8], template: [UInt8], wildcard: UInt8, _ accepts: (UInt8) -> Bool
    ) -> Bool {
        guard bytes.count == template.count else { return false }
        for (byte, expected) in zip(bytes, template) {
            if expected == wildcard {
                guard accepts(byte) else { return false }
            } else if byte != expected {
                return false
            }
        }
        return true
    }

    private static func ascii(_ bytes: [UInt8]) -> String {
        String(decoding: bytes, as: UTF8.self)
    }
}

/// Rollout files below `CODEX_HOME/sessions`, reached only through descriptors (H3 6d, byte review 10, S1-1(c)).
///
/// `CODEX_HOME` itself is the user's own setting and is resolved once with `realpath` (a dotfiles manager may link
/// `~/.codex`); every level below it is then opened with `openat` and `O_NOFOLLOW | O_DIRECTORY` (made with `mkdirat`
/// when missing, only where asked), and the file is judged and read relative to the last descriptor with `fstatat` /
/// `openat` and `AT_SYMLINK_NOFOLLOW` / `O_NOFOLLOW`. No step is by path, so a link planted anywhere inside the sessions
/// folder is refused where it stands, and nothing is created, read or replaced behind it.
enum CodexRolloutFiles {
    /// The largest rollout read for a handoff (it is held in memory, as it was before): 1 GiB.
    static let readLimit = 1 << 30

    /// The folder `shape` names, opened (and, with `create`, made level by level) below `codexHome`. The caller owns the
    /// descriptor and closes it with `HostGitDescriptorFiles.close`. Throws `SessionFileOpen.Failure` (`ELOOP` or
    /// `ENOTDIR` for a link or a file in the way, `ENOENT` for a missing level when `create` is false).
    static func openFolder(codexHome: String, shape: CodexRolloutPath.Shape, create: Bool) throws -> Int32 {
        guard let home = canonicalHome(codexHome, creating: create) else {
            throw SessionFileOpen.Failure(code: ENOENT)
        }
        var current = try HostGitDescriptorFiles.openDirectory(home, expected: nil)
        for name in shape.directories {
            let next: Int32
            do {
                if create {
                    next = try HostGitDescriptorFiles.openOrCreateDirectory(named: name, in: current, mode: 0o700)
                } else {
                    next = try HostGitDescriptorFiles.openDirectory(named: name, in: current)
                }
            } catch {
                HostGitDescriptorFiles.close(current)
                throw error
            }
            HostGitDescriptorFiles.close(current)
            current = next
        }
        return current
    }

    /// Makes the folders for `shape` and judges the entry at its name: true when the file can be written there, false
    /// when a level is a link or not a folder, or the name holds a link, a folder or any other kind of entry. An existing
    /// regular file at the name is accepted only with `replacingExisting` (H3 6e, review C-4: the caller has shown, from
    /// this device's own session row, that it is the arriving session's own earlier copy); otherwise the name must be
    /// free.
    static func prepareDestination(
        codexHome: String, shape: CodexRolloutPath.Shape, replacingExisting: Bool = false
    ) -> Bool {
        guard let folder = try? openFolder(codexHome: codexHome, shape: shape, create: true) else { return false }
        defer { HostGitDescriptorFiles.close(folder) }
        return entryAllows(shape.fileName, in: folder, replacingExisting: replacingExisting)
    }

    /// The file's bytes, read through the descriptors above (a link or a non-regular file anywhere throws).
    static func read(codexHome: String, shape: CodexRolloutPath.Shape, limit: Int) throws -> Data {
        let folder = try openFolder(codexHome: codexHome, shape: shape, create: false)
        defer { HostGitDescriptorFiles.close(folder) }
        return try HostGitDescriptorFiles.readRegularFile(named: shape.fileName, in: folder, limit: limit)
    }

    /// Writes `contents` as the rollout `shape` names: the folders by descriptor, then a fresh temporary entry created
    /// exclusively beside the name and renamed onto it (`HostGitDescriptorFiles.replaceFile`). Refuses, writing nothing,
    /// when the entry at the name is not absent or a regular file. This is the write the importer should perform for the
    /// step handoff's rollout item; today the importer (in the SDK) still writes the URL
    /// ``AppStore/stepHandoffPayloadDestination(_:)`` returns, by path, after `prepareDestination` made its folders.
    static func install(
        contents: Data, codexHome: String, shape: CodexRolloutPath.Shape, replacingExisting: Bool = false
    ) throws {
        let folder = try openFolder(codexHome: codexHome, shape: shape, create: true)
        defer { HostGitDescriptorFiles.close(folder) }
        guard entryAllows(shape.fileName, in: folder, replacingExisting: replacingExisting) else {
            throw SessionFileOpen.Failure(code: EEXIST)
        }
        try HostGitDescriptorFiles.replaceFile(named: shape.fileName, in: folder, contents: contents)
    }

    /// `codexHome` resolved with `realpath`; when it does not exist and `creating`, made (one level, `0700`) first.
    /// Nil for anything that is not an absolute path without a NUL.
    static func canonicalHome(_ codexHome: String, creating: Bool) -> String? {
        #if os(Windows)
        return nil
        #else
        guard codexHome.utf8.first == HostPathBytes.slash, !HostPathBytes.containsNUL(codexHome) else { return nil }
        if let real = realPath(codexHome) { return real }
        guard creating, mkdir(codexHome, 0o700) == 0 || errno == EEXIST else { return nil }
        return realPath(codexHome)
        #endif
    }

    #if !os(Windows)
    private static func realPath(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }
    #endif

    /// The name is free, or (with `replacingExisting`) holds a regular file; a link, a folder or any other kind never.
    private static func entryAllows(_ name: String, in folder: Int32, replacingExisting: Bool) -> Bool {
        #if os(Windows)
        return false
        #else
        var info = stat()
        if fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) != 0 { return errno == ENOENT }
        return replacingExisting && (info.st_mode & S_IFMT) == S_IFREG
        #endif
    }
}

/// Round 6f (review RC-8, H3-D135; planner's decision 8): which Codex thread's rollout each transfer placed on this
/// device. `AppStore.stepHandoffPayloadDestination` records `transferID → threadID` when it hands the node a destination
/// for the rollout item; `AppStore.continueAfterHandoff` takes it once, and the resume keeps a rollout path only for that
/// thread. Bounded: at most `limit` entries, the oldest dropped (a transfer that never continues leaves one entry, which
/// a later one pushes out). Kept here, not as a stored property of the store, so the store's file is not touched; the
/// type is internal (not private) only so tests can exercise an instance of their own.
final class CodexPlacedRollouts: @unchecked Sendable {
    static let shared = CodexPlacedRollouts()
    static let limit = 64

    private let lock = NSLock()
    private var entries: [(transferID: String, threadID: String)] = []

    init() {}

    /// Records that `transferID` placed the rollout of `threadID` (a later record of the same transfer replaces it).
    func record(transferID: String, threadID: String) {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll { $0.transferID.utf8.elementsEqual(transferID.utf8) }
        entries.append((transferID: transferID, threadID: threadID))
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
    }

    /// The thread `transferID` placed, removed from the registry; nil when it placed none (or it was taken already).
    func take(transferID: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let index = entries.firstIndex(where: { $0.transferID.utf8.elementsEqual(transferID.utf8) }) else {
            return nil
        }
        return entries.remove(at: index).threadID
    }

    /// How many entries are held (tests).
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }
}

/// Round 6g (review RD, RD6f-8; H3-D146; planner's decision k): the Codex rollout paths this process's standby placements
/// created, by session. The node asks for a standby copy's placement again on every lane change
/// (`HydrangeaNodeLanes.stageNative`), so a placement that only ever creates a new file left the standby copy at its first
/// version, and a takeover resumed from a stale rollout. A standby placement (`AppStore.standbyStaging`'s Codex branch)
/// may therefore replace an existing file only when THIS process placed that very path for that very session before.
/// - A live local session's rollout is never in it: that file existed before any standby placement could be made there,
///   and the first placement only creates a new file, so it refuses (and records nothing).
/// - No peer identity is used: the placement callback carries none (the package's API), and whether the mesh
///   authenticates the standby election is the package's matter.
/// - Kept in memory only: after a restart it is empty, so the first refresh of a copy placed before it is refused (the
///   next takeover places the current one: a stated loss).
/// Bounded: at most `limit` entries, the oldest dropped. Paths and session ids are compared by their bytes. Internal (not
/// private) so tests can use an instance of their own.
final class CodexStandbyRollouts: @unchecked Sendable {
    static let shared = CodexStandbyRollouts()
    static let limit = 256

    private let lock = NSLock()
    private var entries: [(path: String, session: SessionID)] = []
    /// Round 6i (review Z, Z6h-8): the sessions this device took over (`forget(session:)`), for the life of the process.
    /// A standby placement asks `placed`, prepares the destination and then calls `record` in three separate lock
    /// sections (`AppStore.standbyStaging`), so a takeover landing between them was undone by the `record` that followed
    /// it. For a session in this set `placed` answers false and `record` records nothing, whatever the order.
    private var takenOver: Set<SessionID> = []

    init() {}

    /// Whether this process placed `path` for `session` (both by bytes). Round 6i (Z6h-8): never for a session taken over.
    func placed(path: String, session: SessionID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !takenOver.contains(session) else { return false }
        return entries.contains {
            $0.path.utf8.elementsEqual(path.utf8) && $0.session.rawValue.utf8.elementsEqual(session.rawValue.utf8)
        }
    }

    /// Records that a standby placement of `session` created (or refreshed) `path`; an earlier entry for the same path
    /// is replaced. Round 6i (Z6h-8): nothing is recorded for a session taken over (`forget(session:)`).
    func record(path: String, session: SessionID) {
        lock.lock()
        defer { lock.unlock() }
        guard !takenOver.contains(session) else { return }
        entries.removeAll { $0.path.utf8.elementsEqual(path.utf8) }
        entries.append((path: path, session: session))
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
    }

    /// Round 6h (review Z, Z6g-18; H3-D166): forgets every entry of `session` (by bytes). Called when this device takes the
    /// session over (`AppStore.activateTransferredSession(_ session:)`, `AppStore.resuscitateSession(_:)`): the standby
    /// copy it placed is then the LIVE rollout, and a later standby placement for that session (a confused or hostile peer
    /// still running a lane for it) must not replace it; with no entry the placement only creates a new file, so it
    /// refuses.
    /// Round 6i (review Z, Z6h-8): and for good: the session joins `takenOver`, so a placement already between its
    /// `placed` and its `record` records nothing, and every later one is refused.
    func forget(session: SessionID) {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll { $0.session.rawValue.utf8.elementsEqual(session.rawValue.utf8) }
        takenOver.insert(session)
    }

    /// Round 6j (review A, A6i-5; H3-D207): this device handed `session` away to another device (its transfer-out
    /// commit, `AppStore.noteTransferLanding`): the takeover recorded by `forget(session:)` no longer holds, so standby
    /// placements of it are recorded (and answered by `placed`) again. No entry is added; a placement begun before the
    /// takeover that records after this is stale until the next lane change (stated, L7-14).
    func release(session: SessionID) {
        lock.lock()
        defer { lock.unlock() }
        takenOver.remove(session)
    }

    /// How many entries are held (tests).
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }
}
