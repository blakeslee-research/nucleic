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

    actor CommitTransport: HydrangeaTransferTransport {
        private(set) var opens = 0
        private(set) var closes = 0
        func openChannel(to deviceID: String) async -> (any TransferChannel)? {
            opens += 1
            return CommitChannel()
        }
        func closeTransferChannel(to deviceID: String) async { closes += 1 }
    }

    actor Projection: HydrangeaTransferClaimProjection {
        private(set) var snapshots: [HydrangeaTransferClaimSnapshot] = []
        func publishTransferClaims(_ snapshot: HydrangeaTransferClaimSnapshot) async {
            snapshots.append(snapshot)
        }
    }

    final class DuplicateResumeChannel: TransferChannel, @unchecked Sendable {
        let stream: AsyncStream<TransferReply>
        let continuation: AsyncStream<TransferReply>.Continuation
        init() { (stream, continuation) = AsyncStream.makeStream() }
        func send(_ message: ClientMsg) async {
            guard case .transferOffer(let offer) = message else { return }
            continuation.yield(.accept(TransferAccept(
                transferID: offer.transferID, resolvedProjectID: offer.project.projectID,
                haveSHAs: [], backendPayloadResume: [
                    TransferBackendPayloadResume(itemID: "duplicate", nextChunkIndex: 0),
                    TransferBackendPayloadResume(itemID: "duplicate", nextChunkIndex: 1),
                ])))
        }
        func replies() -> AsyncStream<TransferReply> { stream }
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

    private func stageReady(
        _ value: TransferSourceLease, into target: SessionTransferImporter,
        repository: Repository
    ) async throws {
        let copy = try SessionHydrangeaCopy.prepare(lease: value, repository: repository)
        defer { copy.cleanup() }
        let replies = await target.receiveOffer(copy.offer, from: "host-A")
        guard case .transferAccept(let accept) = replies.first else {
            Issue.record("expected accept"); return
        }
        _ = try await copy.buildBundle(haveSHAs: accept.haveSHAs)
        for identity in copy.streamOrder {
            guard let item = copy.item(identity) else { continue }
            let data = try Data(contentsOf: item.url)
            for index in 0..<item.chunkCount {
                let lower = index * TransferChunk.maxDataBytes
                let upper = min(lower + TransferChunk.maxDataBytes, data.count)
                _ = await target.receiveChunk(TransferChunk(
                    transferID: value.transferID, kind: identity.kind, chunkIndex: index,
                    chunkCount: item.chunkCount, sha256: item.sha256,
                    data: data.subdata(in: lower..<upper), itemID: identity.itemID))
            }
        }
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

    @Test func multipleOpaqueItemsRoundTripByItemID() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let a = f.root.appendingPathComponent("a.payload")
        let b = f.root.appendingPathComponent("b.payload")
        try Data("a".utf8).write(to: a); try Data("b".utf8).write(to: b)
        let outA = f.root.appendingPathComponent("placed/a")
        let outB = f.root.appendingPathComponent("placed/b")
        let value = lease(f, "opaque", payloads: [
            TransferBackendPayloadSource(
                itemID: "a", backendID: .claudeCode, payloadVersion: 1,
                metadata: Data(), restoresBackendSession: false, sourceURL: a),
            TransferBackendPayloadSource(
                itemID: "b", backendID: .claudeCode, payloadVersion: 1,
                metadata: Data(), restoresBackendSession: true, sourceURL: b),
        ])
        let destination = Delegate(
            project: f.project, destinations: ["a": outA, "b": outB])
        let channel = Loopback(importer(f, Persistence(), Repository(), destination))
        _ = try await coordinator(
            value, channel, Persistence(), Repository(), Delegate(lease: value)).run(now: now)
        #expect(channel.offer?.backendPayloadItems.map(\.itemID) == ["a", "b"])
        #expect(Set(channel.opaqueIDs) == ["a", "b"])
        #expect(try Data(contentsOf: outA) == Data("a".utf8))
        #expect(try Data(contentsOf: outB) == Data("b".utf8))
        #expect(await destination.batchCalls == 1)
        #expect(await destination.activations.first?.manifest.effectiveBackendSessionID == "native-1")
    }

    @Test func skippedOpaqueItemSucceedsWithFreshContext() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let payload = f.root.appendingPathComponent("memory")
        try Data("memory".utf8).write(to: payload)
        let value = lease(f, "skip", payloads: [TransferBackendPayloadSource(
            itemID: "memory", backendID: .claudeCode, payloadVersion: 1, metadata: Data(),
            restoresBackendSession: true, sourceURL: payload)])
        let destination = Delegate(project: f.project, skipped: ["memory"])
        let channel = Loopback(importer(f, Persistence(), Repository(), destination))
        _ = try await coordinator(
            value, channel, Persistence(), Repository(), Delegate(lease: value)).run(now: now)
        #expect(channel.opaqueIDs.isEmpty)
        #expect(await destination.activations.first?.manifest.effectiveBackendSessionID == nil)
    }

    @Test func missingDestinationDecisionFailsClosedToSkip() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let payload = f.root.appendingPathComponent("missing")
        try Data("missing".utf8).write(to: payload)
        let value = lease(f, "missing", payloads: [TransferBackendPayloadSource(
            itemID: "missing", backendID: .claudeCode, payloadVersion: 1, metadata: Data(),
            restoresBackendSession: true, sourceURL: payload)])
        let destination = Delegate(project: f.project)
        let channel = Loopback(importer(f, Persistence(), Repository(), destination))
        _ = try await coordinator(
            value, channel, Persistence(), Repository(), Delegate(lease: value)).run(now: now)
        #expect(channel.opaqueIDs.isEmpty)
        #expect(await destination.batchCalls == 1)
    }

    @Test func invalidOpaqueDescriptorRejectsBeforeBatch() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let destination = Delegate(project: f.project)
        let target = importer(f, Persistence(), Repository(), destination)
        let value = lease(f, "bad")
        let offer = TransferOffer(
            transferID: "bad", record: value.record, project: value.project,
            transcriptHeaderVersion: 1, availableBaseSHAs: [], knownItems: [],
            backendPayloadItems: [TransferBackendPayloadDescriptor(
                itemID: "../bad", backendID: .claudeCode, payloadVersion: 1, metadata: Data(),
                restoresBackendSession: true, byteCount: 1,
                sha256: String(repeating: "0", count: 64), chunkCount: 1)])
        guard case .transferReject(let rejection) =
                await target.receiveOffer(offer, from: "host-A").first else {
            Issue.record("expected reject"); return
        }
        #expect(rejection.reason == .verificationFailed)
        #expect(await destination.batchCalls == 0)
    }

    @Test func aDepartingDestinationRefusesAnOfferBeforeTakingAnyClaim() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "departing")
        let copy = try SessionHydrangeaCopy.prepare(lease: value, repository: Repository())
        defer { copy.cleanup() }
        let authority = HydrangeaTransferClaimAuthority()
        let persistence = Persistence()
        let destination = Delegate(project: f.project)
        let engine = HydrangeaTransferEngine(dependencies: .init(
            payloadDelegate: destination, persistence: persistence,
            repository: Repository(), transport: FenceTransport(),
            mirrorSource: EmptyHydrangeaTransferMirrorSource(),
            claimAuthority: authority, claimProjection: Projection(),
            projectFence: HydrangeaProjectMutationFence(),
            stagingRoot: f.destinationStaging, now: { self.now }))

        let replies = await engine.receiveOffer(
            copy.offer, from: "host-A", localHostDeparting: true)
        guard case .transferReject(let rejection) = replies.first, replies.count == 1 else {
            Issue.record("expected one reject"); return
        }
        #expect(rejection.reason == .departing)
        #expect(rejection.transferID == copy.offer.transferID)
        #expect((await authority.snapshot()).sessionIDs.isEmpty)
        #expect(try await persistence.allActiveTransfers().isEmpty)
        #expect(await destination.batchCalls == 0)

        // The same offer is accepted once the host is not leaving.
        guard case .transferAccept = (await engine.receiveOffer(
            copy.offer, from: "host-A")).first else {
            Issue.record("expected accept"); return
        }
    }

    @Test func theDepartingReasonRidesTheExistingReasonFieldAsItsRawString() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let reject = TransferReject(transferID: "t", reason: .departing)
        let json = try #require(String(data: try encoder.encode(reject), encoding: .utf8))
        #expect(json.contains(#""reason":"departing""#))        // An older peer reads it as an unknown raw reason, not an error.
        let decoded = try JSONDecoder().decode(TransferReject.self, from: Data(json.utf8))
        #expect(decoded.reason == .departing)
        #expect(!decoded.reason.message.isEmpty)
    }

    @Test func descriptorChunkMismatchRejects() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let target = importer(f, Persistence(), Repository(), Delegate(project: f.project))
        let value = lease(f, "mismatch")
        let descriptor = TransferBackendPayloadDescriptor(
            itemID: "opaque", backendID: .claudeCode, payloadVersion: 1, metadata: Data(),
            restoresBackendSession: false, byteCount: 1,
            sha256: String(repeating: "0", count: 64), chunkCount: 1)
        let offer = TransferOffer(
            transferID: "mismatch", record: value.record, project: value.project,
            transcriptHeaderVersion: 1, availableBaseSHAs: [], knownItems: [],
            backendPayloadItems: [descriptor])
        guard case .transferAccept = await target.receiveOffer(offer, from: "host-A").first else {
            Issue.record("expected accept"); return
        }
        let replies = await target.receiveChunk(TransferChunk(
            transferID: "mismatch", kind: .backendPayload, chunkIndex: 0, chunkCount: 2,
            sha256: descriptor.sha256, data: Data("x".utf8), itemID: "opaque"))
        guard case .transferReject(let rejection) = replies.first else {
            Issue.record("expected reject"); return
        }
        #expect(rejection.reason == .verificationFailed)
    }

    @Test func hardV2SourceNeverEmitsV1() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "v2")
        let channel = Loopback(importer(f, Persistence(), Repository(), Delegate(project: f.project)))
        _ = try await coordinator(
            value, channel, Persistence(), Repository(), Delegate(lease: value)).run(now: now)
        #expect(channel.offer?.formatVersion == SessionTransferFormat.version)
    }

    @Test func oldDestinationUpgradeMessageRestores() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "old")
        let source = Delegate(lease: value)
        await #expect(throws: SessionTransferError.rejected(
            .unsupportedFormat, message: TransferRejectReason.unsupportedFormatSourceMessage)) {
            _ = try await coordinator(
                value, RejectChannel(), Persistence(), Repository(), source).run(now: now)
        }
        guard let release = await source.releases.first,
              case .restore = release.outcome else { Issue.record("expected restore"); return }
    }

    @Test func v1OfferKeepsLegacyReplyDialect() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "legacy")
        let targetDelegate = Delegate(project: f.project)
        let target = importer(f, Persistence(), Repository(), targetDelegate)
        let sha = String(repeating: "0", count: 64)
        let offer = TransferOffer(
            transferID: "legacy", formatVersion: 1, record: value.record,
            project: value.project, transcriptHeaderVersion: 1,
            availableBaseSHAs: [], knownItems: [
                TransferItemDescriptor(
                    kind: .transcript, byteCount: 1, sha256: sha, chunkCount: 1),
                TransferItemDescriptor(
                    kind: .nativeTranscript, byteCount: 1, sha256: sha, chunkCount: 1),
            ])
        guard case .transferAccept(let accept) =
                await target.receiveOffer(offer, from: "host-A").first else {
            Issue.record("expected accept"); return
        }
        #expect(accept.alreadyHaveItems.contains(.nativeTranscript))
        #expect(accept.backendPayloadResume.isEmpty)
        #expect(accept.skippedBackendPayloadItemIDs.isEmpty)
        #expect(await targetDelegate.batchCalls == 1)
    }

    @Test func v1OfferReceivingNativeUsesLegacyResume() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "legacy-receive")
        let nativeDestination = f.root.appendingPathComponent("destination/native.jsonl")
        let targetDelegate = Delegate(
            project: f.project, destinations: ["nativeTranscript": nativeDestination])
        let target = importer(f, Persistence(), Repository(), targetDelegate)
        let sha = String(repeating: "0", count: 64)
        let offer = TransferOffer(
            transferID: "legacy-receive", formatVersion: 1, record: value.record,
            project: value.project, transcriptHeaderVersion: 1,
            availableBaseSHAs: [], knownItems: [
                TransferItemDescriptor(
                    kind: .transcript, byteCount: 1, sha256: sha, chunkCount: 1),
                TransferItemDescriptor(
                    kind: .nativeTranscript, byteCount: 1, sha256: sha, chunkCount: 1),
            ])
        guard case .transferAccept(let accept) =
                await target.receiveOffer(offer, from: "host-A").first else {
            Issue.record("expected accept"); return
        }
        #expect(accept.resumeFrom[.nativeTranscript] == 0)
        #expect(accept.backendPayloadResume.isEmpty)
        #expect(accept.skippedBackendPayloadItemIDs.isEmpty)
        #expect(await targetDelegate.batchCalls == 1)
    }

    @Test func nilDelegateDegradesInboundAndSource() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "nil")
        let target = importer(f, Persistence(), Repository(), nil)
        let offer = TransferOffer(
            transferID: "nil", record: value.record, project: value.project,
            transcriptHeaderVersion: 1, availableBaseSHAs: [], knownItems: [])
        guard case .transferReject(let rejection) =
                await target.receiveOffer(offer, from: "host-A").first else {
            Issue.record("expected reject"); return
        }
        #expect(rejection.reason == .transferUnavailable)
        let coordinator = SessionTransferCoordinator(
            request: TransferRequest(
                sessionID: value.record.sessionID, destinationDeviceID: "host-B"),
            transferID: "nil-source", payloadDelegate: nil, channel: RejectChannel(),
            persistence: Persistence(), repository: Repository())
        await #expect(throws: SessionTransferError.unavailable(
            "Session transfer is unavailable on this device.")) {
            _ = try await coordinator.run(now: now)
        }
    }

    @Test func duplicateLockRejectsBeforeAcquisition() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "second")
        let persistence = Persistence()
        try await persistence.beginTransfer(SessionTransferLock(
            transferID: "first", sessionID: value.record.sessionID, direction: .outbound,
            peerDeviceID: "other", state: .offering, createdAt: now, updatedAt: now))
        await #expect(throws: SessionTransferError.alreadyTransferring(value.record.sessionID)) {
            _ = try await coordinator(
                value, RejectChannel(), persistence, Repository(),
                Delegate(lease: value)).run(now: now)
        }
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

    @Test func commitIsIdempotent() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let destination = Delegate(project: f.project)
        let target = importer(f, Persistence(), Repository(), destination)
        let value = lease(f, "idempotent")
        _ = try await coordinator(
            value, Loopback(target), Persistence(), Repository(), Delegate(lease: value)).run(now: now)
        #expect(await target.receiveCommit("idempotent") == [.transferCommitted("idempotent")])
        #expect(await destination.activations.count == 1)
    }

    @Test func projectNotFoundRestoresSource() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "missing-project")
        let source = Delegate(lease: value)
        let channel = Loopback(importer(f, Persistence(), Repository(), Delegate()))
        await #expect(throws: SessionTransferError.rejected(
            .projectNotFound, message: TransferRejectReason.projectNotFound.message)) {
            _ = try await coordinator(
                value, channel, Persistence(), Repository(), source).run(now: now)
        }
        guard let release = await source.releases.first,
              case .restore = release.outcome else { Issue.record("expected restore"); return }
    }

    @Test func transcriptVersionMismatchRejects() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "version")
        let target = importer(f, Persistence(), Repository(), Delegate(project: f.project))
        let offer = TransferOffer(
            transferID: "version", record: value.record, project: value.project,
            transcriptHeaderVersion: 2, availableBaseSHAs: [], knownItems: [])
        guard case .transferReject(let rejection) =
                await target.receiveOffer(offer, from: "host-A").first else {
            Issue.record("expected reject"); return
        }
        #expect(rejection.reason == .versionMismatch)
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

    @Test func mirroredTranscriptIsAdoptedWithoutStreaming() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let mirrored = f.root.appendingPathComponent("mirror/transcript.jsonl")
        try FileManager.default.createDirectory(
            at: mirrored.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: f.transcript, to: mirrored)
        let target = importer(
            f, Persistence(), Repository(), Delegate(project: f.project),
            mirror: ClosureHydrangeaTransferMirrorSource { _, _, _ in mirrored })
        let value = lease(f, "mirror")
        let copy = try SessionHydrangeaCopy.prepare(lease: value, repository: Repository())
        defer { copy.cleanup() }
        guard case .transferAccept(let accept) =
                await target.receiveOffer(copy.offer, from: "host-A").first else {
            Issue.record("expected accept"); return
        }
        #expect(accept.alreadyHaveItems == [.transcript])
    }

    @Test func strandedReadyTransferActivatesExactlyOnce() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let persistence = Persistence()
        let destination = Delegate(project: f.project)
        let repository = Repository()
        let target = importer(f, persistence, repository, destination)
        let value = lease(f, "recover-activate")
        try await stageReady(value, into: target, repository: repository)
        #expect(await target.recoverableInboundTransfers().map(\.transferID) == [value.transferID])
        #expect(try await target.activateRecoveredTransfer(value.transferID) != nil)
        #expect(try await target.activateRecoveredTransfer(value.transferID) == nil)
        #expect(await destination.activations.count == 1)
    }

    @Test func strandedReadyTransferDiscardsExactlyOnce() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let persistence = Persistence()
        let destination = Delegate(project: f.project)
        let repository = Repository()
        let target = importer(f, persistence, repository, destination)
        let value = lease(f, "recover-discard")
        try await stageReady(value, into: target, repository: repository)
        try await target.discardRecoveredTransfer(value.transferID)
        try await target.discardRecoveredTransfer(value.transferID)
        #expect(await destination.discards.count == 1)
        #expect(try await persistence.transfer(transferID: value.transferID) == nil)
    }

    @Test func recoveredDiscardKeepsWriterWhenJournalClearFailsAndRetriesIdempotently() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let persistence = Persistence(clearFailures: 1)
        let destination = Delegate(project: f.project)
        let repository = Repository()
        let value = lease(f, "recover-discard-retry")
        try await stageReady(
            value, into: importer(f, persistence, repository, destination),
            repository: repository)
        let authority = HydrangeaTransferClaimAuthority()
        let engine = HydrangeaTransferEngine(dependencies: .init(
            payloadDelegate: destination, persistence: persistence, repository: repository,
            transport: CommitTransport(), mirrorSource: EmptyHydrangeaTransferMirrorSource(),
            claimAuthority: authority, claimProjection: Projection(),
            stagingRoot: f.destinationStaging, now: { self.now }))

        _ = try await engine.start()
        await #expect(throws: SessionTransferError.unavailable("clear failed")) {
            try await engine.discardRecoveredTransfer(value.transferID)
        }
        #expect((await authority.snapshot()).sessionIDs == [value.record.sessionID])
        #expect(try await persistence.transfer(transferID: value.transferID)?.state == .ready)

        try await engine.discardRecoveredTransfer(value.transferID)
        #expect((await authority.snapshot()).sessionIDs.isEmpty)
        #expect(try await persistence.transfer(transferID: value.transferID) == nil)
        #expect(await destination.discards.count == 1)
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

    @Test func tombstonedRecoveryRetainsJournalWhenDiscardFails() async throws {
        let persistence = Persistence()
        let repository = Repository(failDiscard: true)
        let lock = SessionTransferLock(
            transferID: "recover-retry", sessionID: SessionID(rawValue: "s1"),
            direction: .outbound, peerDeviceID: "host-B", state: .tombstoned,
            createdAt: now, updatedAt: now)
        try await persistence.beginTransfer(lock)
        let discarded = TransferDiscardWorktreeRequest(
            transferID: lock.transferID, sessionID: lock.sessionID,
            projectRoot: FileManager.default.temporaryDirectory,
            worktree: TransferStagedWorktree(
                path: FileManager.default.temporaryDirectory.appendingPathComponent("retry-me"),
                branch: "nucleic/recovery", baseSHA: "base"))
        #expect(await !SessionTransferCoordinator.recoverTombstoned(
            lock: lock, sourceWorktree: discarded, channel: CommitChannel(),
            persistence: persistence, repository: repository, now: now,
            timeout: .seconds(1)))
        #expect(try await persistence.transfer(transferID: lock.transferID)?.state == .tombstoned)
    }

    @Test func tombstonedRecoveryRetriesInProcessAndKeepsWriterUntilClearSucceeds() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let sessionID = SessionID(rawValue: "recovery-session")
        let lock = SessionTransferLock(
            transferID: "recovery-retry", sessionID: sessionID, direction: .outbound,
            peerDeviceID: "host-B", state: .tombstoned, createdAt: now, updatedAt: now)
        let recovery = TransferSourceRecoveryFacts(
            transferID: lock.transferID, sessionID: sessionID,
            destinationDeviceID: lock.peerDeviceID, originProjectID: f.project.projectID,
            projectRoot: f.root,
            worktree: TransferStagedWorktree(
                path: f.sourceWorktree, branch: "nucleic/recovery", baseSHA: "base"),
            tombstonedAt: now)
        let persistence = Persistence(clearFailures: 1, recoveryFacts: recovery)
        try await persistence.beginTransfer(lock)
        let repository = Repository()
        let delegate = Delegate()
        let transport = CommitTransport()
        let authority = HydrangeaTransferClaimAuthority()
        let projection = Projection()
        let engine = HydrangeaTransferEngine(dependencies: .init(
            payloadDelegate: delegate, persistence: persistence, repository: repository,
            transport: transport, mirrorSource: EmptyHydrangeaTransferMirrorSource(),
            claimAuthority: authority, claimProjection: projection,
            stagingRoot: f.destinationStaging, now: { self.now }))

        _ = try await engine.start()
        _ = await engine.recoverInterruptedTransfers()
        #expect(try await persistence.transfer(transferID: lock.transferID)?.state == .tombstoned)
        #expect((await authority.snapshot()).sessionIDs == [sessionID])
        #expect(await delegate.recoveredFinalizations.count == 1)

        _ = await engine.recoverInterruptedTransfers()
        #expect(try await persistence.transfer(transferID: lock.transferID) == nil)
        #expect((await authority.snapshot()).sessionIDs.isEmpty)
        let finalizations = await delegate.recoveredFinalizations
        #expect(finalizations.count == 2)
        #expect(finalizations.first == finalizations.last)
        #expect(await repository.discards == 2)
        #expect(await transport.opens == 2)
        #expect(await transport.closes == 2)
    }

    @Test func staleJournalCleanupFailureKeepsInboundAndOutboundWritersUntilRetry() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let cases: [(TransferDirection, SessionTransferState)] = [
            (.outbound, .offering),
            (.inbound, .staging),
        ]
        for (index, value) in cases.enumerated() {
            let sessionID = SessionID(rawValue: "stale-\(index)")
            let lock = SessionTransferLock(
                transferID: "stale-\(index)", sessionID: sessionID, direction: value.0,
                peerDeviceID: "host-B", state: value.1, createdAt: now, updatedAt: now)
            let persistence = Persistence(clearFailures: 1)
            try await persistence.beginTransfer(lock)
            let authority = HydrangeaTransferClaimAuthority()
            let engine = HydrangeaTransferEngine(dependencies: .init(
                payloadDelegate: nil, persistence: persistence, repository: Repository(),
                transport: CommitTransport(), mirrorSource: EmptyHydrangeaTransferMirrorSource(),
                claimAuthority: authority, claimProjection: Projection(),
                stagingRoot: f.destinationStaging, now: { self.now }))

            _ = try await engine.start()
            _ = await engine.recoverInterruptedTransfers()
            #expect(try await persistence.transfer(transferID: lock.transferID)?.state == value.1)
            #expect((await authority.snapshot()).sessionIDs == [sessionID])

            _ = await engine.recoverInterruptedTransfers()
            #expect(try await persistence.transfer(transferID: lock.transferID) == nil)
            #expect((await authority.snapshot()).sessionIDs.isEmpty)
        }
    }

    @Test func duplicateOpaqueResumeCursorRestoresInsteadOfTrapping() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "duplicate-resume")
        let source = Delegate(lease: value)
        await #expect(throws: SessionTransferError.unexpectedReply) {
            _ = try await coordinator(
                value, DuplicateResumeChannel(), Persistence(), Repository(), source).run(now: now)
        }
        guard let release = await source.releases.first,
              case .restore = release.outcome else {
            Issue.record("expected fail-closed restore"); return
        }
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

    /// Records, at every claim publication, whether the project was open to a reader. Release
    /// publishes the session snapshot first, so a correctly ordered engine never shows `true`.
    actor FenceProbingProjection: HydrangeaTransferClaimProjection {
        private let fence: HydrangeaProjectMutationFence
        private let projectUUID: UUID
        private(set) var snapshots: [HydrangeaTransferClaimSnapshot] = []
        private(set) var projectOpenAtPublish: [Bool] = []

        init(fence: HydrangeaProjectMutationFence, projectUUID: UUID) {
            self.fence = fence
            self.projectUUID = projectUUID
        }

        func publishTransferClaims(_ snapshot: HydrangeaTransferClaimSnapshot) async {
            snapshots.append(snapshot)
            let probe = await fence.tryAcquireReaders(projectUUIDs: [projectUUID])
            projectOpenAtPublish.append(!probe.projectUUIDs.isEmpty)
            await fence.releaseReader(probe)
        }

        /// Drops the bootstrap publication `start()` makes before any transfer — and so before any
        /// project writer exists — so the assertions read only the move's own publications.
        func forgetBootstrap() {
            snapshots.removeAll()
            projectOpenAtPublish.removeAll()
        }
    }

    @Test func projectFenceOutboundTakesTheProjectWriterBeforeTheSessionClaim() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "fence-outbound")
        let project = fenceProjectUUID(f.project.projectID)
        let fence = HydrangeaProjectMutationFence()
        let authority = HydrangeaTransferClaimAuthority()
        let transport = FenceTransport([
            Loopback(importer(f, Persistence(), Repository(), Delegate(project: f.project)))])
        let engine = HydrangeaTransferEngine(dependencies: .init(
            payloadDelegate: Delegate(lease: value), persistence: Persistence(),
            repository: Repository(), transport: transport,
            mirrorSource: EmptyHydrangeaTransferMirrorSource(),
            claimAuthority: authority, claimProjection: Projection(),
            projectFence: fence, resolveSessionProjectUUID: { _ in project },
            stagingRoot: f.destinationStaging, now: { self.now },
            makeTransferID: { "fence-outbound" }))

        // Another move already holds the transfer lane of the project this session lives in.
        let blocking = try await fence.acquireWriter(
            projectUUID: project, reason: "session-transfer-outbound", lane: .sessionTransfer)
        let move = Task {
            try await engine.transfer(TransferRequest(
                sessionID: value.record.sessionID, destinationDeviceID: "host-B"))
        }
        #expect(await waitUntilProjectWriterQueued(fence, projectUUID: project))

        // Project before session: the channel preflight has run and the outbound writer is
        // queued on the project, but no session claim has been taken.
        #expect(await transport.opens == 1)
        #expect((await authority.snapshot()).sessionIDs.isEmpty)

        await fence.releaseWriter(blocking)
        guard case .committed = try await move.value else {
            Issue.record("expected committed"); return
        }
        #expect((await authority.snapshot()).sessionIDs.isEmpty)
        let reopened = await fence.tryAcquireReaders(projectUUIDs: [project])
        #expect(reopened.projectUUIDs == [project])
        await fence.releaseReader(reopened)
    }

    @Test func projectFenceOutboundFailsBeforeTheClaimWhenTheProjectIsUnresolved() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "fence-unattached")
        let persistence = Persistence()
        let authority = HydrangeaTransferClaimAuthority()
        let transport = FenceTransport()
        let engine = HydrangeaTransferEngine(dependencies: .init(
            payloadDelegate: Delegate(lease: value), persistence: persistence,
            repository: Repository(), transport: transport,
            mirrorSource: EmptyHydrangeaTransferMirrorSource(),
            claimAuthority: authority, claimProjection: Projection(),
            projectFence: HydrangeaProjectMutationFence(),
            resolveSessionProjectUUID: { _ in nil },
            stagingRoot: f.destinationStaging, now: { self.now },
            makeTransferID: { "fence-unattached" }))

        // An unattributable move is the one no fence can protect, so it fails before the claim.
        await #expect(throws: SessionTransferError.unavailable(
            "This session isn't attached to a project on this Mac.")) {
            _ = try await engine.transfer(TransferRequest(
                sessionID: value.record.sessionID, destinationDeviceID: "host-B"))
        }
        #expect((await authority.snapshot()).sessionIDs.isEmpty)
        #expect(await transport.closes == 1)
        #expect(try await persistence.transfer(transferID: "fence-unattached") == nil)
    }

    @Test func projectFenceInboundTakesTheOffersProjectWriterBeforeTheClaim() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "fence-inbound")
        let copy = try SessionHydrangeaCopy.prepare(lease: value, repository: Repository())
        defer { copy.cleanup() }
        let project = fenceProjectUUID(copy.offer.project.projectID)
        let fence = HydrangeaProjectMutationFence()
        let authority = HydrangeaTransferClaimAuthority()
        // No session resolver is injected: inbound must take its project from the offer itself.
        let engine = HydrangeaTransferEngine(dependencies: .init(
            payloadDelegate: Delegate(project: f.project), persistence: Persistence(),
            repository: Repository(), transport: FenceTransport(),
            mirrorSource: EmptyHydrangeaTransferMirrorSource(),
            claimAuthority: authority, claimProjection: Projection(),
            projectFence: fence,
            stagingRoot: f.destinationStaging, now: { self.now }))

        let blocking = try await fence.acquireWriter(
            projectUUID: project, reason: "session-transfer-outbound", lane: .sessionTransfer)
        let accepting = Task { await engine.receiveOffer(copy.offer, from: "host-A") }
        #expect(await waitUntilProjectWriterQueued(fence, projectUUID: project))
        #expect((await authority.snapshot()).sessionIDs.isEmpty)

        await fence.releaseWriter(blocking)
        let replies = await accepting.value
        guard case .transferAccept = replies.first else {
            Issue.record("expected accept"); return
        }
        #expect((await authority.snapshot()).sessionIDs == [value.record.sessionID])
        // Staging holds both locks until the transfer resolves.
        #expect((await fence.tryAcquireReaders(projectUUIDs: [project])).projectUUIDs.isEmpty)
    }

    @Test func inboundOfferThatCannotTakeItsLocksInTimeIsRefusedWithoutLeavingAWaiter() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "admission-deadline")
        let copy = try SessionHydrangeaCopy.prepare(lease: value, repository: Repository())
        defer { copy.cleanup() }
        let project = fenceProjectUUID(copy.offer.project.projectID)
        let fence = HydrangeaProjectMutationFence()
        let authority = HydrangeaTransferClaimAuthority()
        let persistence = Persistence()
        let engine = HydrangeaTransferEngine(dependencies: .init(
            payloadDelegate: Delegate(project: f.project), persistence: persistence,
            repository: Repository(), transport: FenceTransport(),
            mirrorSource: EmptyHydrangeaTransferMirrorSource(),
            claimAuthority: authority, claimProjection: Projection(),
            projectFence: fence,
            stagingRoot: f.destinationStaging, now: { self.now },
            inboundAdmissionTimeout: .milliseconds(100)))

        // Another move holds this project's transfer lane for longer than the offer may wait.
        let blocking = try await fence.acquireWriter(
            projectUUID: project, reason: "session-transfer-outbound", lane: .sessionTransfer)
        let replies = await engine.receiveOffer(copy.offer, from: "host-A")
        guard case .transferReject(let reject) = replies.first else {
            Issue.record("expected reject"); return
        }
        #expect(reject.message == HydrangeaTransferEngine.busyMessage)
        // The expired waiter was withdrawn rather than left queued behind the holder...
        #expect(await fence.hasPendingWriter(projectUUID: project) == false)
        #expect((await authority.snapshot()).sessionIDs.isEmpty)
        #expect(try await persistence.allActiveTransfers().isEmpty)
        // ...so the project reopens the moment the holder lets go.
        await fence.releaseWriter(blocking)
        let reopened = await fence.tryAcquireReaders(projectUUIDs: [project])
        #expect(reopened.projectUUIDs == [project])
        await fence.releaseReader(reopened)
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

    @Test func recoveryLeavesALiveOutboundTransferAlone() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "live-outbound")
        let persistence = Persistence()
        let delegate = Delegate(lease: value)
        let project = UUID()
        let engine = HydrangeaTransferEngine(dependencies: .init(
            payloadDelegate: delegate, persistence: persistence, repository: Repository(),
            transport: FenceTransport([SilentChannel()]),
            mirrorSource: EmptyHydrangeaTransferMirrorSource(),
            claimAuthority: HydrangeaTransferClaimAuthority(), claimProjection: Projection(),
            projectFence: HydrangeaProjectMutationFence(),
            resolveSessionProjectUUID: { _ in project },
            stagingRoot: f.destinationStaging, now: { self.now },
            makeTransferID: { "live-outbound" },
            coordinatorConfig: .init(replyTimeout: .milliseconds(600))))
        let move = Task {
            try await engine.transfer(TransferRequest(
                sessionID: value.record.sessionID, destinationDeviceID: "host-B"))
        }
        #expect(await eventually {
            (try? await persistence.transfer(transferID: "live-outbound")) != nil
        })

        // A peer change mid-offer. The move is the one waiting on its destination; recovery must
        // neither clear its row nor queue behind its writer.
        _ = await engine.recoverInterruptedTransfers()
        #expect(try await persistence.transfer(transferID: "live-outbound")?.state == .offering)

        // The move then ends on its own terms: the silent destination times out and the chat is
        // restored, exactly as it would have been with no peer change at all.
        await #expect(throws: SessionTransferError.disconnected(
            "the other Mac stopped responding")) {
            _ = try await move.value
        }
        guard let release = await delegate.releases.first,
              case .restore = release.outcome else { Issue.record("expected restore"); return }
    }

    /// The source died (or stopped) mid-stream. Never having heard `ready`, it cannot have
    /// tombstoned its copy, so the destination may discard what it has and let go.
    @Test func aSourceThatGoesQuietBeforeReadyIsDiscardedAndReleased() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "quiet-source")
        let copy = try SessionHydrangeaCopy.prepare(lease: value, repository: Repository())
        defer { copy.cleanup() }
        let project = fenceProjectUUID(copy.offer.project.projectID)
        let persistence = Persistence()
        let fence = HydrangeaProjectMutationFence()
        let authority = HydrangeaTransferClaimAuthority()
        let engine = inboundEngine(
            f, persistence: persistence, delegate: Delegate(project: f.project),
            fence: fence, authority: authority, idle: .milliseconds(150))
        guard case .transferAccept = (await engine.receiveOffer(copy.offer, from: "host-A")).first
        else { Issue.record("expected accept"); return }
        #expect((await fence.tryAcquireReaders(projectUUIDs: [project])).projectUUIDs.isEmpty)

        #expect(await eventually {
            (try? await persistence.transfer(transferID: "quiet-source")) == nil
        })
        #expect(await eventually { (await authority.snapshot()).sessionIDs.isEmpty })
        let reopened = await fence.tryAcquireReaders(projectUUIDs: [project])
        #expect(reopened.projectUUIDs == [project])
        await fence.releaseReader(reopened)
        #expect(!FileManager.default.fileExists(
            atPath: f.destinationStaging.appendingPathComponent("quiet-source").path))
    }

    /// The source went away after `ready` and before its commit. Only the user can say whether to
    /// keep the staged copy, so it is offered to them — and the project is not held meanwhile.
    @Test func aStagedArrivalWhoseSourceNeverCommitsFreesTheProjectAndAsksTheUser() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "stranded")
        let sessionID = value.record.sessionID
        let copy = try SessionHydrangeaCopy.prepare(lease: value, repository: Repository())
        defer { copy.cleanup() }
        let project = fenceProjectUUID(copy.offer.project.projectID)
        let persistence = Persistence()
        let fence = HydrangeaProjectMutationFence()
        let authority = HydrangeaTransferClaimAuthority()
        let delegate = Delegate(project: f.project)
        let engine = inboundEngine(
            f, persistence: persistence, delegate: delegate, fence: fence, authority: authority,
            commit: .milliseconds(400))
        guard case .transferAccept(let accept) =
            (await engine.receiveOffer(copy.offer, from: "host-A")).first
        else { Issue.record("expected accept"); return }
        _ = try await copy.buildBundle(haveSHAs: accept.haveSHAs)
        var sawReady = false
        for identity in copy.streamOrder {
            guard let item = copy.item(identity) else { continue }
            let data = try Data(contentsOf: item.url)
            for index in 0..<item.chunkCount {
                let lower = index * TransferChunk.maxDataBytes
                let upper = min(lower + TransferChunk.maxDataBytes, data.count)
                let replies = await engine.receiveChunk(TransferChunk(
                    transferID: value.transferID, kind: identity.kind, chunkIndex: index,
                    chunkCount: item.chunkCount, sha256: item.sha256,
                    data: data.subdata(in: lower..<upper), itemID: identity.itemID))
                if replies.contains(where: { if case .transferReady = $0 { true } else { false } }) {
                    sawReady = true
                }
            }
        }
        #expect(sawReady)

        // Staged: the project is open again although the move is unresolved; the chat stays
        // claimed. While the source could still commit, the arrival is not offered to the user.
        let open = await fence.tryAcquireReaders(projectUUIDs: [project])
        #expect(open.projectUUIDs == [project])
        await fence.releaseReader(open)
        #expect((await authority.snapshot()).sessionIDs == [sessionID])
        #expect(await engine.recoverableInboundTransfers().isEmpty)

        #expect(await eventually { await delegate.stranded.map(\.transferID) == ["stranded"] })
        #expect(await engine.recoverableInboundTransfers().map(\.transferID) == ["stranded"])

        // The user keeps it: activation lands it and the claim goes with it.
        try await engine.activateRecoveredTransfer("stranded")
        #expect(await delegate.activations.count == 1)
        #expect((await authority.snapshot()).sessionIDs.isEmpty)
    }

    /// Records what the source sends and never answers — a destination that has gone quiet.
    final class SilentChannel: TransferChannel, @unchecked Sendable {
        let stream: AsyncStream<TransferReply>
        let continuation: AsyncStream<TransferReply>.Continuation
        private(set) var sent: [ClientMsg] = []
        init() { (stream, continuation) = AsyncStream.makeStream() }
        func send(_ message: ClientMsg) async { sent.append(message) }
        func replies() -> AsyncStream<TransferReply> { stream }
    }

    @Test func unresponsiveDestinationRestoresTheSourceAndCancelsTheOffer() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let persistence = Persistence()
        let value = lease(f, "silent")
        let delegate = Delegate(lease: value)
        let channel = SilentChannel()
        let coordinator = SessionTransferCoordinator(
            request: TransferRequest(
                sessionID: value.record.sessionID, destinationDeviceID: "host-B"),
            transferID: value.transferID, payloadDelegate: delegate, channel: channel,
            persistence: persistence, repository: Repository(),
            config: .init(replyTimeout: .milliseconds(100)))

        await #expect(throws: SessionTransferError.disconnected(
            "the other Mac stopped responding")) {
            _ = try await coordinator.run(now: now)
        }
        // The session comes back instead of staying detached, the journal is clear, and the
        // destination is told to drop whatever it admitted.
        guard let release = await delegate.releases.first,
              case .restore = release.outcome else { Issue.record("expected restore"); return }
        #expect(try await persistence.transfer(transferID: "silent") == nil)
        #expect(channel.sent.contains {
            if case .transferCancel("silent") = $0 { true } else { false }
        })
    }

    @Test func projectFenceHoldsTheProjectWriterOnlyUntilTheTombstone() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "fence-release-order")
        let project = fenceProjectUUID(f.project.projectID)
        let fence = HydrangeaProjectMutationFence()
        let projection = FenceProbingProjection(fence: fence, projectUUID: project)
        let engine = HydrangeaTransferEngine(dependencies: .init(
            payloadDelegate: Delegate(lease: value), persistence: Persistence(),
            repository: Repository(),
            transport: FenceTransport([
                Loopback(importer(f, Persistence(), Repository(), Delegate(project: f.project)))]),
            mirrorSource: EmptyHydrangeaTransferMirrorSource(),
            claimAuthority: HydrangeaTransferClaimAuthority(), claimProjection: projection,
            projectFence: fence, resolveSessionProjectUUID: { _ in project },
            stagingRoot: f.destinationStaging, now: { self.now },
            makeTransferID: { "fence-release-order" }))

        _ = try await engine.start()
        await projection.forgetBootstrap()

        guard case .committed = try await engine.transfer(TransferRequest(
            sessionID: value.record.sessionID, destinationDeviceID: "host-B")) else {
            Issue.record("expected committed"); return
        }
        // The claim is published while the project writer is held — project before session — but
        // the writer goes back at the tombstone, the source's last change to the project. So the
        // final release publishes with the project already open: from the tombstone on, the move
        // waits only on the other Mac and must not keep the project fenced while it does.
        #expect(await projection.snapshots.count >= 2)
        #expect(await projection.projectOpenAtPublish.first == false)
        #expect(await projection.projectOpenAtPublish.last == true)
        let reopened = await fence.tryAcquireReaders(projectUUIDs: [project])
        #expect(reopened.projectUUIDs == [project])
        await fence.releaseReader(reopened)
    }

    @Test func projectFenceCommittedButUnconfirmedRetainsOnlyTheSessionClaim() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "fence-unconfirmed")
        let sessionID = value.record.sessionID
        let project = fenceProjectUUID(f.project.projectID)
        let recovery = TransferSourceRecoveryFacts(
            transferID: value.transferID, sessionID: sessionID,
            destinationDeviceID: "host-B", originProjectID: f.project.projectID,
            projectRoot: f.root,
            worktree: TransferStagedWorktree(
                path: f.sourceWorktree, branch: "nucleic/portable-transfer", baseSHA: "base"),
            tombstonedAt: now)
        let persistence = Persistence(clearFailures: 1, recoveryFacts: recovery)
        let channel = Loopback(importer(f, Persistence(), Repository(), Delegate(project: f.project)))
        channel.disconnectOnCommit = true
        let fence = HydrangeaProjectMutationFence()
        let authority = HydrangeaTransferClaimAuthority()
        let engine = HydrangeaTransferEngine(dependencies: .init(
            payloadDelegate: Delegate(lease: value), persistence: persistence,
            repository: Repository(), transport: FenceTransport([channel]),
            mirrorSource: EmptyHydrangeaTransferMirrorSource(),
            claimAuthority: authority, claimProjection: Projection(),
            projectFence: fence, resolveSessionProjectUUID: { _ in project },
            stagingRoot: f.destinationStaging, now: { self.now },
            makeTransferID: { "fence-unconfirmed" }))

        await #expect(throws: SessionTransferError.committedButUnconfirmed) {
            _ = try await engine.transfer(TransferRequest(
                sessionID: sessionID, destinationDeviceID: "host-B"))
        }
        // The tombstone keeps the chat claimed until the destination confirms, but the project is
        // open again: a destination that never answers must not fence the project indefinitely.
        // The held claim still attributes the row, so capture elsewhere stays open too.
        #expect((await authority.snapshot()).sessionIDs == [sessionID])
        let open = await fence.tryAcquireReaders(projectUUIDs: [project])
        #expect(open.projectUUIDs == [project])
        await fence.releaseReader(open)
        #expect(!(await engine.hasUnresolvedActiveTransferProjects()))

        // A recovery pass that cannot clear the journal keeps the claim and still leaves the
        // project open; the retry returns the claim.
        _ = await engine.recoverInterruptedTransfers()
        #expect((await authority.snapshot()).sessionIDs == [sessionID])
        let stillOpen = await fence.tryAcquireReaders(projectUUIDs: [project])
        #expect(stillOpen.projectUUIDs == [project])
        await fence.releaseReader(stillOpen)

        _ = await engine.recoverInterruptedTransfers()
        #expect(try await persistence.transfer(transferID: value.transferID) == nil)
        #expect((await authority.snapshot()).sessionIDs.isEmpty)
        let reopened = await fence.tryAcquireReaders(projectUUIDs: [project])
        #expect(reopened.projectUUIDs == [project])
        await fence.releaseReader(reopened)
    }

    @Test func projectFenceUnresolvedActiveTransferClosesAllPeriodicCapture() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let sessionID = SessionID(rawValue: "legacy-row")
        let project = UUID()
        let legacy = Persistence()
        try await legacy.beginTransfer(SessionTransferLock(
            transferID: "legacy", sessionID: sessionID, direction: .outbound,
            peerDeviceID: "host-B", state: .offering, createdAt: now, updatedAt: now))

        // Unknown is not permission to capture: one unattributable row closes every project.
        #expect(await fenceEngine(f, persistence: legacy, fence: HydrangeaProjectMutationFence())
            .hasUnresolvedActiveTransferProjects())
        // A resolver that can name the session's project reopens the cadence.
        #expect(!(await fenceEngine(
            f, persistence: legacy, fence: HydrangeaProjectMutationFence(),
            resolve: { _ in project }).hasUnresolvedActiveTransferProjects()))

        // So does a row that carries its own project identity, with no resolver at all.
        let persisted = Persistence()
        try await persisted.beginTransfer(SessionTransferLock(
            transferID: "persisted", sessionID: sessionID, direction: .outbound,
            peerDeviceID: "host-B", state: .offering, createdAt: now, updatedAt: now,
            projectUUID: project))
        #expect(!(await fenceEngine(
            f, persistence: persisted, fence: HydrangeaProjectMutationFence())
            .hasUnresolvedActiveTransferProjects()))

        // And a build with no fence keeps the pre-fence cadence untouched.
        #expect(!(await fenceEngine(f, persistence: legacy, fence: nil)
            .hasUnresolvedActiveTransferProjects()))
    }

    /// The evidence the producer logs when it closes capture: which rows it could not attribute,
    /// or that the journal itself was unreadable. A silent halt reads as an idle cadence.
    @Test func projectFenceReportsWhichActiveRowsClosedPeriodicCapture() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let legacy = Persistence()
        for transferID in ["legacy-b", "legacy-a"] {
            try await legacy.beginTransfer(SessionTransferLock(
                transferID: transferID, sessionID: SessionID(rawValue: transferID),
                direction: .outbound, peerDeviceID: "host-B", state: .offering,
                createdAt: now, updatedAt: now))
        }
        let unresolved = await fenceEngine(
            f, persistence: legacy, fence: HydrangeaProjectMutationFence())
            .unresolvedActiveTransferProjects()
        #expect(unresolved.closesCapture)
        #expect(unresolved.transferIDs == ["legacy-a", "legacy-b"])
        #expect(!unresolved.persistenceReadFailed)

        // A read failure closes capture for a different reason, and says so rather than naming
        // rows it never managed to read.
        let unreadable = await HydrangeaTransferEngine(dependencies: .init(
            payloadDelegate: nil, persistence: UnreadableTransferJournal(),
            repository: Repository(), transport: FenceTransport(),
            mirrorSource: EmptyHydrangeaTransferMirrorSource(),
            claimAuthority: HydrangeaTransferClaimAuthority(), claimProjection: Projection(),
            projectFence: HydrangeaProjectMutationFence(), resolveSessionProjectUUID: nil,
            stagingRoot: f.destinationStaging, now: { self.now }))
            .unresolvedActiveTransferProjects()
        #expect(unreadable.closesCapture)
        #expect(unreadable.persistenceReadFailed)
        #expect(unreadable.transferIDs.isEmpty)
    }

    /// The ordinary in-process move: the engine resolved this transfer's project before it locked
    /// anything and still holds that writer, while the host's session -> project map has since
    /// dropped the moving session. The held claim is the answer — asking the map first is what
    /// made a routine outbound transfer close periodic capture for every project on the Mac.
    @Test func projectFenceHeldInProcessClaimNamesAProjectlessActiveRow() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let value = lease(f, "fence-held-claim")
        let sessionID = value.record.sessionID
        let project = fenceProjectUUID(f.project.projectID)
        let sibling = UUID()
        let recovery = TransferSourceRecoveryFacts(
            transferID: value.transferID, sessionID: sessionID,
            destinationDeviceID: "host-B", originProjectID: f.project.projectID,
            projectRoot: f.root,
            worktree: TransferStagedWorktree(
                path: f.sourceWorktree, branch: "nucleic/portable-transfer", baseSHA: "base"),
            tombstonedAt: now)
        let persistence = Persistence(clearFailures: 1, recoveryFacts: recovery)
        let channel = Loopback(importer(f, Persistence(), Repository(), Delegate(project: f.project)))
        channel.disconnectOnCommit = true
        let fence = HydrangeaProjectMutationFence()
        let resolver = ForgetfulProjectResolver(project: project)
        let engine = HydrangeaTransferEngine(dependencies: .init(
            payloadDelegate: Delegate(lease: value), persistence: persistence,
            repository: Repository(), transport: FenceTransport([channel]),
            mirrorSource: EmptyHydrangeaTransferMirrorSource(),
            claimAuthority: HydrangeaTransferClaimAuthority(), claimProjection: Projection(),
            projectFence: fence, resolveSessionProjectUUID: { _ in await resolver.resolve() },
            stagingRoot: f.destinationStaging, now: { self.now },
            makeTransferID: { "fence-held-claim" }))

        await #expect(throws: SessionTransferError.committedButUnconfirmed) {
            _ = try await engine.transfer(TransferRequest(
                sessionID: sessionID, destinationDeviceID: "host-B"))
        }
        // The row left behind is exactly the shape that used to read as unattributable: still
        // active, carrying no project of its own, and naming a session the host no longer maps.
        let row = try #require(try await persistence.transfer(transferID: "fence-held-claim"))
        #expect(row.state.isActive)
        #expect(row.projectUUID == nil)
        await resolver.forget()

        #expect(!(await engine.hasUnresolvedActiveTransferProjects()))
        #expect(await engine.unresolvedActiveTransferProjects().transferIDs.isEmpty)
        // Capture closes only around the project actually being moved; every sibling project on
        // this Mac keeps its cadence.
        let elsewhere = await fence.tryAcquireReaders(projectUUIDs: [sibling])
        #expect(elsewhere.projectUUIDs == [sibling])
        await fence.releaseReader(elsewhere)
    }

    /// Answers the project once — the way a host map does while the session is still attached —
    /// then goes blind, as it does the moment the transfer detaches the session.
    private actor ForgetfulProjectResolver {
        private var project: UUID?

        init(project: UUID) { self.project = project }

        func resolve() -> UUID? { project }
        func forget() { project = nil }
    }

    /// Every read fails: the one state in which the engine cannot prove no unattributable row
    /// exists, which is not the same as proving there is one.
    private struct UnreadableTransferJournal: HydrangeaTransferPersistence {
        private struct Unreadable: Error {}

        func beginTransfer(_ lock: SessionTransferLock) async throws { throw Unreadable() }
        func updateTransferState(
            transferID: String, to state: SessionTransferState, at: Date
        ) async throws { throw Unreadable() }
        func tombstoneSource(_ request: TransferSourceTombstoneRequest) async throws {
            throw Unreadable()
        }
        func activateDestination(_ activation: TransferDestinationActivation) async throws {
            throw Unreadable()
        }
        func clearTransfer(transferID: String) async throws { throw Unreadable() }
        func transfer(transferID: String) async throws -> SessionTransferLock? {
            throw Unreadable()
        }
        func activeTransfer(sessionID: SessionID) async throws -> SessionTransferLock? {
            throw Unreadable()
        }
        func allActiveTransfers() async throws -> [SessionTransferLock] { throw Unreadable() }
        func sourceRecoveryFacts(
            transferID: String
        ) async throws -> TransferSourceRecoveryFacts? { throw Unreadable() }
    }

    @Test func projectFenceLockPersistsProjectUUIDAndReadsLegacyRowsAsNil() throws {
        let project = UUID()
        let lock = SessionTransferLock(
            transferID: "persisted", sessionID: SessionID(rawValue: "s1"), direction: .outbound,
            peerDeviceID: "host-B", state: .offering, createdAt: now, updatedAt: now,
            projectUUID: project)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encoded = try encoder.encode(lock)
        let round = try decoder.decode(SessionTransferLock.self, from: encoded)
        #expect(round == lock)
        #expect(round.projectUUID == project)

        // A row written before the column existed still decodes, and stays unattributed.
        var legacy = (try JSONSerialization.jsonObject(with: encoded) as? [String: Any]) ?? [:]
        #expect(legacy["projectUUID"] != nil)
        legacy.removeValue(forKey: "projectUUID")
        let decoded = try decoder.decode(
            SessionTransferLock.self,
            from: try JSONSerialization.data(withJSONObject: legacy))
        #expect(decoded.projectUUID == nil)
        #expect(decoded.transferID == lock.transferID)
    }

    private func fenceEngine(
        _ f: Fixture,
        persistence: Persistence,
        fence: HydrangeaProjectMutationFence?,
        resolve: (@Sendable (SessionID) async -> UUID?)? = nil
    ) -> HydrangeaTransferEngine {
        HydrangeaTransferEngine(dependencies: .init(
            payloadDelegate: nil, persistence: persistence, repository: Repository(),
            transport: FenceTransport(), mirrorSource: EmptyHydrangeaTransferMirrorSource(),
            claimAuthority: HydrangeaTransferClaimAuthority(), claimProjection: Projection(),
            projectFence: fence, resolveSessionProjectUUID: resolve,
            stagingRoot: f.destinationStaging, now: { self.now }))
    }

    private func fenceProjectUUID(_ projectID: ProjectID) -> UUID {
        UUID(uuidString: projectID.rawValue)
            ?? HydrangeaService.derivedUUID(fromLegacyID: projectID.rawValue)
    }

    private func waitUntilProjectWriterQueued(
        _ fence: HydrangeaProjectMutationFence, projectUUID: UUID
    ) async -> Bool {
        for _ in 0..<1_000 {
            if await fence.hasPendingWriter(projectUUID: projectUUID) { return true }
            await Task.yield()
        }
        return await fence.hasPendingWriter(projectUUID: projectUUID)
    }
}
