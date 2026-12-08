import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore

@testable import HydrangeaTransfer

@Suite struct SessionTransferTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    actor Persistence: HydrangeaTransferPersistence {
        private var locks: [String: SessionTransferLock] = [:]
        private var clearFailuresRemaining: Int
        private let recoveryFacts: TransferSourceRecoveryFacts?
        private(set) var activations: [TransferDestinationActivation] = []
        private(set) var sourceStates: [SessionTransferState] = []

        init(
            clearFailures: Int = 0,
            recoveryFacts: TransferSourceRecoveryFacts? = nil
        ) {
            self.clearFailuresRemaining = clearFailures
            self.recoveryFacts = recoveryFacts
        }

        func beginTransfer(_ lock: SessionTransferLock) async throws {
            if locks.values.contains(where: { $0.sessionID == lock.sessionID && $0.state.isActive }) {
                throw SessionTransferConflict(sessionID: lock.sessionID)
            }
            locks[lock.transferID] = lock
        }
        func updateTransferState(
            transferID: String, to state: SessionTransferState, at: Date
        ) async throws {
            guard var lock = locks[transferID] else { return }
            lock.state = state; lock.updatedAt = at; locks[transferID] = lock
            if lock.direction == .outbound { sourceStates.append(state) }
        }
        func tombstoneSource(_ request: TransferSourceTombstoneRequest) async throws {
            try await updateTransferState(
                transferID: request.transferID, to: .tombstoned, at: request.tombstonedAt)
        }
        func activateDestination(_ activation: TransferDestinationActivation) async throws {
            activations.append(activation)
            try await updateTransferState(
                transferID: activation.manifest.transferID, to: .activated,
                at: activation.activatedAt)
        }
        func clearTransfer(transferID: String) async throws {
            if clearFailuresRemaining > 0 {
                clearFailuresRemaining -= 1
                throw SessionTransferError.unavailable("clear failed")
            }
            locks[transferID] = nil
        }
        func transfer(transferID: String) async throws -> SessionTransferLock? { locks[transferID] }
        func activeTransfer(sessionID: SessionID) async throws -> SessionTransferLock? {
            locks.values.first { $0.sessionID == sessionID && $0.state.isActive }
        }
        func allActiveTransfers() async throws -> [SessionTransferLock] {
            locks.values.filter(\.state.isActive)
        }
        func sourceRecoveryFacts(transferID: String) async throws -> TransferSourceRecoveryFacts? {
            guard locks[transferID]?.state == .tombstoned,
                  recoveryFacts?.transferID == transferID else { return nil }
            return recoveryFacts
        }
    }

    actor Repository: HydrangeaTransferRepository {
        let failDiscard: Bool
        private(set) var discards = 0

        init(failDiscard: Bool = false) { self.failDiscard = failDiscard }

        func createBundle(_ request: TransferBundleRequest) async throws -> URL {
            try FileManager.default.createDirectory(
                at: request.destinationURL.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try Data("portable bundle".utf8).write(to: request.destinationURL)
            return request.destinationURL
        }
        func destinationFacts(
            _ request: TransferDestinationRepositoryRequest
        ) async -> TransferDestinationRepositoryFacts {
            TransferDestinationRepositoryFacts(
                branchExists: false, presentSHAs: request.availableBaseSHAs)
        }
        func stageWorktree(
            _ request: TransferStageWorktreeRequest
        ) async throws -> TransferStagedWorktree {
            try FileManager.default.createDirectory(
                at: request.destinationURL, withIntermediateDirectories: true)
            return TransferStagedWorktree(
                path: request.destinationURL, branch: request.branch, baseSHA: request.baseSHA)
        }
        func discardWorktree(_ request: TransferDiscardWorktreeRequest) async throws {
            discards += 1
            if failDiscard { throw SessionTransferError.unavailable("discard failed") }
            try? FileManager.default.removeItem(at: request.worktree.path)
        }
    }

    actor Delegate: HydrangeaTransferPayloadDelegate {
        let lease: TransferSourceLease?
        let project: TransferDestinationProject?
        let destinations: [String: URL]
        let skipped: Set<String>
        private(set) var releases: [TransferSourceLeaseRelease] = []
        private(set) var activations: [TransferDestinationActivation] = []
        private(set) var discards: [TransferDestinationDiscard] = []
        private(set) var recoveredFinalizations: [TransferSourceRecoveryFinalize] = []
        private(set) var batchCalls = 0

        init(
            lease: TransferSourceLease? = nil, project: TransferDestinationProject? = nil,
            destinations: [String: URL] = [:], skipped: Set<String> = []
        ) {
            self.lease = lease; self.project = project
            self.destinations = destinations; self.skipped = skipped
        }
        func acquireTransferSourceLease(
            _ request: TransferSourceLeaseRequest
        ) async -> TransferSourceLeaseAcquisition {
            guard let lease else {
                return TransferSourceLeaseAcquisition(
                    eligibility: .unavailable, message: "No source payload delegate.")
            }
            return TransferSourceLeaseAcquisition(eligibility: .eligible, lease: lease)
        }
        func releaseTransferSourceLease(_ release: TransferSourceLeaseRelease) async {
            releases.append(release)
        }
        func finalizeRecoveredTransfer(_ recovery: TransferSourceRecoveryFinalize) async {
            recoveredFinalizations.append(recovery)
        }
        func resolveTransferDestinationProject(
            _ request: TransferDestinationProjectRequest
        ) async -> TransferDestinationProjectResolution {
            project.map(TransferDestinationProjectResolution.resolved) ?? .projectNotFound
        }
        func resolveTransferPayloadDestinations(
            _ request: TransferPayloadDestinationBatchRequest
        ) async -> TransferPayloadDestinationBatchResult {
            batchCalls += 1
            return TransferPayloadDestinationBatchResult(decisions: request.items.compactMap { item in
                if skipped.contains(item.itemID) {
                    return TransferPayloadDestinationDecision(
                        itemID: item.itemID, disposition: .skip, message: "skipped")
                }
                guard let url = destinations[item.itemID] else { return nil }
                return TransferPayloadDestinationDecision(
                    itemID: item.itemID, disposition: .receive, destinationURL: url)
            })
        }
        func activateTransferredSession(_ activation: TransferDestinationActivation) async {
            activations.append(activation)
        }
        func discardTransferredSession(_ discard: TransferDestinationDiscard) async throws {
            discards.append(discard)
        }
        private(set) var stranded: [TransferRecoverableInboundTransfer] = []
        func inboundTransferStranded(_ transfer: TransferRecoverableInboundTransfer) async {
            stranded.append(transfer)
        }
    }

    final class Loopback: TransferChannel, @unchecked Sendable {
        let importer: SessionTransferImporter
        let stream: AsyncStream<TransferReply>
        let continuation: AsyncStream<TransferReply>.Continuation
        var disconnectOnCommit = false
        private(set) var offer: TransferOffer?
        private(set) var opaqueIDs: [String] = []

        init(_ importer: SessionTransferImporter) {
            self.importer = importer
            (stream, continuation) = AsyncStream.makeStream()
        }
        func send(_ message: ClientMsg) async {
            if case .transferOffer(let value) = message { offer = value }
            if case .transferChunk(let value) = message, value.kind == .backendPayload,
               let itemID = value.itemID { opaqueIDs.append(itemID) }
            let host: [HostMsg]
            switch message {
            case .transferOffer(let value):
                host = await importer.receiveOffer(value, from: "host-A")
            case .transferChunk(let value):
                host = await importer.receiveChunk(value)
            case .transferCommit(let transferID):
                host = await importer.receiveCommit(transferID)
                if disconnectOnCommit {
                    continuation.yield(.disconnected("peer offline"))
                    return
                }
            case .transferCancel(let transferID):
                await importer.receiveCancel(transferID); host = []
            default:
                host = []
            }
            for message in host { continuation.yield(Self.reply(message)) }
        }
        func replies() -> AsyncStream<TransferReply> { stream }
        static func reply(_ message: HostMsg) -> TransferReply {
            switch message {
            case .transferAccept(let value): .accept(value)
            case .transferReject(let value): .reject(value)
            case .transferReady(let value): .ready(value)
            case .transferCommitted(let value): .committed(value)
            case .transferChunkAck(let value): .chunkAck(value)
            default: .disconnected("unexpected")
            }
        }
    }

    final class RejectChannel: TransferChannel, @unchecked Sendable {
        let stream: AsyncStream<TransferReply>
        let continuation: AsyncStream<TransferReply>.Continuation
        init() { (stream, continuation) = AsyncStream.makeStream() }
        func send(_ message: ClientMsg) async {
            guard case .transferOffer(let offer) = message else { return }
            continuation.yield(.reject(TransferReject(
                transferID: offer.transferID, reason: .unsupportedFormat,
                message: "Unsupported session transfer format.")))
        }
        func replies() -> AsyncStream<TransferReply> { stream }
    }

    final class CommitChannel: TransferChannel, @unchecked Sendable {
        let stream: AsyncStream<TransferReply>
        let continuation: AsyncStream<TransferReply>.Continuation
        init() { (stream, continuation) = AsyncStream.makeStream() }
        func send(_ message: ClientMsg) async {
            guard case .transferCommit(let transferID) = message else { return }
            continuation.yield(.committed(transferID))
        }
        func replies() -> AsyncStream<TransferReply> { stream }
    }

    actor Projection: HydrangeaTransferClaimProjection {
        private(set) var snapshots: [HydrangeaTransferClaimSnapshot] = []
        func publishTransferClaims(_ snapshot: HydrangeaTransferClaimSnapshot) async {
            snapshots.append(snapshot)
        }
    }

    struct Header: Codable {
        let version: Int
        let sessionID: SessionID
        let backend: BackendID
        let backendSessionID: String?
        let worktree: WorktreePath
        let model: String?
        let nativeTranscriptPath: String?
        let createdAt: Date
        let revertEpoch: UInt64?
    }

    struct Fixture {
        let root: URL
        let transcript: URL
        let sourceWorktree: URL
        let sourceStaging: URL
        let project: TransferDestinationProject
        let destinationStaging: URL
        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-transfer-loopback-\(UUID().uuidString)")
        let transcript = root.appendingPathComponent("source/transcript.jsonl")
        let worktree = root.appendingPathComponent("source/worktree")
        let destinationRoot = root.appendingPathComponent("destination/repository")
        try FileManager.default.createDirectory(
            at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: destinationRoot, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        var data = try encoder.encode(Header(
            version: 1, sessionID: SessionID(rawValue: "s1"), backend: .claudeCode,
            backendSessionID: "native-1", worktree: worktree.path, model: "claude-opus",
            nativeTranscriptPath: nil, createdAt: now, revertEpoch: 4))
        data.append(0x0A)
        data.append(Data(#"{"seq":0,"kind":"assistant"}"#.utf8))
        data.append(0x0A)
        try data.write(to: transcript)
        return Fixture(
            root: root, transcript: transcript, sourceWorktree: worktree,
            sourceStaging: root.appendingPathComponent("source/staging"),
            project: TransferDestinationProject(
                projectID: .generate(), root: destinationRoot, defaultBranch: "main",
                worktreeBase: root.appendingPathComponent("destination/worktrees"),
                transcriptsRoot: root.appendingPathComponent("destination/sessions")),
            destinationStaging: root.appendingPathComponent("destination/staging"))
    }

    private func lease(
        _ fixture: Fixture, _ transferID: String,
        payloads: [TransferBackendPayloadSource] = []
    ) -> TransferSourceLease {
        let leaseID = UUID()
        return TransferSourceLease(
            leaseID: leaseID, transferID: transferID,
            record: SessionTransferRecord(
                sessionID: SessionID(rawValue: "s1"), backend: .claudeCode,
                backendSessionID: "native-1", title: "Portable transfer",
                branch: "nucleic/portable-transfer", baseSHA: "base", model: "claude-opus",
                effort: "high", lastSeq: 1, createdAt: now,
                hydrangeaOriginDeviceID: "origin-phone"),
            project: ProjectDescriptor(
                projectID: fixture.project.projectID, name: "portable", rootCommitSHA: nil,
                normalizedRemote: nil, defaultBranch: "main"),
            worktree: TransferSourceWorktreeFacts(
                projectRoot: fixture.root.appendingPathComponent("source/repository"),
                worktree: fixture.sourceWorktree, branch: "nucleic/portable-transfer",
                baseSHA: "base", branchTipSHA: "tip", availableBaseSHAs: ["base", "tip"]),
            payloads: TransferPayloadInventory(
                transcript: TransferTranscriptSource(
                    sourceURL: fixture.transcript, headerVersion: 1),
                backendPayloads: payloads),
            stagingRoot: fixture.sourceStaging,
            quiesce: TransferSourceQuiesceProof(
                leaseID: leaseID, sessionID: SessionID(rawValue: "s1"),
                reservedAt: now, detachedAt: now, committedAt: now,
                committedHeadSHA: "tip", disposition: .committedWithoutMerge))
    }

    private func importer(
        _ f: Fixture, _ persistence: Persistence, _ repository: Repository,
        _ delegate: Delegate?, mirror: (any HydrangeaTransferMirrorSource)? = nil
    ) -> SessionTransferImporter {
        SessionTransferImporter(
            persistence: persistence, repository: repository, payloadDelegate: delegate,
            mirrorSource: mirror ?? EmptyHydrangeaTransferMirrorSource(),
            stagingRoot: f.destinationStaging, now: { self.now })
    }

    private func coordinator(
        _ lease: TransferSourceLease, _ channel: any TransferChannel,
        _ persistence: Persistence, _ repository: Repository, _ delegate: Delegate
    ) -> SessionTransferCoordinator {
        SessionTransferCoordinator(
            request: TransferRequest(
                sessionID: lease.record.sessionID, destinationDeviceID: "host-B"),
            transferID: lease.transferID, payloadDelegate: delegate, channel: channel,
            persistence: persistence, repository: repository)
    }

    @Test func happyPathMovesAndActivates() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let sourcePersistence = Persistence()
        let destinationPersistence = Persistence()
        let destinationDelegate = Delegate(project: f.project)
        let value = lease(f, "happy")
        let sourceDelegate = Delegate(lease: value)
        let sourceRepository = Repository()
        let channel = Loopback(importer(f, destinationPersistence, Repository(), destinationDelegate))
        let result = try await coordinator(
            value, channel, sourcePersistence, sourceRepository, sourceDelegate).run(now: now)
        guard case .committed(let completion) = result else {
            Issue.record("expected committed"); return
        }
        #expect(completion.transferID == "happy")
        #expect(channel.offer?.formatVersion == 2)
        #expect(channel.offer?.record.hydrangeaOriginDeviceID == "origin-phone")
        let activation = try #require(await destinationPersistence.activations.first)
        #expect(activation.manifest.project.projectID == f.project.projectID)
        #expect(activation.manifest.effectiveBackendSessionID == nil)
        #expect(activation.manifest.sourceDeviceID == "host-A")
        #expect(await destinationDelegate.activations.count == 1)
        #expect((await sourcePersistence.sourceStates).contains(.tombstoned))
        #expect(!(await sourcePersistence.sourceStates).contains(.committed))
        #expect(await sourceRepository.discards == 1)
        guard let release = await sourceDelegate.releases.first,
              case .finalize = release.outcome else { Issue.record("expected finalize"); return }
    }

    @Test func committedButUnconfirmedRetainsJournalAndReleaseKind() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "unconfirmed")
        let persistence = Persistence()
        let source = Delegate(lease: value)
        let channel = Loopback(importer(f, Persistence(), Repository(), Delegate(project: f.project)))
        channel.disconnectOnCommit = true
        await #expect(throws: SessionTransferError.committedButUnconfirmed) {
            _ = try await coordinator(
                value, channel, persistence, Repository(), source).run(now: now)
        }
        #expect(try await persistence.transfer(transferID: "unconfirmed")?.state == .tombstoned)
        guard let release = await source.releases.first,
              case .committedButUnconfirmed = release.outcome else {
            Issue.record("expected committed-but-unconfirmed"); return
        }
    }

    @Test func pathTraversalRejectsBeforeResolution() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let destination = Delegate(project: f.project)
        let value = lease(f, "safe")
        let target = importer(f, Persistence(), Repository(), destination)
        let offer = TransferOffer(
            transferID: "../escape", record: value.record, project: value.project,
            transcriptHeaderVersion: 1, availableBaseSHAs: [], knownItems: [])
        guard case .transferReject(let rejection) =
                await target.receiveOffer(offer, from: "host-A").first else {
            Issue.record("expected reject"); return
        }
        #expect(rejection.reason == .verificationFailed)
        #expect(await destination.batchCalls == 0)
    }

    @Test func mismatchedLeaseIsRestoredFailClosed() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let wrong = lease(f, "wrong")
        let source = Delegate(lease: wrong)
        let coordinator = SessionTransferCoordinator(
            request: TransferRequest(
                sessionID: wrong.record.sessionID, destinationDeviceID: "host-B"),
            transferID: "expected", payloadDelegate: source, channel: RejectChannel(),
            persistence: Persistence(), repository: Repository())
        await #expect(throws: SessionTransferError.rejected(
            .internalError, message: TransferRejectReason.internalError.message)) {
            _ = try await coordinator.run(now: now)
        }
        guard let release = await source.releases.first,
              case .restore(let restore) = release.outcome else {
            Issue.record("expected fail-closed restore"); return
        }
        #expect(restore.failureCode == "invalidLease")
    }

    @Test func tombstonedRecoveryConfirmsDiscardsAndClears() async throws {
        let persistence = Persistence()
        let repository = Repository()
        let lock = SessionTransferLock(
            transferID: "recover-source", sessionID: SessionID(rawValue: "s1"),
            direction: .outbound, peerDeviceID: "host-B", state: .tombstoned,
            createdAt: now, updatedAt: now)
        try await persistence.beginTransfer(lock)
        let discarded = TransferDiscardWorktreeRequest(
            transferID: lock.transferID, sessionID: lock.sessionID,
            projectRoot: FileManager.default.temporaryDirectory,
            worktree: TransferStagedWorktree(
                path: FileManager.default.temporaryDirectory.appendingPathComponent("discard-me"),
                branch: "nucleic/recovery", baseSHA: "base"))
        #expect(await SessionTransferCoordinator.recoverTombstoned(
            lock: lock, sourceWorktree: discarded, channel: CommitChannel(),
            persistence: persistence, repository: repository, now: now,
            timeout: .seconds(1)))
        #expect(await repository.discards == 1)
        #expect(try await persistence.transfer(transferID: lock.transferID) == nil)
    }

    @Test func credentialLikeFilesNeverEnterOffer() throws {
        let f = try fixture(); defer { f.cleanup() }
        try Data(#"{"token":"secret"}"#.utf8).write(
            to: f.root.appendingPathComponent("source/auth.json"))
        let value = lease(f, "credentials")
        let copy = try SessionHydrangeaCopy.prepare(lease: value, repository: Repository())
        defer { copy.cleanup() }
        #expect(copy.offer.backendPayloadItems.isEmpty)
        #expect(!String(describing: copy.offer).contains("secret"))
    }

    // MARK: - Project fence (global project-then-session lock order)

    actor FenceTransport: HydrangeaTransferTransport {
        private var queued: [any TransferChannel]
        private(set) var opens = 0
        private(set) var closes = 0

        init(_ queued: [any TransferChannel] = []) { self.queued = queued }

        func openChannel(to deviceID: String) async -> (any TransferChannel)? {
            opens += 1
            return queued.isEmpty ? CommitChannel() : queued.removeFirst()
        }
        func closeTransferChannel(to deviceID: String) async { closes += 1 }
    }

    // MARK: - A peer that vanishes mid-transfer

    private func inboundEngine(
        _ f: Fixture, persistence: Persistence, delegate: Delegate,
        fence: HydrangeaProjectMutationFence, authority: HydrangeaTransferClaimAuthority,
        idle: Duration = .seconds(300), commit: Duration = .seconds(120)
    ) -> HydrangeaTransferEngine {
        HydrangeaTransferEngine(dependencies: .init(
            payloadDelegate: delegate, persistence: persistence,
            repository: Repository(), transport: FenceTransport(),
            mirrorSource: EmptyHydrangeaTransferMirrorSource(),
            claimAuthority: authority, claimProjection: Projection(),
            projectFence: fence,
            stagingRoot: f.destinationStaging, now: { self.now },
            inboundIdleTimeout: idle, inboundCommitTimeout: commit))
    }

    private func eventually(_ check: () async -> Bool) async -> Bool {
        for _ in 0..<500 {
            if await check() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await check()
    }

    /// Recovery runs on every peer change — a connect, a disconnect, an address refresh — so it
    /// routinely runs while a transfer is mid-flight. It used to treat that transfer as interrupted:
    /// discard the destination's staging and clear the source's row out from under the move.
    @Test func recoveryLeavesALiveInboundTransferAlone() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "live-inbound")
        let copy = try SessionHydrangeaCopy.prepare(lease: value, repository: Repository())
        defer { copy.cleanup() }
        let persistence = Persistence()
        let authority = HydrangeaTransferClaimAuthority()
        let engine = inboundEngine(
            f, persistence: persistence, delegate: Delegate(project: f.project),
            fence: HydrangeaProjectMutationFence(), authority: authority)
        guard case .transferAccept = (await engine.receiveOffer(copy.offer, from: "host-A")).first
        else { Issue.record("expected accept"); return }

        _ = await engine.recoverInterruptedTransfers()
        #expect(try await persistence.transfer(transferID: "live-inbound")?.state == .staging)
        #expect((await authority.snapshot()).sessionIDs == [value.record.sessionID])
        #expect(FileManager.default.fileExists(
            atPath: f.destinationStaging.appendingPathComponent("live-inbound").path))
    }
}
