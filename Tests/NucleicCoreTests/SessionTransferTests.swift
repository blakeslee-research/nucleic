import Foundation
import Testing
import NucleicProtocol

@testable import NucleicCore

@Suite struct SessionTransferTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    final class LoopbackChannel: TransferChannel, @unchecked Sendable {
        private let importer: SessionTransferImporter
        private let sourceDeviceID: String
        private let stream: AsyncStream<TransferReply>
        private let continuation: AsyncStream<TransferReply>.Continuation
        var dropOnCommit = false
        var swallowCommit = false
        private(set) var transcriptChunkSends = 0
        private(set) var backendChunkSends = 0
        private(set) var offer: TransferOffer?

        init(importer: SessionTransferImporter, sourceDeviceID: String = "host-A") {
            self.importer = importer; self.sourceDeviceID = sourceDeviceID
            (stream, continuation) = AsyncStream.makeStream()
        }

        func send(_ message: ClientMsg) async {
            if case .transferOffer(let value) = message { offer = value }
            if case .transferChunk(let chunk) = message {
                if chunk.kind == .transcript { transcriptChunkSends += 1 }
                if chunk.kind == .backendPayload { backendChunkSends += 1 }
            }
            if swallowCommit, case .transferCommit = message {
                continuation.yield(.disconnected("peer offline")); return
            }
            if dropOnCommit, case .transferCommit(let transferID) = message {
                _ = await importer.receiveCommit(transferID)
                continuation.yield(.disconnected("peer offline")); return
            }
            let replies: [HostMsg]
            switch message {
            case .transferOffer(let offer): replies = await importer.receiveOffer(offer, from: sourceDeviceID)
            case .transferChunk(let chunk): replies = await importer.receiveChunk(chunk)
            case .transferCommit(let transferID): replies = await importer.receiveCommit(transferID)
            case .transferCancel(let transferID): await importer.receiveCancel(transferID); replies = []
            default: replies = []
            }
            for reply in replies { continuation.yield(Self.map(reply)) }
        }

        func replies() -> AsyncStream<TransferReply> { stream }

        private static func map(_ message: HostMsg) -> TransferReply {
            switch message {
            case .transferAccept(let value): .accept(value)
            case .transferReject(let value): .reject(value)
            case .transferReady(let transferID): .ready(transferID)
            case .transferCommitted(let transferID): .committed(transferID)
            case .transferChunkAck(let value): .chunkAck(value)
            default: .disconnected("unexpected")
            }
        }
    }

    final class RejectChannel: TransferChannel, @unchecked Sendable {
        private let stream: AsyncStream<TransferReply>
        private let continuation: AsyncStream<TransferReply>.Continuation
        init() { (stream, continuation) = AsyncStream.makeStream() }
        func send(_ message: ClientMsg) async {
            if case .transferOffer(let offer) = message {
                continuation.yield(.reject(TransferReject(
                    transferID: offer.transferID, reason: .unsupportedFormat,
                    message: "Unsupported session transfer format.")))
            }
        }
        func replies() -> AsyncStream<TransferReply> { stream }
    }

    actor PayloadDelegate: HydrangeaTransferPayloadDelegate {
        let sourceLease: TransferSourceLease?
        let destinationProject: TransferDestinationProject?
        let nativeRoot: URL?
        private(set) var releases: [TransferSourceLeaseRelease] = []
        private(set) var activations: [TransferDestinationActivation] = []
        private(set) var discards: [TransferDestinationDiscard] = []
        private(set) var destinationBatchCalls = 0

        init(
            sourceLease: TransferSourceLease? = nil,
            destinationProject: TransferDestinationProject? = nil,
            nativeRoot: URL? = nil
        ) {
            self.sourceLease = sourceLease; self.destinationProject = destinationProject
            self.nativeRoot = nativeRoot
        }

        func acquireTransferSourceLease(
            _ request: TransferSourceLeaseRequest
        ) async -> TransferSourceLeaseAcquisition {
            guard let sourceLease else {
                return TransferSourceLeaseAcquisition(
                    eligibility: .unavailable, message: "No source payload delegate.")
            }
            return TransferSourceLeaseAcquisition(eligibility: .eligible, lease: sourceLease)
        }
        func releaseTransferSourceLease(_ release: TransferSourceLeaseRelease) async {
            releases.append(release)
        }
        func resolveTransferDestinationProject(
            _ request: TransferDestinationProjectRequest
        ) async -> TransferDestinationProjectResolution {
            destinationProject.map(TransferDestinationProjectResolution.resolved) ?? .projectNotFound
        }
        func resolveTransferPayloadDestinations(
            _ request: TransferPayloadDestinationBatchRequest
        ) async -> TransferPayloadDestinationBatchResult {
            destinationBatchCalls += 1
            return TransferPayloadDestinationBatchResult(decisions: request.items.map { item in
                guard let nativeRoot,
                      item.itemID == TransferBackendPayloadSource.claudeNativeTranscriptItemID
                        || item.itemID == "nativeTranscript"
                else {
                    return TransferPayloadDestinationDecision(
                        itemID: item.itemID, disposition: .skip, message: "unsupported")
                }
                let name = request.record.backendSessionID ?? item.itemID
                return TransferPayloadDestinationDecision(
                    itemID: item.itemID, disposition: .receive,
                    destinationURL: nativeRoot.appendingPathComponent("\(name).jsonl"))
            })
        }
        func activateTransferredSession(_ activation: TransferDestinationActivation) async {
            activations.append(activation)
        }
        func discardTransferredSession(_ discard: TransferDestinationDiscard) async throws {
            discards.append(discard)
            try? FileManager.default.removeItem(at: discard.manifest.transcriptURL.deletingLastPathComponent())
            for payload in discard.manifest.payloads {
                if let destinationURL = payload.destinationURL { try? FileManager.default.removeItem(at: destinationURL) }
            }
        }
    }

    private func makeSource() async throws -> (
        repo: GitTestRepo, wm: GitWorktreeManager, project: Project, worktree: Worktree,
        session: Session, transcript: URL, tip: String, store: GRDBMetadataStore, stagingRoot: URL
    ) {
        let repo = try await GitTestRepo()
        let wm = GitWorktreeManager(); let project = repo.project()
        let worktree = try await wm.create(
            for: SessionID(rawValue: "s1"), in: project, base: "main", slug: "feature")
        try repo.write("code.txt", "committed work\n", in: worktree.path)
        try await repo.run(["add", "-A"], in: worktree.path)
        try await repo.run(["commit", "-m", "work"], in: worktree.path)
        try await wm.finalize(
            worktree, commit: .auto(message: "nucleic: transfer snapshot"), onCommit: nil)
        let tip = try await repo.revParse("HEAD", in: worktree.path)

        let transcript = URL(fileURLWithPath: repo.container).appendingPathComponent("transcript.jsonl")
        let writer = try TranscriptWriter(url: transcript, header: SessionHeader(
            sessionID: SessionID(rawValue: "s1"), backend: .claudeCode,
            backendSessionID: "native-1", worktree: worktree.path,
            model: "claude-opus-4-8", createdAt: now))
        try await writer.append(AgentEvent(
            sessionID: SessionID(rawValue: "s1"), seq: 0, at: now, backend: .claudeCode,
            nativeType: nil,
            kind: .assistantText(TextChunk(messageID: "m", text: "hello", isPartial: false))))
        try await writer.close()
        let session = Session(
            id: SessionID(rawValue: "s1"), projectID: project.id, backend: .claudeCode,
            backendSessionID: "native-1", title: "feature work", status: .awaitingInput,
            worktreePath: worktree.path, branch: worktree.branch, baseSHA: worktree.baseSHA,
            model: "claude-opus-4-8", effort: "high", lastSeq: 1,
            transcriptPath: transcript.path, createdAt: now, updatedAt: now)
        let store = try GRDBMetadataStore(path: nil)
        try await store.saveProject(project); try await store.saveSession(session)
        return (
            repo, wm, project, worktree, session, transcript, tip, store,
            URL(fileURLWithPath: repo.container).appendingPathComponent("xfer-src"))
    }

    private func makeDestination(cloning sourceRoot: String) async throws -> (
        project: Project, wm: GitWorktreeManager, store: GRDBMetadataStore,
        transcriptsRoot: URL, stagingRoot: URL, container: String
    ) {
        let container = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-dest-\(UUID().uuidString)")
        let root = (container as NSString).appendingPathComponent("repo")
        try FileManager.default.createDirectory(atPath: container, withIntermediateDirectories: true)
        try await GitRunner().checked(["clone", sourceRoot, root], in: container)
        let project = Project(
            id: .generate(), name: "dest", rootPath: root,
            defaultBranch: "main", createdAt: now)
        let store = try GRDBMetadataStore(path: nil); try await store.saveProject(project)
        return (
            project, GitWorktreeManager(), store,
            URL(fileURLWithPath: container).appendingPathComponent("sessions"),
            URL(fileURLWithPath: container).appendingPathComponent("xfer-dest"), container)
    }

    private func descriptor(_ project: Project, rootCommit: String?) -> ProjectDescriptor {
        ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: rootCommit,
            normalizedRemote: nil, defaultBranch: project.defaultBranch.value)
    }

    private func destinationDTO(
        _ project: Project, transcriptsRoot: URL
    ) -> TransferDestinationProject {
        TransferDestinationProject(
            projectID: project.id, root: URL(fileURLWithPath: project.rootPath),
            defaultBranch: project.defaultBranch.value,
            worktreeBase: URL(fileURLWithPath: project.resolvedWorktreeBase),
            transcriptsRoot: transcriptsRoot)
    }

    private func sourceLease(
        source: (
            repo: GitTestRepo, wm: GitWorktreeManager, project: Project, worktree: Worktree,
            session: Session, transcript: URL, tip: String, store: GRDBMetadataStore, stagingRoot: URL
        ), transferID: String, rootCommit: String?, nativeURL: URL? = nil,
        transcriptVersion: Int = SessionHeader.currentVersion
    ) -> TransferSourceLease {
        let session = source.session
        var payloads: [TransferBackendPayloadSource] = []
        if let nativeURL {
            payloads.append(TransferBackendPayloadSource(
                itemID: TransferBackendPayloadSource.claudeNativeTranscriptItemID,
                backendID: .claudeCode, payloadVersion: 1, metadata: Data(),
                restoresBackendSession: true, sourceURL: nativeURL))
        }
        let leaseID = UUID()
        return TransferSourceLease(
            leaseID: leaseID, transferID: transferID,
            record: SessionTransferRecord(
                sessionID: session.id, backend: session.backend,
                backendSessionID: session.backendSessionID, title: session.title,
                branch: source.worktree.branch, baseSHA: source.worktree.baseSHA,
                model: session.model, effort: session.effort, lastSeq: session.lastSeq,
                createdAt: session.createdAt,
                hydrangeaOriginDeviceID: session.hydrangeaOriginDeviceID),
            project: descriptor(source.project, rootCommit: rootCommit),
            worktree: TransferSourceWorktreeFacts(
                projectRoot: URL(fileURLWithPath: source.project.rootPath),
                worktree: URL(fileURLWithPath: source.worktree.path),
                branch: source.worktree.branch, baseSHA: source.worktree.baseSHA,
                branchTipSHA: source.tip,
                availableBaseSHAs: [source.worktree.baseSHA, source.tip]),
            payloads: TransferPayloadInventory(
                transcript: TransferTranscriptSource(
                    sourceURL: source.transcript, headerVersion: transcriptVersion),
                backendPayloads: payloads),
            stagingRoot: source.stagingRoot,
            quiesce: TransferSourceQuiesceProof(
                leaseID: leaseID, sessionID: session.id, reservedAt: now,
                detachedAt: now, committedAt: now, committedHeadSHA: source.tip,
                disposition: .committedWithoutMerge))
    }

    private func importer(
        destination: (
            project: Project, wm: GitWorktreeManager, store: GRDBMetadataStore,
            transcriptsRoot: URL, stagingRoot: URL, container: String
        ), delegate: PayloadDelegate?, mirror: URL? = nil
    ) -> SessionTransferImporter {
        let mirrorSource = ClosureHydrangeaTransferMirrorSource { _, _, _ in mirror }
        return SessionTransferImporter(
            persistence: SessionMetadataTransferPersistence(destination.store),
            repository: WorktreeTransferRepository(destination.wm),
            payloadDelegate: delegate, mirrorSource: mirrorSource,
            stagingRoot: destination.stagingRoot, now: { self.now })
    }

    private func coordinator(
        source: (
            repo: GitTestRepo, wm: GitWorktreeManager, project: Project, worktree: Worktree,
            session: Session, transcript: URL, tip: String, store: GRDBMetadataStore, stagingRoot: URL
        ), transferID: String, channel: any TransferChannel, delegate: PayloadDelegate
    ) -> SessionTransferCoordinator {
        SessionTransferCoordinator(
            request: TransferRequest(
                sessionID: source.session.id, destinationDeviceID: "host-B"),
            transferID: transferID, payloadDelegate: delegate, channel: channel,
            persistence: SessionMetadataTransferPersistence(source.store),
            repository: WorktreeTransferRepository(source.wm))
    }

    @Test func happyPathMovesTheSessionAndTombstonesTheSource() async throws {
        let source = try await makeSource(); defer { source.repo.cleanup() }
        let destination = try await makeDestination(cloning: source.repo.root)
        defer { try? FileManager.default.removeItem(atPath: destination.container) }
        let root = try await source.repo.revParse("HEAD")
        let destinationDelegate = PayloadDelegate(destinationProject: destinationDTO(
            destination.project, transcriptsRoot: destination.transcriptsRoot))
        let sourceDelegate = PayloadDelegate(sourceLease: sourceLease(
            source: source, transferID: "x", rootCommit: root))
        let importer = importer(destination: destination, delegate: destinationDelegate)
        let channel = LoopbackChannel(importer: importer)
        _ = try await coordinator(
            source: source, transferID: "x", channel: channel,
            delegate: sourceDelegate).run(now: now)

        let sourceSession = try await source.store.loadSession(id: source.session.id)
        #expect(sourceSession?.archived == true)
        #expect(sourceSession?.movedToDeviceID == "host-B")
        #expect(!FileManager.default.fileExists(atPath: source.worktree.path))
        let destinationSession = try #require(await destination.store.loadSession(id: source.session.id))
        #expect(destinationSession.projectID == destination.project.id)
        #expect(destinationSession.backendSessionID == nil)
        #expect(destinationSession.arrivedFromDeviceID == "host-A")
        #expect(await destinationDelegate.activations.count == 1)
        guard let release = await sourceDelegate.releases.first,
              case .finalize = release.outcome else {
            Issue.record("expected finalize release"); return
        }
    }

    @Test func hydrangeaManagementRidesTheTransfer() async throws {
        let source0 = try await makeSource(); defer { source0.repo.cleanup() }
        var session = source0.session; session.hydrangeaOriginDeviceID = "origin-phone"
        try await source0.store.saveSession(session)
        let source = (
            repo: source0.repo, wm: source0.wm, project: source0.project,
            worktree: source0.worktree, session: session, transcript: source0.transcript,
            tip: source0.tip, store: source0.store, stagingRoot: source0.stagingRoot)
        let destination = try await makeDestination(cloning: source.repo.root)
        defer { try? FileManager.default.removeItem(atPath: destination.container) }
        let destinationDelegate = PayloadDelegate(destinationProject: destinationDTO(
            destination.project, transcriptsRoot: destination.transcriptsRoot))
        let sourceDelegate = PayloadDelegate(sourceLease: sourceLease(
            source: source, transferID: "origin", rootCommit: nil))
        let channel = LoopbackChannel(importer: importer(destination: destination, delegate: destinationDelegate))
        _ = try await coordinator(
            source: source, transferID: "origin", channel: channel,
            delegate: sourceDelegate).run(now: now)
        #expect(try await destination.store.loadSession(id: session.id)?.hydrangeaOriginDeviceID == "origin-phone")
    }

    @Test func mirrorAdoptionSkipsTranscriptStreaming() async throws {
        let source = try await makeSource(); defer { source.repo.cleanup() }
        let destination = try await makeDestination(cloning: source.repo.root)
        defer { try? FileManager.default.removeItem(atPath: destination.container) }
        let mirror = URL(fileURLWithPath: destination.container).appendingPathComponent("mirror.jsonl")
        try FileManager.default.copyItem(at: source.transcript, to: mirror)
        let destinationDelegate = PayloadDelegate(destinationProject: destinationDTO(
            destination.project, transcriptsRoot: destination.transcriptsRoot))
        let sourceDelegate = PayloadDelegate(sourceLease: sourceLease(
            source: source, transferID: "mirror", rootCommit: nil))
        let channel = LoopbackChannel(importer: importer(
            destination: destination, delegate: destinationDelegate, mirror: mirror))
        _ = try await coordinator(
            source: source, transferID: "mirror", channel: channel,
            delegate: sourceDelegate).run(now: now)
        #expect(channel.transcriptChunkSends == 0)
        #expect(try await destination.store.loadSession(id: source.session.id) != nil)
    }

    @Test func projectNotFoundRestoresTheSourceLease() async throws {
        let source = try await makeSource(); defer { source.repo.cleanup() }
        let destination = try await makeDestination(cloning: source.repo.root)
        defer { try? FileManager.default.removeItem(atPath: destination.container) }
        let destinationDelegate = PayloadDelegate(destinationProject: nil)
        let sourceDelegate = PayloadDelegate(sourceLease: sourceLease(
            source: source, transferID: "missing", rootCommit: nil))
        let channel = LoopbackChannel(importer: importer(destination: destination, delegate: destinationDelegate))
        await #expect(throws: SessionTransferError.rejected(
            .projectNotFound, message: TransferRejectReason.projectNotFound.message)) {
            _ = try await coordinator(
                source: source, transferID: "missing", channel: channel,
                delegate: sourceDelegate).run(now: now)
        }
        guard let release = await sourceDelegate.releases.first,
              case .restore = release.outcome else {
            Issue.record("expected restore release"); return
        }
        #expect(try await source.store.loadSession(id: source.session.id)?.archived == false)
    }

    @Test func transcriptVersionMismatchRejects() async throws {
        let source = try await makeSource(); defer { source.repo.cleanup() }
        let destination = try await makeDestination(cloning: source.repo.root)
        defer { try? FileManager.default.removeItem(atPath: destination.container) }
        let destinationDelegate = PayloadDelegate(destinationProject: destinationDTO(
            destination.project, transcriptsRoot: destination.transcriptsRoot))
        let sourceDelegate = PayloadDelegate(sourceLease: sourceLease(
            source: source, transferID: "version", rootCommit: nil,
            transcriptVersion: SessionHeader.maxSupported + 1))
        let channel = LoopbackChannel(importer: importer(destination: destination, delegate: destinationDelegate))
        await #expect(throws: SessionTransferError.rejected(
            .versionMismatch, message: TransferRejectReason.versionMismatch.message)) {
            _ = try await coordinator(
                source: source, transferID: "version", channel: channel,
                delegate: sourceDelegate).run(now: now)
        }
    }

    @Test func commitIsIdempotent() async throws {
        let source = try await makeSource(); defer { source.repo.cleanup() }
        let destination = try await makeDestination(cloning: source.repo.root)
        defer { try? FileManager.default.removeItem(atPath: destination.container) }
        let destinationDelegate = PayloadDelegate(destinationProject: destinationDTO(
            destination.project, transcriptsRoot: destination.transcriptsRoot))
        let sourceDelegate = PayloadDelegate(sourceLease: sourceLease(
            source: source, transferID: "idempotent", rootCommit: nil))
        let importer = importer(destination: destination, delegate: destinationDelegate)
        let channel = LoopbackChannel(importer: importer)
        _ = try await coordinator(
            source: source, transferID: "idempotent", channel: channel,
            delegate: sourceDelegate).run(now: now)
        #expect(await importer.receiveCommit("idempotent") == [.transferCommitted("idempotent")])
        #expect(await destinationDelegate.activations.count == 1)
    }

    @Test func duplicateSessionLockRejectsBeforeAcquisition() async throws {
        let source = try await makeSource(); defer { source.repo.cleanup() }
        try await source.store.beginTransfer(SessionTransferLock(
            transferID: "already", sessionID: source.session.id, direction: .outbound,
            peerDeviceID: "other", state: .offering, createdAt: now, updatedAt: now))
        let sourceDelegate = PayloadDelegate(sourceLease: sourceLease(
            source: source, transferID: "second", rootCommit: nil))
        let channel = RejectChannel()
        await #expect(throws: SessionTransferError.alreadyTransferring(source.session.id)) {
            _ = try await coordinator(
                source: source, transferID: "second", channel: channel,
                delegate: sourceDelegate).run(now: now)
        }
        #expect(await sourceDelegate.releases.isEmpty)
    }

    @Test func committedButUnconfirmedKeepsJournalAndDistinctRelease() async throws {
        let source = try await makeSource(); defer { source.repo.cleanup() }
        let destination = try await makeDestination(cloning: source.repo.root)
        defer { try? FileManager.default.removeItem(atPath: destination.container) }
        let destinationDelegate = PayloadDelegate(destinationProject: destinationDTO(
            destination.project, transcriptsRoot: destination.transcriptsRoot))
        let sourceDelegate = PayloadDelegate(sourceLease: sourceLease(
            source: source, transferID: "uncertain", rootCommit: nil))
        let channel = LoopbackChannel(importer: importer(destination: destination, delegate: destinationDelegate))
        channel.dropOnCommit = true
        await #expect(throws: SessionTransferError.committedButUnconfirmed) {
            _ = try await coordinator(
                source: source, transferID: "uncertain", channel: channel,
                delegate: sourceDelegate).run(now: now)
        }
        #expect(try await source.store.transfer(transferID: "uncertain")?.state == .tombstoned)
        #expect(FileManager.default.fileExists(atPath: source.worktree.path))
        guard let release = await sourceDelegate.releases.first,
              case .committedButUnconfirmed = release.outcome else {
            Issue.record("expected committed-but-unconfirmed release"); return
        }
    }

    @Test func tombstonedRecoveryCompletesAndDiscards() async throws {
        let source = try await makeSource(); defer { source.repo.cleanup() }
        let destination = try await makeDestination(cloning: source.repo.root)
        defer { try? FileManager.default.removeItem(atPath: destination.container) }
        let destinationDelegate = PayloadDelegate(destinationProject: destinationDTO(
            destination.project, transcriptsRoot: destination.transcriptsRoot))
        let sourceDelegate = PayloadDelegate(sourceLease: sourceLease(
            source: source, transferID: "recover", rootCommit: nil))
        let importer = importer(destination: destination, delegate: destinationDelegate)
        let channel = LoopbackChannel(importer: importer); channel.dropOnCommit = true
        await #expect(throws: SessionTransferError.committedButUnconfirmed) {
            _ = try await coordinator(
                source: source, transferID: "recover", channel: channel,
                delegate: sourceDelegate).run(now: now)
        }
        let lock = try #require(await source.store.transfer(transferID: "recover"))
        let reconnect = LoopbackChannel(importer: importer)
        let discard = TransferDiscardWorktreeRequest(
            transferID: "recover", sessionID: source.session.id,
            projectRoot: URL(fileURLWithPath: source.project.rootPath),
            worktree: TransferStagedWorktree(
                path: URL(fileURLWithPath: source.worktree.path), branch: source.worktree.branch,
                baseSHA: source.worktree.baseSHA))
        #expect(await SessionTransferCoordinator.recoverTombstoned(
            lock: lock, sourceWorktree: discard, channel: reconnect,
            persistence: SessionMetadataTransferPersistence(source.store),
            repository: WorktreeTransferRepository(source.wm), now: now))
        #expect(try await source.store.transfer(transferID: "recover") == nil)
        #expect(!FileManager.default.fileExists(atPath: source.worktree.path))
    }

    @Test func tombstonedRecoveryLeavesJournalWhenDestinationLostStaging() async throws {
        let source = try await makeSource(); defer { source.repo.cleanup() }
        let destination = try await makeDestination(cloning: source.repo.root)
        defer { try? FileManager.default.removeItem(atPath: destination.container) }
        let destinationDelegate = PayloadDelegate(destinationProject: destinationDTO(
            destination.project, transcriptsRoot: destination.transcriptsRoot))
        let sourceDelegate = PayloadDelegate(sourceLease: sourceLease(
            source: source, transferID: "lost", rootCommit: nil))
        let channel = LoopbackChannel(importer: importer(destination: destination, delegate: destinationDelegate))
        channel.dropOnCommit = true
        await #expect(throws: SessionTransferError.committedButUnconfirmed) {
            _ = try await coordinator(
                source: source, transferID: "lost", channel: channel,
                delegate: sourceDelegate).run(now: now)
        }

        let freshDestination = try await makeDestination(cloning: source.repo.root)
        defer { try? FileManager.default.removeItem(atPath: freshDestination.container) }
        let freshDelegate = PayloadDelegate(destinationProject: destinationDTO(
            freshDestination.project, transcriptsRoot: freshDestination.transcriptsRoot))
        let reconnect = LoopbackChannel(importer: importer(
            destination: freshDestination, delegate: freshDelegate))
        let lock = try #require(await source.store.transfer(transferID: "lost"))
        #expect(!(await SessionTransferCoordinator.recoverTombstoned(
            lock: lock, sourceWorktree: nil, channel: reconnect,
            persistence: SessionMetadataTransferPersistence(source.store),
            repository: WorktreeTransferRepository(source.wm), now: now)))
        #expect(try await source.store.transfer(transferID: "lost")?.state == .tombstoned)
        #expect(FileManager.default.fileExists(atPath: source.worktree.path))
    }

    private func strandedTransfer(_ transferID: String) async throws -> (
        source: (
            repo: GitTestRepo, wm: GitWorktreeManager, project: Project, worktree: Worktree,
            session: Session, transcript: URL, tip: String, store: GRDBMetadataStore, stagingRoot: URL
        ), destination: (
            project: Project, wm: GitWorktreeManager, store: GRDBMetadataStore,
            transcriptsRoot: URL, stagingRoot: URL, container: String
        ), destinationDelegate: PayloadDelegate
    ) {
        let source = try await makeSource()
        let destination = try await makeDestination(cloning: source.repo.root)
        let destinationDelegate = PayloadDelegate(destinationProject: destinationDTO(
            destination.project, transcriptsRoot: destination.transcriptsRoot))
        let sourceDelegate = PayloadDelegate(sourceLease: sourceLease(
            source: source, transferID: transferID, rootCommit: nil))
        let channel = LoopbackChannel(importer: importer(destination: destination, delegate: destinationDelegate))
        channel.swallowCommit = true
        await #expect(throws: SessionTransferError.committedButUnconfirmed) {
            _ = try await coordinator(
                source: source, transferID: transferID, channel: channel,
                delegate: sourceDelegate).run(now: now)
        }
        return (source, destination, destinationDelegate)
    }

    @Test func recoverAndActivateStrandedManifest() async throws {
        let stranded = try await strandedTransfer("stranded")
        defer {
            stranded.source.repo.cleanup()
            try? FileManager.default.removeItem(atPath: stranded.destination.container)
        }
        let relaunched = importer(
            destination: stranded.destination, delegate: stranded.destinationDelegate)
        let recoverable = await relaunched.recoverableInboundTransfers()
        #expect(recoverable.count == 1)
        #expect(recoverable.first?.sessionID == stranded.source.session.id)
        let activation = try await relaunched.activateRecoveredTransfer("stranded")
        #expect(activation?.manifest.record.sessionID == stranded.source.session.id)
        #expect(try await stranded.destination.store.loadSession(id: stranded.source.session.id) != nil)
    }

    @Test func discardStrandedManifestCallsDelegateAndClearsLock() async throws {
        let stranded = try await strandedTransfer("discard")
        defer {
            stranded.source.repo.cleanup()
            try? FileManager.default.removeItem(atPath: stranded.destination.container)
        }
        let relaunched = importer(
            destination: stranded.destination, delegate: stranded.destinationDelegate)
        try await relaunched.discardRecoveredTransfer("discard")
        #expect(try await stranded.destination.store.transfer(transferID: "discard") == nil)
        #expect(await stranded.destinationDelegate.discards.first?.reason == .userDiscardedRecovery)
    }

    @Test func importerRejectsPathTraversalBeforeResolution() async throws {
        let source = try await makeSource(); defer { source.repo.cleanup() }
        let destination = try await makeDestination(cloning: source.repo.root)
        defer { try? FileManager.default.removeItem(atPath: destination.container) }
        let delegate = PayloadDelegate(destinationProject: destinationDTO(
            destination.project, transcriptsRoot: destination.transcriptsRoot))
        let importer = importer(destination: destination, delegate: delegate)
        let offer = TransferOffer(
            transferID: "../escape",
            record: SessionTransferRecord(
                sessionID: source.session.id, backend: .claudeCode, backendSessionID: nil,
                title: "x", branch: "nucleic/feature", baseSHA: source.worktree.baseSHA,
                model: nil, effort: nil, lastSeq: 0, createdAt: now),
            project: descriptor(source.project, rootCommit: nil),
            transcriptHeaderVersion: 1, availableBaseSHAs: [], knownItems: [])
        guard case .transferReject(let rejection) = await importer.receiveOffer(
            offer, from: "host-A").first else { Issue.record("expected reject"); return }
        #expect(rejection.reason == .verificationFailed)
        #expect(await delegate.destinationBatchCalls == 0)
    }

    @Test func safeIdentifierRules() {
        #expect(SessionTransferImporter.isSafePathComponent("s-abc123_DEF"))
        #expect(SessionTransferImporter.isSafeOpaqueItemID("payload_1"))
        #expect(!SessionTransferImporter.isSafePathComponent("../x"))
        #expect(!SessionTransferImporter.isSafeOpaqueItemID(String(repeating: "a", count: 129)))
        #expect(SessionTransferImporter.isSafeBranch("nucleic/feature-1"))
        #expect(!SessionTransferImporter.isSafeBranch("main"))
    }

    @Test func opaqueNativePayloadCarriesMemoryAndUsesItemIDAcks() async throws {
        let source = try await makeSource(); defer { source.repo.cleanup() }
        let native = URL(fileURLWithPath: source.repo.container).appendingPathComponent("native.jsonl")
        try #"{"type":"session","id":"native-1"}"#.write(
            to: native, atomically: true, encoding: .utf8)
        let destination = try await makeDestination(cloning: source.repo.root)
        defer { try? FileManager.default.removeItem(atPath: destination.container) }
        let nativeRoot = URL(fileURLWithPath: destination.container).appendingPathComponent("native")
        let destinationDelegate = PayloadDelegate(
            destinationProject: destinationDTO(
                destination.project, transcriptsRoot: destination.transcriptsRoot),
            nativeRoot: nativeRoot)
        let sourceDelegate = PayloadDelegate(sourceLease: sourceLease(
            source: source, transferID: "opaque", rootCommit: nil, nativeURL: native))
        let channel = LoopbackChannel(importer: importer(destination: destination, delegate: destinationDelegate))
        _ = try await coordinator(
            source: source, transferID: "opaque", channel: channel,
            delegate: sourceDelegate).run(now: now)
        #expect(channel.offer?.formatVersion == 2)
        #expect(channel.offer?.knownItems.map(\.kind) == [.transcript])
        #expect(channel.offer?.backendPayloadItems.map(\.itemID) == [
            TransferBackendPayloadSource.claudeNativeTranscriptItemID])
        #expect(channel.backendChunkSends > 0)
        #expect(await destinationDelegate.destinationBatchCalls == 1)
        #expect(try await destination.store.loadSession(id: source.session.id)?.backendSessionID == "native-1")
        #expect(FileManager.default.fileExists(
            atPath: nativeRoot.appendingPathComponent("native-1.jsonl").path))
    }

    @Test func skippedOpaquePayloadFallsBackToFreshContext() async throws {
        let source = try await makeSource(); defer { source.repo.cleanup() }
        let native = URL(fileURLWithPath: source.repo.container).appendingPathComponent("native.jsonl")
        try Data("native".utf8).write(to: native)
        let destination = try await makeDestination(cloning: source.repo.root)
        defer { try? FileManager.default.removeItem(atPath: destination.container) }
        let destinationDelegate = PayloadDelegate(destinationProject: destinationDTO(
            destination.project, transcriptsRoot: destination.transcriptsRoot))
        let sourceDelegate = PayloadDelegate(sourceLease: sourceLease(
            source: source, transferID: "skip", rootCommit: nil, nativeURL: native))
        let channel = LoopbackChannel(importer: importer(destination: destination, delegate: destinationDelegate))
        _ = try await coordinator(
            source: source, transferID: "skip", channel: channel,
            delegate: sourceDelegate).run(now: now)
        #expect(channel.backendChunkSends == 0)
        #expect(try await destination.store.loadSession(id: source.session.id)?.backendSessionID == nil)
    }

    @Test func invalidOpaqueDescriptorRejectsBeforeBatchResolution() async throws {
        let source = try await makeSource(); defer { source.repo.cleanup() }
        let destination = try await makeDestination(cloning: source.repo.root)
        defer { try? FileManager.default.removeItem(atPath: destination.container) }
        let delegate = PayloadDelegate(destinationProject: destinationDTO(
            destination.project, transcriptsRoot: destination.transcriptsRoot))
        let importer = importer(destination: destination, delegate: delegate)
        let bad = TransferBackendPayloadDescriptor(
            itemID: "../bad", backendID: .claudeCode, payloadVersion: 1,
            metadata: Data(), restoresBackendSession: true, byteCount: 1,
            sha256: String(repeating: "0", count: 64), chunkCount: 1)
        let offer = TransferOffer(
            transferID: "bad", record: sourceLease(
                source: source, transferID: "bad", rootCommit: nil).record,
            project: descriptor(source.project, rootCommit: nil), transcriptHeaderVersion: 1,
            availableBaseSHAs: [], knownItems: [], backendPayloadItems: [bad])
        guard case .transferReject(let rejection) = await importer.receiveOffer(
            offer, from: "host-A").first else { Issue.record("expected reject"); return }
        #expect(rejection.reason == .verificationFailed)
        #expect(await delegate.destinationBatchCalls == 0)
    }

    @Test func recordedV1OfferKeepsLegacyOnlyAcceptDialect() async throws {
        let source = try await makeSource(); defer { source.repo.cleanup() }
        let destination = try await makeDestination(cloning: source.repo.root)
        defer { try? FileManager.default.removeItem(atPath: destination.container) }
        let nativeRoot = URL(fileURLWithPath: destination.container).appendingPathComponent("native")
        let delegate = PayloadDelegate(
            destinationProject: destinationDTO(
                destination.project, transcriptsRoot: destination.transcriptsRoot),
            nativeRoot: nativeRoot)
        let importer = importer(destination: destination, delegate: delegate)
        let sha = String(repeating: "0", count: 64)
        let offer = TransferOffer(
            transferID: "legacy", formatVersion: 1,
            record: sourceLease(source: source, transferID: "legacy", rootCommit: nil).record,
            project: descriptor(source.project, rootCommit: nil), transcriptHeaderVersion: 1,
            availableBaseSHAs: [], knownItems: [
                TransferItemDescriptor(kind: .transcript, byteCount: 1, sha256: sha, chunkCount: 1),
                TransferItemDescriptor(kind: .nativeTranscript, byteCount: 1, sha256: sha, chunkCount: 1),
            ])
        guard case .transferAccept(let accept) = await importer.receiveOffer(
            offer, from: "host-A").first else { Issue.record("expected accept"); return }
        #expect(accept.resumeFrom[.nativeTranscript] == 0)
        #expect(accept.backendPayloadResume.isEmpty)
        #expect(accept.skippedBackendPayloadItemIDs.isEmpty)
        #expect(await delegate.destinationBatchCalls == 1)
    }

    @Test func recordedV1SkippedNativeUsesLegacyAlreadyHave() async throws {
        let source = try await makeSource(); defer { source.repo.cleanup() }
        let destination = try await makeDestination(cloning: source.repo.root)
        defer { try? FileManager.default.removeItem(atPath: destination.container) }
        let delegate = PayloadDelegate(destinationProject: destinationDTO(
            destination.project, transcriptsRoot: destination.transcriptsRoot))
        let importer = importer(destination: destination, delegate: delegate)
        let sha = String(repeating: "0", count: 64)
        let offer = TransferOffer(
            transferID: "legacy-skip", formatVersion: 1,
            record: sourceLease(source: source, transferID: "legacy-skip", rootCommit: nil).record,
            project: descriptor(source.project, rootCommit: nil), transcriptHeaderVersion: 1,
            availableBaseSHAs: [], knownItems: [
                TransferItemDescriptor(
                    kind: .transcript, byteCount: 1, sha256: sha, chunkCount: 1),
                TransferItemDescriptor(
                    kind: .nativeTranscript, byteCount: 1, sha256: sha, chunkCount: 1),
            ])
        guard case .transferAccept(let accept) = await importer.receiveOffer(
            offer, from: "host-A").first else { Issue.record("expected accept"); return }
        #expect(accept.alreadyHaveItems.contains(.nativeTranscript))
        #expect(accept.backendPayloadResume.isEmpty)
        #expect(accept.skippedBackendPayloadItemIDs.isEmpty)
        #expect(await delegate.destinationBatchCalls == 1)
    }

    @Test func nilPayloadDelegateDegradesInboundAndSource() async throws {
        let source = try await makeSource(); defer { source.repo.cleanup() }
        let destination = try await makeDestination(cloning: source.repo.root)
        defer { try? FileManager.default.removeItem(atPath: destination.container) }
        let importer = importer(destination: destination, delegate: nil)
        let offer = TransferOffer(
            transferID: "nil", record: sourceLease(
                source: source, transferID: "nil", rootCommit: nil).record,
            project: descriptor(source.project, rootCommit: nil), transcriptHeaderVersion: 1,
            availableBaseSHAs: [], knownItems: [])
        guard case .transferReject(let rejection) = await importer.receiveOffer(
            offer, from: "host-A").first else { Issue.record("expected reject"); return }
        #expect(rejection.reason == .transferUnavailable)

        let coordinator = SessionTransferCoordinator(
            request: TransferRequest(sessionID: source.session.id, destinationDeviceID: "host-B"),
            transferID: "nil-source", payloadDelegate: nil, channel: RejectChannel(),
            persistence: SessionMetadataTransferPersistence(source.store),
            repository: WorktreeTransferRepository(source.wm))
        await #expect(throws: SessionTransferError.unavailable(
            "Session transfer is unavailable on this device.")) {
            _ = try await coordinator.run(now: now)
        }
    }

    @Test func mismatchedEligibleLeaseIsRestoredFailClosed() async throws {
        let source = try await makeSource(); defer { source.repo.cleanup() }
        let delegate = PayloadDelegate(sourceLease: sourceLease(
            source: source, transferID: "wrong-transfer", rootCommit: nil))
        let coordinator = SessionTransferCoordinator(
            request: TransferRequest(sessionID: source.session.id, destinationDeviceID: "host-B"),
            transferID: "expected-transfer", payloadDelegate: delegate,
            channel: RejectChannel(), persistence: SessionMetadataTransferPersistence(source.store),
            repository: WorktreeTransferRepository(source.wm))
        await #expect(throws: SessionTransferError.rejected(
            .internalError, message: TransferRejectReason.internalError.message)) {
            _ = try await coordinator.run(now: now)
        }
        guard let release = await delegate.releases.first,
              case .restore(let restore) = release.outcome else {
            Issue.record("expected fail-closed restore release"); return
        }
        #expect(restore.failureCode == "invalidLease")
        #expect(try await source.store.transfer(transferID: "expected-transfer") == nil)
    }

    @Test func unsupportedFormatUsesSourceOwnedUpgradeMessage() async throws {
        let source = try await makeSource(); defer { source.repo.cleanup() }
        let delegate = PayloadDelegate(sourceLease: sourceLease(
            source: source, transferID: "old-dest", rootCommit: nil))
        let coordinator = coordinator(
            source: source, transferID: "old-dest", channel: RejectChannel(), delegate: delegate)
        await #expect(throws: SessionTransferError.rejected(
            .unsupportedFormat, message: TransferRejectReason.unsupportedFormatSourceMessage)) {
            _ = try await coordinator.run(now: now)
        }
        guard let release = await delegate.releases.first,
              case .restore = release.outcome else {
            Issue.record("expected restore release"); return
        }
    }

    @Test func sessionTransferLockHasPinnedStableJSONKeys() throws {
        let lock = SessionTransferLock(
            transferID: "x", sessionID: SessionID(rawValue: "s"), direction: .outbound,
            peerDeviceID: "peer", state: .streaming, createdAt: now, updatedAt: now)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let json = String(decoding: try encoder.encode(lock), as: UTF8.self)
        #expect(json == #"{"createdAt":"2023-11-14T22:13:20Z","direction":"outbound","peerDeviceID":"peer","sessionID":"s","state":"streaming","transferID":"x","updatedAt":"2023-11-14T22:13:20Z"}"#)
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode(SessionTransferLock.self, from: Data(json.utf8)) == lock)
    }
}
